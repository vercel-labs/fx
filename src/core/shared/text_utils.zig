const std = @import("std");
const builtin = @import("builtin");
const debug_trace = @import("debug_trace.zig");
const display_width = @import("display_width.zig");
const ascii_case = @import("ascii_case.zig");
const sort_utils = @import("sort_utils.zig");
const testing_allocator = @import("testing_allocator.zig");
const url_reader = @import("url_reader.zig");

pub const containsIgnoreCase = ascii_case.containsIgnoreCase;
pub const hasMajorVersionAtLeast = ascii_case.hasMajorVersionAtLeast;
pub const hasWordIgnoreCase = ascii_case.hasWordIgnoreCase;
pub const shell_result = @import("shell_result_format.zig");

/// Writes `value` as a JSON string, replacing each byte outside a valid UTF-8
/// sequence with `\ufffd` so the output stays valid UTF-8 (RFC 8259 section 8.1).
pub noinline fn writeJsonString(writer: *std.Io.Writer, value: []const u8) std.Io.Writer.Error!void {
    if (std.unicode.utf8ValidateSlice(value)) {
        return std.json.Stringify.encodeJsonString(value, .{}, writer);
    }
    try writer.writeByte('"');
    var start: usize = 0;
    var index: usize = 0;
    while (index < value.len) {
        if (validUtf8SequenceLength(value, index)) |sequence_len| {
            index += sequence_len;
            continue;
        }
        if (index > start) {
            try std.json.Stringify.encodeJsonStringChars(value[start..index], .{}, writer);
        }
        try writer.writeAll("\\ufffd");
        index += 1;
        start = index;
    }
    if (start < value.len) {
        try std.json.Stringify.encodeJsonStringChars(value[start..], .{}, writer);
    }
    return writer.writeByte('"');
}

noinline fn writeJsonOptionalString(writer: *std.Io.Writer, value: ?[]const u8) std.Io.Writer.Error!void {
    if (value) |s| return writeJsonString(writer, s);
    return writer.writeAll("null");
}

/// Writes `value` as compact JSON with object keys sorted, so key order and spacing do not change the bytes; callers must bound nesting with `json_depth` or `server_json_depth.within`.
pub noinline fn writeSortedJson(arena: std.mem.Allocator, out: *std.Io.Writer, value: std.json.Value) (std.mem.Allocator.Error || std.Io.Writer.Error)!void {
    switch (value) {
        .object => |object| {
            const keys = try arena.dupe([]const u8, object.keys());
            sort_utils.sort([]const u8, keys, {}, sort_utils.lessThanBytes);
            try out.writeByte('{');
            for (keys, 0..) |key, index| {
                if (index > 0) try out.writeByte(',');
                try writeJsonCompact(key, out);
                try out.writeByte(':');
                try writeSortedJson(arena, out, object.get(key).?);
            }
            try out.writeByte('}');
        },
        .array => |array| {
            try out.writeByte('[');
            for (array.items, 0..) |item, index| {
                if (index > 0) try out.writeByte(',');
                try writeSortedJson(arena, out, item);
            }
            try out.writeByte(']');
        },
        else => try writeJsonCompact(value, out),
    }
}

/// Appends arbitrary `bytes` as a quoted JSON string, escaping non-printable-ASCII
/// bytes as `\u00xx` (or standard JSON escapes). Test-only helper for fuzz targets.
pub fn appendJsonAsciiEscapedForTest(alloc: std.mem.Allocator, out: *std.ArrayList(u8), bytes: []const u8) !void {
    if (comptime !builtin.is_test) @compileError("appendJsonAsciiEscapedForTest is test-only");
    try out.append(alloc, '"');
    const hex = "0123456789abcdef";
    for (bytes) |byte| switch (byte) {
        '"' => try out.appendSlice(alloc, "\\\""),
        '\\' => try out.appendSlice(alloc, "\\\\"),
        '\x08' => try out.appendSlice(alloc, "\\b"),
        '\x0c' => try out.appendSlice(alloc, "\\f"),
        '\n' => try out.appendSlice(alloc, "\\n"),
        '\r' => try out.appendSlice(alloc, "\\r"),
        '\t' => try out.appendSlice(alloc, "\\t"),
        0x20...0x21, 0x23...0x5b, 0x5d...0x7e => try out.append(alloc, byte),
        else => try out.appendSlice(alloc, &.{ '\\', 'u', '0', '0', hex[byte >> 4], hex[byte & 0x0f] }),
    };
    try out.append(alloc, '"');
}

fn isStringLiteralPtr(comptime T: type) bool {
    const info = @typeInfo(T);
    if (info != .pointer or info.pointer.size != .one) return false;
    const child = @typeInfo(info.pointer.child);
    return child == .array and child.array.child == u8;
}

pub fn writeJsonCompact(value: anytype, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const T = @TypeOf(value);
    if (comptime T == []const u8 or T == []u8 or T == [:0]const u8 or T == [:0]u8 or isStringLiteralPtr(T)) {
        return writeJsonString(writer, value);
    }
    if (comptime T == ?[]const u8 or T == ?[]u8 or T == ?[:0]const u8 or T == ?[:0]u8) {
        return writeJsonOptionalString(writer, value);
    }
    return std.json.Stringify.value(value, .{}, writer);
}

/// Returns `text` repeated `count` times as a comptime string literal.
pub inline fn repeat(comptime text: []const u8, comptime count: usize) *const [text.len * count:0]u8 {
    return comptime blk: {
        const units: [count][text.len]u8 = @splat(text[0..text.len].*);
        var bytes: [text.len * count:0]u8 = @splat(0);
        @memcpy(bytes[0 .. text.len * count], @as(*const [text.len * count]u8, @ptrCast(&units)));
        const final = bytes;
        break :blk &final;
    };
}

pub fn isModelSafeText(text: []const u8) bool {
    if (std.mem.findScalar(u8, text, 0) != null) return false;
    return std.unicode.utf8ValidateSlice(text);
}

pub fn utf8BackwardBoundary(text: []const u8, index: usize) usize {
    var len = @min(index, text.len);
    while (len > 0 and len < text.len and (text[len] & 0b1100_0000) == 0b1000_0000) {
        len -= 1;
    }
    return len;
}

pub fn utf8ForwardBoundary(text: []const u8, index: usize) usize {
    var len = @min(index, text.len);
    while (len < text.len and (text[len] & 0b1100_0000) == 0b1000_0000) {
        len += 1;
    }
    return len;
}

const HeadRounding = enum { down, up };

/// Writes text truncated to max_content_bytes as head + marker + tail with
/// rune-safe cut points. The caller chooses how the retained budget splits
/// between head and tail when it is odd.
pub fn writeHeadTailBounded(
    writer: *std.Io.Writer,
    text: []const u8,
    max_content_bytes: usize,
    marker: []const u8,
    head_rounding: HeadRounding,
) !void {
    if (text.len <= max_content_bytes) return writer.writeAll(text);
    if (max_content_bytes <= marker.len) {
        return writer.writeAll(marker[0..max_content_bytes]);
    }
    const retained_bytes = max_content_bytes - marker.len;
    const head_bytes = switch (head_rounding) {
        .down => retained_bytes / 2,
        .up => (retained_bytes + 1) / 2,
    };
    const tail_bytes = retained_bytes - head_bytes;
    const head_end = utf8BackwardBoundary(text, head_bytes);
    const tail_start = utf8ForwardBoundary(text, text.len - tail_bytes);
    try writer.writeAll(text[0..head_end]);
    try writer.writeAll(marker);
    try writer.writeAll(text[tail_start..]);
}

pub fn utf8PrefixByBytes(text: []const u8, max_bytes: usize) []const u8 {
    return text[0..utf8BackwardBoundary(text, max_bytes)];
}

const cut_mark = "...";

/// `text` cut to fit `buf`, with a "..." mark where it was cut. The cut falls
/// on a whole character and never inside a link: a word that holds "://"
/// stays whole or is left out, because a cut link opens the wrong page.
/// Returns `text` itself when it fits, else a slice of `buf`.
pub fn cutOutsideLinks(buf: []u8, text: []const u8) []const u8 {
    if (text.len <= buf.len) return text;
    if (buf.len < cut_mark.len) return buf[0..0];
    const kept = std.mem.trimEnd(u8, prefixOutsideLinks(text, buf.len - cut_mark.len), " \t\r\n");
    @memcpy(buf[0..kept.len], kept);
    @memcpy(buf[kept.len..][0..cut_mark.len], cut_mark);
    return buf[0 .. kept.len + cut_mark.len];
}

/// The longest start of `text` within `max_bytes` that ends on a whole
/// character and outside every word that holds "://".
fn prefixOutsideLinks(text: []const u8, max_bytes: usize) []const u8 {
    const prefix = utf8PrefixByBytes(text, max_bytes);
    if (prefix.len == text.len) return prefix;
    const spaces = " \t\r\n";
    const word_start = if (std.mem.findLastAny(u8, prefix, spaces)) |space| space + 1 else 0;
    const word_end = std.mem.findAnyPos(u8, text, prefix.len, spaces) orelse text.len;
    const ends_between_words = word_start == prefix.len or word_end == prefix.len;
    if (ends_between_words or std.mem.find(u8, text[word_start..word_end], "://") == null) return prefix;
    return prefix[0..word_start];
}

test "a cut never falls inside a link" {
    const link = "https://platform.openai.com/settings/organization/status-and-access";
    const text = "apply for Daybreak access via " ++ link ++ " before retrying.";
    var whole: [text.len]u8 = undefined;
    try std.testing.expectEqualStrings(text, cutOutsideLinks(&whole, text));
    var buf: [64]u8 = undefined;
    // The cut would fall in the link, so the link is left out.
    try std.testing.expectEqualStrings("apply for Daybreak access via...", cutOutsideLinks(&buf, text));
    // A cut just after the link keeps it whole.
    var after: ["apply for Daybreak access via ".len + link.len + "...".len]u8 = undefined;
    try std.testing.expectEqualStrings("apply for Daybreak access via " ++ link ++ "...", cutOutsideLinks(&after, text));
    // A cut inside a plain word stays where it is, on a whole character.
    var plain: [10]u8 = undefined;
    try std.testing.expectEqualStrings("é é...", cutOutsideLinks(&plain, "é é é é é é"));
    try std.testing.expectEqualStrings("abcdefg...", cutOutsideLinks(&plain, "abcdefghijklmnop"));
    // A link that fills the start leaves only the mark.
    try std.testing.expectEqualStrings("...", cutOutsideLinks(&plain, link));
    var tiny: [2]u8 = undefined;
    try std.testing.expectEqualStrings("", cutOutsideLinks(&tiny, text));
}

pub fn normalizeLineEndingsInPlace(bytes: []u8) []u8 {
    var read: usize = 0;
    var write: usize = 0;
    while (read < bytes.len) {
        if (bytes[read] == '\r') {
            bytes[write] = '\n';
            write += 1;
            read += 1;
            if (read < bytes.len and bytes[read] == '\n') read += 1;
            continue;
        }
        bytes[write] = bytes[read];
        write += 1;
        read += 1;
    }
    return bytes[0..write];
}

const EncodedText = struct {
    bytes: []u8,
    truncated: bool,

    pub fn deinit(self: *EncodedText, alloc: std.mem.Allocator) void {
        alloc.free(self.bytes);
    }
};

/// Incrementally applies the same terminal-safe token policy as
/// `encodeTerminalSafe`. It retains at most one unfinished UTF-8 token so a
/// caller can process bounded file pages without exposing raw bytes.
pub const IncrementalTerminalSafeEncoder = struct {
    pending: [4]u8 = undefined,
    pending_len: usize = 0,

    pub fn append(
        self: *IncrementalTerminalSafeEncoder,
        writer: *std.Io.Writer,
        raw: []const u8,
    ) !void {
        var index: usize = 0;
        while (self.pending_len > 0) {
            if (try self.writePendingToken(writer)) continue;
            if (index == raw.len) return;
            self.pending[self.pending_len] = raw[index];
            self.pending_len += 1;
            index += 1;
        }

        while (index < raw.len) {
            const sequence_len = std.unicode.utf8ByteSequenceLength(raw[index]) catch 1;
            if (raw.len - index < sequence_len) {
                const remaining = raw[index..];
                @memcpy(self.pending[0..remaining.len], remaining);
                self.pending_len = remaining.len;
                return;
            }
            try writeTerminalSafeToken(writer, raw, index);
            var token_buf: [12]u8 = undefined;
            index += terminalSafeToken(raw, index, &token_buf).source_len;
        }
    }

    pub fn finish(self: *IncrementalTerminalSafeEncoder, writer: *std.Io.Writer) !void {
        while (self.pending_len > 0) {
            try self.emitPendingToken(writer);
        }
    }

    fn writePendingToken(self: *IncrementalTerminalSafeEncoder, writer: *std.Io.Writer) !bool {
        const sequence_len = std.unicode.utf8ByteSequenceLength(self.pending[0]) catch 1;
        if (self.pending_len < sequence_len) return false;

        try self.emitPendingToken(writer);
        return true;
    }

    fn emitPendingToken(self: *IncrementalTerminalSafeEncoder, writer: *std.Io.Writer) !void {
        var token_buf: [12]u8 = undefined;
        const token = terminalSafeToken(self.pending[0..self.pending_len], 0, &token_buf);
        try writer.writeAll(token.bytes);
        const remaining = self.pending_len - token.source_len;
        if (remaining > 0) {
            @memmove(
                self.pending[0..remaining],
                self.pending[token.source_len..self.pending_len],
            );
        }
        self.pending_len = remaining;
    }
};

/// Validates UTF-8 across arbitrary chunks and rejects an incomplete final sequence.
pub const IncrementalUtf8Validator = struct {
    pending: [4]u8 = undefined,
    pending_len: usize = 0,

    pub fn append(self: *IncrementalUtf8Validator, bytes: []const u8) error{InvalidUtf8}!void {
        var index: usize = 0;
        if (self.pending_len > 0) {
            const sequence_len = std.unicode.utf8ByteSequenceLength(self.pending[0]) catch return error.InvalidUtf8;
            const copied = @min(sequence_len - self.pending_len, bytes.len);
            @memcpy(self.pending[self.pending_len .. self.pending_len + copied], bytes[0..copied]);
            self.pending_len += copied;
            index += copied;
            if (self.pending_len < sequence_len) return;
            _ = display_width.decodeUtf8Sequence(self.pending[0..sequence_len]) catch return error.InvalidUtf8;
            self.pending_len = 0;
        }

        while (index < bytes.len) {
            const sequence_len = std.unicode.utf8ByteSequenceLength(bytes[index]) catch return error.InvalidUtf8;
            if (bytes.len - index < sequence_len) {
                const remaining = bytes[index..];
                @memcpy(self.pending[0..remaining.len], remaining);
                self.pending_len = remaining.len;
                return;
            }
            _ = display_width.decodeUtf8Sequence(bytes[index .. index + sequence_len]) catch return error.InvalidUtf8;
            index += sequence_len;
        }
    }

    pub fn finish(self: *IncrementalUtf8Validator) error{InvalidUtf8}!void {
        if (self.pending_len != 0) return error.InvalidUtf8;
    }
};

pub const EncodedPathTail = struct {
    bytes: []u8,
    basename_start: usize,
    source_truncated: bool,

    pub fn deinit(self: *EncodedPathTail, alloc: std.mem.Allocator) void {
        alloc.free(self.bytes);
    }
};

pub fn encodeTerminalSafePathTail(
    alloc: std.mem.Allocator,
    raw: []const u8,
    max_encoded_bytes: usize,
) error{ OutOfMemory, PathBasenameTooLong }!EncodedPathTail {
    const basename = std.Io.Dir.path.basename(raw);
    if (basename.len == 0) return error.PathBasenameTooLong;
    const basename_source_start = raw.len - basename.len;

    var encoded: std.ArrayList(u8) = .empty;
    defer encoded.deinit(alloc);
    var boundaries: std.ArrayList(usize) = .empty;
    defer boundaries.deinit(alloc);
    try boundaries.append(alloc, 0);

    var encoded_basename_start: ?usize = null;
    var source_index: usize = 0;
    while (source_index < raw.len) {
        if (source_index == basename_source_start) {
            encoded_basename_start = encoded.items.len;
        }
        var token_buf: [12]u8 = undefined;
        const token = terminalSafeToken(raw, source_index, &token_buf);
        try encoded.appendSlice(alloc, token.bytes);
        source_index += token.source_len;
        try boundaries.append(alloc, encoded.items.len);
    }
    const basename_start = encoded_basename_start orelse
        return error.PathBasenameTooLong;
    const basename_bytes = encoded.items.len - basename_start;
    if (basename_bytes > max_encoded_bytes) return error.PathBasenameTooLong;

    if (encoded.items.len <= max_encoded_bytes) {
        return .{
            .bytes = try encoded.toOwnedSlice(alloc),
            .basename_start = basename_start,
            .source_truncated = false,
        };
    }

    const marker = "…";
    if (marker.len + basename_bytes > max_encoded_bytes) {
        return error.PathBasenameTooLong;
    }
    const suffix_budget = max_encoded_bytes - marker.len;
    var suffix_start: ?usize = null;
    for (boundaries.items) |boundary| {
        if (encoded.items.len - boundary <= suffix_budget) {
            suffix_start = boundary;
            break;
        }
    }
    const boundary = suffix_start orelse return error.PathBasenameTooLong;
    if (boundary > basename_start) return error.PathBasenameTooLong;
    // The marks of the last character the cut leaves out would join the
    // marker, so they stay out too; the basename keeps its own.
    const start = @min(display_width.zeroWidthMarksEnd(encoded.items, boundary), basename_start);

    const output = try alloc.alloc(
        u8,
        marker.len + encoded.items.len - start,
    );
    @memcpy(output[0..marker.len], marker);
    @memcpy(output[marker.len..], encoded.items[start..]);
    return .{
        .bytes = output,
        .basename_start = marker.len + basename_start - start,
        .source_truncated = true,
    };
}

pub fn suffixTerminalSafeByWidth(
    encoded: []const u8,
    max_width: usize,
) []const u8 {
    var width = display_width.visibleWidth(encoded);
    if (width <= max_width) return encoded;

    var start: usize = 0;
    while (start < encoded.len and width > max_width) {
        const token = terminalSafeEncodedToken(encoded[start..]);
        width -|= token.width;
        start += token.len;
    }
    // The marks of the last character the cut leaves out would join what the
    // caller draws before the kept end, so they stay out too.
    return encoded[display_width.zeroWidthMarksEnd(encoded, start)..];
}

pub noinline fn prefixTerminalSafeByWidth(
    encoded: []const u8,
    max_width: usize,
) []const u8 {
    if (max_width == 0) return "";
    var width: usize = 0;
    var end: usize = 0;
    while (end < encoded.len) {
        const token = terminalSafeEncodedToken(encoded[end..]);
        if (width +| token.width > max_width) break;
        width += token.width;
        end += token.len;
    }
    return encoded[0..end];
}

noinline fn terminalSafeEncodedToken(encoded: []const u8) struct { len: usize, width: usize } {
    if (terminalSafeEscapeLen(encoded)) |esc_len| {
        const tail = display_width.displayUnitAt(encoded, esc_len - 1);
        return .{ .len = (esc_len - 1) + tail.byte_len, .width = (esc_len - 1) + tail.cell_width };
    }
    const unit = display_width.displayUnitAt(encoded, 0);
    return .{ .len = unit.byte_len, .width = unit.cell_width };
}

fn terminalSafeEscapeLen(encoded: []const u8) ?usize {
    if (encoded.len >= 4 and
        encoded[0] == '\\' and
        encoded[1] == 'x' and
        std.ascii.isHex(encoded[2]) and
        std.ascii.isHex(encoded[3]))
    {
        return 4;
    }
    if (encoded.len >= 5 and
        encoded[0] == '\\' and
        encoded[1] == 'u' and
        encoded[2] == '{')
    {
        var index: usize = 3;
        var saw_hex = false;
        while (index < encoded.len and index < 12) : (index += 1) {
            if (encoded[index] == '}') {
                if (saw_hex) return index + 1;
                break;
            }
            if (!std.ascii.isHex(encoded[index])) break;
            saw_hex = true;
        }
    }
    return null;
}

/// Snaps `index` in valid-UTF-8 `encoded` out of any UTF-8 sequence or terminal-safe escape.
pub fn terminalSafeBoundary(encoded: []const u8, index: usize, dir: enum { backward, forward }) usize {
    const pos = if (dir == .backward) utf8BackwardBoundary(encoded, index) else utf8ForwardBoundary(encoded, index);
    var i = pos -| 11;
    while (i < pos) : (i += 1) {
        if (terminalSafeEscapeLen(encoded[i..])) |esc_len| {
            if (i + esc_len > pos) return if (dir == .backward) i else i + esc_len;
        }
    }
    return pos;
}

pub fn encodeTerminalSafe(
    alloc: std.mem.Allocator,
    raw: []const u8,
    max_encoded_bytes: usize,
) error{OutOfMemory}!EncodedText {
    const marker = "...";
    const marker_len = @min(marker.len, max_encoded_bytes);
    const content_limit = max_encoded_bytes - marker_len;
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(alloc);

    var marker_boundary: usize = 0;
    var truncated = false;
    var index: usize = 0;
    while (index < raw.len) {
        var token_buf: [12]u8 = undefined;
        const token = terminalSafeToken(raw, index, &token_buf);
        const next_len = std.math.add(usize, bytes.items.len, token.bytes.len) catch {
            truncated = true;
            break;
        };
        if (next_len > max_encoded_bytes) {
            truncated = true;
            break;
        }
        try bytes.appendSlice(alloc, token.bytes);
        index += token.source_len;
        if (next_len <= content_limit) marker_boundary = next_len;
    }
    if (truncated) {
        bytes.items.len = marker_boundary;
        try bytes.appendSlice(alloc, marker[0..marker_len]);
    }
    return .{
        .bytes = try bytes.toOwnedSlice(alloc),
        .truncated = truncated,
    };
}

/// Like `encodeTerminalSafe`, but first flattens every run of ASCII
/// whitespace (including line breaks and tabs) into a single space and trims
/// the ends, so multi-line human-readable text stays readable inside a
/// one-line summary. Non-whitespace control bytes and invalid UTF-8 still get
/// visible `\xNN` escapes.
pub fn encodeTerminalSafeInline(
    alloc: std.mem.Allocator,
    raw: []const u8,
    max_encoded_bytes: usize,
) error{OutOfMemory}!EncodedText {
    var flattened: std.ArrayList(u8) = .empty;
    defer flattened.deinit(alloc);
    var pending_space = false;
    for (raw) |byte| {
        if (std.ascii.isWhitespace(byte)) {
            pending_space = flattened.items.len > 0;
            continue;
        }
        if (pending_space) {
            try flattened.append(alloc, ' ');
            pending_space = false;
        }
        try flattened.append(alloc, byte);
    }
    return encodeTerminalSafe(alloc, flattened.items, max_encoded_bytes);
}

/// Like `encodeTerminalSafe`, except raw `\n`, `\r`, and `\t` stay literal so
/// multi-line tool output remains readable while NUL, other C0 controls, ESC,
/// DEL, C1 controls, non-printing/BIDI code points, and invalid UTF-8 still
/// become the exact escapes `terminalSafeToken` writes (RULES S8, RULES A7).
/// Caller owns `EncodedText.bytes`.
pub fn encodeTerminalSafePreservingWhitespace(
    alloc: std.mem.Allocator,
    raw: []const u8,
    max_encoded_bytes: usize,
) error{OutOfMemory}!EncodedText {
    const marker = "...";
    const marker_len = @min(marker.len, max_encoded_bytes);
    const content_limit = max_encoded_bytes - marker_len;
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(alloc);

    var marker_boundary: usize = 0;
    var truncated = false;
    var index: usize = 0;
    while (index < raw.len) {
        var token_buf: [12]u8 = undefined;
        const token: TerminalSafeToken = switch (raw[index]) {
            '\n', '\r', '\t' => .{ .source_len = 1, .bytes = raw[index .. index + 1] },
            else => terminalSafeToken(raw, index, &token_buf),
        };
        const next_len = std.math.add(usize, bytes.items.len, token.bytes.len) catch {
            truncated = true;
            break;
        };
        if (next_len > max_encoded_bytes) {
            truncated = true;
            break;
        }
        try bytes.appendSlice(alloc, token.bytes);
        index += token.source_len;
        if (next_len <= content_limit) marker_boundary = next_len;
    }
    if (truncated) {
        bytes.items.len = marker_boundary;
        try bytes.appendSlice(alloc, marker[0..marker_len]);
    }
    return .{
        .bytes = try bytes.toOwnedSlice(alloc),
        .truncated = truncated,
    };
}

test "encodeTerminalSafePreservingWhitespace preserves CR LF TAB while matching encodeTerminalSafe on controls and invalid UTF-8" {
    const alloc = std.testing.allocator;
    const raw = "line1\n\tcol\r\n\x00\x01\x1b[31m\x7f\xc2\x9b\u{061c}\u{202e}\u{feff}\u{e0041}\u{e0100}\xff\xc3caf\xc3\xa9";
    var encoded = try encodeTerminalSafePreservingWhitespace(alloc, raw, std.math.maxInt(usize));
    defer encoded.deinit(alloc);
    try std.testing.expect(!encoded.truncated);
    try std.testing.expectEqualStrings(
        "line1\n\tcol\r\n\\x00\\x01\\x1b[31m\\x7f\\u{009b}\\u{061c}\\u{202e}\\u{feff}\\u{e0041}\\u{e0100}\\xff\\xc3caf\xc3\xa9",
        encoded.bytes,
    );

    const no_ws = "\x00\x07\x1b]0;title\x07\x7f\xc2\x85\u{200b}\u{202e}\u{2066}\xff\xfeok";
    var a = try encodeTerminalSafePreservingWhitespace(alloc, no_ws, std.math.maxInt(usize));
    defer a.deinit(alloc);
    var b = try encodeTerminalSafe(alloc, no_ws, std.math.maxInt(usize));
    defer b.deinit(alloc);
    try std.testing.expectEqualStrings(b.bytes, a.bytes);

    var tight = try encodeTerminalSafePreservingWhitespace(alloc, "a\n\x1bb", 6);
    defer tight.deinit(alloc);
    try std.testing.expectEqualStrings("a\n...", tight.bytes);
    try std.testing.expect(tight.truncated);

    var exact = try encodeTerminalSafePreservingWhitespace(alloc, "a\n\x1b", 6);
    defer exact.deinit(alloc);
    try std.testing.expectEqualStrings("a\n\\x1b", exact.bytes);
    try std.testing.expect(!exact.truncated);
}

test "terminalSafeBoundary snaps out of UTF-8 sequences and terminal-safe escapes" {
    for ([_]usize{ 0, 1, 5 }) |i| {
        try std.testing.expectEqual(@as(usize, 0), terminalSafeBoundary("", i, .backward));
        try std.testing.expectEqual(@as(usize, 0), terminalSafeBoundary("", i, .forward));
    }
    try std.testing.expectEqual(@as(usize, 3), terminalSafeBoundary("abc", 99, .backward));
    try std.testing.expectEqual(@as(usize, 3), terminalSafeBoundary("abc", 99, .forward));

    const utf8 = "a\u{00e9}\u{2603}\u{1f600}z";
    const utf8_expected = [_][2]usize{
        .{ 0, 0 },   .{ 1, 1 },  .{ 1, 3 },   .{ 3, 3 },
        .{ 3, 6 },   .{ 3, 6 },  .{ 6, 6 },   .{ 6, 10 },
        .{ 6, 10 },  .{ 6, 10 }, .{ 10, 10 }, .{ 11, 11 },
        .{ 11, 11 },
    };
    for (utf8_expected, 0..) |pair, i| {
        try std.testing.expectEqual(pair[0], terminalSafeBoundary(utf8, i, .backward));
        try std.testing.expectEqual(pair[1], terminalSafeBoundary(utf8, i, .forward));
    }

    for ([_]struct { text: []const u8, start: usize, end: usize }{
        .{ .text = "a\\x1bb", .start = 1, .end = 5 },
        .{ .text = "a\\u{202e}b", .start = 1, .end = 9 },
        .{ .text = "a\\u{10ffff}b", .start = 1, .end = 11 },
        .{ .text = "a\\u{12345678}b", .start = 1, .end = 13 },
    }) |case| {
        for (0..case.text.len + 1) |i| {
            const exp_b = if (case.start < i and i < case.end) case.start else i;
            const exp_f = if (case.start < i and i < case.end) case.end else i;
            try std.testing.expectEqual(exp_b, terminalSafeBoundary(case.text, i, .backward));
            try std.testing.expectEqual(exp_f, terminalSafeBoundary(case.text, i, .forward));
        }
    }

    const adj = "\\x00\\x1b\\u{009b}\\u{e0041}";
    const adj_spans = [_][2]usize{ .{ 0, 4 }, .{ 4, 8 }, .{ 8, 16 }, .{ 16, 25 } };
    for (adj_spans) |sp| {
        try std.testing.expectEqual(sp[0], terminalSafeBoundary(adj, sp[0], .backward));
        try std.testing.expectEqual(sp[0], terminalSafeBoundary(adj, sp[0], .forward));
        for (sp[0] + 1..sp[1]) |i| {
            try std.testing.expectEqual(sp[0], terminalSafeBoundary(adj, i, .backward));
            try std.testing.expectEqual(sp[1], terminalSafeBoundary(adj, i, .forward));
        }
    }

    const double_slash = "\\\\x1b";
    try std.testing.expectEqual(@as(usize, 0), terminalSafeBoundary(double_slash, 0, .backward));
    try std.testing.expectEqual(@as(usize, 1), terminalSafeBoundary(double_slash, 1, .backward));
    try std.testing.expectEqual(@as(usize, 1), terminalSafeBoundary(double_slash, 1, .forward));
    for (2..5) |i| {
        try std.testing.expectEqual(@as(usize, 1), terminalSafeBoundary(double_slash, i, .backward));
        try std.testing.expectEqual(@as(usize, 5), terminalSafeBoundary(double_slash, i, .forward));
    }

    for ([_][]const u8{ "\\xZZ", "\\x1", "\\u{}", "\\u{12g4}", "\\u1234", "\\n", "\\u{123456789}" }) |non_esc| {
        for (0..non_esc.len + 1) |i| {
            try std.testing.expectEqual(i, terminalSafeBoundary(non_esc, i, .backward));
            try std.testing.expectEqual(i, terminalSafeBoundary(non_esc, i, .forward));
        }
    }
}

test "terminalSafeBoundary fixed-seed property: idempotent, monotonic, and never splits escapes or UTF-8" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x9e3779b1);
    const rng = prng.random();
    const parts = [_][]const u8{
        "a",          "0",           "\\",            "x",              "u",
        "{",          "}",           "f",             "\\x00",          "\\x1b",
        "\\xff",      "\\xZZ",       "\\u{0}",        "\\u{009b}",      "\\u{202e}",
        "\\u{e0041}", "\\u{10ffff}", "\\u{12345678}", "\\u{123456789}", "\\u{}",
        "\n",         "\t",          "\u{00e9}",      "\u{2603}",       "\u{1f600}",
    };

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    for (0..300) |_| {
        buf.clearRetainingCapacity();
        const count = rng.intRangeAtMost(usize, 0, 24);
        for (0..count) |_| try buf.appendSlice(alloc, parts[rng.uintLessThan(usize, parts.len)]);
        const s = buf.items;
        var prev_b: usize = 0;
        var prev_f: usize = 0;
        for (0..s.len + 3) |i| {
            const clamped = @min(i, s.len);
            const b = terminalSafeBoundary(s, i, .backward);
            const f = terminalSafeBoundary(s, i, .forward);
            try std.testing.expect(b <= clamped and clamped <= f and f <= s.len);
            if (i > 0) {
                try std.testing.expect(b >= prev_b);
                try std.testing.expect(f >= prev_f);
            }
            prev_b = b;
            prev_f = f;
            try std.testing.expectEqual(b, terminalSafeBoundary(s, b, .backward));
            try std.testing.expectEqual(b, terminalSafeBoundary(s, b, .forward));
            try std.testing.expectEqual(f, terminalSafeBoundary(s, f, .backward));
            try std.testing.expectEqual(f, terminalSafeBoundary(s, f, .forward));
            for ([_]usize{ b, f }) |pos| {
                if (pos < s.len) try std.testing.expect((s[pos] & 0b1100_0000) != 0b1000_0000);
                var k: usize = 0;
                while (k < s.len) : (k += 1) {
                    if (terminalSafeEscapeLen(s[k..])) |esc_len| {
                        try std.testing.expect(!(k < pos and pos < k + esc_len));
                    }
                }
            }
        }
    }
}

const terminal_safe_whitespace_fuzz_bytes = 600;

test "encodeTerminalSafePreservingWhitespace stays bounded, valid UTF-8, and terminal-safe except for CR LF TAB on fuzzed bytes" {
    const fuzz_seed = @import("fuzz_seed");
    try std.testing.fuzz({}, fuzzEncodeTerminalSafeWhitespace, .{
        .corpus = &(fuzz_seed.slicesThen(.{
            "",
            "a\nb\tc\r\n\x00\x1b\xff",
            "\xc2\x9b\u{202e}\u{e0041}\u{e0100}",
        }, &.{
            &.{.{ .int = 0 }},
            &.{.{ .int = 5 }},
            &.{.{ .int = terminal_safe_whitespace_fuzz_bytes * 2 }},
        }) ++ @import("fuzz_corpus").encode_terminal_safe_whitespace.*),
    });
}

test "every saved input of the encode_terminal_safe_whitespace fuzz target is a valid slice followed by a read bound" {
    const fuzz_seed = @import("fuzz_seed");
    const saved = @import("fuzz_corpus").encode_terminal_safe_whitespace;
    try fuzz_seed.expectSavedSlicesWithin(saved, terminal_safe_whitespace_fuzz_bytes);
    try fuzz_seed.expectSeedsReadWhole({}, fuzzEncodeTerminalSafeWhitespace, saved);
}

fn fuzzEncodeTerminalSafeWhitespace(_: void, smith: *std.testing.Smith) !void {
    var input_buffer: [terminal_safe_whitespace_fuzz_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&input_buffer));
    const raw = input_buffer[0..len];
    const max_bytes: usize = @intCast(smith.valueRangeAtMost(u16, 0, terminal_safe_whitespace_fuzz_bytes * 2));

    var encoded = try encodeTerminalSafePreservingWhitespace(std.testing.allocator, raw, max_bytes);
    defer encoded.deinit(std.testing.allocator);

    try std.testing.expect(encoded.bytes.len <= max_bytes);
    try std.testing.expect(std.unicode.utf8ValidateSlice(encoded.bytes));
    var index: usize = 0;
    while (index < encoded.bytes.len) {
        switch (encoded.bytes[index]) {
            '\n', '\r', '\t' => {
                index += 1;
                continue;
            },
            else => {},
        }
        var token_buf: [12]u8 = undefined;
        const token = terminalSafeToken(encoded.bytes, index, &token_buf);
        try std.testing.expectEqual(token.source_len, token.bytes.len);
        try std.testing.expect(std.mem.eql(u8, encoded.bytes[index .. index + token.source_len], token.bytes));
        index += token.source_len;
    }

    if (std.mem.findAny(u8, raw, "\n\r\t") == null) {
        var baseline = try encodeTerminalSafe(std.testing.allocator, raw, max_bytes);
        defer baseline.deinit(std.testing.allocator);
        try std.testing.expectEqual(baseline.truncated, encoded.truncated);
        try std.testing.expectEqualStrings(baseline.bytes, encoded.bytes);
    }

    var twice = try encodeTerminalSafePreservingWhitespace(std.testing.allocator, encoded.bytes, max_bytes);
    defer twice.deinit(std.testing.allocator);
    try std.testing.expect(!twice.truncated);
    try std.testing.expectEqualStrings(encoded.bytes, twice.bytes);
}

/// `raw` as a `{f}` format argument, written with the visible escapes
/// `encodeTerminalSafe` uses, without allocating or shortening it. Messages
/// use it to quote a word from the command line, the environment, or a file,
/// so the terminal shows the word instead of acting on its escape sequences.
pub fn terminalSafe(raw: []const u8) TerminalSafe {
    return .{ .raw = raw };
}

const TerminalSafe = struct {
    raw: []const u8,

    pub noinline fn format(self: TerminalSafe, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        var index: usize = 0;
        while (index < self.raw.len) {
            var token_buf: [12]u8 = undefined;
            const token = terminalSafeToken(self.raw, index, &token_buf);
            try writer.writeAll(token.bytes);
            index += token.source_len;
        }
    }
};

/// Writes `raw` into `out` as `terminalSafe` does, in whole escapes only,
/// and stops before the first one that does not fit. Returns the written
/// part of `out`.
pub fn writeTerminalSafePrefix(out: []u8, raw: []const u8) []const u8 {
    var written: usize = 0;
    var index: usize = 0;
    while (index < raw.len) {
        var token_buf: [12]u8 = undefined;
        const token = terminalSafeToken(raw, index, &token_buf);
        if (token.bytes.len > out.len - written) break;
        @memcpy(out[written..][0..token.bytes.len], token.bytes);
        written += token.bytes.len;
        index += token.source_len;
    }
    return out[0..written];
}

test "a terminal-safe prefix keeps whole escapes and characters and stops at the first that does not fit" {
    var roomy: [32]u8 = undefined;
    try std.testing.expectEqualStrings("ab\\x1b\\x1bc", writeTerminalSafePrefix(&roomy, "ab\x1b\x1bc"));
    var short: [9]u8 = undefined;
    try std.testing.expectEqualStrings("ab\\x1b", writeTerminalSafePrefix(&short, "ab\x1b\x1bc"));
    var exact: [3]u8 = undefined;
    try std.testing.expectEqualStrings("a\xc3\xa9", writeTerminalSafePrefix(&exact, "a\xc3\xa9"));
    var tight: [2]u8 = undefined;
    try std.testing.expectEqualStrings("a", writeTerminalSafePrefix(&tight, "a\xc3\xa9"));
    var none: [0]u8 = undefined;
    try std.testing.expectEqualStrings("", writeTerminalSafePrefix(&none, "a"));
}

test "terminalSafe writes what encodeTerminalSafe returns" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "plain --model", "dark\x1b]0;owned\x07\x1b[2J", "tab\there\r\n", "caf\xc3\xa9 \xff\xfe", "\x7f\xc2\x9b" }) |raw| {
        var encoded = try encodeTerminalSafe(alloc, raw, std.math.maxInt(usize));
        defer encoded.deinit(alloc);
        const formatted = try alloc.print("{f}", .{terminalSafe(raw)});
        defer alloc.free(formatted);
        try std.testing.expectEqualStrings(encoded.bytes, formatted);
        try std.testing.expect(isTerminalSafe(formatted));
    }
}

/// Appends one line of file text ready to draw. Tabs stay, since they only
/// move along the row, and a trailing carriage return from a CRLF line ending
/// is dropped. Every other control byte, C1 control, and invalid UTF-8 byte
/// becomes the visible escape `encodeTerminalSafe` writes, so the terminal
/// never acts on the file's own sequences.
pub fn appendTerminalSafeLine(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(u8),
    raw: []const u8,
) error{OutOfMemory}!void {
    const line = if (raw.len > 0 and raw[raw.len - 1] == '\r') raw[0 .. raw.len - 1] else raw;
    var index: usize = 0;
    while (index < line.len) {
        if (line[index] == '\t') {
            try out.append(alloc, '\t');
            index += 1;
            continue;
        }
        var token_buf: [12]u8 = undefined;
        const token = terminalSafeToken(line, index, &token_buf);
        try out.appendSlice(alloc, token.bytes);
        index += token.source_len;
    }
}

/// Points `slot`, an optional text its owner frees, at a copy of `value`,
/// and frees the text it held. It copies first, so when the copy fails the
/// slot keeps its old text, and its owner frees that text once.
pub fn replaceOwned(alloc: std.mem.Allocator, slot: anytype, value: []const u8) error{OutOfMemory}!void {
    const copy = try alloc.dupe(u8, value);
    if (slot.*) |old| alloc.free(old);
    slot.* = copy;
}

fn replaceOwnedForAllocationFailures(alloc: std.mem.Allocator) !void {
    var slot: ?[]const u8 = try alloc.dupe(u8, "old");
    defer if (slot) |text| alloc.free(text);
    try replaceOwned(alloc, &slot, "new");
    try std.testing.expectEqualStrings("new", slot.?);
}

test "replaceOwned keeps the old text when its copy fails, so the owner frees it once" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, replaceOwnedForAllocationFailures, .{});
    var slot: ?[]u8 = null;
    try replaceOwned(std.testing.allocator, &slot, "first");
    defer std.testing.allocator.free(slot.?);
    try std.testing.expectEqualStrings("first", slot.?);
}

/// A copy of `raw` that is valid UTF-8. Each byte outside a valid sequence
/// becomes the `\xNN` escape `encodeTerminalSafe` writes for it; everything
/// else, control bytes included, is kept for the renderer to handle. Caller
/// owns the result.
pub fn dupeValidUtf8(alloc: std.mem.Allocator, raw: []const u8) error{OutOfMemory}![]u8 {
    if (std.unicode.utf8ValidateSlice(raw)) return alloc.dupe(u8, raw);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var index: usize = 0;
    while (index < raw.len) {
        const sequence_len = validUtf8SequenceLength(raw, index) orelse {
            var buf: [12]u8 = undefined;
            try out.appendSlice(alloc, writeByteEscape(&buf, raw[index]));
            index += 1;
            continue;
        };
        try out.appendSlice(alloc, raw[index .. index + sequence_len]);
        index += sequence_len;
    }
    return out.toOwnedSlice(alloc);
}

/// The length of the valid UTF-8 sequence at `index`, or null when the byte
/// there does not start one, by the same rule `terminalSafeToken` applies.
fn validUtf8SequenceLength(raw: []const u8, index: usize) ?usize {
    if (raw[index] < 0x80) return 1;
    const sequence_len = std.unicode.utf8ByteSequenceLength(raw[index]) catch return null;
    if (index + sequence_len > raw.len) return null;
    _ = display_width.decodeUtf8Sequence(raw[index .. index + sequence_len]) catch return null;
    return sequence_len;
}

/// The most bytes of one UTF-8 sequence a buffer can end partway through. A
/// sequence is at most four bytes, so only the last three can start one that
/// the buffer cut short.
pub const max_incomplete_utf8_tail = 3;

/// Number of bytes at the end of `bytes` that start a UTF-8 sequence the buffer
/// cut short, at most `max_incomplete_utf8_tail`. A byte that never starts a
/// sequence, and a buffer that ends in continuation bytes alone, have none.
pub fn incompleteUtf8Tail(bytes: []const u8) usize {
    var back: usize = 1;
    while (back <= @min(max_incomplete_utf8_tail, bytes.len)) : (back += 1) {
        const byte = bytes[bytes.len - back];
        if (byte & 0b1100_0000 == 0b1000_0000) continue;
        const needed = std.unicode.utf8ByteSequenceLength(byte) catch return 0;
        return if (needed > back) back else 0;
    }
    return 0;
}

/// Returns true when `raw` is valid printable terminal text and
/// `encodeTerminalSafe` would preserve it byte-for-byte.
pub fn isTerminalSafe(raw: []const u8) bool {
    var index: usize = 0;
    while (index < raw.len) {
        var token_buf: [12]u8 = undefined;
        const token = terminalSafeToken(raw, index, &token_buf);
        if (token.source_len != token.bytes.len) return false;
        if (!std.mem.eql(u8, raw[index .. index + token.source_len], token.bytes)) return false;
        index += token.source_len;
    }
    return true;
}

/// Returns true when `raw` draws as it is under `appendTerminalSafeText`:
/// line breaks and tabs are its only control bytes, and the rest is valid
/// UTF-8 with no C1 or bidirectional formatting control.
pub fn isTerminalSafeText(raw: []const u8) bool {
    var index: usize = 0;
    while (index < raw.len) {
        if (raw[index] == '\n' or raw[index] == '\t') {
            index += 1;
            continue;
        }
        var token_buf: [12]u8 = undefined;
        const token = escapedToken(raw, index, &token_buf, .controls);
        if (token.source_len != token.bytes.len) return false;
        if (!std.mem.eql(u8, raw[index .. index + token.source_len], token.bytes)) return false;
        index += token.source_len;
    }
    return true;
}

/// Appends prose of any number of lines, such as a prompt or a model's reply,
/// ready to draw: line breaks and tabs stay, a carriage return before a line
/// break is dropped, and every other control byte, C1 control, bidirectional
/// formatting control (U+202A to U+202E, U+2066 to U+2069), and invalid UTF-8
/// byte becomes the visible escape `encodeTerminalSafe` writes. Unlike
/// `appendTerminalSafeLine`, it keeps zero-width joiners, direction marks
/// (U+061C, U+200E, U+200F), and other invisible format characters that emoji
/// sequences and some scripts need.
pub fn appendTerminalSafeText(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(u8),
    raw: []const u8,
) error{OutOfMemory}!void {
    out.print(alloc, "{f}", .{terminalSafeText(raw)}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
    };
}

/// Appends `raw` for a layout that gives a control no cell and an invalid
/// UTF-8 byte one, such as the composer's: every C0 control, DEL, and C1
/// control is left out, and each invalid byte becomes U+FFFD. So nothing in
/// it can start a terminal escape, and every column stays where the layout
/// put it. The text itself, such as the draft fx sends, keeps every byte.
pub fn appendWithoutControls(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(u8),
    raw: []const u8,
) error{OutOfMemory}!void {
    var index: usize = 0;
    while (index < raw.len) {
        const drawn = drawnCodepoint(raw, index);
        try out.appendSlice(alloc, drawn.bytes);
        index += drawn.source_len;
    }
}

/// `appendWithoutControls` to a writer.
pub fn writeWithoutControls(writer: *std.Io.Writer, raw: []const u8) std.Io.Writer.Error!void {
    var index: usize = 0;
    while (index < raw.len) {
        const drawn = drawnCodepoint(raw, index);
        try writer.writeAll(drawn.bytes);
        index += drawn.source_len;
    }
}

/// `appendWithoutControls` as an owned copy, for text that is measured and
/// cut before it is drawn. Caller owns it.
pub fn dupeWithoutControls(alloc: std.mem.Allocator, raw: []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try appendWithoutControls(alloc, &out, raw);
    return out.toOwnedSlice(alloc);
}

const DrawnCodepoint = struct { bytes: []const u8, source_len: usize };

fn drawnCodepoint(raw: []const u8, index: usize) DrawnCodepoint {
    const rune = display_width.decodeNextRune(raw, index);
    const bytes = raw[index .. index + rune.len];
    if (rune.codepoint < 0x20 or rune.codepoint == 0x7F or isC1Control(rune.codepoint)) {
        return .{ .bytes = "", .source_len = rune.len };
    }
    if (rune.codepoint == replacement_character and bytes.len == 1) {
        return .{ .bytes = "\u{fffd}", .source_len = 1 };
    }
    return .{ .bytes = bytes, .source_len = rune.len };
}

const replacement_character: u21 = 0xFFFD;

test "text drawn without controls keeps its columns and starts no escape" {
    const alloc = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try appendWithoutControls(alloc, &out, "pre\u{85}\x1b[31m\x7f\u{9b}2Jpost\xff\xc2 \u{fffd}é\u{301}");
    try std.testing.expectEqualStrings("pre[31m2Jpost\u{fffd}\u{fffd} \u{fffd}é\u{301}", out.items);
}

test "text drawn without controls keeps the edges of each control range" {
    const alloc = std.testing.allocator;
    const Case = struct { raw: []const u8, drawn: []const u8 };
    const cases = [_]Case{
        .{ .raw = "", .drawn = "" },
        .{ .raw = "\x00a\x1f", .drawn = "a" },
        .{ .raw = " ~", .drawn = " ~" },
        .{ .raw = "~\x7f", .drawn = "~" },
        .{ .raw = "\u{80}x\u{9f}", .drawn = "x" },
        .{ .raw = "\u{a0}\u{a1}", .drawn = "\u{a0}\u{a1}" },
        .{ .raw = "a\xe2\x82", .drawn = "a\u{fffd}\u{fffd}" },
        .{ .raw = "\xc2", .drawn = "\u{fffd}" },
        .{ .raw = "漢\u{85}é\u{301}🙂", .drawn = "漢é\u{301}🙂" },
    };
    for (cases) |case| {
        const drawn = try dupeWithoutControls(alloc, case.raw);
        defer alloc.free(drawn);
        try std.testing.expectEqualStrings(case.drawn, drawn);

        var buffer: [64]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        try writeWithoutControls(&writer, case.raw);
        try std.testing.expectEqualStrings(case.drawn, writer.buffered());
    }
}

test "text drawn without controls is valid UTF-8 with no control on any bytes" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5294);
    const random = prng.random();
    var raw: [48]u8 = undefined;
    for (0..20_000) |_| {
        const len = random.uintAtMost(usize, raw.len);
        random.bytes(raw[0..len]);
        const drawn = try dupeWithoutControls(alloc, raw[0..len]);
        defer alloc.free(drawn);
        try std.testing.expect(std.unicode.utf8ValidateSlice(drawn));
        var view = std.unicode.Utf8View.initUnchecked(drawn).iterator();
        while (view.nextCodepoint()) |codepoint| {
            try std.testing.expect(codepoint >= 0x20 and !(codepoint >= 0x7F and codepoint < 0xA0));
        }
    }
}

/// `appendTerminalSafeText` as an owned copy, for outside text that goes
/// into a notice, such as a saved session's title. Caller owns it.
pub fn dupeTerminalSafeText(alloc: std.mem.Allocator, raw: []const u8) error{OutOfMemory}![]u8 {
    return alloc.print("{f}", .{terminalSafeText(raw)});
}

/// `raw` as a `{f}` format argument, written as `appendTerminalSafeText`
/// appends it.
pub fn terminalSafeText(raw: []const u8) TerminalSafeText {
    return .{ .raw = raw, .one_line = false };
}

/// As `terminalSafeText`, for a field of one line, such as a file name in a
/// report: a line break or tab shows as its escape too, so it cannot start a
/// line that looks like the report's own.
pub fn terminalSafeTextLine(raw: []const u8) TerminalSafeText {
    return .{ .raw = raw, .one_line = true };
}

const TerminalSafeText = struct {
    raw: []const u8,
    one_line: bool,

    pub fn format(self: TerminalSafeText, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const raw = self.raw;
        var index: usize = 0;
        while (index < raw.len) {
            const byte = raw[index];
            if (!self.one_line and (byte == '\n' or byte == '\t')) {
                try writer.writeByte(byte);
                index += 1;
                continue;
            }
            if (!self.one_line and byte == '\r' and index + 1 < raw.len and raw[index + 1] == '\n') {
                index += 1;
                continue;
            }
            var token_buf: [12]u8 = undefined;
            const token = escapedToken(raw, index, &token_buf, .controls);
            try writer.writeAll(token.bytes);
            index += token.source_len;
        }
    }
};

test "a terminal-safe copy shows controls as escapes and keeps emoji joiners" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { raw: []const u8, text: []const u8, line: []const u8 }{
        .{ .raw = "", .text = "", .line = "" },
        .{ .raw = "a\x1b[31mb\x07", .text = "a\\x1b[31mb\\x07", .line = "a\\x1b[31mb\\x07" },
        .{ .raw = "c1 \xc2\x9b2J", .text = "c1 \\u{009b}2J", .line = "c1 \\u{009b}2J" },
        .{ .raw = "one\r\ntwo\tthree", .text = "one\ntwo\tthree", .line = "one\\x0d\\x0atwo\\x09three" },
        .{ .raw = "bad \xff end", .text = "bad \\xff end", .line = "bad \\xff end" },
        .{ .raw = "team \u{1f469}\u{200d}\u{1f4bb}", .text = "team \u{1f469}\u{200d}\u{1f4bb}", .line = "team \u{1f469}\u{200d}\u{1f4bb}" },
    };
    for (cases) |case| {
        const text = try dupeTerminalSafeText(alloc, case.raw);
        defer alloc.free(text);
        try std.testing.expectEqualStrings(case.text, text);
        const line = try alloc.print("{f}", .{terminalSafeTextLine(case.raw)});
        defer alloc.free(line);
        try std.testing.expectEqualStrings(case.line, line);
    }
}

test "terminal-safe text keeps its lines and tabs and shows every other control as an escape" {
    const alloc = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try appendTerminalSafeText(alloc, &out, "one\ttab\r\ntwo \x1b]2;pwned\x07 \xc2\x9b2J caf\xc3\xa9 \xff");
    try std.testing.expectEqualStrings("one\ttab\ntwo \\x1b]2;pwned\\x07 \\u{009b}2J caf\xc3\xa9 \\xff", out.items);
    try std.testing.expect(isTerminalSafeText(out.items));

    try std.testing.expect(isTerminalSafeText("one\ttwo\nthree caf\xc3\xa9"));

    // A joined emoji, a zero-width non-joiner, directional marks, and RTL/CJK text stay.
    const joined = "team \u{1f469}\u{200d}\u{1f4bb} \u{200c}\u{061c}\u{200e}\u{200f} \u{0645}\u{0631}\u{062d}\u{0628}\u{0627} \u{05e9}\u{05dc}\u{05d5}\u{05dd} \u{65e5}\u{672c}\u{8a9e}";
    try std.testing.expect(isTerminalSafeText(joined));
    out.clearRetainingCapacity();
    try appendTerminalSafeText(alloc, &out, joined);
    try std.testing.expectEqualStrings(joined, out.items);
    for ([_][]const u8{ "a\x1bb", "a\xc2\x9bb", "a\r\nb", "a\x7fb", "a\xffb", "a\u{202e}b", "a\u{2066}b" }) |raw| {
        try std.testing.expect(!isTerminalSafeText(raw));
    }
}

test "terminal-safe text escapes bidirectional formatting controls and keeps directional marks" {
    const alloc = std.testing.allocator;
    const raw = "a\u{061c}b\u{200e}\u{200f}c\u{202a}\u{202b}\u{202c}\u{202d}\u{202e}d\u{2066}\u{2067}\u{2068}\u{2069}e";
    const escaped = "a\u{061c}b\u{200e}\u{200f}c\\u{202a}\\u{202b}\\u{202c}\\u{202d}\\u{202e}d\\u{2066}\\u{2067}\\u{2068}\\u{2069}e";
    try std.testing.expect(!isTerminalSafeText(raw));
    for ([_][]const u8{ "\u{202a}", "\u{202b}", "\u{202c}", "\u{202d}", "\u{202e}", "\u{2066}", "\u{2067}", "\u{2068}", "\u{2069}" }) |ctrl| {
        try std.testing.expect(!isTerminalSafeText(ctrl));
        try std.testing.expect(!isTerminalSafe(ctrl));
    }
    for ([_][]const u8{ "\u{061c}", "\u{200e}", "\u{200f}" }) |mark| {
        try std.testing.expect(isTerminalSafeText(mark));
        try std.testing.expect(!isTerminalSafe(mark));
    }
    const text = try dupeTerminalSafeText(alloc, raw);
    defer alloc.free(text);
    try std.testing.expectEqualStrings(escaped, text);
    try std.testing.expect(isTerminalSafeText(text));

    const line = try alloc.print("{f}", .{terminalSafeTextLine(raw)});
    defer alloc.free(line);
    try std.testing.expectEqualStrings(escaped, line);

    const kept = "\u{061b}\u{061c}\u{061d}\u{200b}\u{200c}\u{200d}\u{200e}\u{200f}\u{2010}\u{2029}\u{202f}\u{2065}\u{206a} \u{1f469}\u{200d}\u{1f4bb} \u{0645}\u{0631}\u{062d}\u{0628}\u{0627} \u{05e9}\u{05dc}\u{05d5}\u{05dd}";
    try std.testing.expect(isTerminalSafeText(kept));
    const kept_text = try dupeTerminalSafeText(alloc, kept);
    defer alloc.free(kept_text);
    try std.testing.expectEqualStrings(kept, kept_text);
}

test "seeded fuzz appendTerminalSafeText escapes all bidi formatting controls and preserves directional marks" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x7460_f022);
    const rng = prng.random();
    const tokens = [_][]const u8{
        "a",        "Z",        "0",        " ",        "\t",        "\n",
        "\r\n",     "\r",       "\x1b",     "\u{009b}", "\u{061c}",  "\u{200b}",
        "\u{200c}", "\u{200d}", "\u{200e}", "\u{200f}", "\u{202a}",  "\u{202b}",
        "\u{202c}", "\u{202d}", "\u{202e}", "\u{2066}", "\u{2067}",  "\u{2068}",
        "\u{2069}", "\u{0645}", "\u{05e9}", "\u{65e5}", "\u{1f469}", "&#x202e;",
        "\xff",
    };
    const forbidden = [_][]const u8{
        "\u{202a}", "\u{202b}", "\u{202c}", "\u{202d}", "\u{202e}",
        "\u{2066}", "\u{2067}", "\u{2068}", "\u{2069}",
    };

    for (0..1000) |_| {
        var raw: std.ArrayList(u8) = .empty;
        defer raw.deinit(alloc);
        var has_forbidden = false;
        const n = rng.intRangeAtMost(usize, 0, 24);
        for (0..n) |_| {
            const tok = tokens[rng.uintLessThan(usize, tokens.len)];
            try raw.appendSlice(alloc, tok);
            for (forbidden) |f| {
                if (std.mem.eql(u8, tok, f)) has_forbidden = true;
            }
        }
        if (has_forbidden) try std.testing.expect(!isTerminalSafeText(raw.items));
        const safe = try dupeTerminalSafeText(alloc, raw.items);
        defer alloc.free(safe);
        try std.testing.expect(isTerminalSafeText(safe));
        for (forbidden) |f| {
            try std.testing.expect(std.mem.find(u8, safe, f) == null);
        }
        // Idempotent: encoding an already terminal-safe string returns it unchanged.
        const again = try dupeTerminalSafeText(alloc, safe);
        defer alloc.free(again);
        try std.testing.expectEqualStrings(safe, again);
    }
}

/// Returns true when `url` can be an OSC 8 link target as it is: printable
/// ASCII with no space, so nothing in it can end the sequence. Show any other
/// address as text instead.
pub fn isLinkTarget(url: []const u8) bool {
    if (url.len == 0) return false;
    for (url) |c| if (c <= ' ' or c >= 0x7f) return false;
    return true;
}

test "a link target is printable ASCII with no space" {
    try std.testing.expect(isLinkTarget("https://mcp.example.com/authorize?state=a%20b&x=1#y"));
    for ([_][]const u8{ "", "https://h/a b", "https://h/a\x1b\\\x1b]8;;evil", "https://h/a\x07", "https://h/\xc3\xa9", "https://h/\x7f" }) |odd| {
        try std.testing.expect(!isLinkTarget(odd));
    }
}

pub fn terminalSafeVisibleWidth(raw: []const u8) usize {
    var width: usize = 0;
    var index: usize = 0;
    while (index < raw.len) {
        var token_buf: [12]u8 = undefined;
        const token = terminalSafeToken(raw, index, &token_buf);
        width += display_width.visibleWidth(token.bytes);
        index += token.source_len;
    }
    return width;
}

/// `text` when it fits in `max_len` columns. Otherwise the characters that
/// fit in `max_len - 3` columns and "...", written to `buf`. When those
/// characters and "..." are longer than `buf`, as wide characters can be,
/// whole characters come off the end until they fit, so the label never
/// ends inside a character and keeps its "...". A `max_len` too small for
/// "..." returns a prefix of `text`.
pub fn clippedLabel(buf: []u8, text: []const u8, max_len: usize) []const u8 {
    if (buf.len == 0 or max_len == 0) return "";
    if (display_width.visibleWidth(text) <= max_len) return text;

    const keep_limit = if (max_len > 3) max_len - 3 else 0;
    const prefix = display_width.prefixByWidth(text, keep_limit);
    if (prefix.len == 0) return display_width.prefixByWidth(text, max_len);

    const keep = wholeCharactersLen(prefix, if (buf.len > 3) buf.len - 3 else buf.len);
    @memcpy(buf[0..keep], prefix[0..keep]);
    if (keep + 3 <= buf.len) {
        @memcpy(buf[keep .. keep + 3], "...");
        return buf[0 .. keep + 3];
    }
    return buf[0..keep];
}

/// Encodes `raw` with `encodeTerminalSafe` to at most `max_bytes` bytes (scanning
/// `O(@min(raw.len, max_bytes))`) and clips the result to at most `max_cols`
/// display columns with "...", never splitting a terminal-safe escape or display
/// unit. The caller owns the returned slice and must free it with `alloc`.
pub noinline fn encodeTerminalSafeLabel(
    alloc: std.mem.Allocator,
    raw: []const u8,
    max_bytes: usize,
    max_cols: usize,
) error{OutOfMemory}![]u8 {
    if (max_bytes == 0 or max_cols == 0) return alloc.dupe(u8, "");
    var encoded = try encodeTerminalSafe(alloc, raw, max_bytes);
    errdefer encoded.deinit(alloc);
    if (display_width.visibleWidth(encoded.bytes) <= max_cols) return encoded.bytes;
    const out = if (max_cols <= 3)
        try alloc.dupe(u8, prefixTerminalSafeByWidth(encoded.bytes, max_cols))
    else blk: {
        const source = if (encoded.truncated and encoded.bytes.len >= 3 and std.mem.endsWith(u8, encoded.bytes, "..."))
            encoded.bytes[0 .. encoded.bytes.len - 3]
        else
            encoded.bytes;
        const prefix = prefixTerminalSafeByWidth(source, max_cols - 3);
        break :blk if (prefix.len == 0 or display_width.visibleWidth(prefix) == 0)
            try alloc.dupe(u8, prefixTerminalSafeByWidth(source, max_cols))
        else
            try std.mem.concat(alloc, u8, &.{ prefix, "..." });
    };
    encoded.deinit(alloc);
    return out;
}

/// The bytes of the whole characters at the start of `text` that fit in
/// `max_bytes`: each is a display unit, such as an emoji sequence, with the
/// zero-width marks after it, so a cut never splits one or leaves a mark off.
fn wholeCharactersLen(text: []const u8, max_bytes: usize) usize {
    var end: usize = 0;
    while (end < text.len) {
        const next = display_width.zeroWidthMarksEnd(text, end + display_width.displayUnitAt(text, end).byte_len);
        if (next > max_bytes) break;
        end = next;
    }
    return end;
}

pub fn sanitizeModelText(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    if (isModelSafeText(text)) return text;
    return arena.print("binary or non-utf8 tool output omitted ({d} bytes)", .{text.len});
}

pub fn maskSecrets(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const u8 {
    return maskSecretsWith(arena, text, null);
}

/// `maskSecrets`, which also puts each secret value it masks in `values` when
/// one is given. The values are slices of `text`, not copies, so `text` must
/// outlive them.
fn maskSecretsWith(arena: std.mem.Allocator, text: []const u8, values: ?*SecretValues) std.mem.Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    const modified = writeMaskedSecrets(&out.writer, arena, text, values) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
    };
    if (!modified) return text;
    return out.toOwnedSlice();
}

fn writeMaskedSecrets(
    writer: *std.Io.Writer,
    arena: std.mem.Allocator,
    text: []const u8,
    values: ?*SecretValues,
) (std.mem.Allocator.Error || std.Io.Writer.Error)!bool {
    var spans: SecretSpans = .{ .text = text };
    var written: usize = 0;
    var modified = false;
    while (spans.next()) |span| {
        modified = true;
        if (values) |collected| try collected.putSpan(arena, text, span);
        try writer.writeAll(text[written..span.prefix_end]);
        try writer.writeAll(redaction_marker);
        debug_trace.eventf("core", "secret_redacted_v1", .{}, "kind={s} bytes={d}", .{ span.kind, span.value_len });
        written = span.prefix_end + span.value_len;
    }
    if (!modified) return false;
    try writer.writeAll(text[written..]);
    return true;
}

/// The text that replaces each secret span in masked output.
pub const redaction_marker = "[redacted]";

/// What `maskSecretsTailIntoScan` wrote, how many masked bytes it streamed
/// before trimming to the ring, whether any `SecretSpan` matched (including
/// one skipped before `from`), and the recorded unmasked gaps covering the
/// kept tail.
const TailScan = struct { masked: []const u8, total: usize, saw_span: bool = false, gaps: []const MaskedGap = &.{} };

/// Fixed-capacity ring of `MaskedGap` entries (`.masked` stores the stream
/// offset before `TailKeeper` trims to its window) for `maskSecretsTailIntoScan`.
const TailGapRing = struct {
    buf: []MaskedGap,
    head: usize = 0,
    len: usize = 0,

    fn push(self: *TailGapRing, gap: MaskedGap) void {
        if (self.buf.len == 0) return;
        if (self.len < self.buf.len) {
            self.buf[(self.head + self.len) % self.buf.len] = gap;
            self.len += 1;
        } else {
            self.buf[self.head] = gap;
            self.head = (self.head + 1) % self.buf.len;
        }
    }

    fn finish(self: *TailGapRing) []const MaskedGap {
        if (self.len < self.buf.len or self.head == 0) return self.buf[0..self.len];
        std.mem.rotate(MaskedGap, self.buf, self.head);
        self.head = 0;
        return self.buf;
    }
};

fn maskSecretsTailIntoScan(out: []u8, text: []const u8, from: usize, gap_buf: ?[]MaskedGap) TailScan {
    var tail: TailKeeper = .{ .out = out };
    var ring: TailGapRing = .{ .buf = gap_buf orelse &.{} };
    var spans: SecretSpans = .{ .text = text };
    var written: usize = 0;
    var saw_span = false;
    while (spans.next()) |span| {
        saw_span = true;
        if (span.prefix_end >= from) {
            const gap_start = @max(written, from);
            if (span.prefix_end > gap_start) {
                ring.push(.{ .masked = tail.total, .text = gap_start });
                tail.write(text[gap_start..span.prefix_end]);
            }
            tail.write(redaction_marker);
        }
        written = span.prefix_end + span.value_len;
    }
    const tail_start = @min(@max(written, from), text.len);
    if (tail_start < text.len) {
        ring.push(.{ .masked = tail.total, .text = tail_start });
        tail.write(text[tail_start..]);
    }
    return .{ .masked = tail.finish(), .total = tail.total, .saw_span = saw_span, .gaps = ring.finish() };
}

/// Keeps the last `out.len` bytes written to it, in a ring.
const TailKeeper = struct {
    out: []u8,
    total: usize = 0,

    fn write(self: *TailKeeper, bytes: []const u8) void {
        if (self.out.len > 0) {
            const skipped = bytes.len -| self.out.len;
            for (bytes[skipped..], self.total + skipped..) |byte, at| self.out[at % self.out.len] = byte;
        }
        self.total += bytes.len;
    }

    fn finish(self: *TailKeeper) []const u8 {
        if (self.total <= self.out.len) return self.out[0..self.total];
        if (self.out.len > 0) std.mem.rotate(u8, self.out, self.total % self.out.len);
        return self.out;
    }
};

/// What `maskSecretsIntoScanWithGaps` wrote, how far its span search read in
/// `text` (test-only bound probe), whether what it wrote is all of what
/// `maskSecrets` returns, whether it emitted at least one `redaction_marker`,
/// and the unmasked gaps recorded.
const IntoScan = struct {
    masked: []const u8,
    searched_to: if (builtin.is_test) usize else void = if (builtin.is_test) 0 else {},
    whole: bool = false,
    redacted: bool = false,
    gaps_len: usize = 0,
};

fn maskSecretsIntoScanWithGaps(out: []u8, text: []const u8, gap_buf: ?[]MaskedGap) IntoScan {
    var spans: SecretSpans = .{ .text = text };
    var used: usize = 0;
    var written: usize = 0;
    var redacted = false;
    var gaps_len: usize = 0;
    while (out.len > used) {
        const limit = written + (out.len - used);
        const span = spans.nextBefore(limit) orelse {
            if (written < text.len) {
                if (gap_buf) |buf| {
                    std.debug.assert(gaps_len < buf.len);
                    if (gaps_len < buf.len) {
                        buf[gaps_len] = .{ .masked = used, .text = written };
                        gaps_len += 1;
                    }
                }
            }
            const whole = copyPrefixInto(out, &used, text[written..]);
            return .{ .masked = out[0..used], .searched_to = if (builtin.is_test) spans.at else {}, .whole = whole, .redacted = redacted, .gaps_len = gaps_len };
        };
        if (span.prefix_end > written) {
            if (gap_buf) |buf| {
                std.debug.assert(gaps_len < buf.len);
                if (gaps_len < buf.len) {
                    buf[gaps_len] = .{ .masked = used, .text = written };
                    gaps_len += 1;
                }
            }
        }
        if (!copyPrefixInto(out, &used, text[written..span.prefix_end])) break;
        if (out.len - used < redaction_marker.len) break;
        @memcpy(out[used..][0..redaction_marker.len], redaction_marker);
        used += redaction_marker.len;
        redacted = true;
        written = span.prefix_end + span.value_len;
    }
    return .{ .masked = out[0..used], .searched_to = if (builtin.is_test) spans.at else {}, .redacted = redacted, .gaps_len = gaps_len };
}

/// Copies as much of `bytes` as fits in `out` after `used`, and returns whether
/// all of it fit.
fn copyPrefixInto(out: []u8, used: *usize, bytes: []const u8) bool {
    const n = @min(bytes.len, out.len - used.*);
    @memcpy(out[used.*..][0..n], bytes[0..n]);
    used.* += n;
    return n == bytes.len;
}

/// Fails when `written` holds the first six bytes of `body`, a fragment that a
/// secret with that body would leave behind.
fn expectNoSecretBody(written: []const u8, body: []const u8) !void {
    var start: usize = 0;
    while (start + 6 <= body.len) : (start += 1) {
        if (std.mem.find(u8, written, body[start..][0..6]) != null) return error.SecretLeaked;
    }
}

/// Fake secret shapes for the `maskSecretsInto` tests. Each body is the part of
/// the token that a leak would show.
const FakeSecret = struct { token: []const u8, body: []const u8 };
const fake_secrets = [_]FakeSecret{
    .{ .token = "sk-ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789", .body = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789" },
    .{ .token = "ghp_ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789", .body = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789" },
    .{ .token = "AKIA0123456789ABCDEF", .body = "0123456789ABCDEF" },
    .{ .token = "Bearer ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789", .body = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789" },
};

test "hasSecretToken finds the token shapes that maskSecrets masks with no key in front" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const tokens = [_][]const u8{
        "sk-abcdefghijklmnopqrstuvwxyz123456",
        "x ghp_" ++ repeat("A", 36),
        "github_pat_abcdefghijklmnopqrstuvwxyz1234",
        "xoxb-1234567890abcdefghij",
        "AKIA0123456789ABCDEF",
        "Bearer " ++ repeat("t", 40),
    };
    for (tokens) |token| {
        try std.testing.expect(hasSecretToken(token));
        try std.testing.expect(!std.mem.eql(u8, token, try maskSecrets(arena_state.allocator(), token)));
    }
    const plain = [_][]const u8{ "", "tok_test_123", "sk-short", "task-abcdefghijklmnopqrstuvwxyz", "AKIA0123" };
    for (plain) |text| try std.testing.expect(!hasSecretToken(text));
}

test "maskSecretsInto matches maskSecrets for every secret kind when the buffer is large enough" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const inputs = [_][]const u8{
        "run AI_GATEWAY_API_KEY=abcdefghijklmnop now",
        "key sk-abcdefghijklmnopqrstuvwxyz123456 end",
        "token ghp_" ++ repeat("A", 36) ++ " end",
        "token gho_" ++ repeat("a", 36) ++ " end",
        "pat github_pat_abcdefghijklmnopqrstuvwxyz1234 end",
        "bot xoxb-1234567890abcdefghij end",
        "aws AKIA0123456789ABCDEF done",
        "curl -H \"Authorization: Bearer " ++ repeat("t", 40) ++ "\" end",
        "clone https://fxuser:fakepass123@example.com/repo.git now",
        "API_KEY=abcdefghijklmnop and TOKEN=zyxwvutsrqponmlk",
        "plain words with no secret at all",
    };
    var buf: [1024]u8 = undefined;
    var masked_count: usize = 0;
    for (inputs) |input| {
        const want = try maskSecrets(arena_state.allocator(), input);
        const got = maskSecretsIntoScanWithGaps(&buf, input, null).masked;
        try std.testing.expectEqualStrings(want, got);
        if (!std.mem.eql(u8, want, input)) masked_count += 1;
    }
    try std.testing.expectEqual(inputs.len - 1, masked_count);
}

test "maskSecretsInto writes no secret byte for a secret at any offset near the buffer end" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var input: [640]u8 = undefined;
    var buf: [512]u8 = undefined;
    for (fake_secrets) |secret| {
        for (470..531) |offset| {
            @memset(&input, 'a');
            input[offset - 1] = ' ';
            @memcpy(input[offset..][0..secret.token.len], secret.token);
            input[offset + secret.token.len] = ' ';
            const got = maskSecretsIntoScanWithGaps(&buf, &input, null).masked;
            const want = try maskSecrets(arena_state.allocator(), &input);
            try std.testing.expect(std.mem.find(u8, want, redaction_marker) != null);
            try std.testing.expect(std.mem.startsWith(u8, want, got));
            try expectNoSecretBody(got, secret.body);
        }
    }
}

test "maskSecretsInto stops its secret search at the buffer end, even on a huge text" {
    var text: [64 * 1024 + 4096]u8 = undefined;
    for (&text, 0..) |*byte, index| byte.* = if (index % 6 == 5) ' ' else 'w';
    const secret = "sk-ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    @memcpy(text[60_000..][0..secret.len], secret);
    var buf: [512]u8 = undefined;
    const scan = maskSecretsIntoScanWithGaps(&buf, &text, null);
    try std.testing.expectEqualSlices(u8, text[0..512], scan.masked);
    // The search stopped at the buffer end and never reached the secret at 60000.
    try std.testing.expectEqual(buf.len, scan.searched_to);
}

test "maskSecretsInto writes the marker whole or not at all at the buffer end" {
    const token = "sk-ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    const input = "xxxxx " ++ token;
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("xxxxx [redacted]", maskSecretsIntoScanWithGaps(buf[0..16], input, null).masked);
    try std.testing.expectEqualStrings("xxxxx ", maskSecretsIntoScanWithGaps(buf[0..15], input, null).masked);
    try std.testing.expectEqualStrings("xxxxx ", maskSecretsIntoScanWithGaps(buf[0..6], input, null).masked);
    try std.testing.expectEqualStrings("xxxxx", maskSecretsIntoScanWithGaps(buf[0..5], input, null).masked);
    try std.testing.expectEqualStrings("xxxx", maskSecretsIntoScanWithGaps(buf[0..4], input, null).masked);
    try std.testing.expectEqualStrings("", maskSecretsIntoScanWithGaps(buf[0..0], input, null).masked);
    try std.testing.expectEqualStrings("[redacted]", maskSecretsIntoScanWithGaps(buf[0..10], token, null).masked);
    try std.testing.expectEqualStrings("", maskSecretsIntoScanWithGaps(buf[0..9], token, null).masked);
}

test "maskSecretsInto output is a prefix of maskSecrets with no secret body at every buffer size" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var input: [128]u8 = undefined;
    var buf: [128]u8 = undefined;
    for (fake_secrets) |secret| {
        for (0..42) |lead| {
            @memset(&input, 'a');
            input[lead] = ' ';
            const token_end = lead + 1 + secret.token.len;
            @memcpy(input[lead + 1 ..][0..secret.token.len], secret.token);
            const tail = " tail words";
            @memcpy(input[token_end..][0..tail.len], tail);
            const text = input[0 .. token_end + tail.len];
            const want = try maskSecrets(arena_state.allocator(), text);
            for (0..text.len + 1) |size| {
                const got = maskSecretsIntoScanWithGaps(buf[0..size], text, null).masked;
                try std.testing.expect(got.len <= size);
                try std.testing.expect(std.mem.startsWith(u8, want, got));
                try expectNoSecretBody(got, secret.body);
                if (std.mem.find(u8, got, "[") != null) {
                    try std.testing.expect(std.mem.find(u8, got, redaction_marker) != null);
                }
            }
        }
    }
}

test "maskSecretsTailInto keeps the end of the masked text at every buffer size" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var buf: [256]u8 = undefined;
    const texts = [_][]const u8{
        "token=1 token=1 token=1 done",
        "mysql -p1 -p1 -p1 done",
        "no secret at all",
        "OPENAI_API_KEY=sk-proj-abcdefghijklmnopqrstuvwxyz0123456789ABCD done",
        "export GITHUB_TOKEN=ghp_abcdefghijklmnopqrstuvwxyz0123456789\n\u{1F600} end",
        "",
    };
    for (texts) |text| {
        const want = try maskSecrets(arena_state.allocator(), text);
        for (0..buf.len + 1) |size| {
            const got = maskSecretsTailIntoScan(buf[0..size], text, 0, null).masked;
            try std.testing.expectEqualStrings(want[want.len -| size..], got);
        }
    }
}

test "maskSecretsTailInto reads the words before its start, and leaves out a secret the start splits" {
    var buf: [64]u8 = undefined;
    const mysql = "mysql -p1 -p2 done";
    const from = std.mem.find(u8, mysql, " -p2").?;
    try std.testing.expectEqualStrings(" -p[redacted] done", maskSecretsTailIntoScan(&buf, mysql, from, null).masked);
    const assignment = "token=abcdef0123456789 rest";
    const value_start = std.mem.find(u8, assignment, "=").? + 1;
    try std.testing.expectEqualStrings("[redacted] rest", maskSecretsTailIntoScan(&buf, assignment, value_start, null).masked);
    for (value_start + 1..std.mem.find(u8, assignment, " ").?) |inside| {
        try std.testing.expectEqualStrings(" rest", maskSecretsTailIntoScan(&buf, assignment, inside, null).masked);
    }
    try std.testing.expectEqualStrings("", maskSecretsTailIntoScan(&buf, assignment, assignment.len, null).masked);
}

/// Whether `c` can be part of a run of secret bytes. Keys and tokens are
/// runs of letters, digits, `-`, `_`, and `.`, and an assignment's value
/// can also hold symbols such as `/`, `+`, and `=`. Whitespace, quotes, and
/// the brackets and separators of JSON and shell text end every such run,
/// and so do bytes that are not ASCII, which no key or token holds.
fn inSecretRun(c: u8) bool {
    return secret_run_bytes[c];
}

/// `inSecretRun` for each byte, looked up rather than tested, since masking
/// asks it for every byte of a long run.
const secret_run_bytes: [256]bool = blk: {
    var table: [256]bool = undefined;
    for (&table, 0..) |*entry, byte| {
        const c: u8 = @intCast(byte);
        entry.* = c < 0x80 and !std.ascii.isWhitespace(c) and switch (c) {
            '"', '\'', '`', '\\', ',', ';', '(', ')', '[', ']', '{', '}', '<', '>', '|' => false,
            else => true,
        };
    }
    break :blk table;
};

/// The secret spans of a text in order, as `findSecretSpan` finds them. The
/// masking walk and `SecretValues.collect` both use it, so they find the same
/// secrets. A caller writes or keeps the bytes between spans itself.
const SecretSpans = struct {
    text: []const u8,
    at: usize = 0,
    /// Where the password and cookie rules read, set on the first call.
    reader: ?SegmentReader = null,
    /// Where the last span returned ends: a text that stops reading as JSON
    /// is read again as plain text from there.
    returned_end: usize = 0,
    url_tail: usize = 0,
    url_end: usize = 0,
    url_cache: url_reader.SpanCache = .{},

    fn next(self: *SecretSpans) ?SecretSpan {
        return self.nextBefore(self.text.len);
    }

    /// The next span whose secret starts before `limit`. Only the starts are
    /// limited: the rules read the whole text, so a span that starts before
    /// `limit` and runs past it is returned whole.
    fn nextBefore(self: *SecretSpans, limit: usize) ?SecretSpan {
        const end = @min(limit, self.text.len);
        if (self.reader == null) {
            self.reader = .init(self.text);
            self.returned_end = self.at;
        }
        while (self.at < end) {
            const reader = &self.reader.?;
            if (self.at < self.url_end and self.url_tail >= self.url_end) {
                self.at = self.url_end;
                continue;
            }
            const queued = self.at < self.url_end;
            if (queued and self.url_tail >= end) return null;
            const target = if (queued) self.url_tail else self.at;
            if (!reader.advanceTo(target)) {
                self.at = self.returned_end;
                self.reader = .plainAt(self.text, self.at);
                self.url_tail = 0;
                self.url_end = 0;
                self.url_cache = .{};
                continue;
            }
            if (queued) self.url_tail = self.url_end;
            var from_url_ui = false;
            var span: ?SecretSpan = if (queued)
                .{ .prefix_end = target, .value_len = self.url_end - target, .kind = "url_credentials" }
            else
                reader.memberValue() orelse
                    findKnownSecretSpan(self.text, self.at) orelse
                    if (insideWord(self.text, self.at))
                        null
                    else if (reader.ruleAt()) |rule|
                        matchesPasswordOrCookie(rule)
                    else
                        null;
            if (!queued and span == null and (!reader.json or reader.in_string)) {
                const seg = reader.seg;
                const seg_end = if (reader.json) seg.end else self.text.len;
                const found = url_reader.spanAt(self.text, seg.begin, seg_end, self.at, reader.json, &self.url_cache);
                if (found) |f| {
                    self.url_end = f.end;
                    self.url_tail = f.tail orelse f.end;
                    from_url_ui = f.ui;
                    if (f.first) |r| {
                        span = .{ .prefix_end = r[0], .value_len = r[1] - r[0], .kind = "url_credentials" };
                    }
                }
            }
            if (span == null and self.at < self.url_end) {
                self.at = self.url_end;
                continue;
            }
            if (span) |whole| {
                // Between a JSON document's strings `inJsonString` keeps no
                // span, so none is covered there.
                var covered = if (reader.context()) |from| coverSecrets(reader.seg, from, whole) else whole;
                if (from_url_ui and covered.prefix_end + covered.value_len > whole.prefix_end + whole.value_len) {
                    covered.value_len += covered.prefix_end - self.at;
                    covered.prefix_end = self.at;
                }
                if (reader.inJsonString(covered)) |kept| {
                    self.at = kept.prefix_end + kept.value_len;
                    self.returned_end = self.at;
                    if (self.url_tail < self.at) self.url_tail = @min(self.url_end, self.at);
                    return kept;
                }
            }
            self.at += 1;
        }
        return null;
    }
};

/// The public prefix of a `Bearer` token, which holds a space.
const bearer_prefix = "Bearer ";

/// The whole secret values that `maskSecretsCutShortCollect` masks, each kept
/// once, so a later pass can mask the pieces that a wrap leaves of them. A
/// value is a slice of the text it was found in, not a copy, and `arena` holds
/// only the set's own storage, so that text must outlive the set.
pub const SecretValues = struct {
    /// Past this many distinct values, `overflow` is set and no more are
    /// kept, so a transcript full of keys cannot make masking slow.
    pub const max_values = 1024;

    values: std.ArrayList([]const u8) = .empty,
    seen: std.array_hash_map.String(void) = .empty,
    overflow: bool = false,
    /// Set when a value's edges may not be the password's own, as when the
    /// closing quote of a long quoted password was past the search's bound,
    /// so the value runs on into the text after it, or when a value joins a
    /// quoted part and the rest of its shell word, with the quote between
    /// them. A wrapped row can then hold a piece of the password that matches
    /// no edge of the value, so a caller that masks pieces cannot trust the
    /// set and hides the text instead.
    inexact: bool = false,

    /// `put` for the value of `span` in `text`, which also notes an
    /// `inexact` span.
    fn putSpan(self: *SecretValues, arena: std.mem.Allocator, text: []const u8, span: SecretSpan) !void {
        if (span.inexact) self.inexact = true;
        try self.put(arena, text[span.prefix_end..][0..span.value_len]);
    }

    /// Keeps `value` once. A distinct value past `max_values` sets `overflow`
    /// and is not kept. A `Bearer` value also keeps its token, the part after
    /// the prefix: a row that wraps at the space holds the token alone, which
    /// the whole value would never match.
    fn put(self: *SecretValues, arena: std.mem.Allocator, value: []const u8) !void {
        try self.keep(arena, value);
        if (value.len > bearer_prefix.len and std.mem.startsWith(u8, value, bearer_prefix)) {
            try self.keep(arena, value[bearer_prefix.len..]);
        }
    }

    /// `put` without the `Bearer` split.
    fn keep(self: *SecretValues, arena: std.mem.Allocator, value: []const u8) !void {
        // `[redacted]` is what masking writes, and a bare `Bearer` is a word, not
        // a token: `TOKEN=Bearer xoxb-...` collects it. Keeping either would make
        // every occurrence of it a piece of a secret.
        if (std.mem.eql(u8, value, "[redacted]") or std.mem.eql(u8, value, "Bearer")) return;
        if (self.overflow or self.seen.contains(value)) return;
        if (self.values.items.len == max_values) {
            self.overflow = true;
            return;
        }
        try self.seen.put(arena, value, {});
        try self.values.append(arena, value);
    }

    /// Puts every secret value that `maskSecretsWith` would mask in `text`, and
    /// masks nothing. A caller uses it for text it shows in pieces, where the
    /// masked copy would be thrown away. Like `put`, the values are slices of
    /// `text`.
    pub fn collect(self: *SecretValues, arena: std.mem.Allocator, text: []const u8) !void {
        var spans: SecretSpans = .{ .text = text };
        while (spans.next()) |span| try self.putSpan(arena, text, span);
    }
};

/// The fewest bytes of a secret value that `maskSecretPieces` masks at the start
/// or the end of a row. A piece of one to three bytes is a documented limit at
/// those edges: an overlap that short occurs in too many ordinary words, so the
/// row keeps it.
const min_secret_piece_bytes = 4;

/// The fewest bytes of a lone run that `maskSecretPieces` masks as a piece of a
/// secret. A table column can shrink to the narrowest width, `min_column_cells`
/// in table_layout.zig, which is three cells, so one row of a narrow cell can
/// show three bytes of a token. A lone run wholly inside the value's public prefix
/// is still common text, whatever its length.
pub const min_secret_cell_piece_bytes = 3;

/// The most bytes that `maskSecretPieces` may compare across one trace. A crafted
/// set of values or a long row would otherwise make the comparison slow. A trace
/// shares one budget over all of its rows. At about five nanoseconds a byte,
/// this bounds the comparison work of a trace to about 20 milliseconds.
pub const max_piece_compare_bytes = 4 * 1024 * 1024;

/// `row` with each piece of a known secret value replaced by `[redacted]`.
/// A row splits into segments at bytes that are not ASCII, such as box-drawing
/// borders and CJK text, at `|`, and at a gap of `column_gap_spaces` or more
/// spaces, which a borderless table grid puts between its columns. A wrap cuts
/// a value where a line of a segment ends, so its pieces sit at the edges of a
/// segment: the last run of secret bytes, when the run's end is the value's
/// start; the first run, when the run's start is the value's end; and a
/// segment's only run, when a value holds all of it. A
/// whole value in the middle of a segment is left to `maskSecrets`. A start or
/// end piece must be at least `min_secret_piece_bytes` long, and a lone run at
/// least `min_secret_cell_piece_bytes`. A lone run is a piece only where
/// it runs past the value's public prefix, such as `sk-` or `Bearer `, since a
/// run wholly inside that prefix is common text. A start piece is that case at
/// the value's start. The first run's end piece is the value's own tail, so it
/// has no such rule.
/// Every comparison is charged to `budget`, the bytes that a trace may still
/// compare. When the budget would go below zero, the call returns
/// `error.SecretPieceBudgetSpent` and masks nothing: the caller decides what to
/// show in its place.
/// Returns `row` itself when nothing is masked or `values` is empty; otherwise
/// the result is allocated in `arena`.
fn maskSecretPieces(arena: std.mem.Allocator, row: []const u8, values: []const []const u8, budget: *usize) ![]const u8 {
    if (comptime !builtin.is_test) @compileError("maskSecretPieces is test-only");
    if (values.len == 0) return row;
    var marks: ?[]bool = null;
    var segments: RowSegments = .{ .row = row };
    while (segments.next()) |segment| {
        try markSegmentPieces(arena, row, segment.start, segment.end, values, &marks, budget);
    }

    const masked = marks orelse return row;
    var out: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    while (index < row.len) {
        const is_masked = masked[index];
        var end = index + 1;
        while (end < row.len and masked[end] == is_masked) end += 1;
        if (is_masked) {
            try out.appendSlice(arena, "[redacted]");
        } else {
            try out.appendSlice(arena, row[index..end]);
        }
        index = end;
    }
    return out.items;
}

/// `text`, each line of it a row, with the secrets that `maskSecretsCutShort`
/// masks and the pieces of `values` that `maskSecretPieces` finds both
/// masked, each run of masked bytes as one `[redacted]`. The secrets are
/// found in the whole text, where a password can run on past a line break,
/// and in each line as a text of its own, which a JSON line after a line of
/// prose is read as. All of them and the pieces are found in `text` itself,
/// so a piece's mask never takes away the start a secret's rule reads, as a
/// value `mysql` would take away the client that makes a line's `-p` a
/// password. Each secret value it masks is put in `collect` when one is
/// given. Comparisons are charged to `budget`, as in
/// `maskSecretPieces`, and `error.SecretPieceBudgetSpent` masks nothing.
/// Returns `text` itself when nothing is masked; otherwise the result is
/// allocated in `arena`.
pub fn maskSecretsAndPieces(arena: std.mem.Allocator, text: []const u8, values: []const []const u8, budget: *usize, collect: ?*SecretValues) ![]const u8 {
    var marks: ?[]bool = null;
    if (values.len > 0) {
        var line_start: usize = 0;
        while (line_start <= text.len) {
            const line_end = std.mem.findScalarPos(u8, text, line_start, '\n') orelse text.len;
            var segments: RowSegments = .{ .row = text[line_start..line_end] };
            while (segments.next()) |segment| {
                try markSegmentPieces(arena, text, line_start + segment.start, line_start + segment.end, values, &marks, budget);
            }
            line_start = line_end + 1;
        }
    }
    try markSecretSpans(arena, text, 0, text.len, &marks, collect);
    if (std.mem.findScalar(u8, text, '\n') != null) {
        var line_start: usize = 0;
        while (line_start <= text.len) {
            const line_end = std.mem.findScalarPos(u8, text, line_start, '\n') orelse text.len;
            try markSecretSpans(arena, text, line_start, line_end, &marks, collect);
            line_start = line_end + 1;
        }
    }
    const masked = marks orelse return maskCutShortMarkers(arena, text);
    var writer: CutShortWriter = .{ .orig = text };
    var index: usize = 0;
    while (index < text.len) {
        const is_masked = masked[index];
        var end = index + 1;
        while (end < text.len and masked[end] == is_masked) end += 1;
        if (is_masked) {
            try writer.appendRedaction(arena);
        } else {
            try writer.appendUnmasked(arena, index, end);
        }
        index = end;
    }
    return writer.out.items;
}

/// Marks in `marks`, which covers `text`, each secret span that masking finds
/// in `text[from..to]` read as a text of its own, and puts its value in
/// `collect` when one is given.
fn markSecretSpans(arena: std.mem.Allocator, text: []const u8, from: usize, to: usize, marks: *?[]bool, collect: ?*SecretValues) !void {
    const part = text[from..to];
    var spans: SecretSpans = .{ .text = part };
    while (spans.next()) |span| {
        if (collect) |collected| try collected.putSpan(arena, part, span);
        try markRange(arena, text.len, marks, from + span.prefix_end, from + span.prefix_end + span.value_len);
    }
}

/// Whether `byte` ends a segment for `maskSecretPieces`. A byte that is not
/// ASCII belongs to a glyph such as a border or CJK text, which no secret
/// holds, and `|` is the ASCII table border.
fn isSegmentBreak(byte: u8) bool {
    return byte >= 0x80 or byte == '|';
}

/// The fewest spaces in a row that end a segment for `maskSecretPieces`: no
/// more than the gap between the columns of a borderless table grid
/// (`table_layout.borderless_gap_cells`). Words in prose and in one cell are
/// one space apart, so they stay in one segment. The trace_report.zig test
/// "trace masks every piece of a secret that a table wraps, in every layout and
/// width" pins it.
pub const column_gap_spaces = 2;

/// A half-open byte range of a row.
const ByteRange = struct {
    start: usize,
    end: usize,
};

/// The segments of a row in order, as `maskSecretPieces` describes them. The
/// bytes that split them belong to no segment. Each byte is read once, so a
/// long run of spaces costs no more than its length.
const RowSegments = struct {
    row: []const u8,
    /// Where the next segment starts, or past the row's end once the last
    /// segment is out.
    at: usize = 0,

    fn next(self: *RowSegments) ?ByteRange {
        if (self.at > self.row.len) return null;
        const start = self.at;
        var index = start;
        while (index < self.row.len) {
            if (isSegmentBreak(self.row[index])) {
                self.at = index + 1;
                return .{ .start = start, .end = index };
            }
            if (self.row[index] != ' ') {
                index += 1;
                continue;
            }
            var spaces_end = index + 1;
            while (spaces_end < self.row.len and self.row[spaces_end] == ' ') spaces_end += 1;
            if (spaces_end - index >= column_gap_spaces) {
                self.at = spaces_end;
                return .{ .start = start, .end = index };
            }
            index = spaces_end;
        }
        self.at = self.row.len + 1;
        return .{ .start = start, .end = self.row.len };
    }
};

/// The first and the last run of secret bytes in a segment.
const SegmentRunEdges = struct {
    first: ByteRange,
    last: ByteRange,
};

/// The first and the last runs of `inSecretRun` bytes in `row[start..end]`, or
/// null when the segment has none.
fn secretRunEdges(row: []const u8, start: usize, end: usize) ?SegmentRunEdges {
    var edges: ?SegmentRunEdges = null;
    var index = start;
    while (index < end) {
        if (!inSecretRun(row[index])) {
            index += 1;
            continue;
        }
        const run_start = index;
        while (index < end and inSecretRun(row[index])) index += 1;
        const run: ByteRange = .{ .start = run_start, .end = index };
        if (edges) |*found| {
            found.last = run;
        } else {
            edges = .{ .first = run, .last = run };
        }
    }
    return edges;
}

/// The length of the longest public prefix that `value` starts with: the longest
/// key or token start that `maskSecrets` finds, such as `sk-`, `ghp_`, or
/// `Bearer `. Such a prefix is common text, so a run that lies wholly inside it
/// is not masked.
fn publicPrefixLen(value: []const u8) usize {
    var longest: usize = 0;
    for (token_prefixes ++ [_][]const u8{bearer_prefix}) |prefix| {
        if (prefix.len > longest and std.mem.startsWith(u8, value, prefix)) longest = prefix.len;
    }
    return longest;
}

/// The number of leading bytes that `a` and `b` share.
fn commonPrefixLen(a: []const u8, b: []const u8) usize {
    const limit = @min(a.len, b.len);
    var index: usize = 0;
    while (index < limit and a[index] == b[index]) index += 1;
    return index;
}

/// Charges `budget` for one comparison of `a` with `b`: the bytes they share,
/// plus one for the step that decides the comparison. When the budget cannot pay
/// for it, the call fails with `error.SecretPieceBudgetSpent` and leaves zero.
fn chargeComparison(budget: *usize, a: []const u8, b: []const u8) !void {
    const cost = commonPrefixLen(a, b) + 1;
    if (cost > budget.*) {
        budget.* = 0;
        return error.SecretPieceBudgetSpent;
    }
    budget.* -= cost;
}

/// Whether `piece` occurs in `value` at a position where it runs past the first
/// `public_len` bytes, the value's public prefix. A piece wholly inside that
/// prefix is common text, so the search starts at the first position where the
/// piece reaches past it. Each position it tries is a comparison that the
/// budget pays for, so a long value cannot make the search unbounded.
fn containsPastPrefix(value: []const u8, piece: []const u8, public_len: usize, budget: *usize) !bool {
    // A piece at `at` runs past the prefix once `at + piece.len > public_len`.
    var at: usize = (public_len + 1) -| piece.len;
    while (at + piece.len <= value.len) : (at += 1) {
        try chargeComparison(budget, piece, value[at..]);
        if (std.mem.startsWith(u8, value[at..], piece)) return true;
    }
    return false;
}

/// The offset of the longest suffix of `run` that is a prefix of `value`, when
/// that suffix is longer than the value's public prefix and at least
/// `min_secret_piece_bytes` long. The last run of a row ends in a value's start
/// when a wrap cut the value there.
fn lastRunPieceStart(run: []const u8, value: []const u8, budget: *usize) !?usize {
    const shortest = @max(min_secret_piece_bytes, publicPrefixLen(value) + 1);
    // A piece longer than the value cannot start it, so the search begins at the
    // first offset whose piece fits.
    var offset: usize = run.len -| value.len;
    while (run.len - offset >= shortest) : (offset += 1) {
        const piece = run[offset..];
        try chargeComparison(budget, piece, value);
        if (std.mem.startsWith(u8, value, piece)) return offset;
    }
    return null;
}

/// The length of the longest prefix of `run` that is a suffix of `value`, when
/// that prefix is at least `min_secret_piece_bytes` long. The first run of a
/// row starts with a value's end when a wrap cut the value there.
fn firstRunPieceLen(run: []const u8, value: []const u8, budget: *usize) !?usize {
    var len = @min(run.len, value.len);
    while (len >= min_secret_piece_bytes) : (len -= 1) {
        const piece = run[0..len];
        const tail = value[value.len - len ..];
        try chargeComparison(budget, piece, tail);
        if (std.mem.eql(u8, piece, tail)) return len;
    }
    return null;
}

/// Marks in `marks` the pieces of `values` that `row[start..end]` holds, as
/// `maskSecretPieces` describes. Runs between the first and the last are not
/// looked at, so `maskSecrets` keeps the job of masking a whole value there.
fn markSegmentPieces(
    arena: std.mem.Allocator,
    row: []const u8,
    start: usize,
    end: usize,
    values: []const []const u8,
    marks: *?[]bool,
    budget: *usize,
) !void {
    const edges = secretRunEdges(row, start, end) orelse return;
    const first = edges.first;
    const last = edges.last;
    const only_run = first.start == last.start;
    const first_len = first.end - first.start;
    for (values) |value| {
        // A lone run is a piece of the value where it runs past the value's
        // public prefix. Where it lies wholly inside the prefix, it is common text.
        const only_run_in_value = only_run and
            first_len >= min_secret_cell_piece_bytes and
            (try containsPastPrefix(value, row[first.start..first.end], publicPrefixLen(value), budget));
        if (only_run_in_value) {
            try markRange(arena, row.len, marks, first.start, first.end);
            continue;
        }
        if (try lastRunPieceStart(row[last.start..last.end], value, budget)) |offset| {
            try markRange(arena, row.len, marks, last.start + offset, last.end);
        }
        if (try firstRunPieceLen(row[first.start..first.end], value, budget)) |len| {
            try markRange(arena, row.len, marks, first.start, first.start + len);
        }
    }
}

/// Marks `row[from..to]` in `marks`. The marks are allocated on the first mark,
/// so a row that holds no piece costs no memory.
fn markRange(arena: std.mem.Allocator, row_len: usize, marks: *?[]bool, from: usize, to: usize) !void {
    if (marks.* == null) {
        const fresh = try arena.alloc(bool, row_len);
        @memset(fresh, false);
        marks.* = fresh;
    }
    @memset(marks.*.?[from..to], true);
}

/// Length of the longest prefix of `value` no longer than `limit` bytes that
/// ends on a UTF-8 boundary and keeps no part of a secret the cut splits.
/// `maskSecrets` finds a secret only whole, so a cut inside one would leave
/// its kept part unmasked. A cut inside a run of secret bytes leaves out the
/// whole run, or in a run longer than `max_split_secret_run` only a key or
/// token that starts near the cut, and when what is left ends inside a URL's
/// authority, which can hold a credential in any bytes before its `@`, the
/// URL is left out from its scheme. Assignments and quoted values need
/// neither: `maskSecrets` masks them even when they are cut short.
pub fn secretSafePrefixLen(value: []const u8, limit: usize) usize {
    if (value.len <= limit) return value.len;
    var end = withoutSplitSecretRun(value, utf8PrefixByBytes(value, limit).len);
    var word_start = end;
    while (word_start > 0 and !std.ascii.isWhitespace(value[word_start - 1])) word_start -= 1;
    if (std.mem.findLast(u8, value[word_start..end], "://")) |relative| {
        const scheme_end = word_start + relative;
        if (std.mem.findAny(u8, value[scheme_end + 3 .. end], "/?#@") == null) {
            var scheme_start = scheme_end;
            while (scheme_start > word_start and std.ascii.isAlphabetic(value[scheme_start - 1])) scheme_start -= 1;
            end = withoutSplitSecretRun(value, scheme_start);
        }
    }
    return end;
}

/// Longest run of secret bytes that a cut leaves out whole. A key or token
/// in a longer run keeps its start, which `maskSecrets` matches on, and
/// enough of itself to match, unless it starts in the last
/// `secret_prefix_window` bytes before the cut; then it is left out from
/// its start.
const max_split_secret_run = 512;
const secret_prefix_window = 64;
/// The starts of the keys and tokens `maskSecrets` finds without a space.
const token_prefixes = inline_key_prefixes ++ github_token_prefixes ++ aws_key_prefixes;

/// `end`, moved back past the run of secret bytes it splits, if any; in a
/// run longer than `max_split_secret_run`, only past a key or token that
/// starts within `secret_prefix_window` bytes of it. A `…` at `end` counts
/// as part of the run: it is a cut marker that `maskSecretsCutShort` needs
/// to find a key cut short, and the cut drops it.
fn withoutSplitSecretRun(value: []const u8, end: usize) usize {
    if (end == 0 or end >= value.len or !inSecretRun(value[end - 1])) return end;
    if (!inSecretRun(value[end]) and !std.mem.startsWith(u8, value[end..], "\u{2026}")) return end;
    var start = end;
    while (start > 0 and inSecretRun(value[start - 1])) : (start -= 1) {
        if (end - start == max_split_secret_run) break;
    }
    if (start == 0 or !inSecretRun(value[start - 1])) return start;
    const window_start = end - secret_prefix_window;
    var cut = end;
    for (token_prefixes) |prefix| {
        if (std.mem.findLast(u8, value[window_start..end], prefix)) |relative| cut = @min(cut, window_start + relative);
    }
    return cut;
}

/// How far back `secretSafeSuffixStart` walks for a secret the start falls
/// inside: longer than a private key or a service account's JSON.
pub const max_secret_lookback = 16 * 1024;

/// Where a tail of `value` that would start at `start`, a UTF-8 boundary,
/// starts instead so it holds no part of a secret the start splits: past the
/// rest of a run of secret bytes it splits, and then past the `@` of a URL
/// credential whose scheme the tail no longer holds. `maskSecrets` could find
/// neither, because each lacks the start it matches on. A token after
/// `Bearer `, which `maskSecrets` finds only with that prefix, is left out
/// when the tail does not hold all of the prefix. A start inside a secret
/// that `maskSecrets` finds in the whole value moves past that secret first.
/// It applies its rules again wherever a step ends, until the start stays put.
pub fn secretSafeSuffixStart(value: []const u8, start: usize) usize {
    var at = start;
    while (true) {
        const next = suffixStartStep(value, at);
        if (next <= at) return at;
        at = next;
    }
}

/// `secretSafeSuffixStart`'s rules, applied once.
fn suffixStartStep(value: []const u8, start: usize) usize {
    if (start == 0 or start >= value.len) return start;
    // Read the value as `maskSecrets` reads it, from `max_secret_lookback`
    // bytes back: a start inside a secret it finds in the whole value moves
    // past that secret, because the tail alone lacks the start the mask
    // matches on, such as an assignment's key, a quoted value's opening
    // quote, or a cookie's header name after a JSON `\n`. The read starts
    // before the start's line, since a password can run on past a line
    // break, as after a shell line continuation or inside quotes.
    const window = start -| max_secret_lookback;
    var spans: SecretSpans = .{ .text = value, .at = window };
    while (spans.nextBefore(start)) |span| {
        const span_end = span.prefix_end + span.value_len;
        if (span_end > start) return @min(span_end, value.len);
    }
    var begin = start;
    if (!std.ascii.isWhitespace(value[start - 1])) {
        if (inSecretRun(value[start - 1]) and inSecretRun(value[start])) {
            while (begin < value.len and inSecretRun(value[begin])) begin += 1;
        }
        var i = begin;
        while (i < value.len and !std.ascii.isWhitespace(value[i]) and value[i] != '/' and value[i] != '?' and value[i] != '#') : (i += 1) {
            if (value[i] == '@') {
                begin = i + 1;
                break;
            }
        }
    }
    var token = begin;
    while (token < value.len and std.ascii.isWhitespace(value[token])) token += 1;
    const bearer = "Bearer ";
    if (token >= bearer.len and begin > token - bearer.len and std.mem.eql(u8, value[token - bearer.len .. token], bearer)) {
        begin = token;
        while (begin < value.len and inSecretRun(value[begin])) begin += 1;
    }
    return begin;
}

/// `text` with each line break taken out that splits a secret: one where a
/// secret that masking finds in the line ends at the line's end and the next
/// line starts, after its indent, with a byte a secret can hold and not with a
/// secret of its own, whose prefix masking needs. The break and the indent go. A key or token that a typed or pasted line break splits then
/// reads whole again, also where a display indents the next line, and a break
/// before a key that starts its own line stays, so the key is still found. It
/// is for collecting secret values, not for display. A secret whose part
/// before the break is too short to be found is not joined. Returns `text` when
/// it takes nothing out, with no copy; otherwise the result is allocated in
/// `arena`.
pub fn joinLinesInsideSecrets(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    // Until the first join `out` stays empty and the current line is read from
    // `text`; from then on it is read from `out`. Both index the same bytes up
    // to that join, so `line_start` serves either.
    var out: std.ArrayList(u8) = .empty;
    var joined = false;
    var line_start: usize = 0;
    // Where the first join in the current line put its line's start, if any.
    var first_join: ?usize = null;
    var copied: usize = 0;
    for (text, 0..) |byte, at| {
        if (byte != '\n') continue;
        const line_end = if (at > 0 and text[at - 1] == '\r') at - 1 else at;
        const next = indentEnd(text, at + 1);
        if (joined) {
            try out.appendSlice(arena, text[copied..line_end]);
            copied = line_end;
        }
        const line = if (joined) out.items[line_start..] else text[line_start..line_end];
        const chain_bytes = if (first_join) |start| out.items.len - start else 0;
        if (next < text.len and inSecretRun(text[next]) and chain_bytes <= max_cut_short_secret_len and
            secretEndsLine(line, text[at + 1 ..]) and !startsOwnSecret(text, next))
        {
            if (!joined) {
                try out.appendSlice(arena, text[0..line_end]);
                joined = true;
            }
            if (first_join == null) first_join = out.items.len;
            copied = next;
            continue;
        }
        line_start = if (joined) out.items.len + (at + 1 - line_end) else at + 1;
        first_join = null;
    }
    if (!joined) return text;
    try out.appendSlice(arena, text[copied..]);
    return out.items;
}

/// How many bytes at the end of a line `secretEndsLine` reads at least: room
/// for the longest secret masking needs whole, joined from a line that ends
/// with one that long.
const secret_line_end_window_bytes = 2 * max_cut_short_secret_len;

/// How many bytes before a run of secret bytes `secretEndsLine` also reads, for
/// the part of a secret that the run does not hold, such as `Bearer ` or an
/// assignment's key and quote.
const secret_prefix_room_bytes = 64;

/// Whether the last secret that masking finds near the end of `line` ends at
/// its end, where `after` is the text after the line's break. It reads the
/// last `secret_line_end_window_bytes` of the line. When
/// none ends there and the run of secret bytes that ends the line starts
/// before that window, as a long OIDC token after `Bearer ` or a long
/// `?access_token=` value in a URL can, it also looks for the secret that
/// holds the run, up to `max_secret_lookback` bytes back: once, from
/// `secret_prefix_room_bytes` before the run's start, and inside the run only
/// where a key can start. So a long run costs one walk over it, not a search
/// at each of its bytes.
fn secretEndsLine(line: []const u8, after: []const u8) bool {
    const window_start = line.len -| secret_line_end_window_bytes;
    const tail = line[window_start..];
    var spans: SecretSpans = .{ .text = tail };
    var last_end: ?usize = null;
    // A password or cookie value ends with its line, unless a quote is still
    // open there: its own quote that does not close within
    // max_field_line_bytes after the break (`maskSecrets` reads one that
    // closes later to that quote), or the quote of a string around an
    // unquoted value. A closed one ends before its closing quote, and an
    // unquoted one outside any string, as YAML's `password: x`, is a field
    // of its own.
    while (spans.next()) |span| {
        const open_at_end = if (!span.structured) true else if (span.quote) |quote|
            after.len > max_field_line_bytes and std.mem.findScalar(u8, after[0..max_field_line_bytes], quote) == null
        else
            span.in_string;
        last_end = if (open_at_end) span.prefix_end + span.value_len else null;
        // A curl user value can wrap a standalone token or URL secret that ends at the break;
        // keep a single immediately preceding `"` so double-quoted assignment rules see it.
        const inner = tail[span.prefix_end - @intFromBool(span.prefix_end > 0 and tail[span.prefix_end - 1] == '"') ..];
        if (last_end == null and span.prefix_end + span.value_len == tail.len and std.mem.eql(u8, span.kind, "curl_user") and knownSecretEnds(inner, 0, inner.len, inner.len)) return true;
    }
    if (last_end == tail.len) return true;
    // A line no longer than the window was read whole.
    if (window_start == 0) return false;
    var run_start = line.len;
    const lowest = line.len -| max_secret_lookback;
    // Whether the run holds a byte that ends a key's name, after which a key
    // can start inside the run.
    var key_break_in_run = false;
    while (run_start > lowest and inSecretRun(line[run_start - 1])) {
        run_start -= 1;
        if (!isAssignmentKeyChar(line[run_start])) key_break_in_run = true;
    }
    if (run_start >= window_start + secret_prefix_room_bytes) return false;
    // From room for a prefix such as `Bearer ` before the run, through the
    // run up to the window. Inside the run a secret can start only after a
    // byte that cannot be part of a key's name, such as `?`, `&`, `/`, or `.`,
    // or after a terminal escape sequence, whose `ESC` is such a byte: every
    // match rejects a start right after one that can (`insideKeyWord`).
    const walk_end = @min(line.len, if (key_break_in_run) window_start + secret_prefix_room_bytes else run_start + 1);
    return knownSecretEnds(line, run_start -| secret_prefix_room_bytes, walk_end, run_start);
}

/// Whether a standalone key, token, assignment, or URL secret starting in
/// `text[from..walk_end]` ends at `text.len`. Positions strictly after
/// `skip_after` inside a keyword run are skipped.
noinline fn knownSecretEnds(text: []const u8, from: usize, walk_end: usize, skip_after: usize) bool {
    var url_cache: url_reader.SpanCache = .{};
    for (from..@max(from, walk_end)) |at| {
        const span = (if (at > skip_after and insideKeyWord(text, at)) null else findKnownSecretSpan(text, at)) orelse urlSpan(text, 0, text.len, at, false, &url_cache, 0) orelse continue;
        if (span.prefix_end + span.value_len == text.len) return true;
    }
    return false;
}

test "joinLinesInsideSecrets rebuilds a secret that a line break splits" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const head = "sk-ant-api03-" ++ repeat("A", 40);
    try std.testing.expectEqualStrings(
        "Here is my key " ++ head ++ "BBBB thanks",
        try joinLinesInsideSecrets(arena, "Here is my key " ++ head ++ "\nBBBB thanks"),
    );
    // A key on its own line keeps the break before it, so it is still found.
    try std.testing.expectEqualStrings(
        "Here is my key\n" ++ head ++ "BBBB thanks",
        try joinLinesInsideSecrets(arena, "Here is my key\n" ++ head ++ "\r\nBBBB thanks"),
    );
    // An indented next line joins too, without its indent.
    try std.testing.expectEqualStrings(
        "  1) Paste it?\n     " ++ head ++ "BBBB done",
        try joinLinesInsideSecrets(arena, "  1) Paste it?\n     " ++ head ++ "\n     BBBB done"),
    );
    // A key split over three lines joins whole.
    try std.testing.expectEqualStrings(
        head ++ "BBBBCCCC done",
        try joinLinesInsideSecrets(arena, head ++ "\nBBBB\nCCCC done"),
    );
    try std.testing.expectEqualStrings(
        "Use this header\nBearer HEADPART1234567890TAIL done",
        try joinLinesInsideSecrets(arena, "Use this header\nBearer HEADPART1234567890\nTAIL done"),
    );
    // Lines that hold no secret stay as they are.
    const kept = "one line\nnext line\nthe key is\nhere";
    try std.testing.expectEqual(kept.ptr, (try joinLinesInsideSecrets(arena, kept)).ptr);
}

test "joinLinesInsideSecrets stops joining past the longest secret it needs whole" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Two thousand lines of key bytes after a key: the joins stop once the
    // joined part passes `max_cut_short_secret_len`, so the work stays linear.
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena, "sk-ant-api03-" ++ repeat("A", 40));
    for (0..2000) |_| try text.appendSlice(arena, "\n" ++ repeat("A", 15));
    const joined = try joinLinesInsideSecrets(arena, text.items);
    const first_break = std.mem.findScalar(u8, joined, '\n').?;
    try std.testing.expect(first_break > max_cut_short_secret_len);
    try std.testing.expect(first_break < 2 * max_cut_short_secret_len);
}

test "curl user values preserve split-token continuation for inner standalone secrets" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sk = "sk-proj-" ++ repeat("aB1c", 8);
    const vck = "vck_" ++ repeat("xY2z", 8);
    const ghp = "ghp_" ++ repeat("mN3p", 9);
    const pem_body = "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7";

    // Unquoted, attached, long-flag, quoted, joined, URL, escaped-newline, and
    // JSON-wrapped curl user credentials holding a standalone secret ending at
    // the break must keep masking the opaque continuation run on the next line.
    const split_cases = [_]struct { input: []const u8, suffix: []const u8, keep: ?[]const u8 = " ok" }{
        .{ .input = "curl -u " ++ sk ++ "\nSUF_UNQ1 ok", .suffix = "SUF_UNQ1" },
        .{ .input = "curl -u " ++ vck ++ "\nSUF_VCK1 ok", .suffix = "SUF_VCK1" },
        .{ .input = "curl -u " ++ ghp ++ "\nSUF_GHP1 ok", .suffix = "SUF_GHP1" },
        .{ .input = "curl -u user:" ++ sk ++ "\nSUF_USER1 ok", .suffix = "SUF_USER1" },
        .{ .input = "curl -u :" ++ sk ++ "\nSUF_COL1 ok", .suffix = "SUF_COL1" },
        .{ .input = "curl -u" ++ sk ++ "\nSUF_ATT1 ok", .suffix = "SUF_ATT1" },
        .{ .input = "curl --user=" ++ sk ++ "\nSUF_EQ1 ok", .suffix = "SUF_EQ1" },
        .{ .input = "curl --user " ++ sk ++ "\nSUF_SP1 ok", .suffix = "SUF_SP1" },
        .{ .input = "curl -u 'user':" ++ sk ++ "\nSUF_JOIN1 ok", .suffix = "SUF_JOIN1" },
        .{ .input = "curl -u \"" ++ sk ++ "\nSUF_DQ1\" ok", .suffix = "SUF_DQ1" },
        .{ .input = "curl -u \"API_KEY=foo bar\nSUF_DQ2\" ok", .suffix = "SUF_DQ2" },
        .{ .input = "curl -u \"password=foo bar\nSUF_DQ3\" ok", .suffix = "SUF_DQ3" },
        .{ .input = "curl -u \"API_KEY=$VAR\nSUF_DQ4\" ok", .suffix = "SUF_DQ4" },
        .{ .input = "curl -u '" ++ sk ++ "\nSUF_SQ1' ok", .suffix = "SUF_SQ1" },
        .{ .input = "curl -u \"curl -u " ++ sk ++ "\nSUF_NEST1\" ok", .suffix = "SUF_NEST1" },
        .{ .input = "curl -u " ++ sk ++ "\\nSUF_ESC1 ok", .suffix = "SUF_ESC1" },
        .{ .input = "curl -u user:" ++ sk ++ "\\nSUF_ESC2 ok", .suffix = "SUF_ESC2" },
        .{ .input = "{\"command\":\"curl -u " ++ sk ++ "\\nSUF_JSON1 ok\"}", .suffix = "SUF_JSON1" },
        .{ .input = "{\"command\":\"echo hi\\ncurl -u " ++ sk ++ "\\nSUF_JSON2 ok\"}", .suffix = "SUF_JSON2" },
        .{ .input = "{\"command\":\"echo hi\\ncurl -u \\\"" ++ sk ++ "\\nSUF_JSON3\\\" ok\"}", .suffix = "SUF_JSON3" },
        .{ .input = "curl -u https://user:pw@example.com/p?token=" ++ vck ++ "\nSUF_URL1 ok", .suffix = "SUF_URL1" },
        .{ .input = "curl -u https://user:pw\nSUF_URL2@example.com ok", .suffix = "SUF_URL2" },
        .{ .input = "echo " ++ repeat("x", 1100) ++ " && curl -u " ++ sk ++ "\nSUF_WIN1 ok", .suffix = "SUF_WIN1" },
        .{ .input = "curl -u sk-proj-" ++ repeat("A", 1100) ++ "\nSUF_LONG1 ok", .suffix = "SUF_LONG1" },
        .{ .input = "curl -u " ++ sk ++ "\r\n  SUF_IND1 ok", .suffix = "SUF_IND1" },
        .{ .input = "curl -u \"" ++ "-----BEGIN PRIVATE KEY-----\n" ++ pem_body ++ "\nSUF_PEM1\"", .suffix = "SUF_PEM1", .keep = null },
    };
    for (split_cases) |case| {
        errdefer std.debug.print("split case failed: {s}\n", .{case.suffix});
        const masked = try maskToolSecrets(arena, case.input);
        try std.testing.expect(std.mem.find(u8, masked, case.suffix) == null);
        if (case.keep) |keep| try std.testing.expect(std.mem.find(u8, masked, keep) != null);
        if (try std.json.validate(arena, case.input)) try std.testing.expect(try std.json.validate(arena, masked));
    }

    // `joinLinesInsideSecrets` also rejoins split standalone keys inside curl user values.
    try std.testing.expectEqualStrings(
        "curl -u " ++ sk ++ "SUF_J1 ok",
        try joinLinesInsideSecrets(arena, "curl -u " ++ sk ++ "\nSUF_J1 ok"),
    );
    try std.testing.expectEqualStrings(
        "curl -u \"" ++ sk ++ "SUF_J2\" ok",
        try joinLinesInsideSecrets(arena, "curl -u \"" ++ sk ++ "\nSUF_J2\" ok"),
    );
    try std.testing.expectEqualStrings(
        "curl -u \"API_KEY=foo barSUF_J3\" ok",
        try joinLinesInsideSecrets(arena, "curl -u \"API_KEY=foo bar\nSUF_J3\" ok"),
    );
    try std.testing.expectEqualStrings(
        "curl -u \"password=foo barSUF_J4\" ok",
        try joinLinesInsideSecrets(arena, "curl -u \"password=foo bar\nSUF_J4\" ok"),
    );
    try std.testing.expectEqualStrings(
        "curl -u \"API_KEY=$VARSUF_J5\" ok",
        try joinLinesInsideSecrets(arena, "curl -u \"API_KEY=$VAR\nSUF_J5\" ok"),
    );

    // Plain credentials, closed quotes, trailing colons, and PEM blocks that close
    // on the line must NOT mask the following line.
    const keep_cases = [_]struct { input: []const u8, keep: []const u8 }{
        .{ .input = "curl -u alice:secret\necho done", .keep = "echo done" },
        .{ .input = "curl -u alice:plainpass\necho ok", .keep = "echo ok" },
        .{ .input = "curl -u \"alice:secret\"\necho done", .keep = "echo done" },
        .{ .input = "curl -u \"API_KEY=foo\"bar\nKEEP", .keep = "KEEP" },
        .{ .input = "curl -u \"API_KEY=$VAR\"\nKEEP", .keep = "KEEP" },
        .{ .input = "curl -u \"API_KEY=foo bar\"\nKEEP", .keep = "KEEP" },
        .{ .input = "curl -u \"" ++ sk ++ "\"\necho done", .keep = "echo done" },
        .{ .input = "curl -u " ++ sk ++ ":\necho done", .keep = "echo done" },
        .{ .input = "curl -u https://user:secret@example.com\necho done", .keep = "echo done" },
        .{ .input = "{\"command\":\"echo hi\\ncurl -u alice:secret\\necho done\"}", .keep = "echo done" },
        .{ .input = "curl -u '-----BEGIN PRIVATE KEY-----\n" ++ pem_body ++ "\n-----END PRIVATE KEY-----'\necho done", .keep = "echo done" },
    };
    for (keep_cases) |case| {
        errdefer std.debug.print("keep case failed: {s}\n", .{case.input});
        const masked = try maskToolSecrets(arena, case.input);
        try std.testing.expect(std.mem.find(u8, masked, case.keep) != null);
        try std.testing.expect(std.mem.find(u8, masked, pem_body) == null);
    }
    for ([_][]const u8{
        "curl -u alice:secret\necho done",
        "curl -u \"API_KEY=foo\"bar\nKEEP",
        "curl -u \"alice:secret\nKEEP\"",
        "curl -u \"API_KEY=$VAR\"\nKEEP",
        "curl -u \"API_KEY=foo bar\"\nKEEP",
        "curl -u 'API_KEY=foo bar\nKEEP'",
    }) |unjoined| {
        errdefer std.debug.print("unexpected join: {s}\n", .{unjoined});
        try std.testing.expectEqual(unjoined.ptr, (try joinLinesInsideSecrets(arena, unjoined)).ptr);
    }
}

test "seeded fuzz curl user split tokens always redact opaque next-line suffixes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var prng = std.Random.DefaultPrng.init(0x2026_1230);
    const rng = prng.random();
    const flags = [_][]const u8{ "-u ", "-u", "--user ", "--user=" };
    const heads = [_][]const u8{
        "sk-proj-" ++ repeat("aB1c", 6),
        "vck_" ++ repeat("xY2z", 6),
        "ghp_" ++ repeat("mN3p", 9),
    };
    const breaks = [_][]const u8{ "\n", "\r\n", "\\n", "\\r\\n" };
    for (0..80) |iter| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        const fl = flags[rng.uintLessThan(usize, flags.len)];
        const head = heads[rng.uintLessThan(usize, heads.len)];
        const br = breaks[rng.uintLessThan(usize, breaks.len)];
        const suffix = try arena.print("SUFFUZZ{d}X{x}", .{ iter, rng.int(u16) });
        const user_prefix = if (rng.boolean()) "svc:" else "";
        const input = if (br[0] == '\\' and rng.boolean())
            try arena.print("{{\"command\":\"echo ok\\ncurl {s}{s}{s}{s}{s} keep{d}\"}}", .{ fl, user_prefix, head, br, suffix, iter })
        else
            try arena.print("curl {s}{s}{s}{s}{s} keep{d}", .{ fl, user_prefix, head, br, suffix, iter });
        const masked = try maskToolSecrets(arena, input);
        try std.testing.expect(std.mem.find(u8, masked, suffix) == null);
        const keep = try arena.print("keep{d}", .{iter});
        try std.testing.expect(std.mem.find(u8, masked, keep) != null);
    }
}

/// `text` with the parts of secrets that start a line after a break masked. A
/// break is a line feed, with or without a carriage return, or its JSON escape
/// (`\n`, `\r\n`), since tool payloads keep JSON text. After a break and the
/// next line's indent:
///
/// - A secret of its own reads `[redacted]` here, because `maskSecrets`, which
///   looks at the byte before a secret, misses one after the `n` of an escaped
///   break.
/// - Otherwise, where a secret that masking finds before the break ends at it,
///   the run of secret bytes that starts the next line reads `[redacted]`, and
///   so does each further line the run reaches whole, up to
///   `max_cut_short_secret_len` bytes.
///
/// The part before the break is left to `maskSecrets`, and a secret whose part
/// before the break is too short to be found is not masked here. Returns
/// `text` when it masks nothing; otherwise the result is allocated in `arena`.
/// Also puts each part it masks in `ranges` when one is given, as offsets in
/// `text`.
fn secretTails(arena: std.mem.Allocator, text: []const u8, ranges: ?*std.ArrayList(MaskRange)) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var copied: usize = 0;
    var line_start: usize = 0;
    // Where the last secret value masked here ended, when that was at a
    // line break: such a value can go on in the next line, as a secret that
    // ends its line can.
    var value_end_break: ?usize = null;
    var line_ends: RealLineEnds = .{ .text = text, .json = try std.json.validate(arena, text), .ranges = ranges };
    var i: usize = 0;
    while (i < text.len) {
        const break_len = lineBreakLen(text, i);
        if (break_len == 0) {
            i += 1;
            continue;
        }
        const next = indentEnd(text, i + break_len);
        if (next >= text.len or !inSecretRun(text[next])) {
            i += break_len;
            line_start = i;
            continue;
        }
        // A line that starts with a secret is that secret's own. One whose
        // key starts later in its first run, after the `.` or `:` of a name,
        // can also be the tail of a secret that ends the line before; then
        // the tail is masked with that secret in it.
        const ends_secret = value_end_break == i or secretEndsLine(text[line_start..i], text[i + break_len ..]);
        if (try maskSecretsFrom(arena, &out, &copied, &line_ends, next)) {
            value_end_break = if (lineBreakLen(text, copied) > 0) copied else null;
            i = copied;
            // The secret's own line, so a split tail after it is masked too.
            line_start = next;
            continue;
        }
        if (!ends_secret) {
            i += break_len;
            line_start = i;
            continue;
        }
        // The split tail: the run that starts the next line, with every
        // secret that starts in it, and each further line the run reaches
        // whole and that starts no secret of its own.
        var run_start = next;
        var masked_bytes: usize = 0;
        while (true) {
            const run_end = secretRunEnd(text, run_start);
            const extent = maskedExtent(&line_ends, run_start, run_end, null);
            try out.appendSlice(arena, text[copied..run_start]);
            try writeTailMask(arena, &out, &line_ends, run_start, extent.end, false);
            masked_bytes += extent.end - run_start;
            copied = extent.end;
            if (extent.end > run_end) {
                try maskWordAfterQuote(arena, &out, &copied, &line_ends, extent.closing_quote);
                value_end_break = if (lineBreakLen(text, copied) > 0) copied else null;
                break;
            }
            const chain_break = lineBreakLen(text, run_end);
            if (chain_break == 0 or masked_bytes > max_cut_short_secret_len) break;
            const chain_next = indentEnd(text, run_end + chain_break);
            if (chain_next >= text.len or !inSecretRun(text[chain_next]) or
                secretValueAt(&line_ends, chain_next) != null) break;
            run_start = chain_next;
        }
        i = copied;
        line_start = copied;
    }
    if (copied == 0) return text;
    try out.appendSlice(arena, text[copied..]);
    return out.items;
}

/// Writes to `out`, from `copied.*`, the text up to and with the value of the
/// secret that `lineStartSecretValue` finds at `at` masked, and the shell
/// word after its closing quote. Returns false when no secret starts at `at`.
fn maskSecretsFrom(
    arena: std.mem.Allocator,
    out: *std.ArrayList(u8),
    copied: *usize,
    line_ends: *RealLineEnds,
    at: usize,
) !bool {
    const text = line_ends.text;
    const value = lineStartSecretValue(line_ends, at) orelse return false;
    try out.appendSlice(arena, text[copied.*..value.start]);
    try writeTailMask(arena, out, line_ends, value.start, value.end, value.start > 0 and text[value.start - 1] == '\'');
    copied.* = value.end;
    try maskWordAfterQuote(arena, out, copied, line_ends, value.closing_quote);
    return true;
}

/// Writes to `out`, from `copied.*`, the rest of the shell word after the
/// `closing` quote at `copied.*` masked: a shell word goes on after its
/// closing quote, as `KEY='a'b'c'` is `abc`, through each unquoted run and
/// each part in the same quotes, with every secret that starts in them
/// (`maskedExtent`). A part in the other quotes is left: in a tool payload a
/// `"` ends the JSON string.
fn maskWordAfterQuote(
    arena: std.mem.Allocator,
    out: *std.ArrayList(u8),
    copied: *usize,
    line_ends: *RealLineEnds,
    closing: ?u8,
) !void {
    const text = line_ends.text;
    const json = line_ends.json;
    var quote = Quote.at(text, copied.*, closing orelse return, json) orelse return;
    var at = copied.* + quote.len();
    while (at < text.len) {
        const in_quotes = quote.isAt(text, at);
        if (!in_quotes and !inSecretRun(text[at])) return;
        const part_start = if (in_quotes) at + quote.len() else at;
        const part_end = if (in_quotes) quote.partEnd(text, part_start, json) else secretRunEnd(text, at);
        const extent = maskedExtent(line_ends, part_start, part_end, if (in_quotes) quote.byte else null);
        if (extent.end > part_start) {
            try out.appendSlice(arena, text[copied.*..part_start]);
            try writeTailMask(arena, out, line_ends, part_start, extent.end, in_quotes and quote.byte == '\'');
            copied.* = extent.end;
        }
        if (extent.end > part_end) {
            quote = Quote.at(text, copied.*, extent.closing_quote orelse return, json) orelse return;
            at = copied.* + quote.len();
        } else if (in_quotes) {
            if (!quote.isAt(text, part_end)) return;
            at = part_end + quote.len();
        } else at = part_end;
    }
}

/// A shell quote in a tool payload: the byte itself, or, in a JSON payload, a
/// `"` written as the escape `\"`. There a bare `"` ends the JSON string, not
/// a part of the word.
const Quote = struct {
    byte: u8,
    escaped: bool,

    /// The quote `byte` at `index` in `text`, bare or as the escape `\"`,
    /// or null. In a `json` payload a `"` is only its escape.
    fn at(text: []const u8, index: usize, byte: u8, json: bool) ?Quote {
        if (byte == '"' and isEscapedQuote(text, index)) return .{ .byte = byte, .escaped = true };
        if (json and byte == '"') return null;
        if (index < text.len and text[index] == byte) return .{ .byte = byte, .escaped = false };
        return null;
    }

    fn len(self: Quote) usize {
        return if (self.escaped) 2 else 1;
    }

    fn isAt(self: Quote, text: []const u8, index: usize) bool {
        if (self.escaped) return isEscapedQuote(text, index);
        return index < text.len and text[index] == self.byte;
    }

    /// Where the part that starts at `index`, after this opening quote,
    /// ends: before its closing quote, at a real line break, or at the end.
    fn partEnd(self: Quote, text: []const u8, index: usize, json: bool) usize {
        if (self.escaped) return beforeQuoteEscape(text, index, quotedPartEnd(text, index, self.byte));
        if (!json or self.byte != '\'') return quotedPartEnd(text, index, self.byte);
        // In a JSON payload a bare `"` ends the JSON string, so a part in
        // `'` does not read past it.
        var end = index;
        while (end < text.len and text[end] != '\'' and text[end] != '\n' and text[end] != '\r' and
            !(text[end] == '"' and !escapesQuote(text, index, end))) end += 1;
        return end;
    }
};

/// Whether the `"` at `end` in `text` is escaped: an odd run of backslashes
/// in `text[start..end]` comes right before it.
fn escapesQuote(text: []const u8, start: usize, end: usize) bool {
    var at = end;
    while (at > start and text[at - 1] == '\\') at -= 1;
    return (end - at) % 2 == 1;
}

/// Where a value in `text[start..end]` ends when a bare `"`, the end of the
/// JSON string, comes inside it: at that `"`, or at `end`.
fn beforeBareQuote(text: []const u8, start: usize, end: usize) usize {
    var at = start;
    while (std.mem.findScalarPos(u8, text[0..end], at, '"')) |quote| : (at = quote + 1) {
        if (!escapesQuote(text, start, quote)) return quote;
    }
    return end;
}

/// Whether the JSON escape `\"` starts at `at` in `text`.
fn isEscapedQuote(text: []const u8, at: usize) bool {
    return at + 1 < text.len and text[at] == '\\' and text[at + 1] == '"';
}

/// A part of a text that masking hides, `text[start..end]`, and whether
/// `writeMask` writes a `'` after its marker, unless one comes right after.
const MaskRange = struct { start: usize, end: usize, closes_quote: bool = false };

/// `writeMask` for the tails pass, which also keeps the part in
/// `line_ends.ranges` when that is set.
fn writeTailMask(arena: std.mem.Allocator, out: *std.ArrayList(u8), line_ends: *RealLineEnds, from: usize, to: usize, opened: bool) !void {
    const text = line_ends.text;
    try writeMask(arena, out, text, from, to, opened);
    if (line_ends.ranges) |ranges| {
        const closes_quote = opened or std.mem.findScalar(u8, text[from..to], '\'') != null;
        try ranges.append(arena, .{ .start = from, .end = to, .closes_quote = closes_quote });
    }
}

/// `text`, a tool's arguments or result, masked as `/trace` writes it: the
/// secrets `maskSecrets` finds and the parts of secrets after a line break
/// that `maskSecretTailsAfterBreaks` masks, both found in `text` itself and
/// masked once, so neither reads the other's `[redacted]` and loses a key,
/// a flag, or a command that a secret needs. In a JSON document every part
/// stays in the string it starts in. Then a secret that a cut marker
/// ends, as `maskSecretsCutShort` masks it. Returns `text` when it masks
/// nothing; otherwise the result is allocated in `arena`.
pub fn maskToolSecrets(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const u8 {
    var found_tails: std.ArrayList(MaskRange) = .empty;
    _ = try secretTails(arena, text, &found_tails);
    // In a JSON document each tail is cut to the whole units of the string it
    // starts in before the join, as `SecretSpans` cuts its own spans, so a
    // tail that a cut payload lets run on never joins a later string's secret
    // into a part that is then cut short. The tails come in order.
    var reader: SegmentReader = .init(text);
    var tails: std.ArrayList(MaskRange) = .empty;
    for (found_tails.items) |tail| {
        if (tail.start < reader.pos) continue;
        if (!reader.advanceTo(tail.start)) reader = .plainAt(text, tail.start);
        const whole: SecretSpan = .{ .prefix_end = tail.start, .value_len = tail.end - tail.start, .kind = "tool_text" };
        const kept = reader.inJsonString(whole) orelse continue;
        try tails.append(arena, .{ .start = kept.prefix_end, .end = kept.prefix_end + kept.value_len, .closes_quote = tail.closes_quote });
    }
    var spans: SecretSpans = .{ .text = text };
    var next_span = spans.next();
    var t: usize = 0;
    var writer: CutShortWriter = .{ .orig = text };
    var written: usize = 0;
    while (true) {
        const span_range: ?MaskRange = if (next_span) |span| .{ .start = span.prefix_end, .end = span.prefix_end + span.value_len } else null;
        const tail_range: ?MaskRange = if (t < tails.items.len) tails.items[t] else null;
        var range = if (span_range != null and (tail_range == null or span_range.?.start <= tail_range.?.start)) span_range.? else tail_range orelse break;
        // Join every part, of either kind, that starts before this one ends.
        var grew = true;
        while (grew) {
            grew = false;
            while (t < tails.items.len and tails.items[t].start <= range.end) : (t += 1) {
                range.end = @max(range.end, tails.items[t].end);
                range.closes_quote = range.closes_quote or tails.items[t].closes_quote;
                grew = true;
            }
            while (next_span) |span| {
                if (span.prefix_end > range.end) break;
                range.end = @max(range.end, span.prefix_end + span.value_len);
                next_span = spans.next();
                grew = true;
            }
        }
        if (range.start < written) range.start = written;
        if (range.end <= range.start) continue;
        const start = range.start;
        try writer.appendUnmasked(arena, written, start);
        try writer.appendRedaction(arena);
        if (range.closes_quote and !(range.end < text.len and text[range.end] == '\'')) try writer.out.append(arena, '\'');
        written = @max(range.end, start);
    }
    if (writer.out.items.len == 0) return maskCutShortMarkers(arena, text);
    try writer.appendUnmasked(arena, written, text.len);
    return writer.out.items;
}

/// Writes `[redacted]` to `out` for `text[from..to]`, and after it one `'`
/// when the masked value `opened` with `'` or the masked bytes hold a `'`,
/// unless a `'` comes right after them. `maskSecretsCutShort` reads the
/// masked text again and reads a value in `'` up to the next `'`: the one
/// written here stands where the first hidden one was, or closes a value
/// that the end of its JSON string or line cut. Without it the second pass
/// reads on into the next field or line and hides the key of the secret
/// there, which then shows in plain text.
fn writeMask(arena: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8, from: usize, to: usize, opened: bool) !void {
    try out.appendSlice(arena, redaction_marker);
    if (to < text.len and text[to] == '\'') return;
    if (opened or std.mem.findScalar(u8, text[from..to], '\'') != null) try out.append(arena, '\'');
}

/// Where the quoted part that starts at `at` in `text`, after its opening
/// `quote`, ends: at its closing quote, at a real line break, or at the end
/// of `text`, as `assignmentValueSpan` reads a quoted value.
fn quotedPartEnd(text: []const u8, at: usize, quote: u8) usize {
    var end = at;
    while (end < text.len and text[end] != quote and text[end] != '\n' and text[end] != '\r') end += 1;
    return end;
}

/// Where the run of secret bytes that starts at `at` in `text` ends.
fn secretRunEnd(text: []const u8, at: usize) usize {
    var end = at;
    while (end < text.len and inSecretRun(text[end])) end += 1;
    return end;
}

/// Where a masked part of `text` ends, and the quote that closes it there.
const MaskedExtent = struct {
    end: usize,
    closing_quote: ?u8,
};

/// How far masking `text[from..to]`, a value or a tail that `closing`
/// closes, if anything, must reach: past `to` to the end of each secret that
/// starts in it and ends later, and so on from there. Masking a secret's
/// start without its value would hide its key or prefix from `maskSecrets`
/// and leave the value in plain text. Secrets are found as `maskSecrets`
/// finds them, at every byte, and right after the `n` of an escaped break
/// the text is read from there, as a line's start. A secret's value ends as
/// in shell text: an unquoted one at whitespace or a line break, a quoted
/// one at its closing quote.
///
/// A byte inside an assignment value found here is read only when a secret
/// that starts there can end after that value (`mayLeaveValue`). Any other
/// secret that starts there ends at or before the byte that ends the value,
/// so it cannot reach further, and skipping it keeps each byte read about
/// once, not once for each key in a run like `TOKEN=TOKEN=...`.
fn maskedExtent(line_ends: *RealLineEnds, from: usize, to: usize, closing: ?u8) MaskedExtent {
    const text = line_ends.text;
    var extent: MaskedExtent = .{ .end = to, .closing_quote = closing };
    var cover: ?SecretValue = null;
    // Where the unquoted run that holds `at` ends within its line, kept as
    // `at` moves, so a run is read once, not once for each key in it. As
    // `secretValueAt` reads a value only within its line, so does this.
    var run_end: usize = 0;
    var at = from;
    while (at < extent.end) : (at += 1) {
        if (cover) |value| {
            if (at >= value.start and at < value.end) {
                if (run_end <= at) run_end = unquotedRunEnd(text[0..line_ends.of(at)], at);
                if (!mayLeaveValue(text, at, run_end)) continue;
            }
        }
        const value = secretValueAt(line_ends, at) orelse continue;
        if (value.end > extent.end) extent = .{ .end = value.end, .closing_quote = value.quote };
        if (value.assignment and (cover == null or value.end > cover.?.end)) cover = value;
    }
    return extent;
}

/// Whether a secret that starts at `at` in `text`, inside an assignment's
/// value, can end after that value. Such a value ends at whitespace, a line
/// break, or a quote, and only three secrets read on past those: a URL's
/// credentials, which end at their `@`, a `Bearer ` token, whose prefix
/// holds a space, and an assignment whose value is in quotes, bare or
/// escaped, or runs on into a quoted part (`runsOnAt`), as in `KEY=x="y z"`,
/// which ends at that part's quote. `run_end` is where the unquoted run that
/// holds `at` ends (`unquotedRunEnd`), as it does for the value after the
/// key. Its key starts where `findSecretSpan` lets one start: not right
/// after a key's own byte (`insideKeyWord`), but right after a terminal
/// escape sequence, right after an escaped break, as
/// `secretValueAt` reads one, and after a `"`, whose assignment reads its
/// value to the next `"`.
fn mayLeaveValue(text: []const u8, at: usize, run_end: usize) bool {
    if (url_reader.hasSchemeAt(text, at) or std.mem.startsWith(u8, text[at..], "Bearer ")) return true;
    if (insideKeyWord(text, at) and !afterEscape(text, at)) return false;
    var eq = at;
    while (eq < text.len and isAssignmentKeyChar(text[eq])) eq += 1;
    if (eq == at or eq + 1 >= text.len or text[eq] != '=') return false;
    const value_start = eq + 1;
    if (text[value_start] == '\'' or text[value_start] == '"' or escapedQuoteAt(text, value_start) != null) return true;
    return (at > 0 and text[at - 1] == '"') or runsOnAt(text, value_start, run_end) != null;
}

/// Whether `at` in `text` comes right after the JSON escape of a line feed,
/// a carriage return, or a tab.
fn afterEscape(text: []const u8, at: usize) bool {
    return at >= 2 and text[at - 2] == '\\' and
        (text[at - 1] == 'n' or text[at - 1] == 'r' or text[at - 1] == 't');
}

/// The value of a secret that starts at `at` in `text`: `text[start..end]`,
/// the quote that ends it, if it is an assignment value that a quote ends
/// (`AssignmentValueSpan.quote`), and whether it is an assignment's value at
/// all.
const SecretValue = struct {
    start: usize,
    end: usize,
    quote: ?u8,
    assignment: bool,
};

/// The value of the secret that masking finds at `at` in `text`, whose line
/// ends at `line_end` (`realLineEnd`). Only the keys, tokens, and URL
/// credentials that a line break can split are found, as `maskSecrets` finds
/// them; a password or cookie value ends with its line. Right after a JSON
/// escape, such as the `n` of an escaped break, the text is read from `at`,
/// as a line's start. Its value ends as
/// in shell text: an unquoted one at whitespace or the line's end, one that
/// a quote ends at that quote, over line breaks, and a URL's credentials at
/// their `@`. A quote ends a value in quotes and the value of a `"KEY=value"`
/// assignment, which runs to the next `"`. So the line is read to its end,
/// and past it only for such a value that reaches it or opens at it, or a
/// URL that starts at `at`; that value then ends at the next quote of its
/// kind and a URL at the next `/`, so each byte is read about twice.
fn secretValueAt(line_ends: *RealLineEnds, at: usize) ?SecretValue {
    const text = line_ends.text;
    const line_end = line_ends.of(at);
    const json = line_ends.json;
    // No secret starts at a line break.
    if (at >= line_end) return null;
    const view_start = if (afterEscape(text, at)) at else 0;
    const in_line = findKnownSecretSpan(text[view_start..line_end], at - view_start) orelse
        urlSpan(text, view_start, line_end, at, json, &line_ends.url_cache, view_start);
    var span = in_line;
    const read_on = if (in_line) |found|
        view_start + found.prefix_end + found.value_len == line_end and found.quote != null
    else
        (line_end > at and (text[line_end - 1] == '\'' or text[line_end - 1] == '"')) or
            url_reader.hasSchemeAt(text, at) or
            // A `"KEY=` that ends its line: its value starts on the next.
            (at > view_start and text[at - 1] == '"' and text[line_end - 1] == '=');
    if (read_on) {
        const full = findKnownSecretSpan(text[view_start..], at - view_start) orelse
            urlSpan(text, view_start, text.len, at, json, &line_ends.url_cache_full, view_start);
        if (full) |whole| {
            if (whole.quote != null or std.mem.eql(u8, whole.kind, "url_credentials")) span = whole;
        }
    }
    const found = span orelse return null;
    const start = view_start + found.prefix_end;
    var end = start + found.value_len;
    // The value of a `"KEY=value"` assignment ends at a `"`, which in a tool
    // payload is the JSON escape `\"`; its backslash is part of the escape.
    if (found.quote == '"' and text[start - 1] != '"') end = beforeQuoteEscape(text, start, end);
    if (json) {
        // A value that a bare `"` opens starts after the end of the JSON string.
        if (found.quote == '"' and text[start - 1] == '"' and !escapesQuote(text, view_start, start - 1)) return null;
        // A bare `"` ends the JSON string, so no value reads past it.
        end = beforeBareQuote(text, start, end);
    }
    return .{
        .start = start,
        .end = end,
        .quote = found.quote,
        .assignment = std.mem.eql(u8, found.kind, "assignment"),
    };
}

/// `realLineEnd` for each place `maskSecretTailsAfterBreaks` asks about, which
/// only moves forward, so a text with no line break is read once, not once
/// for each place.
const RealLineEnds = struct {
    text: []const u8,
    /// Whether `text` is a whole JSON document, as tool arguments and the
    /// shell's results are. There a shell `"` is the escape `\"` and a bare
    /// `"` ends a JSON string. A cut piece or other text keeps the rules
    /// that read a bare `"` as a shell quote.
    json: bool = false,
    /// Where `secretTails` puts each part it masks, if anywhere.
    ranges: ?*std.ArrayList(MaskRange) = null,
    from: usize = 1,
    end: usize = 0,
    url_cache: url_reader.SpanCache = .{},
    url_cache_full: url_reader.SpanCache = .{},

    fn of(self: *RealLineEnds, at: usize) usize {
        if (at < self.from or at > self.end) {
            self.from = at;
            self.end = realLineEnd(self.text, at);
        }
        return self.end;
    }
};

/// Where the line that holds `at` in `text` ends for a secret's value: at
/// the next line feed or JSON-escaped one, or at the end of `text`. An
/// escaped backslash before an `n`, as in `\\n`, is a backslash and an `n`.
fn realLineEnd(text: []const u8, at: usize) usize {
    var end = at;
    while (end < text.len) {
        if (text[end] == '\n' or text[end] == '\r') return end;
        if (text[end] == '\\' and end + 1 < text.len) {
            if (text[end + 1] == 'n' or (text[end + 1] == 'r' and std.mem.startsWith(u8, text[end + 2 ..], "\\n"))) return end;
            end += 2;
        } else end += 1;
    }
    return text.len;
}

/// The length of the line break at `at` in `text`: a line feed, a carriage
/// return and line feed, or the JSON escape of either; 0 when none starts there.
fn lineBreakLen(text: []const u8, at: usize) usize {
    const rest = text[at..];
    if (std.mem.startsWith(u8, rest, "\n")) return 1;
    if (std.mem.startsWith(u8, rest, "\r\n")) return 2;
    if (std.mem.startsWith(u8, rest, "\r")) return 1;
    if (std.mem.startsWith(u8, rest, "\\n")) return 2;
    if (std.mem.startsWith(u8, rest, "\\r\\n")) return 4;
    return 0;
}

/// The first byte at or after `at` past a line's indent: spaces, tabs, the JSON
/// escape of a tab (`\t`), since tool payloads keep JSON text, and the rule
/// (`│`) a code block or a quote draws before each line.
fn indentEnd(text: []const u8, at: usize) usize {
    const rule = "\xe2\x94\x82";
    var end = at;
    while (end < text.len) {
        if (text[end] == ' ' or text[end] == '\t') {
            end += 1;
        } else if (std.mem.startsWith(u8, text[end..], "\\t")) {
            end += 2;
        } else if (std.mem.startsWith(u8, text[end..], rule)) {
            end += rule.len;
        } else break;
    }
    return end;
}

/// Whether the transcript line that starts at `at` in `text` starts a secret
/// of its own, as `lineSecretSpan` finds one. Transcript text breaks only at
/// real line feeds, where every secret ends, so it is read to its end.
fn startsOwnSecret(text: []const u8, at: usize) bool {
    return lineSecretSpan(text, at, text.len, max_cut_short_secret_len) != null;
}

/// The first secret that masking finds in `text[at..end]` that starts in its
/// first run of secret bytes, at most `starts` bytes in, with its offsets
/// counted from `at`. The text is read from `at`, so a byte before it, such
/// as the `n` of an escaped break, does not hide the secret. Inside the run a
/// secret starts only after a byte that cannot be part of a key's name, such
/// as the `.` of `CFG.API_KEY=` or the `:` of `Authorization:Bearer`, or after
/// a terminal escape sequence (`insideKeyWord`).
/// `max_cut_short_secret_len` starts cover any real name's prefix, so a long
/// run costs no more than a short one.
fn lineSecretSpan(text: []const u8, at: usize, end: usize, starts: usize) ?SecretSpan {
    const line = text[at..end];
    const last_start = @min(line.len, starts);
    var start: usize = 0;
    while (start < last_start and inSecretRun(line[start])) : (start += 1) {
        if (insideKeyWord(line, start)) continue;
        if (findSecretSpan(line, start)) |span| return span;
    }
    return null;
}

/// The part of a secret that `maskSecretTailsAfterBreaks` masks,
/// `text[start..end]`, and the quote that closes it at `end`, if any.
const MaskedValue = struct {
    start: usize,
    end: usize,
    closing_quote: ?u8,
};

/// The value of the secret that starts the tool payload line at `at` in
/// `text` (`secretValueAt`), with every secret that starts in it
/// (`maskedExtent`).
fn lineStartSecretValue(line_ends: *RealLineEnds, at: usize) ?MaskedValue {
    const value = secretValueAt(line_ends, at) orelse return null;
    const extent = maskedExtent(line_ends, value.start, value.end, value.quote);
    return .{ .start = value.start, .end = extent.end, .closing_quote = extent.closing_quote };
}

test "maskSecretTailsAfterBreaks masks the part of a secret after a line break" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const head = "sk-ant-api03-" ++ repeat("A", 40);
    try std.testing.expectEqualStrings(
        "{\"answer\":\"" ++ head ++ "\\n[redacted] ok\"}",
        try secretTails(arena, "{\"answer\":\"" ++ head ++ "\\nTAIL6677 ok\"}", null),
    );
    try std.testing.expectEqualStrings(
        head ++ "\r\n   [redacted] ok",
        try secretTails(arena, head ++ "\r\n   TAIL6677 ok", null),
    );
    try std.testing.expectEqualStrings(
        "Bearer HEADPART1234567890\\r\\n[redacted]\\n[redacted] end",
        try secretTails(arena, "Bearer HEADPART1234567890\\r\\nTAIL1\\nTAIL2 end", null),
    );
    try std.testing.expectEqualStrings(
        "{\"answer\":\"" ++ head ++ "\\n\\t[redacted] ok\"}",
        try secretTails(arena, "{\"answer\":\"" ++ head ++ "\\n\\tTAILESCTAB1 ok\"}", null),
    );
    // A break after text that is not a secret, or an escaped backslash, stays.
    const kept = "one line\nnext line\\nmore\\\\nTAIL";
    try std.testing.expectEqual(kept.ptr, (try secretTails(arena, kept, null)).ptr);
}

test "a secret whose key starts inside the first run of the next line stays masked" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const head = "sk-ant-api03-" ++ repeat("A", 40);
    // Tool payloads, as `/trace` masks them: the key or `Bearer` starts after
    // the `.` or `:` of a name, not at the line's start, so the run can be
    // the first secret's tail too, and it is masked with the second secret.
    try std.testing.expectEqualStrings(
        "{\"command\":\"echo ok # " ++ head ++ "\\n[redacted]'\"}",
        try secretTails(arena, "{\"command\":\"echo ok # " ++ head ++ "\\nCFG.API_KEY='LEAKB1CFGKEY11111'\"}", null),
    );
    try std.testing.expectEqualStrings(
        "{\"command\":\"echo ok # " ++ head ++ "\\n[redacted]\"}",
        try secretTails(arena, "{\"command\":\"echo ok # " ++ head ++ "\\nAuthorization:Bearer LEAKB2AUTHBEARER22222\"}", null),
    );
    // The third line of a split secret's chain.
    const chain = try maskToolSecrets(arena, head ++ "\nTAIL1\nCFG.API_KEY='CHAIN3LEAK999'");
    try std.testing.expect(std.mem.find(u8, chain, "CHAIN3LEAK999") == null);
    try std.testing.expect(std.mem.find(u8, chain, "TAIL1") == null);
    // Transcript text: the break before such a line stays, so the second
    // secret keeps its key and is found.
    const cfg_line = head ++ "\nCFG.API_KEY='LEAKB3TCFGKEY33333'";
    try std.testing.expectEqual(cfg_line.ptr, (try joinLinesInsideSecrets(arena, cfg_line)).ptr);
    const bearer_line = "API_KEY=FIRSTSECRET12345\nAuthorization:Bearer LEAKB4TAUTHBEARER44444";
    try std.testing.expectEqual(bearer_line.ptr, (try joinLinesInsideSecrets(arena, bearer_line)).ptr);
}

test "a key right after a terminal escape sequence in a line's first run is a key of its own across a break" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const head = "sk-ant-api03-" ++ repeat("A", 40);
    // `ESC 7` ends at `7`, so the token after it starts a key, and the break
    // before its line stays, as it does before a key with no escape.
    const styled_line = head ++ "\n\x1b7ghp_" ++ repeat("B", 36) ++ " thanks";
    try std.testing.expectEqual(styled_line.ptr, (try joinLinesInsideSecrets(arena, styled_line)).ptr);
    // A long token after the escape that ends its line, and starts before
    // the window of the line's end that is read first, still ends the line.
    const long_line = "key \x1b7sk-ant-api03-" ++ repeat("A", 1100);
    try std.testing.expectEqualStrings(long_line ++ "BBBB thanks", try joinLinesInsideSecrets(arena, long_line ++ "\nBBBB thanks"));
    // Inside another assignment's value, a styled assignment can start, and
    // its quoted value can read past that value's end, as one with no escape
    // can; a key that starts inside a word cannot.
    const styled = "x\x1b7passwd='a b'";
    try std.testing.expect(mayLeaveValue(styled, 3, unquotedRunEnd(styled, 3)));
    const in_word = "xXpasswd='a b'";
    try std.testing.expect(!mayLeaveValue(in_word, 2, unquotedRunEnd(in_word, 2)));
}

test "a quoted value or a URL's credentials stay whole across an escaped break" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const head = "sk-ant-api03-" ++ repeat("A", 40);
    const masked = "{\"command\":\"echo ok\\nDATABASE_URL='[redacted]'\"}";
    // A quoted value runs to its closing quote, over an escaped break or an
    // escaped backslash before an `n`.
    for ([_][]const u8{
        "{\"command\":\"echo ok\\nDATABASE_URL='postgres://u:p@h\\npart2 LEAKDBMULTI111'\"}",
        "{\"command\":\"echo ok\\nDATABASE_URL='postgres://u:p@h\\\\npart2 LEAKDBESC222'\"}",
        "{\"command\":\"echo ok\\nDATABASE_URL='postgres://u:p@h\\npart2;LEAKDBSEMI333'\"}",
        "{\"command\":\"echo ok\\nDATABASE_URL='postgres://u:p@h\\r\\npart2 LEAKDBCRLF'\"}",
    }) |input| {
        try std.testing.expectEqualStrings(masked, try maskToolSecrets(arena, input));
    }
    // A quote left open stops before the next line's own secret, whose
    // opening quote would otherwise close it.
    try std.testing.expectEqualStrings(
        "{\"command\":\"echo ok\\nAPI_KEY='[redacted]'\"}",
        try secretTails(arena, "{\"command\":\"echo ok\\nAPI_KEY='FIRSTOPEN1\\nTOKEN='LEAKSECONDQ22'\"}", null),
    );
    // The shell reads the bytes right after a closing quote as part of the
    // same value.
    try std.testing.expectEqualStrings(
        "{\"command\":\"echo ok\\nAPI_KEY='[redacted]'[redacted] KP\"}",
        try secretTails(arena, "{\"command\":\"echo ok\\nAPI_KEY='FAKEJ1Q'FAKEJ2Q KP\"}", null),
    );
    // An escaped backslash before an `n` reads as a break too, so a second
    // quoted value after it is its own secret, at a line's start or not.
    for ([_][]const u8{
        "{\"command\":\"echo ok\\nAPI_KEY='FAKEA1Q\\\\nTOKEN='FAKEA2Q' KP\"}",
        "{\"command\":\"echo ok\\nAPI_KEY='FAKEF1Q\\\\\\\\\\\\nTOKEN='FAKEF2Q' KP\"}",
        "{\"command\":\"API_KEY='FAKES1Q\\\\nTOKEN='FAKES2Q' KP\"}",
        "{\"command\":\"export API_KEY='FAKET1Q\\\\nTOKEN='FAKET2Q' KP\"}",
        "{\"command\":\"echo ok; API_KEY='FAKEK1Q\\\\nTOKEN='FAKEK2Q' KP\"}",
        "{\"command\":\"echo ok && API_KEY='FAKEU1Q\\\\nTOKEN='FAKEU2Q' ./run\"}",
    }) |input| {
        const out = try maskToolSecrets(arena, input);
        for ([_][]const u8{ "1Q", "2Q" }) |marker| try std.testing.expect(std.mem.find(u8, out, marker) == null);
        try std.testing.expect(std.mem.find(u8, out, "KP") != null or std.mem.find(u8, out, "./run") != null);
    }
    // A URL's credentials read on to their `@` over what reads as a break.
    try std.testing.expectEqualStrings(
        "{\"command\":\"echo ok # [redacted]\\n[redacted]\"}",
        try maskToolSecrets(arena, "{\"command\":\"echo ok # " ++ head ++ "\\nhttps://user:pass\\\\nLEAKURL555@example.com\"}"),
    );
    // In transcript text a backslash and an `n` are two bytes, not a break,
    // so the URL on the next line keeps its own line.
    const url_line = head ++ "\nhttps://user:pass\\nLEAKURL444T@example.com";
    try std.testing.expectEqual(url_line.ptr, (try joinLinesInsideSecrets(arena, url_line)).ptr);
}

test "maskSecretTailsAfterBreaks reads a payload of short assignment lines in linear time" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A `.env` file written through a tool call: an unquoted value per line,
    // with no whitespace for the value to end at. Reading each line's value
    // to the payload's end costs seconds here; reading it to its line's end
    // costs milliseconds.
    const max_elapsed_ms = 2000;
    // The last one has no line break: an escaped backslash before an `n`.
    for ([_][]const u8{ "\\nAPI_KEY=a", "\\nCFG.API_KEY=a", "\\nDATABASE_URL='a", " API_KEY='a\\\\nTOKEN='b'" }) |line| {
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(arena, "sk-ant-api03-" ++ repeat("A", 40));
        while (text.items.len < 512 * 1024) try text.appendSlice(arena, line);
        const started = std.Io.Timestamp.now(std.testing.io, .awake);
        const masked = try maskToolSecrets(arena, text.items);
        try std.testing.expect(started.untilNow(std.testing.io, .awake).toMilliseconds() < max_elapsed_ms);
        try std.testing.expect(std.mem.find(u8, masked, "a\\n") == null and std.mem.find(u8, masked, "'b'") == null);
    }
}

test "an unquoted value after an escaped break stops at the next escaped break" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings(
        "{\"command\":\"echo ok\\nDATABASE_URL=[redacted]\\n[redacted]\"}",
        try secretTails(arena, "{\"command\":\"echo ok\\nDATABASE_URL=postgres://u:LEAKB5DBPASS555@h\\nBearer LEAKB5DBBEARER555555\"}", null),
    );
    try std.testing.expectEqualStrings(
        "{\"command\":\"echo ok\\nAPI_KEY=[redacted]\\nAPI_KEY='[redacted]'\"}",
        try secretTails(arena, "{\"command\":\"echo ok\\nAPI_KEY=FIRST1234\\nAPI_KEY='LEAKB6SECONDKEY66666'\"}", null),
    );
    // The break before the next line stays. Its first run reads as the
    // tail of a value that the break splits, as after any secret that ends
    // its line.
    try std.testing.expectEqualStrings(
        "{\"command\":\"echo ok\\nAPI_KEY=[redacted]\\n  [redacted] done\"}",
        try secretTails(arena, "{\"command\":\"echo ok\\nAPI_KEY=SECRET123\\n  echo done\"}", null),
    );
}

/// `maskSecretTailsAfterBreaks` then `maskSecretsCutShort`, as `/trace` masks
/// a tool payload, for the tests below.
fn maskPayloadForTest(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    return maskToolSecrets(arena, text);
}

/// Checks that `masked` holds none of `leaks` and still holds `kept`.
fn expectMaskedForTest(masked: []const u8, leaks: []const []const u8, kept: []const u8) !void {
    for (leaks) |leak| try std.testing.expectEqual(@as(?usize, null), std.mem.find(u8, masked, leak));
    try std.testing.expect(std.mem.find(u8, masked, kept) != null);
}

test "a secret after an escaped backslash in a masked value is masked with it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][2][]const u8{
        .{ "{\"command\":\"echo ok\\nAPI_KEY='a\\\\TOKEN=' LEAK_BSLASH_123456'\"}", "LEAK_BSLASH_123456" },
        .{ "{\"command\":\"echo ok\\nAPI_KEY='a\\\\\\\\TOKEN=' LEAK_BSLASH_TWO'\"}", "LEAK_BSLASH_TWO" },
        .{ "{\"command\":\"echo ok\\nAPI_KEY='a\\\\https://user:pass',LEAK_BSLASH_URL@example.com\"}", "LEAK_BSLASH_URL" },
        .{ "{\"output_delta\":\"echo ok\\nAPI_KEY='a\\\\TOKEN=' LEAK_RES_BS'\\n\"}", "LEAK_RES_BS" },
        .{ "echo ok\nAPI_KEY='a\\TOKEN=' LEAK_RAW_BS'", "LEAK_RAW_BS" },
    }) |case| try expectMaskedForTest(try maskPayloadForTest(arena, case[0]), &.{case[1]}, "echo ok");
}

test "an assignment after a double quote is masked to its closing quote across a break" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][2][]const u8{
        .{ "{\"command\":\"echo ok\\nAPI_KEY='x\\\"TOKEN=a\\n' LEAK_OUTER_DQ1\\\"\"}", "LEAK_OUTER_DQ1" },
        .{ "{\"command\":\"echo ok\\nAPI_KEY='x\\\"TOKEN=\\n' LEAK_OUTER_DQ2\\\"\"}", "LEAK_OUTER_DQ2" },
        .{ "{\"command\":\"echo ok\\nTOKEN='API_KEY=x,\\\"SECRET=a\\n' LEAK_COVER_DQ\\\"\"}", "LEAK_COVER_DQ" },
        .{ "{\"command\":\"echo ok\\nAPI_KEY='UNCLOSED\\nsandbox -e \\\"TOKEN=part1\\n' LEAK_SANDBOX_DQ\\\"\"}", "LEAK_SANDBOX_DQ" },
        .{ "{\"output_delta\":\"echo ok\\nAPI_KEY='x\\\"TOKEN=a\\n' LEAK_RES_ODQ\\\"\\n\"}", "LEAK_RES_ODQ" },
        .{ "{\"command\":\"echo ok\\nAPI_KEY='x\\\"TOKEN=a\\r\\n' LEAK_CRLF_ODQ\\\"\"}", "LEAK_CRLF_ODQ" },
        .{ "{\"command\":\"echo ok\\n\\\"TOKEN=a\\nLEAK_CONTROL_DQ\\\"\"}", "LEAK_CONTROL_DQ" },
    }) |case| {
        const masked = try maskPayloadForTest(arena, case[0]);
        try expectMaskedForTest(masked, &.{case[1]}, "echo ok");
        if (std.mem.find(u8, case[1], "CONTROL") == null) try std.testing.expect(try std.json.validate(arena, masked));
    }
    // The mask leaves the `\` of the closing `\"` and writes back the quote
    // it covers, so the text after it stays as it was and still reads as JSON.
    const masked = try maskPayloadForTest(arena, "{\"command\":\"echo ok\\nAPI_KEY='x\\\"TOKEN=a\\n' LEAK_A\\\"\\necho BENIGN_NEXT_LINE\",\"cwd\":\"/tmp/BENIGN_CWD\"}");
    try expectMaskedForTest(masked, &.{"LEAK_A"}, "\\\"\\necho BENIGN_NEXT_LINE\",\"cwd\":\"/tmp/BENIGN_CWD\"}");
    try std.testing.expect(try std.json.validate(arena, masked));
    // A `\\` before the JSON string's closing `"` is the value's own.
    try std.testing.expectEqualStrings(
        "{\"command\":\"echo ok\\nAPI_KEY='[redacted]'\"}",
        try maskPayloadForTest(arena, "{\"command\":\"echo ok\\nAPI_KEY='x\\\"TOKEN=a\\n' b\\\\\"}"),
    );
}

test "a mask leaves the quote that the second pass reads a value up to" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A `'` value that the end of its JSON string cuts, or a mask that hides
    // an even number of `'`, must not leave the value open for the second
    // pass, which would read it into the next field or line and hide the
    // key of the secret there.
    for ([_][]const u8{
        "{\"a\":\"echo ok\\nAPI_KEY='x\",\"b\":\"API_KEY='LEAK_SECOND_FIELD'\",\"c\":\"BENIGN\"}",
        "{\"old_string\":\"echo ok\\nAPI_KEY='x\",\"new_string\":\"TOKEN='LEAK_NEW_STR'\"}",
        "{\"a\":\"echo ok\\nAPI_KEY='x\",\"b\":\"https://user:p'LEAK_URL_IN_B@host\"}",
        "[\"echo ok\\nAPI_KEY='x\",\"API_KEY='LEAK_IN_ARR'\"]",
        "{\"command\":\"echo ok\\nAPI_KEY='\",\"x\":\"API_KEY='LEAK_EMPTY_SQ'\"}",
        "{\"command\":\"echo ok\\nAPI_KEY='x\\\"TOKEN=a'b\\n' LEAK_1\\\"\\necho hi && TOKEN='LEAK_NEXT_LINE'\"}",
        "{\"command\":\"echo ok\\nAPI_KEY='x\\\"TOKEN=a'b\\n' LEAK_1\\\"\",\"other\":\"API_KEY='LEAK_2'\"}",
        "{\"command\":\"echo ok\\nAPI_KEY='x\\\"TOKEN=don't\\n' LEAK_1\\\"\\necho hi && API_KEY='LEAK_AFTER_APOSTROPHE'\"}",
    }) |input| {
        const masked = try maskPayloadForTest(arena, input);
        try expectMaskedForTest(masked, &.{"LEAK"}, "echo ok");
        try std.testing.expect(try std.json.validate(arena, masked));
    }
}

test "a mask in a JSON payload keeps the fields after it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A mask that hides a `'` writes one back, a value stops at the bare `"`
    // that ends the JSON string, and a bare `"` opens no value or part.
    for ([_][2][]const u8{
        .{ "{\"command\":\"TOKEN='\\\\n \\thttps://user:SECRET=\\\"TOKEN=@\\n'API_KEY=\",\"x\":\"BENIGN_X\"}", "\",\"x\":\"BENIGN_X\"}" },
        .{ "{\"command\":\"echo ok\\nTOKEN='\\\\\\\"https://\\\\\\\"TOKEN=\\\\n'API_KEY=\\\\\\\"TOKEN=a\\t,TOKEN='\",\"cwd\":\"/tmp/BENIGN_CWD\"}", "\",\"cwd\":\"/tmp/BENIGN_CWD\"}" },
        .{ "{\"command\":\"echo ok\\n\\\"\\nDATABASE_URL='\\n\\\\\\\\\\\"user:https://PASSWORD=TOKEN=\\\"TOKEN=\\nLEAK'\\\\na\\\"TOKEN=PASSWORD=\",\"cwd\":\"/tmp/BENIGN_CWD\"}", "\",\"cwd\":\"/tmp/BENIGN_CWD\"}" },
    }) |case| {
        const masked = try maskPayloadForTest(arena, case[0]);
        try expectMaskedForTest(masked, &.{"LEAK"}, case[1]);
        try std.testing.expect(try std.json.validate(arena, masked));
    }
}

test "a secret that starts deep in a masked value is masked with it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const long = repeat("A", 80);
    for ([_][2][]const u8{
        .{ "{\"command\":\"echo ok\\nTOKEN='API_KEY=https://user:" ++ long ++ "',LEAK_INNER_URL_789@example.com\"}", "LEAK_INNER_URL_789" },
        .{ "{\"command\":\"echo ok\\nTOKEN='API_KEY=x," ++ long ++ "_TOKEN=' LEAK_LONG_KEY'\"}", "LEAK_LONG_KEY" },
        .{ "echo ok\nTOKEN=\"API_KEY=https://user:" ++ long ++ "\",LEAK_DQ_URL@example.com", "LEAK_DQ_URL" },
        .{ "echo ok\nTOKEN='API_KEY=x," ++ long ++ "_API_KEY=\"x' LEAK_DQ_INNER\"", "LEAK_DQ_INNER" },
        // A `Bearer ` token's prefix holds a space, so it runs past the
        // value it starts in.
        .{ "{\"command\":\"echo ok\\nAPI_KEY=x:yAPI_KEY=Bearer LEAK_BEARER_IN_VALUE1\"}", "LEAK_BEARER_IN_VALUE1" },
    }) |case| try expectMaskedForTest(try maskPayloadForTest(arena, case[0]), &.{case[1]}, "echo ok");
}

test "a URL's credentials never take in the next line's secret" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectMaskedForTest(try maskPayloadForTest(arena, "{\"command\":\"echo ok\\nhttps://example.com:8080\\nPASSWORD=p@sswordLEAKED999\"}"), &.{"LEAKED999"}, "echo ok");
    try expectMaskedForTest(try maskPayloadForTest(arena, "{\"command\":\"echo ok\\nhttps://example.com:8080\\nAPI_KEY='user@LEAKED_API999'\"}"), &.{"LEAKED_API999"}, "echo ok");
    try expectMaskedForTest(try maskPayloadForTest(arena, "{\"command\":\"echo ok\\nhttps://user:LEAKE2\\nPASSWORD=p@host.example\"}"), &.{ "LEAKE2", "host.example" }, "echo ok");
    try expectMaskedForTest(try maskPayloadForTest(arena, "{\"command\":\"echo ok\\nhttps://example.com\\nPASSWORD=p:1@LEAK_COLON_AT\"}"), &.{"LEAK_COLON_AT"}, "echo ok");
}

test "the bytes after a closing quote never take in a secret that starts there" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][2][]const u8{
        .{ "{\"command\":\"echo ok\\nAPI_KEY='a'TOKEN='LEAK_AFTER_QUOTE1'\"}", "LEAK_AFTER_QUOTE1" },
        .{ "{\"command\":\"echo ok\\nAPI_KEY='a'Bearer LEAK_BEARER_TOKEN_123456\"}", "LEAK_BEARER_TOKEN_123456" },
        .{ "{\"command\":\"echo ok\\nAPI_KEY='a'https://user:pass,LEAK_URL_PASS@example.com\"}", "LEAK_URL_PASS" },
        .{ "{\"command\":\"echo ok\\nAPI_KEY='a'CFG.TOKEN='LEAK_CFG_TOKEN'\"}", "LEAK_CFG_TOKEN" },
        .{ "echo ok\nAPI_KEY=\"a\"TOKEN=\"LEAK_DQ_TOKEN\"", "LEAK_DQ_TOKEN" },
        // The shell reads every part of the word as one value.
        .{ "{\"command\":\"echo ok\\nAPI_KEY='a'b'LEAK_SECOND_QUOTE'\"}", "LEAK_SECOND_QUOTE" },
        .{ "{\"command\":\"echo ok\\nAPI_KEY='a'LEAKPART2'LEAKPART3'LEAKPART4 && echo done\"}", "LEAKPART" },
        .{ "echo ok\nAPI_KEY=\"a\"LEAKPART5\"LEAKPART6\" && echo done", "LEAKPART" },
        // A secret inside the quoted value, and the word after its quote.
        .{ "{\"command\":\"echo ok\\nTOKEN='A API_KEY=B'LEAKA1\"}", "LEAKA1" },
        .{ "{\"command\":\"echo ok\\nTOKEN='API_KEY= TOKEN=API_KEY='LEAKA3LEAKA3b\"}", "LEAKA3" },
        .{ "{\"command\":\"echo ok\\nDATABASE_URL='bTOKEN=LEAKB1TOKEN='\"}", "LEAKB1" },
    }) |case| try expectMaskedForTest(try maskPayloadForTest(arena, case[0]), &.{case[1]}, "echo ok");
}

test "a quote left open never takes in a later line's secret" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        "{\"command\":\"echo ok\\nDATABASE_URL='UNCLOSED1\\nexport TOKEN='part1 LEAKED_SECRET2'\"}",
        "{\"command\":\"echo ok\\nDATABASE_URL='UNCLOSED1\\nexport TOKEN=' LEAKED_SECRET2'\"}",
        "{\"command\":\"echo ok\\nAPI_KEY='UNCLOSED1\\nexport DATABASE_URL='postgres://u:p@h;LEAKED_SECRET2'\"}",
        "{\"command\":\"echo ok\\nAPI_KEY='UNCLOSED1\\nexport TOKEN='part1 LEAKED_SECRET2'\"}",
        "{\"command\":\"echo ok\\nAPI_KEY='UNCLOSED1\\necho ok && TOKEN='part1 LEAKED_SECRET2'\"}",
        "{\"command\":\"echo ok\\nAPI_KEY='UNCLOSED1\\r\\nTOKEN='LEAKED_SECRET2'\"}",
        "{\"command\":\"echo ok\\nAPI_KEY='UNCLOSED1\\n\\t  TOKEN='LEAKED_SECRET2'\"}",
        "{\"command\":\"echo ok\\nAPI_KEY='UNCLOSED1\\nhttps://user:p'\\\\nLEAKED_SECRET2@example.com\"}",
    }) |input| try expectMaskedForTest(try maskPayloadForTest(arena, input), &.{ "UNCLOSED1", "LEAKED_SECRET2" }, "echo ok");
}

test "a quoted value that opens with an escaped break is masked whole" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][2][]const u8{
        .{ "{\"command\":\"echo ok\\nDATABASE_URL='\\npostgres://u:LEAK_DBPASS@h/db'\"}", "LEAK_DBPASS" },
        .{ "{\"command\":\"echo ok\\nDATABASE_URL='\\nLEAKED_DB_LINE2'\"}", "LEAKED_DB_LINE2" },
        .{ "{\"command\":\"echo ok\\nAPI_KEY='\\nLEAKED_SECRET_LINE2'\"}", "LEAKED_SECRET_LINE2" },
        .{ "{\"command\":\"echo ok\\nPRIVATE_KEY='\\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSj'\"}", "MIIEvQIBADANBgkq" },
    }) |case| try expectMaskedForTest(try maskPayloadForTest(arena, case[0]), &.{case[1]}, "echo ok");
}

test "a split tail never takes in a URL that starts a later line or a run" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const head = "sk-ant-api03-" ++ repeat("A", 40);
    for ([_][2][]const u8{
        .{ "{\"command\":\"echo ok # " ++ head ++ "\\nTAIL1\\nhttps://user:pass\\\\nLEAK_CHAIN_URL@example.com\"}", "LEAK_CHAIN_URL" },
        .{ "{\"command\":\"echo ok # " ++ head ++ "\\nTAIL1\\nhttps://user:pass\\nLEAK_CHAIN_URL2@example.com\"}", "LEAK_CHAIN_URL2" },
        .{ "{\"command\":\"echo ok # " ++ head ++ "\\nurl:https://user:pass\\\\nLEAK_INNER_URL@example.com\"}", "LEAK_INNER_URL" },
        .{ "{\"command\":\"echo ok # " ++ head ++ "\\nfoohttps://user:pass,LEAK_FOO_URL@example.com\"}", "LEAK_FOO_URL" },
    }) |case| try expectMaskedForTest(try maskPayloadForTest(arena, case[0]), &.{ case[1], "TAIL1", "AAAAAA" }, "echo ok");
}

test "split secret joins keep a secret that starts the next line and reach past a rule and a long token" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const head = "sk-ant-api03-" ++ repeat("A", 40);
    // A break before a secret that starts the next line stays, so masking
    // still sees its `Bearer ` or `API_KEY=` prefix.
    for ([_][]const u8{
        "key " ++ head ++ "\n  Bearer SECONDTOKEN1234567890 ok",
        "key " ++ head ++ "\n  API_KEY='SECONDPASSWORD12345' ok",
        // After an escaped break the byte before the secret is the `n`.
        "{\"command\":\"true '" ++ head ++ "\\n  Bearer SECONDTOKEN1234567890'\"}",
        "{\"command\":\"echo ok # " ++ head ++ "\\nBearer SECONDTOKEN1234567890\\nAPI_KEY='SECONDPASSWORD12345'\"}",
    }) |text| {
        try std.testing.expectEqual(text.ptr, (try joinLinesInsideSecrets(arena, text)).ptr);
        const masked = try maskToolSecrets(arena, text);
        try std.testing.expect(std.mem.find(u8, masked, "SECOND") == null);
        try std.testing.expect(std.mem.find(u8, masked, "key ") != null or std.mem.find(u8, masked, "command") != null);
    }
    // That secret's own split tail is still joined and masked.
    const chain = head ++ "\nBearer HEADPART1234567890\nTAIL1 end";
    try std.testing.expectEqualStrings(head ++ "\nBearer HEADPART1234567890TAIL1 end", try joinLinesInsideSecrets(arena, chain));
    try std.testing.expectEqualStrings(head ++ "\n[redacted]\n[redacted] end", try secretTails(arena, chain, null));
    // A code block or a quote draws a rule before each line.
    try std.testing.expectEqualStrings(
        "\xe2\x94\x82 key " ++ head ++ "TAIL2",
        try joinLinesInsideSecrets(arena, "\xe2\x94\x82 key " ++ head ++ "\n\xe2\x94\x82 TAIL2"),
    );
    // A token longer than the end of the line that was read before.
    const long = "Bearer " ++ repeat("J", 1100);
    try std.testing.expectEqualStrings(long ++ "TAIL3 ok", try joinLinesInsideSecrets(arena, long ++ "\nTAIL3 ok"));
    try std.testing.expectEqualStrings(long ++ "\n[redacted] ok", try secretTails(arena, long ++ "\nTAIL3 ok", null));
    // A long value whose key starts inside the run, after `?`, `&`, or `.`.
    for ([_][]const u8{
        "https://example.com/cb?access_token=" ++ repeat("V", 1500),
        "https://example.com/cb?a=1&access_token=" ++ repeat("V", 1500),
        "export CFG.API_KEY=" ++ repeat("V", 1500),
    }) |head_line| {
        const text = try std.mem.concat(arena, u8, &.{ head_line, "\nTAIL4 ok" });
        const joined = try std.mem.concat(arena, u8, &.{ head_line, "TAIL4 ok" });
        const masked = try std.mem.concat(arena, u8, &.{ head_line, "\n[redacted] ok" });
        try std.testing.expectEqualStrings(joined, try joinLinesInsideSecrets(arena, text));
        try std.testing.expectEqualStrings(masked, try secretTails(arena, text, null));
    }
}

/// How far back from a cut marker `maskSecretsCutShort` looks for the start
/// of a secret: longer than any key or token `maskSecrets` needs whole.
const max_cut_short_secret_len = 512;

/// `text` with `maskSecrets` applied, and also with a key, a token, or a
/// URL credential masked when a cut marker (`...` or `…`) ends it. A
/// display that cuts text short marks the cut, and `maskSecrets` finds a
/// secret only whole, so it would leave the start of one that the cut
/// shortened unmasked. Returns `text` when nothing is masked; otherwise the
/// result is allocated in `arena`.
pub fn maskSecretsCutShort(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const u8 {
    return maskSecretsCutShortWith(arena, text, null, true);
}

pub fn maskSecretsCutShortQuiet(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const u8 {
    return maskSecretsCutShortWith(arena, text, null, false);
}

noinline fn maskSecretsCutShortWith(
    arena: std.mem.Allocator,
    text: []const u8,
    values: ?*SecretValues,
    log: bool,
) std.mem.Allocator.Error![]const u8 {
    var spans: SecretSpans = .{ .text = text };
    var writer: CutShortWriter = .{ .orig = text };
    var written: usize = 0;
    var modified = false;
    while (spans.next()) |span| {
        modified = true;
        if (values) |collected| try collected.putSpan(arena, text, span);
        try writer.appendUnmasked(arena, written, span.prefix_end);
        try writer.appendRedaction(arena);
        if (log) {
            debug_trace.eventf("core", "secret_redacted_v1", .{}, "kind={s} bytes={d}", .{ span.kind, span.value_len });
        }
        written = span.prefix_end + span.value_len;
    }
    if (!modified) return maskCutShortMarkers(arena, text);
    try writer.appendUnmasked(arena, written, text.len);
    return writer.out.items;
}

/// Marks every byte of `text` that `maskSecretsCutShort` replaces with
/// `redaction_marker` by setting its entry in `mask` to `true`, clearing all
/// other entries. `mask.len` must equal `text.len`.
pub noinline fn markSecretsCutShort(arena: std.mem.Allocator, text: []const u8, mask: []bool) std.mem.Allocator.Error!void {
    @branchHint(.cold);
    std.debug.assert(mask.len == text.len);
    @memset(mask, false);
    var spans: SecretSpans = .{ .text = text };
    var span_count: usize = 0;
    while (spans.next()) |span| : (span_count += 1) {
        @memset(mask[span.prefix_end..][0..span.value_len], true);
    }
    if (findCutMarkerPos(text, 0) == null) return;
    const gaps = try arena.alloc(MaskedGap, span_count + 1);
    const scan = maskSecretsIntoScanWithGaps(try arena.alloc(u8, text.len + span_count * redaction_marker.len), text, gaps);
    var cut: CutShortSpans = .{ .text = scan.masked, .orig = text, .orig_map = .{ .gaps = .{ .items = gaps[0..scan.gaps_len] } } };
    while (cut.next()) |span| @memset(mask[cut.orig_map.origIndex(span.start).?..cut.orig_map.origIndex(span.end).?], true);
}

test "markSecretsCutShort matches maskSecretsCutShort across cut-short and mixed inputs" {
    const H = struct {
        fn expectMatches(arena: std.mem.Allocator, input: []const u8) !void {
            const want = try maskSecretsCutShortQuiet(arena, input);
            const mask = try arena.alloc(bool, input.len);
            @memset(mask, true);
            try markSecretsCutShort(arena, input, mask);
            var got: std.ArrayList(u8) = .empty;
            var i: usize = 0;
            while (i < input.len) {
                const is_masked = mask[i];
                const start = i;
                while (i < input.len and mask[i] == is_masked) : (i += 1) {}
                try got.appendSlice(arena, if (is_masked) redaction_marker else input[start..i]);
            }
            try std.testing.expectEqualStrings(want, got.items);
        }
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (cut_short_cases) |case| try H.expectMatches(arena, case.text);
    const mixed = [_][]const u8{
        "vck_12345678901234567890 and ghp_SplitValue123456...",
        "https://u:sk-proj-0123456789abcdef+suffix...",
        "sk-0123456789abcdef.more...",
        "TOKEN=\"a\x1b[\"&Vsk_live_H...",
        "https://u:TOKEN=\"x\"p...",
        "{\"password\":\"https://u:p\",\"note\":\"wait...\"}",
        "sk-0123456789abcdef ghp_123456789012345678901234567890123456 Bearer abc...",
        "Bearer eyJabcde1234567.eyJdefgh1234567... tail",
        "no secrets and no markers",
        "sk-0123456789abcdef",
        // A JSON-looking input whose shrinking assignment only appears after a
        // late invalid byte triggers plain-text fallback must still scan the
        // full input during the cut-short replay.
        "{\"TOKEN=\":" ++ repeat(" ", 80) ++ "\x1b[\"&Vsk_live_H...",
    };
    for (mixed) |input| try H.expectMatches(arena, input);
}

/// Next cut marker (`...` or UTF-8 `…`, `E2 80 A6`) in `text[from..]`, or null.
pub fn findCutMarkerPos(text: []const u8, from: usize) ?usize {
    var pos = from;
    while (pos + cut_marker_bytes <= text.len) {
        const hit = std.mem.findAnyPos(u8, text, pos, &.{ '.', 0xe2 }) orelse return null;
        if (hit + cut_marker_bytes > text.len) return null;
        if (text[hit] == '.') {
            if (text[hit + 1] == '.' and text[hit + 2] == '.') return hit;
        } else {
            if (text[hit + 1] == 0x80 and text[hit + 2] == 0xa6) return hit;
        }
        pos = hit + 1;
    }
    return null;
}

/// The cut-marker pass of `maskSecretsCutShort`, over text that `maskSecrets`
/// has already masked. It is kept apart so the collecting entry point shares
/// it. Returns `masked` when nothing is masked; otherwise the result is
/// allocated in `arena`.
fn maskCutShortMarkers(arena: std.mem.Allocator, masked: []const u8) std.mem.Allocator.Error![]const u8 {
    var spans: CutShortSpans = .{ .text = masked };
    var out: std.ArrayList(u8) = .empty;
    var copied: usize = 0;
    var changed = false;
    while (spans.next()) |span| {
        try out.appendSlice(arena, masked[copied..span.start]);
        try out.appendSlice(arena, redaction_marker);
        copied = span.end;
        changed = true;
    }
    if (!changed) return masked;
    try out.appendSlice(arena, masked[copied..]);
    return out.items;
}

/// How many bytes each cut marker takes: `...`, and `…` in UTF-8.
const cut_marker_bytes = 3;

/// How far past the start of a secret that a cut marker cut short its marker
/// can end: `CutShortSpans` looks no further back than this from a marker.
const cut_short_reach_bytes = max_cut_short_secret_len + cut_marker_bytes;

/// Starting byte offsets of one non-empty unmasked slice from the original
/// text inside a masked buffer (or masked stream for `TailGapRing`).
const MaskedGap = struct { masked: usize, text: usize };

/// Streams unmasked slices from `orig` and `[redacted]` markers into `out`,
/// masking cut-short secrets inline as each cut marker (`...` / `…`) arrives.
/// Every cut marker lies inside one unmasked slice, and neither `]` nor `'` is
/// in `inSecretRun`, so a cut-short token run stays inside the current slice
/// where `orig` offsets map in O(1) without a gap array, a second output
/// buffer, or replaying `SecretSpans`.
const CutShortWriter = struct {
    orig: []const u8,
    out: std.ArrayList(u8) = .empty,
    last_marker_end: usize = 0,

    fn appendUnmasked(self: *CutShortWriter, arena: std.mem.Allocator, orig_start: usize, orig_end: usize) std.mem.Allocator.Error!void {
        if (orig_start >= orig_end) return;
        const slice = self.orig[orig_start..orig_end];
        var copied: usize = 0;
        while (findCutMarkerPos(slice, copied)) |rel| {
            const seg_orig_start = orig_start + copied;
            const seg_masked_start = self.out.items.len;
            try self.out.appendSlice(arena, slice[copied..rel]);
            const marker = self.out.items.len;
            const floor = @max(self.last_marker_end, marker -| max_cut_short_secret_len);
            var orig_map: OrigMap = .{ .gap = .{ .masked = seg_masked_start, .text = seg_orig_start } };
            if (cutShortSecretStart(self.out.items, self.orig, &orig_map, floor, marker)) |start| {
                self.out.shrinkRetainingCapacity(start);
                try self.out.appendSlice(arena, redaction_marker);
            }
            var marker_end = rel + cut_marker_bytes;
            while (marker_end < slice.len and slice[marker_end] == '.') marker_end += 1;
            try self.out.appendSlice(arena, slice[rel..marker_end]);
            self.last_marker_end = self.out.items.len;
            copied = marker_end;
        }
        try self.out.appendSlice(arena, slice[copied..]);
    }

    fn appendRedaction(self: *CutShortWriter, arena: std.mem.Allocator) std.mem.Allocator.Error!void {
        try self.out.appendSlice(arena, redaction_marker);
    }
};

/// Maps monotonically non-decreasing byte positions in the masked slice
/// scanned by `CutShortSpans` back to the original unmasked text so
/// `startsToken` still sees terminal escape sequences split or trimmed away by
/// an earlier pass and never treats a half-trimmed UTF-8 sequence as C1 CSI.
const OrigMap = union(enum) {
    offset: usize,
    gap: MaskedGap,
    gaps: struct { items: []const MaskedGap, at: usize = 0, stream_offset: usize = 0 },

    fn origIndex(self: *OrigMap, masked_pos: usize) ?usize {
        switch (self.*) {
            .offset => |base| return base +| masked_pos,
            .gap => |g| {
                if (masked_pos < g.masked) return null;
                return g.text +| (masked_pos - g.masked);
            },
            .gaps => |*g| {
                const stream_pos = g.stream_offset +| masked_pos;
                if (g.items.len == 0 or g.items[g.at].masked > stream_pos) return null;
                while (g.at + 1 < g.items.len and g.items[g.at + 1].masked <= stream_pos) : (g.at += 1) {}
                const gap = g.items[g.at];
                return gap.text +| (stream_pos - gap.masked);
            },
        }
    }
};

/// `maskSecretsCutShort` for the crash handler and the task board: the start
/// of what it returns for `text`, at most `len` bytes, in `out`. It allocates
/// nothing, takes no lock, and logs nothing. A marker is written whole or not
/// at all, and no byte of a secret it masks is written, also when a cut marker
/// that ends one lies past the bytes it keeps: it masks `text` with
/// `cut_short_reach_bytes` bytes more, and of a start that it did not mask
/// whole it writes only the bytes that it read that far past.
pub fn maskSecretsCutShortInto(comptime len: usize, out: *[len]u8, text: []const u8) []const u8 {
    const masked_buf_len = len + cut_short_reach_bytes;
    const max_gaps = masked_buf_len / (redaction_marker.len + 1) + 3;
    var masked_buf: [masked_buf_len]u8 = undefined;
    var gaps_buf: [max_gaps]MaskedGap = undefined;
    const scan = maskSecretsIntoScanWithGaps(&masked_buf, text, &gaps_buf);
    const readable_end = if (scan.whole) scan.masked.len else scan.masked.len -| cut_short_reach_bytes;
    var spans: CutShortSpans = if (scan.redacted)
        .{ .text = scan.masked, .orig = text, .orig_map = .{ .gaps = .{ .items = gaps_buf[0..scan.gaps_len] } } }
    else
        .{ .text = scan.masked };
    var used: usize = 0;
    var copied: usize = 0;
    while (spans.next()) |span| {
        if (span.start >= readable_end) break;
        if (!copyPrefixInto(out, &used, scan.masked[copied..span.start])) return out[0..used];
        if (out.len - used < redaction_marker.len) return out[0..used];
        @memcpy(out[used..][0..redaction_marker.len], redaction_marker);
        used += redaction_marker.len;
        copied = span.end;
    }
    if (copied < readable_end) _ = copyPrefixInto(out, &used, scan.masked[copied..readable_end]);
    return out[0..used];
}

/// `maskSecretsCutShort` for the task board's ends of text: the end of what
/// it returns for `text[from..]`, read with the words before `from` for
/// context, as `maskSecretsTailInto` reads them, at most `len` bytes, in
/// `out`. A result as long as `out` may start inside a marker or a UTF-8
/// sequence, and it holds no secret byte: when the masked end is longer than
/// what it holds, a secret cut short may start before what it kept, so a cut
/// marker that ends one within `cut_short_reach_bytes` bytes of that start
/// keeps only its `[redacted]`.
pub fn maskSecretsCutShortTailInto(comptime len: usize, out: *[len]u8, text: []const u8, from: usize) []const u8 {
    const masked_buf_len = len + cut_short_reach_bytes;
    const max_gaps = masked_buf_len / (redaction_marker.len + 1) + 3;
    var masked_buf: [masked_buf_len]u8 = undefined;
    var gaps_buf: [max_gaps]MaskedGap = undefined;
    const scan = maskSecretsTailIntoScan(&masked_buf, text, from, &gaps_buf);
    const masked = scan.masked;
    const drop = scan.total -| masked.len;
    const readable_start: usize = if (masked.len < masked_buf.len) 0 else cut_short_reach_bytes;
    var tail: TailKeeper = .{ .out = out };
    var spans: CutShortSpans = if (scan.saw_span)
        .{ .text = masked, .orig = text, .orig_map = .{ .gaps = .{ .items = scan.gaps, .stream_offset = drop } } }
    else blk: {
        const offset = @min(from, text.len) +| drop;
        break :blk if (offset > 0) .{ .text = masked, .orig = text, .orig_map = .{ .offset = offset } } else .{ .text = masked };
    };
    var copied = readable_start;
    while (spans.next()) |span| {
        if (span.end <= copied) continue;
        if (span.start > copied) tail.write(masked[copied..span.start]);
        tail.write(redaction_marker);
        copied = span.end;
    }
    tail.write(masked[copied..]);
    return tail.finish();
}

/// The spans of masked text that `maskCutShortMarkers` replaces, in order:
/// each from the start of a secret that a cut marker cut short to the marker.
const CutShortSpans = struct {
    text: []const u8,
    orig: ?[]const u8 = null,
    orig_map: OrigMap = .{ .offset = 0 },
    at: usize = 0,
    last_marker_end: usize = 0,

    fn next(self: *CutShortSpans) ?struct { start: usize, end: usize } {
        const text = self.text;
        while (findCutMarkerPos(text, self.at)) |marker| {
            const floor = @max(self.last_marker_end, marker -| max_cut_short_secret_len);
            const found = cutShortSecretStart(text, self.orig, &self.orig_map, floor, marker);
            self.at = marker + cut_marker_bytes;
            while (self.at < text.len and text[self.at] == '.') self.at += 1;
            self.last_marker_end = self.at;
            if (found) |start| return .{ .start = start, .end = marker };
        }
        self.at = text.len;
        return null;
    }
};

/// Where a secret that a cut marker at `end` cut short starts, or null. It
/// looks no further back than `floor`.
fn cutShortSecretStart(text: []const u8, orig: ?[]const u8, orig_map: *OrigMap, floor: usize, end: usize) ?usize {
    var word_start = end;
    while (word_start > floor and !std.ascii.isWhitespace(text[word_start - 1])) word_start -= 1;
    if (std.mem.findLast(u8, text[word_start..end], "://")) |relative| {
        const credential_start = word_start + relative + 3;
        const authority = text[credential_start..end];
        if (std.mem.findAny(u8, authority, "/?#@") == null and std.mem.findScalar(u8, authority, ':') != null) return credential_start;
    }
    var run_start = end;
    while (run_start > floor and inSecretRun(text[run_start - 1])) run_start -= 1;
    if (run_start == end) return null;
    const bearer = "Bearer ";
    if (run_start >= floor + bearer.len and std.mem.eql(u8, text[run_start - bearer.len .. run_start], bearer)) return run_start;
    // `]` ends `redaction_marker` and `'` closes a masked quote; neither is in
    // `inSecretRun`, so `text[run_start..end]` stays verbatim inside one
    // unmasked gap of `orig`.
    comptime std.debug.assert(!inSecretRun(redaction_marker[redaction_marker.len - 1]) and !inSecretRun('\''));
    var orig_base_resolved = false;
    var orig_base: ?usize = null;
    var earliest: ?usize = null;
    for (0..token_prefixes.len + 1) |idx| {
        const prefix: []const u8 = if (idx < token_prefixes.len) token_prefixes[idx] else "eyJ";
        var search = run_start;
        while (std.mem.find(u8, text[search..end], prefix)) |relative| {
            const at = search + relative;
            const is_start = if (at == run_start or !isTokenChar(text[at - 1]))
                true
            else if (orig) |orig_text| blk: {
                if (!orig_base_resolved) {
                    orig_base_resolved = true;
                    orig_base = orig_map.origIndex(run_start);
                }
                const base = orig_base orelse break :blk startsToken(text, at);
                const orig_at = base +| (at - run_start);
                break :blk if (orig_at <= orig_text.len) startsToken(orig_text, orig_at) else startsToken(text, at);
            } else startsToken(text, at);
            if (is_start and (idx < token_prefixes.len or jwtEnd(text[0..end], at, true) != null)) {
                if (earliest == null or at < earliest.?) earliest = at;
                break;
            }
            search = at + 1;
        }
    }
    return earliest;
}

/// RFC 3986 section 3.1: scheme = ALPHA *( ALPHA / DIGIT / "+" / "-" / "." ).
pub fn isUriScheme(text: []const u8) bool {
    if (text.len == 0 or !std.ascii.isAlphabetic(text[0])) return false;
    for (text[1..]) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '+' and byte != '-' and byte != '.') return false;
    }
    return true;
}

pub fn sanitizeAssistantText(text: []const u8) []const u8 {
    var trimmed = std.mem.trim(u8, text, " \r\n\t");
    if (trimmed.len == 0) return trimmed;

    const first_break = std.mem.findScalar(u8, trimmed, '\n') orelse return trimmed;
    const first_line = std.mem.trim(u8, trimmed[0..first_break], " \r\n\t");

    const is_intro = containsIgnoreCase(first_line, "i'm fx") or
        containsIgnoreCase(first_line, "i am fx") or
        containsIgnoreCase(first_line, "local coding assistant");
    if (!is_intro) return trimmed;

    trimmed = std.mem.trimStart(u8, trimmed[first_break + 1 ..], " \r\n\t");
    return trimmed;
}

const SecretSpan = struct {
    prefix_end: usize,
    value_len: usize,
    kind: []const u8,
    /// The quote that ends an assignment's value, as `assignmentValueSpan`
    /// reads it, or null for an unquoted value and every other kind.
    quote: ?u8 = null,
    /// Whether a password or cookie rule found it. Such a value ends where
    /// its line or string ends, so unless its quote is still open at the
    /// line's end it is not the start of a secret that a line break splits
    /// (`secretEndsLine`).
    structured: bool = false,
    /// Whether an unquoted password or cookie value sits inside a string
    /// that is still open where the value ends, as `abc` in
    /// `sh -c "mysql -pabc`, whose string can go on on the next line.
    in_string: bool = false,
    /// Whether the search for a quoted value's closing quote stopped at its
    /// bound (`quotedValueEnd`), so the span covers the value but its end may
    /// not be the value's own end, or the value joins a quoted part and the
    /// rest of its shell word, as `"pre"suf` does, so it holds the quote
    /// between them. Either way a wrapped row can hold a piece of it that
    /// matches no edge of the value.
    inexact: bool = false,
};

const TerminalSafeToken = struct {
    source_len: usize,
    bytes: []const u8,
};

/// The code points a token writes as an escape: every non-printing one, or
/// only the C1 and bidirectional formatting controls a terminal acts on.
const EscapedCodepoints = enum { non_printing, controls };

fn terminalSafeToken(raw: []const u8, index: usize, buf: *[12]u8) TerminalSafeToken {
    return escapedToken(raw, index, buf, .non_printing);
}

fn escapedToken(
    raw: []const u8,
    index: usize,
    buf: *[12]u8,
    comptime codepoints: EscapedCodepoints,
) TerminalSafeToken {
    const byte = raw[index];
    if (byte < 0x20 or byte == 0x7f) {
        return .{ .source_len = 1, .bytes = writeByteEscape(buf, byte) };
    }
    if (byte < 0x80) {
        return .{ .source_len = 1, .bytes = raw[index .. index + 1] };
    }

    const sequence_len = std.unicode.utf8ByteSequenceLength(byte) catch {
        return .{ .source_len = 1, .bytes = writeByteEscape(buf, byte) };
    };
    if (index + sequence_len > raw.len) {
        return .{ .source_len = 1, .bytes = writeByteEscape(buf, byte) };
    }

    const sequence = raw[index .. index + sequence_len];
    const codepoint = display_width.decodeUtf8Sequence(sequence) catch {
        return .{ .source_len = 1, .bytes = writeByteEscape(buf, byte) };
    };
    const escape = switch (codepoints) {
        .non_printing => isNonPrintingCodepoint(codepoint),
        .controls => isC1Control(codepoint) or isBidiFormattingControl(codepoint),
    };
    if (escape) {
        return .{ .source_len = sequence_len, .bytes = writeCodepointEscape(buf, codepoint) };
    }
    return .{ .source_len = sequence_len, .bytes = sequence };
}

fn writeTerminalSafeToken(writer: *std.Io.Writer, raw: []const u8, index: usize) !void {
    var token_buf: [12]u8 = undefined;
    const token = terminalSafeToken(raw, index, &token_buf);
    try writer.writeAll(token.bytes);
}

fn writeByteEscape(buf: *[12]u8, byte: u8) []const u8 {
    buf[0] = '\\';
    buf[1] = 'x';
    const end = 2 + std.fmt.printInt(
        buf[2..],
        byte,
        16,
        .lower,
        .{ .width = 2, .fill = '0' },
    );
    return buf[0..end];
}

fn writeCodepointEscape(buf: *[12]u8, codepoint: u21) []const u8 {
    buf[0] = '\\';
    buf[1] = 'u';
    buf[2] = '{';
    const digit_end = 3 + std.fmt.printInt(
        buf[3 .. buf.len - 1],
        codepoint,
        16,
        .lower,
        .{ .width = 4, .fill = '0' },
    );
    buf[digit_end] = '}';
    return buf[0 .. digit_end + 1];
}

/// The C1 controls, U+0080 to U+009F. A terminal can read U+009B as CSI and
/// U+009D as OSC, as it reads ESC [ and ESC ], so text never draws them: the
/// escaped forms show them (`terminalSafeToken`), and text drawn without
/// controls drops them (`drawnCodepoint`).
fn isC1Control(codepoint: u21) bool {
    return codepoint >= 0x80 and codepoint <= 0x9f;
}

/// Unicode bidirectional formatting controls that embed, override, or isolate
/// text: U+202A to U+202E and U+2066 to U+2069. Ordinary directional marks
/// (U+061C, U+200E, U+200F) stay outside this set so prose in scripts such as
/// Arabic and Hebrew keeps them intact.
pub fn isBidiFormattingControl(codepoint: u21) bool {
    return (codepoint >= 0x202a and codepoint <= 0x202e) or
        (codepoint >= 0x2066 and codepoint <= 0x2069);
}

/// The tags block (U+E0000 to U+E007F) and the supplementary variation
/// selectors (U+E0100 to U+E01EF) draw nothing, so text can hide words in
/// them, such as in an approval's command; they show as escapes too. The
/// Arabic letter mark (U+061C) is a bidirectional control like the marks
/// from U+200E, so it shows as an escape with them.
pub fn isNonPrintingCodepoint(codepoint: u21) bool {
    return isC1Control(codepoint) or
        codepoint == 0x061c or
        (codepoint >= 0x200b and codepoint <= 0x200f) or
        (codepoint >= 0x2028 and codepoint <= 0x202e) or
        (codepoint >= 0x2060 and codepoint <= 0x206f) or
        codepoint == 0xfeff or
        (codepoint >= 0xe0000 and codepoint <= 0xe007f) or
        (codepoint >= 0xe0100 and codepoint <= 0xe01ef);
}

/// Whether `text` can be a link's address as fx writes it: UTF-8 with no
/// control byte, no code point that `isNonPrintingCodepoint` names, and no
/// format character (`display_width.isFormatCodepoint`), such as a right-to-left override,
/// a zero-width space, or a soft hyphen. The reader sees only a link's text,
/// so no part of its address may turn around or hide. The markdown
/// parser makes a link only of such an address, and a table keeps only such
/// a link. Only an address refuses every format character: the terminal-safe
/// escapes show only what `isNonPrintingCodepoint` names, and other text
/// keeps the rest, such as a soft hyphen.
pub fn isLinkAddressText(text: []const u8) bool {
    var index: usize = 0;
    while (index < text.len) {
        const byte = text[index];
        if (byte < 0x20 or byte == 0x7f) return false;
        if (byte < 0x80) {
            index += 1;
            continue;
        }
        const sequence_len = std.unicode.utf8ByteSequenceLength(byte) catch return false;
        if (index + sequence_len > text.len) return false;
        const codepoint = display_width.decodeUtf8Sequence(text[index .. index + sequence_len]) catch return false;
        if (isNonPrintingCodepoint(codepoint) or display_width.isFormatCodepoint(codepoint)) return false;
        index += sequence_len;
    }
    return true;
}

test "a link's address is UTF-8 text with no control and no character that draws nothing or turns text around" {
    for ([_][]const u8{ "https://example.com/a?b=c#d", "https://例え.jp/Zürich", "https://example.com/\u{1f600}", "mailto:dev@example.com", "" }) |address| {
        errdefer std.debug.print("address {f}\n", .{std.zig.fmtString(address)});
        try std.testing.expect(isLinkAddressText(address));
    }
    const refused = [_][]const u8{
        "https://a/\x00",      "https://a/\x1b",      "https://a/\x7f",     "https://a/\u{85}",   "https://a/\u{9b}",
        "https://a/\xff",      "https://a/\xc3",      "https://a/\u{61c}",  "https://a/\u{200b}", "https://a/\u{200d}",
        "https://a/\u{200f}",  "https://a/\u{2028}",  "https://a/\u{202e}", "https://a/\u{2066}", "https://a/\u{feff}",
        "https://a/\u{e0001}", "https://a/\u{e0100}",
    };
    for (refused) |address| {
        errdefer std.debug.print("address {f}\n", .{std.zig.fmtString(address)});
        try std.testing.expect(!isLinkAddressText(address));
    }
}

test "a link's address holds no format character, such as a soft hyphen" {
    const refused = [_]u21{
        0x00ad, 0x0600,  0x0605,  0x06dd,  0x070f,  0x0890,  0x0891,  0x08e2,  0x180e,  0xfff9,
        0xfffb, 0x110bd, 0x110cd, 0x13430, 0x1343f, 0x1bca0, 0x1bca3, 0x1d173, 0x1d17a,
    };
    // The assigned code points beside each range are not format characters,
    // so they stay.
    const kept = [_]u21{ 0x00ac, 0x00ae, 0x0606, 0x06de, 0x0710, 0x08e3, 0x180d, 0x180f, 0xfffc, 0x110be, 0x13440, 0x1bc9f, 0x1d172, 0x1d17b };
    var buf: [32]u8 = undefined;
    for (refused) |codepoint| {
        errdefer std.debug.print("refused U+{X:0>4}\n", .{codepoint});
        try std.testing.expect(!isLinkAddressText(try std.mem.print(&buf, "https://a/x{u}y", .{codepoint})));
    }
    for (kept) |codepoint| {
        errdefer std.debug.print("kept U+{X:0>4}\n", .{codepoint});
        try std.testing.expect(isLinkAddressText(try std.mem.print(&buf, "https://a/x{u}y", .{codepoint})));
    }
}

test "terminal-safe text shows every bidirectional control and line separator as an escape" {
    const alloc = std.testing.allocator;
    // All 14 of them, the Arabic letter mark too.
    var encoded = try encodeTerminalSafeInline(alloc, "a\u{061c}b\u{200e}\u{200f}c\u{202a}\u{202b}\u{202c}\u{202d}\u{202e}d\u{2066}\u{2067}\u{2068}\u{2069}e\u{2028}\u{2029}f", std.math.maxInt(usize));
    defer encoded.deinit(alloc);
    try std.testing.expectEqualStrings("a\\u{061c}b\\u{200e}\\u{200f}c\\u{202a}\\u{202b}\\u{202c}\\u{202d}\\u{202e}d\\u{2066}\\u{2067}\\u{2068}\\u{2069}e\\u{2028}\\u{2029}f", encoded.bytes);
    // Its neighbours are Arabic punctuation and letters, which stay.
    var neighbours = try encodeTerminalSafeInline(alloc, "\u{061b}\u{061d}", std.math.maxInt(usize));
    defer neighbours.deinit(alloc);
    try std.testing.expectEqualStrings("\u{061b}\u{061d}", neighbours.bytes);
}

test "terminal-safe text shows tag characters and supplementary variation selectors as escapes" {
    const alloc = std.testing.allocator;
    var encoded = try encodeTerminalSafeInline(alloc, "\u{e0000}a\u{e0001}b\u{e0020}\u{e007f}c\u{e0100}\u{e01ef}d", std.math.maxInt(usize));
    defer encoded.deinit(alloc);
    try std.testing.expectEqualStrings("\\u{e0000}a\\u{e0001}b\\u{e0020}\\u{e007f}c\\u{e0100}\\u{e01ef}d", encoded.bytes);
    // The marks and selectors that shape visible text stay as they are, and
    // so do the code points right outside both ranges.
    var kept = try encodeTerminalSafeInline(alloc, "e\u{0301} \u{2764}\u{fe0f} \u{e0080} \u{e00ff} \u{e01f0}", std.math.maxInt(usize));
    defer kept.deinit(alloc);
    try std.testing.expectEqualStrings("e\u{0301} \u{2764}\u{fe0f} \u{e0080} \u{e00ff} \u{e01f0}", kept.bytes);
}

/// The secret that starts at `start` in `text`, read as plain text.
/// `SecretSpans` reads a JSON document's strings instead.
fn findSecretSpan(text: []const u8, start: usize) ?SecretSpan {
    const seg: Segment = .plain(text);
    const from: UnitContext = .plainAt(text, start);
    var url_cache: url_reader.SpanCache = .{};
    const span = findKnownSecretSpan(text, start) orelse
        urlSpan(text, 0, text.len, start, false, &url_cache, 0) orelse
        matchesPasswordOrCookie(from.ruleAt(seg)) orelse return null;
    return coverSecrets(seg, from, span);
}

fn urlSpan(
    text: []const u8,
    seg_start: usize,
    seg_end: usize,
    at: usize,
    json: bool,
    cache: *url_reader.SpanCache,
    base: usize,
) ?SecretSpan {
    const f = url_reader.spanAt(text, seg_start, seg_end, at, json, cache) orelse return null;
    const r = f.first orelse return null;
    const span_end = if (f.tail != null) f.end else r[1];
    return .{ .prefix_end = r[0] - base, .value_len = span_end - r[0], .kind = "url_credentials" };
}

/// The keys, tokens, and URL credentials that need no context around them.
fn findKnownSecretSpan(text: []const u8, start: usize) ?SecretSpan {
    if (text[start] == '-') if (matchesPemPrivateKey(text, start)) |span| return span;
    if (start >= 2 and text[start - 1] == '/' and text[start - 2] == '/') {
        if (matchesKeyHost(text, start)) |span| return span;
    }
    if (matchesAwsAccessKey(text, start)) |span| return span;
    if (matchesSensitiveAssignment(text, start)) |span| return span;
    if (start + 3 < text.len) {
        if (matchesInlineKey(text, start)) |span| return span;
    }
    return null;
}

/// The read budget of one span's cover (`Segment.takeWork`): this many
/// units for each unit from the span's start to its segment's end, and a floor
/// for short segments. A cover of ordinary text reads far less.
const cover_work_per_unit = 16;
const cover_work_floor = 64 * 1024;

/// `span`, a secret in `seg`, grown to the end of each secret that starts
/// inside it and runs past it: a key or token (`findKnownSecretSpan`) or a
/// password or cookie field (`matchesPasswordOrCookie`). Masking resumes after
/// a span, so without this a span that ends inside `API_TOKEN="x y"`, as the
/// value `PASSWORD=` of `OPENAI_API_KEY=PASSWORD="x y"` does, or a quoted
/// value that runs into the next line and ends at the next field's opening
/// quote, would hide that field's key and show its value.
///
/// `from` is where the rules found `span`, at or before its value. The
/// cover reads the units from there, so each place inside the span has the
/// line, command, and open string that the scan would give it there: a field
/// in `MY_TOKEN='--password x' echo` ends at the `'` that closes the value,
/// and `mysql -p` in `MY_TOKEN='mysql -px'` is on a line that runs a MySQL
/// client. A field starts only where a word can (`UnitContext.startsWord`),
/// so the `cookie:` of `https://cookie:a=b@host` or `KEY=cookie:a=b` is part
/// of its value, not a header that runs to its line's end. A key or token is
/// looked for at every byte, as the scan looks, but only within `seg`, and
/// does not take the quote that closes the value as its own
/// (`OwnClose.readAsOwn`). A word that a shell joins right after that quote
/// is part of the value (`joinedWord`). A span that grows holds a quote of
/// the field that grew it, so it is `inexact`.
///
/// Each secret it finds pays its length from the read budget
/// (`Segment.takeWork`), which the password rules also read within, so a run
/// such as `TOKEN=TOKEN=...` or a line of `Cookie:` headers, whose values all
/// reach its end, costs time in proportion to its length. When the budget
/// runs out the span runs to its segment's end, `inexact`, so it fails
/// closed.
fn coverSecrets(span_seg: Segment, from: UnitContext, span: SecretSpan) SecretSpan {
    var work: usize = cover_work_per_unit * (span_seg.end -| span.prefix_end) + cover_work_floor;
    var seg = span_seg;
    seg.work = &work;
    const text = seg.text[0..seg.end];
    const own_close: ?OwnClose = .of(seg, span);
    var covered = span;
    var unit = from;
    while (unit.at < span.prefix_end and unit.at < seg.end) unit.read(seg);
    const own_end = span.prefix_end + span.value_len;
    // The walk's context at the value's own closing quote, for the word a
    // shell joins after it.
    var at_close: ?UnitContext = null;
    var joined_read = false;
    var url_cache: url_reader.SpanCache = .{};
    while (true) {
        while (unit.at < covered.prefix_end + covered.value_len and unit.at < seg.end) {
            if (at_close == null and unit.at >= own_end) at_close = unit;
            // Keys and tokens need no context, so they are read at each byte
            // of the unit, as the scan reads them: a key can start inside a
            // unit, as `token=` does in the `\t` of a plain `\token=`.
            const unit_end = unit.at + seg.unitAt(unit.at).len;
            var at = unit.at;
            while (at < unit_end) : (at += 1) {
                const found = findKnownSecretSpan(text, at) orelse
                    urlSpan(text, seg.begin, seg.end, at, seg.json, &url_cache, 0) orelse continue;
                if (!payForFound(seg, &covered, at, found)) return covered;
                if (own_close) |close| {
                    if (close.readAsOwn(at, found)) continue;
                }
                extendCover(&covered, found);
            }
            if (unit.startsWord(seg)) {
                if (matchesPasswordOrCookie(unit.ruleAt(seg))) |found| {
                    if (!growCover(seg, &covered, unit.at, found)) return covered;
                }
            }
            unit.read(seg);
        }
        // A word right after the value's own closing quote is part of the
        // value, as a shell joins it, so the cover reads it too, also when
        // a field inside the value grew the cover to some of it. Its
        // secrets are found in the same walk.
        if (joined_read) break;
        joined_read = true;
        if (at_close == null and unit.at >= own_end) at_close = unit;
        const word = joinedWord(seg, span, at_close orelse break) orelse break;
        if (word.end <= covered.prefix_end + covered.value_len) break;
        covered.value_len = word.end - covered.prefix_end;
        covered.quote = word.unclosed;
        covered.inexact = true;
    }
    return covered;
}

/// Pays for `found`, a secret that starts at `at` inside `covered`
/// (`payForFound`), and grows `covered` to its end. False when the budget
/// runs out.
fn growCover(seg: Segment, covered: *SecretSpan, at: usize, found: SecretSpan) bool {
    if (!payForFound(seg, covered, at, found)) return false;
    extendCover(covered, found);
    return true;
}

/// Pays the length of `found`, a secret that starts at `at`, from the read
/// budget, also when the cover then leaves it out (`OwnClose.readAsOwn`):
/// finding it read that far. False when the budget runs out: `covered` then
/// runs to its segment's end, `inexact`, so it fails closed.
fn payForFound(seg: Segment, covered: *SecretSpan, at: usize, found: SecretSpan) bool {
    const inner_end = found.prefix_end + found.value_len;
    if (seg.takeWork(inner_end -| at)) return true;
    covered.value_len = seg.end - covered.prefix_end;
    covered.inexact = true;
    return false;
}

/// Grows `covered` to the end of `found`, a secret inside it.
fn extendCover(covered: *SecretSpan, found: SecretSpan) void {
    const inner_end = found.prefix_end + found.value_len;
    if (inner_end > covered.prefix_end + covered.value_len) {
        covered.value_len = inner_end - covered.prefix_end;
        covered.quote = found.quote;
        covered.inexact = true;
    }
}

/// The shell word right after the quote that closes `span`'s own value, when
/// it starts with another quoted part, as `\''b'` after `'a'` in
/// `KEY='a'\''b' echo`: an escaped quote or a reopened quote, which a shell
/// joins to that value. Null otherwise; plain text right after the quote,
/// as in `KEY="$x"suffix`, stays. `unit` stands at that quote, so a quote
/// that ends the string around the value, read from the start of its line,
/// ends the word too.
fn joinedWord(seg: Segment, span: SecretSpan, unit: UnitContext) ?ShellWord {
    const close = OwnClose.closeQuote(seg, span) orelse return null;
    if (close.end >= seg.end or quoteAt(seg, close.end) == null) return null;
    const line_start = unit.ruleAt(seg).line_start;
    const around = if (line_start) |start| openQuoteAt(seg, start, close.end) else null;
    const word = readShellWord(seg, close.end, around, null);
    return if (word.end > close.end) word else null;
}

/// The quote that closes a span's own value, at `at`, and the last quote
/// inside that value, if it holds one (`coverSecrets`).
const OwnClose = struct {
    at: usize,
    last_inner_quote: ?usize,

    /// The closing quote of `span` in `seg`, or null when no quote of the
    /// kind that opened its value, right before it, closes it and ends its
    /// shell word. A quote that could open the next key's value is not taken
    /// as the close: a bare `"` that ends an escaped `\"` value, as in
    /// `TOKEN=\"a API_KEY="b"`, or a quote that a word follows, as in
    /// `KEY='a TOKEN='b c'`.
    fn of(seg: Segment, span: SecretSpan) ?OwnClose {
        const close = closeQuote(seg, span) orelse return null;
        if (wordFollows(seg, close)) return null;
        const end = span.prefix_end + span.value_len;
        const last = std.mem.findLastAny(u8, seg.text[span.prefix_end..end], "'\"");
        return .{ .at = end, .last_inner_quote = if (last) |i| span.prefix_end + i else null };
    }

    /// The quote right after `span`'s value, when it is of the kind that
    /// opened that value, right before it: the same quote after as many
    /// backslashes.
    fn closeQuote(seg: Segment, span: SecretSpan) ?QuoteAt {
        if (span.quote == null) return null;
        const end = span.prefix_end + span.value_len;
        if (end >= seg.end) return null;
        const close = quoteAt(seg, end) orelse return null;
        const open = quoteEndingAt(seg, span.prefix_end) orelse return null;
        if (open.char != close.char or open.escapes != close.escapes) return null;
        return close;
    }

    /// Whether a word goes on right after `close`, which a shell joins to
    /// the value it closes: neither whitespace, a shell operator, nor the
    /// segment's end comes there.
    fn wordFollows(seg: Segment, close: QuoteAt) bool {
        if (close.end >= seg.end) return false;
        const next = seg.unitAt(close.end).byte;
        return !std.ascii.isWhitespace(next) and !isShellOperator(next);
    }

    /// The quote, with the backslashes before it, that ends right before
    /// `at` in `seg`, or null.
    fn quoteEndingAt(seg: Segment, at: usize) ?QuoteAt {
        if (at <= seg.begin or (seg.text[at - 1] != '\'' and seg.text[at - 1] != '"')) return null;
        var start = at - 1;
        while (start > seg.begin and seg.text[start - 1] == '\\') start -= 1;
        const quote = quoteAt(seg, start) orelse return null;
        return if (quote.end == at) quote else null;
    }

    /// Whether `found`, a key or token that starts at `at` inside the value
    /// and runs past this quote, reads this quote as its own: a quote closes
    /// its value, and no quote comes between `at` and this one, so this one
    /// opened it. That quote ends the string the key is in, so it opens no
    /// value, as it does not for `TOKEN=` in `KEY='mysql -pTOKEN=' echo` or
    /// `KEY='TOKEN=a=' echo`. A quote before it can open a value that holds
    /// it, as the `"` of `KEY='TOKEN="it's"'` does. A URL's credentials end
    /// at their `@`, whatever quotes they hold, as in
    /// `KEY='https://u:a'\''b@host'`, so they read no quote as their own.
    fn readAsOwn(self: OwnClose, at: usize, found: SecretSpan) bool {
        if (found.quote == null) return false;
        if (at >= self.at or found.prefix_end + found.value_len <= self.at) return false;
        const quote = self.last_inner_quote orelse return true;
        return quote < at;
    }
};

/// Whether a URL's host, with its port, holds a key, whole or ended by a cut
/// marker, in any case. A host's case does not matter (RFC 3986 3.2.2), and
/// web_fetch shows it lowered, so a prefix is matched in any case and a
/// body's case is no evidence (`looksRandom` is not asked); a name that
/// starts like a key and is as long as one hides too. Each label is read on
/// its own: a `.` can be part of a token, so read whole, a key in a later
/// label, as in `api.sk-proj-abc...`, or one that a `.` ends, as an AWS key
/// before `.example.com`, would be missed, and `sk-docs.example.com` would
/// read as one key. A run of dots stays with the label before it, as the cut
/// marker that ends it. A key whose body holds dots, a `ya29.` Google token,
/// runs across labels (`hostHoldsDottedKey`).
pub fn hostHoldsKey(host: []const u8) bool {
    if (hostHoldsDottedKey(host)) return true;
    var start: usize = 0;
    for (host, 0..) |byte, at| {
        if (byte != '.' or at + 1 >= host.len or host[at + 1] == '.') continue;
        const end = if (at > 0 and host[at - 1] == '.') at + 1 else at;
        if (hostLabelHoldsKey(host[start..end])) return true;
        start = at + 1;
    }
    return hostLabelHoldsKey(host[start..]);
}

/// Whether `value` holds a credential token on its own, a cut-short secret, a
/// case-insensitive `bearer` scheme followed by whitespace and a token, or a
/// key-bearing segment starting at byte 0 or immediately after a common
/// delimiter (`.`, `-`, `_`, `:`, `/`, `=`, `?`, `&`, `,`, or whitespace).
/// Reuses `hasSecretTokenCutShort` and `hostHoldsKey` so token shapes live in
/// one place (RULES A4, RULES S3).
pub fn textHoldsDelimitedKey(value: []const u8) bool {
    if (value.len == 0) return false;
    if (hasSecretTokenCutShort(value)) return true;
    if (hostHoldsKey(value)) return true;
    for (value, 0..) |byte, at| {
        if (at == 0 or !std.ascii.isAlphanumeric(value[at - 1])) {
            const scheme_len: ?usize = if (std.ascii.startsWithIgnoreCase(value[at..], "bearer"))
                "bearer".len
            else if (std.ascii.startsWithIgnoreCase(value[at..], "basic"))
                "basic".len
            else
                null;
            if (scheme_len) |slen| {
                var pos = at + slen;
                const ws_start = pos;
                while (pos < value.len and (value[pos] == ' ' or value[pos] == '\t' or value[pos] < 0x20 or value[pos] == 0x7f)) : (pos += 1) {}
                if (pos > ws_start and pos < value.len) {
                    var tok_len: usize = 0;
                    while (pos + tok_len < value.len and !std.ascii.isWhitespace(value[pos + tok_len]) and value[pos + tok_len] >= 0x20 and value[pos + tok_len] != 0x7f) : (tok_len += 1) {}
                    if (tok_len >= 1) return true;
                }
            }
        }
        if (at + 1 >= value.len) break;
        const is_delim = switch (byte) {
            '-', '_', ':', '/', '=', '?', '&', ',', ' ', '\t', '\r', '\n' => true,
            else => false,
        };
        if (!is_delim) continue;
        const slice = value[at + 1 .. @min(at + 1 + 256, value.len)];
        if (hostHoldsKey(slice)) return true;
    }
    return false;
}

fn copyRedacted(out: []u8) []const u8 {
    const kept = utf8PrefixByBytes("[redacted]", out.len);
    @memcpy(out[0..kept.len], kept);
    return out[0..kept.len];
}

/// Sanitizes an edge/request ID header (such as `x-vercel-id`) for `/trace`
/// using a strict printable-ASCII token allowlist (`[A-Za-z0-9:._-]`, at most
/// 4096 bytes) and checking the full value for embedded secrets *before*
/// truncating to `out.len` (RULES A4, RULES S3). Any whitespace, ASCII/C1 control
/// byte, ANSI escape, non-ASCII byte (including `U+00A0` and `U+200B`),
/// punctuation outside `:._-`, or secret-shaped value fails closed to
/// `[redacted]`.
pub fn sanitizeHeaderForTrace(out: []u8, value: []const u8) []const u8 {
    if (value.len > 4096) return copyRedacted(out);
    for (value) |byte| {
        const allowed = std.ascii.isAlphanumeric(byte) or byte == ':' or byte == '.' or byte == '_' or byte == '-';
        if (!allowed) return copyRedacted(out);
    }
    if (textHoldsDelimitedKey(value)) return copyRedacted(out);
    const len = @min(value.len, out.len);
    @memcpy(out[0..len], value[0..len]);
    return out[0..len];
}

/// The host of the authority that starts at `start`, right after a `//`, when
/// it holds a key (`hostHoldsKey`): a URL's own, one nested in a URL, or a
/// path's `//` authority. The rules for keys read none right after a `.`,
/// and a host's labels hold one there. The authority runs over the bytes a
/// host, its port, and its user info can hold, a cut marker's `…` among
/// them, and the host starts after its last `@`. The span is the whole
/// authority, its user info too: masking goes on after a span, so user info
/// left out of it, such as a token used as a user name, would never be read.
fn matchesKeyHost(text: []const u8, start: usize) ?SecretSpan {
    var end = start;
    while (end < text.len and isAuthorityByte(text[end])) end += 1;
    const authority = text[start..end];
    const host_start = if (std.mem.findScalarLast(u8, authority, '@')) |at| start + at + 1 else start;
    if (host_start == end or !hostHoldsKey(text[host_start..end])) return null;
    return .{ .prefix_end = start, .value_len = end - start, .kind = "url_host" };
}

fn isAuthorityByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c >= 0x80 or std.mem.findScalar(u8, "-._~:@%[]!$&+=", c) != null;
}

/// Whether a label of a host starts with a key, as `hostHoldsKey` reads one.
fn hostLabelHoldsKey(label: []const u8) bool {
    for (aws_key_prefixes) |prefix| {
        if (!std.ascii.startsWithIgnoreCase(label, prefix)) continue;
        const end = alphanumericEnd(label, 0);
        if (end == aws_access_key_bytes or startsCutMarker(label[end..])) return true;
    }
    for (github_token_prefixes) |prefix| {
        if (!std.ascii.startsWithIgnoreCase(label, prefix)) continue;
        const end = alphanumericEnd(label, prefix.len);
        if (end >= github_token_bytes or startsCutMarker(label[end..])) return true;
    }
    for (inline_token_shapes) |shape| {
        if (shape.body == .dotted_random or !std.ascii.startsWithIgnoreCase(label, shape.prefix)) continue;
        if (hostKeyEnds(label, 0, shape) != null) return true;
    }
    return false;
}

/// The end of the run of `shape`'s body bytes after its prefix at `start` of
/// `text` when the run is a key in a host, as `hostHoldsKey` reads one: cut
/// short by a marker, or as long as the shape needs, with its longest piece as
/// long as a dotted shape needs. Null otherwise.
fn hostKeyEnds(text: []const u8, start: usize, shape: TokenShape) ?usize {
    var end = start + shape.prefix.len;
    while (end < text.len and isTokenBodyChar(shape.body, text[end])) end += 1;
    // A body that holds dots takes the marker into its run, with the labels
    // after it; one that does not stops right before it.
    if (std.mem.find(u8, text[start + shape.prefix.len .. end], "...") != null or startsCutMarker(text[end..])) return end;
    var key_end = end;
    while (key_end > start + shape.prefix.len and text[key_end - 1] == '.') key_end -= 1;
    if (key_end - start < shape.min_bytes) return null;
    if (shape.body == .dotted_random and longestPiece(text[start + shape.prefix.len .. key_end], '.') < shape.min_piece_bytes) return null;
    return end;
}

/// Whether `text` starts with a cut marker: `...` or `…`.
fn startsCutMarker(text: []const u8) bool {
    return std.mem.startsWith(u8, text, "...") or std.mem.startsWith(u8, text, "\u{2026}");
}

/// Where the run of letters and digits from `from` in `text` ends.
fn alphanumericEnd(text: []const u8, from: usize) usize {
    var end = from;
    while (end < text.len and std.ascii.isAlphanumeric(text[end])) end += 1;
    return end;
}

/// Whether a key whose body can hold dots, a `ya29.` Google token, starts at
/// the start of `host` or right after one of its dots, as `hostHoldsKey`
/// reads one. A start inside the run of body bytes that an earlier start
/// read is not read again: it would hold a shorter body of the same run,
/// with no more pieces and no marker, so it holds no key either, and the
/// work stays linear.
fn hostHoldsDottedKey(host: []const u8) bool {
    var read_to: usize = 0;
    for (0..host.len) |start| {
        if (start < read_to or (start > 0 and host[start - 1] != '.')) continue;
        for (inline_token_shapes) |shape| {
            if (shape.body != .dotted_random or !std.ascii.startsWithIgnoreCase(host[start..], shape.prefix)) continue;
            if (hostKeyEnds(host, start, shape) != null) return true;
            var end = start + shape.prefix.len;
            while (end < host.len and isTokenBodyChar(shape.body, host[end])) end += 1;
            read_to = @max(read_to, end);
        }
    }
    return false;
}

/// `hasSecretToken`, and also whether a cut marker ends a key, a token, or a
/// URL credential, as `maskSecretsCutShort` finds one.
pub fn hasSecretTokenCutShort(text: []const u8) bool {
    if (hasSecretToken(text)) return true;
    var spans: CutShortSpans = .{ .text = text };
    return spans.next() != null;
}

/// Whether `text` holds a credential token that `maskSecrets` masks on its
/// own, with no key in front: an AWS access key ID, an API key with a known
/// prefix, a Slack, GitHub, Vercel, or Google token, or a `Bearer ` token. It uses the
/// matchers and prefix lists that `findSecretSpan` uses, so the token shapes
/// live in one place (RULES A4).
fn hasSecretToken(text: []const u8) bool {
    for (0..text.len) |start| {
        if (matchesAwsAccessKey(text, start) != null) return true;
        if (start + 3 < text.len and matchesInlineKey(text, start) != null) return true;
    }
    return false;
}

/// The bytes that may follow a token's start, and what tells a key from a
/// name that shares the start.
const TokenBody = enum {
    /// Any `isTokenChar` bytes.
    any,
    /// `isTokenChar` bytes but `.`: keys that never hold a dot, so a dot ends
    /// one, and a host name such as `sk-docs.example.com` holds none.
    undotted,
    /// Letters, digits, `_`, and `-`, at least one of them an uppercase letter
    /// or a digit, as in a random key: a snake_case name such as
    /// `vca_register_device_driver` holds neither.
    random,
    /// `random` bytes in pieces joined by dots, as in a `ya29.c.` token, one
    /// piece at least `min_piece_bytes` long: a host name's labels are short.
    /// A dot that ends the token ends a sentence and stays unmasked.
    dotted_random,
};

/// A key or token that `matchesInlineKey` finds by its start.
const TokenShape = struct {
    prefix: []const u8,
    body: TokenBody = .any,
    /// The fewest bytes of the whole token, its start included.
    min_bytes: usize,
    /// For `dotted_random`, the fewest bytes of the longest piece.
    min_piece_bytes: usize = 0,
};

/// Every key and token `matchesInlineKey` finds by its start, the one list of
/// them (RULES A4). Each rule keeps ordinary words that share the start unmasked.
const inline_token_shapes = [_]TokenShape{
    .{ .prefix = "sk-", .body = .undotted, .min_bytes = 16 },
    .{ .prefix = "sk_live_", .body = .undotted, .min_bytes = 16 },
    .{ .prefix = "pk_live_", .body = .undotted, .min_bytes = 16 },
    .{ .prefix = "github_pat_", .body = .undotted, .min_bytes = 16 },
    .{ .prefix = "xoxb-", .body = .undotted, .min_bytes = 16 },
    .{ .prefix = "xoxp-", .body = .undotted, .min_bytes = 16 },
    // AI Gateway API keys and Vercel access tokens: the start and 56 letters
    // and digits, which some scanners let hold `_` and `-` too. `vck_`, `AIza`,
    // and `xai-` start the keys of fx's own providers, AI Gateway, Google, and
    // xAI, so a provider's error text that holds one is masked even when it
    // is not the key the request sent. A short AI Gateway key is masked too.
    .{ .prefix = "vck_", .body = .random, .min_bytes = 16 },
    // `vca_` and `ya29.` start the access tokens of fx's sign-ins with Vercel
    // and Google.
    .{ .prefix = "vca_", .body = .random, .min_bytes = 16 },
    // Vercel personal access, refresh, and integration tokens (`vcp_`, `vcr_`, `vci_`).
    .{ .prefix = "vcp_", .body = .random, .min_bytes = 16 },
    .{ .prefix = "vcr_", .body = .random, .min_bytes = 16 },
    .{ .prefix = "vci_", .body = .random, .min_bytes = 16 },
    // Google API keys: `AIza` and 35 bytes, or fewer when a provider quotes
    // part of one. A longer run is masked whole, since a key that more token
    // bytes follow is still a key.
    .{ .prefix = "AIza", .body = .random, .min_bytes = 16 },
    // Google OAuth access tokens, which can hold dots, as `ya29.c.` ones do.
    // A piece as long as the shortest body, so a token at the floor matches.
    .{ .prefix = "ya29.", .body = .dotted_random, .min_bytes = 16, .min_piece_bytes = 16 - "ya29.".len },
    // Google OAuth refresh tokens start `1//0`, never `1//` and a letter, so
    // Python's `1//name` stays unmasked, and hold no dot, so `1//0.5` does.
    .{ .prefix = "1//0", .body = .random, .min_bytes = 30 },
    // xAI API keys.
    .{ .prefix = "xai-", .body = .undotted, .min_bytes = 16 },
};

/// The end of the token of `shape` that starts at `start` with its prefix, or
/// null when the bytes after the prefix break one of the shape's rules.
fn tokenEnd(text: []const u8, start: usize, shape: TokenShape) ?usize {
    const body_start = start + shape.prefix.len;
    var end = body_start;
    while (end < text.len and isTokenBodyChar(shape.body, text[end])) : (end += 1) {}
    if (shape.body == .dotted_random) {
        while (end > body_start and text[end - 1] == '.') : (end -= 1) {}
    }
    const total = end - start;
    if (total < shape.min_bytes) return null;
    const body = text[body_start..end];
    const kept = switch (shape.body) {
        .any, .undotted => true,
        .random => looksRandom(body),
        .dotted_random => looksRandom(body) and longestPiece(body, '.') >= shape.min_piece_bytes,
    };
    return if (kept) end else null;
}

fn isTokenBodyChar(body: TokenBody, c: u8) bool {
    return switch (body) {
        .any => isTokenChar(c),
        .undotted => isTokenChar(c) and c != '.',
        .random => std.ascii.isAlphanumeric(c) or c == '_' or c == '-',
        .dotted_random => std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.',
    };
}

/// Whether `body` holds an uppercase letter or a digit.
fn looksRandom(body: []const u8) bool {
    for (body) |c| if (std.ascii.isUpper(c) or std.ascii.isDigit(c)) return true;
    return false;
}

fn longestPiece(text: []const u8, separator: u8) usize {
    var longest: usize = 0;
    var pieces = std.mem.splitScalar(u8, text, separator);
    while (pieces.next()) |piece| longest = @max(longest, piece.len);
    return longest;
}

/// The fewest bytes of a `Bearer ` token, its prefix included.
const min_bearer_token_bytes = 16;

/// The starts of `inline_token_shapes`, without `Bearer `, which holds a space.
const inline_key_prefixes = blk: {
    var prefixes: [inline_token_shapes.len][]const u8 = undefined;
    for (&prefixes, inline_token_shapes) |*prefix, shape| prefix.* = shape.prefix;
    break :blk prefixes;
};
const github_token_prefixes = [_][]const u8{ "ghp_", "gho_", "ghu_", "ghs_", "ghr_" };
const aws_key_prefixes = [_][]const u8{ "AKIA", "ASIA", "AIDA", "AGPA", "AROA", "ANPA" };

/// The slice of `inline_key_shapes` that `matchesInlineKey` tries for a given
/// first byte. GitHub's `gh*_` tokens are checked directly on `b == 'g'`.
const InlineKeyRange = struct {
    start: u8 = 0,
    len: u8 = 0,
};

const InlineKeyIndex = struct {
    shapes: [inline_token_shapes.len + 1]TokenShape,
    first_bytes: [256]InlineKeyRange,
};

const inline_key_index: InlineKeyIndex = blk: {
    @setEvalBranchQuota(10_000);
    const all_shapes = inline_token_shapes ++ [_]TokenShape{.{ .prefix = bearer_prefix, .min_bytes = min_bearer_token_bytes }};
    std.debug.assert(all_shapes.len <= std.math.maxInt(u8));
    for (github_token_prefixes) |prefix| std.debug.assert(prefix.len > 0 and prefix[0] == 'g');

    var counts: [256]u8 = @splat(0);
    for (all_shapes) |shape| {
        std.debug.assert(shape.prefix.len > 0);
        counts[shape.prefix[0]] += 1;
    }

    var table: [256]InlineKeyRange = @splat(.{});
    var cursor: usize = 0;
    for (0..256) |byte| {
        const count = counts[byte];
        if (count > 0) {
            table[byte] = .{ .start = @intCast(cursor), .len = count };
            cursor += count;
        }
    }

    var offsets: [256]u8 = @splat(0);
    var grouped: [all_shapes.len]TokenShape = undefined;
    for (all_shapes) |shape| {
        const byte = shape.prefix[0];
        grouped[table[byte].start + offsets[byte]] = shape;
        offsets[byte] += 1;
    }

    break :blk .{ .shapes = grouped, .first_bytes = table };
};

/// `inline_token_shapes` plus `Bearer `, grouped by first byte in original order.
const inline_key_shapes = inline_key_index.shapes;

/// The one first-byte table of `matchesInlineKey`. Masking asks it at every
/// byte of a text, so one lookup rules out most bytes, however many shapes
/// there are.
const inline_key_first_bytes: [256]InlineKeyRange = inline_key_index.first_bytes;

fn matchesInlineKey(text: []const u8, start: usize) ?SecretSpan {
    const b = text[start];
    const range = inline_key_first_bytes[b];
    const is_github = b == 'g';
    const is_jwt = b == 'e' and std.mem.startsWith(u8, text[start..], "eyJ");
    if (range.len == 0 and !is_github and !is_jwt) return null;
    if (!startsToken(text, start)) return null;
    for (inline_key_shapes[range.start..][0..range.len]) |shape| {
        if (start + shape.prefix.len < text.len and std.mem.startsWith(u8, text[start..], shape.prefix)) {
            if (tokenEnd(text, start, shape)) |end| return throughAssignment(text, .{ .prefix_end = start, .value_len = end - start, .kind = "token" });
        }
    }
    if (is_github) if (matchesGithubToken(text, start)) |span| return throughAssignment(text, span);
    if (is_jwt) if (jwtEnd(text, start, false)) |end| return throughAssignment(text, .{ .prefix_end = start, .value_len = end - start, .kind = "jwt" });
    return null;
}

/// `token`, run on to the end of a sensitive assignment's value when the
/// token's last word is that assignment's name, as in
/// `Bearer OPENAI_API_KEY=...`: a token stops at `=`, and the scan goes on
/// past the name, so it would not find the value, which need not look like
/// a token.
fn throughAssignment(text: []const u8, token: SecretSpan) SecretSpan {
    const end = token.prefix_end + token.value_len;
    if (end >= text.len or text[end] != '=') return token;
    var key_start = end;
    while (key_start > token.prefix_end and isAssignmentKeyChar(text[key_start - 1])) key_start -= 1;
    const assignment = sensitiveAssignmentFrom(text, key_start) orelse return token;
    const value_end = assignment.prefix_end + assignment.value_len;
    if (value_end <= end) return token;
    return .{ .prefix_end = token.prefix_end, .value_len = value_end - token.prefix_end, .kind = token.kind, .quote = assignment.quote, .inexact = assignment.inexact };
}

/// How many bytes a GitHub token takes at least, its prefix included.
const github_token_bytes = 40;

fn matchesGithubToken(text: []const u8, start: usize) ?SecretSpan {
    if (start + github_token_bytes > text.len) return null;
    var found = false;
    for (github_token_prefixes) |prefix| {
        if (std.mem.startsWith(u8, text[start..], prefix)) {
            found = true;
            break;
        }
    }
    if (!found) return null;
    var end = start + 4;
    while (end < text.len and isTokenChar(text[end])) : (end += 1) {}
    if (end - (start + 4) < 36) return null;
    return .{ .prefix_end = start, .value_len = end - start, .kind = "github_token" };
}

/// End of a compact 3-part JWT starting at `start` (`eyJ` header and payload
/// of at least 7 base64url bytes, signature of at least 8, no 4th segment), or
/// `text.len` when `cut` is true and the token stops mid-payload or signature.
noinline fn jwtEnd(text: []const u8, start: usize, cut: bool) ?usize {
    var i = start;
    for ([_]usize{ 7, 7, 8 }, 0..) |need, seg| {
        if (seg < 2 and !std.mem.startsWith(u8, text[i..], "eyJ")) return null;
        const from = i;
        while (i < text.len and isTokenBodyChar(.random, text[i])) : (i += 1) {}
        if (cut and seg > 0 and i == text.len) return i;
        if (i - from < need) return null;
        if (seg == 2) return if (i + 1 < text.len and text[i] == '.' and isTokenBodyChar(.random, text[i + 1])) null else i;
        if (i >= text.len or text[i] != '.') return null;
        i += 1;
    }
    unreachable;
}

/// How many bytes an AWS access key ID takes, its prefix included.
const aws_access_key_bytes = 20;

fn matchesAwsAccessKey(text: []const u8, start: usize) ?SecretSpan {
    for (aws_key_prefixes) |prefix| {
        if (start + aws_access_key_bytes > text.len or !std.mem.startsWith(u8, text[start..], prefix)) continue;
        const candidate = text[start .. start + aws_access_key_bytes];
        for (candidate) |c| {
            if (!(std.ascii.isUpper(c) or std.ascii.isDigit(c))) return null;
        }
        if (!startsToken(text, start)) return null;
        if (start + aws_access_key_bytes < text.len and isTokenChar(text[start + aws_access_key_bytes])) return null;
        return throughAssignment(text, .{ .prefix_end = start, .value_len = aws_access_key_bytes, .kind = "aws_access_key" });
    }
    return null;
}

fn matchesSensitiveAssignment(text: []const u8, start: usize) ?SecretSpan {
    if (insideKeyWord(text, start)) return null;
    return sensitiveAssignmentFrom(text, start);
}

/// Whether `at` is inside a word of key bytes: right after a letter, digit,
/// or `_`, unless a terminal escape sequence ends there, as `\x1b[1m` does
/// before a styled `passwd=`, though its last byte is a letter.
inline fn insideKeyWord(text: []const u8, at: usize) bool {
    if (at == 0 or !isAssignmentKeyChar(text[at - 1])) return false;
    // Masking asks this at most bytes, and most are inside a plain word,
    // where one lookup rules out an escape sequence; a call would cost more
    // than the lookup, so this and `escapeSequenceEndsAt` are inline.
    return at < 2 or !before_escape_final[text[at - 2]] or !escapeSequenceEndsAt(text, at);
}

/// `matchesSensitiveAssignment` with no check of the byte before `start`.
fn sensitiveAssignmentFrom(text: []const u8, start: usize) ?SecretSpan {
    if (start >= text.len or !isAssignmentKeyChar(text[start])) return null;

    var eq = start;
    while (eq < text.len and isAssignmentKeyChar(text[eq])) : (eq += 1) {}
    if (eq == start or eq >= text.len or text[eq] != '=') return null;
    const key = text[start..eq];
    if (!isSecretKey(key)) return null;

    const value_start = eq + 1;
    if (secretAssignmentValueSpan(text, start, value_start)) |value| {
        if (isCountKey(key) and value.quote == null) {
            const raw = text[value.prefix_end..][0..value.value_len];
            const is_digits = raw.len >= 1 and raw.len <= 20 and std.mem.findNone(u8, raw, "0123456789") == null;
            if (std.mem.eql(u8, raw, "null") or is_digits) return null;
        }
        return .{ .prefix_end = value.prefix_end, .value_len = value.value_len, .kind = "assignment", .quote = value.quote, .inexact = value.inexact };
    }
    return null;
}

/// One unit of the text the password and cookie rules read: a byte, or in a
/// JSON string one escape, such as `\n` or `\"`, read as the byte it stands
/// for. A `\u` escape past ASCII reads as 0x80, which no rule matches, except
/// C1 CSI (`\u009b`), which reads as its own byte, the last byte of its UTF-8
/// form, so `escapeSequenceStart` finds the escape sequence it starts.
const Unit = struct { byte: u8, len: usize };

/// The text the password and cookie rules read: the content of one JSON
/// string, whose escapes they decode, or plain text. A span they find stays
/// inside it and starts and ends on whole units, so masking a JSON document
/// leaves it valid JSON. Plain text can hold a piece of a JSON string, such
/// as a server's error in an MCP failure, so there `\n`, `\r`, and `\t` read
/// as the bytes they stand for too; every other backslash is a byte, so a
/// shell's `\"` stays a shell's escape. In the same way a JSON string reads
/// the `\\n`, `\\r`, and `\\t` of a JSON string inside it.
const Segment = struct {
    text: []const u8,
    begin: usize,
    end: usize,
    json: bool,
    /// The units that reads of a value's word may still take, set only while
    /// `coverSecrets` reads a span (`takeWork`).
    work: ?*usize = null,

    /// Takes `units` from the segment's read budget, when it has one. False
    /// when the budget cannot pay: the read stops there and its value runs
    /// to the segment's end, `inexact`, so it fails closed. Values that start
    /// inside one long word each read it again, as on a run of continued
    /// lines that each run a MySQL client with a password, so the budget keeps
    /// a span's cover linear.
    fn takeWork(self: Segment, units: usize) bool {
        const left = self.work orelse return true;
        if (left.* < units) {
            left.* = 0;
            return false;
        }
        left.* -= units;
        return true;
    }

    fn plain(text: []const u8) Segment {
        return .{ .text = text, .begin = 0, .end = text.len, .json = false };
    }

    fn unitAt(self: Segment, at: usize) Unit {
        const byte = self.text[at];
        if (byte != '\\' or at + 1 >= self.end) return .{ .byte = byte, .len = 1 };
        if (!self.json) return lineEscapeUnit(self.text[at + 1], 2) orelse .{ .byte = byte, .len = 1 };
        // A JSON string can hold the text of another JSON string, as a tool
        // result holds a command's JSON output, whose `\n` it writes `\\n`.
        if (self.text[at + 1] == '\\' and at + 2 < self.end) {
            if (lineEscapeUnit(self.text[at + 2], 3)) |unit| return unit;
        }
        return switch (self.text[at + 1]) {
            'n' => .{ .byte = '\n', .len = 2 },
            't' => .{ .byte = '\t', .len = 2 },
            'r' => .{ .byte = '\r', .len = 2 },
            'b' => .{ .byte = 0x08, .len = 2 },
            'f' => .{ .byte = 0x0c, .len = 2 },
            'u' => self.unicodeUnit(at),
            else => |escaped| .{ .byte = escaped, .len = 2 },
        };
    }

    /// The unit of a line feed, a carriage return, or a tab that a backslash
    /// and `letter` write, `len` bytes long, or null for another letter.
    fn lineEscapeUnit(letter: u8, len: usize) ?Unit {
        return switch (letter) {
            'n' => .{ .byte = '\n', .len = len },
            't' => .{ .byte = '\t', .len = len },
            'r' => .{ .byte = '\r', .len = len },
            else => null,
        };
    }

    fn unicodeUnit(self: Segment, at: usize) Unit {
        if (at + 6 > self.end) return .{ .byte = 'u', .len = 2 };
        for (self.text[at + 2 .. at + 6]) |digit| {
            if (!std.ascii.isHex(digit)) return .{ .byte = 'u', .len = 2 };
        }
        const code = std.fmt.parseInt(u16, self.text[at + 2 .. at + 6], 16) catch unreachable;
        if (code == c1_csi) return .{ .byte = c1_csi, .len = 6 };
        return .{ .byte = if (code < 0x80) @intCast(code) else 0x80, .len = 6 };
    }

    /// Where the units from `at` that spell `word` end, in any case when
    /// `fold`, which takes `word` in lower case; null when they do not.
    fn matchWord(self: Segment, at: usize, word: []const u8, fold: bool) ?usize {
        var i = at;
        for (word) |want| {
            if (i >= self.end) return null;
            const unit = self.unitAt(i);
            if ((if (fold) std.ascii.toLower(unit.byte) else unit.byte) != want) return null;
            i += unit.len;
        }
        return i;
    }

    /// The first unit at or after `at` that is not a space or a tab.
    fn skipLineSpace(self: Segment, at: usize) usize {
        var i = at;
        while (i < self.end) {
            const unit = self.unitAt(i);
            if (!isLineSpace(unit.byte)) break;
            i += unit.len;
        }
        return i;
    }

    /// The bytes that the units in `text[from..to]` stand for, in `buf`, cut
    /// at `buf.len` bytes.
    noinline fn decode(self: Segment, from: usize, to: usize, buf: []u8) []const u8 {
        var len: usize = 0;
        var i = from;
        while (i < to and len < buf.len) {
            const unit = self.unitAt(i);
            buf[len] = unit.byte;
            len += 1;
            i += unit.len;
        }
        return buf[0..len];
    }

    /// The first unit at or after `at` past a line's indent: spaces, tabs,
    /// and the rule (`│`) a code block or a quote draws before each line.
    fn indentEnd(self: Segment, at: usize) usize {
        const rule = "\xe2\x94\x82";
        var i = at;
        while (i < self.end) {
            if (std.mem.startsWith(u8, self.text[i..self.end], rule)) {
                i += rule.len;
                continue;
            }
            const unit = self.unitAt(i);
            if (!isLineSpace(unit.byte)) break;
            i += unit.len;
        }
        return i;
    }
};

/// Where the password and cookie rules try a match: a unit start `at` in
/// `seg`, the byte of the unit before it there, and where its line starts in
/// `seg`, or null when that is more than `max_field_line_bytes` back, so one
/// huge line costs time in proportion to its length, not to its square.
const RuleAt = struct {
    seg: Segment,
    at: usize,
    prev: ?u8,
    line_start: ?usize,
    /// Where the shell command of the line starts: the start of the first
    /// line that line continuations join to this one (`CommandStart`), or
    /// null when that is not known within `max_field_line_bytes`.
    command_start: ?usize = null,

    /// The string open at `at` on its line, if the line start is known.
    fn openQuote(self: RuleAt) ?OpenQuote {
        const line_start = self.line_start orelse return null;
        return openQuoteAt(self.seg, line_start, self.at);
    }
};

/// Where the shell command of the next unit starts, kept by a walk over a
/// segment's units: the start of its line, unless a line continuation, a
/// break right after an odd run of backslashes, joined that line to the one
/// before, as in `mysql -u root \` and then `-pS3cret` on the next line.
const CommandStart = struct {
    start: ?usize,
    /// Whether the units read since the last other unit are an odd run of
    /// backslashes, or such a run and a `\r`.
    odd: bool = false,
    odd_then_cr: bool = false,

    /// Notes `unit`, read just before `next`.
    fn read(self: *CommandStart, unit: Unit, next: usize) void {
        const odd = self.odd;
        const odd_then_cr = self.odd_then_cr;
        self.odd = false;
        self.odd_then_cr = false;
        switch (unit.byte) {
            '\\' => self.odd = !odd,
            '\r' => self.odd_then_cr = odd,
            '\n' => if (!odd and !odd_then_cr) {
                self.start = next;
            },
            else => {},
        }
    }

    /// The start, when it is at most `max_field_line_bytes` before `at`.
    fn near(self: CommandStart, at: usize) ?usize {
        const start = self.start orelse return null;
        return if (at - start <= max_field_line_bytes) start else null;
    }
};

/// The byte of the unit before `at` in plain `text`, as `Segment.unitAt`
/// reads it there.
fn plainPrev(text: []const u8, at: usize) ?u8 {
    if (at == 0) return null;
    if (at >= 2 and text[at - 2] == '\\') {
        switch (text[at - 1]) {
            'n' => return '\n',
            't' => return '\t',
            'r' => return '\r',
            else => {},
        }
    }
    return text[at - 1];
}

/// Where the line that holds `at` in plain `text` starts, after a line feed
/// or its escape, or null when that is more than `max_field_line_bytes` back.
fn plainLineStart(text: []const u8, at: usize) ?usize {
    const floor = at -| max_field_line_bytes;
    var i = at;
    while (i > floor and plainPrev(text, i) != '\n') i -= 1;
    if (i == 0 or plainPrev(text, i) == '\n') return i;
    return null;
}

/// The password and cookie rules, each tried only where its first byte can
/// start it, so the byte by byte scan pays one switch for most bytes.
fn matchesPasswordOrCookie(rule: RuleAt) ?SecretSpan {
    // A word never starts right after a backslash, such as the `n` of a `\n`
    // that a cut or a reader split.
    if (rule.prev == '\\') return null;
    const first = rule.seg.unitAt(rule.at).byte;
    switch (first) {
        '-' => return matchesPasswordFlag(rule) orelse matchesMysqlPassword(rule) orelse matchesCurlUser(rule),
        'c', 'C' => if (matchesCookieHeader(rule)) |span| return span,
        else => {},
    }
    if (!isAssignmentKeyChar(first)) return null;
    if (rule.prev) |prev| {
        if (isAssignmentKeyChar(prev) and !escapeSequenceEndsAt(rule.seg.text, rule.at)) return null;
    }
    if (first == 'p') {
        if (matchesNetrcPassword(rule)) |span| return span;
    }
    return matchesPasswordField(rule);
}

/// The value after `--password` or `--passwd` and a space, as in
/// `psql --password hunter2`, also on the next line after a shell line
/// continuation (`skipShellSpace`). A next word that starts with `-` is the
/// next flag, so the flag takes no value there.
fn matchesPasswordFlag(rule: RuleAt) ?SecretSpan {
    const seg = rule.seg;
    if (rule.prev) |prev| {
        if (!isWordGap(prev) and !escapeSequenceEndsAt(seg.text, rule.at)) return null;
    }
    const flag_end = seg.matchWord(rule.at, "--password", false) orelse
        seg.matchWord(rule.at, "--passwd", false) orelse return null;
    const value_start = skipShellSpace(seg, flag_end);
    if (value_start == flag_end) return null;
    if (value_start < seg.end and seg.unitAt(value_start).byte == '-') return null;
    return valueSpan(seg, value_start, rule.openQuote(), "password_flag", true);
}

/// Where the spaces and tabs at `at` end, with the shell line continuations
/// among them: a backslash right before a line break, which a shell takes
/// out, so the next word is on the next line.
noinline fn skipShellSpace(seg: Segment, at: usize) usize {
    var i = at;
    while (i < seg.end) {
        const unit = seg.unitAt(i);
        if (isLineSpace(unit.byte)) {
            i += unit.len;
            continue;
        }
        if (unit.byte != '\\' or i + unit.len >= seg.end) break;
        var next = i + unit.len;
        var after = seg.unitAt(next);
        if (after.byte == '\r' and next + after.len < seg.end) {
            next += after.len;
            after = seg.unitAt(next);
        }
        if (after.byte != '\n') break;
        i = next + after.len;
    }
    return i;
}

/// The words that start a MySQL or MariaDB client, whose `-p` takes the
/// password joined to it, as in `mysql -pS3cret`.
const mysql_client_prefixes = [_][]const u8{ "mysql", "mariadb" };

/// The password joined to `-p` on a line that runs a MySQL or MariaDB
/// client. Other programs' `-p`, such as `mkdir -p` or `ssh -p 22`, and a
/// bare `-p`, which makes the client ask for it, stay as they are.
fn matchesMysqlPassword(rule: RuleAt) ?SecretSpan {
    const seg = rule.seg;
    const prev = rule.prev orelse return null;
    if (!isLineSpace(prev)) return null;
    const value_start = seg.matchWord(rule.at, "-p", false) orelse return null;
    if (value_start >= seg.end or std.ascii.isWhitespace(seg.unitAt(value_start).byte)) return null;
    const line_start = rule.line_start orelse return null;
    var buf: [max_field_line_bytes]u8 = undefined;
    // A line that a line continuation joined to the one before it is part of
    // that line's command.
    if (!lineRunsMysqlClient(seg.decode(rule.command_start orelse line_start, rule.at, &buf))) return null;
    return valueSpan(seg, value_start, openQuoteAt(seg, line_start, rule.at), "mysql_password", true);
}

fn lineRunsMysqlClient(line: []const u8) bool {
    for (0..line.len) |at| {
        if (at > 0 and !(isWordGap(line[at - 1]) or line[at - 1] == '/')) continue;
        for (mysql_client_prefixes) |prefix| {
            if (std.mem.startsWith(u8, line[at..], prefix)) return true;
        }
    }
    return false;
}

/// The first PEM private-key boundary (`-----BEGIN ` or `-----END `) range in `text`.
pub noinline fn findPemPrivateKeyTag(text: []const u8, tag: []const u8) ?struct { start: usize, end: usize } {
    var at: usize = 0;
    while (std.mem.findPos(u8, text, at, tag)) |pos| : (at = pos + 1)
        if (pemPrivateKeyLabel(text, pos, tag)) |lbl| return .{ .start = pos, .end = pos + tag.len + lbl.len + 5 };
    return null;
}

noinline fn pemPrivateKeyLabel(text: []const u8, start: usize, tag: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, text[start..], tag)) return null;
    const from = start + tag.len;
    const close = std.mem.find(u8, text[from..@min(text.len, from +| 53)], "-----") orelse return null;
    const label = text[from .. from + close];
    for (label) |c| if (!(std.ascii.isUpper(c) or std.ascii.isDigit(c) or c == ' ' or c == '-')) return null;
    return if (std.mem.find(u8, label, "PRIVATE KEY") != null) label else null;
}

noinline fn skipPemBreak(slice: []const u8, at: usize) ?usize {
    const i = Segment.plain(slice).skipLineSpace(at);
    if (std.mem.startsWith(u8, slice[i..], "\\\\r\\\\n")) return i + 6;
    const slash: usize = @intFromBool(i + 1 < slice.len and slice[i] == '\\' and lineBreakLen(slice, i) == 0);
    const n = lineBreakLen(slice, i + slash);
    return if (n > 0) i + slash + n else null;
}

/// A PEM private key block (multi-line, escaped-newline, or truncated) up to `max_secret_lookback`.
noinline fn matchesPemPrivateKey(text: []const u8, start: usize) ?SecretSpan {
    const label = pemPrivateKeyLabel(text, start, "-----BEGIN ") orelse return null;
    const slice = text[0..@min(text.len, start +| max_secret_lookback)];
    const header_end = start + 16 + label.len;
    var i = header_end;
    var end = header_end;
    var state: enum { start, hdr, body } = if (std.mem.eql(u8, label, "PGP PRIVATE KEY BLOCK")) .hdr else .start;
    while (i < slice.len) {
        i = indentEnd(slice, skipPemBreak(slice, i) orelse break);
        if (state == .hdr) if (skipPemBreak(slice, i)) |next| {
            i = indentEnd(slice, next);
            state = .body;
        };
        if (pemPrivateKeyLabel(slice, i, "-----END ")) |close| if (std.mem.eql(u8, close, label))
            return .{ .prefix_end = start, .value_len = i + 14 + close.len - start, .kind = "pem_private_key" };
        var h = i;
        while (state != .body and h < slice.len and (std.ascii.isAlphabetic(slice[h]) or slice[h] == '-')) : (h += 1) {}
        const is_hdr = h > i and h < slice.len and slice[h] == ':';
        const body_start = i;
        while (i < slice.len) : (i += 1) {
            const c = slice[i];
            if (is_hdr and ((c < 0x20 and c != '\t') or c == 0x7f or (c == '\\' and skipPemBreak(slice, i) != null))) break;
            if (!is_hdr and !(std.ascii.isAlphanumeric(c) or c == '+' or c == '/' or c == '=')) break;
        }
        if (i == body_start) break;
        state = if (is_hdr) .hdr else .body;
        if (!is_hdr) end = i;
    }
    return if (end > header_end) .{ .prefix_end = start, .value_len = end - start, .kind = "pem_private_key" } else null;
}

/// The credential passed to `curl -u` or `--user` in the current unquoted
/// shell command segment. Non-`curl` `-u` flags, `--user-agent`, `-u -flag`,
/// and unquoted/double-quoted pure shell variable references stay intact.
noinline fn matchesCurlUser(rule: RuleAt) ?SecretSpan {
    const seg = rule.seg;
    const prev = rule.prev orelse return null;
    if (!isWordGap(prev) and !escapeSequenceEndsAt(seg.text, rule.at)) return null;
    const long = seg.matchWord(rule.at, "--user", false);
    const flag_end = long orelse seg.matchWord(rule.at, "-u", false) orelse return null;
    const after_eq = if (long != null) seg.matchWord(flag_end, "=", false) else null;
    const value_start = after_eq orelse skipShellSpace(seg, flag_end);
    if ((long != null and after_eq == null and value_start == flag_end) or value_start >= seg.end) return null;
    if (after_eq == null and value_start > flag_end and seg.unitAt(value_start).byte == '-') return null;
    const line_start = rule.line_start orelse return null;
    var buf: [max_field_line_bytes]u8 = undefined;
    if (!commandRunsCurl(seg.decode(rule.command_start orelse line_start, rule.at, &buf))) return null;
    const span = valueSpan(seg, value_start, openQuoteAt(seg, line_start, rule.at), "curl_user", true) orelse return null;
    if (span.quote == '\'' or span.value_len > buf.len) return span;
    const val = seg.decode(span.prefix_end, span.prefix_end + span.value_len, &buf);
    const c = std.mem.findScalar(u8, val, ':') orelse val.len;
    return if (isPureShellVariableReference(val[0..c]) and (c == val.len or isPureShellVariableReference(val[c + 1 ..]))) null else span;
}

fn commandRunsCurl(line: []const u8) bool {
    var quote: u8 = 0;
    var found = false;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        switch (line[i]) {
            '\\' => i += @intFromBool(quote != '\'' and i + 1 < line.len and line[i + 1] != 'c'),
            '\'', '"' => |c| quote = if (quote == c) 0 else if (quote == 0 and (c == '"' or i == 0 or !std.ascii.isAlphanumeric(line[i - 1]))) c else quote,
            ';', '|', '&', '(', '`' => found = found and quote != 0,
            'c' => found = found or (i + 4 < line.len and std.mem.startsWith(u8, line[i..], "curl") and (i == 0 or isWordGap(line[i - 1]) or line[i - 1] == '/' or line[i - 1] == '\\' or escapeSequenceEndsAt(line, i)) and (isWordGap(line[i + 4]) or line[i + 4] == '\\' or line[i + 4] == esc)),
            else => {},
        }
    }
    return found;
}

/// The value after the `password` token of a netrc entry: on a line that
/// starts with `machine` or `default` and names a `login` first, or on a line
/// of its own that holds only `password` and the value. A string that the
/// line opens before the token, as in
/// `echo 'machine h login u password p' >> ~/.netrc`, is read as the line.
fn matchesNetrcPassword(rule: RuleAt) ?SecretSpan {
    const seg = rule.seg;
    // A space, the quote that opens the string the line is in, or a terminal
    // escape sequence that styles the token comes first.
    if (rule.prev) |prev| {
        if (!std.ascii.isWhitespace(prev) and prev != '\'' and prev != '"' and !escapeSequenceEndsAt(seg.text, rule.at)) return null;
    }
    const keyword_end = seg.matchWord(rule.at, "password", false) orelse return null;
    if (keyword_end >= seg.end or !isLineSpace(seg.unitAt(keyword_end).byte)) return null;
    const line_start = rule.line_start orelse return null;
    const open = openQuoteAt(seg, line_start, rule.at);
    const span = valueSpan(seg, seg.skipLineSpace(keyword_end), open, "netrc_password", false) orelse return null;
    const indent = seg.indentEnd(if (open) |quote| quote.begin else line_start);
    if (indent > rule.at) return null;
    var buf: [max_field_line_bytes]u8 = undefined;
    const before = trimEndEscapes(seg.decode(indent, rule.at, &buf));
    if (before.len == 0) return if (fieldEndsAfter(seg, span, open)) span else null;
    const is_entry = std.mem.startsWith(u8, before, "machine ") or std.mem.startsWith(u8, before, "default ");
    return if (is_entry and std.mem.find(u8, before, " login ") != null) span else null;
}

/// A string open where a field starts: `begin` is its first unit after the
/// opening quote, `char` that quote, and `escapes` the backslashes before
/// it: none for a shell's own quote, and one or more for `\"`, the quote of a
/// string inside a string, such as a shell command inside a source file's
/// string literal.
const OpenQuote = struct { begin: usize, char: u8, escapes: usize = 0 };

/// A quote and the run of backslashes before it, which ends at `end`.
const QuoteAt = struct { char: u8, escapes: usize, end: usize };

/// The most strings inside strings that `openQuoteAt` follows.
const max_quote_depth = 8;

/// Where the run of backslash units that starts at `at` ends.
fn backslashRunEnd(seg: Segment, at: usize) usize {
    var i = at;
    while (i < seg.end) {
        const unit = seg.unitAt(i);
        if (unit.byte != '\\') break;
        i += unit.len;
    }
    return i;
}

/// The quote that ends the run of backslashes, maybe empty, that starts at
/// `at`, or null when no quote ends it.
fn quoteAt(seg: Segment, at: usize) ?QuoteAt {
    const run_end = backslashRunEnd(seg, at);
    if (run_end >= seg.end) return null;
    const unit = seg.unitAt(run_end);
    if (unit.byte != '\'' and unit.byte != '"') return null;
    var escapes: usize = 0;
    var i = at;
    while (i < run_end) : (escapes += 1) i += seg.unitAt(i).len;
    return .{ .char = unit.byte, .escapes = escapes, .end = run_end + unit.len };
}

/// Whether `quote` ends the string `open`: the same quote after as many
/// backslashes, any `'` for a shell's own `'` string, or a bare `"`, which
/// ends an escaped `"` string with the JSON or source string around it.
fn endsString(open: OpenQuote, quote: QuoteAt) bool {
    if (quote.char != open.char) return false;
    // In a shell's `'` string a backslash is a byte, so any `'` ends it.
    if (open.char == '\'' and open.escapes == 0) return true;
    return quote.escapes == open.escapes or (quote.char == '"' and quote.escapes < open.escapes);
}

/// The innermost string open at `to` on the line that starts at
/// `line_start`, with its quotes read in order from the line's start. A quote
/// opens a string where a word may start, not inside a word such as `it's`,
/// and ends the innermost string it can end (`endsString`) with every string
/// inside that one. A quote in another quote's string opens a string inside
/// it, as `'` does in `sh -c "echo 'password x'"` and `\"` does in a source
/// file's `"{\"password\":\"x\"}"`. So in `Enter the "old" password` no
/// string is open at `password`.
noinline fn openQuoteAt(seg: Segment, line_start: usize, to: usize) ?OpenQuote {
    var stack: [max_quote_depth]OpenQuote = undefined;
    var depth: usize = 0;
    var prev: ?u8 = null;
    var i = line_start;
    while (i < to) {
        const unit = seg.unitAt(i);
        if (unit.byte != '\\' and unit.byte != '\'' and unit.byte != '"') {
            prev = unit.byte;
            i += unit.len;
            continue;
        }
        const quote = quoteAt(seg, i) orelse {
            i = @min(to, backslashRunEnd(seg, i));
            prev = '\\';
            continue;
        };
        if (quote.end > to) break;
        i = quote.end;
        var layer = depth;
        while (layer > 0 and !endsString(stack[layer - 1], quote)) layer -= 1;
        if (layer > 0) {
            depth = layer - 1;
        } else if (depth < max_quote_depth and !(prev != null and std.ascii.isAlphanumeric(prev.?))) {
            stack[depth] = .{ .begin = quote.end, .char = quote.char, .escapes = quote.escapes };
            depth += 1;
        }
        prev = quote.char;
    }
    return if (depth > 0) stack[depth - 1] else null;
}

/// Whether only spaces and tabs follow `span`, after its closing quote if it
/// has one, up to the end of its field: the quote that ends `open`, the
/// line's end, or the segment's end, within `max_field_line_bytes`.
fn fieldEndsAfter(seg: Segment, span: SecretSpan, open: ?OpenQuote) bool {
    var i = span.prefix_end + span.value_len;
    if (span.quote != null) {
        if (quoteAt(seg, i)) |quote| i = quote.end;
    }
    const limit = @min(seg.end, i + max_field_line_bytes);
    while (i < limit) {
        const unit = seg.unitAt(i);
        if (unit.byte == '\n' or unit.byte == '\r') return true;
        if (open) |string| {
            if (quoteAt(seg, i)) |quote| {
                if (endsString(string, quote)) return true;
            }
        }
        if (!isLineSpace(unit.byte)) return false;
        i += unit.len;
    }
    return i >= seg.end;
}

/// The value of a `Cookie:` or `Set-Cookie:` header, in any case, as curl,
/// a header list, or a JSON object of headers writes it. Only a value that
/// starts with a `name=value` pair is a cookie: `Cookie: chocolate chip` is a
/// word, and `cookie: Object.entries(c)` is code. A cookie value may hold
/// quotes, as `access_token="x"`, so it ends only at its line's end or at the
/// quote that closes the string it is in.
fn matchesCookieHeader(rule: RuleAt) ?SecretSpan {
    const seg = rule.seg;
    if (rule.prev) |prev| {
        if (std.ascii.isAlphanumeric(prev) and !escapeSequenceEndsAt(seg.text, rule.at)) return null;
    }
    var at = seg.matchWord(rule.at, "cookie", true) orelse return null;
    const key_quote = quoteAt(seg, at);
    const json_key = key_quote != null and key_quote.?.char == '"';
    if (json_key) at = key_quote.?.end;
    if (at >= seg.end or seg.unitAt(at).byte != ':') return null;
    at = seg.skipLineSpace(at + seg.unitAt(at).len);
    var open: ?OpenQuote = null;
    var quote: ?u8 = null;
    const value_quote = quoteAt(seg, at);
    if (value_quote != null and value_quote.?.char == '"') {
        at = value_quote.?.end;
        open = .{ .begin = at, .char = '"', .escapes = value_quote.?.escapes };
        quote = '"';
    } else if (json_key) {
        // In JSON the value of a `"Cookie"` key is a string; code such as
        // `case "cookie": v = x` is not a header.
        return null;
    } else open = rule.openQuote();
    // The value runs to its line's end, so a line of headers, each found
    // inside the one before it by `coverSecrets`, would read the line again
    // for each: every unit read is paid from the read budget, and when it runs
    // out the value runs to the segment's end (`Segment.takeWork`).
    const cut_short: SecretSpan = .{ .prefix_end = at, .value_len = seg.end - at, .kind = "cookie", .quote = quote, .structured = true, .inexact = true };
    var name_end = at;
    while (name_end < seg.end) {
        if (!seg.takeWork(1)) return cut_short;
        const unit = seg.unitAt(name_end);
        if (!isTokenChar(unit.byte) and unit.byte != '%') break;
        name_end += unit.len;
    }
    if (name_end == at or name_end >= seg.end or seg.unitAt(name_end).byte != '=') return null;
    var i = name_end;
    var value_end = name_end;
    while (i < seg.end) {
        if (!seg.takeWork(1)) return cut_short;
        const unit = seg.unitAt(i);
        if (unit.byte == '\n' or unit.byte == '\r') break;
        if (unit.byte == '\\' or unit.byte == '\'' or unit.byte == '"') {
            const inner = quoteAt(seg, i);
            const run_end = if (inner) |q| q.end else backslashRunEnd(seg, i);
            // The run is paid for before the quote that closes the string
            // ends the value too: the read went through it either way.
            if (!seg.takeWork(run_end - i)) return cut_short;
            if (inner != null and open != null and endsString(open.?, inner.?)) break;
            i = run_end;
            value_end = i;
            continue;
        }
        i += unit.len;
        if (!isLineSpace(unit.byte)) value_end = i;
    }
    return .{ .prefix_end = at, .value_len = value_end - at, .kind = "cookie", .quote = quote, .structured = true, .in_string = quote == null and open != null };
}

/// The words a type annotation such as `password: str` names, which are not
/// a password.
const password_field_type_words = [_][]const u8{ "str", "string", "bool", "boolean", "int", "number", "bytes", "any", "null", "none", "true", "false" };

/// The shortest unquoted value a `password:` field masks. A shorter one,
/// such as the `z` that starts a schema in `password: z`, is code.
const min_bare_password_field_bytes = 4;

/// The value of a `password: value` field, as YAML or JSON writes it: a key
/// that holds `password`, at the start of a line or in quotes. A sentence
/// such as `Your password: must have 8 characters` has its key in the middle
/// of a line, so it stays as it is. An unquoted value is one word that ends
/// the line, or the quoted string the field starts, and is not a template
/// such as `{pw}` or `%s`, so code such as `password: []const u8,`,
/// `password: str`, or `print(f"password: {pw}")` stays as it is too.
fn matchesPasswordField(rule: RuleAt) ?SecretSpan {
    const seg = rule.seg;
    // A key's bytes are letters, digits, and `_`, never part of an escape.
    var key_end = rule.at;
    while (key_end < seg.end and isAssignmentKeyChar(seg.text[key_end])) key_end += 1;
    if (key_end >= seg.end) return null;
    const after_key = seg.text[key_end];
    if (after_key != ':' and after_key != '\\' and after_key != '"' and after_key != '\'') return null;
    if (!containsIgnoreCase(seg.text[rule.at..key_end], "password")) return null;
    const key_quote = quoteAt(seg, key_end);
    if (after_key != ':' and key_quote == null) return null;

    if (key_quote != null and rule.prev == key_quote.?.char) {
        // A JSON key's value is a string, so its quotes alone mark the field,
        // on a line of any length, such as a minified API answer, also as a
        // string inside a string, `{\"password\":\"x\"}`.
        const colon = key_quote.?.end;
        if (colon >= seg.end or seg.unitAt(colon).byte != ':') return null;
        const value_at = seg.skipLineSpace(colon + seg.unitAt(colon).len);
        if (quoteAt(seg, value_at) == null) return null;
        return valueSpan(seg, value_at, null, "password_field", false);
    }
    if (after_key != ':') return null;
    const at = key_end + seg.unitAt(key_end).len;
    const line_start = rule.line_start orelse return null;
    const open = openQuoteAt(seg, line_start, rule.at);
    const indent = seg.indentEnd(if (open) |quote| quote.begin else line_start);
    if (indent > rule.at) return null;
    var before_buf: [max_field_line_bytes]u8 = undefined;
    const before = trimEndSpaceAndEscapes(seg.decode(indent, rule.at, &before_buf));
    if (before.len != 0 and !std.mem.eql(u8, before, "-")) return null;
    if (at >= seg.end or !isLineSpace(seg.unitAt(at).byte)) return null;
    const span = valueSpan(seg, seg.skipLineSpace(at), open, "password_field", false) orelse return null;
    if (span.quote != null) return span;
    var value_buf: [16]u8 = undefined;
    const value = decodedValue(seg, span, &value_buf);
    if (value.len < min_bare_password_field_bytes) return null;
    if (std.mem.findScalar(u8, "{$%<([", value.first) != null) return null;
    if (!fieldEndsAfter(seg, span, open)) return null;
    switch (value.last) {
        ',', ';', '{', '(', '[' => return null,
        else => {},
    }
    if (value.len <= value_buf.len) {
        for (password_field_type_words) |word| {
            if (eqlIgnoreCase(value.start, word)) return null;
        }
    }
    return span;
}

/// `text` without the spaces, tabs, and terminal escape sequences at its
/// end, such as the `\x1b[1m` that styles the key after it.
fn trimEndSpaceAndEscapes(text: []const u8) []const u8 {
    var end = text.len;
    while (true) {
        while (end > 0 and (text[end - 1] == ' ' or text[end - 1] == '\t')) end -= 1;
        end = escapeSequenceStart(text, end) orelse break;
    }
    return text[0..end];
}

/// `text` without the terminal escape sequences at its end.
fn trimEndEscapes(text: []const u8) []const u8 {
    var end = text.len;
    while (escapeSequenceStart(text, end)) |start| end = start;
    return text[0..end];
}

/// What an unquoted field value stands for: its length in units, its first
/// and last bytes, and its first bytes, up to the buffer's length.
const DecodedValue = struct { len: usize, first: u8, last: u8, start: []const u8 };

fn decodedValue(seg: Segment, span: SecretSpan, buf: []u8) DecodedValue {
    const end = span.prefix_end + span.value_len;
    var value: DecodedValue = .{ .len = 0, .first = 0, .last = 0, .start = buf[0..0] };
    var i = span.prefix_end;
    while (i < end) {
        const unit = seg.unitAt(i);
        if (value.len == 0) value.first = unit.byte;
        if (value.len < buf.len) buf[value.len] = unit.byte;
        value.last = unit.byte;
        value.len += 1;
        i += unit.len;
    }
    value.start = buf[0..@min(value.len, buf.len)];
    return value;
}

/// The value that starts at `start`. A command's argument (`shell_word`) is
/// its whole shell word (`shellWordSpan`). Any other value that a quote opens
/// is the text up to the quote that closes it: the same quote after as many
/// backslashes, where inside a bare `"` a backslash escapes the unit after
/// it, as a shell reads `"abc\"def"`. Any other value is the run up to
/// whitespace or a quote, where a backslash run and the quote after it are
/// part of the word, unless `open` is itself a string inside a string, whose
/// escaped quote ends the word. A quote that ends `open` right at `start`
/// leaves the field with no value, unless a word goes on right after it,
/// which a shell joins to the field, as in `sh -c "mysql -p"S3cret`. A quoted
/// value with no closing quote, as when a cut ends the text inside it, runs
/// to the end of its line or segment. Each run of backslashes is read once,
/// so a long run costs time in proportion to its length.
noinline fn valueSpan(seg: Segment, start: usize, open: ?OpenQuote, kind: []const u8, shell_word: bool) ?SecretSpan {
    if (start >= seg.end) return null;
    if (quoteAt(seg, start)) |quote| {
        if (open) |string| {
            if (endsString(string, quote)) return wordAfterStringSpan(seg, quote.end, quote.char, kind);
        }
        // An escaped quote opens a value too, as text that holds escaped
        // JSON, such as a server's error, writes a string's quote. A
        // command's argument goes on with the word right after its closing
        // quote, which a shell joins to it.
        if (!shell_word or quote.escapes > 0) {
            const end = quotedValueEnd(seg, quote);
            if (shell_word and !end.inexact and end.end < seg.end) {
                if (quoteAt(seg, end.end)) |close| {
                    const rest = readShellWord(seg, close.end, open, null);
                    if (close.char == quote.char and rest.end > close.end) {
                        return .{ .prefix_end = quote.end, .value_len = rest.end - quote.end, .kind = kind, .quote = rest.unclosed, .structured = true, .in_string = open != null and !rest.closes_open and rest.unclosed == null, .inexact = true };
                    }
                }
            }
            if (end.end == quote.end) return null;
            return .{ .prefix_end = quote.end, .value_len = end.end - quote.end, .kind = kind, .quote = quote.char, .structured = true, .inexact = end.inexact };
        }
    }
    if (shell_word) return shellWordSpan(seg, start, readJoinedShellWord(seg, start, open), kind, open != null);
    const escaped_string = if (open) |string| string.escapes > 0 else false;
    const end = unquotedValueEnd(seg, start, escaped_string);
    if (end.end == start) return null;
    return .{ .prefix_end = start, .value_len = end.end - start, .kind = kind, .structured = true, .in_string = open != null, .inexact = end.inexact };
}

/// The value right after the quote that closed the string a field was in,
/// at `start`: the shell word that goes on there, which a shell joins to the
/// field, as `S3cret` in `sh -c "mysql -p"S3cret`; `string_quote` is that
/// string's quote (`readShellWord`'s `reopens`). Null when no word goes on
/// there, as when a space, a list's `,`, or a shell operator comes there.
fn wordAfterStringSpan(seg: Segment, start: usize, string_quote: u8, kind: []const u8) ?SecretSpan {
    if (start >= seg.end) return null;
    const first = seg.unitAt(start).byte;
    if (first == ',' or first == ']' or first == '}') return null;
    const word = readShellWord(seg, start, null, string_quote);
    if (word.end == start) return null;
    return shellWordSpan(seg, start, word, kind, false);
}

/// How a shell word ends, as `readShellWord` reads it.
const ShellWord = struct {
    end: usize,
    /// The quote of the part that the word ends inside, when no quote
    /// closes it, as when a cut ends the text there.
    unclosed: ?u8 = null,
    /// Where the closing quote of the word's last quoted part is.
    last_close: usize = 0,
    /// How many quoted parts the word holds, and whether it holds text
    /// outside them.
    quoted_parts: usize = 0,
    unquoted_text: bool = false,
    /// Whether a closing-quote search stopped at its bound, or the read
    /// budget ran out, so the end is a guess.
    inexact: bool = false,
    /// Whether the word ended at the quote that closes the string it is in.
    closes_open: bool = false,
    /// Whether the word holds a quote that goes back into the string it
    /// came out of (`readShellWord`'s `reopens`).
    reopened: bool = false,

    /// Whether the word is one quoted part with nothing joined to it.
    fn onlyQuotedPart(self: ShellWord) bool {
        return self.quoted_parts == 1 and !self.unquoted_text and self.unclosed == null;
    }

    /// Whether the word joins a quoted part and other text, as `"pre"suf`.
    fn joined(self: ShellWord) bool {
        return self.reopened or self.quoted_parts > 1 or (self.quoted_parts == 1 and self.unquoted_text);
    }

    /// The word read so far, when the read budget runs out
    /// (`Segment.takeWork`): it runs to the segment's end, `inexact`, so it
    /// fails closed.
    fn outOfWork(self: ShellWord, seg: Segment) ShellWord {
        return .{ .end = seg.end, .inexact = true, .quoted_parts = self.quoted_parts, .unquoted_text = self.unquoted_text };
    }
};

/// The shell word that starts at `start`, read as a shell reads one: up to
/// whitespace or a shell operator outside quotes, where a backslash escapes
/// the unit after it, a line break too, which a shell takes out
/// (`shellEscapeEnd`), and a part in quotes runs to its closing quote, so
/// `pre"mid"suf` and `"a"'b'` are one word each. A quote that closes `open`,
/// the string the word is in, ends it, as the last `"` of
/// `sh -c "psql --password 'x'"` does. An escaped quote is a letter of the
/// word, unless `open` is a string that escaped quotes write and the quote is
/// its own kind, which can end it. A part with no closing quote ends the word.
/// `reopens` is the quote of the string the word came out of, as the `'`
/// before `S3cret` in `bash -c 'psql --passwd '\''S3cret'\'' -h db'`: such a
/// quote only goes back into that string, where the command's own word goes
/// on to whitespace, so it is stepped over.
fn readShellWord(seg: Segment, start: usize, open: ?OpenQuote, reopens: ?u8) ShellWord {
    const escaped_string = if (open) |string| string.escapes > 0 else false;
    var word: ShellWord = .{ .end = start };
    var i = start;
    while (i < seg.end) {
        if (!seg.takeWork(1)) return word.outOfWork(seg);
        const unit = seg.unitAt(i);
        if (unit.byte == '\\' or unit.byte == '\'' or unit.byte == '"') {
            if (quoteAt(seg, i)) |quote| {
                // The run of backslashes before the quote is read whatever
                // the quote turns out to do.
                if (!seg.takeWork(quote.end - i)) return word.outOfWork(seg);
                if (open) |string| {
                    if (endsString(string, quote)) {
                        word.closes_open = true;
                        break;
                    }
                }
                if (quote.escapes > 0) {
                    if (escaped_string and quote.char == open.?.char) break;
                    word.unquoted_text = true;
                    i = quote.end;
                    continue;
                }
                if (reopens == quote.char) {
                    word.reopened = true;
                    i = quote.end;
                    continue;
                }
                word.quoted_parts += 1;
                const part_end = quotedValueEnd(seg, quote);
                if (!seg.takeWork(part_end.end - quote.end)) return word.outOfWork(seg);
                // The closing quote can come after backslashes, as inside
                // single quotes, where a backslash is a letter.
                const close = if (part_end.inexact or part_end.end >= seg.end) null else quoteAt(seg, part_end.end);
                if (close == null or close.?.char != quote.char) {
                    word.end = part_end.end;
                    word.unclosed = quote.char;
                    word.inexact = part_end.inexact;
                    return word;
                }
                word.last_close = part_end.end;
                i = close.?.end;
                continue;
            }
            word.unquoted_text = true;
            const escape_end = shellEscapeEnd(seg, i);
            if (!seg.takeWork(escape_end - i)) return word.outOfWork(seg);
            i = escape_end;
            continue;
        }
        if (std.ascii.isWhitespace(unit.byte) or isShellOperator(unit.byte)) break;
        word.unquoted_text = true;
        i += unit.len;
    }
    word.end = i;
    return word;
}

/// `readShellWord` from `start` in `open`, and when the word ends at the
/// quote that closes `open`, on through the word that goes on right after
/// that quote, which a shell joins to it, as `S3cret` in `'-pab'S3cret`.
fn readJoinedShellWord(seg: Segment, start: usize, open: ?OpenQuote) ShellWord {
    const word = readShellWord(seg, start, open, null);
    const string = open orelse return word;
    if (!word.closes_open or word.end >= seg.end) return word;
    const close = quoteAt(seg, word.end) orelse return word;
    const after = readShellWord(seg, close.end, null, string.char);
    if (after.end == close.end) return word;
    return .{
        .end = after.end,
        .unclosed = after.unclosed,
        .last_close = after.last_close,
        .quoted_parts = word.quoted_parts + after.quoted_parts,
        .unquoted_text = true,
        .inexact = word.inexact or after.inexact,
        .reopened = true,
    };
}

/// The span of a command's argument `word`, which starts at `start`. A word
/// that a quote opens is masked from after that quote, and a word that is one
/// closed quoted part up to its closing quote, as `'[redacted]'` shows. The
/// span keeps a quote only when the word ends inside that quote's part, so
/// the next line can still be its rest (`secretEndsLine`). A joined value
/// holds the quote between its parts, so a wrap can leave a piece that
/// matches no edge of it (`inexact`).
fn shellWordSpan(seg: Segment, start: usize, word: ShellWord, kind: []const u8, in_open: bool) ?SecretSpan {
    if (word.end <= start) return null;
    var prefix_end = start;
    var end = word.end;
    var quote = word.unclosed;
    if (seg.unitAt(start).byte == '\'' or seg.unitAt(start).byte == '"') {
        prefix_end = start + seg.unitAt(start).len;
        if (word.onlyQuotedPart()) {
            end = word.last_close;
            quote = seg.unitAt(start).byte;
        }
    }
    if (end <= prefix_end) return null;
    return .{
        .prefix_end = prefix_end,
        .value_len = end - prefix_end,
        .kind = kind,
        .quote = quote,
        .structured = true,
        .in_string = in_open and !word.closes_open and quote == null,
        .inexact = word.inexact or word.joined(),
    };
}

/// Where the unquoted value that starts at `start` ends, as `valueSpan` reads
/// one that is not a command's argument.
fn unquotedValueEnd(seg: Segment, start: usize, escaped_string: bool) ValueEnd {
    var i = start;
    while (i < seg.end) {
        if (!seg.takeWork(1)) return .{ .end = seg.end, .inexact = true };
        const unit = seg.unitAt(i);
        if (unit.byte == '\\') {
            const quote = quoteAt(seg, i);
            const run_end = if (quote) |q| q.end else backslashRunEnd(seg, i);
            if (!seg.takeWork(run_end - i)) return .{ .end = seg.end, .inexact = true };
            if (quote != null and escaped_string) break;
            i = run_end;
            continue;
        }
        if (std.ascii.isWhitespace(unit.byte) or unit.byte == '\'' or unit.byte == '"') break;
        i += unit.len;
    }
    return .{ .end = i };
}

/// Whether `byte` is a shell operator, which ends an unquoted word, as the
/// `;` in `mysql -p; echo` does.
fn isShellOperator(byte: u8) bool {
    return std.mem.findScalar(u8, ";&|<>()", byte) != null;
}

/// Where the run of backslashes at `at` in an unquoted shell word ends, with
/// the unit that an odd run escapes, as the `&` of `abc\&def` or the space
/// of `a\ b`, which stays in the word. An even run is escaped backslashes,
/// so the unit after it is read as usual.
fn shellEscapeEnd(seg: Segment, at: usize) usize {
    var i = at;
    var odd = false;
    while (i < seg.end) {
        const unit = seg.unitAt(i);
        if (unit.byte != '\\') break;
        odd = !odd;
        i += unit.len;
    }
    if (!odd or i >= seg.end) return i;
    const escaped = seg.unitAt(i);
    // An escaped line break is a line continuation: the word goes on after it.
    if (escaped.byte == '\r' and i + escaped.len < seg.end and seg.unitAt(i + escaped.len).byte == '\n') {
        return i + escaped.len + seg.unitAt(i + escaped.len).len;
    }
    return i + escaped.len;
}

/// Where a value that `quote` opens ends: before the quote that closes it
/// (`endsString`), also on a later line, since a shell's quote can span
/// lines, as in a password with a line break in it. A closing quote is looked
/// for at most `max_field_line_bytes` past the opening quote, and as far past
/// the first line break, so text full of unclosed quotes costs linear time,
/// also when a span's cover reads a value inside a value. With none there,
/// it ends at its first line break, or at the segment's end when that comes
/// within the bound or the value has no line break, as when a cut ends the
/// text inside the value. A backslash run and the quote after it that does
/// not close it are part of the value. The end is `inexact` when the search
/// stopped at its bound before the segment's end.
fn quotedValueEnd(seg: Segment, quote: QuoteAt) ValueEnd {
    const string: OpenQuote = .{ .begin = quote.end, .char = quote.char, .escapes = quote.escapes };
    // Every read stops at `view.end`.
    var view = seg;
    view.end = @min(seg.end, quote.end + max_field_line_bytes);
    var first_break: ?usize = null;
    var i = quote.end;
    while (i < view.end) {
        const unit = view.unitAt(i);
        if ((unit.byte == '\n' or unit.byte == '\r') and first_break == null) {
            first_break = i;
            view.end = @min(seg.end, @max(view.end, i + max_field_line_bytes));
        }
        if (unit.byte == '\\' or unit.byte == '\'' or unit.byte == '"') {
            if (quoteAt(view, i)) |inner| {
                if (endsString(string, inner)) return .{ .end = i };
                i = inner.end;
            } else i = backslashRunEnd(view, i);
            continue;
        }
        i += unit.len;
    }
    // With no closing quote, the value runs to the segment's end when that
    // comes within the bound, as in text that a cut ends inside the value.
    if (view.end == seg.end) return .{ .end = seg.end };
    return .{ .end = first_break orelse seg.end, .inexact = true };
}

/// Where a value or word ends, and whether a closing-quote search in it
/// stopped at its bound, so that the end is a guess (`quotedValueEnd`).
const ValueEnd = struct { end: usize, inexact: bool = false };

/// In a JSON document, the value of an object member whose key names a
/// password, as `"db_password": "x"` does, or a cookie, as
/// `"Cookie": "sid=x"` does: the whole string, escapes and all, so a value
/// such as `"abc\"def"` is masked whole.
fn memberValueSpan(key: Segment, value: Segment) ?SecretSpan {
    if (value.end == value.begin) return null;
    var buf: [256]u8 = undefined;
    const name = key.decode(key.begin, key.end, &buf);
    const whole: SecretSpan = .{ .prefix_end = value.begin, .value_len = value.end - value.begin, .kind = "password_field", .quote = '"', .structured = true };
    if (isPasswordKey(name)) return whole;
    if (!eqlIgnoreCase(name, "cookie") and !eqlIgnoreCase(name, "set-cookie")) return null;
    var name_end = value.begin;
    while (name_end < value.end) {
        const unit = value.unitAt(name_end);
        if (!isTokenChar(unit.byte) and unit.byte != '%') break;
        name_end += unit.len;
    }
    if (name_end == value.begin or name_end >= value.end or value.unitAt(name_end).byte != '=') return null;
    var cookie = whole;
    cookie.kind = "cookie";
    return cookie;
}

fn isPasswordKey(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |byte| {
        if (!isAssignmentKeyChar(byte)) return false;
    }
    return containsIgnoreCase(name, "password");
}

/// Whether `at` in `text` is inside a word of key bytes, where no password
/// or cookie rule starts: right after a letter, digit, or `_` that is not the
/// letter of an escape such as `\n` or the end of a terminal escape sequence
/// (`insideKeyWord`). It lets the scan skip the rules at most bytes.
fn insideWord(text: []const u8, at: usize) bool {
    if (!insideKeyWord(text, at)) return false;
    return at < 2 or text[at - 2] != '\\';
}

/// Where the JSON string whose content starts at `begin` in `text` ends: at
/// its closing quote, or at the end of `text` when a cut ends it first.
fn jsonStringEnd(text: []const u8, begin: usize) usize {
    var i = begin;
    while (i < text.len) {
        switch (text[i]) {
            '"' => return i,
            '\\' => i += 2,
            else => i += 1,
        }
    }
    return text.len;
}

/// Reads a text left to right for the password and cookie rules. A text
/// that starts with `{` or `[` is read as a JSON document, or a run of them,
/// and the rules read inside each string, so no span leaves one. A text that
/// stops reading as JSON, at a byte JSON does not allow outside a string, is
/// read as plain text (`SecretSpans.nextBefore`). Other text is plain text.
const SegmentReader = struct {
    text: []const u8,
    json: bool,
    /// The reader has read `text[0..pos]`.
    pos: usize = 0,
    /// The segment the rules read: in plain text all of it, in JSON the
    /// current string, while `in_string`.
    seg: Segment,
    in_string: bool = false,
    /// The next unit in `seg`, and the units before it.
    unit: UnitContext = .startOf(0),
    /// The bytes of a JSON number or literal still to read.
    skip_to: usize = 0,
    /// The last JSON string read, when nothing but space has come after it.
    last_string: ?Segment = null,
    /// The key that a `:` after it makes the next string's member name.
    colon_key: ?Segment = null,
    /// The current string's member name, when it is a member's value.
    member_key: ?Segment = null,

    fn init(text: []const u8) SegmentReader {
        var first: usize = 0;
        while (first < text.len and std.ascii.isWhitespace(text[first])) first += 1;
        const json = first < text.len and (text[first] == '{' or text[first] == '[');
        return .{ .text = text, .json = json, .seg = .plain(text) };
    }

    /// A reader of `text` as plain text, standing at `at`.
    fn plainAt(text: []const u8, at: usize) SegmentReader {
        return .{ .text = text, .json = false, .pos = at, .seg = .plain(text), .unit = .plainAt(text, at) };
    }

    /// Reads up to `target`. Returns false when the text stops reading as
    /// JSON before it.
    fn advanceTo(self: *SegmentReader, target: usize) bool {
        while (self.pos < target) {
            if (!self.step()) return false;
        }
        return true;
    }

    fn step(self: *SegmentReader) bool {
        const at = self.pos;
        self.pos += 1;
        if (!self.json or self.in_string) {
            if (self.in_string and at == self.seg.end) {
                self.in_string = false;
                self.last_string = self.seg;
                return true;
            }
            if (at == self.unit.at) self.unit.read(self.seg);
            return true;
        }
        if (at < self.skip_to) return true;
        const byte = self.text[at];
        if (std.ascii.isWhitespace(byte)) return true;
        const last_string = self.last_string;
        self.last_string = null;
        switch (byte) {
            '"' => {
                self.seg = .{ .text = self.text, .begin = at + 1, .end = jsonStringEnd(self.text, at + 1), .json = true };
                self.in_string = true;
                self.unit = .startOf(at + 1);
                self.member_key = self.colon_key;
                self.colon_key = null;
            },
            ':' => self.colon_key = last_string,
            '{', '}', '[', ']', ',' => self.colon_key = null,
            else => {
                self.colon_key = null;
                self.skip_to = jsonLiteralEnd(self.text, at) orelse return false;
            },
        }
        return true;
    }

    /// The span of a member's value whose key names a password or a cookie,
    /// when the reader stands at the start of that value's content.
    fn memberValue(self: *const SegmentReader) ?SecretSpan {
        if (!self.json or !self.in_string or self.pos != self.seg.begin) return null;
        return memberValueSpan(self.member_key orelse return null, self.seg);
    }

    /// `span`, found at the reader's position, cut to the whole units of the
    /// JSON string it starts in, so no span leaves its string or splits an
    /// escape such as `\"`, and a masked JSON document stays valid JSON; null
    /// when no whole unit of its value is in that string, or when it starts
    /// outside every string. In plain text, `span`. It reads the units from
    /// the reader's position to the span's end, which the scan then skips.
    fn inJsonString(self: *const SegmentReader, span: SecretSpan) ?SecretSpan {
        if (!self.json) return span;
        const seg = self.seg;
        if (!self.in_string or self.pos >= seg.end or span.prefix_end >= seg.end) return null;
        var start = self.unit.at;
        while (start < span.prefix_end) start += seg.unitAt(start).len;
        const wanted_end = @min(span.prefix_end + span.value_len, seg.end);
        var end = start;
        while (end < wanted_end) {
            const next = end + seg.unitAt(end).len;
            if (next > wanted_end) break;
            end = next;
        }
        if (end <= start) return null;
        var kept = span;
        kept.prefix_end = start;
        kept.value_len = end - start;
        return kept;
    }

    /// Where the rules may try a match at the reader's position: a unit
    /// start in a segment, or null.
    fn ruleAt(self: *const SegmentReader) ?RuleAt {
        const unit = self.context() orelse return null;
        if (self.pos != unit.at or self.pos >= self.seg.end) return null;
        return unit.ruleAt(self.seg);
    }

    /// The next unit in the segment the reader is in, and the units before
    /// it, or null outside every segment, between a JSON document's strings.
    fn context(self: *const SegmentReader) ?UnitContext {
        if (self.json and !self.in_string) return null;
        return self.unit;
    }
};

/// A unit start `at` in a segment, and what the password and cookie rules
/// read about the units before it (`RuleAt`): the byte of the unit right
/// before it, where its line starts, and where its shell command starts. A
/// walk over the segment's units keeps it with `read`.
const UnitContext = struct {
    at: usize,
    prev: ?u8,
    line_start: ?usize,
    command: CommandStart,

    /// The context at `begin`, the start of a segment.
    fn startOf(begin: usize) UnitContext {
        return .{ .at = begin, .prev = null, .line_start = begin, .command = .{ .start = begin } };
    }

    /// The context at `at` in plain `text`.
    fn plainAt(text: []const u8, at: usize) UnitContext {
        const line_start = plainLineStart(text, at);
        return .{ .at = at, .prev = plainPrev(text, at), .line_start = line_start, .command = .{ .start = line_start } };
    }

    /// Steps over the unit at `at` in `seg`.
    fn read(self: *UnitContext, seg: Segment) void {
        const unit = seg.unitAt(self.at);
        self.at += unit.len;
        self.prev = unit.byte;
        if (unit.byte == '\n') self.line_start = self.at;
        self.command.read(unit, self.at);
    }

    /// Where the rules try a match at `at` in `seg`. A line start more than
    /// `max_field_line_bytes` back is not known.
    fn ruleAt(self: UnitContext, seg: Segment) RuleAt {
        const line_start = if (self.line_start) |start| (if (self.at - start <= max_field_line_bytes) start else null) else null;
        return .{ .seg = seg, .at = self.at, .prev = self.prev, .line_start = line_start, .command_start = self.command.near(self.at) };
    }

    /// Whether a word can start at `at`: at the segment's start, after a
    /// byte that can come before a command word (`isWordGap`), right after
    /// a terminal escape sequence, as after the `\x1b[1m` of a styled word,
    /// or after the `Set-` of a `Set-Cookie` header, whose `Cookie` the
    /// cookie rule reads.
    fn startsWord(self: UnitContext, seg: Segment) bool {
        const prev = self.prev orelse return true;
        return isWordGap(prev) or escapeSequenceEndsAt(seg.text, self.at) or afterSetPrefix(seg, self.at);
    }

    /// Whether `Set-`, in any case, ends right before `at` in `seg` and
    /// starts a word there.
    fn afterSetPrefix(seg: Segment, at: usize) bool {
        const prefix = "set-";
        if (at < seg.begin + prefix.len) return false;
        const start = at - prefix.len;
        if (!std.ascii.eqlIgnoreCase(seg.text[start..at], prefix)) return false;
        return start == seg.begin or isWordGap(seg.text[start - 1]);
    }
};

/// Where the JSON number or literal (`true`, `false`, `null`) that starts at
/// `at` in `text` ends, or null when none starts there.
fn jsonLiteralEnd(text: []const u8, at: usize) ?usize {
    if (text[at] == '-' or std.ascii.isDigit(text[at])) {
        var end = at + 1;
        while (end < text.len and (std.ascii.isDigit(text[end]) or std.mem.findScalar(u8, ".eE+-", text[end]) != null)) end += 1;
        return end;
    }
    for ([_][]const u8{ "true", "false", "null" }) |literal| {
        if (!std.mem.startsWith(u8, text[at..], literal)) continue;
        const end = at + literal.len;
        if (end < text.len and std.ascii.isAlphanumeric(text[end])) return null;
        return end;
    }
    return null;
}

fn isLineSpace(c: u8) bool {
    return c == ' ' or c == '\t';
}

/// Whether `c` can come right before a command word or flag.
fn isWordGap(c: u8) bool {
    return std.ascii.isWhitespace(c) or c == '\'' or c == '"' or c == '(' or c == ';' or c == '&' or c == '|' or c == '`';
}

/// The most bytes of a line that the rules which read a whole line, such as
/// the netrc and `password:` rules, read on each side of a match. A longer
/// line gets no match from them, so one huge line with many matches costs
/// time in proportion to its length, not to its square.
const max_field_line_bytes = 1024;

const AssignmentValueSpan = struct {
    prefix_end: usize,
    value_len: usize,
    /// The quote that ends the value: its own opening quote, or the `"` of
    /// a `"KEY=value"` assignment; null when whitespace ends it.
    quote: ?u8 = null,
    /// Whether the value's edges may not be the secret's own
    /// (`SecretSpan.inexact`): it runs on from a word that ends in `=` into
    /// the quoted part after it, as in `KEY=x="y z"`, so it holds the quote
    /// between them, or the search for its escaped closing quote stopped at
    /// its bound (`quotedValueEnd`).
    inexact: bool = false,
};

fn secretAssignmentValueSpan(
    text: []const u8,
    assignment_start: usize,
    value_start: usize,
) ?AssignmentValueSpan {
    const value = assignmentValueSpan(text, assignment_start, value_start) orelse return null;
    if (isPureSymbolicAssignment(text, assignment_start, value_start, value)) return null;
    return value;
}

fn isPureSymbolicAssignment(
    text: []const u8,
    assignment_start: usize,
    value_start: usize,
    value: AssignmentValueSpan,
) bool {
    if (text[value_start] == '\'') return false;
    if (!isPureShellVariableReference(
        text[value.prefix_end .. value.prefix_end + value.value_len],
    )) return false;
    const value_end = value.prefix_end + value.value_len;
    // A JSON string writes `KEY="$VAR"` as `KEY=\"$VAR\"`: the same escaped
    // quote closes the reference, and a word boundary, a JSON escape such as
    // `\n`, or the bare `"` that ends the string comes next.
    if (escapedQuoteAt(text, value_start)) |open| {
        if (open.char != '"') return false;
        const close = escapedQuoteAt(text, value_end) orelse return false;
        if (close.char != '"' or close.escapes != open.escapes) return false;
        const next = close.end;
        return next == text.len or text[next] == '"' or isShellWordBoundary(text, next) or (next + 1 < text.len and afterEscape(text, next + 2));
    }
    const outer_double_quoted = assignment_start > 0 and
        text[assignment_start - 1] == '"';
    if (text[value_start] != '"' and !outer_double_quoted) {
        return value_end == text.len or isShellWordBoundary(text, value_end);
    }

    const closing_quote = value_end;
    if (closing_quote >= text.len or text[closing_quote] != '"') return false;
    const next = closing_quote + 1;
    return next == text.len or isShellWordBoundary(text, next);
}

fn isShellWordBoundary(text: []const u8, index: usize) bool {
    return switch (text[index]) {
        ' ', '\t', '\n', ';', '&', '|', ')' => true,
        '<', '>' => index + 1 == text.len or text[index + 1] != '(',
        else => false,
    };
}

noinline fn isPureShellVariableReference(value: []const u8) bool {
    if (value.len < 2 or value[0] != '$') return false;
    if (value[1] == '{') {
        if (value.len < 4 or value[value.len - 1] != '}') return false;
        return isShellVariableName(value[2 .. value.len - 1]);
    }
    return isShellVariableName(value[1..]);
}

fn isShellVariableName(value: []const u8) bool {
    if (value.len == 0 or !(std.ascii.isAlphabetic(value[0]) or value[0] == '_')) {
        return false;
    }
    for (value[1..]) |byte| {
        if (!(std.ascii.isAlphanumeric(byte) or byte == '_')) return false;
    }
    return true;
}

fn assignmentValueSpan(
    text: []const u8,
    assignment_start: usize,
    value_start: usize,
) ?AssignmentValueSpan {
    if (value_start >= text.len) return null;

    const open_quote: ?QuoteAt = if (text[value_start] == '"' or text[value_start] == '\'') .{ .char = text[value_start], .escapes = 0, .end = value_start + 1 } else escapedQuoteAt(text, value_start) orelse if (assignment_start >= 1 and text[assignment_start - 1] == '"') .{ .char = '"', .escapes = assignment_start - 1 - std.mem.trimEnd(u8, text[0 .. assignment_start - 1], "\\").len, .end = value_start } else null;
    if (open_quote) |quote| {
        var i = quote.end;
        if (quote.escapes == 0) while (i < text.len and text[i] != '\n' and text[i] != '\r' and (text[i] != quote.char or (quote.char == '"' and escapesQuote(text, quote.end, i)))) : (i += 1) {};
        const end: ValueEnd = if (quote.escapes == 0 and (i == text.len or text[i] == quote.char)) .{ .end = i } else quotedValueEnd(.plain(text), quote);
        if (end.end == quote.end) return null;
        return .{ .prefix_end = quote.end, .value_len = end.end - quote.end, .quote = quote.char, .inexact = end.inexact };
    }

    const end = unquotedRunEnd(text, value_start);
    if (end == value_start) return null;
    // A value that ends in `=` right before a quote, as in
    // `OPENAI_API_KEY=x="y z"`, or its escape, as in `x=\"y z\"`, holds an
    // assignment whose value is that quoted part, so it runs on to that
    // part's end. `coverSecrets` then finds a field inside the quoted part
    // whose own value holds the quote.
    if (runsOnAt(text, value_start, end)) |part_start| {
        if (assignmentValueSpan(text, part_start - 1, part_start)) |inner| {
            return .{ .prefix_end = value_start, .value_len = inner.prefix_end + inner.value_len - value_start, .quote = inner.quote, .inexact = true };
        }
    }
    return .{ .prefix_end = value_start, .value_len = end - value_start };
}

/// Where the unquoted value that starts at `start` in `text` ends, as
/// `assignmentValueSpan` reads one: at whitespace, a line break, or a quote.
fn unquotedRunEnd(text: []const u8, start: usize) usize {
    const is_unreadable = std.mem.startsWith(u8, text[start..], url_reader.unreadable_text);
    var end = if (is_unreadable) start + url_reader.unreadable_text.len else start;
    while (end < text.len and !std.ascii.isWhitespace(text[end]) and text[end] != '"' and text[end] != '\'') end += 1;
    return end;
}

/// Where the quoted part that an unquoted value in `text[start..end]` runs
/// on into starts, with its escape (`quotePartStart`), when that value ends
/// in `=` right before a quote at `end`; null otherwise.
fn runsOnAt(text: []const u8, start: usize, end: usize) ?usize {
    if (end >= text.len or (text[end] != '"' and text[end] != '\'')) return null;
    const part_start = quotePartStart(text, start, end);
    return if (part_start > start and text[part_start - 1] == '=') part_start else null;
}

/// The quote at the end of an odd run of backslashes that starts at `at` in
/// `text`, as the `\"` of a JSON string, or null. An even run is escaped
/// backslashes, so the quote after it is a bare one.
fn escapedQuoteAt(text: []const u8, at: usize) ?QuoteAt {
    if (at >= text.len or text[at] != '\\') return null;
    const quote = quoteAt(.plain(text), at) orelse return null;
    return if (quote.escapes % 2 == 1) quote else null;
}

/// Where the quote at `quote_at` in `text[start..]` starts with its escape:
/// at the odd run of backslashes right before it, or at the quote itself.
fn quotePartStart(text: []const u8, start: usize, quote_at: usize) usize {
    var at = quote_at;
    while (at > start and text[at - 1] == '\\') at -= 1;
    return if ((quote_at - at) % 2 == 1) at else quote_at;
}

/// Where a value in `text[start..end]` that a `"` at `end` closes really
/// ends. In a JSON string a shell `"` is the escape `\"`, and its backslash
/// belongs to the escape, not to the value: masking it would leave a bare
/// `"` that ends the JSON string. A backslash belongs to that escape when
/// the run of backslashes before the `"` is odd; an even run is the
/// value's own escaped backslashes.
fn beforeQuoteEscape(text: []const u8, start: usize, end: usize) usize {
    if (end >= text.len or text[end] != '"') return end;
    var at = end;
    while (at > start and text[at - 1] == '\\') at -= 1;
    return if ((end - at) % 2 == 1) end - 1 else end;
}

/// Whether `key`, the name before an `=`, names a secret value: the one key
/// rule that `maskSecrets` and `url_reader` share (RULES A4). Compared in any
/// case: the key is one of `secret_key_names`, or holds one of
/// `secret_key_parts`.
pub fn isSecretKey(key: []const u8) bool {
    for (secret_key_names) |name| {
        if (eqlIgnoreCase(key, name)) return true;
    }
    for (secret_key_parts) |part| {
        if (containsIgnoreCase(key, part)) return !secretKeyClearedByBenignWords(key);
    }
    return false;
}

const secret_key_names = [_][]const u8{ "passwd", "database_url" };
const secret_key_parts = [_][]const u8{ "password", "api_key", "apikey", "secret", "token", "private_key", "access_key" };

/// Whether a key under the key rule names a count, whose number holds no
/// secret: it ends in `tokens`, such as `max_tokens`, or names a count after
/// a separator or in camel case, such as `token_count`, `token-count`, or
/// `tokenCount`. `account` does not, so the number under `account_pin` hides.
pub fn isCountKey(key: []const u8) bool {
    if (std.ascii.endsWithIgnoreCase(key, "tokens")) return true;
    if (key.len > "Count".len and std.mem.endsWith(u8, key, "Count")) return true;
    return std.ascii.endsWithIgnoreCase(key, "_count") or std.ascii.endsWithIgnoreCase(key, "-count");
}

test "isCountKey names counts, not words that end in count" {
    for ([_][]const u8{ "max_tokens", "token_count", "token-count", "tokenCount", "INPUT_TOKEN_COUNT" }) |key| try std.testing.expect(isCountKey(key));
    for ([_][]const u8{ "account", "account_pin", "token", "secretcount", "Count" }) |key| try std.testing.expect(!isCountKey(key));
}

pub const max_benign_key_bytes = 256;

/// Whether `word` matches `secret_key_words` before benign-word clearing.
pub noinline fn hasRawSecretKeyPart(word: []const u8) bool {
    for (secret_key_words) |part| if (containsIgnoreCase(word, part)) return true;
    return false;
}

/// Whether `word` holds a name or a part of the one key rule (`isSecretKey`),
/// also written with `-` or with no separator in place of `_`, such as
/// `x-api-key` or `privateKey`. Compared in any case. `fx ask --json` cuts
/// free text before the first line that holds such a word.
pub noinline fn hasSecretKeyPart(word: []const u8) bool {
    var i: usize = 0;
    while (i < word.len) : (i += 1) {
        const start = i;
        while (i < word.len and isTokenChar(word[i])) i += 1;
        if (hasRawSecretKeyPart(word[start..i]) and !secretKeyClearedByBenignWords(word[start..i])) return true;
    }
    return false;
}

noinline fn secretKeyClearedByBenignWords(text: []const u8) bool {
    if (text.len > max_benign_key_bytes) return false;
    var buf: [max_benign_key_bytes]u8 = undefined;
    var len: usize, var i: usize = .{ 0, 0 };
    while (i < text.len) : (len += 1) {
        const skip = secretKeyBenignLenAt(text[i..]);
        buf[len] = if (skip > 0) 0 else text[i];
        i += @max(skip, 1);
    }
    const rest = buf[0..len];
    if (len == text.len or hasRawSecretKeyPart(rest)) return false;
    var it = std.mem.splitScalar(u8, "creds|auth|pass|cred|key|sig|pwd|otp|pin|tok", '|');
    while (it.next()) |w| if (w.len <= len) for (0..len - w.len + 1) |at| {
        if (eqlIgnoreCase(rest[at..][0..w.len], w) and isAlphaWordEdge(rest, at, true) and
            isAlphaWordEdge(rest, at + w.len, false)) return false;
    };
    return true;
}

noinline fn secretKeyBenignLenAt(tail: []const u8) usize {
    if (tail.len <= 6) return 0;
    const is_tok = eqlIgnoreCase(tail[0..6], "tokeni") and ((tail[6] | 0x20) == 'z' or (tail[6] | 0x20) == 's');
    if (!is_tok and !eqlIgnoreCase(tail[0..6], "secret")) return 0;
    const stem: usize = if (is_tok) 7 else 6;
    const list = if (is_tok) "ations|ation|able|ers|ing|er|ed|es|e" else "ariats|arial|ariat|aries|ions|ary|ion|ory";
    var it = std.mem.splitScalar(u8, list, '|');
    next: while (it.next()) |suf| {
        const end = stem + suf.len;
        if (end > tail.len or !eqlIgnoreCase(tail[stem..end], suf) or !isAlphaWordEdge(tail, end, false)) continue;
        const upper = std.ascii.isUpper(tail[1]);
        for (tail[0..end], 0..) |ch, j| if (std.ascii.isUpper(ch) != upper and (j > 0 or upper)) continue :next;
        return end;
    }
    return 0;
}

noinline fn isAlphaWordEdge(s: []const u8, i: usize, left: bool) bool {
    if (i == if (left) @as(usize, 0) else s.len) return true;
    const a, const b = .{ s[i - 1], s[i] };
    return !std.ascii.isAlphabetic(if (left) a else b) or (std.ascii.isLower(a) and std.ascii.isUpper(b)) or
        (left and std.ascii.isUpper(a) and std.ascii.isUpper(b) and i + 1 < s.len and std.ascii.isLower(s[i + 1]));
}

/// Whether `text` ends with a name or a part of the key rule, as
/// `hasRawSecretKeyPart` reads them; a scan that feeds a word one byte at a
/// time asks this after each byte.
pub noinline fn endsWithSecretKeyPart(text: []const u8) bool {
    if (text.len == 0 or !secret_key_word_last_bytes[std.ascii.toLower(text[text.len - 1])]) return false;
    for (secret_key_words) |part| if (std.ascii.endsWithIgnoreCase(text, part)) return true;
    return false;
}

/// The bytes, in lower case, that end a name or part of the key rule, so a
/// byte-at-a-time scan compares only after one of them.
const secret_key_word_last_bytes: [256]bool = blk: {
    var last_bytes: [256]bool = @splat(false);
    for (secret_key_words) |word| last_bytes[std.ascii.toLower(word[word.len - 1])] = true;
    break :blk last_bytes;
};

/// The longest name or part, with its separators, of the key rule.
pub const secret_key_word_max_bytes: usize = blk: {
    var longest: usize = 0;
    for (secret_key_words) |word| longest = @max(longest, word.len);
    break :blk longest;
};

/// Each name and part of the key rule, also with `-` and with no separator
/// in place of `_`, each spelling once, so a scan compares each only once.
const secret_key_words: []const []const u8 = blk: {
    var words: []const []const u8 = &.{};
    for (secret_key_names ++ secret_key_parts) |name| {
        for ([_][]const u8{ name, replaceUnderscores(name, "-"), replaceUnderscores(name, "") }) |spelling| {
            if (!containsWord(words, spelling)) words = words ++ &[_][]const u8{spelling};
        }
    }
    break :blk words;
};

fn containsWord(comptime words: []const []const u8, comptime word: []const u8) bool {
    for (words) |known| {
        if (std.mem.eql(u8, known, word)) return true;
    }
    return false;
}

fn replaceUnderscores(comptime name: []const u8, comptime separator: []const u8) []const u8 {
    comptime var out: []const u8 = "";
    inline for (name) |byte| out = out ++ if (byte == '_') separator else &[_]u8{byte};
    return out;
}

test "the key rule's words hold each spelling once" {
    for (secret_key_words, 0..) |word, index| {
        for (secret_key_words[index + 1 ..]) |other| try std.testing.expect(!std.mem.eql(u8, word, other));
    }
}

test "endsWithSecretKeyPart finds a name or part of the key rule only at the end, in any case" {
    const ending = [_][]const u8{ "api_key", "x-API-KEY", "my_Token", "PRIVATEKEY", "db_passwd", "DatabaseUrl", "Access-Key", "client_SECRET" };
    for (ending) |text| try std.testing.expect(endsWithSecretKeyPart(text));
    const not_ending = [_][]const u8{ "", "y", "Y", "api_keys", "token_", "secretx", "api_ke", "passwd1", "key" };
    for (not_ending) |text| try std.testing.expect(!endsWithSecretKeyPart(text));
    // Every word of the key rule, in upper case, ends a text, so the
    // last-byte filter lets each through.
    inline for (secret_key_words) |word| {
        const upper = comptime blk: {
            var buf: [word.len]u8 = undefined;
            _ = std.ascii.upperString(&buf, word);
            break :blk buf;
        };
        try std.testing.expect(endsWithSecretKeyPart("x" ++ upper));
        try std.testing.expect(endsWithSecretKeyPart(word));
    }
}

test "hasSecretKeyPart finds the key rule's names and parts with any separator and in any case" {
    const secret = [_][]const u8{ "client_secret", "API_TOKEN", "x-api-key", "privateKey", "Access-Key", "db_passwd", "DATABASE_URL", "databaseUrl", "max_tokens" };
    for (secret) |word| try std.testing.expect(hasSecretKeyPart(word));
    const plain = [_][]const u8{ "name", "owner", "region", "api", "key", "private", "pass" };
    for (plain) |word| try std.testing.expect(!hasSecretKeyPart(word));
}

test "benign_secret_words: benign words stay visible and real secrets stay hidden" {
    const hidden = [_][]const u8{
        "api_token",
        "accessToken",
        "GITHUB_TOKEN2",
        "token",
        "apitoken",
        "authtoken",
        "mytoken",
        "bottoken",
        "dbpassword",
        "clientsecret",
        "secretkey",
        "apikey",
        "userpassword",
        "PGPASSWORD",
        "SECRET_KEY",
        "tokensecret",
        "tokenizer_token",
        "tokenizer_secret",
        "tokenizer_api_key",
        "detokenizer_auth_token",
        "secretary_password",
        "secretary_token",
        "tokenizertoken",
        "tokenizersecret",
        "tokentokenizer",
        "secrettokenizer",
        "tokenIzer",
        "secretAry",
        "secretArn",
        "SECRETARN",
        "secretEnv",
        "SECRETENV",
        "secretEd25519",
        "SECRETED25519",
        "SECRETE",
        "SECRETES",
        "secretEndsLine",
        "tokenIssuer",
        "TOKENISSUER",
        "TOKENIZERCONFIG",
        "passwordless",
        "passwordless_otp",
        "passwordless_code",
        "totoken",
        "atoken",
        "tokenx",
        "tiktoken_tokenizer",
        "tokenizer_passwd",
        "tokenizer_database_url",
        "tokenizer_key",
        "my_tokenizer_key",
        "x-tokenizer-key",
        "tokenizerKey",
        "auth_tokenizer",
        "tokenizer_auth",
        "tokenizer_sig",
        "tokenizer_pass",
        "tokenizer_pwd",
        "tokenizer_cred",
        "secretary_key",
        "secretary_auth",
        "tok_tokenizer_en",
        "TOKENizer",
        "SECRETary",
        "SECRETion",
        "TOKENIzer",
        "SECRETAry",
        "tOKENIZER",
        "TOkenizer",
        "tokenizer_OAuth",
        "OAuthTokenizer",
        "tokenizerSSHKey",
        "tokenizerTLSKey",
        "tokenizerAWSKey",
        "tokenizerJWTAuth",
        "tokenizerDBPass",
    };
    for (hidden) |word| {
        std.testing.expect(isSecretKey(word)) catch |err| {
            std.debug.print("expected isSecretKey({s}) == true\n", .{word});
            return err;
        };
        std.testing.expect(hasSecretKeyPart(word)) catch |err| {
            std.debug.print("expected hasSecretKeyPart({s}) == true\n", .{word});
            return err;
        };
    }

    for ([_][]const u8{ "x-api-key", "privateKey" }) |word| {
        std.testing.expect(hasSecretKeyPart(word)) catch |err| {
            std.debug.print("expected hasSecretKeyPart({s}) == true\n", .{word});
            return err;
        };
    }

    const counts = [_][]const u8{
        "max_tokens",
        "token_count",
        "token-count",
        "tokenCount",
        "INPUT_TOKEN_COUNT",
        "input_tokens",
        "output_tokens",
        "maxOutputTokens",
    };
    for (counts) |word| {
        try std.testing.expect(isSecretKey(word));
        try std.testing.expect(hasSecretKeyPart(word));
        try std.testing.expect(isCountKey(word));
    }

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const masked_keys = [_][]const u8{
        "api_token",
        "apitoken",
        "authtoken",
        "tokenizer_token",
        "tokenizer_key",
        "dbpassword",
        "clientsecret",
    };
    for (masked_keys) |key| {
        const input = try alloc.print("{s}=foo", .{key});
        const expected = try alloc.print("{s}=[redacted]", .{key});
        const actual = try maskSecrets(alloc, input);
        try std.testing.expectEqualStrings(expected, actual);
    }

    const benign = [_][]const u8{
        "detokenizer",
        "detokenizer.py",
        "tokenizer",
        "tokenizer.json",
        "tokenizer_config",
        "tokenize",
        "tokenization",
        "tokenizing",
        "tokenized",
        "tokenizes",
        "tokenizable",
        "tokenizers",
        "retokenize",
        "untokenized",
        "pretokenize",
        "subtokenizer",
        "bpe_tokenizer",
        "fast_tokenizer",
        "TOKENIZERS_PARALLELISM",
        "TOKENIZER",
        "Tokenizer",
        "DeTokenizer",
        "Detokenizer",
        "DETOKENIZER",
        "deTokenizer",
        "TokenizerConfig",
        "tokenizer2",
        "tokeniser",
        "detokeniser",
        "tokenisation",
        "secretary",
        "secretaries",
        "secretarial",
        "secretariat",
        "secretariats",
        "undersecretary",
        "SECRETARY_NAME",
        "secretion",
        "secretions",
        "secretory",
        "tokenize_argv",
        "tokenizeAny",
        "tokenizeScalar",
    };
    for (benign) |word| {
        std.testing.expect(!isSecretKey(word)) catch |err| {
            std.debug.print("expected isSecretKey({s}) == false\n", .{word});
            return err;
        };
        std.testing.expect(!hasSecretKeyPart(word)) catch |err| {
            std.debug.print("expected hasSecretKeyPart({s}) == false\n", .{word});
            return err;
        };
    }

    try std.testing.expectEqualStrings("detokenizer_path=foo", try maskSecrets(alloc, "detokenizer_path=foo"));
}

test "benign_secret_words: differential fuzz never exposes a secret hidden by the old rule" {
    const OldRule = struct {
        const names = [_][]const u8{ "passwd", "database_url" };
        const parts = [_][]const u8{ "password", "api_key", "apikey", "secret", "token", "private_key", "access_key" };
        const words = [_][]const u8{
            "passwd",
            "database_url",
            "database-url",
            "databaseurl",
            "password",
            "api_key",
            "api-key",
            "apikey",
            "secret",
            "token",
            "private_key",
            "private-key",
            "privatekey",
            "access_key",
            "access-key",
            "accesskey",
        };

        fn oldIsSecretKey(key: []const u8) bool {
            for (names) |name| {
                if (eqlIgnoreCase(key, name)) return true;
            }
            for (parts) |part| {
                if (containsIgnoreCase(key, part)) return true;
            }
            return false;
        }

        fn oldHasSecretKeyPart(word: []const u8) bool {
            inline for (words) |part| {
                if (containsIgnoreCase(word, part)) return true;
            }
            return false;
        }

        fn randomizeCase(rng: std.Random, buf: []u8) void {
            for (buf) |*ch| {
                if (std.ascii.isAlphabetic(ch.*)) {
                    ch.* = if (rng.boolean()) std.ascii.toUpper(ch.*) else std.ascii.toLower(ch.*);
                }
            }
        }
    };

    const secret_keys = [_][]const u8{
        "token",          "api_token",      "access_token",   "refresh_token",
        "id_token",       "auth_token",     "session_token",  "bearer_token",
        "csrf_token",     "oauth_token",    "github_token",   "npm_token",
        "bot_token",      "apitoken",       "authtoken",      "accesstoken",
        "refreshtoken",   "bottoken",       "mytoken",        "secret",
        "client_secret",  "api_secret",     "app_secret",     "jwt_secret",
        "cookie_secret",  "webhook_secret", "signing_secret", "shared_secret",
        "session_secret", "clientsecret",   "secretkey",      "api_key",
        "apikey",         "x-api-key",      "private_key",    "privateKey",
        "access_key",     "access_key_id",  "password",       "db_password",
        "user_password",  "dbpassword",     "pgpassword",     "passwd",
        "database_url",
    };
    const prefixes = [_][]const u8{ "", "my", "app", "svc", "prod", "dev", "db", "aws", "gh", "x", "user", "client", "auth", "edge", "v2" };
    const suffixes = [_][]const u8{ "", "1", "2", "id", "val", "raw", "hex", "hash", "v1", "v2", "data", "str", "out", "cfg", "key", "url", "prod", "new", "old" };
    const seps = [_][]const u8{ "", "_", "-", "." };
    const adjacent = [_][]const u8{ "detokenizer", "tokenizer", "secretary" };

    var prng = std.Random.DefaultPrng.init(0x2026_6019);
    const rng = prng.random();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    var buf: [256]u8 = undefined;
    var assign_buf: [256]u8 = undefined;

    for (0..5_000) |iter| {
        _ = arena.reset(.retain_capacity);
        const alloc = arena.allocator();
        const key = secret_keys[rng.uintLessThan(usize, secret_keys.len)];
        const prefix = prefixes[rng.uintLessThan(usize, prefixes.len)];
        const suffix = suffixes[rng.uintLessThan(usize, suffixes.len)];
        const psep = if (prefix.len > 0) seps[rng.uintLessThan(usize, seps.len)] else "";
        const ssep = if (suffix.len > 0) seps[rng.uintLessThan(usize, seps.len)] else "";
        const adj_mode = rng.uintLessThan(u8, 3);
        const adj = adjacent[rng.uintLessThan(usize, adjacent.len)];
        const asep = seps[rng.uintLessThan(usize, seps.len)];

        const slice = switch (adj_mode) {
            0 => try std.mem.print(&buf, "{s}{s}{s}{s}{s}", .{ prefix, psep, key, ssep, suffix }),
            1 => try std.mem.print(&buf, "{s}{s}{s}{s}{s}{s}{s}", .{ adj, asep, prefix, psep, key, ssep, suffix }),
            else => try std.mem.print(&buf, "{s}{s}{s}{s}{s}{s}{s}", .{ prefix, psep, key, ssep, suffix, asep, adj }),
        };
        OldRule.randomizeCase(rng, slice);

        if (OldRule.oldHasSecretKeyPart(slice)) {
            std.testing.expect(hasSecretKeyPart(slice)) catch |err| {
                std.debug.print("fuzz iter={d} exposed hasSecretKeyPart({s})\n", .{ iter, slice });
                return err;
            };
        }
        if (OldRule.oldIsSecretKey(slice)) {
            std.testing.expect(isSecretKey(slice)) catch |err| {
                std.debug.print("fuzz iter={d} exposed isSecretKey({s})\n", .{ iter, slice });
                return err;
            };
        }

        for (slice, 0..) |ch, idx| {
            assign_buf[idx] = if (isAssignmentKeyChar(ch)) ch else '_';
        }
        const assign_key = assign_buf[0..slice.len];
        if (OldRule.oldIsSecretKey(assign_key)) {
            const line = try alloc.print("{s}=tok_test_D", .{assign_key});
            const masked = try maskSecrets(alloc, line);
            std.testing.expect(std.mem.find(u8, masked, "tok_test_D") == null) catch |err| {
                std.debug.print("fuzz iter={d} maskSecrets leaked for {s}: {s}\n", .{ iter, assign_key, masked });
                return err;
            };
        }
    }

    const benign_roots = [_][]const u8{
        "detokenizer",
        "tokenizer",
        "tokenization",
        "secretary",
        "secretariat",
        "secretion",
        "secretory",
    };
    const benign_prefixes = [_][]const u8{ "", "bpe_", "fast_", "my_", "app_", "default_", "custom_", "v2_", "core-" };
    const benign_suffixes = [_][]const u8{ "", "_config", "_path", "_name", "_dir", "_file", "_mode", "_state", "_list", "_map", "_model", "-config", "-path", ".py", ".json", ".txt", ".ts", "2", "Config", "Path", "Name", "File", "Mode" };

    for (0..1_000) |iter| {
        const root = benign_roots[rng.uintLessThan(usize, benign_roots.len)];
        const prefix = benign_prefixes[rng.uintLessThan(usize, benign_prefixes.len)];
        const suffix = benign_suffixes[rng.uintLessThan(usize, benign_suffixes.len)];
        const upper_ok = suffix.len == 0 or !std.ascii.isAlphabetic(suffix[0]);
        const case_mode = rng.uintLessThan(u8, if (upper_ok) 4 else 3);

        var root_buf: [32]u8 = undefined;
        @memcpy(root_buf[0..root.len], root);
        const root_slice = root_buf[0..root.len];
        switch (case_mode) {
            0 => {},
            1 => root_slice[0] = std.ascii.toUpper(root_slice[0]),
            2 => if (std.mem.eql(u8, root, "detokenizer")) {
                root_slice[2] = 'T';
            },
            else => _ = std.ascii.upperString(root_slice, root_slice),
        }

        const slice = try std.mem.print(&buf, "{s}{s}{s}", .{ prefix, root_slice, suffix });
        if (case_mode == 3) _ = std.ascii.upperString(slice, slice);

        std.testing.expect(!hasSecretKeyPart(slice)) catch |err| {
            std.debug.print("benign fuzz iter={d} unexpected hasSecretKeyPart({s})\n", .{ iter, slice });
            return err;
        };
        std.testing.expect(!isSecretKey(slice)) catch |err| {
            std.debug.print("benign fuzz iter={d} unexpected isSecretKey({s})\n", .{ iter, slice });
            return err;
        };
    }
}

fn isAssignmentKeyChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn isTokenChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.';
}

/// Whether a key or token can start at `start`: it starts the text, or the
/// character before it is not a token byte, as a byte or spelled out
/// (`spelledCharEndingAt`), or a terminal escape sequence ends there, as
/// `\x1b[1m` does before a styled key, though its last byte is a letter.
fn startsToken(text: []const u8, start: usize) bool {
    if (start == 0 or !isTokenChar(text[start - 1])) return true;
    if (spelledCharEndingAt(text, start)) |spelled| {
        if (spelled.char > 0x7f or !isTokenChar(@intCast(spelled.char))) return true;
    }
    return escapeSequenceEndsAt(text, start);
}

/// Whether a terminal escape sequence ends right before `end`
/// (`escapeSequenceStart`).
inline fn escapeSequenceEndsAt(text: []const u8, end: usize) bool {
    return escapeSequenceStart(text, end) != null;
}

/// Where the terminal escape sequence that ends right before `end` starts,
/// or null when none ends there (ECMA-48): `ESC`, intermediate bytes (0x20
/// to 0x2f), and a final byte (0x30 to 0x7e), such as `ESC 7`, `ESC ( B`,
/// or `ESC ( 0`; or a control sequence, `ESC [` or C1 CSI, then parameter
/// and intermediate bytes (0x20 to 0x3f), then a final byte (0x40 to 0x7e).
/// `ESC` then a parameter byte is a whole sequence, so in `ESC 7 X` the `X`
/// is text. Each walk back covers only the bytes its kind allows before a
/// final byte, and a final byte is not one of them, so no two starts' walks
/// cover the same byte: the checks of a text's starts stay linear. `ESC`
/// and C1 CSI may also be spelled out (`controlStart`).
fn escapeSequenceStart(text: []const u8, end: usize) ?usize {
    if (end < 2) return null;
    const final = text[end - 1];
    if (final < 0x30 or final > 0x7e) return null;
    if (!before_escape_final[text[end - 2]]) return null;
    var at = end - 1;
    while (at > 0 and text[at - 1] >= 0x20 and text[at - 1] <= 0x2f) at -= 1;
    if (controlStart(text, at, esc)) |start| return start;
    if (final < 0x40) return null;
    at = end - 1;
    while (at > 0 and text[at - 1] >= 0x20 and text[at - 1] <= 0x3f) at -= 1;
    if (at == 0) return null;
    if (controlStart(text, at, c1_csi)) |start| return start;
    if (text[at - 1] == '[') return controlStart(text, at - 1, esc);
    return null;
}

/// The bytes that can stand right before an escape sequence's final byte:
/// an intermediate or parameter byte (0x20 to 0x3f), `ESC`, C1 CSI, the `[`
/// of `ESC [`, and the last byte of a spelled `ESC` or C1 CSI, a `b`, a `B`,
/// or a `}` (`spelledCharEndingAt`). Masking asks `escapeSequenceStart` at
/// most bytes inside a word, whose letters are almost none of these, so one
/// lookup ends most asks.
const before_escape_final: [256]bool = blk: {
    var table: [256]bool = @splat(false);
    for (0x20..0x40) |byte| table[byte] = true;
    for ([_]u8{ esc, c1_csi, '[', 'b', 'B', '}' }) |byte| table[byte] = true;
    break :blk table;
};

const esc: u8 = 0x1b;
/// C1 CSI. Its byte is also the last byte of its UTF-8 form.
const c1_csi: u8 = 0x9b;

/// Where the control character `control` that ends right before `end`
/// starts: its byte, or its spelling (`spelledCharEndingAt`). The byte of C1
/// CSI counts only at the start, after ASCII, or as the last byte of its
/// UTF-8 form `C2 9B`: after any other byte it ends a UTF-8 character, such
/// as `ś` (`C5 9B`), not a control (RFC 3629).
fn controlStart(text: []const u8, end: usize, control: u8) ?usize {
    if (end == 0) return null;
    if (text[end - 1] == control) {
        if (control != c1_csi or end == 1 or text[end - 2] < 0x80) return end - 1;
        return if (text[end - 2] == 0xc2) end - 2 else null;
    }
    // Each spelling of `ESC` (0x1b) or C1 CSI (0x9b) ends in the hex digit
    // `b` or in `}`, so one byte rules out most ends.
    if (std.ascii.toLower(text[end - 1]) != 'b' and text[end - 1] != '}') return null;
    const spelled = spelledCharEndingAt(text, end) orelse return null;
    return if (spelled.char == control) end - spelled.len else null;
}

/// A character spelled out in text: the character, and how many bytes spell it.
const SpelledChar = struct { char: u21, len: usize };

/// The character that a spelling which ends right before `end` stands for,
/// and the spelling's length, or null. A JSON string, such as a provider's error body that a
/// StopFailure hook gets, spells one as `\n`, `\t`, `\r`, `\f`, `\b`, or
/// `\uXXXX` (RFC 8259 section 7), and fx's terminal-safe text as `\xHH` or
/// `\u{H...}` (`encodeTerminalSafe`); `u` and `x` match in any case. An
/// escaped backslash before the spelling is not ruled out: the reading errs
/// toward masking, and terminal-safe text leaves a backslash unescaped, so
/// counting them could not tell the two apart. It reads at most
/// `max_braced_hex_digits` and 4 bytes back, so the checks of a text's
/// starts stay linear.
fn spelledCharEndingAt(text: []const u8, end: usize) ?SpelledChar {
    if (end >= 2 and text[end - 2] == '\\') {
        const char: ?u21 = switch (text[end - 1]) {
            'n' => '\n',
            't' => '\t',
            'r' => '\r',
            'f' => 0x0c,
            'b' => 0x08,
            else => null,
        };
        if (char) |found| return .{ .char = found, .len = 2 };
    }
    if (end >= 4 and text[end - 4] == '\\' and std.ascii.toLower(text[end - 3]) == 'x') {
        if (parseHexChar(text[end - 2 .. end])) |char| return .{ .char = char, .len = 4 };
    }
    if (end >= 6 and text[end - 6] == '\\' and std.ascii.toLower(text[end - 5]) == 'u') {
        if (parseHexChar(text[end - 4 .. end])) |char| return .{ .char = char, .len = 6 };
    }
    if (end >= 5 and text[end - 1] == '}') {
        var digits_start = end - 1;
        while (digits_start > 0 and end - 1 - digits_start < max_braced_hex_digits and std.ascii.isHex(text[digits_start - 1])) digits_start -= 1;
        if (digits_start >= 3 and text[digits_start - 1] == '{' and std.ascii.toLower(text[digits_start - 2]) == 'u' and text[digits_start - 3] == '\\') {
            const char = parseHexChar(text[digits_start .. end - 1]) orelse return null;
            return .{ .char = char, .len = end - (digits_start - 3) };
        }
    }
    return null;
}

/// The most hex digits a braced spelling holds, as `terminalSafeEscapeLen` reads one.
const max_braced_hex_digits = 8;

/// The character that `digits` stand for, or null when one is not a hex
/// digit or the number is no character.
fn parseHexChar(digits: []const u8) ?u21 {
    if (digits.len == 0) return null;
    for (digits) |digit| if (!std.ascii.isHex(digit)) return null;
    return std.fmt.parseInt(u21, digits, 16) catch null;
}

fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (std.ascii.toLower(ca) != std.ascii.toLower(cb)) return false;
    }
    return true;
}

test "containsIgnoreCase handles empty needles and oversized needles" {
    try std.testing.expect(containsIgnoreCase("Haystack", ""));
    try std.testing.expect(!containsIgnoreCase("short", "longer needle"));
    try std.testing.expect(containsIgnoreCase("Local Coding Assistant", "coding"));
}

test "isModelSafeText rejects nul bytes and invalid utf-8" {
    try std.testing.expect(isModelSafeText("hello"));
    try std.testing.expect(!isModelSafeText("hello\x00world"));
    try std.testing.expect(!isModelSafeText("\xff"));
}

test "incompleteUtf8Tail counts the bytes of a sequence the buffer cut short" {
    const cases = [_]struct { bytes: []const u8, tail: usize }{
        .{ .bytes = "", .tail = 0 },
        .{ .bytes = "plain", .tail = 0 },
        .{ .bytes = "a\xd0", .tail = 1 },
        .{ .bytes = "a\xd0\xaf", .tail = 0 },
        .{ .bytes = "a\xe2", .tail = 1 },
        .{ .bytes = "a\xe2\x82", .tail = 2 },
        .{ .bytes = "a\xe2\x82\xac", .tail = 0 },
        .{ .bytes = "a\xf0", .tail = 1 },
        .{ .bytes = "a\xf0\x9f", .tail = 2 },
        .{ .bytes = "a\xf0\x9f\x98", .tail = 3 },
        .{ .bytes = "a\xf0\x9f\x98\x80", .tail = 0 },
        // A byte that never starts a sequence is not a tail, and neither is a
        // buffer that ends in continuation bytes alone.
        .{ .bytes = "a\xff", .tail = 0 },
        .{ .bytes = "a\xf8\x80", .tail = 0 },
        .{ .bytes = "\x9f", .tail = 0 },
        .{ .bytes = "\x9f\x9f\x9f", .tail = 0 },
        .{ .bytes = "a\xf0\x9f\x9f\x9f", .tail = 0 },
        // The lead of an earlier sequence is out of reach of the last three.
        .{ .bytes = "\xf0\x9f\x98\x80\xd0", .tail = 1 },
    };
    for (cases) |case| try std.testing.expectEqual(case.tail, incompleteUtf8Tail(case.bytes));
}

test "incompleteUtf8Tail agrees with every cut of every character width" {
    const characters = [_][]const u8{ "\xd0\xaf", "\xe2\x82\xac", "\xf0\x9f\x98\x80" };
    for (characters) |character| {
        for (1..character.len + 1) |cut| {
            var buffer: [1 + 4]u8 = undefined;
            buffer[0] = 'a';
            @memcpy(buffer[1..][0..cut], character[0..cut]);
            const expected = if (cut == character.len) 0 else cut;
            try std.testing.expectEqual(expected, incompleteUtf8Tail(buffer[0 .. 1 + cut]));
        }
    }
}

test "sanitizeModelText returns replacement text for unsafe input" {
    const alloc = std.testing.allocator;

    const safe = try sanitizeModelText(alloc, "plain text");
    try std.testing.expectEqualStrings("plain text", safe);

    const unsafe = try sanitizeModelText(alloc, "bad\xff");
    defer alloc.free(unsafe);
    try std.testing.expectEqualStrings("binary or non-utf8 tool output omitted (4 bytes)", unsafe);
}

test "maskSecrets masks env-style secrets" {
    const alloc = std.testing.allocator;
    const input = "AI_GATEWAY_API_KEY=abcdefghijklmnop end";

    const masked = try maskSecrets(alloc, input);
    defer if (masked.ptr != input.ptr) alloc.free(masked);

    try std.testing.expectEqualStrings("AI_GATEWAY_API_KEY=[redacted] end", masked);
}

test "maskSecrets masks quoted sensitive assignments" {
    const alloc = std.testing.allocator;
    const input =
        "API_KEY=\"double-secret\"\n" ++
        "PASSWORD='single-secret'\n" ++
        "ACCESS_TOKEN=\"access-secret\"";

    const masked = try maskSecrets(alloc, input);
    defer if (masked.ptr != input.ptr) alloc.free(masked);

    try std.testing.expectEqualStrings(
        "API_KEY=\"[redacted]\"\n" ++
            "PASSWORD='[redacted]'\n" ++
            "ACCESS_TOKEN=\"[redacted]\"",
        masked,
    );
    try std.testing.expect(std.mem.find(u8, masked, "double-secret") == null);
    try std.testing.expect(std.mem.find(u8, masked, "single-secret") == null);
    try std.testing.expect(std.mem.find(u8, masked, "access-secret") == null);
}

test "maskSecrets preserves pure symbolic sensitive assignments" {
    const alloc = std.testing.allocator;
    const input =
        "AI_GATEWAY_API_KEY=\"$key\"\n" ++
        "sandbox -e \"AI_GATEWAY_API_KEY=$key\" \"$@\"\n" ++
        "GITHUB_TOKEN=$token\n" ++
        "DATABASE_URL=\"${database_url}\"\n" ++
        "TOKEN=\"$token\"; run-next\n" ++
        "PASSWORD=\"$password\"\tcheck-next\n" ++
        "ACCESS_TOKEN=\"$token\">token.out\n" ++
        "SECRET_KEY=\"$key\")";

    const masked = try maskSecrets(alloc, input);
    defer if (masked.ptr != input.ptr) alloc.free(masked);

    try std.testing.expectEqualStrings(input, masked);
}

test "maskSecrets masks compound or literal sensitive assignments" {
    const alloc = std.testing.allocator;
    const input =
        "AI_GATEWAY_API_KEY=\"literal-value\"\n" ++
        "sandbox -e \"AI_GATEWAY_API_KEY=literal-value\"\n" ++
        "sandbox -e \"AI_GATEWAY_API_KEY=$key literal-suffix\"\n" ++
        "sandbox -e \"GITHUB_TOKEN=$token;literal-suffix\"\n" ++
        "sandbox -e \"ACCESS_TOKEN=$token>token.out\"\n" ++
        "sandbox -e \"SECRET_KEY=$key$tail\"\n" ++
        "sandbox -e \"GITHUB_TOKEN=$token-suffix\"\n" ++
        "sandbox -e \"API_KEY=$(load-key)\"\n" ++
        "GITHUB_TOKEN=\"$token-suffix\"\n" ++
        "DATABASE_URL=\"${database_url:-fallback}\"\n" ++
        "API_KEY=\"$(load-key)\"\n" ++
        "VERCEL_OIDC_TOKEN=\"$token\"literal-suffix\n" ++
        "OPENAI_API_KEY=$key\"literal-suffix\"\n" ++
        "PASSWORD=\"$password\"\x0bliteral-suffix\n" ++
        "ACCESS_TOKEN=\"$token\"\x0cliteral-suffix\n" ++
        "SECRET=\"$secret\"\rliteral-suffix\n" ++
        "AI_GATEWAY_API_KEY=\"$key\"(literal-suffix)\n" ++
        "GITHUB_TOKEN=\"$token\"<(literal-suffix)\n" ++
        "ACCESS_TOKEN=\"$token\">(literal-suffix)\n" ++
        "SECRET_KEY=\"$key";

    const masked = try maskSecrets(alloc, input);
    defer if (masked.ptr != input.ptr) alloc.free(masked);

    try std.testing.expectEqualStrings(
        "AI_GATEWAY_API_KEY=\"[redacted]\"\n" ++
            "sandbox -e \"AI_GATEWAY_API_KEY=[redacted]\"\n" ++
            "sandbox -e \"AI_GATEWAY_API_KEY=[redacted]\"\n" ++
            "sandbox -e \"GITHUB_TOKEN=[redacted]\"\n" ++
            "sandbox -e \"ACCESS_TOKEN=[redacted]\"\n" ++
            "sandbox -e \"SECRET_KEY=[redacted]\"\n" ++
            "sandbox -e \"GITHUB_TOKEN=[redacted]\"\n" ++
            "sandbox -e \"API_KEY=[redacted]\"\n" ++
            "GITHUB_TOKEN=\"[redacted]\"\n" ++
            "DATABASE_URL=\"[redacted]\"\n" ++
            "API_KEY=\"[redacted]\"\n" ++
            "VERCEL_OIDC_TOKEN=\"[redacted]\"literal-suffix\n" ++
            "OPENAI_API_KEY=[redacted]\"literal-suffix\"\n" ++
            "PASSWORD=\"[redacted]\"\x0bliteral-suffix\n" ++
            "ACCESS_TOKEN=\"[redacted]\"\x0cliteral-suffix\n" ++
            "SECRET=\"[redacted]\"\rliteral-suffix\n" ++
            "AI_GATEWAY_API_KEY=\"[redacted]\"(literal-suffix)\n" ++
            "GITHUB_TOKEN=\"[redacted]\"<(literal-suffix)\n" ++
            "ACCESS_TOKEN=\"[redacted]\">(literal-suffix)\n" ++
            "SECRET_KEY=\"[redacted]",
        masked,
    );
}

test "maskSecrets preserves non-sensitive quoted assignments" {
    const alloc = std.testing.allocator;
    const input = "PROJECT_NAME=\"secret-service\"\nGREETING='hello world'";

    const masked = try maskSecrets(alloc, input);
    defer if (masked.ptr != input.ptr) alloc.free(masked);

    try std.testing.expectEqualStrings(input, masked);
}

test "maskSecrets masks inline tokens" {
    const alloc = std.testing.allocator;
    const input = "token sk-abcdefghijklmnop now";

    const masked = try maskSecrets(alloc, input);
    defer if (masked.ptr != input.ptr) alloc.free(masked);

    try std.testing.expectEqualStrings("token [redacted] now", masked);
}

/// Fake tokens in the shapes of the Vercel and Google credentials fx holds.
const vercel_and_google_tokens = [_][]const u8{
    "vck_" ++ repeat("Fk0", 17) ++ "a",
    "vca_" ++ repeat("Fk1", 8),
    "AIza" ++ "SyD-fake0fake1fake2fake3fake4fake56",
    "ya29." ++ "a0AfB_fakeAccessToken0123456789abcdefghijklmnop",
    "1//0" ++ "gFakeRefreshToken0123456789-abcdefghijklmnopqrstuvwxyz",
};

test "maskSecrets masks every Vercel and Google token shape standing alone" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var into_buf: [256]u8 = undefined;
    for (vercel_and_google_tokens) |token| {
        const input = try arena.print("error echoing {s} in body", .{token});
        try std.testing.expectEqualStrings("error echoing [redacted] in body", try maskSecrets(arena, input));
        try std.testing.expectEqualStrings("error echoing [redacted] in body", maskSecretsIntoScanWithGaps(&into_buf, input, null).masked);
        try std.testing.expect(hasSecretToken(token));
        const quoted = try arena.print("{{\"refresh_token\":\"{s}\"}}", .{token});
        try std.testing.expectEqualStrings("{\"refresh_token\":\"[redacted]\"}", try maskSecrets(arena, quoted));
    }
}

test "maskSecrets keeps text that only starts like a Vercel or Google token" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const kept = [_][]const u8{
        // Python floor division by a long name: no refresh token starts `1//` and a letter.
        "chunk = total * 1//number_of_workers_in_the_pool_today",
        "x = 1//0",
        "the vck_ prefix",
        "vck_short",
        "an AIza key",
        "ya29.short",
        "id_vck_" ++ repeat("a", 30),
        "my1//0" ++ repeat("a", 40),
    };
    for (kept) |text| {
        try std.testing.expectEqualStrings(text, try maskSecrets(arena_state.allocator(), text));
        try std.testing.expect(!hasSecretToken(text));
    }
}

test "maskSecrets masks each Vercel and Google token shape from its whole-token floor, and keeps one byte less" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Floor = struct { prefix: []const u8, floor: usize };
    const floors = [_]Floor{
        .{ .prefix = "vck_", .floor = 16 },
        .{ .prefix = "vca_", .floor = 16 },
        .{ .prefix = "AIza", .floor = 16 },
        .{ .prefix = "xai-", .floor = 16 },
        .{ .prefix = "ya29.", .floor = 16 },
        .{ .prefix = "1//0", .floor = 30 },
    };
    // A random body, as a key has: capitals and digits.
    const body = "AbCdEf1234567890GhIjKl5678MnOp";
    for (floors) |shape| {
        for ([_]usize{ shape.floor, shape.floor + 1 }) |len| {
            const token = try std.mem.concat(arena, u8, &.{ shape.prefix, body[0 .. len - shape.prefix.len] });
            const text = try arena.print("rejected {s} now", .{token});
            try std.testing.expectEqualStrings("rejected [redacted] now", try maskSecrets(arena, text));
            try std.testing.expect(hasSecretToken(token));
        }
        const short = try std.mem.concat(arena, u8, &.{ shape.prefix, body[0 .. shape.floor - 1 - shape.prefix.len] });
        const text = try arena.print("rejected {s} now", .{short});
        try std.testing.expectEqualStrings(text, try maskSecrets(arena, text));
    }
    for ([_][]const u8{ "ya29.AbCdEf123456", "ya29.AbCdEf1234567" }) |token| {
        const text = try arena.print("token {s} expired", .{token});
        try std.testing.expectEqualStrings("token [redacted] expired", try maskSecrets(arena, text));
    }
    // A host name's labels are shorter than a token's body, and hold no capital.
    for ([_][]const u8{ "ya29.internal-cluster.example.com.local", "ya29.ab1.cd2.ef3.gh4.ij5" }) |text| {
        try std.testing.expectEqualStrings(text, try maskSecrets(arena, text));
    }
}

test "maskSecrets masks a whole key of every shape that more token bytes follow" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const keys = [_][]const u8{
        "vck_" ++ repeat("Fk0", 18) ++ "ab",
        "vca_" ++ repeat("Fk0_Fk1-", 7),
        "AIzaSyD-fake0fake1fake2fake3fake4fake56",
        "ya29.a0AfB_fakeAccessToken0123456789abcdefghijklmnop",
        "1//0gFakeRefreshToken0123456789-abcdefghijklmnopqrstuvwxyz",
        "xai-AbCdEf1234567890abcdef",
        "ghp_" ++ repeat("Fk0", 12),
    };
    for (keys) |key| {
        for ([_][]const u8{ "Suffix7Tail", "_more-bytes9", "x" }) |suffix| {
            const text = try arena.print("rejected {s}{s} now", .{ key, suffix });
            try std.testing.expectEqualStrings("rejected [redacted] now", try maskSecrets(arena, text));
        }
    }
}

test "maskSecrets keeps names, URL segments, host names, and numbers that only start like a Vercel or Google token" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const kept = [_][]const u8{
        "call vca_register_device_driver(dev)",
        "fn vck_compute_checksum_for_block() void",
        "open https://vercel.com/acme/vca_dashboard_settings_page now",
        "connect to ya29.internal-cluster.example.com.local:443",
        "x = 1//0.0000000000000000000000000001",
        "AIza.config.loader.module.settings.value",
    };
    for (kept) |text| {
        try std.testing.expectEqualStrings(text, try maskSecrets(arena_state.allocator(), text));
        try std.testing.expect(!hasSecretToken(text));
    }
}

test "maskSecrets masks Vercel and Google tokens in their real formats, and keeps the period that ends a sentence" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const Case = struct { input: []const u8, masked: []const u8 };
    const cases = [_]Case{
        // A Vercel token is its start and 56 letters and digits; some
        // scanners also let its body hold `_` and `-`.
        .{ .input = "key vck_" ++ repeat("Ab3", 18) ++ "Xy ok", .masked = "key [redacted] ok" },
        .{ .input = "key vca_" ++ repeat("Fk0_Fk1-", 7) ++ " ok", .masked = "key [redacted] ok" },
        // A Google API key is `AIza` and 35 bytes.
        .{ .input = "load AIzaSyD-fake0fake1fake2fake3fake4fake56 now", .masked = "load [redacted] now" },
        // A shorter run with a capital or a digit is part of a key, as a
        // provider's error text can quote one.
        .{ .input = "load AIzaSyShortButStillThirtyBytes0 now", .masked = "load [redacted] now" },
        // A longer run can hold a whole key, so it is masked whole.
        .{ .input = "load AIzaConfigurationLoaderForTheWholeApplicationStack now", .masked = "load [redacted] now" },
        // A service account's access token holds dots.
        .{ .input = "auth ya29.c.b0Aaek" ++ repeat("Fk0_Fk1-", 12) ++ " done", .masked = "auth [redacted] done" },
        .{ .input = "token ya29.a0AfB_fakeAccessToken0123456789abcdef. Next", .masked = "token [redacted]. Next" },
        .{ .input = "token vck_" ++ repeat("Fk0", 18) ++ "ab. Next", .masked = "token [redacted]. Next" },
        .{ .input = "refresh 1//0gFakeRefreshToken0123456789-abcdefghijklmnopqrstuvwxyz. Next", .masked = "refresh [redacted]. Next" },
    };
    for (cases) |case| {
        try std.testing.expectEqualStrings(case.masked, try maskSecrets(arena_state.allocator(), case.input));
        try std.testing.expect(hasSecretToken(case.input));
    }
}

/// Room for one `mask_secrets` fuzz input.
const mask_input_capacity = 1024;
/// Room for every allocation that one `mask_secrets` input makes.
const mask_arena_bytes = 64 * 1024;
/// The most bytes a planted token holds past its shape's `min_bytes`.
const max_planted_extra_bytes = 64;
/// The most bytes a planted token holds.
const max_planted_token_bytes = blk: {
    var most: usize = 0;
    for (inline_token_shapes) |shape| most = @max(most, shape.min_bytes);
    break :blk most + max_planted_extra_bytes;
};
/// A `maskSecretsInto` buffer's size is this many bytes times a fuzzed byte.
const into_size_step_bytes = 4;
/// The bytes that stand on each side of a planted token.
const planted_token_edges = " \n\t\"'`,;:()[]{}<>|=";
/// One of these stands in each planted token's body, as in a random key.
const upper_and_digit_bytes = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";

/// How many bytes of `text[from..to]` the masker's spans cover.
fn maskedBytesWithin(text: []const u8, from: usize, to: usize) usize {
    var spans: SecretSpans = .{ .text = text };
    var covered: usize = 0;
    while (spans.next()) |span| {
        const start = @max(span.prefix_end, from);
        const end = @min(span.prefix_end + span.value_len, to);
        if (start < end) covered += end - start;
    }
    return covered;
}

/// Checks the masker on fuzzed text with a token of a known shape planted in
/// it. The input is read in this order: the shape, the token's extra length
/// and its bytes after the start, the place and value of one uppercase
/// letter or digit among them, the byte on each side of it, the size of a
/// `maskSecretsInto` buffer, the length of the text before the token, and the
/// rest as the text around it. Every byte of the token is masked; the
/// `maskSecretsInto` output is a prefix of the `maskSecrets` output, and the
/// `maskSecretsTailInto` output is its end, as `expectCutShortIntoWithin`
/// checks for the cut-short versions; and valid UTF-8 stays valid.
fn fuzzMaskSecrets(_: void, smith: *std.testing.Smith) !void {
    var input_buf: [mask_input_capacity]u8 = undefined;
    var input: PieceFuzzInput = .{ .bytes = input_buf[0..smith.slice(&input_buf)] };
    var storage: [mask_arena_bytes]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&storage);
    const arena = fba.allocator();

    const shape = inline_token_shapes[input.pick(inline_token_shapes.len)];
    var token_buf: [max_planted_token_bytes]u8 = undefined;
    const token = token_buf[0 .. shape.min_bytes + input.pick(max_planted_extra_bytes + 1)];
    @memcpy(token[0..shape.prefix.len], shape.prefix);
    const body = token[shape.prefix.len..];
    for (body) |*byte| byte.* = piece_alphabet[input.pick(piece_alphabet.len)];
    body[input.pick(body.len)] = upper_and_digit_bytes[input.pick(upper_and_digit_bytes.len)];
    const before = planted_token_edges[input.pick(planted_token_edges.len)];
    const after = planted_token_edges[input.pick(planted_token_edges.len)];
    const into_size = into_size_step_bytes * input.pick(256);
    const lead_len = input.pick(256);
    const around = input.bytes[input.at..];
    const lead = around[0..@min(lead_len, around.len)];
    const text = try std.mem.concat(arena, u8, &.{ lead, &.{before}, token, &.{after}, around[lead.len..] });

    const token_start = lead.len + 1;
    try std.testing.expectEqual(token.len, maskedBytesWithin(text, token_start, token_start + token.len));
    try std.testing.expect(hasSecretToken(token));
    const masked = try maskSecrets(arena, text);
    var into_buf: [into_size_step_bytes * 255]u8 = undefined;
    try std.testing.expect(std.mem.startsWith(u8, masked, maskSecretsIntoScanWithGaps(into_buf[0..into_size], text, null).masked));
    try std.testing.expectEqualStrings(masked[masked.len -| into_size..], maskSecretsTailIntoScan(into_buf[0..into_size], text, 0, null).masked);
    try expectCutShortIntoWithin(arena, text);
    if (std.unicode.utf8ValidateSlice(text)) try std.testing.expect(std.unicode.utf8ValidateSlice(masked));
}

/// The size of the fixed buffers that the fuzz targets give
/// `maskSecretsCutShortInto` and `maskSecretsCutShortTailInto`: far shorter
/// than `cut_short_reach_bytes`, so most fuzzed texts run past what they keep.
const cut_short_into_fuzz_bytes = 64;

/// Fails unless `maskSecretsCutShortInto` writes a start of what
/// `maskSecretsCutShort` returns for `text`, and
/// `maskSecretsCutShortTailInto` an end of it.
fn expectCutShortIntoWithin(arena: std.mem.Allocator, text: []const u8) !void {
    const masked = try maskSecretsCutShort(arena, text);
    var buf: [cut_short_into_fuzz_bytes]u8 = undefined;
    try std.testing.expect(std.mem.startsWith(u8, masked, maskSecretsCutShortInto(buf.len, &buf, text)));
    try std.testing.expect(std.mem.endsWith(u8, masked, maskSecretsCutShortTailInto(buf.len, &buf, text, 0)));
}

test "a key that never holds a dot ends at one, so a host name that starts like a key is no key" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "https://sk-docs.example.com/v1", "see xoxb-docs.example.com and xai-status.example.org", "github_pat_x.example.com" }) |text| {
        try std.testing.expectEqualStrings(text, try maskSecretsCutShort(arena, text));
    }
    // The key before the dot is still masked; the text after it is not part
    // of a key of these shapes.
    try std.testing.expectEqualStrings("key [redacted].more", try maskSecrets(arena, "key sk-abcdefghijklmnopqrstuv.more"));
    // `Bearer` tokens hold dots, as a JWT does, and stay masked whole.
    const bearer = try maskSecrets(arena, "sent Bearer eyJhbGciOi.eyJzdWIiOiIx.c2lnbmF0dXJl now");
    for ([_][]const u8{ "eyJhbGciOi", "eyJzdWIiOiIx", "c2lnbmF0dXJl" }) |piece| try std.testing.expect(std.mem.find(u8, bearer, piece) == null);
}

test "jwt_mask: bare and cut-short JWTs are masked and non-JWTs stay intact" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ0b2tfdGVzdF8xMjM0In0.tok_test_sig_1234567890";
    const span = findSecretSpan(jwt, 0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 0), span.prefix_end);
    try std.testing.expectEqual(jwt.len, span.value_len);
    try std.testing.expectEqualStrings("jwt", span.kind);

    const whole_cases = [_]struct { raw: []const u8, want: []const u8 }{
        .{ .raw = jwt, .want = "[redacted]" },
        .{ .raw = "eyJaaaa.eyJbbbb.cccccccc", .want = "[redacted]" },
        .{ .raw = "{\"x-grafana-id\":\"" ++ jwt ++ "\"}", .want = "{\"x-grafana-id\":\"[redacted]\"}" },
        .{ .raw = "bearer " ++ jwt, .want = "bearer [redacted]" },
        .{ .raw = jwt ++ ".", .want = "[redacted]." },
        .{ .raw = jwt ++ ",", .want = "[redacted]," },
        .{ .raw = "(" ++ jwt ++ ")", .want = "([redacted])" },
        .{ .raw = "\"" ++ jwt ++ "\"", .want = "\"[redacted]\"" },
        .{ .raw = jwt ++ "...", .want = "[redacted]..." },
        .{ .raw = "\x1b[1m" ++ jwt ++ "\x1b[0m", .want = "\x1b[1m[redacted]\x1b[0m" },
    };
    for (whole_cases) |case| {
        try std.testing.expectEqualStrings(case.want, try maskSecrets(arena, case.raw));
        try std.testing.expectEqualStrings(case.want, try maskSecretsCutShort(arena, case.raw));
        try expectCutShortIntoWithin(arena, case.raw);
    }

    const bearer = try maskSecrets(arena, "Bearer " ++ jwt);
    try std.testing.expectEqualStrings("[redacted]", bearer);

    const url_query = try maskSecrets(arena, "https://example.com/cb?state=" ++ jwt ++ "&ok=1");
    try std.testing.expect(std.mem.find(u8, url_query, "eyJzdWIi") == null);
    try std.testing.expect(std.mem.find(u8, url_query, "tok_test_sig") == null);
    try std.testing.expect(std.mem.find(u8, url_query, "[redacted]") != null);

    const url_path = try maskSecrets(arena, "https://example.com/v1/" ++ jwt ++ "/info");
    try std.testing.expect(std.mem.find(u8, url_path, "eyJzdWIi") == null);
    try std.testing.expect(std.mem.find(u8, url_path, "tok_test_sig") == null);
    try std.testing.expect(std.mem.find(u8, url_path, "[redacted]") != null);

    const cut_cases = [_]struct { raw: []const u8, want: []const u8 }{
        .{ .raw = "eyJaaaa.eyJabc...", .want = "[redacted]..." },
        .{ .raw = "eyJaaaa.eyJ...", .want = "[redacted]..." },
        .{ .raw = "eyJaaaa.eyJabcd.ab...", .want = "[redacted]..." },
        .{ .raw = "eyJaaaa.eyJabcd.abcdefg...", .want = "[redacted]..." },
        .{ .raw = "eyJaaaa.eyJabcd.ab....", .want = "[redacted]...." },
        .{ .raw = "eyJaaaa.eyJabc\u{2026}", .want = "[redacted]\u{2026}" },
        .{ .raw = "eyJaaaa.eyJabcd.ab\u{2026}", .want = "[redacted]\u{2026}" },
        .{ .raw = "eyJaaaa.eyJabcd.\u{2026}", .want = "[redacted]\u{2026}" },
        .{ .raw = "{\"x-grafana-id\":\"eyJaaaa.eyJabc...\"}", .want = "{\"x-grafana-id\":\"[redacted]...\"}" },
        .{ .raw = "bearer eyJaaaa.eyJabc...", .want = "bearer [redacted]..." },
        .{ .raw = "\x1b[1meyJaaaa.eyJabc...", .want = "\x1b[1m[redacted]..." },
    };
    for (cut_cases) |case| {
        try std.testing.expectEqualStrings(case.raw, try maskSecrets(arena, case.raw));
        try std.testing.expectEqualStrings(case.want, try maskSecretsCutShort(arena, case.raw));
        try expectCutShortIntoWithin(arena, case.raw);
    }

    const url_cut = try maskSecretsCutShort(arena, "https://example.com/cb?state=eyJaaaa.eyJabc...");
    try std.testing.expectEqualStrings("https://example.com/cb?[redacted]", url_cut);
    try expectCutShortIntoWithin(arena, "https://example.com/cb?state=eyJaaaa.eyJabc...");

    const split_cut = "TOKEN=\"a\"'b\n\x1b['&VeyJaaaa.eyJabc...";
    try std.testing.expectEqualStrings("TOKEN=\"[redacted]&V[redacted]...", try maskSecretsCutShort(arena, split_cut));
    try expectCutShortIntoWithin(arena, split_cut);

    const negatives = [_][]const u8{
        "eyJhbGci...",
        "eyJhbGci\u{2026}",
        "eyJaaaa.\u{2026}",
        "eyJaaaa.ey...",
        "eyJsb2NhdGlvbiI6Ik5ldyBZb3JrIn0...",
        "eyJwYWdlIjogMn0=",
        "eyJaaaa.eyJbbbb",
        "eyJaaaa.eyJbbbb.cccccccc.dddd",
        "eyJaaaa.eyJbbbb.eyJcccc.dddd",
        "eyJaaaa.eyJbbbb.cccccccc.dddd...",
        "eyJaaaa.eyJbbbb.cc.dd...",
        "eyJa.eyJb.ab1",
        "eyJaaa.eyJbbbb.cccccccc",
        "eyJaaaa.eyJbbb.cccccccc",
        "eyJaaaa.eyJbbbb.ccccccc",
        "eyJaaa.eyJabc...",
        "eyJaaaa.eyJ.ab...",
        "foo_" ++ jwt,
        "foo." ++ jwt,
        "x-" ++ jwt,
        "a" ++ jwt,
        "foo_eyJaaaa.eyJabc...",
        "foo.eyJaaaa.eyJabc...",
        "x-eyJaaaa.eyJabc...",
        "eyKaaaa.eyJbbbb.cccccccc",
        "eyJaaaa.eyKbbbb.cccccccc",
        "abcdaaa.efghbbb.cccccccc",
        "eyJaaaa.eyKabc...",
        "eyJaaaa.eyJbbbb/foo...",
        "eyJaaaa.eyJbbbb&x=1...",
    };
    for (negatives) |plain| {
        try std.testing.expectEqualStrings(plain, try maskSecrets(arena, plain));
        try std.testing.expectEqualStrings(plain, try maskSecretsCutShort(arena, plain));
        try std.testing.expect(!hasSecretTokenCutShort(plain));
    }
}

test "jwt_mask: seeded fuzz preserves masking invariants for JWT-like strings" {
    var prng = std.Random.DefaultPrng.init(0x4a57_545f_2026_1229);
    const rng = prng.random();
    const b64url = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-";
    const safe_pre = [_][]const u8{ "", " ", "val=", "\"", "(", "id:", "x/" };
    const safe_post = [_][]const u8{ "", " ", ",", "\"", ")", ".", "/y" };
    const joiners = [_]u8{ 'a', '9', '_', '-', '.' };
    const markers = [_][]const u8{ "...", "\u{2026}" };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const fill = struct {
        fn run(r: std.Random, alphabet: []const u8, buf: []u8) []const u8 {
            for (buf) |*c| c.* = alphabet[r.uintLessThan(usize, alphabet.len)];
            return buf;
        }
    }.run;

    for (0..400) |_| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        const pre = safe_pre[rng.uintLessThan(usize, safe_pre.len)];
        const post = safe_post[rng.uintLessThan(usize, safe_post.len)];
        var s1_buf: [20]u8 = undefined;
        var s2_buf: [20]u8 = undefined;
        var s3_buf: [28]u8 = undefined;
        var s4_buf: [8]u8 = undefined;

        switch (rng.uintLessThan(u8, 4)) {
            0 => {
                const s1 = fill(rng, b64url, s1_buf[0..rng.intRangeAtMost(usize, 4, 20)]);
                const s2 = fill(rng, b64url, s2_buf[0..rng.intRangeAtMost(usize, 4, 20)]);
                const s3 = fill(rng, b64url, s3_buf[0..rng.intRangeAtMost(usize, 8, 28)]);
                const raw = try arena.print("{s}eyJ{s}.eyJ{s}.{s}{s}", .{ pre, s1, s2, s3, post });
                const want = try arena.print("{s}[redacted]{s}", .{ pre, post });
                const masked = try maskSecrets(arena, raw);
                try std.testing.expectEqualStrings(want, masked);
                try std.testing.expectEqualStrings(want, try maskSecretsCutShort(arena, raw));
                try std.testing.expect(std.mem.find(u8, masked, s3) == null);
                try expectCutShortIntoWithin(arena, raw);
            },
            1 => {
                const s1 = fill(rng, b64url, s1_buf[0..rng.intRangeAtMost(usize, 4, 16)]);
                const marker = markers[rng.uintLessThan(usize, markers.len)];
                const post_cut = if (post.len > 0 and post[0] == '.') " " else post;
                const raw = if (rng.boolean()) blk: {
                    const s2 = fill(rng, b64url, s2_buf[0..rng.intRangeAtMost(usize, 0, 16)]);
                    break :blk try arena.print("{s}eyJ{s}.eyJ{s}{s}{s}", .{ pre, s1, s2, marker, post_cut });
                } else blk: {
                    const s2 = fill(rng, b64url, s2_buf[0..rng.intRangeAtMost(usize, 4, 16)]);
                    const s3_min: usize = if (marker[0] == '.') 1 else 0;
                    const s3 = fill(rng, b64url, s3_buf[0..rng.intRangeAtMost(usize, s3_min, 7)]);
                    break :blk try arena.print("{s}eyJ{s}.eyJ{s}.{s}{s}{s}", .{ pre, s1, s2, s3, marker, post_cut });
                };
                const want = try arena.print("{s}[redacted]{s}{s}", .{ pre, marker, post_cut });
                try std.testing.expectEqualStrings(raw, try maskSecrets(arena, raw));
                try std.testing.expectEqualStrings(want, try maskSecretsCutShort(arena, raw));
                try expectCutShortIntoWithin(arena, raw);
            },
            2 => {
                const s1 = fill(rng, b64url, s1_buf[0..rng.intRangeAtMost(usize, 4, 12)]);
                const s2 = fill(rng, b64url, s2_buf[0..rng.intRangeAtMost(usize, 4, 12)]);
                const s3 = fill(rng, b64url, s3_buf[0..rng.intRangeAtMost(usize, 8, 16)]);
                const s4 = fill(rng, b64url, s4_buf[0..rng.intRangeAtMost(usize, 1, 8)]);
                const raw = switch (rng.uintLessThan(u8, 6)) {
                    0 => try arena.print("{s}eyJ{s}.eyJ{s}.{s}{s}", .{ pre, s1[0..rng.intRangeAtMost(usize, 0, 3)], s2, s3, post }),
                    1 => try arena.print("{s}eyJ{s}.eyJ{s}.{s}{s}", .{ pre, s1, s2[0..rng.intRangeAtMost(usize, 0, 3)], s3, post }),
                    2 => try arena.print("{s}eyJ{s}.eyJ{s}.{s}{s}", .{ pre, s1, s2, s3[0..rng.intRangeAtMost(usize, 0, 7)], post }),
                    3 => try arena.print("{s}eyJ{s}.eyJ{s}.{s}.{s}{s}", .{ pre, s1, s2, s3, s4, if (rng.boolean()) "..." else post }),
                    4 => try arena.print("{s}eyJ{s}{s}{s}", .{ pre, s1, markers[rng.uintLessThan(usize, markers.len)], if (post.len > 0 and post[0] == '.') " " else post }),
                    else => try arena.print("{s}x{c}eyJ{s}.eyJ{s}.{s}{s}", .{ pre, joiners[rng.uintLessThan(usize, joiners.len)], s1, s2, s3, post }),
                };
                try std.testing.expectEqualStrings(raw, try maskSecrets(arena, raw));
                try std.testing.expectEqualStrings(raw, try maskSecretsCutShort(arena, raw));
            },
            else => {
                const chaos = "eyJab01_-..\"'/:?&=\x1b[1m ";
                const len = rng.intRangeAtMost(usize, 0, 96);
                const buf = try arena.alloc(u8, len);
                const raw = fill(rng, chaos, buf);
                try expectCutShortIntoWithin(arena, raw);
            },
        }
    }
}

test "the text mask hides a URL host that holds a key in any label, after any //" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "upstream refused https://api.sk-proj-abc.../v1 and https://AKIAIOSFODNN7EXAMPLE.example.com/v1 and https://user@ya29.a0AfBfakeAccessToken0123456789.example.com:443/v1 and https://example.com//api.ghp_SplitValue123456\u{2026}/x";
    const want = "upstream refused [redacted] and [redacted] and [redacted] and https://example.com/[redacted]";
    try std.testing.expectEqualStrings(want, try maskSecrets(arena, text));
    try std.testing.expectEqualStrings(want, try maskSecretsCutShort(arena, text));
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(want, maskSecretsCutShortInto(buf.len, &buf, text));
    // User info before such a host hides with it, a token used as a user name too.
    const user_token = "clone https://ghp_" ++ repeat("A", 36) ++ "@sk-production-server.example.com/r.git now";
    for ([_][]const u8{ try maskSecrets(arena, user_token), try maskSecretsCutShort(arena, user_token) }) |masked| {
        try std.testing.expectEqualStrings("clone [redacted] now", masked);
    }
    // A host that only starts like a key, and a `//` that starts no host, stay.
    for ([_][]const u8{"see https://sk-docs.example.com/v1 and a // comment and //docs.example.com"}) |plain| {
        try std.testing.expectEqualStrings(plain, try maskSecretsCutShort(arena, plain));
    }
}

test "hostHoldsKey finds a key in any label of a host, in any case, and leaves names that only start like one" {
    for ([_][]const u8{
        "ya29.a0AfBfakeAccessToken0123456789.example.com",
        "api.ya29.c.a0AfBfakeAccessToken0123456789",
        "api.ya29.a0AfBfake...",
        "ya29.aafbfakeaccesstokenabcdefgh.invalid",
        "YA29.a0AfBfakeAccessToken0123456789.example.com",
        "aizasydfake0fake1fake2fake3fake4fake56.invalid",
        "api.sk-proj-abc...",
        "SK-PROJ-ABC...",
        "AKIAIOSFODNN7EXAMPLE.example.com",
        "a.b.akiaiosfodnn7example:8443",
        "api.akiaiosfod...:443",
        "AIzaSyD...",
        "api.aizasyd...:443",
        "ya29.a0AfBfake....example.com",
        "api.YA29.c.abc...example.com:443",
        "api.ghp_SplitValue123456...",
        "api.ghp_SplitValue123456\u{2026}",
        "api.sk-proj-abc\u{2026}",
        "api.ghp_" ++ repeat("A", 36) ++ ".example.com",
        "api.vck_FakeKey0123456789abcdef.example.com",
    }) |host| try std.testing.expect(hostHoldsKey(host));
    for ([_][]const u8{ "ya29.docs.example.com", "xya29.a0AfBfakeAccessToken0123456789", "docs.example.com", "sk-docs.example.com", "akamai.example.com", "a.example.com...", "" }) |host| {
        try std.testing.expect(!hostHoldsKey(host));
    }
    // Labels that each start like a dotted key but hold none are read once.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var many: std.ArrayList(u8) = .empty;
    for (0..20_000) |_| try many.appendSlice(arena_state.allocator(), "ya29.docs.");
    try std.testing.expect(!hostHoldsKey(many.items));
}

test "textHoldsDelimitedKey catches secrets after hyphens, underscores, and colons while preserving clean IDs" {
    for ([_][]const u8{
        "prefix-AKIAIOSFODNN7EXAMPLE.invalid",
        "cle1::12345-vck_SecretToken0123456789abcdef",
        "cle1::12345_vck_SecretToken0123456789abcdef",
        "cle1::12345.vck_SecretToken0123456789abcdef",
        "cle1::" ++ repeat("a", 38) ++ "::AKIAIOSFODNN7EXAMPLE",
        "cle1::" ++ repeat("a", 44) ++ "::vck_SecretToken0123456789abcdef",
        "cle1::" ++ repeat("a", 38) ++ "::ghp_" ++ repeat("A", 36),
        "cle1::Bearer " ++ repeat("t", 32),
        "cle1::bearer " ++ repeat("t", 32),
        "cle1::BEARER  " ++ repeat("t", 32),
        "cle1::BeArEr\t" ++ repeat("t", 32),
        "cle1::Bearer short",
        "cle1::Basic dXNlcjpwYXNzMTIzNDU2Nzg5MA==",
        "cle1::vcp_SecretToken0123456789abcdef",
        "cle1::vcr_SecretToken0123456789abcdef",
        "cle1::vci_SecretToken0123456789abcdef",
        "prefix-sk-proj-abcdefghijklmnopqrstuvwxyz0123456789.invalid",
    }) |sample| {
        if (!textHoldsDelimitedKey(sample)) {
            std.debug.print("expected secret: {s}\n", .{sample});
            return error.TestUnexpectedResult;
        }
    }
    for ([_][]const u8{
        "",
        "127.0.0.1",
        "ai-gateway.vercel.sh",
        "sk-docs.example.com",
        "iad1::cle1::abcde-1234567890-abcdef012345",
        "cle1::badid",
    }) |clean| {
        if (textHoldsDelimitedKey(clean)) {
            std.debug.print("expected clean: {s}\n", .{clean});
            return error.TestUnexpectedResult;
        }
    }
}

test "maskSecretsCutShortInto writes a start and maskSecretsCutShortTailInto an end of what maskSecretsCutShort returns" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cut_key = "ghp_SplitValue0123456789ABCDEFGHIJKL... ";
    for (0..cut_key.len) |lead| {
        var text: std.ArrayList(u8) = .empty;
        try text.appendNTimes(arena, 'a', lead);
        if (lead > 0) text.items[lead - 1] = ' ';
        while (text.items.len < 2048) try text.appendSlice(arena, cut_key);
        try expectCutShortIntoWithin(arena, text.items);
        var buf: [cut_short_into_fuzz_bytes]u8 = undefined;
        try std.testing.expect(std.mem.find(u8, maskSecretsCutShortInto(buf.len, &buf, text.items), "Split") == null);
        try std.testing.expect(std.mem.find(u8, maskSecretsCutShortTailInto(buf.len, &buf, text.items, 0), "Split") == null);
    }
}

test "maskSecrets masks a token of every known shape planted in fuzzed text" {
    try std.testing.fuzz({}, fuzzMaskSecrets, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "\x00\x00" ++ "fake0token1body2bytes3here4fake5" ++ " \x10\x08" ++ "curl -H x: ",
            "\x06\x05" ++ "Fk0Fk0Fk0Fk0Fk0Fk0Fk0Fk0Fk0Fk0" ++ " \n\x40\x10" ++ "error echoing  in body",
            "\x07\x02" ++ "Fk1Fk1Fk1Fk1Fk1Fk1Fk1Fk1Fk1Fk1" ++ "\"\"\x20\x0e" ++ "{\"token\":\"x\"}",
            "\x08\x00" ++ "SyD-fake0fake1fake2fake3fake4fake56" ++ "==\x30\x0f" ++ "GEMINI_API_KEY=x and more",
            "\x09\x30" ++ "a0AfB_fakeAccessToken0123456789abcdefghijklmnop" ++ " \t\x10\x07" ++ "Bearer here",
            "\x0a\x40" ++ "gFakeRefreshToken0123456789-abcdefghijklmnopqrstuvwxyz" ++ "\"\"\x00\x12" ++ "{\"refresh_token\":\"\"}",
        }) ++ @import("fuzz_corpus").mask_secrets.*),
    });
}

test "every saved input of the mask_secrets fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").mask_secrets, mask_input_capacity);
}

/// A kind of terminal escape sequence that a planted token follows in the
/// `mask_after_escape` fuzz target: what starts it, whether parameter bytes
/// (0x30 to 0x3f) may follow, and its lowest final byte, before which come
/// intermediate bytes (0x20 to 0x2f) (ECMA-48 sections 5.3 and 5.4).
const PlantedEscape = struct { intro: []const u8, parameters: bool, lowest_final: u8 };
const planted_escapes = [_]PlantedEscape{
    .{ .intro = "\x1b[", .parameters = true, .lowest_final = 0x40 },
    .{ .intro = "\x9b", .parameters = true, .lowest_final = 0x40 },
    .{ .intro = "\u{9b}", .parameters = true, .lowest_final = 0x40 },
    .{ .intro = "\\u001b[", .parameters = true, .lowest_final = 0x40 },
    .{ .intro = "\\x1b[", .parameters = true, .lowest_final = 0x40 },
    .{ .intro = "\x1b", .parameters = false, .lowest_final = 0x30 },
};
/// The most parameter or intermediate bytes a planted escape sequence holds.
const max_planted_escape_run = 8;

/// Checks the masker on fuzzed text that holds a terminal escape sequence and
/// then a secret: a token of a known shape, whole or ended by a cut marker,
/// or a sensitive assignment. The input is read in this order: the escape
/// kind, its parameter and intermediate counts and bytes, its final byte, the
/// token's shape, length, and bytes, as `fuzzMaskSecrets` reads them, what is
/// planted (`PlantedSecret`), an assignment's name, where a cut marker ends a
/// cut token, the length of the text before the escape, and the rest as the
/// text around it. A line break stands before the escape to separate it from
/// single-line assignments; multi-line spans (`quotedValueEnd`,
/// `shellEscapeEnd`, `escapedQuoteAt`, `memberValueSpan`) may still reach into
/// the escape, and the cut-short pass checks `startsToken` against the original text so a
/// split escape still exposes a cut token after it. A whole token is
/// masked whole, and `hasSecretToken` finds it after its escape; a cut token
/// is the end of the text, and `maskSecretsCutShort` leaves no byte of it,
/// nor do its fixed-buffer versions (`expectCutShortIntoWithin`); an
/// assignment's value is masked whole.
fn fuzzMaskAfterEscape(_: void, smith: *std.testing.Smith) !void {
    var input_buf: [mask_input_capacity]u8 = undefined;
    var input: PieceFuzzInput = .{ .bytes = input_buf[0..smith.slice(&input_buf)] };
    var storage: [mask_arena_bytes]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&storage);
    const arena = fba.allocator();

    const kind = planted_escapes[input.pick(planted_escapes.len)];
    var escape: std.ArrayList(u8) = .empty;
    try escape.appendSlice(arena, kind.intro);
    if (kind.parameters) {
        for (0..input.pick(max_planted_escape_run + 1)) |_| try escape.append(arena, @intCast(0x30 + input.pick(0x10)));
    }
    for (0..input.pick(max_planted_escape_run + 1)) |_| try escape.append(arena, @intCast(0x20 + input.pick(0x10)));
    var final: u8 = @intCast(kind.lowest_final + input.pick(0x7f - kind.lowest_final));
    // `ESC [` starts a control sequence rather than ending one. A `\` right
    // before the token reads as a text escape of its first byte, as in a
    // JSON string, so `planted_token_edges` leaves it out too.
    if ((!kind.parameters and final == '[') or final == '\\') final = 'B';
    try escape.append(arena, final);

    const shape = inline_token_shapes[input.pick(inline_token_shapes.len)];
    var token_buf: [max_planted_token_bytes]u8 = undefined;
    const token = token_buf[0 .. shape.min_bytes + input.pick(max_planted_extra_bytes + 1)];
    @memcpy(token[0..shape.prefix.len], shape.prefix);
    const body = token[shape.prefix.len..];
    for (body) |*byte| byte.* = piece_alphabet[input.pick(piece_alphabet.len)];
    body[input.pick(body.len)] = upper_and_digit_bytes[input.pick(upper_and_digit_bytes.len)];
    const planted_kinds = comptime std.enums.values(PlantedSecret);
    const planted = planted_kinds[input.pick(planted_kinds.len)];
    const key = planted_secret_keys[input.pick(planted_secret_keys.len)];
    const secret = switch (planted) {
        .whole => token,
        .cut => token[0 .. shape.prefix.len + 1 + input.pick(body.len)],
        .assignment => try std.mem.concat(arena, u8, &.{ key, "=", body }),
    };
    const lead_len = input.pick(256);
    const around = input.bytes[input.at..];
    const lead = around[0..@min(lead_len, around.len)];
    const tail: []const u8 = if (planted == .cut) "..." else try std.mem.concat(arena, u8, &.{ " ", around[lead.len..] });
    const text = try std.mem.concat(arena, u8, &.{ lead, "\n", escape.items, secret, tail });

    const secret_start = lead.len + 1 + escape.items.len;
    const secret_end = secret_start + secret.len;
    switch (planted) {
        .whole => {
            try std.testing.expectEqual(token.len, maskedBytesWithin(text, secret_start, secret_end));
            try std.testing.expect(hasSecretToken(try std.mem.concat(arena, u8, &.{ escape.items, token })));
        },
        .cut => {
            const masked = try maskSecretsCutShort(arena, text);
            try std.testing.expect(std.mem.endsWith(u8, masked, redaction_marker) or std.mem.endsWith(u8, masked, redaction_marker ++ "..."));
            try expectCutShortIntoWithin(arena, text);
        },
        .assignment => try std.testing.expectEqual(body.len, maskedBytesWithin(text, secret_end - body.len, secret_end)),
    }
}

/// What the `mask_after_escape` fuzz target plants after its escape sequence:
/// a whole token, a token that a cut marker ends, or a sensitive assignment
/// whose value is the token's body.
const PlantedSecret = enum { whole, cut, assignment };
/// The names of the assignments that target plants, by each rule of
/// `isSecretKey`: whole names and names that hold a part.
const planted_secret_keys = [_][]const u8{ "DATABASE_URL", "passwd", "OPENAI_API_KEY", "api_token" };

test "maskSecretsCutShort masks a whole or cut token right after a fuzzed terminal escape sequence" {
    try std.testing.fuzz({}, fuzzMaskAfterEscape, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "\x00\x01\x01\x00\x2d\x00\x00" ++ "fake0token1body2bytes3here4fake5" ++ "\x00\x00" ++ "\x00\x10" ++ "Key ",
            "\x00\x01\x01\x00\x2d\x00\x00" ++ "fake0token1body2bytes3here4fake5" ++ "\x01\x05\x00\x00" ++ "a",
            "\x05\x01\x08\x18\x00\x00" ++ "fake0token1body2bytes3here4fake5" ++ "\x01\x02\x00\x00",
            "\x02\x02\x01\x07\x00\x2d\x00\x00" ++ "fake0token1body2bytes3here4fake5" ++ "\x00\x00\x00\x00" ++ "\xc5\x9b",
            "\x03\x01\x01\x00\x2d\x06\x05" ++ "Fk0Fk0Fk0Fk0Fk0Fk0Fk0Fk0Fk0Fk0" ++ "\x00\x01\x30\x08" ++ "{\"e\":\"x\"}",
        }) ++ @import("fuzz_corpus").mask_after_escape.*),
    });
}

test "every saved input of the mask_after_escape fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").mask_after_escape, mask_input_capacity);
}

test "cut-short masking inspects original text when an earlier span splits or trims an escape sequence" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Split-escape cases (spelled CSI, raw CSI, quote-free line continuation,
    // bare/escaped quotes, same-line, and 2-byte ESC) must all mask the cut token.
    const split_cases = [_]struct { text: []const u8, want: []const u8 }{
        .{ .text = "TOKEN=\"a\"'b\n\\x1b['&Vsk_live_H...", .want = "TOKEN=\"[redacted]&V[redacted]..." },
        .{ .text = "TOKEN=\"a\"'b\n\x1b['&Vsk_live_H...", .want = "TOKEN=\"[redacted]&V[redacted]..." },
        .{ .text = "mysql -pa\\\n\x1b[1;msk_live_H...", .want = "mysql -p[redacted];m[redacted]..." },
        .{ .text = "password: 'a\n\x1b['Vsk_live_H...", .want = "password: '[redacted]'V[redacted]..." },
        .{ .text = "TOKEN=\"a\x1b\"Vsk_live_H...", .want = "TOKEN=\"[redacted]\"V[redacted]..." },
        .{ .text = "TOKEN=\\\"a\n\x1b[\"&Vsk_live_H...", .want = "TOKEN=\\\"[redacted]\"&V[redacted]..." },
        .{ .text = "TOKEN=\"a\"'b\n\x1b'&0sk_live_H...", .want = "TOKEN=\"[redacted]&0[redacted]..." },
        .{ .text = "{\"password\":\"x\n\x1b[1\"&Vsk_live_H...", .want = "{\"password\":\"[redacted]\"&V[redacted]..." },
        // Same shape as saved corpus file mask_after_escape-ab9a1452cd6c.
        .{ .text = "fake0token1body2b=\"C\"'JF\n\\x1b[93;2#',&//Vsk_live_H...", .want = "fake0token1body2b=\"[redacted]&//V[redacted]..." },
    };
    for (split_cases) |case| {
        try std.testing.expectEqualStrings(case.want, try maskSecretsCutShort(arena, case.text));
        var collected: SecretValues = .{};
        try std.testing.expectEqualStrings(case.want, try maskSecretsCutShortWith(arena, case.text, &collected, true));
        try std.testing.expectEqualStrings(case.want, try maskToolSecrets(arena, case.text));
        var budget: usize = 1024;
        try std.testing.expectEqualStrings(case.want, try maskSecretsAndPieces(arena, case.text, &.{}, &budget, null));
        try expectCutShortIntoWithin(arena, case.text);
        var full_buf: [128]u8 = undefined;
        try std.testing.expectEqualStrings(case.want, maskSecretsCutShortInto(full_buf.len, &full_buf, case.text));
        try std.testing.expectEqualStrings(case.want, maskSecretsCutShortTailInto(full_buf.len, &full_buf, case.text, 0));
    }

    // `maskSecretsCutShortInto` prefix parity across tiny buffer sizes cutting across the gap/marker.
    const small_text = "TOKEN=\"a\"'b\n\x1b['&Vsk_live_H...";
    const small_want = "TOKEN=\"[redacted]&V[redacted]...";
    inline for (.{ 0, 1, 7, 16, 17, 18, 19, 20, 29, 32 }) |n| {
        var buf: [n]u8 = undefined;
        try std.testing.expect(std.mem.startsWith(u8, small_want, maskSecretsCutShortInto(n, &buf, small_text)));
    }

    // `maskSecretsCutShortTailInto` with `from > 0` right after a skipped split-escape span,
    // and with a long CSI sequence or split UTF-8 `ś` (C5 9B) trimmed at the ring edge.
    const tail_from_amp = std.mem.findScalar(u8, small_text, '&').?;
    var tail_buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("&V[redacted]...", maskSecretsCutShortTailInto(tail_buf.len, &tail_buf, small_text, tail_from_amp));

    // `maskSecretsCutShortTailInto` with `from > 0` and no `SecretSpan` (`OrigMap.offset` path).
    try std.testing.expectEqualStrings("m[redacted]...", maskSecretsCutShortTailInto(tail_buf.len, &tail_buf, "\x1b[1;msk_live_H...", 4));

    const long_csi = "\x1b[" ++ repeat("1", 600) ++ "msk_live_H...";
    try expectCutShortIntoWithin(arena, long_csi);
    try std.testing.expect(std.mem.endsWith(u8, maskSecretsCutShortTailInto(tail_buf.len, &tail_buf, long_csi, 0), "m[redacted]..."));

    const split_utf8 = repeat("a", 50) ++ "\xc5\x9b" ++ repeat("1", 565) ++ "msk_live_H...";
    const split_utf8_want = try maskSecretsCutShort(arena, split_utf8);
    try std.testing.expect(std.mem.endsWith(u8, split_utf8_want, "msk_live_H..."));
    try std.testing.expectEqualStrings(split_utf8_want[split_utf8_want.len - tail_buf.len ..], maskSecretsCutShortTailInto(tail_buf.len, &tail_buf, split_utf8, 0));

    // `maskSecretsAndPieces` when a collected secret piece (`u001b`, len 5) slices `\\u001b[31m`.
    var piece_budget: usize = 1024;
    const piece_masked = try maskSecretsAndPieces(arena, "\\u001b[31msk_live_H...", &.{"secret_u001b"}, &piece_budget, null);
    try std.testing.expectEqualStrings("\\[redacted][31m[redacted]...", piece_masked);

    // JSON-mode-inert assignments stay at returned_end=0 until `BAD`, then fall back to plain
    // text and expand past `masked_buf.len` so `searched_to < bad_pos`; `SecretGapCursor` must
    // replay with `search_cap = masked_buf.len` (not `searched_to`) to stay synced.
    const json_fallback = "{\"TOKEN=\":\"1\",\"\\u001b[\":\"1\",\"1\":\"Vsk_live_H...\"," ++ repeat("\"TOKEN=\":\"1\",", 28) ++ "\"1\":\"1\"} BAD";
    var probe_buf: [cut_short_into_fuzz_bytes + cut_short_reach_bytes]u8 = undefined;
    const probe_scan = maskSecretsIntoScanWithGaps(&probe_buf, json_fallback, null);
    try std.testing.expect(probe_scan.redacted);
    try std.testing.expect(probe_scan.searched_to < std.mem.find(u8, json_fallback, "BAD").?);
    try expectCutShortIntoWithin(arena, json_fallback);
    var json_out: [cut_short_into_fuzz_bytes]u8 = undefined;
    try std.testing.expect(std.mem.find(u8, maskSecretsCutShortInto(json_out.len, &json_out, json_fallback), "V[redacted]...") != null);

    // Cross-gap URL credentials, JSON structure, trailing undotted suffix, and non-cut escapes stay unchanged.
    try std.testing.expectEqualStrings("[redacted]", try maskSecretsCutShort(arena, "https://user:sk-proj-0123456789abcdef+suffix..."));
    try std.testing.expectEqualStrings("[redacted]", try maskSecretsCutShort(arena, "https://u:TOKEN=\"x\"p..."));
    try std.testing.expectEqualStrings("{\"password\":\"[redacted]\",\"note\":\"wait...\"}", try maskSecretsCutShort(arena, "{\"password\":\"https://u:p\",\"note\":\"wait...\"}"));
    try std.testing.expectEqualStrings("[redacted].more...", try maskSecretsCutShort(arena, "sk-0123456789abcdef.more..."));
    try std.testing.expectEqualStrings("TOKEN=\"[redacted]\" echo hi", try maskSecretsCutShort(arena, "TOKEN=\"a\x1b[\" echo hi"));

    // Unchanged inputs preserve pointer identity (`durableIdentifier`), and many short secrets
    // plus `...` still fit inside `live_metrics.zig`'s 6,144-byte stack `FixedBufferAllocator`.
    for ([_][]const u8{ "plain identifier", "plain... identifier" }) |plain| {
        const same = try maskSecretsCutShort(arena, plain);
        try std.testing.expectEqual(plain.ptr, same.ptr);
    }
    var tight_storage: [6 * 1024]u8 = undefined;
    var tight_fba: std.heap.FixedBufferAllocator = .init(&tight_storage);
    const many = repeat("TOKEN=1 ", 127) ++ "...";
    const many_masked = try maskSecretsCutShort(tight_fba.allocator(), many);
    try std.testing.expect(std.mem.endsWith(u8, many_masked, "[redacted] ..."));
    try std.testing.expect(tight_fba.end_index < tight_storage.len);
}

test "maskSecrets masks the keys of fx's own providers, whole or cut short" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // An AI Gateway key, a Google API key, an xAI key, a Vercel sign-in
    // token, and a Google sign-in access token.
    for ([_][]const u8{
        "vck_AbCdEf1234567890abcdef",
        "AIzaSyAbCdEf1234567890abcdefGHIJKLMNOPQ",
        "xai-AbCdEf1234567890abcdef",
        "vca_AbCdEf1234567890abcdef",
        "ya29.a0AbCdEf1234567890abcdef-GhIj_KlMn",
    }) |key| {
        const whole = try arena.print("Invalid key {s} for this team.", .{key});
        try std.testing.expectEqualStrings("Invalid key [redacted] for this team.", try maskSecrets(arena, whole));
        const cut = try arena.print("Invalid key {s}... for this team.", .{key[0..12]});
        try std.testing.expectEqualStrings("Invalid key [redacted]... for this team.", try maskSecretsCutShort(arena, cut));
    }
    // A prefix inside a word starts no key, and a short word is no key.
    for ([_][]const u8{ "header x-xai-token-auth-value-long", "run xai-grok-cli now", "see AIzaWord.", "foo_vca_AbCdEf1234567890", "see ya29.x now" }) |text| {
        try std.testing.expectEqualStrings(text, try maskSecrets(arena, text));
    }
}

test "a key right after a terminal escape sequence written out as text is masked" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A provider's JSON error body escapes ESC as `\u001b`, and fx shows it
    // as `\x1b`, so the sequence before a key is text, not the byte.
    const cases = [_]struct { raw: []const u8, masked: []const u8 }{
        .{ .raw = "{\"message\":\"\\u001b[31mvck_AnsiSecret12345678\\u001B[0m\"}", .masked = "{\"message\":\"\\u001b[31m[redacted]\\u001B[0m\"}" },
        .{ .raw = "{\"m\":\"\\u001b[31mxai-AnsiCut1...\"}", .masked = "{\"m\":\"\\u001b[31m[redacted]...\"}" },
        .{ .raw = "{\"m\":\"\\u001b(BAKIA0123456789ABCDEF\"}", .masked = "{\"m\":\"\\u001b(B[redacted]\"}" },
        .{ .raw = "shown \\x1b[31mya29.AnsiSecret12345678", .masked = "shown \\x1b[31m[redacted]" },
    };
    for (cases) |case| {
        try std.testing.expectEqualStrings(case.masked, try maskSecretsCutShort(arena, case.raw));
    }
    // Text that only looks like the end of a sequence still joins the word.
    for ([_][]const u8{ "plain [31mvck_AnsiSecret12345678", "spelled \\u01b[31mvck_AnsiSecret12345678", "word \\u001x[31mvck_AnsiSecret12345678" }) |text| {
        try std.testing.expectEqualStrings(text, try maskSecrets(arena, text));
    }
}

test "a key right after a character that a JSON string or terminal-safe text spells out is masked" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A provider's raw JSON error body, which a StopFailure hook gets, spells
    // a line break or a tab as `\n` or `\t` (RFC 8259 section 7), and fx's
    // terminal-safe text spells a control byte as `\x0a` or `\u{009b}`.
    const cases = [_]struct { raw: []const u8, masked: []const u8 }{
        .{ .raw = "{\"m\":\"key:\\nvck_LeakNewline123456\\ttab:\\tya29.LeakTabWhole123456\"}", .masked = "{\"m\":\"key:\\n[redacted]\\ttab:\\t[redacted]\"}" },
        .{ .raw = "{\"m\":\"cut:\\nvca_LeakNlCut1...\\rxai-LeakCrCut\u{2026}\"}", .masked = "{\"m\":\"cut:\\n[redacted]...\\r[redacted]\u{2026}\"}" },
        .{ .raw = "\\fvck_LeakFormFeed123456 \\bvck_LeakBackspace12345 \\tAKIA0123456789ABCDEF", .masked = "\\f[redacted] \\b[redacted] \\t[redacted]" },
        .{ .raw = "\\u000avck_LeakJsonHex123456 \\x0avca_LeakShownHex12345 \\u{9}ya29.LeakBraced123456", .masked = "\\u000a[redacted] \\x0a[redacted] \\u{9}[redacted]" },
        // C1 CSI spelled out, as JSON, as fx shows it, and in upper case.
        .{ .raw = "plain \\u009b31mvck_LeakC1Json12345678 \\u{009b}31mvca_LeakC1Term12345678 \\x9b31mya29.LeakC1Hex12345678", .masked = "plain \\u009b31m[redacted] \\u{009b}31m[redacted] \\x9b31m[redacted]" },
        .{ .raw = "\\U009B1mvck_LeakC1Upper12345678 \\X9B1mxai-AnsiCut1...", .masked = "\\U009B1m[redacted] \\X9B1m[redacted]..." },
    };
    for (cases) |case| {
        try std.testing.expectEqualStrings(case.masked, try maskSecretsCutShort(arena, case.raw));
    }
    // A spelled letter joins the word, as the letter does, and so does text
    // that only looks like a spelled character or a C1 CSI.
    for ([_][]const u8{
        "\\u0041vck_AbCdEf1234567890abcdef",
        "\\x41vca_AbCdEf1234567890abcdef",
        "\\qvck_AbCdEf1234567890abcdef",
        "\\u00avck_AbCdEf1234567890abcdef",
        "\\u009c31mvck_AbCdEf1234567890abcdef",
        "\\x9g31mvck_AbCdEf1234567890abcdef",
        "\\nfoo_vca_AbCdEf1234567890abcdef",
    }) |text| {
        try std.testing.expectEqualStrings(text, try maskSecretsCutShort(arena, text));
    }
}

test "maskSecrets preserves inline-key substrings inside ordinary tokens" {
    const alloc = std.testing.allocator;
    const input = "printf output > ask-turn-default-auto.txt";

    const masked = try maskSecrets(alloc, input);
    defer if (masked.ptr != input.ptr) alloc.free(masked);

    try std.testing.expectEqualStrings(input, masked);
}

test "maskSecrets masks expanded model-facing secret patterns" {
    const alloc = std.testing.allocator;
    const input =
        "aws=AKIA0123456789ABCDEF\n" ++
        "github=ghs_abcdefghijklmnopqrstuvwxyz0123456789AB\n" ++
        "url=https://user:token@example.com/path\n" ++
        "password=hunter2\n" ++
        "CUSTOM_API_KEY=abc123";

    const masked = try maskSecrets(alloc, input);
    defer if (masked.ptr != input.ptr) alloc.free(masked);

    try std.testing.expectEqualStrings(
        "aws=[redacted]\n" ++
            "github=[redacted]\n" ++
            "url=https://[redacted]@example.com/path\n" ++
            "password=[redacted]\n" ++
            "CUSTOM_API_KEY=[redacted]",
        masked,
    );
    try std.testing.expect(std.mem.find(u8, masked, "AKIA0123456789ABCDEF") == null);
}

test "maskSecrets masks the user and password of an http URL as of an https one" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { input: []const u8, masked: []const u8 }{
        .{ .input = "url=http://alice:hunter2@example.com/a", .masked = "url=http://[redacted]@example.com/a" },
        .{ .input = "curl http://alice:hunter2@example.com", .masked = "curl http://[redacted]@example.com" },
        .{ .input = "http://alice@example.com/a", .masked = "http://[redacted]@example.com/a" },
        .{ .input = "http://example.com/a?b=c@d", .masked = "http://example.com/[redacted]" },
        // A scheme is the same in any case (RFC 3986 3.1).
        .{ .input = "HTTP://bob:hunter2@example.com/b", .masked = "HTTP://[redacted]@example.com/b" },
        .{ .input = "url=Https://bob:hunter2@example.com", .masked = "url=Https://[redacted]@example.com" },
        .{ .input = "HTTP://bob@example.com/b", .masked = "HTTP://[redacted]@example.com/b" },
    };
    for (cases) |case| {
        const masked = try maskSecrets(alloc, case.input);
        defer if (masked.ptr != case.input.ptr) alloc.free(masked);
        try std.testing.expectEqualStrings(case.masked, masked);
    }
    // In a tool payload, the credentials read on to their `@` over what
    // reads as a break, as an https URL's do.
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const split = try maskToolSecrets(arena_state.allocator(), "{\"command\":\"echo ok\\nhttp://user:pass\\\\nLEAK_HTTP_SPLIT@example.com\"}");
    try std.testing.expect(std.mem.find(u8, split, "LEAK_HTTP_SPLIT") == null);
    const upper = try maskToolSecrets(arena_state.allocator(), "{\"extra\":\"HTTP://bob:LEAK_UPPER_HTTP@example.com/b\"}");
    try std.testing.expect(std.mem.find(u8, upper, "LEAK_UPPER_HTTP") == null);
}

test "maskSecrets masks a password passed as a command flag" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { input: []const u8, want: []const u8 }{
        .{ .input = "psql --password hunter2hunter2 -h db", .want = "psql --password [redacted] -h db" },
        .{ .input = "tool --passwd 'S3cret pass' next", .want = "tool --passwd '[redacted]' next" },
        .{ .input = "mysql -uroot -pS3cretPassw0rd prod", .want = "mysql -uroot -p[redacted] prod" },
        .{ .input = "/usr/bin/mysqldump -h db -p'S3cret' app", .want = "/usr/bin/mysqldump -h db -p'[redacted]' app" },
        .{ .input = "mariadb -u app -p\"S3cret\"", .want = "mariadb -u app -p\"[redacted]\"" },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case.want, try maskSecrets(arena, case.input));
}

test "maskSecrets masks a netrc password" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings(
        "machine github.com login alice password [redacted]\n",
        try maskSecrets(arena, "machine github.com login alice password N3trcPassw0rd\n"),
    );
    try std.testing.expectEqualStrings(
        "machine api.example.com\n  login alice\n  password [redacted]\n",
        try maskSecrets(arena, "machine api.example.com\n  login alice\n  password N3trcPassw0rd\n"),
    );
    try std.testing.expectEqualStrings(
        "echo 'machine h.example login alice password [redacted]' >> ~/.netrc",
        try maskSecrets(arena, "echo 'machine h.example login alice password N3trcPassw0rd' >> ~/.netrc"),
    );
}

test "maskSecrets masks the value of a Cookie or Set-Cookie header" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { input: []const u8, want: []const u8 }{
        .{ .input = "Cookie: session=4f2a9c1e7b3d8a6f0e5c9b2d7a1f4c8e", .want = "Cookie: [redacted]" },
        .{ .input = "> cookie: a=1; sid=abc\n< set-cookie: sid=xyz; Path=/; HttpOnly\nok", .want = "> cookie: [redacted]\n< set-cookie: [redacted]\nok" },
        .{ .input = "curl -H 'Cookie: sid=abc123' https://example.com", .want = "curl -H 'Cookie: [redacted]' https://example.com" },
        .{ .input = "{\"Cookie\": \"sid=abc123\", \"Accept\": \"*/*\"}", .want = "{\"Cookie\": \"[redacted]\", \"Accept\": \"*/*\"}" },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case.want, try maskSecrets(arena, case.input));
}

test "maskSecrets masks a password field written with a colon" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { input: []const u8, want: []const u8 }{
        .{ .input = "password: Summer2026!", .want = "password: [redacted]" },
        .{ .input = "db:\n  password: hunter2\n  user: app", .want = "db:\n  password: [redacted]\n  user: app" },
        .{ .input = "{\"user\": \"app\", \"password\": \"hunter2\"}", .want = "{\"user\": \"app\", \"password\": \"[redacted]\"}" },
        .{ .input = "- DB_PASSWORD: 'p w'", .want = "- DB_PASSWORD: '[redacted]'" },
        .{ .input = "printf 'password: Summer2026!' | app", .want = "printf 'password: [redacted]' | app" },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case.want, try maskSecrets(arena, case.input));

    const filler = repeat("a", 2 * max_field_line_bytes);
    const minified = "{\"pad\":\"" ++ filler ++ "\",\"password\":\"hunter2\"}";
    try std.testing.expectEqualStrings("{\"pad\":\"" ++ filler ++ "\",\"password\":\"[redacted]\"}", try maskSecrets(arena, minified));
}

test "maskSecrets leaves ordinary text with password, -p, and cookie words alone" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const plain = [_][]const u8{
        "mkdir -p build/out && ssh -p 22 host && git add -p",
        "mysql -p prod",
        "mysql -h db -P 3306 -u app",
        "psql --password -h db",
        "tool --password-file /etc/app/pass",
        "Cookie: chocolate chip",
        "{cookie:Object.entries(c).map(([n,v])=>`${n}=${v}`).join(';')}",
        "switch(t){case\"cookie\":value=\"cookies\"in req?req.cookies[k]:x}",
        "a cookie: none needed",
        "Enter your password:\n",
        "Your password: must have 8 characters",
        "Password reset link sent to you",
        "machine learning models need data",
        "input_tokens: 1234, output_tokens: 56",
        "password=$DB_PASSWORD",
        "password: ${DB_PASSWORD}",
        "    password_length: ?*u32,",
        "    password: []const u8,",
        "    listing_password: std.ArrayList(u8) = .empty,",
        "    password: str",
        "  password: string;",
        "  password: z",
        "print(\"password: \" + pw)",
        "print(f\"password: {pw}\")",
        "log.info('password: %s', pw)",
        "echo 'machine learning, password reset'",
    };
    for (plain) |text| try std.testing.expectEqualStrings(text, try maskSecrets(arena, text));
}

test "maskSecrets masks each password and cookie form inside a JSON tool payload" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const payload =
        "{\"exit_code\":0,\"output_delta\":\"psql --password PW1flag -h db\\n" ++
        "mysql -uroot -pPW2mysql prod\\n" ++
        "machine github.com login alice password PW3netrc\\n" ++
        "  password PW3own\\r\\n" ++
        "Cookie: session=PW4cookie\\n" ++
        "password: PW5field\\n\"}";
    const masked = try maskSecrets(arena, payload);
    try std.testing.expectEqualStrings(
        "{\"exit_code\":0,\"output_delta\":\"psql --password [redacted] -h db\\n" ++
            "mysql -uroot -p[redacted] prod\\n" ++
            "machine github.com login alice password [redacted]\\n" ++
            "  password [redacted]\\r\\n" ++
            "Cookie: [redacted]\\n" ++
            "password: [redacted]\\n\"}",
        masked,
    );
    try std.testing.expect(try std.json.validate(arena, masked));
}

test "maskSecrets reads a JSON escaped tab before a password key as indentation" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { input: []const u8, want: []const u8 }{
        .{ .input = "\\tpassword: hunter2", .want = "\\tpassword: [redacted]" },
        .{ .input = "db:\\n\\t\\tpassword: hunter2\\n", .want = "db:\\n\\t\\tpassword: [redacted]\\n" },
        .{ .input = "{\"error\":\"bad params\\n\\tpassword: hunter2\"}", .want = "{\"error\":\"bad params\\n\\tpassword: [redacted]\"}" },
        .{ .input = "\\tpassword hunter2", .want = "\\tpassword [redacted]" },
    };
    var buf: [256]u8 = undefined;
    for (cases) |case| {
        try std.testing.expectEqualStrings(case.want, try maskSecrets(arena, case.input));
        try std.testing.expectEqualStrings(case.want, maskSecretsIntoScanWithGaps(&buf, case.input, null).masked);
    }
}

test "maskSecrets never fails on any short mix of escapes, quotes, and password words" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const pieces = [_][]const u8{ "\\t", "\\n", "\\", "\"", "'", " ", "\n", "password", ":", "=", "-p", "--password ", "mysql ", "machine ", " login ", "cookie: ", "a=b", "x" };
    var text_buf: [128]u8 = undefined;
    var out_buf: [256]u8 = undefined;
    var picks: [4]usize = @splat(0);
    while (true) {
        var len: usize = 0;
        for (picks) |pick| {
            @memcpy(text_buf[len..][0..pieces[pick].len], pieces[pick]);
            len += pieces[pick].len;
        }
        const text = text_buf[0..len];
        const masked = try maskSecrets(arena_state.allocator(), text);
        try std.testing.expect(std.mem.startsWith(u8, masked, maskSecretsIntoScanWithGaps(&out_buf, text, null).masked));
        _ = arena_state.reset(.retain_capacity);

        var digit: usize = 0;
        while (digit < picks.len) : (digit += 1) {
            picks[digit] += 1;
            if (picks[digit] < pieces.len) break;
            picks[digit] = 0;
        }
        if (digit == picks.len) break;
    }
}

test "maskSecrets masks a quoted cookie value and the token assignment inside it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const token = "opaqueTokenValue123";
    const cases = [_][]const u8{
        "Cookie: access_token=\"" ++ token ++ "\"",
        "< Set-Cookie: session_token=\"" ++ token ++ " x\"; Path=/; HttpOnly",
        "{\"output\":\"> Cookie: access_token=\\\"" ++ token ++ "\\\"\\nok\"}",
        "curl -H 'Cookie: access_token=\"" ++ token ++ "\"' https://example.com",
        "machine h.example login alice password API_TOKEN=\"" ++ token ++ " x\"",
    };
    var buf: [512]u8 = undefined;
    for (cases) |input| {
        const masked = try maskSecrets(arena, input);
        try std.testing.expect(std.mem.find(u8, masked, token) == null);
        try std.testing.expectEqualStrings(masked, maskSecretsIntoScanWithGaps(&buf, input, null).masked);
        var values: SecretValues = .{};
        const collected = try maskSecretsCutShortWith(arena, input, &values, true);
        try std.testing.expect(std.mem.find(u8, collected, token) == null);
        var holds_token = false;
        for (values.values.items) |value| holds_token = holds_token or std.mem.find(u8, value, token) != null;
        try std.testing.expect(holds_token);
    }
    const json = "{\"output\":\"> Cookie: access_token=\\\"" ++ token ++ "\\\"\\nok\"}";
    try std.testing.expect(try std.json.validate(arena, try maskSecrets(arena, json)));
}

test "maskSecrets masks netrc and password fields in shell quotes inside JSON tool arguments" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { input: []const u8, want: []const u8 }{
        .{
            .input = "{\"command\":\"echo \\\"machine h.example login alice password N3trcPassw0rd\\\" >> ~/.netrc\"}",
            .want = "{\"command\":\"echo \\\"machine h.example login alice password [redacted]\\\" >> ~/.netrc\"}",
        },
        .{
            .input = "{\"command\":\"echo 'machine h.example login alice password N3trcPassw0rd' >> ~/.netrc\"}",
            .want = "{\"command\":\"echo 'machine h.example login alice password [redacted]' >> ~/.netrc\"}",
        },
        .{
            .input = "{\"command\":\"printf \\\"password: hunter2\\\" | app\"}",
            .want = "{\"command\":\"printf \\\"password: [redacted]\\\" | app\"}",
        },
        .{
            .input = "{\"command\":\"printf 'password: hunter2' | app\"}",
            .want = "{\"command\":\"printf 'password: [redacted]' | app\"}",
        },
        .{
            .input = "{\"command\":\"curl -H \\\"Cookie: sid=abc123\\\" https://example.com\"}",
            .want = "{\"command\":\"curl -H \\\"Cookie: [redacted]\\\" https://example.com\"}",
        },
    };
    var buf: [512]u8 = undefined;
    for (cases) |case| {
        const masked = try maskSecrets(arena, case.input);
        try std.testing.expectEqualStrings(case.want, masked);
        try std.testing.expect(try std.json.validate(arena, masked));
        try std.testing.expectEqualStrings(case.want, maskSecretsIntoScanWithGaps(&buf, case.input, null).masked);
    }
}

test "maskSecrets masks a quoted cookie value inside a shell-quoted header in JSON tool arguments" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const inputs = [_][]const u8{
        \\{"command":"curl -H \"Cookie: sid=\\\"opaqueSid123\\\"\" https://example.com"}
        ,
        \\{"command":"curl -H \"Cookie: a=1; sid=\\\"opaqueSid123\\\"; b=2\" https://example.com"}
        ,
        \\{"command":"printf \"password: \\\"opaqueSid123\\\"\" | app"}
        ,
        \\{"command":"echo \"machine h.example login alice password \\\"opaqueSid123\\\"\" >> ~/.netrc"}
        ,
    };
    var buf: [512]u8 = undefined;
    for (inputs) |input| {
        const masked = try maskSecrets(arena, input);
        try std.testing.expect(std.mem.find(u8, masked, "opaqueSid123") == null);
        try std.testing.expect(try std.json.validate(arena, masked));
        try std.testing.expectEqualStrings(masked, maskSecretsIntoScanWithGaps(&buf, input, null).masked);
    }
}

test "maskSecrets masks an escaped quoted password that has lost its closing quote" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const inputs = [_][]const u8{
        \\{"command":"psql --password \"opaqueSid123
        ,
        \\{"command":"printf \"password: \\\"opaqueSid123
        ,
        \\{"command":"echo \"machine h login u password \\\"opaqueSid123\\
        ,
    };
    var buf: [256]u8 = undefined;
    for (inputs) |input| {
        const masked = try maskSecrets(arena, input);
        try std.testing.expect(std.mem.find(u8, masked, "opaqueSid123") == null);
        try std.testing.expectEqualStrings(masked, maskSecretsIntoScanWithGaps(&buf, input, null).masked);
    }
}

test "maskSecrets masks a long cookie line of concatenated token assignments in one pass" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const unit = "a_token=x";
    const count = (256 * 1024) / unit.len;
    const text = try arena.alloc(u8, "Cookie: ".len + count * unit.len);
    @memcpy(text[0.."Cookie: ".len], "Cookie: ");
    for (0..count) |i| @memcpy(text["Cookie: ".len + i * unit.len ..][0..unit.len], unit);
    try std.testing.expectEqualStrings("Cookie: [redacted]", try maskSecrets(arena, text));
}

test "the password and cookie rules read at most max_field_line_bytes of a line" {
    const line = repeat("x", max_field_line_bytes + 8);
    try std.testing.expectEqual(@as(?usize, null), plainLineStart(line, line.len));
    try std.testing.expectEqual(@as(?usize, 0), plainLineStart(line, max_field_line_bytes));
    try std.testing.expectEqual(@as(?usize, 3), plainLineStart("ab\ncd", 5));
    // In a JSON string the reader starts a line after an escaped break.
    var reader: SegmentReader = .init("{\"a\":\"ab\\ncd\"}");
    try std.testing.expect(reader.advanceTo(11));
    try std.testing.expectEqual(@as(?usize, 10), reader.ruleAt().?.line_start);
    // A field's end is read at most max_field_line_bytes on, so a value that
    // a longer line follows is not a field that ends its line.
    const value: SecretSpan = .{ .prefix_end = 0, .value_len = 1, .kind = "test" };
    const long_tail = "x" ++ repeat(" ", max_field_line_bytes + 8) ++ "y";
    try std.testing.expect(!fieldEndsAfter(.plain(long_tail), value, null));
    try std.testing.expect(fieldEndsAfter(.plain("x" ++ repeat(" ", max_field_line_bytes - 1) ++ "\ny"), value, null));
    try std.testing.expect(fieldEndsAfter(.plain("x  \\ny"), value, null));
    try std.testing.expect(!fieldEndsAfter(.plain("x  y"), value, null));
}

test "maskSecrets masks a password flag's 1 MiB backslash run in linear time" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    const run = try arena.alloc(u8, 1024 * 1024);
    @memset(run, '\\');
    const backslashes = try std.mem.concat(arena, u8, &.{ "psql --password ", run, "x -h db" });
    @memset(run, 'a');
    const letters = try std.mem.concat(arena, u8, &.{ "psql --password ", run, "x -h db" });

    const t0 = std.Io.Clock.awake.now(io);
    const plain_masked = try maskSecrets(arena, letters);
    const t1 = std.Io.Clock.awake.now(io);
    const run_masked = try maskSecrets(arena, backslashes);
    const t2 = std.Io.Clock.awake.now(io);
    // Plain checks, so a failure does not print the 1 MiB value.
    try std.testing.expect(std.mem.eql(u8, "psql --password [redacted] -h db", plain_masked));
    try std.testing.expect(std.mem.eql(u8, "psql --password [redacted] -h db", run_masked));
    // A run read again at each of its bytes costs about a million times the
    // letters' time; a run read once costs about the same.
    const letters_ms = t0.durationTo(t1).toMilliseconds();
    const run_ms = t1.durationTo(t2).toMilliseconds();
    try std.testing.expect(run_ms <= 10 * letters_ms + 200);
}

test "maskSecrets masks a long line of password and cookie words in one pass" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const units = [_][]const u8{ "password password ", "x -pab sql ", "q password: abcd ", "cookie: x " };
    for (units) |unit| {
        const count = (256 * 1024) / unit.len;
        const text = try arena.alloc(u8, count * unit.len);
        for (0..count) |i| @memcpy(text[i * unit.len ..][0..unit.len], unit);
        try std.testing.expectEqualStrings(text, try maskSecrets(arena, text));
    }
}

/// Checks that `maskSecrets`, the trace's tool text masking (the tails pass and
/// then `maskSecretsCutShort`), and `maskSecretsInto` all turn `input` into
/// `want`, and that a JSON `input` stays valid JSON.
fn expectMaskedEverywhere(arena: std.mem.Allocator, input: []const u8, want: []const u8) !void {
    try std.testing.expectEqualStrings(want, try maskSecrets(arena, input));
    try std.testing.expectEqualStrings(want, try maskToolSecrets(arena, input));
    const out = try arena.alloc(u8, want.len + 64);
    try std.testing.expectEqualStrings(want, maskSecretsIntoScanWithGaps(out, input, null).masked);
    if (try std.json.validate(arena, input)) try std.testing.expect(try std.json.validate(arena, want));
}

test "a bare mysql -p or an empty password inside JSON or quotes masks nothing" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    for ([_][]const u8{
        "{\"command\":\"mysql -p\",\"cwd\":\"/tmp\"}",
        "{\"command\":\"mysql -u root -p\"}",
        "sh -c \"mysql -p\" && echo hi",
        "{\"command\":\"psql --password \",\"cwd\":\"/tmp\"}",
        "{\"output\":\"password \",\"cwd\":\"/tmp\"}",
        "{\"output\":\"password: \",\"cwd\":\"/tmp\"}",
    }) |input| try expectMaskedEverywhere(arena_state.allocator(), input, input);
}

test "a cookie header inside a JSON string masks only its value" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectMaskedEverywhere(
        arena,
        "{\"output\":\"ok\\nSet-Cookie: sid=SuperSecret123\",\"exit_code\":0}",
        "{\"output\":\"ok\\nSet-Cookie: [redacted]\",\"exit_code\":0}",
    );
    try expectMaskedEverywhere(
        arena,
        "{\"output\":\"user's Cookie: sid=SuperSecret123\",\"exit_code\":0}",
        "{\"output\":\"user's Cookie: [redacted]\",\"exit_code\":0}",
    );
    const long = repeat("a", max_field_line_bytes + 100);
    try expectMaskedEverywhere(
        arena,
        "{\"output\":\"" ++ long ++ " Cookie: sid=SuperSecret123\",\"exit_code\":0}",
        "{\"output\":\"" ++ long ++ " Cookie: [redacted]\",\"exit_code\":0}",
    );
}

test "a password or cookie key escaped inside a JSON string is masked" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectMaskedEverywhere(
        arena,
        "{\"exit_code\":0,\"output_delta\":\"{\\\"user\\\":\\\"app\\\",\\\"password\\\":\\\"SuperSecret123\\\"}\"}",
        "{\"exit_code\":0,\"output_delta\":\"{\\\"user\\\":\\\"app\\\",\\\"password\\\":\\\"[redacted]\\\"}\"}",
    );
    try expectMaskedEverywhere(
        arena,
        "{\"exit_code\":0,\"output_delta\":\"{\\\"Cookie\\\":\\\"sid=SuperSecret123\\\"}\"}",
        "{\"exit_code\":0,\"output_delta\":\"{\\\"Cookie\\\":\\\"[redacted]\\\"}\"}",
    );
    try expectMaskedEverywhere(
        arena,
        "{\"exit_code\":0,\"output_delta\":\"{\\\"Set-Cookie\\\":\\\"sid=SuperSecret123\\\"}\"}",
        "{\"exit_code\":0,\"output_delta\":\"{\\\"Set-Cookie\\\":\\\"[redacted]\\\"}\"}",
    );
}

test "an escaped quote inside a quoted password value is part of the value" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectMaskedEverywhere(arena, "{\"password\": \"abc\\\"SuperSecret123\"}", "{\"password\": \"[redacted]\"}");
    try expectMaskedEverywhere(arena, "psql --password \"abc\\\"SuperSecret123\" -h db", "psql --password \"[redacted]\" -h db");
}

test "a backslash run or an unclosed quote stays inside its JSON string" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const short_value = "{\"output\":\"password: \\\\\",\"other\":\"hello\"}";
    try expectMaskedEverywhere(arena, short_value, short_value);
    try expectMaskedEverywhere(
        arena,
        "{\"command\":\"psql --password \\\\\",\"other\":\"hello\"}",
        "{\"command\":\"psql --password [redacted]\",\"other\":\"hello\"}",
    );
    try expectMaskedEverywhere(
        arena,
        "{\"Cookie\": \"a=1\\\\\", \"Accept\": \"*/*\"}",
        "{\"Cookie\": \"[redacted]\", \"Accept\": \"*/*\"}",
    );
    try expectMaskedEverywhere(
        arena,
        "{\"command\":\"psql --password \\\"SuperSecret123\",\"cwd\":\"/tmp\"}",
        "{\"command\":\"psql --password \\\"[redacted]\",\"cwd\":\"/tmp\"}",
    );
}

test "every rule's span stays inside its JSON string and on whole escapes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // An assignment's value never reads past the end of its JSON string.
    const empty = "{\"output\":\"API_TOKEN=\",\"k\":\"v\"}";
    try expectMaskedEverywhere(arena, empty, empty);
    const cut = "{\"output\":\"echo ok\\nAPI_KEY='abc\",\"cwd\":\"/tmp\"}";
    const want = "{\"output\":\"echo ok\\nAPI_KEY='[redacted]\",\"cwd\":\"/tmp\"}";
    try std.testing.expectEqualStrings(want, try maskSecrets(arena, cut));
    var out: [want.len]u8 = undefined;
    try std.testing.expectEqualStrings(want, maskSecretsIntoScanWithGaps(&out, cut, null).masked);
    // The trace's tool text masking also closes the cut quote after the mask.
    const tool_text = try maskToolSecrets(arena, cut);
    try std.testing.expect(try std.json.validate(arena, tool_text));
    try std.testing.expect(std.mem.find(u8, tool_text, "abc") == null);
}

test "a long backslash run after a password flag is masked in one pass" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const run = try arena.alloc(u8, 256 * 1024);
    @memset(run, '\\');
    const plain = try std.mem.concat(arena, u8, &.{ "psql --password ", run, " -h db" });
    // Plain checks, so a failure does not print the 256 KiB run.
    try std.testing.expect(std.mem.eql(u8, "psql --password [redacted] -h db", try maskSecrets(arena, plain)));
    const json = try std.mem.concat(arena, u8, &.{ "{\"command\":\"psql --password ", run, "\"}" });
    try std.testing.expect(std.mem.eql(u8, "{\"command\":\"psql --password [redacted]\"}", try maskSecrets(arena, json)));
    const unquoted = try std.mem.concat(arena, u8, &.{ "x", run, "\"y" });
    try std.testing.expect(std.mem.eql(u8, unquoted, try maskSecrets(arena, unquoted)));
}

test "a password, netrc, or cookie value that ends its line does not take the next line" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { input: []const u8, want: []const u8, value: []const u8 }{
        .{ .input = "db:\n  password: SuperSecretPassword\n  user: app\n", .want = "db:\n  password: [redacted]\n  user: app\n", .value = "SuperSecretPassword" },
        .{ .input = "machine api.example.com\n  password SuperSecretPassword\n  login alice\n", .want = "machine api.example.com\n  password [redacted]\n  login alice\n", .value = "SuperSecretPassword" },
        .{ .input = "Cookie: sid=SuperSecretCookie\nHost: example.com\n", .want = "Cookie: [redacted]\nHost: example.com\n", .value = "sid=SuperSecretCookie" },
    };
    for (cases) |case| {
        try std.testing.expectEqualStrings(case.input, try joinLinesInsideSecrets(arena, case.input));
        var values: SecretValues = .{};
        try values.collect(arena, try joinLinesInsideSecrets(arena, case.input));
        try std.testing.expectEqual(@as(usize, 1), values.values.items.len);
        try std.testing.expectEqualStrings(case.value, values.values.items[0]);
        try expectMaskedEverywhere(arena, case.input, case.want);
    }
}

test "the password rules read quotes in order, so prose quotes are not a field's string" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        "Enter the \"old\" password first",
        "He said \"good\" password: must_be_8_chars",
    }) |input| try expectMaskedEverywhere(arena, input, input);
    try expectMaskedEverywhere(
        arena,
        "machine h.example login \"alice\" password SuperSecret123 account foo",
        "machine h.example login \"alice\" password [redacted] account foo",
    );
    try expectMaskedEverywhere(arena, "{\"output\":\"password SuperSecret123\"}", "{\"output\":\"password [redacted]\"}");
    try expectMaskedEverywhere(arena, "echo 'password SuperSecret123' >> ~/.netrc", "echo 'password [redacted]' >> ~/.netrc");
    try expectMaskedEverywhere(
        arena,
        "{\"output\":\"ok\\n\\tmysql -uroot -pSuperSecret123 prod\"}",
        "{\"output\":\"ok\\n\\tmysql -uroot -p[redacted] prod\"}",
    );
}

test "a password joined to the quote that closes its string is masked, as a shell joins it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectMaskedEverywhere(arena, "sh -c \"mysql -p\"S3cretVal db", "sh -c \"mysql -p\"[redacted] db");
    try expectMaskedEverywhere(
        arena,
        "bash -c 'psql --passwd '\\''S3cretVal'\\'' -h db'",
        "bash -c 'psql --passwd '[redacted] -h db'",
    );
    try expectMaskedEverywhere(
        arena,
        "{\"command\":\"bash -c 'psql --passwd '\\\\''S3cretVal'\\\\'' -h db'\"}",
        "{\"command\":\"bash -c 'psql --passwd '[redacted] -h db'\"}",
    );
    // A closing quote with a space or a list's comma after it ends the field.
    for ([_][]const u8{ "sh -c \"mysql -p\" && echo hi", "args = [\"--password \", pw]" }) |input| {
        try expectMaskedEverywhere(arena, input, input);
    }
}

test "a password flag's value is its whole shell word, across a line continuation and joined quotes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        "mysql -uroot -pabcS3c\\\nretSuffix prod",
        "psql --password abcS3c\\\nretSuffix -h db",
        "docker login \\\n  --password \"preS3c\"retSuffix registry.example",
        "docker login \\\n  --password 'preS3c'\"mid\"retSuffix registry.example",
        "{\"command\":\"mysql -uroot -pabcS3c\\\\\\nretSuffix prod\"}",
        "{\"command\":\"docker login \\\\\\n  --password \\\"preS3c\\\"retSuffix registry.example\"}",
        // A flag inside a field inside the joined word keeps its own value.
        "--password \"{\"password\":\"--passwd \"-pS3cretSuffix",
    }) |input| {
        for ([_][]const u8{ try maskSecrets(arena, input), try maskToolSecrets(arena, input) }) |masked| {
            try std.testing.expect(std.mem.find(u8, masked, "S3c") == null);
            try std.testing.expect(std.mem.find(u8, masked, "retSuffix") == null);
            if (try std.json.validate(arena, input)) try std.testing.expect(try std.json.validate(arena, masked));
        }
    }
    // The word after the value stays.
    try std.testing.expectEqualStrings("psql --password \"[redacted] -h db", try maskSecrets(arena, "psql --password \"pre\"suf -h db"));
}

test "nested flags with unclosed quoted values inside a password field mask in linear time" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    // Each flag's value opens with a quote after a different number of
    // backslashes, so no later quote closes it.
    var nested: std.ArrayList(u8) = .empty;
    try nested.appendSlice(arena, "\"password\":\"");
    for (1..600) |escapes| {
        try nested.appendSlice(arena, "--password ");
        try nested.appendNTimes(arena, '\\', escapes);
        try nested.appendSlice(arena, "'x ");
    }
    const letters = try arena.alloc(u8, nested.items.len);
    @memset(letters, 'a');
    @memcpy(letters[0.."\"password\":\"".len], "\"password\":\"");

    const t0 = std.Io.Clock.awake.now(io);
    _ = try maskSecrets(arena, letters);
    const t1 = std.Io.Clock.awake.now(io);
    const masked = try maskSecrets(arena, nested.items);
    const t2 = std.Io.Clock.awake.now(io);
    try std.testing.expect(std.mem.startsWith(u8, masked, "\"password\":\"[redacted]"));
    const letters_ms = t0.durationTo(t1).toMilliseconds();
    const nested_ms = t1.durationTo(t2).toMilliseconds();
    try std.testing.expect(nested_ms <= 20 * letters_ms + 500);
}

test "many continued lines that each run a MySQL client with a password mask in linear time" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    // Each line ends in a line continuation and has no space a shell reads,
    // so every `-p` value is one word that runs to the end of the text, also
    // with an escaped quote in it, which a shell reads as a letter.
    for ([_][]const u8{ "mysql\\ -pa\\\n", "mysql\\ -pa\\'\\\n" }) |line| {
        var lines: std.ArrayList(u8) = .empty;
        for (0..8000) |_| try lines.appendSlice(arena, line);
        const letters = try arena.alloc(u8, lines.items.len);
        @memset(letters, 'a');

        const t0 = std.Io.Clock.awake.now(io);
        _ = try maskSecrets(arena, letters);
        const t1 = std.Io.Clock.awake.now(io);
        const masked = try maskSecrets(arena, lines.items);
        const t2 = std.Io.Clock.awake.now(io);
        try std.testing.expectEqualStrings("mysql\\ -p[redacted]", masked);
        const letters_ms = t0.durationTo(t1).toMilliseconds();
        const lines_ms = t1.durationTo(t2).toMilliseconds();
        try std.testing.expect(lines_ms <= 20 * letters_ms + 500);
    }
}

test "a key inside a continued password word still masks the quoted value after it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The second line's `-p` value stops at the quote, and holds only the
    // key, which must still take the quoted value after it.
    try expectMaskedEverywhere(arena, "mysql -pa\\\nmysql\\ -pTOKEN=\"S3cretOpaque99\" db", "mysql -p[redacted] db");
    try expectMaskedEverywhere(arena, "mysql -pa\\\nmysql\\ -pAPI_KEY='S3cretOpaque99' db", "mysql -p[redacted] db");
}

test "a flag inside a quoted part of a joined password word masks the word it reads" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A later flag sits inside a quoted part of an earlier flag's word, so
    // for it the quote that closes that part opens one, and its word ends
    // later than the earlier word.
    for ([_][2][]const u8{
        .{ "mysql --password \\\" --password 'S3S3  --password ''\"' S3cretTail end", "mysql --password \\\"[redacted]" },
        .{ "mysql -p'\nmysql  -p'  -p -p'''  'S3cretTail end", "mysql -p'[redacted] end" },
    }) |case| {
        try std.testing.expectEqualStrings(case[1], try maskSecrets(arena, case[0]));
        try std.testing.expectEqualStrings(case[1], try maskToolSecrets(arena, case[0]));
    }
}

test "a password flag's value is its whole shell word, also when it starts unquoted or after a line continuation" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A shell joins every part of a word: an unquoted start and a quoted part
    // after it, and parts after a backslash line break, which it takes out.
    for ([_][2][]const u8{
        .{ "psql --password pre\"S3cretTail\" -h db", "psql --password [redacted] -h db" },
        .{ "mysql -ppre'S3cretTail' db", "mysql -p[redacted] db" },
        .{ "docker login --password pre\"mid\"S3cretSuf registry.example", "docker login --password [redacted] registry.example" },
        .{ "psql --password \\\n\"S3cretTail\" -h db", "psql --password \\\n\"[redacted]\" -h db" },
        .{ "psql --password \\\n  S3cretTail -h db", "psql --password \\\n  [redacted] -h db" },
        // A line continuation keeps the MySQL client's command going.
        .{ "mysql -u root \\\n  -pS3cretTail db", "mysql -u root \\\n  -p[redacted] db" },
        .{ "mysql -h db.example \\\n  -u root \\\n  -pS3cretTail prod", "mysql -h db.example \\\n  -u root \\\n  -p[redacted] prod" },
    }) |case| {
        for ([_][]const u8{ try maskSecrets(arena, case[0]), try maskToolSecrets(arena, case[0]) }) |masked| {
            try std.testing.expect(std.mem.find(u8, masked, "S3cret") == null);
            try std.testing.expectEqualStrings(case[1], masked);
        }
    }
}

test "a quoted password inside a quoted shell command ends at its own quote" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The quote after the password closes it, and the next one closes the
    // command's own string, so the text after it stays.
    try expectMaskedEverywhere(arena, "sh -c \"psql --password 'S3cret'\" && echo done", "sh -c \"psql --password '[redacted]'\" && echo done");
    try expectMaskedEverywhere(arena, "bash -c 'psql --password \"S3cret\"' && echo done", "bash -c 'psql --password \"[redacted]\"' && echo done");
    try expectMaskedEverywhere(arena, "{\"command\":\"sh -c \\\"psql --password 'S3cret'\\\" && echo done\"}", "{\"command\":\"sh -c \\\"psql --password '[redacted]'\\\" && echo done\"}");
    const long = "sh -c \"psql --password 'S3cret'\" && echo " ++ repeat("a", 1200);
    var values: SecretValues = .{};
    try values.collect(arena, long);
    try std.testing.expect(!values.inexact);
    try std.testing.expectEqualStrings("sh -c \"psql --password '[redacted]'\" && echo " ++ repeat("a", 1200), try maskSecrets(arena, long));
}

test "a closed joined password at a line's end leaves the next line alone" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "psql --password \"pre\"suf\nNORMALWORD1234 " ++ repeat("a", 1200);
    const masked = try maskToolSecrets(arena, text);
    try std.testing.expect(std.mem.startsWith(u8, masked, "psql --password \"[redacted]\nNORMALWORD1234 aaaa"));
}

test "a tail cut on a password's next line starts past the password" {
    // The password goes on after a line continuation, or inside its quotes
    // after a line break, so a cut on the next line is inside it.
    for ([_][2][]const u8{
        .{ "mysql -uroot -pabcS3c\\\nretSuffix prod", "retSuffix" },
        .{ "psql --password \"line1S3c\nline2S3c\" -h db", "line2S3c" },
    }) |case| {
        const text = case[0];
        // The cut is right after the line break, so the tail starts with the
        // rest of the password, which it no longer holds the start of.
        const cut = std.mem.find(u8, text, case[1]).?;
        const start = secretSafeSuffixStart(text, cut);
        try std.testing.expect(std.mem.find(u8, text[start..], case[1]) == null);
    }
}

test "a shell operator ends a password flag's value, and one right after the flag leaves no value" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        "mysql -p; echo after",
        "mysql -p&& echo after",
        "mysql -p|cat",
        "{\"command\":\"mysql -p; echo after\"}",
        "psql --password ;echo after",
    }) |input| try expectMaskedEverywhere(arena, input, input);
    try expectMaskedEverywhere(arena, "psql --password S3cretVal;echo after", "psql --password [redacted];echo after");
    try expectMaskedEverywhere(arena, "mysql -pS3cretVal&&echo after", "mysql -p[redacted]&&echo after");
}

test "a backslash-escaped operator or space stays inside a password flag's value" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectMaskedEverywhere(arena, "psql --password S3c\\&retVal -h db", "psql --password [redacted] -h db");
    try expectMaskedEverywhere(arena, "mysql -pS3c\\;retVal prod", "mysql -p[redacted] prod");
    try expectMaskedEverywhere(arena, "psql --password S3c\\ retVal next", "psql --password [redacted] next");
    try expectMaskedEverywhere(
        arena,
        "{\"command\":\"psql --password S3c\\\\&retVal -h db\"}",
        "{\"command\":\"psql --password [redacted] -h db\"}",
    );
    try expectMaskedEverywhere(arena, "sh -c \"mysql -p\"S3c\\;retVal db", "sh -c \"mysql -p\"[redacted] db");
    // An even run is escaped backslashes, so the operator after it ends the value.
    try expectMaskedEverywhere(arena, "mysql -pS3cretVal\\\\;echo after", "mysql -p[redacted];echo after");
}

test "a quoted password that spans lines is masked to its closing quote" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectMaskedEverywhere(arena, "mysql -p\"abc\ndefS3cret\" db", "mysql -p\"[redacted]\" db");
    try expectMaskedEverywhere(arena, "psql --password 'line1\nline2S3cret' -h db", "psql --password '[redacted]' -h db");
    try expectMaskedEverywhere(
        arena,
        "{\"command\":\"mysql -p\\\"abc\\ndefS3cret\\\" db\"}",
        "{\"command\":\"mysql -p\\\"[redacted]\\\" db\"}",
    );
    // With no closing quote, as when a cut ends the value, it runs to the
    // text's end when that comes within the bound.
    const open = "mysql -p\"abcS3cret\nnextS3cret line";
    try std.testing.expectEqualStrings("mysql -p\"[redacted]", try maskSecrets(arena, open));
    try std.testing.expectEqualStrings("mysql -p\"[redacted]", try maskToolSecrets(arena, open));
    // Past the bound it ends with its line, and the trace's tool text masking
    // also masks the run that starts the next line, which can be the rest of
    // the value.
    const far = "mysql -p\"abcS3cret\nnextS3cret line\n" ++ repeat("x", max_field_line_bytes + 8);
    try std.testing.expect(std.mem.startsWith(u8, try maskSecrets(arena, far), "mysql -p\"[redacted]\nnextS3cret line\n"));
    try std.testing.expect(std.mem.startsWith(u8, try maskToolSecrets(arena, far), "mysql -p\"[redacted]\n[redacted] line\n"));
    const open_json = "{\"command\":\"mysql -p\\\"abcS3cret\\nnextS3cret line\"}";
    const tool_text = try maskToolSecrets(arena, open_json);
    try std.testing.expect(std.mem.find(u8, tool_text, "S3cret") == null);
    try std.testing.expect(try std.json.validate(arena, tool_text));
}

/// The trace's tool text masking, as `maskToolText` in trace_report.zig runs it.
fn toolTextForTest(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    return maskToolSecrets(arena, text);
}

test "a split token's tail stays masked when a password or cookie field follows it on its line" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const head = "sk-ant-api03-" ++ repeat("A", 40);
    for ([_][]const u8{
        head ++ "\nTAILS3cret Cookie: sid=CookieS3cret",
        head ++ "\nTAILS3cret --password FlagS3cret -h db",
        "{\"output\":\"" ++ head ++ "\\nTAILS3cret Cookie: sid=CookieS3cret\"}",
        "{\"output\":\"" ++ head ++ "\\nTAILS3cret --password FlagS3cret -h db\"}",
    }) |input| {
        const masked = try toolTextForTest(arena, input);
        try std.testing.expect(std.mem.find(u8, masked, "S3cret") == null);
        if (try std.json.validate(arena, input)) try std.testing.expect(try std.json.validate(arena, masked));
    }
}

test "a tail in a cut JSON payload does not hide a later string's secret" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const head = "sk-ant-api03-" ++ repeat("A", 40);
    for ([_][]const u8{
        "{\"command\":\"echo ok\\nAPI_KEY='abc\",\"env\":{\"DB_PASSWORD\":\"PwS3cret\",\"x\":\"" ++ head ++ "\"},\"cwd\":\"/tmp/aaaa",
        "{\"command\":\"echo " ++ head ++ "\\nTAIL1234 'abc\",\"env\":{\"DB_PASSWORD\":\"PwS3cret\"},\"cwd\":\"/tmp/aaaa",
    }) |input| {
        const masked = try toolTextForTest(arena, input);
        try std.testing.expect(std.mem.find(u8, masked, "PwS3cret") == null);
        try std.testing.expect(std.mem.find(u8, masked, repeat("A", 40)) == null);
    }
}

test "a password value inside a string still open at its line's end masks the next line's run" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        "sh -c \"mysql -pabcS3cret\ndefS3cret db\"",
        "bash -c 'psql --password abcS3cret\ndefS3cret -h db'",
        "{\"command\":\"sh -c \\\"mysql -pabcS3cret\\ndefS3cret db\\\"\"}",
    }) |input| {
        const tool_text = try maskToolSecrets(arena, input);
        try std.testing.expect(std.mem.find(u8, tool_text, "S3cret") == null);
        if (try std.json.validate(arena, input)) try std.testing.expect(try std.json.validate(arena, tool_text));
    }
    // A next line that holds a password field of its own: the field is found
    // in the text itself, with the `mysql` it needs, even where the tail of
    // the line before masks that word.
    for ([_][]const u8{
        "sh -c \"mysql -pfirstS3cret\nmysql -psecondS3cret db\"",
        "sh -c \"mysql -pfirstS3cret\necho ok; mysql -u root -psecondS3cret db\"",
        "{\"command\":\"sh -c \\\"mysql -pfirstS3cret\\nmysql -psecondS3cret db\\\"\"}",
    }) |input| {
        const masked = try maskToolSecrets(arena, input);
        try std.testing.expect(std.mem.find(u8, masked, "S3cret") == null);
        if (try std.json.validate(arena, input)) try std.testing.expect(try std.json.validate(arena, masked));
    }
    // A field outside any string still ends with its line.
    try std.testing.expectEqualStrings(
        "mysql -p[redacted]\nnext line",
        try maskToolSecrets(arena, "mysql -pabcS3cret\nnext line"),
    );
}

test "the password rules inside a password member read at most max_field_line_bytes of a line" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    const flags = try arena.alloc(u8, 256 * 1024);
    const unit = "--password a ";
    for (0..flags.len) |i| flags[i] = unit[i % unit.len];
    const letters = try arena.alloc(u8, flags.len);
    @memset(letters, 'a');
    const with_flags = try std.mem.concat(arena, u8, &.{ "{\"password\":\"x\\n", flags, "\"}" });
    const with_letters = try std.mem.concat(arena, u8, &.{ "{\"password\":\"x\\n", letters, "\"}" });

    const t0 = std.Io.Clock.awake.now(io);
    const letters_masked = try maskSecrets(arena, with_letters);
    const t1 = std.Io.Clock.awake.now(io);
    const flags_masked = try maskSecrets(arena, with_flags);
    const t2 = std.Io.Clock.awake.now(io);
    try std.testing.expect(std.mem.eql(u8, "{\"password\":\"[redacted]\"}", letters_masked));
    try std.testing.expect(std.mem.eql(u8, "{\"password\":\"[redacted]\"}", flags_masked));
    // Reading each flag's line from its start costs about the square of the
    // line's length; reading at most max_field_line_bytes of it costs about
    // the same as plain letters, give or take the work of each flag.
    const letters_ms = t0.durationTo(t1).toMilliseconds();
    const flags_ms = t1.durationTo(t2).toMilliseconds();
    try std.testing.expect(flags_ms <= 20 * letters_ms + 500);
}

test "a quoted value that runs into the next line also masks the field that starts there" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        "mysql -p\"abc\npassword: \"S3cretXyz\"\n",
        "psql --password \"abc\n--password \"S3cretXyz\" -h db",
        "mysql -p'abc\nmachine h login u password 'S3cretXyz'\n",
        "{\"output\":\"mysql -p\\\"abc\\npassword: \\\"S3cretXyz\\\"\\n\"}",
        "{\"output\":\"psql --password \\\"abc\\n--password \\\"S3cretXyz\\\" -h db\"}",
    }) |input| {
        const masked = try maskSecrets(arena, input);
        try std.testing.expect(std.mem.find(u8, masked, "S3cret") == null);
        const tool_text = try maskToolSecrets(arena, input);
        try std.testing.expect(std.mem.find(u8, tool_text, "S3cret") == null);
        var out: [256]u8 = undefined;
        try std.testing.expectEqualStrings(masked, maskSecretsIntoScanWithGaps(&out, input, null).masked);
        if (try std.json.validate(arena, input)) try std.testing.expect(try std.json.validate(arena, masked));
    }
}

test "secretSafeSuffixStart skips a cookie value that starts after an escaped line break" {
    const value = "{\"output\":\"ok\\nCookie: sid=SuperSecret123\"}";
    const start = std.mem.find(u8, value, "sid=").?;
    const safe = secretSafeSuffixStart(value, start);
    try std.testing.expect(std.mem.find(u8, value[safe..], "Secret") == null);
}

test "maskSecretsInto masks each password and cookie form as maskSecrets does" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const inputs = [_][]const u8{
        "psql --password hunter2hunter2 -h db",
        "mysql -uroot -pS3cretPassw0rd prod",
        "machine github.com login alice password N3trcPassw0rd",
        "Cookie: session=4f2a9c1e7b3d8a6f0e5c9b2d7a1f4c8e",
        "password: Summer2026!",
    };
    var buf: [256]u8 = undefined;
    for (inputs) |input| {
        const want = try maskSecrets(arena_state.allocator(), input);
        try std.testing.expect(!std.mem.eql(u8, want, input));
        try std.testing.expectEqualStrings(want, maskSecretsIntoScanWithGaps(&buf, input, null).masked);
    }
}

test "secretSafePrefixLen keeps text that fits or a cut between words" {
    const text = "alpha beta gamma";
    try std.testing.expectEqual(text.len, secretSafePrefixLen(text, text.len));
    try std.testing.expectEqual(text.len, secretSafePrefixLen(text, text.len + 8));

    // Byte 11 is the `g` of `gamma`, right after the space, so no run splits.
    try std.testing.expectEqual(@as(usize, 11), secretSafePrefixLen(text, 11));

    // Byte 7 is the `e` of `beta`, so the whole word goes.
    try std.testing.expectEqual(@as(usize, 6), secretSafePrefixLen("alpha beta", 7));
}

test "secretSafePrefixLen never keeps part of a key or token the cut splits" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases = [_]struct {
        value: []const u8,
        secret_start: usize,
        probe: []const u8,
    }{
        .{
            .value = "export KEY_ID " ++ "ghp_" ++ repeat("A", 36),
            .secret_start = "export KEY_ID ".len,
            .probe = "AAAAAA",
        },
        .{
            .value = "export KEY_ID " ++ "sk-proj-" ++ repeat("b", 40),
            .secret_start = "export KEY_ID ".len,
            .probe = "bbbbbb",
        },
        .{
            .value = "export KEY_ID " ++ "AKIA" ++ repeat("Q", 16),
            .secret_start = "export KEY_ID ".len,
            .probe = "QQQQQQ",
        },
        .{
            .value = "export KEY_ID " ++ "xoxb-" ++ repeat("1", 30),
            .secret_start = "export KEY_ID ".len,
            .probe = "111111",
        },
        .{
            .value = "run curl -H \"Authorization: " ++ "Bearer " ++ repeat("t", 40),
            .secret_start = "run curl -H \"Authorization: ".len,
            .probe = "tttttt",
        },
    };

    for (cases) |case| {
        for (case.secret_start..case.value.len) |cut| {
            const kept = case.value[0..secretSafePrefixLen(case.value, cut)];
            try std.testing.expect(std.mem.startsWith(u8, case.value, kept));
            const masked = try maskSecrets(arena, kept);
            try std.testing.expect(std.mem.find(u8, masked, case.probe) == null);
        }
        _ = arena_state.reset(.retain_capacity);
    }
}

test "secretSafePrefixLen leaves out a key whose cut marker the cut splits or drops" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Each key is too short for `maskSecrets` to find whole, so only its cut
    // marker lets a mask find it. A cut at or inside the marker drops it.
    const head = "the provider said ";
    for ([_][]const u8{ "\u{2026}", "..." }) |marker| {
        const value = try std.mem.concat(arena, u8, &.{ head, "vck_LeakCut", marker, " and more" });
        const marker_start = head.len + "vck_LeakCut".len;
        for (head.len..marker_start + marker.len + 1) |cut| {
            const kept = value[0..secretSafePrefixLen(value, cut)];
            const masked = try maskSecretsCutShort(arena, kept);
            try std.testing.expect(std.mem.find(u8, masked, "vck_Leak") == null);
        }
    }
}

test "secretSafePrefixLen leaves out a URL whose credential the cut splits" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const value = "clone https://admin:P\u{e4}ss1234@example.com/repo now";
    const credential_start = "clone https://".len;
    const at = std.mem.findScalar(u8, value, '@').?;

    for (credential_start..at) |cut| {
        if ((value[cut] & 0xc0) == 0x80) continue;
        try std.testing.expectEqualStrings("clone ", value[0..secretSafePrefixLen(value, cut)]);
    }

    // A cut inside the host leaves the credential whole for `maskSecrets`.
    const kept = value[0..secretSafePrefixLen(value, at + 4)];
    const masked = try maskSecrets(arena, kept);
    try std.testing.expect(std.mem.find(u8, masked, "admin:P") == null);
}

test "secretSafePrefixLen keeps CJK text before a cut and minified JSON up to a delimiter" {
    try std.testing.expectEqual(
        @as(usize, 6),
        secretSafePrefixLen("\u{4e2d}\u{6587}\u{4e2d}\u{6587}", 7),
    );

    const value = "{\"a\":\"xyz\",\"b\":\"" ++ "ghp_" ++ repeat("A", 36) ++ "\"}";
    const token_start = "{\"a\":\"xyz\",\"b\":\"".len;
    const kept = value[0..secretSafePrefixLen(value, token_start + 10)];
    try std.testing.expect(std.mem.endsWith(u8, kept, "\"b\":\""));
}

test "secretSafePrefixLen keeps a long run but not a token that starts near its cut" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A run with no delimiter keeps the bytes before the cut.
    try std.testing.expectEqual(@as(usize, 1200), secretSafePrefixLen(repeat("a", 2200), 1200));

    // A token that starts within the window before the cut goes.
    const near = repeat("x", 600) ++ "ghp_" ++ repeat("A", 36) ++ " end";
    var cut: usize = 601;
    while (cut <= 639) : (cut += 1) {
        const kept = secretSafePrefixLen(near, cut);
        if (cut >= 600 + "ghp_".len) {
            try std.testing.expectEqual(@as(usize, 600), kept);
        } else {
            // The window holds no whole `ghp_` yet, so only the prefix bytes
            // the cut keeps go.
            try std.testing.expectEqual(cut, kept);
        }
    }

    // A cut well past the token keeps the run, and `maskSecrets` still finds
    // the whole token.
    const long = repeat("x", 600) ++ " ghp_" ++ repeat("A", 36) ++ repeat("y", 600);
    const long_cut = 600 + " ghp_".len + 36 + 520;
    try std.testing.expectEqual(long_cut, secretSafePrefixLen(long, long_cut));
    const masked = try maskSecrets(arena, long[0..long_cut]);
    try std.testing.expect(std.mem.find(u8, masked, "[redacted]") != null);
    try std.testing.expect(std.mem.find(u8, masked, "AAAAAA") == null);
}

test "secretSafeSuffixStart skips the rest of a split token or a URL credential" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const token_value = "start " ++ "ghp_" ++ repeat("A", 36) ++ " end";
    const token_start = "start ".len;
    const token_end_space = std.mem.findScalarLast(u8, token_value, ' ').?;
    const token_end_start = token_end_space + 1;

    try std.testing.expectEqual(@as(usize, 0), secretSafeSuffixStart(token_value, 0));
    try std.testing.expectEqual(token_start, secretSafeSuffixStart(token_value, token_start));
    try std.testing.expectEqual(token_end_start, secretSafeSuffixStart(token_value, token_end_start));
    for (token_start + "ghp_".len..token_start + "ghp_".len + 36) |start| {
        try std.testing.expectEqual(token_end_space, secretSafeSuffixStart(token_value, start));
    }

    const url_value = "go https://admin:P\u{e4}ss1234@example.com/x end";
    const credential_start = "go https://".len;
    const at = std.mem.findScalar(u8, url_value, '@').?;
    for (credential_start..at) |start| {
        if ((url_value[start] & 0xc0) == 0x80) continue;
        const result = secretSafeSuffixStart(url_value, start);
        try std.testing.expect(result >= at + 1);
        const masked = try maskSecrets(arena, url_value[result..]);
        try std.testing.expect(std.mem.find(u8, masked, "admin") == null);
        try std.testing.expect(std.mem.find(u8, masked, "ss1234") == null);
    }

    const bearer_value = "curl -H \"Authorization: Bearer " ++ repeat("t", 40) ++ "\" end";
    const bearer_start = std.mem.find(u8, bearer_value, "Bearer ").?;
    for (bearer_start + "B".len..bearer_start + "Bearer t".len) |start| {
        const masked = try maskSecrets(arena, bearer_value[secretSafeSuffixStart(bearer_value, start)..]);
        try std.testing.expect(std.mem.find(u8, masked, "tttttt") == null);
    }

    const assignment = "set AWS_SECRET_ACCESS_KEY=wJalr/XUtnF+EMIK7=MDENG end";
    const value_start = std.mem.findScalar(u8, assignment, '=').? + 1;
    const end_space = std.mem.findScalarLast(u8, assignment, ' ').?;
    for (value_start..end_space) |start| {
        try std.testing.expectEqual(end_space, secretSafeSuffixStart(assignment, start));
    }

    // A quoted value holds a space, so the run skip stops inside it; the mask
    // finds the whole value, so the tail moves past the closing quote.
    const quoted = "run PASSWORD=\"hunter2 topsecretvalue\" next";
    const key_start = std.mem.find(u8, quoted, "PASSWORD").?;
    const closing_quote = std.mem.findScalarLast(u8, quoted, '"').?;
    var start = key_start;
    while (start <= closing_quote) : (start += 1) {
        const masked = try maskSecrets(arena, quoted[secretSafeSuffixStart(quoted, start)..]);
        try std.testing.expect(std.mem.find(u8, masked, "hunter2") == null);
        try std.testing.expect(std.mem.find(u8, masked, "topsecret") == null);
        try std.testing.expect(std.mem.find(u8, masked, "secretvalue") == null);
    }

    // A quoted value can run far past the 1024 bytes a token needs: only the
    // `=` on its line finds it.
    const long_quoted = "run export GCP_SECRET='" ++ repeat("MIIEvQ key part ", 150) ++ "' && gcloud auth; exit 1";
    var long_start: usize = 1100;
    while (long_start < long_quoted.len) : (long_start += 97) {
        const masked = try maskSecrets(arena, long_quoted[secretSafeSuffixStart(long_quoted, long_start)..]);
        try std.testing.expect(std.mem.find(u8, masked, "MIIEvQ") == null);
    }

    // A quoted value can hold more `=` pairs than any candidate cap.
    var capped: std.Io.Writer.Allocating = .init(arena);
    try capped.writer.writeAll("export APP_SECRET=\"");
    for (0..20) |index| try capped.writer.print("x{d}_token=v ", .{index});
    try capped.writer.writeAll(repeat("hidden part of the value ", 70));
    try capped.writer.writeAll("\" && run");
    const capped_value = capped.written();
    long_start = 1100;
    while (long_start < capped_value.len) : (long_start += 61) {
        const masked = try maskSecrets(arena, capped_value[secretSafeSuffixStart(capped_value, long_start)..]);
        try std.testing.expect(std.mem.find(u8, masked, "hidden") == null);
    }

    // A key `isSecretKey` names whole, not by a part.
    var database: std.Io.Writer.Allocating = .init(arena);
    try database.writer.writeAll("export DATABASE_URL=\"postgres://u:p@h/db?options=dbsecret ");
    try database.writer.writeAll(repeat("part of the value ", 70));
    try database.writer.writeAll("\" && run");
    const database_value = database.written();
    long_start = 1100;
    while (long_start < database_value.len) : (long_start += 61) {
        const masked = try maskSecrets(arena, database_value[secretSafeSuffixStart(database_value, long_start)..]);
        try std.testing.expect(std.mem.find(u8, masked, "dbsecret") == null);
    }
}

test "secretSafeSuffixStart skips many adjacent secrets without a deep stack" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // `K` is no sensitive key, so `K="a b"` holds no secret and the rules
    // leave its value alone.
    const plain = "K=\"a b\" ";
    const plain_value = try arena.alloc(u8, plain.len * 20000 + "end".len);
    var index: usize = 0;
    while (index < 20000) : (index += 1) @memcpy(plain_value[index * plain.len ..][0..plain.len], plain);
    @memcpy(plain_value[plain.len * 20000 ..], "end");
    try std.testing.expectEqual(@as(usize, "K=\"".len), secretSafeSuffixStart(plain_value, "K=\"".len));

    // 20000 adjacent secrets, each with a space that stops the run skip, so
    // every step lands on the next one.
    const repeat_text = "PASSWORD=\"a b\" ";
    const value = try arena.alloc(u8, repeat_text.len * 20000 + "end".len);
    index = 0;
    while (index < 20000) : (index += 1) @memcpy(value[index * repeat_text.len ..][0..repeat_text.len], repeat_text);
    @memcpy(value[repeat_text.len * 20000 ..], "end");

    const tail_start = secretSafeSuffixStart(value, "PASSWORD=\"".len);
    // The tail starts at the first value's closing quote: the rules move past
    // the secret the start is inside, not past the whole next one, and every
    // value after it is whole, so `maskSecrets` still finds them.
    try std.testing.expectEqual("PASSWORD=\"a b\"".len - 1, tail_start);
    const masked = try maskSecrets(arena, value[tail_start..]);
    try std.testing.expect(std.mem.find(u8, masked, "a b") == null);
}

test "secretSafeSuffixStart stays cheap on a line of many equals signs" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A wall of `=` signs: the matcher is asked about none of them.
    const equals = try arena.alloc(u8, 16000 + " end".len);
    @memset(equals[0..16000], '=');
    @memcpy(equals[16000..], " end");
    var back: usize = 1;
    while (back <= 4) : (back += 1) {
        try std.testing.expect(secretSafeSuffixStart(equals, 16000 - back) <= 16000);
    }

    // 3000 sensitive assignments: the walk jumps past each span, so it stays
    // linear.
    const assignment = "TOKEN=a ";
    const repeated = try arena.alloc(u8, assignment.len * 3000 + "end".len);
    var index: usize = 0;
    while (index < 3000) : (index += 1) @memcpy(repeated[index * assignment.len ..][0..assignment.len], assignment);
    @memcpy(repeated[assignment.len * 3000 ..], "end");
    back = 1;
    while (back <= 4) : (back += 1) {
        _ = secretSafeSuffixStart(repeated, repeated.len - back);
    }
}

test "secretSafePrefixLen and secretSafeSuffixStart leave no part of a planted secret" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const planted = [_]struct {
        secret: []const u8,
        probes: []const []const u8,
    }{
        .{ .secret = "ghp_" ++ repeat("A", 36), .probes = &[_][]const u8{"AAAAAA"} },
        .{ .secret = "sk-proj-" ++ repeat("b", 40), .probes = &[_][]const u8{"bbbbbb"} },
        .{ .secret = "AKIA" ++ repeat("Q", 16), .probes = &[_][]const u8{"QQQQQQ"} },
        .{ .secret = "xoxb-" ++ repeat("1", 30), .probes = &[_][]const u8{"111111"} },
        .{ .secret = "Bearer " ++ repeat("t", 40), .probes = &[_][]const u8{"tttttt"} },
        .{
            .secret = "https://admin:P\u{e4}ss1234@example.com/repo",
            .probes = &[_][]const u8{ "admin:", "ss1234" },
        },
        .{
            .secret = "PASSWORD=\"hunter2 topsecretvalue\"",
            .probes = &[_][]const u8{ "hunter2", "topsecret" },
        },
        .{
            .secret = "GCP_SECRET='" ++ repeat("MIIEvQ key part ", 150) ++ "'",
            .probes = &[_][]const u8{"MIIEvQ"},
        },
        .{
            .secret = "APP_SECRET=\"x0_token=v x1_token=v x2_token=v x3_token=v x4_token=v x5_token=v x6_token=v x7_token=v x8_token=v x9_token=v x10_token=v x11_token=v x12_token=v x13_token=v x14_token=v x15_token=v x16_token=v x17_token=v x18_token=v x19_token=v " ++ repeat("hidden part of the value ", 70) ++ "\"",
            .probes = &[_][]const u8{"hidden"},
        },
        .{
            .secret = "DATABASE_URL=\"postgres://u:p@h/db?options=dbsecret " ++ repeat("part of the value ", 70) ++ "\"",
            .probes = &[_][]const u8{"dbsecret"},
        },
    };

    const filler = [_][]const u8{ "alpha", "run", "42", "{", "\"", ":", ",", " ", "\u{4e2d}", "x" };

    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();

    var value_buf: [4 * 1024]u8 = undefined;
    var round: usize = 0;
    while (round < 2000) : (round += 1) {
        var len: usize = 0;
        for (0..random.intRangeAtMost(usize, 1, 6)) |_| {
            const word = filler[random.uintLessThan(usize, filler.len)];
            @memcpy(value_buf[len..][0..word.len], word);
            len += word.len;
        }
        const choice = planted[random.uintLessThan(usize, planted.len)];
        @memcpy(value_buf[len..][0..choice.secret.len], choice.secret);
        len += choice.secret.len;
        for (0..random.intRangeAtMost(usize, 1, 6)) |_| {
            const word = filler[random.uintLessThan(usize, filler.len)];
            @memcpy(value_buf[len..][0..word.len], word);
            len += word.len;
        }
        const value = value_buf[0..len];

        // Filler with no space next to the secret glues a preceding letter or
        // digit to it, and `maskSecrets` finds no token there even whole, so
        // only a value it masks says anything about where the cut may fall.
        const masked_value = try maskSecrets(arena, value);
        var maskable = true;
        for (choice.probes) |probe| {
            if (std.mem.find(u8, masked_value, probe) != null) maskable = false;
        }
        if (!maskable) {
            _ = arena_state.reset(.retain_capacity);
            continue;
        }

        const cut = random.intRangeAtMost(usize, 1, value.len - 1);
        const kept = value[0..secretSafePrefixLen(value, cut)];

        var tail = random.intRangeAtMost(usize, 0, value.len);
        while (tail > 0 and tail < value.len and (value[tail] & 0xc0) == 0x80) tail -= 1;
        const rest = value[secretSafeSuffixStart(value, tail)..];

        const masked_kept = try maskSecrets(arena, kept);
        const masked_rest = try maskSecrets(arena, rest);
        for (choice.probes) |probe| {
            try std.testing.expect(std.mem.find(u8, masked_kept, probe) == null);
            try std.testing.expect(std.mem.find(u8, masked_rest, probe) == null);
        }
        _ = arena_state.reset(.retain_capacity);
    }
}

/// Texts with a cut marker, and what `maskSecretsCutShort` makes of each. The
/// tests share them, so the collecting entry point is checked on the same
/// inputs.
const cut_short_cases = [_]struct { text: []const u8, masked: []const u8 }{
    .{
        .text = "sent to keeper · deploy with ghp_AAAAAAAAAAAA...",
        .masked = "sent to keeper · deploy with [redacted]...",
    },
    .{
        .text = "curl -H \"Authorization: Bearer abc...",
        .masked = "curl -H \"Authorization: Bearer [redacted]...",
    },
    // With a longer body the dots join the token, so `maskSecrets` masks
    // it whole, marker and all.
    .{
        .text = "curl -H \"Authorization: Bearer abcdefgh...",
        .masked = "curl -H \"Authorization: [redacted]",
    },
    .{
        .text = "clone https://admin:P\u{e4}ss...",
        .masked = "clone [redacted]",
    },
    .{ .text = "aws AKIA1234\u{2026} done", .masked = "aws [redacted]\u{2026} done" },
    .{
        .text = "key sk-proj-abc... and xoxb-12... end",
        .masked = "key [redacted]... and [redacted]... end",
    },
    .{ .text = "x ghp_AAAA........ y", .masked = "x [redacted]........ y" },
    .{ .text = "and so on...", .masked = "and so on..." },
    .{ .text = "see https://example.com/docs...", .masked = "see https://example.com/docs..." },
    .{ .text = "it costs 3.50...", .masked = "it costs 3.50..." },
    .{ .text = "ghp_ is a prefix", .masked = "ghp_ is a prefix" },
    .{ .text = "wait...", .masked = "wait..." },
    .{ .text = "", .masked = "" },
};

test "maskSecretsCutShort masks a secret a cut marker ends and leaves other text alone" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for (cut_short_cases) |case| {
        try std.testing.expectEqualStrings(case.masked, try maskSecretsCutShort(arena, case.text));
    }

    // A whole secret before a marker is masked by `maskSecrets` already.
    const whole = try maskSecretsCutShort(arena, "t ghp_" ++ repeat("A", 36) ++ "...");
    try std.testing.expect(std.mem.find(u8, whole, "AAAAAA") == null);

    // A long run of dots stays one cut marker, so the scan stays linear.
    const dots = "a " ++ repeat(".", 20000);
    try std.testing.expectEqualStrings(dots, try maskSecretsCutShort(arena, dots));

    // A long line of markers scans back no further than the marker before it.
    const long_a = try arena.alloc(u8, "a...".len * 50000);
    for (long_a, 0..) |*byte, index| byte.* = "a..."[index % "a...".len];
    const masked_a = try maskSecretsCutShort(arena, long_a);
    try std.testing.expect(std.mem.find(u8, masked_a, "[redacted]") == null);

    const long_partial = try arena.alloc(u8, "xsk-...".len * 30000);
    for (long_partial, 0..) |*byte, index| byte.* = "xsk-..."[index % "xsk-...".len];
    _ = try maskSecretsCutShort(arena, long_partial);
}

test "a key right after a terminal escape sequence is masked, whole or cut short" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const github = "ghp_" ++ repeat("A", 36);
    const whole_cases = [_]struct { text: []const u8, masked: []const u8 }{
        .{ .text = "Key \x1b[1m" ++ github ++ "\x1b[0m was rejected.", .masked = "Key \x1b[1m[redacted]\x1b[0m was rejected." },
        .{ .text = "\x1b[38;5;196msk-proj-abcdefghijklmnop\x1b[0m", .masked = "\x1b[38;5;196m[redacted]\x1b[0m" },
        .{ .text = "id \x1b[4mAKIA1234567890ABCDEF\x1b[24m", .masked = "id \x1b[4m[redacted]\x1b[24m" },
        .{ .text = "\u{9b}1m" ++ github, .masked = "\u{9b}1m[redacted]" },
        .{ .text = "\x1b(B" ++ github, .masked = "\x1b(B[redacted]" },
        .{ .text = "\x1b7" ++ github, .masked = "\x1b7[redacted]" },
        .{ .text = "\x1b(0" ++ github, .masked = "\x1b(0[redacted]" },
        .{ .text = "\x1b#8AKIA1234567890ABCDEF", .masked = "\x1b#8[redacted]" },
    };
    for (whole_cases) |case| {
        try std.testing.expectEqualStrings(case.masked, try maskSecrets(arena, case.text));
        try std.testing.expect(hasSecretToken(case.text));
    }

    const cut_cases = [_]struct { text: []const u8, masked: []const u8 }{
        .{ .text = "Key \x1b[1mghp_AnsiKey123456...\x1b[0m", .masked = "Key \x1b[1m[redacted]...\x1b[0m" },
        .{ .text = "\x1b[31;1mxoxb-12\u{2026}", .masked = "\x1b[31;1m[redacted]\u{2026}" },
        .{ .text = "\x1b(Bsk-proj-abc...", .masked = "\x1b(B[redacted]..." },
        .{ .text = "\x1b(0sk-proj-abc...", .masked = "\x1b(0[redacted]..." },
    };
    for (cut_cases) |case| {
        try std.testing.expectEqualStrings(case.masked, try maskSecretsCutShort(arena, case.text));
    }

    // A long run of digits, which can sit inside a control sequence but
    // cannot end one, is walked once, not once for each start in it.
    const digits = try arena.alloc(u8, 400_000);
    @memset(digits, '1');
    try std.testing.expectEqualStrings(digits, try maskSecretsCutShort(arena, digits));
    const styled = try std.mem.concat(arena, u8, &.{ "\x1b[", digits, "m", github });
    try std.testing.expect(std.mem.endsWith(u8, try maskSecrets(arena, styled), "m[redacted]"));
    // So is a long run of intermediate bytes before digits.
    const spaces = try arena.alloc(u8, 400_000);
    @memset(spaces, ' ');
    const spaced = try std.mem.concat(arena, u8, &.{ spaces, digits });
    try std.testing.expectEqualStrings(spaced, try maskSecretsCutShort(arena, spaced));
    const designated = try std.mem.concat(arena, u8, &.{ "\x1b", spaces, "0", github });
    try std.testing.expect(std.mem.endsWith(u8, try maskSecrets(arena, designated), " 0[redacted]"));

    // A token that runs into the name of a sensitive assignment is masked
    // with the assignment's value, which is not token-shaped.
    for ([_][]const u8{
        "\x1b[1mBearer OPENAI_API_KEY=opaque/secret+value\x1b[0m",
        "curl -H Bearer OPENAI_API_KEY=opaque/secret+value",
        "\x1b[1mAIza" ++ repeat("X", 12) ++ "_API_KEY=opaque/secret+value",
        "sk-proj-abcdefghijklmnopOPENAI_API_KEY=opaque/secret+value",
        "\x1b[1mBearer OPENAI_API_KEY=\"opaque secret+value\"\x1b[0m",
        "\x1b[1mBearer OPENAI_API_KEY='opaque secret+value'",
        "\x1b[1mBearer OPENAI_API_KEY=opaque/secret+value...",
        "\x1b[1mBearer MY_TOKEN_X=opaque/secret+value",
        "\x1b[1mghp_" ++ repeat("A", 36) ++ "_API_KEY=opaque/secret+value",
        "\x1b[31m\x1b[1mBearer x.OPENAI_API_KEY=opaque/secret+value",
        "{\"q\":\"\x1b[1mBearer OPENAI_API_KEY=opaque/secret+value\"}",
        "{\"q\":\"\x1b[1mBearer OPENAI_API_KEY=opaque/secret+value\\u001b[0m and more\"}",
    }) |text| {
        for ([_][]const u8{ try maskSecrets(arena, text), try maskSecretsCutShort(arena, text) }) |masked| {
            try std.testing.expect(std.mem.find(u8, masked, "opaque") == null);
            try std.testing.expect(std.mem.find(u8, masked, "secret+value") == null);
            try std.testing.expect(std.mem.find(u8, masked, "abcdefghijklmnop") == null);
        }
    }

    // A key start inside a word is still not a key, escape or not.
    for ([_][]const u8{ "Xghp_AnsiKey123456...", "[1mghp_AnsiKey123456...", "\x1b[1mXghp_AnsiKey123456..." }) |text| {
        try std.testing.expectEqualStrings(text, try maskSecretsCutShort(arena, text));
    }
}

test "a secret assignment, a password, or a cookie right after a terminal escape sequence is masked" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const u8{
        "A=\x1b[1mDATABASE_URL=postgres://u:topsecret@h/db\x1b[0m",
        "B=\x1b[1mpasswd=topsecret\x1b[0m",
        "\x1b(Bpasswd=topsecret",
        "{\"e\":\"\\u001b[1mpasswd=topsecret\\u001b[0m\"}",
        "\x1b[1mpassword: topsecret",
        "\x1b[1mCookie: sid=topsecret",
    }) |text| {
        for ([_][]const u8{ try maskSecrets(arena, text), try maskSecretsCutShort(arena, text) }) |masked| {
            try std.testing.expect(std.mem.find(u8, masked, "topsecret") == null);
        }
    }

    // A key name inside a word is still not a key name, escape or not.
    const inside = "\x1b[1mXpasswd=shown";
    try std.testing.expectEqualStrings(inside, try maskSecretsCutShort(arena, inside));
}

test "a password field after a C1 CSI that a JSON string spells is masked" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const u8{
        "{\"e\":\"\\u009b1mpassword: topsecret\"}",
        "{\"e\":\"\\u009B1mpassword: topsecret\\u009b0m\"}",
        "{\"e\":\"\\u009b1m\\u009b31mpassword: topsecret\"}",
    }) |text| {
        for ([_][]const u8{ try maskSecrets(arena, text), try maskSecretsCutShort(arena, text) }) |masked| {
            try std.testing.expect(std.mem.find(u8, masked, "topsecret") == null);
        }
    }

    // Another character past ASCII before the key is text, so the key is in
    // the middle of the line.
    const other = "{\"e\":\"\\u00e91mpassword: shown here\"}";
    try std.testing.expectEqualStrings(other, try maskSecretsCutShort(arena, other));
}

test "a password flag or a netrc password right after a terminal escape sequence is masked" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const u8{
        "psql \x1b[1m--password topsecret",
        "\x1b[1m--passwd topsecret\x1b[0m",
        "{\"e\":\"psql \\u001b[1m--password topsecret\"}",
        "{\"e\":\"psql \\u009b1m--password topsecret\"}",
        "\x1b[1mpassword topsecret",
        "machine h login u \x1b[1mpassword topsecret",
        "{\"e\":\"\\u001b[1mpassword topsecret\"}",
        "{\"e\":\"\\u009b1mpassword topsecret\"}",
    }) |text| {
        for ([_][]const u8{ try maskSecrets(arena, text), try maskSecretsCutShort(arena, text) }) |masked| {
            try std.testing.expect(std.mem.find(u8, masked, "topsecret") == null);
        }
    }

    // A flag or a keyword inside a word is still text, escape or not.
    for ([_][]const u8{ "\x1b[1mX--password shown", "\x1b[1mXpassword shown" }) |text| {
        try std.testing.expectEqualStrings(text, try maskSecretsCutShort(arena, text));
    }
}

test "a terminal escape sequence ends at its final byte, and a letter's last byte ends none" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // `ESC 7` and `ESC ( 0` end at `7` and `0`, so the `X` after them is
    // text. `ś`, `Û`, `ě`, and `‛` end in 0x9b, a UTF-8 continuation byte
    // there, not C1 CSI.
    const github = "ghp_" ++ repeat("A", 36);
    for ([_][]const u8{ "\x1b7X", "\x1b(0X", "\\x1b7X", "śX", "ÛX", "ěX", "\u{201b}X" }) |lead| {
        const cut = try std.mem.concat(arena, u8, &.{ lead, "ghp_AnsiKey123456..." });
        try std.testing.expectEqualStrings(cut, try maskSecretsCutShort(arena, cut));
        const whole = try std.mem.concat(arena, u8, &.{ lead, github });
        try std.testing.expectEqualStrings(whole, try maskSecrets(arena, whole));
        try std.testing.expect(!hasSecretToken(whole));
    }

    // C1 CSI, alone after ASCII or at the start, or in its UTF-8 form,
    // still starts a control sequence.
    for ([_][]const u8{ "\x9b1m", "a \x9b1m", "\u{9b}1m", "ś\u{9b}1m" }) |lead| {
        const whole = try std.mem.concat(arena, u8, &.{ lead, github });
        const masked = try std.mem.concat(arena, u8, &.{ lead, "[redacted]" });
        try std.testing.expectEqualStrings(masked, try maskSecrets(arena, whole));
    }
}

test "a token that runs into a quoted sensitive assignment is masked through the rest of its shell word" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const u8{
        "echo ok\nBearer OPENAI_API_KEY='part1'part2_leaked",
        "echo ok\nBearer OPENAI_API_KEY=\"part1\"part2_leaked",
        "echo ok\nOPENAI_API_KEY='part1'part2_leaked",
    }) |text| {
        const masked = try maskToolSecrets(arena, text);
        try std.testing.expect(std.mem.find(u8, masked, "part1") == null);
        try std.testing.expect(std.mem.find(u8, masked, "part2_leaked") == null);
        try std.testing.expect(std.mem.startsWith(u8, masked, "echo ok\n"));
    }
}

test "an AWS access key that runs into a sensitive assignment is masked through its value" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const u8{
        "AKIATOKEN12345678901=opaque/secret",
        "\x1b[1mAKIATOKEN12345678901=opaque/secret\x1b[0m",
    }) |text| {
        for ([_][]const u8{ try maskSecrets(arena, text), try maskSecretsCutShort(arena, text) }) |masked| {
            try std.testing.expect(std.mem.find(u8, masked, "opaque") == null);
        }
    }
}

test "an assignment value that ends in a nested assignment's name is masked through its quoted value" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings("curl -H [redacted]\" done", try maskSecrets(arena, "curl -H Bearer OPENAI_API_KEY=PASSWORD=\"opaque secret+value\" done"));
    try std.testing.expectEqualStrings("env OPENAI_API_KEY=[redacted]' done", try maskSecrets(arena, "env OPENAI_API_KEY=MY_TOKEN='opaque secret+value' done"));
    try std.testing.expectEqualStrings("env OPENAI_API_KEY=[redacted]\" done", try maskSecrets(arena, "env OPENAI_API_KEY=x=\"opaque secret+value\" done"));

    for ([_][]const u8{
        "Bearer OPENAI_API_KEY=PASSWORD=\"opaque secret+value\"",
        "Bearer OPENAI_API_KEY=MY_TOKEN='opaque secret+value'",
        "\x1b[1mBearer OPENAI_API_KEY=PASSWORD=\"opaque secret+value\"\x1b[0m",
        "Bearer OPENAI_API_KEY=A_TOKEN=PASSWORD=\"opaque secret+value\"",
        "ghp_" ++ repeat("A", 36) ++ "_API_KEY=PASSWORD=\"opaque secret+value\"",
        "OPENAI_API_KEY=PASSWORD=\"opaque secret+value\" after",
        "Bearer OPENAI_API_KEY=PASSWORD=\"opaque secret+value...",
        // The inner name need not name a secret: the quoted part is still
        // the outer value's.
        "OPENAI_API_KEY=x=\"opaque secret+value\" after",
        "Bearer OPENAI_API_KEY=x=\"opaque secret+value\"",
        "OPENAI_API_KEY=MY_TOKEN=x='opaque secret+value'",
        "Bearer OPENAI_API_KEY=x=y=\"opaque secret+value\"",
        "\x1b[1mBearer OPENAI_API_KEY=x='opaque secret+value'\x1b[0m",
        // A quoted value can hold a field whose own value holds the quote.
        "OPENAI_API_KEY=MY_TOKEN='{\"password\":\"it's opaque secret+value\"}'",
        "OPENAI_API_KEY=x='{\"password\":\"it's opaque secret+value\"}'",
        "Bearer OPENAI_API_KEY=x='{\"password\":\"it's opaque secret+value\"}'",
        "Bearer OPENAI_API_KEY=MY_TOKEN='{\"password\":\"it's opaque secret+value\"}'",
        "MY_TOKEN='{\"password\":\"it's opaque secret+value\"}'",
        "OPENAI_API_KEY=MY_TOKEN='{\"password\":\"it'\\''s opaque secret+value\"}'",
    }) |text| {
        for ([_][]const u8{ try maskSecrets(arena, text), try maskSecretsCutShort(arena, text) }) |masked| {
            try std.testing.expect(std.mem.find(u8, masked, "opaque") == null);
            try std.testing.expect(std.mem.find(u8, masked, "secret+value") == null);
        }
    }

    // A long run of names that ends in a quoted part costs time in
    // proportion to its length: its cover runs out of budget and masks to the
    // end instead of reading the run again for each name.
    const names = try arena.alloc(u8, 6 * 100_000);
    for (0..100_000) |i| @memcpy(names[6 * i ..][0..6], "TOKEN=");
    const chain = try std.mem.concat(arena, u8, &.{ names, "x=\"opaque secret+value\" after" });
    for ([_][]const u8{ try maskSecrets(arena, chain), try maskSecretsCutShort(arena, chain) }) |masked| {
        try std.testing.expect(std.mem.find(u8, masked, "opaque") == null);
    }

    // So does a long line of cookie headers, each of whose values runs to
    // the line's end, also when the line ends in a long run of spaces that
    // each value reads but does not hold.
    const headers = try arena.alloc(u8, 12 * 50_000 + 600_000);
    for (0..50_000) |i| @memcpy(headers[12 * i ..][0..12], "Cookie: a=b ");
    @memset(headers[12 * 50_000 ..], ' ');
    for ([_][]const u8{ try maskSecrets(arena, headers), try maskSecretsCutShort(arena, headers) }) |masked| {
        try std.testing.expect(std.mem.startsWith(u8, masked, "Cookie: [redacted]"));
        try std.testing.expect(std.mem.find(u8, masked, "a=b") == null);
    }

    // A cookie inside a quoted value can end at the quote that opens a later
    // password's value; that password is masked too.
    for ([_][]const u8{
        "MY_TOKEN='Cookie: \"sid=abc' PASSWORD=\"opaque secret+value\"",
        "Bearer OPENAI_API_KEY=x='Cookie: \"sid=abc' PASSWORD=\"opaque secret+value\"",
    }) |text| {
        for ([_][]const u8{ try maskSecrets(arena, text), try maskSecretsCutShort(arena, text) }) |masked| {
            try std.testing.expect(std.mem.find(u8, masked, "opaque") == null);
            try std.testing.expect(std.mem.find(u8, masked, "secret+value") == null);
        }
    }

    // An empty quoted value holds nothing, and the text after it stays.
    try std.testing.expectEqualStrings("OPENAI_API_KEY=[redacted]\"\" after", try maskSecrets(arena, "OPENAI_API_KEY=PASSWORD=\"\" after"));
}

test "a cover reads the fields inside a secret's value with the string and line around them" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A field inside a quoted value ends at that value's closing quote, so
    // the text after it stays. A `cookie:` that starts a URL's user or an
    // unquoted value is not a header, so it does not run to the line's end.
    for ([_][2][]const u8{
        .{ "MY_TOKEN='--password foo' echo hello", "MY_TOKEN='[redacted]' echo hello" },
        .{ "MY_TOKEN='Cookie: sid=abc' echo hello", "MY_TOKEN='[redacted]' echo hello" },
        .{ "MY_TOKEN='--password foo' echo hello\nsecond line", "MY_TOKEN='[redacted]' echo hello\nsecond line" },
        .{ "MY_TOKEN='Cookie: sid=abc' echo hello\nsecond line", "MY_TOKEN='[redacted]' echo hello\nsecond line" },
        .{ "{\"cmd\":\"env MY_TOKEN='Cookie: sid=abc' && echo done\"}", "{\"cmd\":\"env MY_TOKEN='[redacted]' && echo done\"}" },
        .{ "curl https://cookie:a=b@example.com/api --verbose", "curl https://[redacted]@example.com/api --verbose" },
        .{ "env API_KEY=cookie:a=b echo done", "env API_KEY=[redacted] echo done" },
        // The quote that closes the value opens no value of a key right
        // before it.
        .{ "MY_TOKEN='TOKEN=' echo hello", "MY_TOKEN='[redacted]' echo hello" },
        .{ "MY_TOKEN='mysql -pTOKEN=' echo hello", "MY_TOKEN='[redacted]' echo hello" },
        .{ "MY_TOKEN='TOKEN=cookie:-px=' echo hello", "MY_TOKEN='[redacted]' echo hello" },
    }) |case| {
        try std.testing.expectEqualStrings(case[1], try maskSecrets(arena, case[0]));
        try std.testing.expectEqualStrings(case[1], try maskSecretsCutShort(arena, case[0]));
        try std.testing.expectEqualStrings(case[1], try maskToolSecrets(arena, case[0]));
    }

    // A field that its line's start or command names is found inside a
    // quoted value on that line too, and its own quoted value is masked
    // whole, past the `'` of `it's`.
    for ([_][]const u8{
        "MY_TOKEN='mysql -p\"it's opaque secret+value\"'",
        "MY_TOKEN='password: \"it's opaque secret+value\"'",
        "MY_TOKEN='machine h login u password \"it's opaque secret+value\"'",
        "MY_TOKEN='TOKEN=\"it's opaque secret+value\"'",
        // A URL's credentials end at their `@`, not at a quote, so they run
        // on past the `'` of a shell-escaped apostrophe.
        "MY_TOKEN='https://user:opaque'\\''secret+value@example.com/api' done",
        // The bare `"` that ends an escaped `\"` value can also open the next
        // key's value, so that key is masked with it.
        "TOKEN=\\\"abc API_KEY=\"opaque secret+value\" done",
        // A word right after the closing quote can be a value that the quote
        // opens.
        "MY_TOKEN='abc TOKEN='opaque secret+value'",
        // The `Cookie` of a `Set-Cookie` header starts a field after its `-`.
        "password: \"abc Set-Cookie: \"sid=opaque secret+value\"",
    }) |text| {
        for ([_][]const u8{ try maskSecrets(arena, text), try maskSecretsCutShort(arena, text), try maskToolSecrets(arena, text) }) |masked| {
            try std.testing.expect(std.mem.find(u8, masked, "opaque") == null);
            try std.testing.expect(std.mem.find(u8, masked, "secret+value") == null);
        }
    }

    // A shell joins the word right after a value's closing quote to the
    // value, as the escaped apostrophe and the reopened part of `'a'\''b'`,
    // so that word is masked too, and the text after it stays.
    for ([_][2][]const u8{
        .{ "SECRET_HEADER='Cookie: sid=abc'\\''opaque secret+value' done", " done" },
        .{ "MY_TOKEN='abc'\\''opaque secret+value' done", " done" },
        .{ "MY_TOKEN='abc'\"opaque secret+value\" done", " done" },
        // A key in the joined part is read at each byte, as the scan reads
        // one, also the `t` of a `\t` that the cover reads as a tab.
        .{ "MY_TOKEN='abc'\"x\\token=\"opaque|secret+value\" done", " done" },
        // A key inside the value whose own value grows the cover to the
        // joined part's opening quote still leaves that part to the cover.
        .{ "MY_TOKEN='a\\token=\"b'\"opaque secret+value\" done", " done" },
        .{ "{\"cmd\":\"env SECRET_HEADER='Cookie: sid=abc'\\\\''opaque secret+value' && echo done\"}", " && echo done\"}" },
    }) |case| {
        const text = case[0];
        for ([_][]const u8{ try maskSecrets(arena, text), try maskSecretsCutShort(arena, text), try maskToolSecrets(arena, text) }) |masked| {
            try std.testing.expect(std.mem.find(u8, masked, "opaque") == null);
            try std.testing.expect(std.mem.find(u8, masked, "secret+value") == null);
            try std.testing.expect(std.mem.endsWith(u8, masked, case[1]));
        }
    }
}

test "a cover that grows a value across an inner field's quote makes the collected values inexact" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var grown: SecretValues = .{};
    try grown.collect(arena, "MY_TOKEN='{\"password\":\"it's opaque secret+value\"}'");
    try std.testing.expect(grown.inexact);

    var kept: SecretValues = .{};
    try kept.collect(arena, "MY_TOKEN='opaque secret+value' done");
    try std.testing.expect(!kept.inexact);
}

test "a cover pays for each key inside the value that reads the closing quote as its own" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Each `TOKEN=` reads the run after it up to the value's closing quote,
    // which it takes as its own. Each read pays, so a long run spends the
    // budget and the cover masks to its segment's end instead of reading the
    // run again for each name.
    const names = try arena.alloc(u8, 6 * 100_000);
    for (0..100_000) |i| @memcpy(names[6 * i ..][0..6], "TOKEN=");
    const text = try std.mem.concat(arena, u8, &.{ "MY_TOKEN='", names, "' after" });
    const span = findSecretSpan(text, 0).?;
    try std.testing.expect(span.inexact);
    try std.testing.expectEqual(text.len, span.prefix_end + span.value_len);
    for ([_][]const u8{ try maskSecrets(arena, text), try maskSecretsCutShort(arena, text) }) |masked| {
        try std.testing.expectEqualStrings("MY_TOKEN='[redacted]", masked);
    }
}

test "a cover's reads pay for each run of backslashes they step over" {
    const run = repeat("\\", 4096);
    const budget = 1024;

    // A `Cookie:` value in a `'` string that a run of backslashes and the
    // string's closing quote end.
    {
        const text = "'Cookie: a=b" ++ run ++ "' done";
        var work: usize = budget;
        var seg: Segment = .plain(text);
        seg.work = &work;
        const span = matchesCookieHeader(.{ .seg = seg, .at = 1, .prev = '\'', .line_start = 0, .command_start = 0 }).?;
        try std.testing.expect(span.inexact);
        try std.testing.expectEqual(text.len, span.prefix_end + span.value_len);
    }

    // A shell word that steps over an escaped run, an escaped quote, or a
    // run before the quote that closes its string.
    const ShellCase = struct { text: []const u8, open: ?OpenQuote };
    for ([_]ShellCase{
        .{ .text = "a" ++ run ++ " b", .open = null },
        .{ .text = "a" ++ run ++ "\\\" b", .open = null },
        .{ .text = "a" ++ run ++ "' b", .open = .{ .begin = 0, .char = '\'' } },
    }) |case| {
        var work: usize = budget;
        var seg: Segment = .plain(case.text);
        seg.work = &work;
        const word = readShellWord(seg, 0, case.open, null);
        try std.testing.expect(word.inexact);
        try std.testing.expectEqual(case.text.len, word.end);
    }

    // An unquoted value that steps over a run or an escaped quote.
    for ([_][]const u8{ "a" ++ run ++ " b", "a" ++ run ++ "\\\" b" }) |text| {
        var work: usize = budget;
        var seg: Segment = .plain(text);
        seg.work = &work;
        const end = unquotedValueEnd(seg, 0, false);
        try std.testing.expect(end.inexact);
        try std.testing.expectEqual(text.len, end.end);
    }
}

test "a secret inside a value is read only within its string, and one whose value runs on is masked after a break" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A URL inside a value in a JSON string ends in that string: the `@` of
    // a later string does not make it a URL's credentials.
    try std.testing.expectEqualStrings(
        "{\"cmd\":\"TOKEN='[redacted]'x\",\"note\":\"me@example.com\"}",
        try maskSecrets(arena, "{\"cmd\":\"TOKEN='https://u:pw'x\",\"note\":\"me@example.com\"}"),
    );

    // An assignment inside another assignment's quoted value, whose own
    // value ends in `=` right before a quote, runs on through that quoted
    // part, past the value it is in.
    const tail = "x\nA_TOKEN=C_TOKEN='B_TOKEN=x=\"opaque secret' value\" done";
    for ([_][]const u8{ try secretTails(arena, tail, null), try maskSecrets(arena, tail), try maskToolSecrets(arena, tail) }) |masked| {
        try std.testing.expect(std.mem.find(u8, masked, "opaque") == null);
        try std.testing.expect(std.mem.find(u8, masked, " value") == null);
        try std.testing.expect(std.mem.endsWith(u8, masked, "\" done"));
    }
}

test "an assignment value in a JSON string that an escaped quote opens is masked to its closing escaped quote" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][2][]const u8{
        .{ "{\"cmd\":\"env OPENAI_API_KEY=PASSWORD=\\\"opaque secret+value\\\" done\"}", "{\"cmd\":\"env OPENAI_API_KEY=[redacted]\\\" done\"}" },
        .{ "{\"cmd\":\"env OPENAI_API_KEY=\\\"opaque secret+value\\\" done\"}", "{\"cmd\":\"env OPENAI_API_KEY=\\\"[redacted]\\\" done\"}" },
        // A bare `"`, the end of the JSON string, ends a value that its
        // escaped quote leaves open.
        .{ "{\"cmd\":\"env OPENAI_API_KEY=\\\"opaque secret+value\",\"n\":1}", "{\"cmd\":\"env OPENAI_API_KEY=\\\"[redacted]\",\"n\":1}" },
    }) |case| {
        try std.testing.expectEqualStrings(case[1], try maskSecrets(arena, case[0]));
        for ([_][]const u8{ try maskSecretsCutShort(arena, case[0]), try maskToolSecrets(arena, case[0]) }) |masked| {
            try std.testing.expect(std.mem.find(u8, masked, "opaque") == null);
            try std.testing.expect(std.mem.find(u8, masked, "secret+value") == null);
            try std.testing.expect(try std.json.validate(arena, masked));
        }
    }

    // A shell variable in escaped quotes names a secret but holds none.
    const reference = "{\"cmd\":\"AI_GATEWAY_API_KEY=\\\"$key\\\" run\",\"next\":\"TOKEN=\\\"${KEY}\\\"\\n\"}";
    try std.testing.expectEqualStrings(reference, try maskSecrets(arena, reference));
}

/// Room for one `secret_cover` fuzz input.
const cover_input_capacity = 128;
/// Room for every allocation that one `secret_cover` input makes.
const cover_arena_bytes = 64 * 1024;
/// The pieces that a `secret_cover` input lays out in a quoted value: the
/// starts of fields, keys, and URLs, and the bytes around them. None holds a
/// quote, a backslash, or a line break, so the value's own closing quote is
/// the only quote after its start.
const cover_pieces = [_][]const u8{
    "--password ",        "--passwd ", "Cookie: ", "cookie:",  "Set-Cookie: ",            "mysql ", "-p",      "password: ",
    "machine h login u ", "password ", "TOKEN=",   "api_key=", "https://",                "u:pw@h", "Bearer ", "a=b",
    "sid",                "x",         " ",        "=",        ":",                       "/",      "@",       ";",
    "-",                  "{",         "}",        ",",        "ghp_" ++ repeat("A", 36),
};

/// Checks a secret's cover against the scan on fuzzed text. The first byte
/// picks a JSON tool call or plain text, and each further byte one of
/// `cover_pieces`, laid out in a quoted value. The text holds that value as a
/// secret assignment's and, in a second text, as a plain one's. The secret
/// value is masked, and where the scan keeps the text after the plain value,
/// the secret one keeps it too: a field inside the value is read with the
/// string and line around it, as the scan reads it.
fn fuzzSecretCover(_: void, smith: *std.testing.Smith) !void {
    var input_buf: [cover_input_capacity]u8 = undefined;
    var input: PieceFuzzInput = .{ .bytes = input_buf[0..smith.slice(&input_buf)] };
    var storage: [cover_arena_bytes]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&storage);
    const arena = fba.allocator();

    const json = input.next() & 1 == 1;
    var value: std.ArrayList(u8) = .empty;
    while (input.at < input.bytes.len) try value.appendSlice(arena, cover_pieces[input.pick(cover_pieces.len)]);
    if (value.items.len == 0) try value.append(arena, 'x');
    const head = if (json) "{\"cmd\":\"env " else "";
    const tail = if (json) "' && echo done\"}" else "' echo done\nsecond line";
    const secret = try std.mem.concat(arena, u8, &.{ head, "MY_TOKEN='", value.items, tail });
    const plain = try std.mem.concat(arena, u8, &.{ head, "MY_PLAIN='", value.items, tail });

    const masked = try maskSecrets(arena, secret);
    try std.testing.expect(std.mem.startsWith(u8, masked, try std.mem.concat(arena, u8, &.{ head, "MY_TOKEN='", redaction_marker })));
    if (std.mem.endsWith(u8, try maskSecrets(arena, plain), tail)) try std.testing.expect(std.mem.endsWith(u8, masked, tail));
    if (json) try std.testing.expect(try std.json.validate(arena, masked));
}

test "a secret's cover keeps the text after its quoted value wherever the scan keeps it, on fuzzed values" {
    try std.testing.fuzz({}, fuzzSecretCover, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            // --password x
            "\x00\x00\x11",
            // Cookie: a=b, in a JSON string
            "\x01\x02\x0f",
            // https://cookie:a=b@x
            "\x00\x0c\x03\x0f\x16\x11",
            // mysql -px TOKEN=x
            "\x00\x05\x06\x11\x12\x0a\x11",
            // machine h login u password x
            "\x01\x08\x09\x11",
        }) ++ @import("fuzz_corpus").secret_cover.*),
    });
}

test "every saved input of the secret_cover fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").secret_cover, cover_input_capacity);
}

test "maskSecretsCutShortCollect matches maskSecretsCutShort and collects each whole value in order" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for (cut_short_cases) |case| {
        var values: SecretValues = .{};
        try std.testing.expectEqualStrings(
            try maskSecretsCutShort(arena, case.text),
            try maskSecretsCutShortWith(arena, case.text, &values, true),
        );
    }

    const token = "ghp_" ++ repeat("A", 36);
    const assignment = "hunter2hunter2";
    const bearer = "Bearer " ++ repeat("B", 20);
    const text = "push " ++ token ++ " then API_KEY=" ++ assignment ++ " and Authorization: " ++ bearer ++ " done";
    var values: SecretValues = .{};
    const masked = try maskSecretsCutShortWith(arena, text, &values, true);
    try std.testing.expectEqualStrings(
        "push [redacted] then API_KEY=[redacted] and Authorization: [redacted] done",
        masked,
    );
    // The Bearer value is kept whole, and so is its token after the prefix.
    try std.testing.expectEqual(@as(usize, 4), values.values.items.len);
    try std.testing.expectEqualStrings(token, values.values.items[0]);
    try std.testing.expectEqualStrings(assignment, values.values.items[1]);
    try std.testing.expectEqualStrings(bearer, values.values.items[2]);
    try std.testing.expectEqualStrings(repeat("B", 20), values.values.items[3]);
}

test "SecretValues notes a quoted value whose closing quote is past the search's bound" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const long = "psql --password \"" ++ repeat("q", max_field_line_bytes + 100) ++ "\" -h db";
    var far: SecretValues = .{};
    try far.collect(arena, long);
    try std.testing.expect(far.inexact);
    var masked: SecretValues = .{};
    _ = try maskSecretsCutShortWith(arena, long, &masked, true);
    try std.testing.expect(masked.inexact);
    // A closing quote within the bound, and a value that a cut ends within
    // it, leave the set exact.
    for ([_][]const u8{
        "psql --password \"" ++ repeat("q", max_field_line_bytes - 100) ++ "\" -h db",
        "psql --password \"" ++ repeat("q", 100),
        "psql --password S3cretValue -h db",
    }) |input| {
        var near: SecretValues = .{};
        try near.collect(arena, input);
        try std.testing.expect(near.values.items.len > 0);
        try std.testing.expect(!near.inexact);
    }
}

test "SecretValues keeps a repeated value once" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var values: SecretValues = .{};
    try values.put(arena, "ghp_" ++ repeat("A", 36));
    try values.put(arena, "ghp_" ++ repeat("A", 36));
    try std.testing.expectEqual(@as(usize, 1), values.values.items.len);
    try std.testing.expectEqual(@as(usize, 1), values.seen.count());
    try std.testing.expect(!values.overflow);
}

test "SecretValues sets overflow past max_values and keeps no more" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var values: SecretValues = .{};
    for (0..SecretValues.max_values + 1) |index| {
        try values.put(arena, try arena.print("token-{d}", .{index}));
    }
    try std.testing.expect(values.overflow);
    try std.testing.expectEqual(@as(usize, SecretValues.max_values), values.values.items.len);
    try std.testing.expectEqual(@as(usize, SecretValues.max_values), values.seen.count());

    // Once overflowed, a kept value is still a no-op and a new one is not kept.
    try values.put(arena, "token-0");
    try values.put(arena, "token-late");
    try std.testing.expectEqual(@as(usize, SecretValues.max_values), values.values.items.len);
}

test "SecretValues collect puts each secret value of a text in order and none for plain text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const token = "ghp_" ++ repeat("A", 36);
    const assignment = "hunter2hunter2";
    const bearer = "Bearer " ++ repeat("B", 20);
    const text = "push " ++ token ++ " then API_KEY=" ++ assignment ++ " and Authorization: " ++ bearer ++ " done";
    var values: SecretValues = .{};
    try values.collect(arena, text);
    try std.testing.expectEqual(@as(usize, 4), values.values.items.len);
    try std.testing.expectEqualStrings(token, values.values.items[0]);
    try std.testing.expectEqualStrings(assignment, values.values.items[1]);
    try std.testing.expectEqualStrings(bearer, values.values.items[2]);
    try std.testing.expectEqualStrings(repeat("B", 20), values.values.items[3]);

    var none: SecretValues = .{};
    try none.collect(arena, "ordinary words, and a token mention without a value");
    try std.testing.expectEqual(@as(usize, 0), none.values.items.len);
}

/// `maskSecretPieces` with a full compare budget, for tests that do not test the budget.
fn maskPieces(arena: std.mem.Allocator, row: []const u8, values: []const []const u8) ![]const u8 {
    var budget: usize = max_piece_compare_bytes;
    return maskSecretPieces(arena, row, values, &budget);
}

/// Expects `maskSecretPieces` to turn `row` into `expected` for `values`.
fn expectSecretPieces(expected: []const u8, row: []const u8, values: []const []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectEqualStrings(expected, try maskPieces(arena_state.allocator(), row, values));
}

test "maskSecretPieces returns the row itself when no value is known" {
    const token = "ghp_" ++ repeat("A", 40);
    const row: []const u8 = "  ghp_AAAAAAAAAAAA";
    const unchanged = try maskPieces(std.testing.allocator, row, &[_][]const u8{});
    try std.testing.expect(unchanged.ptr == row.ptr);

    const empty: []const u8 = "";
    const empty_out = try maskPieces(std.testing.allocator, empty, &[_][]const u8{token});
    try std.testing.expect(empty_out.ptr == empty.ptr);
}

test "maskSecretPieces masks a row end that starts a value and keeps the text before it" {
    const values = [_][]const u8{"ghp_" ++ repeat("A", 40)};
    try expectSecretPieces("token: [redacted]", "token: " ++ "ghp_" ++ repeat("A", 8), &values);
    // The longest end that starts a value is masked; the `x` before it stays.
    try expectSecretPieces("token: x[redacted]", "token: xghp_" ++ repeat("A", 8), &values);
}

test "maskSecretPieces masks a value's tail after a gutter and keeps the words after it" {
    const values = [_][]const u8{"ghp_" ++ repeat("A", 40)};
    try expectSecretPieces("  [redacted] here.", "  " ++ repeat("A", 10) ++ " here.", &values);
}

test "maskSecretPieces masks a row that is a whole middle piece of a value" {
    const values = [_][]const u8{"ghp_" ++ repeat("A", 40)};
    try expectSecretPieces("[redacted]", repeat("A", 20), &values);
}

test "maskSecretPieces masks pieces across table rows with box-drawing and ASCII borders" {
    const values = [_][]const u8{"ghp_" ++ repeat("A", 40)};
    // The first row holds the value's start, and the next row a middle piece.
    try expectSecretPieces("│ [redacted]   │", "│ ghp_" ++ repeat("A", 8) ++ "   │", &values);
    try expectSecretPieces("│ [redacted]  │", "│ " ++ repeat("A", 20) ++ "  │", &values);
    try expectSecretPieces("| [redacted]   |", "| ghp_" ++ repeat("A", 8) ++ "   |", &values);
    try expectSecretPieces("| [redacted]  |", "| " ++ repeat("A", 20) ++ "  |", &values);
}

test "maskSecretPieces masks pieces in the columns of a borderless table" {
    // A borderless grid puts two spaces between columns, so a piece of a value
    // can sit between other columns' words on the same row.
    const middle = [_][]const u8{"ghp_AbCdEfGhIjKlMnOpQrStUvWxYz0123456789"};
    try expectSecretPieces("  staging-   ghp_              us-east-", "  staging-   ghp_              us-east-", &middle);
    try expectSecretPieces("  api-v1-    [redacted]  1-prod-", "  api-v1-    AbCdEfGhIjKlMnOp  1-prod-", &middle);
    try expectSecretPieces("  alpha-     [redacted]  az1-blue", "  alpha-     QrStUvWxYz012345  az1-blue", &middle);
    try expectSecretPieces("  beta       [redacted]", "  beta       6789", &middle);

    const two = [_][]const u8{"ghp_TwoColSecret2222222XyZ9876543210abcdEF"};
    // The value in the first of two columns.
    try expectSecretPieces("  ghp_                 us-east-1-", "  ghp_                 us-east-1-", &two);
    try expectSecretPieces("  [redacted]  prod-alpha-", "  TwoColSecret2222222  prod-alpha-", &two);
    try expectSecretPieces("  [redacted]  beta", "  XyZ9876543210abcdEF  beta", &two);
    // The value in the second of two columns.
    try expectSecretPieces("  us-east-1-   ghp_", "  us-east-1-   ghp_", &two);
    try expectSecretPieces("  prod-alpha-  [redacted]", "  prod-alpha-  TwoColSecret2222222", &two);
    try expectSecretPieces("  beta         [redacted]", "  beta         XyZ9876543210abcdEF", &two);
}

test "maskSecretPieces leaves the words of a borderless table alone while a value is present" {
    const values = [_][]const u8{"ghp_AbCdEfGhIjKlMnOpQrStUvWxYz0123456789"};
    const row: []const u8 = "  Rank  Sev  Failure mode     Exact gap  Prior art";
    const out = try maskPieces(std.testing.allocator, row, &values);
    try std.testing.expect(out.ptr == row.ptr);
}

test "maskSecretPieces leaves ordinary words alone while a value is present" {
    const values = [_][]const u8{"ghp_" ++ repeat("A", 40)};
    const row: []const u8 = "the quick brown fox jumps over the lazy dog";
    const out = try maskPieces(std.testing.allocator, row, &values);
    try std.testing.expect(out.ptr == row.ptr);
}

test "maskSecretPieces leaves one- and two-byte pieces alone and masks three-byte and four-byte ones" {
    const values = [_][]const u8{"ghp_" ++ repeat("A", 40)};
    // A lone run under three bytes occurs in too many words to be a piece of a
    // secret, so the row keeps it. A three-byte lone run is a piece in a narrow
    // cell, and a start or end piece needs four bytes.
    try expectSecretPieces("token g", "token g", &values);
    try expectSecretPieces("  AA", "  AA", &values);
    try expectSecretPieces("   [redacted]", "   AAA", &values);
    try expectSecretPieces("  [redacted]", "  AAAA", &values);
}

test "maskSecretPieces masks a piece glued to a period" {
    const values = [_][]const u8{"ghp_" ++ repeat("A", 40)};
    try expectSecretPieces("  [redacted].", "  " ++ repeat("A", 10) ++ ".", &values);
}

test "maskSecretPieces keeps the Bearer prefix and masks the token after it" {
    // `SecretValues` keeps the token after `Bearer ` as a value of its own, so a
    // row that wraps at the space shows the token alone. The prefix is public.
    const values = [_][]const u8{ "Bearer " ++ repeat("A", 20), repeat("A", 20) };
    try expectSecretPieces("Authorization: Bearer", "Authorization: Bearer", &values);
    try expectSecretPieces("[redacted]", repeat("A", 20), &values);
}

test "maskSecretPieces keeps non-ASCII bytes and stays valid UTF-8" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const values = [_][]const u8{"ghp_" ++ repeat("A", 40)};
    const out = try maskPieces(arena_state.allocator(), "日本語 ghp_AAAAAAAA字", &values);
    try std.testing.expectEqualStrings("日本語 [redacted]字", out);
    try std.testing.expect(std.unicode.utf8ValidateSlice(out));
}

test "maskSecretPieces leaves a whole value in the middle of a segment to maskSecrets" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const token = "ghp_" ++ repeat("A", 40);
    const values = [_][]const u8{token};
    const row: []const u8 = "x " ++ token ++ " y";
    const pieces = try maskPieces(arena, row, &values);
    try std.testing.expect(pieces.ptr == row.ptr);
    try std.testing.expectEqualStrings("x [redacted] y", try maskSecretsCutShort(arena, row));
}

/// Values shaped like real keys and tokens. The piece tests use them, not
/// repeated letters, so that a short overlap is a real overlap with prose.
const realistic_sk_key = "sk-" ++ "Q7xk2Pz9LmR4vT1nB8cD" ++ "wE3fG6hJ0kS5";
const realistic_github_pat = "github_pat_" ++ "11ABCDEFG0hIjKlMnOpQrS_tUvWxYz0123456789abcdef";
const realistic_ghp = "ghp_" ++ "x9Q2mN7pL4kR8sT1vW3yZ6aB5cD0eF2gH4jK";
/// A token that holds `42` and `ok`, so a short cell or row of either is a piece of it.
const realistic_cell_token = "gho_42ok9Qw2Er7Ty3Ui5Op8As";

test "maskSecretPieces leaves ordinary words, short cells, and short rows alone beside realistic tokens" {
    const values = [_][]const u8{ realistic_sk_key, realistic_github_pat, realistic_ghp, realistic_cell_token };
    try expectSecretPieces("  run the task", "  run the task", &values);
    try expectSecretPieces("  see git", "  see git", &values);
    try expectSecretPieces("  open github", "  open github", &values);
    try expectSecretPieces("  through", "  through", &values);
    try expectSecretPieces("│ github │", "│ github │", &values);
    try expectSecretPieces("│ 42 │", "│ 42 │", &values);
    try expectSecretPieces("  ok", "  ok", &values);
}

test "maskSecretPieces masks a realistic token's four-byte end piece and keeps its three-byte one" {
    const values = [_][]const u8{realistic_ghp};
    try expectSecretPieces("  [redacted] here.", "  H4jK here.", &values);
    try expectSecretPieces("  4jK here.", "  4jK here.", &values);
}

test "maskSecretPieces masks a start piece only past the value's public prefix" {
    const values = [_][]const u8{realistic_ghp};
    try expectSecretPieces("  ghp_", "  ghp_", &values);
    try expectSecretPieces("  [redacted]", "  ghp_x9Q2", &values);
}

test "maskSecretPieces masks an eight-byte middle piece of a token's random part in a narrow cell" {
    // The random part starts after the public prefix `github_pat_`. This piece
    // starts 20 bytes into the random part and is shorter than the prefix, yet
    // it runs past the prefix, so it is a piece of the token.
    const values = [_][]const u8{realistic_github_pat};
    try expectSecretPieces(
        "  │      │ [redacted] │",
        "  │      │ " ++ realistic_github_pat["github_pat_".len + 20 ..][0..8] ++ " │",
        &values,
    );
}

test "maskSecretPieces masks a four-byte middle piece of a token's random part in a narrow cell" {
    const values = [_][]const u8{realistic_github_pat};
    try expectSecretPieces(
        "  │      │ [redacted] │",
        "  │      │ " ++ realistic_github_pat["github_pat_".len + 20 ..][0..4] ++ " │",
        &values,
    );
}

test "maskSecretPieces keeps a lone run that lies wholly inside the public prefix" {
    const values = [_][]const u8{realistic_github_pat};
    try expectSecretPieces("│ github │", "│ github │", &values);
    try expectSecretPieces("│ github_p │", "│ github_p │", &values);
}

test "maskSecretPieces masks a lone run that starts inside the public prefix and runs past it" {
    const values = [_][]const u8{realistic_github_pat};
    try expectSecretPieces("│ [redacted] │", "│ pat_11AB │", &values);
}

test "maskSecretPieces masks every three-byte slice of a token past its prefix in a narrow table cell" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A 42-byte token. A table column can shrink to three cells, so one row of
    // its cell can hold any three bytes of the token.
    const token = "ghp_" ++ "x9Q2mN7pL4kR8sT1vW3yZ6aB5cD0eF2gH4jKLm";
    comptime std.debug.assert(token.len == 42);
    const values = [_][]const u8{token};
    for (0..token.len - 2) |start| {
        const row = try arena.print("  │ {s} │ some │", .{token[start..][0..3]});
        // A slice that lies wholly inside the public prefix `ghp_` is common text.
        const expected: []const u8 = if (start < 2) row else "  │ [redacted] │ some │";
        try expectSecretPieces(expected, row, &values);
    }
}

test "SecretValues keeps no bare Bearer word as a value" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var values: SecretValues = .{};
    // The assignment's value is the word `Bearer`, which is not a token.
    try values.collect(arena, "TOKEN=Bearer xoxb-77Hh");
    for (values.values.items) |value| try std.testing.expect(!std.mem.eql(u8, value, "Bearer"));
    const before = values.values.items.len;
    try values.put(arena, "Bearer");
    try std.testing.expectEqual(before, values.values.items.len);
}

test "maskSecretPieces masks a bearer token that a wrap splits, once collected" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var values: SecretValues = .{};
    try values.collect(arena, "Authorization: Bearer Q7xk2Pz9LmR4vT1nB8cDwE3f");
    try std.testing.expectEqualStrings(
        "  Authorization: Bearer [redacted]",
        try maskPieces(arena, "  Authorization: Bearer Q7xk2Pz9", values.values.items),
    );
}

test "SecretValues never keeps the redaction marker as a secret value" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var values: SecretValues = .{};
    try values.collect(arena, "API_KEY=[redacted]");
    try values.put(arena, "[redacted]");
    try std.testing.expectEqual(@as(usize, 0), values.values.items.len);
}

test "SecretValues keeps the part of a Bearer value after its prefix as a value of its own" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const token = repeat("B", 20);
    var values: SecretValues = .{};
    try values.put(arena, "Bearer " ++ token);
    try std.testing.expectEqual(@as(usize, 2), values.values.items.len);
    try std.testing.expectEqualStrings("Bearer " ++ token, values.values.items[0]);
    try std.testing.expectEqualStrings(token, values.values.items[1]);
}

test "SecretValues counts the Bearer token toward max_values" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var values: SecretValues = .{};
    for (0..SecretValues.max_values - 1) |index| {
        try values.put(arena, try arena.print("token-{d}", .{index}));
    }
    try values.put(arena, "Bearer " ++ repeat("B", 20));
    // The Bearer value fills the last slot, so its token is the 1025th distinct value.
    try std.testing.expect(values.overflow);
    try std.testing.expectEqual(@as(usize, SecretValues.max_values), values.values.items.len);
}

test "maskSecretPieces stops with an error once its compare budget is spent" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const values = [_][]const u8{"ghp_" ++ repeat("A", 40)};
    var budget: usize = 8;
    // The run between the gaps is compared with the value, which costs more than 8 bytes.
    try std.testing.expectError(
        error.SecretPieceBudgetSpent,
        maskSecretPieces(arena_state.allocator(), "  " ++ repeat("A", 20) ++ "  Q9", &values, &budget),
    );
}

test "maskSecretPieces charges the compare budget for the bytes it compares" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const values = [_][]const u8{realistic_ghp};
    var budget: usize = max_piece_compare_bytes;
    _ = try maskSecretPieces(arena_state.allocator(), "word", &values, &budget);
    // "word" is a lone run, so it is compared at each of the 36 positions past
    // the 4-byte public prefix `ghp_`. None of them shares a byte with it, so
    // each costs one byte. Its end-piece comparison with the value's last four
    // bytes costs one more: 37 bytes in all.
    try std.testing.expectEqual(max_piece_compare_bytes - 37, budget);
}

/// One fuzz input's bytes, read in order. A read past the end gives zero, so an
/// input of any length decides the whole fuzz test.
const PieceFuzzInput = struct {
    bytes: []const u8,
    at: usize = 0,

    fn next(self: *PieceFuzzInput) u8 {
        if (self.at == self.bytes.len) return 0;
        self.at += 1;
        return self.bytes[self.at - 1];
    }

    /// The next byte, taken modulo `len`, which must be at least 1.
    fn pick(self: *PieceFuzzInput, len: usize) usize {
        return @as(usize, self.next()) % len;
    }

    fn fill(self: *PieceFuzzInput, out: []u8) void {
        for (out) |*byte| byte.* = self.next();
    }
};

/// Room for one fuzz input: four values of up to 64 bytes, a row of up to 256,
/// and a wrapped value of up to 80, with their choices.
const piece_input_capacity = 1024;
/// Room for every allocation that one fuzz input makes.
const piece_arena_bytes = 64 * 1024;
/// The gutters, words, and tails that a wrapped value is laid out with.
const piece_gutters = [_][]const u8{ "", "  ", "  │ ", "│ ", "| " };
const piece_words = [_][]const u8{ "", "see " };
const piece_tails = [_][]const u8{ " here.", " │", "" };
/// The columns that a borderless table grid puts beside a piece, before it and
/// after it. Each 3-byte slice of `x.y.z` holds a `.`, which `piece_alphabet`
/// lacks, so no value holds a piece of it.
const piece_columns = [_]struct { left: []const u8, right: []const u8 }{
    .{ .left = "", .right = "" },
    .{ .left = "x.y.z  ", .right = "  x.y.z" },
    .{ .left = "x.y.z     ", .right = "     x.y.z" },
};
/// The bytes a wrapped value is built from. Each is a secret-run byte.
const piece_alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-";

/// Checks `maskSecretPieces` on a fuzzed row and values, then on one fuzzed
/// value that a wrap has split across rows. The input is read in this order:
/// the number of values (up to 4), then each value's length (up to 64) and
/// bytes; the row's length (up to 256) and bytes; the wrapped value's gutter,
/// word, length (8 to 80), and bytes; its split, which leaves a start piece and
/// an end piece of at least `min_secret_piece_bytes` each, a flag and a choice
/// for a middle piece, its tail, and the gutters of the next two rows. The
/// budget is large, so the fuzzed inputs never spend it.
fn fuzzMaskSecretPieces(_: void, smith: *std.testing.Smith) !void {
    var input_buf: [piece_input_capacity]u8 = undefined;
    var input: PieceFuzzInput = .{ .bytes = input_buf[0..smith.slice(&input_buf)] };
    var storage: [piece_arena_bytes]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&storage);
    const arena = fba.allocator();

    // Any row and values: no error, valid UTF-8 stays valid, and the bytes at
    // or above 0x80 keep their order.
    var value_bufs: [4][64]u8 = undefined;
    var values: [4][]const u8 = undefined;
    const value_count = input.pick(5);
    for (0..value_count) |index| {
        const len = input.pick(65);
        input.fill(value_bufs[index][0..len]);
        values[index] = value_bufs[index][0..len];
    }
    var row_buf: [256]u8 = undefined;
    const row_len = input.pick(257);
    input.fill(row_buf[0..row_len]);
    const row = row_buf[0..row_len];
    const row_out = try maskPieces(arena, row, values[0..value_count]);
    if (std.unicode.utf8ValidateSlice(row)) try std.testing.expect(std.unicode.utf8ValidateSlice(row_out));
    try expectSameHighBytes(row, row_out);

    // One value, split into a start piece and an end piece of at least four
    // bytes (`min_secret_piece_bytes`), and a middle piece when it splits in
    // three. The start piece ends
    // its row, the end piece starts the next, and the middle piece stands alone,
    // so the masked row must show the marker where each piece was.
    const gutter = piece_gutters[input.pick(piece_gutters.len)];
    const word = piece_words[input.pick(piece_words.len)];
    const value_len = 2 * min_secret_piece_bytes + input.pick(81 - 2 * min_secret_piece_bytes);
    var value_buf: [80]u8 = undefined;
    for (value_buf[0..value_len]) |*byte| byte.* = piece_alphabet[input.pick(piece_alphabet.len)];
    const value = value_buf[0..value_len];
    const split = min_secret_piece_bytes + input.pick(value_len - 2 * min_secret_piece_bytes + 1);
    const three = input.pick(2) == 1 and split + 2 * min_secret_piece_bytes <= value_len;
    const split_end = if (three)
        split + min_secret_piece_bytes + input.pick(value_len - split - 2 * min_secret_piece_bytes + 1)
    else
        split;
    const tail = piece_tails[input.pick(piece_tails.len)];
    const gutter_after = piece_gutters[input.pick(piece_gutters.len)];
    const gutter_middle = piece_gutters[input.pick(piece_gutters.len)];
    const one: []const []const u8 = &.{value};

    const start_row = try std.mem.concat(arena, u8, &.{ gutter, word, value[0..split] });
    const start_out = try maskPieces(arena, start_row, one);
    // A start piece is masked once it is longer than the value's public prefix.
    if (split > publicPrefixLen(value)) try std.testing.expect(std.mem.endsWith(u8, start_out, "[redacted]"));

    const end_row = try std.mem.concat(arena, u8, &.{ gutter_after, value[split_end..], tail });
    const end_out = try maskPieces(arena, end_row, one);
    try std.testing.expectEqualStrings(
        try std.mem.concat(arena, u8, &.{ gutter_after, "[redacted]", tail }),
        end_out,
    );

    // A middle piece sits at `split` in the value, so it is masked whole once it
    // runs past the public prefix, that is once `split_end` is past the prefix.
    if (three and split_end > publicPrefixLen(value)) {
        const middle_row = try std.mem.concat(arena, u8, &.{ gutter_middle, value[split..split_end] });
        const middle_out = try maskPieces(arena, middle_row, one);
        try std.testing.expectEqualStrings(
            try std.mem.concat(arena, u8, &.{ gutter_middle, "[redacted]" }),
            middle_out,
        );
    }

    // In a borderless table grid, other columns sit beside each piece on its
    // row, at least two spaces away. This choice is read last, so a saved input
    // that ends before it keeps its meaning: a read past the end picks no column.
    const columns = piece_columns[input.pick(piece_columns.len)];
    if (columns.right.len == 0) return;
    const start_beside = try std.mem.concat(arena, u8, &.{ gutter, word, value[0..split], columns.right });
    const start_beside_out = try maskPieces(arena, start_beside, one);
    if (split > publicPrefixLen(value)) {
        try std.testing.expect(std.mem.endsWith(u8, start_beside_out, try std.mem.concat(arena, u8, &.{ "[redacted]", columns.right })));
    }
    const end_beside = try std.mem.concat(arena, u8, &.{ gutter_after, columns.left, value[split_end..], tail });
    try std.testing.expectEqualStrings(
        try std.mem.concat(arena, u8, &.{ gutter_after, columns.left, "[redacted]", tail }),
        try maskPieces(arena, end_beside, one),
    );
    if (three and split_end > publicPrefixLen(value)) {
        const middle_beside = try std.mem.concat(arena, u8, &.{ gutter_middle, columns.left, value[split..split_end], columns.right });
        try std.testing.expectEqualStrings(
            try std.mem.concat(arena, u8, &.{ gutter_middle, columns.left, "[redacted]", columns.right }),
            try maskPieces(arena, middle_beside, one),
        );
    }
}

/// Expects the bytes of `row` at or above 0x80 to be the bytes of `out` at or
/// above 0x80, in the same order: masking never drops or moves a non-ASCII byte.
fn expectSameHighBytes(row: []const u8, out: []const u8) !void {
    var row_at: usize = 0;
    var out_at: usize = 0;
    while (true) {
        const want = nextHighByte(row, &row_at);
        try std.testing.expectEqual(want, nextHighByte(out, &out_at));
        if (want == null) return;
    }
}

/// The next byte at or above 0x80 in `bytes` from `at`, moving `at` past it.
fn nextHighByte(bytes: []const u8, at: *usize) ?u8 {
    while (at.* < bytes.len) : (at.* += 1) {
        if (bytes[at.*] >= 0x80) {
            at.* += 1;
            return bytes[at.* - 1];
        }
    }
    return null;
}

/// An inline seed for the fuzz test: a row with a `ghp_` value, then a 34-byte
/// value (of `q`s) that splits in three. Its length byte, 26, reads as a value of
/// 8 + 26 = 34 bytes. Its first row has gutter `gutter`, its words `word`, and its
/// tail `tail`.
fn pieceSeed(comptime gutter: u8, comptime word: u8, comptime tail: u8) []const u8 {
    return "\x01\x04ghp_" ++ "\x0ax ghp_AAAA" ++
        &[_]u8{ gutter, word, 26 } ++
        repeat("\x2a", 34) ++
        &[_]u8{ 5, 1, 3, tail, (gutter + 1) % 5, (gutter + 2) % 5 };
}

test "maskSecretPieces masks every piece of a wrapped value and keeps other bytes on fuzzed rows" {
    try std.testing.fuzz({}, fuzzMaskSecretPieces, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            pieceSeed(0, 0, 0),
            pieceSeed(1, 1, 1),
            pieceSeed(2, 0, 2),
            pieceSeed(3, 1, 0),
            pieceSeed(4, 0, 1),
            // The same values with a borderless grid's columns beside each piece.
            pieceSeed(0, 0, 0) ++ "\x01",
            pieceSeed(3, 1, 2) ++ "\x02",
        }) ++ @import("fuzz_corpus").secret_pieces.*),
    });
}

test "every saved input of the secret_pieces fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").secret_pieces, piece_input_capacity);
}

test "sanitizeAssistantText strips first-line assistant intro" {
    const cleaned = sanitizeAssistantText(" \tI'm Fx, your local coding assistant.\n\n  Here is the answer.\n");
    try std.testing.expectEqualStrings("Here is the answer.", cleaned);

    const unchanged = sanitizeAssistantText("I'm Fx, your local coding assistant.");
    try std.testing.expectEqualStrings("I'm Fx, your local coding assistant.", unchanged);
}

test "clippedLabel clips by display width with an ellipsis" {
    var buf: [16]u8 = undefined;

    const label = clippedLabel(&buf, "ab\xf0\x9f\x98\x80cd", 5);
    try std.testing.expectEqualStrings("ab...", label);

    const fits = clippedLabel(&buf, "short", 5);
    try std.testing.expectEqualStrings("short", fits);
}

test "clippedLabel keeps whole characters and its ellipsis when the kept text is longer than its buffer" {
    var backing: [64]u8 = undefined;
    const wide = "\u{65e5}";
    const emoji = "\u{1f600}";
    const sequence = "\u{1f469}\u{200d}\u{1f4bb}";
    const accented = "e\u{301}";
    const Case = struct { buf_len: usize, text: []const u8, max_len: usize, want: []const u8 };
    for ([_]Case{
        .{ .buf_len = 16, .text = repeat(wide, 9), .max_len = 12, .want = repeat(wide, 4) ++ "..." },
        .{ .buf_len = 10, .text = repeat(wide, 9), .max_len = 12, .want = repeat(wide, 2) ++ "..." },
        .{ .buf_len = 10, .text = repeat(emoji, 8), .max_len = 12, .want = emoji ++ "..." },
        .{ .buf_len = 32, .text = repeat(sequence, 7), .max_len = 12, .want = repeat(sequence, 2) ++ "..." },
        .{ .buf_len = 10, .text = repeat(accented, 20), .max_len = 12, .want = repeat(accented, 2) ++ "..." },
    }) |case| {
        errdefer std.debug.print("buffer {d}: {s}\n", .{ case.buf_len, case.want });
        const label = clippedLabel(backing[0..case.buf_len], case.text, case.max_len);
        try std.testing.expectEqualStrings(case.want, label);
        try std.testing.expect(label.len <= case.buf_len);
    }
}

test "encodeTerminalSafe visibly escapes controls line breaks and invalid UTF-8" {
    const raw = "A\x1b[31m\n\r\x07\x7fB\xff";
    var encoded = try encodeTerminalSafe(std.testing.allocator, raw, 128);
    defer encoded.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings(
        "A\\x1b[31m\\x0a\\x0d\\x07\\x7fB\\xff",
        encoded.bytes,
    );
    try std.testing.expect(std.mem.findScalar(u8, encoded.bytes, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, encoded.bytes, '\n') == null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(encoded.bytes));
    try std.testing.expect(!encoded.truncated);
}

test "encodeTerminalSafeInline flattens whitespace runs and trims the ends" {
    const raw = "  {\n  \"success\": false,\r\n\t\"info\": \"nope\"}\n";
    var encoded = try encodeTerminalSafeInline(std.testing.allocator, raw, 256);
    defer encoded.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings(
        "{ \"success\": false, \"info\": \"nope\"}",
        encoded.bytes,
    );
    try std.testing.expect(!encoded.truncated);
}

test "encodeTerminalSafeInline still escapes dangerous controls and invalid UTF-8" {
    const raw = "a\x1b[31m\nb\x07\xff";
    var encoded = try encodeTerminalSafeInline(std.testing.allocator, raw, 256);
    defer encoded.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("a\\x1b[31m b\\x07\\xff", encoded.bytes);
    try std.testing.expect(std.mem.findScalar(u8, encoded.bytes, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, encoded.bytes, '\n') == null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(encoded.bytes));
}

test "encodeTerminalSafeInline collapses whitespace-only input to empty" {
    var encoded = try encodeTerminalSafeInline(std.testing.allocator, " \n\t\r\n ", 256);
    defer encoded.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("", encoded.bytes);
    try std.testing.expect(!encoded.truncated);
}

test "encodeTerminalSafeInline applies the byte budget after flattening" {
    var encoded = try encodeTerminalSafeInline(std.testing.allocator, "one  two\nthree", 8);
    defer encoded.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("one t...", encoded.bytes);
    try std.testing.expect(encoded.truncated);
}

test "isTerminalSafe matches byte-preserving terminal encoding" {
    const cases = [_][]const u8{
        "src/main.zig",
        "Ärger-file.txt",
        "emoji-😀.txt",
        "escape-\x1b[2J.txt",
        "line\nbreak",
        "c1-\u{0080}",
        "invalid-\xff",
    };

    for (cases) |raw| {
        var encoded = try encodeTerminalSafe(std.testing.allocator, raw, std.math.maxInt(usize));
        defer encoded.deinit(std.testing.allocator);
        try std.testing.expectEqual(
            std.mem.eql(u8, raw, encoded.bytes),
            isTerminalSafe(raw),
        );
    }
}

test "incremental terminal-safe encoding matches the whole-slice policy at every split" {
    const raw = "head\xf0\x9f\x98\x80\x1b[31m\n\xc2\x80\xfftail";
    var expected = try encodeTerminalSafe(std.testing.allocator, raw, std.math.maxInt(usize));
    defer expected.deinit(std.testing.allocator);

    for (0..raw.len + 1) |split| {
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        var encoder = IncrementalTerminalSafeEncoder{};
        try encoder.append(&out.writer, raw[0..split]);
        try encoder.append(&out.writer, raw[split..]);
        try encoder.finish(&out.writer);
        try std.testing.expectEqualStrings(expected.bytes, out.written());
        try std.testing.expect(std.mem.findScalar(u8, out.written(), 0x1b) == null);
    }
}

test "incremental UTF-8 validation handles split sequences and rejects invalid input" {
    var valid: IncrementalUtf8Validator = .{};
    try valid.append(&.{ 'a', 0xe2 });
    try valid.append(&.{0x82});
    try valid.append(&.{ 0xac, '\n' });
    try valid.finish();

    var invalid: IncrementalUtf8Validator = .{};
    try std.testing.expectError(error.InvalidUtf8, invalid.append(&.{0x80}));

    var incomplete: IncrementalUtf8Validator = .{};
    try incomplete.append(&.{ 0xe2, 0x82 });
    try std.testing.expectError(error.InvalidUtf8, incomplete.finish());
}

test "encodeTerminalSafe makes every byte value terminal-safe UTF-8" {
    var raw: [256]u8 = undefined;
    for (&raw, 0..) |*byte, value| byte.* = @intCast(value);

    var encoded = try encodeTerminalSafe(std.testing.allocator, &raw, 2048);
    defer encoded.deinit(std.testing.allocator);

    try std.testing.expect(std.unicode.utf8ValidateSlice(encoded.bytes));
    for (encoded.bytes) |byte| {
        try std.testing.expect(byte >= 0x20 and byte != 0x7f);
    }
    try std.testing.expect(std.mem.findScalar(u8, encoded.bytes, 0x1b) == null);
    try std.testing.expect(!encoded.truncated);
}

test "every reader of the C1 range escapes or drops U+0080 to U+009F, and nothing next to it" {
    const alloc = std.testing.allocator;
    const Case = struct { codepoint: u21, c1: bool };
    for ([_]Case{
        .{ .codepoint = 0x7e, .c1 = false },
        .{ .codepoint = 0x80, .c1 = true },
        .{ .codepoint = 0x9b, .c1 = true },
        .{ .codepoint = 0x9f, .c1 = true },
        .{ .codepoint = 0xa0, .c1 = false },
    }) |case| {
        errdefer std.debug.print("U+{X:0>4}\n", .{case.codepoint});
        var utf8: [4]u8 = undefined;
        const raw = utf8[0..try std.unicode.utf8Encode(case.codepoint, &utf8)];
        // Text drawn as it is, and a word quoted in a message: a C1
        // control shows as its escape.
        const text = try alloc.print("{f}", .{terminalSafeText(raw)});
        defer alloc.free(text);
        const quoted = try alloc.print("{f}", .{terminalSafe(raw)});
        defer alloc.free(quoted);
        try std.testing.expectEqual(case.c1, !std.mem.eql(u8, text, raw));
        try std.testing.expectEqual(case.c1, !std.mem.eql(u8, quoted, raw));
        try std.testing.expectEqual(!case.c1, isTerminalSafeText(raw));
        // Text drawn without controls: a C1 control draws nothing.
        const drawn = try dupeWithoutControls(alloc, raw);
        defer alloc.free(drawn);
        try std.testing.expectEqualStrings(if (case.c1) "" else raw, drawn);
    }
}

test "encodeTerminalSafe escapes UTF-8 C1 controls" {
    var encoded = try encodeTerminalSafe(std.testing.allocator, "\u{0080}", 64);
    defer encoded.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("\\u{0080}", encoded.bytes);
    try std.testing.expectEqual(@as(usize, 8), display_width.visibleWidth(encoded.bytes));
}

test "encodeTerminalSafe reserves a marker when source encoding is truncated" {
    var encoded = try encodeTerminalSafe(std.testing.allocator, "abcdef", 5);
    defer encoded.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("ab...", encoded.bytes);
    try std.testing.expectEqual(@as(usize, 5), display_width.visibleWidth(encoded.bytes));
    try std.testing.expect(encoded.truncated);
}

test "encodeTerminalSafePathTail preserves a complete basename from a long source" {
    const prefix = try std.testing.allocator.alloc(u8, 5 * 1024);
    defer std.testing.allocator.free(prefix);
    @memset(prefix, 'a');
    const raw = try std.testing.allocator.print(
        "/{s}/note.txt",
        .{prefix},
    );
    defer std.testing.allocator.free(raw);

    var encoded = try encodeTerminalSafePathTail(
        std.testing.allocator,
        raw,
        64,
    );
    defer encoded.deinit(std.testing.allocator);

    try std.testing.expect(encoded.source_truncated);
    try std.testing.expect(std.mem.startsWith(u8, encoded.bytes, "…"));
    try std.testing.expectEqualStrings(
        "note.txt",
        encoded.bytes[encoded.basename_start..],
    );
    try std.testing.expect(encoded.bytes.len <= 64);
}

test "encodeTerminalSafePathTail fills the exact retained capacity on token boundaries" {
    var encoded = try encodeTerminalSafePathTail(
        std.testing.allocator,
        "/abcdef/note.txt",
        "…".len + "def/note.txt".len,
    );
    defer encoded.deinit(std.testing.allocator);

    try std.testing.expectEqual(
        "…".len + "def/note.txt".len,
        encoded.bytes.len,
    );
    try std.testing.expectEqualStrings("…def/note.txt", encoded.bytes);
    try std.testing.expectEqualStrings(
        "note.txt",
        encoded.bytes[encoded.basename_start..],
    );
}

test "encodeTerminalSafePathTail rejects an unrepresentable basename" {
    try std.testing.expectError(
        error.PathBasenameTooLong,
        encodeTerminalSafePathTail(
            std.testing.allocator,
            "/dir/very-long-name.txt",
            8,
        ),
    );
}

test "encodeTerminalSafePathTail accepts exact retained maximum and rejects one over" {
    const exact = try std.testing.allocator.alloc(
        u8,
        4 * 1024,
    );
    defer std.testing.allocator.free(exact);
    @memset(exact, 'x');
    var encoded = try encodeTerminalSafePathTail(
        std.testing.allocator,
        exact,
        4 * 1024,
    );
    defer encoded.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 4 * 1024), encoded.bytes.len);
    try std.testing.expectEqual(@as(usize, 0), encoded.basename_start);
    try std.testing.expect(!encoded.source_truncated);

    const over = try std.testing.allocator.alloc(
        u8,
        4 * 1024 + 1,
    );
    defer std.testing.allocator.free(over);
    @memset(over, 'y');
    try std.testing.expectError(
        error.PathBasenameTooLong,
        encodeTerminalSafePathTail(
            std.testing.allocator,
            over,
            4 * 1024,
        ),
    );
}

test "encodeTerminalSafePathTail keeps hostile UTF-8 and escape tokens whole" {
    var encoded = try encodeTerminalSafePathTail(
        std.testing.allocator,
        "/prefix/\x1b\xf0\x28\x8c\x28.txt",
        24,
    );
    defer encoded.deinit(std.testing.allocator);

    try std.testing.expect(std.unicode.utf8ValidateSlice(encoded.bytes));
    try std.testing.expect(std.mem.findScalar(u8, encoded.bytes, 0x1b) == null);
    try std.testing.expect(
        std.mem.find(u8, encoded.bytes, "\\x1b") != null,
    );
    try std.testing.expect(
        std.mem.find(u8, encoded.bytes, "\\xf0") != null,
    );
    try std.testing.expectEqualStrings(
        "\\x1b\\xf0(\\x8c(.txt",
        encoded.bytes[encoded.basename_start..],
    );
}

test "suffixTerminalSafeByWidth preserves escape and UTF-8 token boundaries" {
    try std.testing.expectEqualStrings(
        "/name.txt",
        suffixTerminalSafeByWidth(
            "prefix/\\x1b/name.txt",
            "/name.txt".len,
        ),
    );
    try std.testing.expectEqualStrings(
        "\\u{0080}/name",
        suffixTerminalSafeByWidth(
            "prefix/\\u{0080}/name",
            "\\u{0080}/name".len,
        ),
    );
    try std.testing.expectEqualStrings(
        "😀/x",
        suffixTerminalSafeByWidth(
            "prefix/😀/x",
            4,
        ),
    );
}

test "terminal-safe suffix cuts leave out the marks of the character they cut" {
    // The kept end never starts with the accent of the character the cut
    // leaves out, which would join the "…" before it.
    try std.testing.expectEqualStrings("x", suffixTerminalSafeByWidth("prefix/\u{6f22}\u{0301}x", 1));
    // A mark of a kept character stays with it.
    try std.testing.expectEqualStrings("e\u{0301}x", suffixTerminalSafeByWidth("prefix/e\u{0301}x", 2));

    var encoded = try encodeTerminalSafePathTail(std.testing.allocator, "aa\u{6f22}\u{0301}/b", 7);
    defer encoded.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("…/b", encoded.bytes);
    try std.testing.expectEqualStrings("b", encoded.bytes[encoded.basename_start..]);

    // A cut that leaves out only marks leaves an empty end.
    try std.testing.expectEqualStrings("", suffixTerminalSafeByWidth("prefix/\u{6f22}\u{0301}\u{0302}", 1));
    // A basename that starts with a mark keeps it, and the start of the
    // basename never passes the cut (without the clamp the start
    // underflows).
    var mark_basename = try encodeTerminalSafePathTail(std.testing.allocator, "aaaa/\u{0301}b", 6);
    defer mark_basename.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("…\u{0301}b", mark_basename.bytes);
    try std.testing.expectEqualStrings("\u{0301}b", mark_basename.bytes[mark_basename.basename_start..]);
}

test "prefixTerminalSafeByWidth preserves escape and UTF-8 token boundaries" {
    try std.testing.expectEqualStrings(
        "prefix/\\x1b",
        prefixTerminalSafeByWidth("prefix/\\x1b/name.txt", 11),
    );
    try std.testing.expectEqualStrings(
        "\\u{0080}",
        prefixTerminalSafeByWidth("\\u{0080}/name", 8),
    );
    try std.testing.expectEqualStrings(
        "😀/x",
        prefixTerminalSafeByWidth("😀/xyz", 4),
    );
    try std.testing.expectEqualStrings("", prefixTerminalSafeByWidth("\u{0301}ab", 0));
    try std.testing.expectEqualStrings("", prefixTerminalSafeByWidth("1\u{fe0f}\u{20e3}", 1));
    try std.testing.expectEqualStrings("a", prefixTerminalSafeByWidth("a\u{2600}\u{fe0f}b", 2));
}

fn encodeTerminalSafeLabelForSweep(alloc: std.mem.Allocator, raw: []const u8, max_bytes: usize, max_cols: usize) !void {
    const out = try encodeTerminalSafeLabel(alloc, raw, max_bytes, max_cols);
    alloc.free(out);
}

const terminal_safe_label_fuzz_bytes = 600;

test "encodeTerminalSafeLabel enforces byte, width, grapheme, escape, and OOM invariants" {
    const alloc = std.testing.allocator;
    const Case = struct { raw: []const u8, max_bytes: usize, max_cols: usize, want: []const u8 };
    const cases = [_]Case{
        .{ .raw = "\u{0301}ab", .max_bytes = 4, .max_cols = 1, .want = "\u{0301}a" },
        .{ .raw = repeat("\u{2764}\u{fe0f}", 9) ++ repeat("a", 110), .max_bytes = 160, .max_cols = 120, .want = repeat("\u{2764}\u{fe0f}", 9) ++ repeat("a", 99) ++ "..." },
        .{ .raw = repeat("\u{2764}\u{fe0f}", 4), .max_bytes = 24, .max_cols = 7, .want = repeat("\u{2764}\u{fe0f}", 2) ++ "..." },
        .{ .raw = "1\u{fe0f}\u{20e3}", .max_bytes = 10, .max_cols = 1, .want = "" },
        .{ .raw = "\u{2600}\u{fe0f}", .max_bytes = 10, .max_cols = 1, .want = "" },
        .{ .raw = "\u{2600}\u{fe0f}", .max_bytes = 10, .max_cols = 2, .want = "\u{2600}\u{fe0f}" },
        .{ .raw = repeat("a", 116) ++ "\u{2600}\u{fe0f}xyz", .max_bytes = 160, .max_cols = 120, .want = repeat("a", 116) ++ "..." },
        .{ .raw = "\u{1f1fa}\u{1f1f8}", .max_bytes = 16, .max_cols = 1, .want = "" },
        .{ .raw = "\u{1f1fa}\u{1f1f8}", .max_bytes = 16, .max_cols = 2, .want = "\u{1f1fa}\u{1f1f8}" },
        .{ .raw = "\u{0301}\u{754c}abc", .max_bytes = 20, .max_cols = 4, .want = "\u{0301}\u{754c}ab" },
        .{ .raw = "\x11\u{fe0f}\u{20e3}", .max_bytes = 20, .max_cols = 4, .want = "" },
        .{ .raw = repeat("a", 115) ++ "\x1b[31m", .max_bytes = 160, .max_cols = 120, .want = repeat("a", 115) ++ "..." },
        .{ .raw = "a" ++ repeat("\u{0301}", 10_000), .max_bytes = 160, .max_cols = 120, .want = "a" ++ repeat("\u{0301}", 78) ++ "..." },
        .{ .raw = repeat("\u{200b}", 10_000), .max_bytes = 160, .max_cols = 120, .want = repeat("\\u{200b}", 14) ++ "..." },
        .{ .raw = repeat("\u{754c}", 61), .max_bytes = 160, .max_cols = 120, .want = repeat("\u{754c}", 52) ++ "..." },
        .{ .raw = repeat("\u{1f600}", 61), .max_bytes = 160, .max_cols = 120, .want = repeat("\u{1f600}", 39) ++ "..." },
    };
    for (cases) |case| {
        const out = try encodeTerminalSafeLabel(alloc, case.raw, case.max_bytes, case.max_cols);
        defer alloc.free(out);
        try std.testing.expectEqualStrings(case.want, out);
        try std.testing.expect(out.len <= case.max_bytes);
        try std.testing.expect(display_width.visibleWidth(out) <= case.max_cols);
        try std.testing.expect(isTerminalSafe(out));
    }

    for (0..4) |max_bytes| {
        for (0..4) |max_cols| {
            for ([_][]const u8{ "", "abcdef", "\u{0301}ab", "\x1b[31m", "\u{754c}\u{754c}" }) |raw| {
                const out = try encodeTerminalSafeLabel(alloc, raw, max_bytes, max_cols);
                defer alloc.free(out);
                try std.testing.expect(out.len <= max_bytes);
                try std.testing.expect(display_width.visibleWidth(out) <= max_cols);
                try std.testing.expect(std.unicode.utf8ValidateSlice(out));
                try std.testing.expect(isTerminalSafe(out));
                if (max_bytes == 0 or max_cols == 0) try std.testing.expectEqualStrings("", out);
            }
        }
    }

    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, encodeTerminalSafeLabelForSweep, .{ "short", 160, 120 });
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, encodeTerminalSafeLabelForSweep, .{ repeat("a", 200), 160, 120 });
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, encodeTerminalSafeLabelForSweep, .{ "abcdef", 10, 3 });
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, encodeTerminalSafeLabelForSweep, .{ "\u{0301}\u{754c}abc", 20, 4 });
}

test "terminal_safe_label: encodeTerminalSafeLabel stays bounded, valid UTF-8, terminal-safe, and idempotent on fuzzed bytes" {
    const fuzz_seed = @import("fuzz_seed");
    try std.testing.fuzz({}, fuzzEncodeTerminalSafeLabel, .{
        .corpus = &(fuzz_seed.slicesThen(.{
            "",
            "\u{0301}ab",
            "\u{2764}\u{fe0f}\u{2764}\u{fe0f}\u{2764}\u{fe0f}\u{2764}\u{fe0f}",
            "1\u{fe0f}\u{20e3}",
            "\x11\u{fe0f}\u{20e3}",
            "\u{0301}\u{754c}abc",
            "a\x1b[31m\xc2\x9b\u{202e}\u{200b}\xff",
        }, &.{
            &.{ .{ .int = 0 }, .{ .int = 0 } },
            &.{ .{ .int = 4 }, .{ .int = 1 } },
            &.{ .{ .int = 20 }, .{ .int = 4 } },
            &.{ .{ .int = 160 }, .{ .int = 120 } },
        }) ++ @import("fuzz_corpus").terminal_safe_label.*),
    });
}

test "every saved input of the terminal_safe_label fuzz target is a valid slice followed by bounds" {
    const fuzz_seed = @import("fuzz_seed");
    const saved = @import("fuzz_corpus").terminal_safe_label;
    try fuzz_seed.expectSavedSlicesWithin(saved, terminal_safe_label_fuzz_bytes);
    try fuzz_seed.expectSeedsReadWhole({}, fuzzEncodeTerminalSafeLabel, saved);
}

fn fuzzEncodeTerminalSafeLabel(_: void, smith: *std.testing.Smith) !void {
    var input_buffer: [terminal_safe_label_fuzz_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&input_buffer));
    const raw = input_buffer[0..len];
    const max_bytes: usize = @intCast(smith.valueRangeAtMost(u16, 0, terminal_safe_label_fuzz_bytes * 2));
    const max_cols: usize = @intCast(smith.valueRangeAtMost(u16, 0, terminal_safe_label_fuzz_bytes * 2));

    const out = try encodeTerminalSafeLabel(std.testing.allocator, raw, max_bytes, max_cols);
    defer std.testing.allocator.free(out);

    try std.testing.expect(out.len <= max_bytes);
    try std.testing.expect(display_width.visibleWidth(out) <= max_cols);
    try std.testing.expect(std.unicode.utf8ValidateSlice(out));
    try std.testing.expect(isTerminalSafe(out));
    if (std.mem.find(u8, raw, "...") == null) {
        try std.testing.expect(!std.mem.endsWith(u8, out, "......"));
    }
    if (max_bytes > 0 and max_cols > 0 and isTerminalSafe(raw) and raw.len <= max_bytes and display_width.visibleWidth(raw) <= max_cols) {
        try std.testing.expectEqualStrings(raw, out);
    }

    const twice = try encodeTerminalSafeLabel(std.testing.allocator, out, max_bytes, max_cols);
    defer std.testing.allocator.free(twice);
    try std.testing.expectEqualStrings(out, twice);
}

test "utf8PrefixByBytes keeps complete codepoints" {
    const text = "ab\xc3\xa9z";
    try std.testing.expectEqualStrings("", utf8PrefixByBytes(text, 0));
    try std.testing.expectEqualStrings("ab", utf8PrefixByBytes(text, 3));
    try std.testing.expectEqualStrings("ab\xc3\xa9", utf8PrefixByBytes(text, 4));
    try std.testing.expectEqualStrings(text, utf8PrefixByBytes(text, text.len));
}

test "normalizeLineEndingsInPlace compacts crlf and normalizes lone cr" {
    const cases = [_]struct {
        input: []const u8,
        expected: []const u8,
    }{
        .{ .input = "", .expected = "" },
        .{ .input = "alpha\nbeta", .expected = "alpha\nbeta" },
        .{ .input = "alpha\r\nbeta", .expected = "alpha\nbeta" },
        .{ .input = "alpha\rbeta", .expected = "alpha\nbeta" },
        .{ .input = "\r\n\r\n", .expected = "\n\n" },
        .{ .input = "\r\r\n\n", .expected = "\n\n\n" },
        .{ .input = "é\r\n🙂\r尾", .expected = "é\n🙂\n尾" },
    };

    for (cases) |case| {
        var storage: [64]u8 = undefined;
        @memcpy(storage[0..case.input.len], case.input);
        const normalized = normalizeLineEndingsInPlace(storage[0..case.input.len]);
        try std.testing.expectEqualStrings(case.expected, normalized);
    }
}

test "utf8BackwardBoundary snaps to the codepoint start" {
    const text = "ab\xc3\xa9z";
    try std.testing.expectEqual(@as(usize, 0), utf8BackwardBoundary(text, 0));
    try std.testing.expectEqual(@as(usize, 2), utf8BackwardBoundary(text, 2));
    try std.testing.expectEqual(@as(usize, 2), utf8BackwardBoundary(text, 3));
    try std.testing.expectEqual(@as(usize, 4), utf8BackwardBoundary(text, 4));
    try std.testing.expectEqual(@as(usize, text.len), utf8BackwardBoundary(text, text.len + 3));
}

test "utf8ForwardBoundary snaps past the codepoint tail" {
    const text = "ab\xc3\xa9z";
    try std.testing.expectEqual(@as(usize, 0), utf8ForwardBoundary(text, 0));
    try std.testing.expectEqual(@as(usize, 2), utf8ForwardBoundary(text, 2));
    try std.testing.expectEqual(@as(usize, 4), utf8ForwardBoundary(text, 3));
    try std.testing.expectEqual(@as(usize, 4), utf8ForwardBoundary(text, 4));
    try std.testing.expectEqual(@as(usize, text.len), utf8ForwardBoundary(text, text.len + 3));
}

test "appendTerminalSafeLine keeps tabs and shows a file's control sequences as text" {
    const alloc = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    try appendTerminalSafeLine(alloc, &out, "a\tb\x1b[2J\x1b[Hc\u{9b}31md\xffe\r");
    try std.testing.expectEqualStrings("a\tb\\x1b[2J\\x1b[Hc\\u{009b}31md\\xffe", out.items);

    // Only a trailing carriage return ends a line; one inside it would return
    // to the start of the row and draw over its gutter.
    out.clearRetainingCapacity();
    try appendTerminalSafeLine(alloc, &out, "good\rbad\r");
    try std.testing.expectEqualStrings("good\\x0dbad", out.items);
}

test "dupeValidUtf8 escapes only bytes outside valid sequences" {
    const alloc = std.testing.allocator;
    const kept = try dupeValidUtf8(alloc, "tab\tesc\x1b ok ⋯");
    defer alloc.free(kept);
    try std.testing.expectEqualStrings("tab\tesc\x1b ok ⋯", kept);

    // A truncated sequence and an encoded surrogate are invalid byte by byte,
    // as `encodeTerminalSafe` sees them.
    const fixed = try dupeValidUtf8(alloc, "a\xff\xfe\x00\xc3(b\xed\xa0\x80");
    defer alloc.free(fixed);
    try std.testing.expectEqualStrings("a\\xff\\xfe\x00\\xc3(b\\xed\\xa0\\x80", fixed);
    try std.testing.expect(std.unicode.utf8ValidateSlice(fixed));
}

test "maskSecrets and maskSecretsWith return OutOfMemory and never WriteFailed" {
    const Sweep = struct {
        fn run(alloc: std.mem.Allocator) !void {
            var values: SecretValues = .{};
            defer {
                values.values.deinit(alloc);
                values.seen.deinit(alloc);
            }
            const masked = maskSecretsWith(alloc, "https://user:secret@example.com/path?token=abc&next=1", &values) catch |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                return err;
            };
            defer alloc.free(masked);
            try std.testing.expect(std.mem.find(u8, masked, "secret") == null);
            try std.testing.expect(std.mem.find(u8, masked, "[redacted]") != null);
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Sweep.run, .{});

    const plain = try maskSecrets(std.testing.allocator, "plain safe text");
    try std.testing.expectEqualStrings("plain safe text", plain);
}

test "writeJsonCompact matches std.json.Stringify.value across string and value shapes" {
    const alloc = std.testing.allocator;
    const expectSame = struct {
        fn check(a: std.mem.Allocator, value: anytype) !void {
            var actual: std.Io.Writer.Allocating = .init(a);
            defer actual.deinit();
            var expected: std.Io.Writer.Allocating = .init(a);
            defer expected.deinit();
            try writeJsonCompact(value, &actual.writer);
            try std.json.Stringify.value(value, .{}, &expected.writer);
            try std.testing.expectEqualStrings(expected.written(), actual.written());
        }
    }.check;

    // String-literal pointers (*const [N:0]u8)
    try expectSame(alloc, "");
    try expectSame(alloc, "hello \"world\" \\ \x00\x08\x0c\n\r\t\x1f Ω界");

    // Slice shapes: []const u8, []u8, [:0]const u8, [:0]u8
    const const_slice: []const u8 = "alpha\n\"beta\"\\\x1b[31m";
    try expectSame(alloc, const_slice);

    var mutable_buf = "mutable\t\"slice\"".*;
    const mut_slice: []u8 = mutable_buf[0..];
    try expectSame(alloc, mut_slice);

    const sentinel_const: [:0]const u8 = "sentinel\r\nconst";
    try expectSame(alloc, sentinel_const);

    var sentinel_mut_buf: [14:0]u8 = "sentinel\x00mut!!".*;
    const sentinel_mut: [:0]u8 = sentinel_mut_buf[0..14 :0];
    try expectSame(alloc, sentinel_mut);

    // Optional string shapes (non-null and null)
    try expectSame(alloc, @as(?[]const u8, const_slice));
    try expectSame(alloc, @as(?[]const u8, null));
    try expectSame(alloc, @as(?[]u8, mut_slice));
    try expectSame(alloc, @as(?[]u8, null));
    try expectSame(alloc, @as(?[:0]const u8, sentinel_const));
    try expectSame(alloc, @as(?[:0]const u8, null));
    try expectSame(alloc, @as(?[:0]u8, sentinel_mut));
    try expectSame(alloc, @as(?[:0]u8, null));

    // std.json.Value (null, bool, integer, string, array, object)
    const parsed = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        "{\"empty\":\"\",\"nested\":[null,true,false,42,\"a\\nb\\u0000Ω\"]}",
        .{},
    );
    defer parsed.deinit();
    try expectSame(alloc, parsed.value);
}

test "assignmentValueSpan handles multiline quoted values, trailing backslash, bare CR, and SegmentReader stays plain on state=" {
    // Multiline double-quoted value.
    const dq = "API_KEY=\"abc\ndef ghi\"";
    const dq_span = assignmentValueSpan(dq, 0, "API_KEY=".len).?;
    try std.testing.expectEqualStrings("abc\ndef ghi", dq[dq_span.prefix_end .. dq_span.prefix_end + dq_span.value_len]);

    // Multiline single-quoted value.
    const sq = "API_KEY='abc\ndef'";
    const sq_span = assignmentValueSpan(sq, 0, "API_KEY=".len).?;
    try std.testing.expectEqualStrings("abc\ndef", sq[sq_span.prefix_end .. sq_span.prefix_end + sq_span.value_len]);

    // Assignment opened inside a double quote.
    const iq = "\"API_KEY=abc\ndef\"";
    const iq_span = assignmentValueSpan(iq, 1, "\"API_KEY=".len).?;
    try std.testing.expectEqualStrings("abc\ndef", iq[iq_span.prefix_end .. iq_span.prefix_end + iq_span.value_len]);

    // Escaped trailing backslash before closing quote closes the value at the quote.
    const bs = "API_KEY=\"foo\\\\\" tail";
    const bs_span = assignmentValueSpan(bs, 0, "API_KEY=".len).?;
    try std.testing.expectEqualStrings("foo\\\\", bs[bs_span.prefix_end .. bs_span.prefix_end + bs_span.value_len]);

    // Bare CR ends line and unquoted assignment value.
    const cr = "API_KEY=abc\rdef";
    try std.testing.expectEqual(@as(usize, 11), realLineEnd(cr, 0));
    try std.testing.expectEqual(@as(usize, 1), lineBreakLen(cr, 11));
    const cr_span = assignmentValueSpan(cr, 0, "API_KEY=".len).?;
    try std.testing.expectEqualStrings("abc", cr[cr_span.prefix_end .. cr_span.prefix_end + cr_span.value_len]);

    // SegmentReader treats state=... plain shell results as non-JSON even when body holds JSON.
    const reader = SegmentReader.init("state=completed exit_code=0\noutput:\n{\"API_KEY\":\"secret\"}");
    try std.testing.expect(!reader.json);
}

test "assignmentValueSpan and masking handle escaped double quotes in plain quoted values" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const H = struct {
        fn expectSpan(text: []const u8, assign_start: usize, val_start: usize, want: []const u8) !void {
            const span = assignmentValueSpan(text, assign_start, val_start) orelse return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings(want, text[span.prefix_end..][0..span.value_len]);
        }
        fn expectMasked(a: std.mem.Allocator, text: []const u8, forbidden: []const u8) !void {
            const cut = try maskSecretsCutShortQuiet(a, text);
            try std.testing.expect(std.mem.find(u8, cut, forbidden) == null);
            const tool = try maskToolSecrets(a, text);
            try std.testing.expect(std.mem.find(u8, tool, forbidden) == null);
        }
    };

    try H.expectSpan("API_KEY=\"foo\\\"OPAQUE991\"", 0, 8, "foo\\\"OPAQUE991");
    try H.expectMasked(arena, "API_KEY=\"foo\\\"OPAQUE991\"", "OPAQUE991");

    try H.expectSpan("API_KEY=\"foo\\\\\\\"OPAQUE991\"", 0, 8, "foo\\\\\\\"OPAQUE991");
    try H.expectMasked(arena, "API_KEY=\"foo\\\\\\\"OPAQUE991\"", "OPAQUE991");

    const even_bs = "API_KEY=\"foo\\\\\" OPAQUE_OUTSIDE";
    try H.expectSpan(even_bs, 0, 8, "foo\\\\");
    try std.testing.expect(std.mem.find(u8, try maskSecretsCutShortQuiet(arena, even_bs), "OPAQUE_OUTSIDE") != null);
    try std.testing.expect(std.mem.find(u8, try maskToolSecrets(arena, even_bs), "OPAQUE_OUTSIDE") != null);

    try H.expectSpan("API_KEY=\"foo\\\"OPAQUE_EOF", 0, 8, "foo\\\"OPAQUE_EOF");
    try H.expectMasked(arena, "API_KEY=\"foo\\\"OPAQUE_EOF", "OPAQUE_EOF");

    try H.expectSpan("API_KEY=\"foo\\\"\nbar\"", 0, 8, "foo\\\"\nbar");
    try H.expectMasked(arena, "API_KEY=\"foo\\\"\nbar\"", "bar");

    const sq = "API_KEY='foo\\'OUTSIDE'";
    try H.expectSpan(sq, 0, 8, "foo\\");
    try std.testing.expect(std.mem.find(u8, try maskSecretsCutShortQuiet(arena, sq), "OUTSIDE'") != null);

    const long_line = "API_KEY=\"" ++ repeat("a", 1100) ++ "\\\"OPAQUE_LONG\"";
    try H.expectSpan(long_line, 0, 8, repeat("a", 1100) ++ "\\\"OPAQUE_LONG");
    try H.expectMasked(arena, long_line, "OPAQUE_LONG");

    try H.expectSpan("API_KEY=\"$VAR\\\"OPAQUE991\"", 0, 8, "$VAR\\\"OPAQUE991");
    try H.expectMasked(arena, "API_KEY=\"$VAR\\\"OPAQUE991\"", "OPAQUE991");
    try H.expectMasked(arena, "API_KEY=\"$VAR\\\" OPAQUE992\"", "OPAQUE992");

    try H.expectSpan("\"API_KEY=foo\\\"OPAQUE991\"", 1, 9, "foo\\\"OPAQUE991");
    try H.expectMasked(arena, "\"API_KEY=foo\\\"OPAQUE991\"", "OPAQUE991");

    // Multiline with \" on line 2 stays masked.
    try H.expectMasked(arena, "API_KEY=\"a\nfoo\\\"OPAQUE991\"", "OPAQUE991");

    // Multiline closing quote after even backslashes on line 2 followed by >1024 'x's:
    // verify plain and JSON-escaped forms behave identically (both leave OPAQUE unmasked).
    const ml_plain = "API_KEY=\"a\nfoo OPAQUE\\\\\"\n" ++ repeat("x", 1100);
    const ml_json = "{\"output_delta\":\"API_KEY=\\\"a\\nfoo OPAQUE\\\\\\\\\\\"\\n" ++ repeat("x", 1100) ++ "\"}";
    try std.testing.expect(try std.json.validate(arena, ml_json));
    const plain_cut_has = std.mem.find(u8, try maskSecretsCutShortQuiet(arena, ml_plain), "OPAQUE") != null;
    const json_cut_has = std.mem.find(u8, try maskSecretsCutShortQuiet(arena, ml_json), "OPAQUE") != null;
    const plain_tool_has = std.mem.find(u8, try maskToolSecrets(arena, ml_plain), "OPAQUE") != null;
    const json_tool_has = std.mem.find(u8, try maskToolSecrets(arena, ml_json), "OPAQUE") != null;
    try std.testing.expect(plain_cut_has and json_cut_has);
    try std.testing.expect(plain_tool_has and json_tool_has);
}

test "writeJsonString replaces invalid UTF-8 bytes with \\ufffd" {
    const alloc = std.testing.allocator;
    const Case = struct {
        input: []const u8,
        expected_json: []const u8,
        expected_decoded: []const u8,
    };
    const cases = [_]Case{
        .{ .input = "", .expected_json = "\"\"", .expected_decoded = "" },
        .{ .input = "hello \"world\"\nΩ界\u{fffd}", .expected_json = "\"hello \\\"world\\\"\\nΩ界\u{fffd}\"", .expected_decoded = "hello \"world\"\nΩ界\u{fffd}" },
        .{ .input = "\xff", .expected_json = "\"\\ufffd\"", .expected_decoded = "\u{fffd}" },
        .{ .input = "\xfe", .expected_json = "\"\\ufffd\"", .expected_decoded = "\u{fffd}" },
        .{ .input = "\xff\xfe", .expected_json = "\"\\ufffd\\ufffd\"", .expected_decoded = "\u{fffd}\u{fffd}" },
        .{ .input = "\x80", .expected_json = "\"\\ufffd\"", .expected_decoded = "\u{fffd}" },
        .{ .input = "\xc3", .expected_json = "\"\\ufffd\"", .expected_decoded = "\u{fffd}" },
        .{ .input = "\xe2\x82", .expected_json = "\"\\ufffd\\ufffd\"", .expected_decoded = "\u{fffd}\u{fffd}" },
        .{ .input = "\xc0\xaf", .expected_json = "\"\\ufffd\\ufffd\"", .expected_decoded = "\u{fffd}\u{fffd}" },
        .{ .input = "\xe0\x80\xaf", .expected_json = "\"\\ufffd\\ufffd\\ufffd\"", .expected_decoded = "\u{fffd}\u{fffd}\u{fffd}" },
        .{ .input = "\xed\xa0\x80", .expected_json = "\"\\ufffd\\ufffd\\ufffd\"", .expected_decoded = "\u{fffd}\u{fffd}\u{fffd}" },
        .{ .input = "\xf4\x90\x80\x80", .expected_json = "\"\\ufffd\\ufffd\\ufffd\\ufffd\"", .expected_decoded = "\u{fffd}\u{fffd}\u{fffd}\u{fffd}" },
        .{ .input = "a\xff\"b\n\xc3", .expected_json = "\"a\\ufffd\\\"b\\n\\ufffd\"", .expected_decoded = "a\u{fffd}\"b\n\u{fffd}" },
        .{ .input = "caf\xc3\xa9\xff\x00Ω", .expected_json = "\"caf\xc3\xa9\\ufffd\\u0000Ω\"", .expected_decoded = "caf\xc3\xa9\u{fffd}\x00Ω" },
    };

    for (cases) |case| {
        var actual: std.Io.Writer.Allocating = .init(alloc);
        defer actual.deinit();
        try writeJsonString(&actual.writer, case.input);
        try std.testing.expect(std.unicode.utf8ValidateSlice(actual.written()));
        try std.testing.expectEqualStrings(case.expected_json, actual.written());

        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, actual.written(), .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(case.expected_decoded, parsed.value.string);

        var compact: std.Io.Writer.Allocating = .init(alloc);
        defer compact.deinit();
        try writeJsonCompact(case.input, &compact.writer);
        try std.testing.expectEqualStrings(case.expected_json, compact.written());

        if (std.unicode.utf8ValidateSlice(case.input)) {
            var expected: std.Io.Writer.Allocating = .init(alloc);
            defer expected.deinit();
            try std.json.Stringify.value(case.input, .{}, &expected.writer);
            try std.testing.expectEqualStrings(expected.written(), actual.written());
        }
    }
}

test "seeded fuzz writeJsonString always emits valid UTF-8 JSON matching std for valid UTF-8" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x7461_f022);
    const rng = prng.random();
    const interesting = [_]u8{ 0x00, 0x08, 0x0a, 0x0d, 0x1f, '"', '\\', '/', 0x7f, 0x80, 0xbf, 0xc0, 0xc2, 0xc3, 0xa9, 0xe0, 0xe2, 0x82, 0xac, 0xed, 0xa0, 0xf0, 0x9f, 0x98, 0x80, 0xf4, 0x90, 0xfe, 0xff };
    var buf: [64]u8 = undefined;

    for (0..2000) |_| {
        const len = rng.intRangeAtMost(usize, 0, buf.len);
        for (buf[0..len]) |*b| {
            b.* = if (rng.boolean()) interesting[rng.uintLessThan(usize, interesting.len)] else rng.int(u8);
        }
        const input = buf[0..len];
        var actual: std.Io.Writer.Allocating = .init(alloc);
        defer actual.deinit();
        try writeJsonString(&actual.writer, input);
        try std.testing.expect(std.unicode.utf8ValidateSlice(actual.written()));
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, actual.written(), .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value == .string);

        var expected_decoded: std.ArrayList(u8) = .empty;
        defer expected_decoded.deinit(alloc);
        var i: usize = 0;
        while (i < input.len) {
            if (validUtf8SequenceLength(input, i)) |seq_len| {
                try expected_decoded.appendSlice(alloc, input[i .. i + seq_len]);
                i += seq_len;
            } else {
                try expected_decoded.appendSlice(alloc, "\u{fffd}");
                i += 1;
            }
        }
        try std.testing.expectEqualStrings(expected_decoded.items, parsed.value.string);
        if (std.unicode.utf8ValidateSlice(input)) {
            var expected: std.Io.Writer.Allocating = .init(alloc);
            defer expected.deinit();
            try std.json.Stringify.encodeJsonString(input, .{}, &expected.writer);
            try std.testing.expectEqualStrings(expected.written(), actual.written());
        }
    }
}

test "maskSecrets redacts PEM private keys while keeping public blocks and prose" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const labels = [_][]const u8{
        "PRIVATE KEY",
        "RSA PRIVATE KEY",
        "EC PRIVATE KEY",
        "DSA PRIVATE KEY",
        "OPENSSH PRIVATE KEY",
        "ENCRYPTED PRIVATE KEY",
        "PGP PRIVATE KEY BLOCK",
    };
    const beg = "-----" ++ "BEGIN ";
    const end_tag = "-----" ++ "END ";
    for (labels) |label| {
        _ = arena_state.reset(.retain_capacity);
        const multi = try arena.print("pre\n{s}{s}-----\nMIIFakeBodyOne111+/=\nMIIFakeBodyTwo222==\n{s}{s}-----\npost", .{ beg, label, end_tag, label });
        try std.testing.expectEqualStrings("pre\n[redacted]\npost", try maskSecrets(arena, multi));
        const escaped = try arena.print("{{\"k\":\"{s}{s}-----\\nMIIFakeEsc333==\\n{s}{s}-----\",\"ok\":true}}", .{ beg, label, end_tag, label });
        try std.testing.expectEqualStrings("{\"k\":\"[redacted]\",\"ok\":true}", try maskSecrets(arena, escaped));
        const dbl = try arena.print("echo '{{\"k\":\"{s}{s}-----\\\\nMIIFakeDbl334==\\\\n{s}{s}-----\"}}'", .{ beg, label, end_tag, label });
        try std.testing.expect(std.mem.find(u8, try maskSecrets(arena, dbl), "MIIFakeDbl334") == null);
        const trunc = try arena.print("{s}{s}-----\nMIIFakeTrunc444", .{ beg, label });
        try std.testing.expectEqualStrings("[redacted]", try maskSecrets(arena, trunc));
        const trunc_json = try arena.print("err: {{\"k\":\"{s}{s}-----\\nMIIFakeTrunc555\",\"next\":\"keep\"}}", .{ beg, label });
        const masked_tj = try maskSecrets(arena, trunc_json);
        try std.testing.expect(std.mem.find(u8, masked_tj, "MIIFakeTrunc555") == null);
        try std.testing.expect(std.mem.find(u8, masked_tj, "\"next\":\"keep\"") != null);
    }
    const big_pem = beg ++ "RSA " ++ "PRIVATE KEY-----\n" ++ repeat("MIIFakeChunk1234", 40) ++ "\n" ++ end_tag ++ "RSA " ++ "PRIVATE KEY-----\ntail_keep";
    try std.testing.expect(std.mem.find(u8, big_pem[secretSafeSuffixStart(big_pem, 80)..], "MIIFakeChunk1234") == null);
    const enc = beg ++ "RSA " ++ "PRIVATE KEY-----\nProc-Type: 4,ENCRYPTED\nDEK-Info: AES-128-CBC,0011223344556677\n\nMIIFakeEnc666==\n" ++ end_tag ++ "RSA " ++ "PRIVATE KEY-----";
    try std.testing.expectEqualStrings("[redacted]", try maskSecrets(arena, enc));
    const trunc_dot = beg ++ "EC " ++ "PRIVATE KEY-----\nMIIFakeDot777...";
    try std.testing.expectEqualStrings("[redacted]...", try maskSecretsCutShort(arena, trunc_dot));
    const trunc_prose = beg ++ "PRIVATE KEY-----\nMIIFakeProse888\n\nhello world";
    try std.testing.expectEqualStrings("[redacted]\n\nhello world", try maskSecrets(arena, trunc_prose));
    const blank_prose = "See " ++ beg ++ "PRIVATE KEY-----\n\nhello world";
    try std.testing.expectEqualStrings(blank_prose, try maskSecrets(arena, blank_prose));
    const pgp_blank = beg ++ "PGP " ++ "PRIVATE KEY BLOCK-----\n\nlQOYFakePgp111+/=\n=abcd\n" ++ end_tag ++ "PGP " ++ "PRIVATE KEY BLOCK-----";
    try std.testing.expectEqualStrings("[redacted]", try maskSecrets(arena, pgp_blank));
    const pgp_hdr = beg ++ "PGP " ++ "PRIVATE KEY BLOCK-----\nVersion: GnuPG v2\nComment: test\n\nlQOYFakePgp222+/=\n=abcd\n" ++ end_tag ++ "PGP " ++ "PRIVATE KEY BLOCK-----";
    try std.testing.expectEqualStrings("[redacted]", try maskSecrets(arena, pgp_hdr));
    const pgp_rich = beg ++ "PGP " ++ "PRIVATE KEY BLOCK-----\nComment: Bob's key\nComment: café\nComment: \"prod\"\nComment:\ta\\b\n\nlQOYFakePgpRich1==\n" ++ end_tag ++ "PGP " ++ "PRIVATE KEY BLOCK-----";
    try std.testing.expectEqualStrings("[redacted]", try maskSecrets(arena, pgp_rich));
    const pgp_rich_json = "{\"k\":\"" ++ beg ++ "PGP " ++ "PRIVATE KEY BLOCK-----\\nComment: Bob's key\\n\\nlQOYFake123\\n" ++ end_tag ++ "PGP " ++ "PRIVATE KEY BLOCK-----\"}";
    try std.testing.expectEqualStrings("{\"k\":\"[redacted]\"}", try maskSecrets(arena, pgp_rich_json));
    const pgp_rich_json_trunc = "{\"k\":\"" ++ beg ++ "PGP " ++ "PRIVATE KEY BLOCK-----\\nComment: Bob's key\\n\\nlQOYFake124\",\"ok\":true}";
    try std.testing.expectEqualStrings("{\"k\":\"[redacted]\",\"ok\":true}", try maskSecrets(arena, pgp_rich_json_trunc));
    const hdr_only = beg ++ "PRIVATE KEY-----\nNote: see docs\nstatus: invalid";
    try std.testing.expectEqualStrings(hdr_only, try maskSecrets(arena, hdr_only));
    const pgp_trunc = beg ++ "PGP " ++ "PRIVATE KEY BLOCK-----\nVersion: GnuPG v2\n\nlQOYFakePgpTrunc333";
    try std.testing.expectEqualStrings("[redacted]", try maskSecrets(arena, pgp_trunc));
    const pgp_trunc_prose = beg ++ "PGP " ++ "PRIVATE KEY BLOCK-----\nVersion: GnuPG v2\n\nlQOYFakePgp555\n\nhello world";
    try std.testing.expectEqualStrings("[redacted]\n\nhello world", try maskSecrets(arena, pgp_trunc_prose));
    const pgp_dbl_blank = "See " ++ beg ++ "PGP " ++ "PRIVATE KEY BLOCK-----\n\n\nhello world";
    try std.testing.expectEqualStrings(pgp_dbl_blank, try maskSecrets(arena, pgp_dbl_blank));
    const dbl_crlf = "echo '{\"k\":\"" ++ beg ++ "RSA " ++ "PRIVATE KEY-----\\\\r\\\\nMIIFakeDblCrlf1==\\\\r\\\\n" ++ end_tag ++ "RSA " ++ "PRIVATE KEY-----\"}'";
    try std.testing.expectEqualStrings("echo '{\"k\":\"[redacted]\"}'", try maskSecrets(arena, dbl_crlf));
    const esc_tab = "{\"k\":\"" ++ beg ++ "PRIVATE KEY-----\\n\\tMIIFakeEscTab1==\\n\\t" ++ end_tag ++ "PRIVATE KEY-----\"}";
    try std.testing.expectEqualStrings("{\"k\":\"[redacted]\"}", try maskSecrets(arena, esc_tab));
    const ruled = "│ " ++ beg ++ "PGP " ++ "PRIVATE KEY BLOCK-----\n│ \n│ lQOYFakeRule1==\n│ " ++ end_tag ++ "PGP " ++ "PRIVATE KEY BLOCK-----";
    try std.testing.expectEqualStrings("│ [redacted]", try maskSecrets(arena, ruled));
    const pub_labels = [_][]const u8{
        "CERTIFICATE",
        "PUBLIC KEY",
        "RSA PUBLIC KEY",
        "CERTIFICATE REQUEST",
        "PGP PUBLIC KEY BLOCK",
        "PGP SIGNATURE",
        "X509 CRL",
    };
    for (pub_labels) |label| {
        const block = try arena.print("{s}{s}-----\nMIIPublicKeep999==\n{s}{s}-----", .{ beg, label, end_tag, label });
        try std.testing.expectEqualStrings(block, try maskSecrets(arena, block));
    }
    const prose = "look for " ++ beg ++ "PRIVATE KEY----- in docs";
    try std.testing.expectEqualStrings(prose, try maskSecrets(arena, prose));
    var tf = try debug_trace.TestTraceFile.start(alloc, "pem-trace.log", "core");
    defer tf.deinit(alloc);
    _ = try maskSecretsCutShort(arena, beg ++ "PRIVATE KEY-----\nMIIFakeTrace123\n" ++ end_tag ++ "PRIVATE KEY-----");
    const log = try tf.finish(alloc, 16384);
    defer alloc.free(log);
    try std.testing.expect(std.mem.find(u8, log, "event=secret_redacted_v1") != null);
    try std.testing.expect(std.mem.find(u8, log, "kind=pem_private_key") != null);
    try std.testing.expect(std.mem.find(u8, log, "MIIFakeTrace123") == null);
}

test "maskSecrets seeded fuzz covers PEM private keys and sibling non-HTTP URIs" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var prng = std.Random.DefaultPrng.init(0x2026_1229);
    const rng = prng.random();
    const pem_labels = [_][]const u8{ "PRIVATE KEY", "RSA PRIVATE KEY", "EC PRIVATE KEY", "OPENSSH PRIVATE KEY", "ENCRYPTED PRIVATE KEY", "PGP PRIVATE KEY BLOCK" };
    const pub_labels = [_][]const u8{ "CERTIFICATE", "PUBLIC KEY", "RSA PUBLIC KEY" };
    const schemes = [_][]const u8{ "postgres", "postgresql", "mysql", "redis", "rediss", "amqp", "amqps", "mongodb", "mongodb+srv" };
    const beg = "-----" ++ "BEGIN ";
    const end_tag = "-----" ++ "END ";
    for (0..120) |iter| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        const tag = try arena.print("toktestF{d}X{x}", .{ iter, rng.int(u16) });
        const label = pem_labels[rng.uintLessThan(usize, pem_labels.len)];
        const br: []const u8 = if (rng.boolean()) "\n" else "\\n";
        const trunc = rng.boolean();
        const pad = if (std.mem.eql(u8, label, "PGP PRIVATE KEY BLOCK"))
            (if (rng.boolean()) try arena.print("Version: GnuPG v2{s}{s}", .{ br, br }) else br)
        else
            "";
        const pem = if (trunc)
            try arena.print("before {s}{s}-----{s}{s}MII{s}{s}MIISecond{s}", .{ beg, label, br, pad, tag, br, tag })
        else
            try arena.print("before {s}{s}-----{s}{s}MII{s}{s}MIISecond{s}{s}{s}{s}----- after", .{ beg, label, br, pad, tag, br, tag, br, end_tag, label });
        const m_pem = try maskSecretsCutShort(arena, pem);
        try std.testing.expect(std.mem.find(u8, m_pem, tag) == null);
        if (!trunc) try std.testing.expect(std.mem.find(u8, m_pem, "after") != null);
        const pub_lbl = pub_labels[rng.uintLessThan(usize, pub_labels.len)];
        const pub_blk = try arena.print("{s}{s}-----{s}Pub{s}{s}{s}{s}-----", .{ beg, pub_lbl, br, tag, br, end_tag, pub_lbl });
        try std.testing.expectEqualStrings(pub_blk, try maskSecretsCutShort(arena, pub_blk));

        const sc = schemes[rng.uintLessThan(usize, schemes.len)];
        const uri = try arena.print("conn {s}://u:{s}@db.example:5432/app", .{ sc, tag });
        try std.testing.expect(std.mem.find(u8, try maskSecretsCutShort(arena, uri), tag) == null);
    }
}

test "maskSecrets redacts curl user flags and keeps non-curl flags and pure shell vars" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const masked_cases = [_][2][]const u8{
        .{ "curl -u alice:tok_test_1 https://example.com", "curl -u [redacted] https://example.com" },
        .{ "curl -ualice:tok_test_2 https://example.com", "curl -u[redacted] https://example.com" },
        .{ "curl --user alice:tok_test_3 https://example.com", "curl --user [redacted] https://example.com" },
        .{ "curl --user=alice:tok_test_4 https://example.com", "curl --user=[redacted] https://example.com" },
        .{ "curl -u tok_test_5: https://example.com", "curl -u [redacted] https://example.com" },
        .{ "curl -u :tok_test_6 https://example.com", "curl -u [redacted] https://example.com" },
        .{ "curl -utok_test_7: https://example.com", "curl -u[redacted] https://example.com" },
        .{ "curl -u:tok_test_8 https://example.com", "curl -u[redacted] https://example.com" },
        .{ "curl -u 'alice:p@ss_9' https://example.com", "curl -u '[redacted]' https://example.com" },
        .{ "curl -u \"alice:p@ss_10\" https://example.com", "curl -u \"[redacted]\" https://example.com" },
        .{ "curl -s -u alice:tok_test_11 https://example.com", "curl -s -u [redacted] https://example.com" },
        .{ "/usr/bin/curl -u alice:tok_test_12 https://example.com", "/usr/bin/curl -u [redacted] https://example.com" },
        .{ "curl -u '$VAR' https://example.com", "curl -u '[redacted]' https://example.com" },
        .{ "curl -u '$USER:$PASS' https://example.com", "curl -u '[redacted]' https://example.com" },
        .{ "curl -u $USER:tok_test_13 https://example.com", "curl -u [redacted] https://example.com" },
        .{ "curl 'https://example.com?a=1&b=2' -u alice:tok_test_14", "curl 'https://example.com?a=1&b=2' -u [redacted]" },
        .{ "curl -s \\\n  -u alice:tok_test_15 https://example.com", "curl -s \\\n  -u [redacted] https://example.com" },
        .{ "curl -s \\\r\n  -u alice:tok_test_15b https://example.com", "curl -s \\\r\n  -u [redacted] https://example.com" },
        .{ "{\"command\":\"curl -u \\\"alice:tok_test_16\\\" https://example.com\"}", "{\"command\":\"curl -u \\\"[redacted]\\\" https://example.com\"}" },
        .{ "echo 'curl -s -u frank:tok_test_E4 https://example.com | sort -u KEEP_E4'", "echo 'curl -s -u [redacted] https://example.com | sort -u [redacted]'" },
        .{ "{\"command\":\"echo 'curl -s -u frank:tok_test_J1 https://example.com | sort -u KEEP_J1'\"}", "{\"command\":\"echo 'curl -s -u [redacted] https://example.com | sort -u [redacted]'\"}" },
        .{ "echo \"can't curl; sort -u KEEP_APOS2\"", "echo \"can't curl; sort -u [redacted]\"" },
        .{ "sh -c \"curl https://example.com && git push -u KEEP_SH_1\"", "sh -c \"curl https://example.com && git push -u [redacted]\"" },
        .{ "bash -lc 'curl https://example.com | sort -u KEEP_SH_2'", "bash -lc 'curl https://example.com | sort -u [redacted]'" },
        .{ "echo \"curl; sort -u KEEP_E3\"", "echo \"curl; sort -u [redacted]\"" },
        .{ "curl 'https://a?x=1&y=2' -u alice:tok_test_Q", "curl 'https://a?x=1&y=2' -u [redacted]" },
        .{ "curl --data a\\&b -u alice:tok_test_AMP", "curl --data a\\&b -u [redacted]" },
        .{ "\\\"curl\\\" -u alice:tok_test_B1", "\\\"curl\\\" -u [redacted]" },
        .{ "\\\"curl\\\" -u alice:tok_test_B4 && git push -u KEEP_B4", "\\\"curl\\\" -u [redacted] && git push -u KEEP_B4" },
        .{ "\\curl -u alice:tok_test_B2", "\\curl -u [redacted]" },
        .{ "curl\\\n -u alice:tok_test_B3", "curl\\\n -u [redacted]" },
        .{ "\x1b[32mcurl\x1b[0m -u alice:tok_test_A1", "\x1b[32mcurl\x1b[0m -u [redacted]" },
        .{ "curl\x1b[0m -u alice:tok_test_A2", "curl\x1b[0m -u [redacted]" },
        .{ "curl -u \"$USER:tok_test_M\"", "curl -u \"[redacted]\"" },
        .{ "curl -u \"user:$PASS\"", "curl -u \"[redacted]\"" },
        .{ "FOO=1 /usr/bin/curl -u alice:tok_test_F", "FOO=1 /usr/bin/curl -u [redacted]" },
        .{ "$(curl -u alice:tok_test_S https://a)", "$(curl -u [redacted] https://a)" },
        .{ "sh -c \"curl \\\"https://example.com?a=1&b=2\\\" -u alice:tok_test_L1\"", "sh -c \"curl \\\"https://example.com?a=1&b=2\\\" -u [redacted]\"" },
        .{ "sh -c \"curl -H \\\"Content-Type: a; b\\\" -u alice:tok_test_L1b https://example.com\"", "sh -c \"curl -H \\\"Content-Type: a; b\\\" -u [redacted] https://example.com\"" },
        .{ "sh -c \"curl -A \\\"Mozilla/5.0 (Mac)\\\" -u alice:tok_test_L1c https://example.com\"", "sh -c \"curl -A \\\"Mozilla/5.0 (Mac)\\\" -u [redacted] https://example.com\"" },
        .{ "sh -c 'curl -s '\\''x'\\'' -u alice:tok_test_L2a'", "sh -c 'curl -s '\\''x'\\'' -u [redacted]'" },
        .{ "sh -c 'curl -d '\\''{\"a\":1}'\\'' -u alice:tok_test_L2a2'", "sh -c 'curl -d '\\''{\"a\":1}'\\'' -u [redacted]'" },
        .{ "curl -d \"foo\\\\\" -u alice:tok_test_L2b1", "curl -d \"foo\\\\\" -u [redacted]" },
        .{ "curl -d \"C:\\\\\" -u alice:tok_test_L2b2", "curl -d \"C:\\\\\" -u [redacted]" },
        .{ "curl -d \\\" -u alice:tok_test_L2b3", "curl -d \\\" -u [redacted]" },
        .{ "curl -H \"X: \\\"v\" -u alice:tok_test_L2b4", "curl -H \"X: \\\"v\" -u [redacted]" },
        .{ "curl -d foo\"${BAR}\" -u alice:tok_test_L2c1", "curl -d foo\"${BAR}\" -u [redacted]" },
        .{ "curl https://example.com/v1\"${SUFFIX}\" -u alice:tok_test_L2c2", "curl https://example.com/v1\"${SUFFIX}\" -u [redacted]" },
    };
    for (masked_cases) |c| {
        errdefer std.debug.print("in={s}\n", .{c[0]});
        try std.testing.expectEqualStrings(c[1], try maskSecrets(arena, c[0]));
    }
    const kept_cases = [_][]const u8{
        "git push -u origin main",
        "sort -u file.txt",
        "env -u MYVAR cmd",
        "id -u",
        "diff -u a.txt b.txt",
        "python -u script.py",
        "libcurl -u foo",
        "curl-config -u foo",
        "curlify -u foo",
        "curl https://example.com | sort -u file.txt",
        "curl https://example.com && git push -u origin main",
        "echo \"curl\" && git push -u KEEP_UNQ",
        "curl --user-agent Mozilla/5.0 https://example.com",
        "curl -u -v https://example.com",
        "curl -u $VAR https://example.com",
        "curl -u ${VAR} https://example.com",
        "curl -u \"$VAR\" https://example.com",
        "curl -u $USER:$PASS https://example.com",
        "curl -u \"$USER:$PASS\" https://example.com",
        "curl -u \"$USER:$PASS\"",
        "curl -u \"\"",
        "curl --user",
        "don't run curl; git push -u KEEP_APOS",
    };
    for (kept_cases) |c| {
        errdefer std.debug.print("kept={s}\n", .{c});
        try std.testing.expectEqualStrings(c, try maskSecrets(arena, c));
    }
    var tf = try debug_trace.TestTraceFile.start(alloc, "curl-trace.log", "core");
    defer tf.deinit(alloc);
    _ = try maskSecretsCutShort(arena, "curl -u bob:tok_test_TRACE9 https://example.com");
    const log = try tf.finish(alloc, 16384);
    defer alloc.free(log);
    try std.testing.expect(std.mem.find(u8, log, "event=secret_redacted_v1") != null);
    try std.testing.expect(std.mem.find(u8, log, "kind=curl_user") != null);
    try std.testing.expect(std.mem.find(u8, log, "tok_test_TRACE9") == null);
}

test "maskSecrets seeded fuzz covers curl user flags and pipeline boundaries" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var prng = std.Random.DefaultPrng.init(0x2026_1229);
    const rng = prng.random();
    const flags = [_][]const u8{ "-u ", "-u", "--user ", "--user=" };
    const seps = [_][]const u8{ " | ", " && ", "; " };
    const non_curl = [_][]const u8{ "git push -u", "sort -u", "env -u", "diff -u", "libcurl -u", "curl-config -u" };
    for (0..120) |iter| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        const tag = try arena.print("toktestF{d}X{x}", .{ iter, rng.int(u16) });
        const fl = flags[rng.uintLessThan(usize, flags.len)];
        const mode = rng.uintLessThan(u8, 5);
        const arg = switch (mode) {
            0 => try arena.print("u:{s}", .{tag}),
            1 => try arena.print("{s}:", .{tag}),
            2 => try arena.print(":{s}", .{tag}),
            3 => try arena.print("'u:p@{s}'", .{tag}),
            else => try arena.print("$U:{s}", .{tag}),
        };
        const sep = seps[rng.uintLessThan(usize, seps.len)];
        const other = non_curl[rng.uintLessThan(usize, non_curl.len)];
        const cmd = try arena.print("curl -s {s}{s} https://example.com{s}{s} keep{d}", .{ fl, arg, sep, other, iter });
        const m_cmd = try maskSecretsCutShort(arena, cmd);
        try std.testing.expect(std.mem.find(u8, m_cmd, tag) == null);
        const keep = try arena.print("keep{d}", .{iter});
        try std.testing.expect(std.mem.find(u8, m_cmd, keep) != null);

        const sym = if (rng.boolean())
            try arena.print("curl -u $U_{d}:$P_{d} https://example.com", .{ iter, iter })
        else
            try arena.print("curl -u \"$U_{d}:$P_{d}\" https://example.com", .{ iter, iter });
        try std.testing.expectEqualStrings(sym, try maskSecretsCutShort(arena, sym));
    }
}
