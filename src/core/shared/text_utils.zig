const std = @import("std");
const debug_trace = @import("debug_trace.zig");
const display_width = @import("display_width.zig");
const ascii_case = @import("ascii_case.zig");
const testing_allocator = @import("testing_allocator.zig");
const url_reader = @import("url_reader.zig");

pub const containsIgnoreCase = ascii_case.containsIgnoreCase;
pub const hasMajorVersionAtLeast = ascii_case.hasMajorVersionAtLeast;
pub const hasWordIgnoreCase = ascii_case.hasWordIgnoreCase;

pub noinline fn writeJsonString(writer: *std.Io.Writer, value: []const u8) std.Io.Writer.Error!void {
    return std.json.Stringify.encodeJsonString(value, .{}, writer);
}

pub noinline fn writeJsonOptionalString(writer: *std.Io.Writer, value: ?[]const u8) std.Io.Writer.Error!void {
    if (value) |s| return writeJsonString(writer, s);
    return writer.writeAll("null");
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

pub const HeadRounding = enum { down, up };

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

pub const EncodedText = struct {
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
        const token_len = terminalSafeEncodedTokenLen(encoded[start..]);
        const token = encoded[start .. start + token_len];
        width -|= display_width.visibleWidth(token);
        start += token_len;
    }
    // The marks of the last character the cut leaves out would join what the
    // caller draws before the kept end, so they stay out too.
    return encoded[display_width.zeroWidthMarksEnd(encoded, start)..];
}

pub fn prefixTerminalSafeByWidth(
    encoded: []const u8,
    max_width: usize,
) []const u8 {
    var width: usize = 0;
    var end: usize = 0;
    while (end < encoded.len) {
        const token_len = terminalSafeEncodedTokenLen(encoded[end..]);
        const token_end = @min(encoded.len, end + token_len);
        const token = encoded[end..token_end];
        const token_width = display_width.visibleWidth(token);
        if (width + token_width > max_width) break;
        width += token_width;
        end = token_end;
    }
    return encoded[0..end];
}

fn terminalSafeEncodedTokenLen(encoded: []const u8) usize {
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
    return @min(
        encoded.len,
        std.unicode.utf8ByteSequenceLength(encoded[0]) catch 1,
    );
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

/// `raw` as a `{f}` format argument, written with the visible escapes
/// `encodeTerminalSafe` uses, without allocating or shortening it. Messages
/// use it to quote a word from the command line, the environment, or a file,
/// so the terminal shows the word instead of acting on its escape sequences.
pub fn terminalSafe(raw: []const u8) TerminalSafe {
    return .{ .raw = raw };
}

const TerminalSafe = struct {
    raw: []const u8,

    pub fn format(self: TerminalSafe, writer: *std.Io.Writer) std.Io.Writer.Error!void {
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
/// UTF-8 with no C1 control.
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
/// break is dropped, and every other control byte, C1 control, and invalid
/// UTF-8 byte becomes the visible escape `encodeTerminalSafe` writes. Unlike
/// `appendTerminalSafeLine`, it keeps zero-width joiners, direction marks,
/// and other invisible format characters, which emoji sequences and some
/// scripts need.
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

    // A joined emoji, a zero-width non-joiner, and a right-to-left mark stay.
    const joined = "team \u{1f469}\u{200d}\u{1f4bb} \u{200c}\u{200f}";
    try std.testing.expect(isTerminalSafeText(joined));
    out.clearRetainingCapacity();
    try appendTerminalSafeText(alloc, &out, joined);
    try std.testing.expectEqualStrings(joined, out.items);
    for ([_][]const u8{ "a\x1bb", "a\xc2\x9bb", "a\r\nb", "a\x7fb", "a\xffb" }) |raw| {
        try std.testing.expect(!isTerminalSafeText(raw));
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

pub fn clippedLabel(buf: []u8, text: []const u8, max_len: usize) []const u8 {
    if (buf.len == 0 or max_len == 0) return "";
    if (display_width.visibleWidth(text) <= max_len) return text;

    const keep_limit = if (max_len > 3) max_len - 3 else 0;
    const prefix = display_width.prefixByWidth(text, keep_limit);
    const keep = @min(prefix.len, buf.len);
    if (keep == 0) return display_width.prefixByWidth(text, max_len);

    @memcpy(buf[0..keep], prefix[0..keep]);
    if (keep + 3 <= buf.len) {
        @memcpy(buf[keep .. keep + 3], "...");
        return buf[0 .. keep + 3];
    }
    return buf[0..keep];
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
    var spans: DoorSpans = .init(text);
    var written: usize = 0;
    var modified = false;
    while (spans.next()) |span| {
        modified = true;
        const value = text[span.prefix_end..][0..span.value_len];
        try writer.writeAll(text[written..span.prefix_end]);
        // A URL is kept whole, as `SecretValues.collect` keeps it.
        if (values) |collected| try collected.putSpan(arena, text, span);
        switch (span.shows) {
            .marker => try writer.writeAll(redaction_marker),
            .url_display => try url_reader.writeDisplay(writer, value),
            .url_hidden => try writer.writeAll(url_reader.unreadable_text),
        }
        debug_trace.logf("core", "secret redacted kind={s} bytes={d}", .{ span.kind, span.value_len });
        written = span.prefix_end + span.value_len;
    }
    if (!modified) return false;
    try writer.writeAll(text[written..]);
    return true;
}

/// Whether `maskSecrets` masks the byte at `index` of `text` as part of a
/// secret value or a URL that starts at or before it, such as the value of
/// an `API_KEY=` that ends at `index`.
pub fn secretValueCovers(text: []const u8, index: usize) bool {
    var spans: DoorSpans = .init(text);
    while (spans.nextBefore(index + 1)) |span| {
        if (span.prefix_end <= index and index < span.prefix_end + span.value_len) return true;
    }
    return false;
}

/// The text that replaces each secret span in masked output.
const redaction_marker = "[redacted]";

/// `maskSecrets` for the crash handler. It writes the masked `text` into `out`
/// and returns the part that was written. It allocates nothing, takes no lock,
/// and logs nothing, so the crash handler may call it.
///
/// The result is always a prefix of what `maskSecrets` returns. A marker is
/// written whole or not at all, so none is cut, and no secret byte is written.
/// Only the start of a new secret is limited: one that starts past the room left
/// in `out` could never be written, so it is not searched for. `findSecretSpan`
/// still reads all of `text`, so a secret that starts inside `out` and runs past
/// its end is matched whole.
pub fn maskSecretsInto(out: []u8, text: []const u8) []const u8 {
    return maskSecretsIntoScan(out, text).masked;
}

/// What `maskSecretsIntoScan` wrote, and how far its span search read in `text`.
const IntoScan = struct { masked: []const u8, searched_to: usize };

/// `maskSecretsInto`, which also reports how far the span search read. A test
/// uses `searched_to` to pin the bound: the search never reads past the room
/// left in `out` for a new secret.
fn maskSecretsIntoScan(out: []u8, text: []const u8) IntoScan {
    var spans: DoorSpans = .init(text);
    var used: usize = 0;
    var written: usize = 0;
    while (out.len > used) {
        const limit = written + (out.len - used);
        const span = spans.nextBefore(limit) orelse {
            _ = copyPrefixInto(out, &used, text[written..]);
            break;
        };
        if (!copyPrefixInto(out, &used, text[written..span.prefix_end])) break;
        switch (span.shows) {
            .marker => if (!copyWholeInto(out, &used, redaction_marker)) break,
            .url_hidden => if (!copyWholeInto(out, &used, url_reader.unreadable_text)) break,
            // Door 1 writes to a writer and allocates nothing. When its
            // display does not fit, none of it counts, so no marker is cut.
            .url_display => {
                var room: std.Io.Writer = .fixed(out[used..]);
                url_reader.writeDisplay(&room, text[span.prefix_end..][0..span.value_len]) catch break;
                used += room.end;
            },
        }
        written = span.prefix_end + span.value_len;
    }
    return .{ .masked = out[0..used], .searched_to = spans.searchedTo() };
}

/// Copies all of `bytes` into `out` after `used` when they fit, and returns
/// whether they did.
fn copyWholeInto(out: []u8, used: *usize, bytes: []const u8) bool {
    if (out.len - used.* < bytes.len) return false;
    @memcpy(out[used.*..][0..bytes.len], bytes);
    used.* += bytes.len;
    return true;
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
        const got = maskSecretsInto(&buf, input);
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
            const got = maskSecretsInto(&buf, &input);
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
    const scan = maskSecretsIntoScan(&buf, &text);
    try std.testing.expectEqualSlices(u8, text[0..512], scan.masked);
    // The search stopped at the buffer end and never reached the secret at 60000.
    try std.testing.expectEqual(buf.len, scan.searched_to);
}

test "maskSecretsInto writes the marker whole or not at all at the buffer end" {
    const token = "sk-ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    const input = "xxxxx " ++ token;
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("xxxxx [redacted]", maskSecretsInto(buf[0..16], input));
    try std.testing.expectEqualStrings("xxxxx ", maskSecretsInto(buf[0..15], input));
    try std.testing.expectEqualStrings("xxxxx ", maskSecretsInto(buf[0..6], input));
    try std.testing.expectEqualStrings("xxxxx", maskSecretsInto(buf[0..5], input));
    try std.testing.expectEqualStrings("xxxx", maskSecretsInto(buf[0..4], input));
    try std.testing.expectEqualStrings("", maskSecretsInto(buf[0..0], input));
    try std.testing.expectEqualStrings("[redacted]", maskSecretsInto(buf[0..10], token));
    try std.testing.expectEqualStrings("", maskSecretsInto(buf[0..9], token));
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
                const got = maskSecretsInto(buf[0..size], text);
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

// A text rule key at the end of a URL, with a value past the URL's end, is
// the URL's own: door 1 shows the key, and the bytes after the URL show as
// text. `maskSecretsInto` finds the URL first when the key lies past the room
// in `out`, so it must give the same.
test "maskSecretsInto and maskSecrets agree on a credential key that ends a URL" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    // A path long enough that the key lies past the room in a small `out`.
    const path = "aaaaaaaaaa" ++ "aaaaaaaaaa" ++ "aaaaaaaaaa" ++ "aaaaaaaaaa" ++ "aaaaaaaaaa" ++ "aaaaaaaaaa" ++ "aaaaaaaaaa" ++ "aaaaaaaaaa";
    const text = "(https://example.com/" ++ path ++ "?token=\"} tail";
    const want = try maskSecrets(arena_state.allocator(), text);
    try std.testing.expectEqualStrings("(https://example.com/" ++ path ++ "?token=[redacted]\"} tail", want);
    var buf: [160]u8 = undefined;
    for (0..text.len + 8) |size| {
        const got = maskSecretsInto(buf[0..size], text);
        try std.testing.expect(std.mem.startsWith(u8, want, got));
    }
}

// A URL in a JSON string shows through door 1 or as `[redacted URL]`, cut
// to its string, so the masked document stays JSON: an escaped quote or a
// backslash before the closing quote, and an `@` run that would read on
// past it, never take the string's end with them.
test "a URL inside a JSON string keeps the masked document valid JSON at every door" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { input: []const u8, shown: ?[]const u8 }{
        .{ .input = "{\"output\":\"see https://user:tok_test_J1@h.com/x now\"}", .shown = "https://[redacted]@h.com/x" },
        .{ .input = "{\"a\":\"https://h.com/tok_test_J2\\\\\",\"b\":\"x\"}", .shown = "https://h.com/[redacted]" },
        .{ .input = "{\"a\":\"https://h.com/p'tok_test_J3@\\\\\",\"b\":\"https://u:tok_test_J4@h2/\"}", .shown = null },
        .{ .input = "{\"u\":\"https://a.com/x\\\"tok_test_J5@b\"}", .shown = null },
        .{ .input = "[\"http://h.com/p?q=1&token=tok_test_J6\",\"ftp://u@tok_test_J7\"]", .shown = "http://h.com/p?q=1&token=[redacted]" },
    }) |case| {
        errdefer std.debug.print("input: {s}\n", .{case.input});
        try std.testing.expect(try std.json.validate(arena, case.input));
        const masked = try maskSecrets(arena, case.input);
        var buf: [256]u8 = undefined;
        for ([_][]const u8{ masked, try maskToolSecrets(arena, case.input), maskSecretsInto(&buf, case.input) }) |out| {
            errdefer std.debug.print("masked: {s}\n", .{out});
            try std.testing.expect(std.mem.find(u8, out, "tok_test_") == null);
            try std.testing.expect(try std.json.validate(arena, out));
            if (case.shown) |shown| try std.testing.expect(std.mem.find(u8, out, shown) != null);
        }
    }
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
    /// Whether a URL that hides counts as a secret span (`matchesHidingUrl`).
    with_urls: bool = true,
    /// Where the password and cookie rules read, set on the first call.
    reader: ?SegmentReader = null,
    /// Where the last span returned ends: a text that stops reading as JSON
    /// is read again as plain text from there.
    returned_end: usize = 0,
    /// Where the last URL read ends. No URL is looked for before it: a URL
    /// that starts inside one is part of it, as door 2's `UrlSpans` reads it,
    /// so each byte is read for URLs once and a run of nested URLs is not
    /// read again from each of its starts.
    url_end: usize = 0,
    /// `readsAsJsonDocument(text)`, read once, for the URLs' runs.
    json_document: ?bool = null,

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
            if (!reader.advanceTo(self.at)) {
                // No span starts in JSON text between the last span and here,
                // so it is read again as plain text from that span's end.
                self.at = self.returned_end;
                self.url_end = @min(self.url_end, self.at);
                self.reader = .plainAt(self.text, self.at);
                continue;
            }
            const rule_span = reader.memberValue() orelse
                findKnownSecretSpan(self.text, self.at) orelse
                if (insideWord(self.text, self.at)) null else if (reader.ruleAt()) |rule| matchesPasswordOrCookie(rule) else null;
            const url_span = if (self.with_urls and self.at >= self.url_end) url: {
                if (self.json_document == null) self.json_document = readsAsJsonDocument(self.text);
                const url = urlAt(self.text, self.at, self.json_document.?) orelse break :url null;
                self.url_end = url.end;
                break :url url.span;
            } else null;
            if (unionSpan(url_span, rule_span)) |whole| {
                const covered = if (whole.structured) coverSecrets(reader.seg, whole) else whole;
                if (reader.inJsonString(covered)) |kept| {
                    self.at = kept.prefix_end + kept.value_len;
                    self.returned_end = self.at;
                    return kept;
                }
            }
            self.at += 1;
        }
        return null;
    }

    /// Moves the search on to `to`, past a span that door 2 wrote over.
    fn skipTo(self: *SecretSpans, to: usize) void {
        self.at = @max(self.at, to);
        self.returned_end = @max(self.returned_end, to);
    }

    /// `span`, which starts at or after where the search stands, cut to the
    /// whole units of the JSON string it starts in
    /// (`SegmentReader.inJsonString`); in plain text `span`. Null when the
    /// text stops reading as JSON before the span, or the span starts outside
    /// every string. It changes nothing but how far the reader has read.
    fn cutInString(self: *SecretSpans, span: SecretSpan) ?SecretSpan {
        if (self.reader == null) {
            self.reader = .init(self.text);
            self.returned_end = self.at;
        }
        const reader = &self.reader.?;
        if (!reader.advanceTo(span.prefix_end)) return null;
        return reader.inJsonString(span);
    }

    /// Reads the text again as plain text from the last span's end, as
    /// `nextBefore` does where the text stops reading as JSON.
    fn readAsPlainText(self: *SecretSpans) void {
        self.at = self.returned_end;
        self.url_end = @min(self.url_end, self.at);
        self.reader = .plainAt(self.text, self.at);
    }
};

/// The spans that door 2 writes over, in order: each secret that the text
/// rules find (`SecretSpans`), and each URL (`UrlSpans`). An http or https
/// URL shows as `url_reader.writeDisplay` shows it, and a text rule match
/// that starts inside it is its own, since door 1 is the rule there. A URL
/// of another scheme shows as written, with the text rules on it, unless it
/// holds an `@`, `?`, `#`, `;` or `%`: then it shows as `[redacted URL]`. A
/// secret that covers the start of a URL, such as `API_KEY=https://...`,
/// hides the whole URL with it.
///
/// The next URL is found first, and the text rules look only for a secret
/// that starts before it, so the search never reads inside an http URL and
/// a cut-short `maskSecretsInto` finds the same spans. In a JSON document a
/// URL's span is cut to the string it starts in, as `SecretSpans` cuts its
/// own, so the masked document stays valid JSON.
const DoorSpans = struct {
    text: []const u8,
    secrets: SecretSpans,
    urls: UrlSpans,
    pending_url: ?UrlSpan = null,
    /// The value after the URL span just returned (`quotedValueAfter`),
    /// returned next.
    pending_value: ?SecretSpan = null,

    fn init(text: []const u8) DoorSpans {
        return .{ .text = text, .secrets = .{ .text = text, .with_urls = false }, .urls = .{ .text = text } };
    }

    fn next(self: *DoorSpans) ?SecretSpan {
        return self.nextBefore(self.text.len);
    }

    /// How far the searches read, for `maskSecretsIntoScan`'s bound.
    fn searchedTo(self: DoorSpans) usize {
        return @max(self.secrets.at, self.urls.at);
    }

    /// The next span that starts before `limit`, as `SecretSpans.nextBefore`.
    fn nextBefore(self: *DoorSpans, limit: usize) ?SecretSpan {
        while (true) {
            if (self.pending_value) |value| {
                // Both searches already stand past it, so nothing else starts
                // before it.
                if (value.prefix_end >= limit) return null;
                self.pending_value = null;
                return value;
            }
            if (self.pending_url == null) self.pending_url = self.nextUrl(limit);
            const url = self.pending_url orelse return self.secrets.nextBefore(limit);
            if (self.secrets.nextBefore(@min(limit, url.start))) |secret| {
                const secret_end = secret.prefix_end + secret.value_len;
                if (secret_end <= url.start) return secret;
                // The secret covers the URL's start, as in
                // `API_KEY=https://...`, so the URL hides with it.
                self.pending_url = null;
                var whole = secret;
                whole.value_len = @max(secret_end, url.end) - secret.prefix_end;
                // The secret's own start is in a string, so this cut never
                // fails; were it to, the whole span hides.
                const kept = self.secrets.cutInString(whole) orelse whole;
                const kept_end = kept.prefix_end + kept.value_len;
                self.secrets.skipTo(kept_end);
                self.urls.at = @max(self.urls.at, kept_end);
                self.pending_value = self.quotedValueAfter(url, kept_end);
                return kept;
            }
            const whole: SecretSpan = .{
                .prefix_end = url.start,
                .value_len = url.end - url.start,
                .kind = "url",
                .shows = switch (url.shows) {
                    .display => .url_display,
                    .hidden => .url_hidden,
                    // Door 1 shows it as written, and no text rule reads
                    // inside it.
                    .as_written => .marker,
                },
            };
            // Null when the text stops reading as JSON before the URL, or
            // the URL starts outside every string: the text rules then read
            // the text again as plain text, up to the URL.
            const kept = self.secrets.cutInString(whole) orelse {
                self.secrets.readAsPlainText();
                continue;
            };
            self.pending_url = null;
            self.secrets.skipTo(kept.prefix_end + kept.value_len);
            self.pending_value = self.quotedValueAfter(url, kept.prefix_end + kept.value_len);
            if (url.shows == .as_written) continue;
            return kept;
        }
    }

    /// The value that a shell word joins to `url` after a quote ends it,
    /// when the URL's last part is a secret's key: `'value'` in
    /// `https://host/p?token='value'`, or `value` in
    /// `"https://host/p?token="value`, whose quote closes the URL's own
    /// string. The text rules look only before a URL and the URL ends at the
    /// quote, so the value hides here, to its closing quote, its word's end,
    /// or its line's end. A value must start with a byte a secret can start
    /// with, so a quote that closes a string before `}`, `,` or a space opens
    /// none, and a value outside the JSON string the URL is in is no value.
    /// Only what lies past `covered_end`, the end of the span that hid the
    /// URL, hides here.
    fn quotedValueAfter(self: *DoorSpans, url: UrlSpan, covered_end: usize) ?SecretSpan {
        const text = self.text;
        if (url.end >= text.len or (text[url.end] != '\'' and text[url.end] != '"')) return null;
        const value_start = if (url.start > 0 and text[url.start - 1] == text[url.end]) url.end + 1 else url.end;
        if (value_start >= text.len) return null;
        const first = if (text[value_start] == '\'' or text[value_start] == '"') value_start + 1 else value_start;
        if (first >= text.len or !inSecretRun(text[first])) return null;
        const part_start = url.start + 1 + (std.mem.findLastAny(u8, text[url.start..url.end], "?&;#/") orelse return null);
        const eq = std.mem.findScalarPos(u8, text[0..url.end], part_start, '=') orelse return null;
        if (!isSecretKey(text[part_start..eq])) return null;
        const value = assignmentValueSpan(text, part_start, value_start) orelse return null;
        // In a JSON string a `"` is the escape `\"`, whose backslash is not
        // the value's.
        const end = beforeQuoteEscape(text, value.prefix_end, value.prefix_end + value.value_len);
        if (end <= value.prefix_end or value.prefix_end < covered_end) return null;
        const kept = self.secrets.cutInString(.{ .prefix_end = value.prefix_end, .value_len = end - value.prefix_end, .kind = "assignment", .quote = value.quote }) orelse return null;
        const kept_end = kept.prefix_end + kept.value_len;
        self.secrets.skipTo(kept_end);
        self.urls.at = @max(self.urls.at, kept_end);
        return kept;
    }

    /// The next URL that door 2 writes over or whose inside the text rules
    /// leave to door 1: every http or https URL, and one of another scheme
    /// that hides. One of another scheme that shows as written is text.
    fn nextUrl(self: *DoorSpans, limit: usize) ?UrlSpan {
        while (self.urls.nextBefore(limit)) |url| {
            if (url.shows == .as_written and !url.http) continue;
            return url;
        }
        return null;
    }
};

/// Where a URL that hides (`matchesHidingUrl`) and a text rule both match at
/// one place, the span that covers both, so the larger one wins. It keeps the
/// rule's fields, which the passes after it read, but a quote that ends the
/// rule's value no longer ends a span that the URL runs on past.
fn unionSpan(url: ?SecretSpan, rule: ?SecretSpan) ?SecretSpan {
    const found = rule orelse return url;
    const hiding = url orelse return found;
    const found_end = found.prefix_end + found.value_len;
    const hiding_end = hiding.prefix_end + hiding.value_len;
    var both = found;
    both.prefix_end = @min(found.prefix_end, hiding.prefix_end);
    both.value_len = @max(found_end, hiding_end) - both.prefix_end;
    if (hiding_end > found_end) both.quote = null;
    return both;
}

/// The bytes that end a URL in free text.
const url_end_bytes = " \t\r\n\"'<>`";

/// Where the run after a URL's end byte ends: at the next space, or at the
/// next `"` that closes a JSON string (`QuoteStop`), so a URL never takes in
/// the fields after its own string. The run starts after the end byte, and a
/// URL that a space or such a quote ends has none.
fn urlRunEnd(text: []const u8, from: usize, stop: QuoteStop) usize {
    var at = from;
    while (at < text.len) : (at += 1) {
        if (isUrlSpace(text[at])) return at;
        if (closesJsonString(text, at, stop)) return at;
    }
    return text.len;
}

/// Which `"` that no `\` escapes ends a URL's run, as the quote that closes
/// a JSON string (`quoteStop`).
const QuoteStop = enum {
    /// Every one: in a JSON document a quote inside a string is the escape
    /// `\"`.
    every,
    /// One that JSON can close a string with: after it, and any space, comes
    /// the text's end, `,`, `:`, `]` or `}`.
    closing,
    /// None.
    none,
};

/// The quotes that end the run of the URL at `start`. In plain text, such as
/// a decoded shell command, a quote is the shell's own, as in
/// `https://user:"pass"@host` or `https://"user":"pass"@host`, and cuts no
/// user info off its `@`. Only a URL that opens a string, right after a `"`,
/// can end at a quote there, so the next field of a quoted JSON fragment
/// stays out of it.
fn quoteStop(json_document: bool, text: []const u8, start: usize) QuoteStop {
    if (json_document) return .every;
    const opens_string = start > 0 and text[start - 1] == '"' and (start < 2 or text[start - 2] != '\\');
    return if (opens_string) .closing else .none;
}

fn closesJsonString(text: []const u8, at: usize, stop: QuoteStop) bool {
    if (text[at] != '"' or (at > 0 and text[at - 1] == '\\')) return false;
    switch (stop) {
        .every => return true,
        .none => return false,
        .closing => {
            var next = at + 1;
            while (next < text.len and isUrlSpace(text[next])) next += 1;
            return next == text.len or std.mem.findScalar(u8, ",:]}", text[next]) != null;
        },
    }
}

/// Whether `text` reads as a JSON document: its first byte past any space is
/// `{` or `[`. `SegmentReader` and the URL runs (`quoteStop`) share it.
fn readsAsJsonDocument(text: []const u8) bool {
    var first: usize = 0;
    while (first < text.len and std.ascii.isWhitespace(text[first])) first += 1;
    return first < text.len and (text[first] == '{' or text[first] == '[');
}

/// The most bytes past a URL's end that `shellWordUserInfoEnd` reads of its
/// shell word. User info that a shell word quotes is a name and a password,
/// far shorter, and the bound keeps a text of many URL starts to one short
/// read for each.
const max_shell_user_info_bytes = 1024;

/// Where the URL at `start` ends when a quote at `end` cuts its authority
/// short and the rest of its shell word holds an `@`: at the first end byte
/// past the word's last `@`, so all before that `@` is user info. A shell
/// joins the word's quoted pieces into one URL, as `https://bob:pw@host/p`
/// from `"https://"bob":"pw"@host/p"`, `'https://'bob':'pw'@host/p'` or
/// `https://bob:"p w"@host/p`. Null in a JSON document, where a `"` that no
/// `\` escapes ends a string, when a `/`, `?` or `#` already ended the
/// authority, or when the word holds no `@`. The word ends at a space or tab
/// outside quotes or at a line break. The URL starts inside the quote right
/// before it, if any, and a quote that the line never closes is no quote
/// from its first space on, so an apostrophe in prose takes in no email
/// after it.
fn shellWordUserInfoEnd(text: []const u8, start: usize, end: usize, json_document: bool) ?usize {
    if (json_document or end >= text.len or (text[end] != '"' and text[end] != '\'')) return null;
    const scheme_end = std.mem.find(u8, text[start..end], "://") orelse return null;
    if (std.mem.findAny(u8, text[start + scheme_end + 3 .. end], "/?#") != null) return null;
    var quote: ?u8 = if (start > 0 and (text[start - 1] == '"' or text[start - 1] == '\'')) text[start - 1] else null;
    var last_at: ?usize = null;
    // The first space inside the open quote, and the last `@` before it.
    var quoted_space: ?usize = null;
    var at_before_space: ?usize = null;
    const limit = @min(text.len, end + max_shell_user_info_bytes);
    var at = end;
    while (at < limit) : (at += 1) {
        const byte = text[at];
        if (byte == '\n' or byte == '\r') break;
        if (quote) |open| {
            if (byte == open and !(open == '"' and text[at - 1] == '\\')) {
                quote = null;
                quoted_space = null;
            } else if ((byte == ' ' or byte == '\t') and quoted_space == null) {
                quoted_space = at;
                at_before_space = last_at;
            }
        } else if (byte == ' ' or byte == '\t') {
            break;
        } else if (byte == '"' or byte == '\'') {
            quote = byte;
        }
        if (byte == '@') last_at = at;
    }
    if (quote != null and quoted_space != null) last_at = at_before_space;
    const user_info_end = last_at orelse return null;
    return std.mem.findAnyPos(u8, text, user_info_end + 1, url_end_bytes) orelse text.len;
}

fn isUrlSpace(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\r' or byte == '\n';
}

const UrlShows = enum { display, hidden, as_written };

const UrlSpan = struct {
    start: usize,
    end: usize,
    /// An `http` or `https` URL, which door 1 reads.
    http: bool,
    shows: UrlShows,
};

/// The URLs of a free text, in order. One starts at `http:` or `https:` in
/// any case, anywhere, or at any other scheme followed by `://`, and runs to
/// the first byte of `url_end_bytes`. When an `@` follows in the run after
/// that byte (`urlRunEnd`), it runs to the run's end, so a quote in user
/// info, as in `https://user:12'ss@host` or `https://user:"pass"@host`,
/// cannot cut it. Each byte is read a few times at most.
const UrlSpans = struct {
    text: []const u8,
    at: usize = 0,
    /// `readsAsJsonDocument(text)`, read once.
    json_document: ?bool = null,
    next_run_end: [3]?usize = @splat(null),
    next_at_sign: ?usize = null,

    fn nextBefore(self: *UrlSpans, limit: usize) ?UrlSpan {
        const text = self.text;
        const end_limit = @min(limit, text.len);
        while (self.at < end_limit) : (self.at += 1) {
            const http = urlStartAt(text, self.at) orelse continue;
            const start = self.at;
            var end = std.mem.findAnyPos(u8, text, start, url_end_bytes) orelse text.len;
            var runs_on = false;
            if (self.json_document == null) self.json_document = readsAsJsonDocument(text);
            const stop = quoteStop(self.json_document.?, text, start);
            if (shellWordUserInfoEnd(text, start, end, self.json_document.?)) |user_info_end| {
                end = user_info_end;
                runs_on = true;
            } else if (end < text.len and !isUrlSpace(text[end]) and !closesJsonString(text, end, stop)) {
                const run_end = self.runEnd(end + 1, stop);
                if (nextOf(text, end, "@", &self.next_at_sign) < run_end) {
                    end = run_end;
                    runs_on = true;
                }
            }
            if (!runs_on) end = proseUrlEnd(text, start, end);
            self.at = end;
            const span = text[start..end];
            if (isBareScheme(span)) continue;
            const shows: UrlShows = if (http)
                (if (url_reader.showsAsWritten(span)) .as_written else .display)
            else if (std.mem.findAny(u8, span, "@?#;%") != null)
                .hidden
            else
                .as_written;
            return .{ .start = start, .end = end, .http = http, .shows = shows };
        }
        return null;
    }

    /// `urlRunEnd`, kept for the next URL as `nextOf` keeps its answer, one
    /// answer for each `QuoteStop`.
    fn runEnd(self: *UrlSpans, from: usize, stop: QuoteStop) usize {
        const kept = &self.next_run_end[@backingInt(stop)];
        if (kept.*) |known| {
            if (known >= from) return known;
        }
        const found = urlRunEnd(self.text, from, stop);
        kept.* = found;
        return found;
    }
};

/// Where a URL that prose ends at `end` ends: before the punctuation that
/// closes a sentence or a bracket around it, such as the `.` of
/// `http://127.0.0.1:8080.` or the `)` of a Markdown link
/// `[docs](https://example.com)`. A `)`, `]` or `}` stays when the URL opens
/// one, as in `https://en.wikipedia.org/wiki/Zig_(language)`, and a run of
/// dots stays, since it marks a cut (`maskSecretsCutShort`). The bytes it
/// leaves out are text again, and the text rules read them. The brackets
/// are counted once and the count follows each cut, so a URL that a run of
/// closing brackets ends costs one pass, not one for each bracket.
fn proseUrlEnd(text: []const u8, start: usize, end: usize) usize {
    const pairs = [_][2]u8{ .{ '(', ')' }, .{ '[', ']' }, .{ '{', '}' } };
    var opens: [pairs.len]usize = @splat(0);
    var closes: [pairs.len]usize = @splat(0);
    for (text[start..end]) |byte| {
        for (pairs, &opens, &closes) |pair, *open_count, *close_count| {
            if (byte == pair[0]) open_count.* += 1;
            if (byte == pair[1]) close_count.* += 1;
        }
    }
    var cut = end;
    while (cut > start) {
        const byte = text[cut - 1];
        if (byte == '.' and cut - start >= 2 and text[cut - 2] == '.') break;
        const pair: ?usize = switch (byte) {
            ')' => 0,
            ']' => 1,
            '}' => 2,
            '.', ',', ';', ':', '!', '?' => null,
            else => break,
        };
        if (pair) |index| {
            if (opens[index] >= closes[index]) break;
            closes[index] -= 1;
        }
        cut -= 1;
    }
    return cut;
}

/// Whether a URL in prose is only its scheme and `://`, such as the
/// `http://` of "an http:// address": a word, with nothing to mask.
fn isBareScheme(url: []const u8) bool {
    const at = std.mem.find(u8, url, "://") orelse return false;
    return at + "://".len == url.len;
}

test "every mask hides a quoted credential that a shell word joins to a URL ending in its key, and a JSON string's end stays" {
    // The URL ends at the quote; the quoted value after it is the token's
    // (finding #162). In raw JSON the quote is the escape `\"`, and a bare
    // `"` after the key ends the string, so nothing after it is a value.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const texts = [_][]const u8{
        "curl https://api.example.com/v1?token='opaque-rule-single' -o out",
        "curl https://api.example.com/v1?a=1&api_key=\"opaque-rule-double\" -o out",
        "curl https://api.example.com/v1?token=abc'opaque-rule-joined'",
        "curl https://api.example.com/v1?token='opaque-rule-open",
        "curl \"https://api.example.com/v1?token=\"opaque-rule-after -o out",
        "curl \"https://api.example.com/v1?token=\"'opaque-rule-after-quoted' -o out",
        "{\"command\":\"curl https://api.example.com/v1?token=\\\"opaque-rule-json\\\" -o out\"}",
        "{\"command\":\"curl \\\"https://api.example.com/v1?token=\\\"opaque-rule-json-after -o out\"}",
    };
    for (texts) |text| {
        var buf: [256]u8 = undefined;
        for ([_][]const u8{ try maskSecrets(arena, text), try maskToolSecrets(arena, text), try maskSecretsCutShort(arena, text), maskSecretsInto(&buf, text) }) |shown| {
            errdefer std.debug.print("text: {s}\nshown: {s}\n", .{ text, shown });
            try std.testing.expect(std.mem.find(u8, shown, "opaque-rule") == null);
            try std.testing.expect(std.mem.find(u8, shown, "api.example.com/v1") != null);
            if (text[0] == '{') try std.testing.expect(try std.json.validate(arena, shown));
        }
    }
    const json_end = "{\"url\":\"https://api.example.com/v1?token=\",\"note\":\"kept\"}";
    const shown = try maskSecrets(arena, json_end);
    try std.testing.expect(try std.json.validate(arena, shown));
    try std.testing.expect(std.mem.find(u8, shown, "\"note\":\"kept\"") != null);
    // A quote that closes the URL's own string before a space opens no value.
    try std.testing.expect(std.mem.endsWith(u8, try maskSecrets(arena, "curl \"https://api.example.com/v1?token=\" -H kept"), "\" -H kept"));
}

test "every mask hides a URL password that a shell word quotes, and a JSON string's end still ends the URL" {
    // A `"` ends a URL's run only where JSON can close a string there, so a
    // shell word's quotes around user info no longer cut the URL before its
    // `@` (finding #169).
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const texts = [_][]const u8{
        "curl https://alice:\"opaque-userinfo-dq1\"@api.example.com/v1",
        "curl https://\"bob\":\"opaque-userinfo-dq2\"@api.example.com/v1 -o out",
        "curl https://carol:'opaque-userinfo-sq'@api.example.com/v1",
        "curl \"https://dave:\"opaque-userinfo-dq3\"@api.example.com/v1\"",
        // A URL that opens a shell string, with its user info in later quoted
        // pieces of the same word, which the shell joins into one URL.
        "curl \"https://\"erin\":\"opaque-userinfo-word1\"@api.example.com/v1\" -o out",
        "curl 'https://'fay':'opaque-userinfo-word2'@api.example.com/v1'",
        "curl https://\"gus:opaque-userinfo-word3\"@api.example.com/v1",
        "{\"command\":\"curl https://alice:\\\"opaque-userinfo-json1\\\"@api.example.com/v1\"}",
        "{\"command\":\"curl https://\\\"bob\\\":\\\"opaque-userinfo-json2\\\"@api.example.com/v1\"}",
    };
    for (texts) |text| {
        var buf: [256]u8 = undefined;
        for ([_][]const u8{ try maskSecrets(arena, text), try maskToolSecrets(arena, text), try maskSecretsCutShort(arena, text), maskSecretsInto(&buf, text) }) |shown| {
            errdefer std.debug.print("text: {s}\nshown: {s}\n", .{ text, shown });
            try std.testing.expect(std.mem.find(u8, shown, "opaque-userinfo") == null);
            // A JSON escape in user info leaves the URL unreadable, so it
            // hides whole there.
            if (text[0] == '{')
                try std.testing.expect(try std.json.validate(arena, shown))
            else
                try std.testing.expect(std.mem.find(u8, shown, "@api.example.com/v1") != null);
        }
    }
    // A quoted password with a space in it is one shell word too.
    for ([_][]const u8{
        "curl https://hal:\"opaque-userinfo spaced\"@api.example.com/v1 -o out",
        "curl \"https://\"ivy\":'opaque-userinfo spaced'\"@api.example.com/v1\"",
    }) |text| {
        var buf: [256]u8 = undefined;
        for ([_][]const u8{ try maskSecrets(arena, text), try maskToolSecrets(arena, text), try maskSecretsCutShort(arena, text), maskSecretsInto(&buf, text) }) |shown| {
            errdefer std.debug.print("text: {s}\nshown: {s}\n", .{ text, shown });
            try std.testing.expect(std.mem.find(u8, shown, "opaque-userinfo") == null);
        }
    }
    // The quote that closes a URL's string before `,`, `]`, `}` or a member's
    // `:` ends it, so the next field's `@` takes nothing in, in a JSON
    // document or in plain text that quotes one. An email that a space
    // keeps apart from a URL in prose is no user info, also after a quote
    // that the line never closes.
    for ([_][]const u8{
        "[\"https://api.example.com/v1\",\"ops@example.com\"]",
        "{\"url\":\"https://api.example.com/v1\",\"mail\":\"ops@example.com\"}",
        "{\"https://api.example.com\":\"ops@example.com\"}",
        "{\"url\":\"https://example.com/\",\"note\":\"a@b\"}",
        "{\"url\":\"https://example.com\",\"note\":\"a@b\"}",
        "sent {\"url\":\"https://api.example.com/v1\",\"mail\":\"ops@example.com\"}",
        "sent [\"https://api.example.com\" , \"ops@example.com\"]",
        "See https://example.com/docs or mail ops@example.com.",
        "See https://example.com or mail ops@example.com.",
        "See \"https://example.com\" or mail ops@example.com.",
        "It's at https://example.com' or mail ops@example.com.",
    }) |text| {
        errdefer std.debug.print("text: {s}\n", .{text});
        try std.testing.expectEqualStrings(text, try maskSecrets(arena, text));
    }
}

test "maskSecrets trims a URL that a long run of closing brackets ends in one pass" {
    // A file a command prints can end a URL with any run of brackets; each
    // cut must not count the URL's brackets again (`proseUrlEnd`).
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const url = "https://user:tok_test_secret@example.com/p";
    const run_bytes = 256 * 1024;
    for ([_]u8{ ')', ']', '}' }) |closer| {
        const text = try arena.alloc(u8, url.len + run_bytes);
        @memcpy(text[0..url.len], url);
        @memset(text[url.len..], closer);
        const masked = try maskSecrets(arena, text);
        try std.testing.expect(std.mem.find(u8, masked, "tok_test_") == null);
        try std.testing.expect(std.mem.find(u8, masked, "example.com/p") != null);
        try std.testing.expect(std.mem.endsWith(u8, masked, text[text.len - 64 ..]));
    }
}

test "masking reads a long run of nested readable URLs in one pass" {
    // A reply can repeat URL starts in one URL's path; the scan must not read
    // the rest again from each start (`SecretSpans.url_end`).
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const unit = "https://a.example/";
    const units = 256 * 1024 / unit.len;
    const text = try arena.alloc(u8, units * unit.len);
    for (0..units) |index| @memcpy(text[index * unit.len ..][0..unit.len], unit);
    var budget: usize = max_piece_compare_bytes;
    // The URL reads, so none of it hides.
    try std.testing.expectEqualStrings(text, try maskSecretsAndPieces(arena, text, &.{}, &.{}, &budget, null));
    try std.testing.expectEqualStrings(text, try maskToolSecrets(arena, text));
    try std.testing.expectEqualStrings(text, try maskSecrets(arena, text));
}

test "maskSecrets leaves prose punctuation around a URL out of it, and a bare scheme as a word" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        "it is not an http:// address",
        "such as http://127.0.0.1:8080.",
        "**bold** and [docs](https://example.com)",
        "see https://en.wikipedia.org/wiki/Zig_(language), then go on!",
        "Use an http:// proxy URL.",
    }) |text| {
        errdefer std.debug.print("text: {s}\n", .{text});
        try std.testing.expectEqualStrings(text, try maskSecrets(arena, text));
    }
    const Case = struct { text: []const u8, shown: []const u8 };
    for ([_]Case{
        .{ .text = "(see https://user:tok_test_P1@h.com/x).", .shown = "(see https://[redacted]@h.com/x)." },
        .{ .text = "at https://h.com/p?token=tok_test_P2.", .shown = "at https://h.com/p?token=[redacted]." },
        // An `@` after the end byte still takes the run in, so nothing is cut.
        .{ .text = "x https://user:12'ss@h.com/y.", .shown = "x https://[redacted]@h.com/y." },
    }) |case| {
        errdefer std.debug.print("text: {s}\n", .{case.text});
        try std.testing.expectEqualStrings(case.shown, try maskSecrets(arena, case.text));
    }
    // A URL that ends in a nested scheme is no bare scheme (the fuzz
    // oracle's find).
    const nested = "(HTTPS://user:tok_test_P3@a.com//\\%3Bs3://pHTTPS:// now";
    try std.testing.expect(std.mem.find(u8, try maskSecrets(arena, nested), "tok_test_P3") == null);
}

/// Whether a URL starts at `at` in free text, and if so, whether it is an
/// `http` or `https` one. A scheme of another name starts at a letter that
/// no scheme byte comes before, and needs `://` after it. A bare `http:` with
/// nothing after it is a word, not a URL.
fn urlStartAt(text: []const u8, at: usize) ?bool {
    const rest = text[at..];
    for ([_][]const u8{ "http:", "https:" }) |scheme| {
        if (std.ascii.startsWithIgnoreCase(rest, scheme)) {
            return if (rest.len > scheme.len and std.mem.findScalar(u8, url_end_bytes, rest[scheme.len]) == null) true else null;
        }
    }
    if (!std.ascii.isAlphabetic(rest[0]) or (at > 0 and isUriSchemeByte(text[at - 1]))) return null;
    var end: usize = 0;
    while (end < rest.len and isUriSchemeByte(rest[end])) end += 1;
    return if (std.mem.startsWith(u8, rest[end..], "://")) false else null;
}

fn isUriSchemeByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '+' or byte == '-' or byte == '.';
}

/// The first index at or after `from` in `text` that holds one of `bytes`,
/// or `text.len`. `cache` holds the answer for an earlier `from` no larger
/// than this one, which is still the answer while it is at or after `from`,
/// so a walk with growing starts reads each byte once.
fn nextOf(text: []const u8, from: usize, bytes: []const u8, cache: *?usize) usize {
    if (cache.*) |known| {
        if (known >= from) return known;
    }
    const found = std.mem.findAnyPos(u8, text, from, bytes) orelse text.len;
    cache.* = found;
    return found;
}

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

    /// `put` without the `Bearer` split, also for a value a caller knows is
    /// secret whole, such as a fetch target that `/trace` hides.
    pub fn keep(self: *SecretValues, arena: std.mem.Allocator, value: []const u8) !void {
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
    /// `text`. A URL that door 1 hides any part of is kept whole, as
    /// `markSecretSpans` keeps it: a wrap can leave its user info with no URL
    /// around it, which only a piece of the whole URL matches
    /// (`trace command output entry masks the pieces of a basic-auth URL that
    /// a wrap splits`).
    pub fn collect(self: *SecretValues, arena: std.mem.Allocator, text: []const u8) !void {
        var spans: DoorSpans = .init(text);
        while (spans.next()) |span| try self.putSpan(arena, text, span);
    }
};

/// The fewest bytes of a secret value that `maskSecretPieces` masks at the start
/// or the end of a row. A piece of one to three bytes is a documented limit at
/// those edges: an overlap that short occurs in too many ordinary words, so the
/// row keeps it.
const min_secret_piece_bytes = 4;

/// The fewest bytes of a lone run that `maskSecretPieces` masks as a piece of a
/// secret. A table column can shrink to the narrowest width, `table_min_column_width`
/// in transcript_blocks.zig, which is three cells, so one row of a narrow cell can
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
pub fn maskSecretPieces(arena: std.mem.Allocator, row: []const u8, values: []const []const u8, budget: *usize) ![]const u8 {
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
/// password. Each range of `hidden`, which the caller found in `text` itself,
/// is masked too, for the same reason: a range that covers a key's name never
/// takes away the key that makes its value a secret. Each secret value it
/// masks is put in `collect` when one is given. Comparisons are charged to
/// `budget`, as in `maskSecretPieces`, and `error.SecretPieceBudgetSpent`
/// masks nothing. Returns `text` itself when nothing is masked; otherwise the
/// result is allocated in `arena`.
pub fn maskSecretsAndPieces(arena: std.mem.Allocator, text: []const u8, values: []const []const u8, hidden: []const ByteRange, budget: *usize, collect: ?*SecretValues) ![]const u8 {
    var marks: ?[]bool = null;
    for (hidden) |range| try markRange(arena, text.len, &marks, range.start, range.end);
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
    var out: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    while (index < text.len) {
        const is_masked = masked[index];
        var end = index + 1;
        while (end < text.len and masked[end] == is_masked) end += 1;
        try out.appendSlice(arena, if (is_masked) redaction_marker else text[index..end]);
        index = end;
    }
    return maskCutShortMarkers(arena, out.items);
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
pub const ByteRange = struct {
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
/// starts within `secret_prefix_window` bytes of it.
fn withoutSplitSecretRun(value: []const u8, end: usize) usize {
    if (end == 0 or end >= value.len or !inSecretRun(value[end]) or !inSecretRun(value[end - 1])) return end;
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
const max_secret_lookback = 16 * 1024;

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
    // byte that cannot be part of a key's name, such as `?`, `&`, `/`, or `.`:
    // every match rejects a start right after one that can.
    const walk_end = @min(line.len, if (key_break_in_run) window_start + secret_prefix_room_bytes else run_start + 1);
    var at = run_start -| secret_prefix_room_bytes;
    while (at < walk_end) : (at += 1) {
        if (at > run_start and isAssignmentKeyChar(line[at - 1])) continue;
        const span = findKnownSecretSpan(line, at) orelse continue;
        if (span.prefix_end + span.value_len == line.len) return true;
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
pub fn maskSecretTailsAfterBreaks(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    return secretTails(arena, text, null);
}

/// `maskSecretTailsAfterBreaks`, which also puts each part it masks in
/// `ranges` when one is given, as offsets in `text`.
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
                secretValueAt(text, chain_next, line_ends.of(chain_next), line_ends.json) != null) break;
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
    // Door 2's spans, so a URL shows as `url_reader.writeDisplay` shows it.
    var spans: DoorSpans = .init(text);
    var next_span = spans.next();
    var t: usize = 0;
    var out: std.ArrayList(u8) = .empty;
    var written: usize = 0;
    while (true) {
        const span_range: ?MaskRange = if (next_span) |span| .{ .start = span.prefix_end, .end = span.prefix_end + span.value_len } else null;
        const tail_range: ?MaskRange = if (t < tails.items.len) tails.items[t] else null;
        const from_span = span_range != null and (tail_range == null or span_range.?.start <= tail_range.?.start);
        const first_span = if (from_span) next_span else null;
        var range = if (from_span) span_range.? else tail_range orelse break;
        // Join every part, of either kind, that starts before this one ends.
        var parts: usize = 0;
        var grew = true;
        while (grew) {
            grew = false;
            while (t < tails.items.len and tails.items[t].start <= range.end) : (t += 1) {
                range.end = @max(range.end, tails.items[t].end);
                range.closes_quote = range.closes_quote or tails.items[t].closes_quote;
                parts += 1;
                grew = true;
            }
            while (next_span) |span| {
                if (span.prefix_end > range.end) break;
                range.end = @max(range.end, span.prefix_end + span.value_len);
                next_span = spans.next();
                parts += 1;
                grew = true;
            }
        }
        if (range.start < written) range.start = written;
        if (range.end <= range.start) continue;
        const start = range.start;
        try out.appendSlice(arena, text[written..start]);
        // A URL that no other part joins shows as door 1 shows it; joined,
        // the larger part hides whole.
        if (first_span) |span| {
            if (parts == 1 and span.prefix_end == start and span.shows != .marker) {
                const url_text = text[start..range.end];
                try out.appendSlice(arena, if (span.shows == .url_display) try url_reader.displayAlloc(arena, url_text) else url_reader.unreadable_text);
                written = range.end;
                continue;
            }
        }
        try out.appendSlice(arena, redaction_marker);
        if (range.closes_quote and !(range.end < text.len and text[range.end] == '\'')) try out.append(arena, '\'');
        written = @max(range.end, start);
    }
    if (out.items.len == 0) return maskCutShortMarkers(arena, text);
    try out.appendSlice(arena, text[written..]);
    return maskCutShortMarkers(arena, out.items);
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
    var at = from;
    while (at < extent.end) : (at += 1) {
        if (cover) |value| {
            if (at >= value.start and at < value.end and !mayLeaveValue(text, at)) continue;
        }
        const value = secretValueAt(text, at, line_ends.of(at), line_ends.json) orelse continue;
        if (value.end > extent.end) extent = .{ .end = value.end, .closing_quote = value.quote };
        if (value.assignment and (cover == null or value.end > cover.?.end)) cover = value;
    }
    return extent;
}

/// Whether a secret that starts at `at` in `text`, inside an assignment's
/// value, can end after that value. Such a value ends at whitespace, a line
/// break, or a quote, and only three secrets read on past those: a URL's
/// credentials, which end at their `@`, a `Bearer ` token, whose prefix
/// holds a space, and an assignment whose value is in quotes, which ends at
/// its own quote. Its key starts where `findSecretSpan` lets one start: not
/// right after a key's own byte, but right after an escaped break, as
/// `secretValueAt` reads one, and after a `"`, whose assignment reads its
/// value to the next `"`.
fn mayLeaveValue(text: []const u8, at: usize) bool {
    if (std.mem.startsWith(u8, text[at..], "https://") or std.mem.startsWith(u8, text[at..], "Bearer ")) return true;
    if (at > 0 and isAssignmentKeyChar(text[at - 1]) and !afterEscape(text, at)) return false;
    var eq = at;
    while (eq < text.len and isAssignmentKeyChar(text[eq])) eq += 1;
    if (eq == at or eq + 1 >= text.len or text[eq] != '=') return false;
    return text[eq + 1] == '\'' or text[eq + 1] == '"' or (at > 0 and text[at - 1] == '"');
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
fn secretValueAt(text: []const u8, at: usize, line_end: usize, json: bool) ?SecretValue {
    // No secret starts at a line break.
    if (at >= line_end) return null;
    const view_start = if (afterEscape(text, at)) at else 0;
    const in_line = findKnownSecretSpan(text[view_start..line_end], at - view_start);
    var span = in_line;
    const read_on = if (in_line) |found|
        view_start + found.prefix_end + found.value_len == line_end and found.quote != null
    else
        (line_end > at and (text[line_end - 1] == '\'' or text[line_end - 1] == '"')) or
            std.mem.startsWith(u8, text[at..], "https://") or
            // A `"KEY=` that ends its line: its value starts on the next.
            (at > view_start and text[at - 1] == '"' and text[line_end - 1] == '=');
    if (read_on) {
        if (findKnownSecretSpan(text[view_start..], at - view_start)) |whole| {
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
        if (text[end] == '\n' or (text[end] == '\r' and end + 1 < text.len and text[end + 1] == '\n')) return end;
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
/// as the `.` of `CFG.API_KEY=` or the `:` of `Authorization:Bearer`.
/// `max_cut_short_secret_len` starts cover any real name's prefix, so a long
/// run costs no more than a short one.
fn lineSecretSpan(text: []const u8, at: usize, end: usize, starts: usize) ?SecretSpan {
    const line = text[at..end];
    const last_start = @min(line.len, starts);
    var start: usize = 0;
    while (start < last_start and inSecretRun(line[start])) : (start += 1) {
        if (start > 0 and isAssignmentKeyChar(line[start - 1])) continue;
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
    const value = secretValueAt(line_ends.text, at, line_ends.of(at), line_ends.json) orelse return null;
    const extent = maskedExtent(line_ends, value.start, value.end, value.quote);
    return .{ .start = value.start, .end = extent.end, .closing_quote = extent.closing_quote };
}

/// Where the tool payload line that holds `at` in `text` ends: at the next
/// line break, as `lineBreakLen` reads one, or at the end of `text`.
fn lineEnd(text: []const u8, at: usize) usize {
    var end = at;
    while (end < text.len and lineBreakLen(text, end) == 0) end += 1;
    return end;
}

test "maskSecretTailsAfterBreaks masks the part of a secret after a line break" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const head = "sk-ant-api03-" ++ repeat("A", 40);
    try std.testing.expectEqualStrings(
        "{\"answer\":\"" ++ head ++ "\\n[redacted] ok\"}",
        try maskSecretTailsAfterBreaks(arena, "{\"answer\":\"" ++ head ++ "\\nTAIL6677 ok\"}"),
    );
    try std.testing.expectEqualStrings(
        head ++ "\r\n   [redacted] ok",
        try maskSecretTailsAfterBreaks(arena, head ++ "\r\n   TAIL6677 ok"),
    );
    try std.testing.expectEqualStrings(
        "Bearer HEADPART1234567890\\r\\n[redacted]\\n[redacted] end",
        try maskSecretTailsAfterBreaks(arena, "Bearer HEADPART1234567890\\r\\nTAIL1\\nTAIL2 end"),
    );
    try std.testing.expectEqualStrings(
        "{\"answer\":\"" ++ head ++ "\\n\\t[redacted] ok\"}",
        try maskSecretTailsAfterBreaks(arena, "{\"answer\":\"" ++ head ++ "\\n\\tTAILESCTAB1 ok\"}"),
    );
    // A break after text that is not a secret, or an escaped backslash, stays.
    const kept = "one line\nnext line\\nmore\\\\nTAIL";
    try std.testing.expectEqual(kept.ptr, (try maskSecretTailsAfterBreaks(arena, kept)).ptr);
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
        try maskSecretTailsAfterBreaks(arena, "{\"command\":\"echo ok # " ++ head ++ "\\nCFG.API_KEY='LEAKB1CFGKEY11111'\"}"),
    );
    try std.testing.expectEqualStrings(
        "{\"command\":\"echo ok # " ++ head ++ "\\n[redacted]\"}",
        try maskSecretTailsAfterBreaks(arena, "{\"command\":\"echo ok # " ++ head ++ "\\nAuthorization:Bearer LEAKB2AUTHBEARER22222\"}"),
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
        try maskSecretTailsAfterBreaks(arena, "{\"command\":\"echo ok\\nAPI_KEY='FIRSTOPEN1\\nTOKEN='LEAKSECONDQ22'\"}"),
    );
    // The shell reads the bytes right after a closing quote as part of the
    // same value.
    try std.testing.expectEqualStrings(
        "{\"command\":\"echo ok\\nAPI_KEY='[redacted]'[redacted] KP\"}",
        try maskSecretTailsAfterBreaks(arena, "{\"command\":\"echo ok\\nAPI_KEY='FAKEJ1Q'FAKEJ2Q KP\"}"),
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
    // A URL reads on to its end over what reads as a break, and hides whole
    // when door 1 would hide any part of it.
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
        try maskSecretTailsAfterBreaks(arena, "{\"command\":\"echo ok\\nDATABASE_URL=postgres://u:LEAKB5DBPASS555@h\\nBearer LEAKB5DBBEARER555555\"}"),
    );
    try std.testing.expectEqualStrings(
        "{\"command\":\"echo ok\\nAPI_KEY=[redacted]\\nAPI_KEY='[redacted]'\"}",
        try maskSecretTailsAfterBreaks(arena, "{\"command\":\"echo ok\\nAPI_KEY=FIRST1234\\nAPI_KEY='LEAKB6SECONDKEY66666'\"}"),
    );
    // The break before the next line stays. Its first run reads as the
    // tail of a value that the break splits, as after any secret that ends
    // its line.
    try std.testing.expectEqualStrings(
        "{\"command\":\"echo ok\\nAPI_KEY=[redacted]\\n  [redacted] done\"}",
        try maskSecretTailsAfterBreaks(arena, "{\"command\":\"echo ok\\nAPI_KEY=SECRET123\\n  echo done\"}"),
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
    // An escaped break is no end of a URL, so a URL that an `@` follows on the
    // next line hides whole, with that line's secret in it.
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
    try std.testing.expectEqualStrings(head ++ "\n[redacted]\n[redacted] end", try maskSecretTailsAfterBreaks(arena, chain));
    // A code block or a quote draws a rule before each line.
    try std.testing.expectEqualStrings(
        "\xe2\x94\x82 key " ++ head ++ "TAIL2",
        try joinLinesInsideSecrets(arena, "\xe2\x94\x82 key " ++ head ++ "\n\xe2\x94\x82 TAIL2"),
    );
    // A token longer than the end of the line that was read before.
    const long = "Bearer " ++ repeat("J", 1100);
    try std.testing.expectEqualStrings(long ++ "TAIL3 ok", try joinLinesInsideSecrets(arena, long ++ "\nTAIL3 ok"));
    try std.testing.expectEqualStrings(long ++ "\n[redacted] ok", try maskSecretTailsAfterBreaks(arena, long ++ "\nTAIL3 ok"));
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
        try std.testing.expectEqualStrings(masked, try maskSecretTailsAfterBreaks(arena, text));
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
    return maskCutShortMarkers(arena, try maskSecrets(arena, text));
}

/// `maskSecretsCutShort`, and each whole secret value it masks is put in
/// `values`, for `maskSecretPieces` to find the pieces a wrap leaves of them.
pub fn maskSecretsCutShortCollect(arena: std.mem.Allocator, text: []const u8, values: *SecretValues) std.mem.Allocator.Error![]const u8 {
    return maskCutShortMarkers(arena, try maskSecretsWith(arena, text, values));
}

/// The cut-marker pass of `maskSecretsCutShort`, over text that `maskSecrets`
/// has already masked. It is kept apart so the collecting entry point shares it.
fn maskCutShortMarkers(arena: std.mem.Allocator, masked: []const u8) std.mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var copied: usize = 0;
    var changed = false;
    var last_marker_end: usize = 0;
    var i: usize = 0;
    while (i < masked.len) {
        const marker_len: usize = if (std.mem.startsWith(u8, masked[i..], "...") or std.mem.startsWith(u8, masked[i..], "\u{2026}")) 3 else 0;
        if (marker_len == 0) {
            i += 1;
            continue;
        }
        if (cutShortSecretStart(masked, @max(@max(copied, last_marker_end), i -| max_cut_short_secret_len), i)) |start| {
            try out.appendSlice(arena, masked[copied..start]);
            try out.appendSlice(arena, "[redacted]");
            copied = i;
            changed = true;
        }
        i += marker_len;
        while (i < masked.len and masked[i] == '.') i += 1;
        last_marker_end = i;
    }
    if (!changed) return masked;
    try out.appendSlice(arena, masked[copied..]);
    return out.items;
}

/// Where a secret that a cut marker at `end` cut short starts, or null. It
/// looks no further back than `floor`.
fn cutShortSecretStart(text: []const u8, floor: usize, end: usize) ?usize {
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
    var earliest: ?usize = null;
    for (token_prefixes) |prefix| {
        var search = run_start;
        while (std.mem.find(u8, text[search..end], prefix)) |relative| {
            const at = search + relative;
            if (at == run_start or !isTokenChar(text[at - 1])) {
                if (earliest == null or at < earliest.?) earliest = at;
                break;
            }
            search = at + 1;
        }
    }
    return earliest;
}

/// What a redacted value is shown as.
const redacted_marker = "[redacted]";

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
    /// What masking writes in the span's place.
    shows: SpanShows = .marker,
};

const SpanShows = enum {
    /// `[redacted]`.
    marker,
    /// The URL as `url_reader.writeDisplay` shows it.
    url_display,
    /// `[redacted URL]`.
    url_hidden,
};

const TerminalSafeToken = struct {
    source_len: usize,
    bytes: []const u8,
};

/// The code points a token writes as an escape: every non-printing one, or
/// only the C1 controls a terminal acts on.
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
        .controls => isC1Control(codepoint),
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

/// The tags block (U+E0000 to U+E007F) and the supplementary variation
/// selectors (U+E0100 to U+E01EF) draw nothing, so text can hide words in
/// them, such as in an approval's command; they show as escapes too. The
/// Arabic letter mark (U+061C) is a bidirectional control like the marks
/// from U+200E, so it shows as an escape with them.
fn isNonPrintingCodepoint(codepoint: u21) bool {
    return isC1Control(codepoint) or
        codepoint == 0x061c or
        (codepoint >= 0x200b and codepoint <= 0x200f) or
        (codepoint >= 0x2028 and codepoint <= 0x202e) or
        (codepoint >= 0x2060 and codepoint <= 0x206f) or
        codepoint == 0xfeff or
        (codepoint >= 0xe0000 and codepoint <= 0xe007f) or
        (codepoint >= 0xe0100 and codepoint <= 0xe01ef);
}

/// The format characters, general category Cf in Unicode 17.0's
/// DerivedGeneralCategory.txt, such as the soft hyphen (U+00AD) and the
/// Mongolian vowel separator (U+180E). Most draw nothing. Some, such as the
/// right-to-left override, also turn text around.
fn isFormatCodepoint(codepoint: u21) bool {
    return switch (codepoint) {
        0x00ad,
        0x0600...0x0605,
        0x061c,
        0x06dd,
        0x070f,
        0x0890...0x0891,
        0x08e2,
        0x180e,
        0x200b...0x200f,
        0x202a...0x202e,
        0x2060...0x2064,
        0x2066...0x206f,
        0xfeff,
        0xfff9...0xfffb,
        0x110bd,
        0x110cd,
        0x13430...0x1343f,
        0x1bca0...0x1bca3,
        0x1d173...0x1d17a,
        0xe0001,
        0xe0020...0xe007f,
        => true,
        else => false,
    };
}

/// Whether `text` can be a link's address as fx writes it: UTF-8 with no
/// control byte, no code point that `isNonPrintingCodepoint` names, and no
/// format character (`isFormatCodepoint`), such as a right-to-left override,
/// a zero-width space, or a soft hyphen. The reader sees only a link's text,
/// so no part of its address may turn around or hide (FXC-3745). The markdown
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
        if (isNonPrintingCodepoint(codepoint) or isFormatCodepoint(codepoint)) return false;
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

// #5443's gate: a soft hyphen and the Mongolian vowel separator still made
// links, as the escapes' list lacks them.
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
    // The deep review of #4629: the Arabic letter mark passed through.
    const alloc = std.testing.allocator;
    // The deep review of #4645: all 14, not 9 of them.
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
    return findSecretSpanWith(text, start, true);
}

/// `findSecretSpan`, which with `with_urls` false leaves out URLs, for door 2
/// (`DoorSpans`), which shows each URL with `url_reader.writeDisplay`.
fn findSecretSpanWith(text: []const u8, start: usize, with_urls: bool) ?SecretSpan {
    if (with_urls) {
        if (matchesHidingUrl(text, start)) |span| return span;
    }
    if (findKnownSecretSpan(text, start)) |span| return span;
    const span = matchesPasswordOrCookie(.plain(text, start)) orelse return null;
    return coverSecrets(.plain(text), span);
}

/// A URL that starts at `start` and that door 2 would not show as written,
/// as one secret span, so the passes that mask a secret that a line break or
/// a cut splits (`maskSecretTailsAfterBreaks`, `joinLinesInsideSecrets`,
/// `secretSafeSuffixStart`) see it whole. It ends as `UrlSpans` ends one.
fn matchesHidingUrl(text: []const u8, start: usize) ?SecretSpan {
    const url = urlAt(text, start, readsAsJsonDocument(text)) orelse return null;
    return url.span;
}

/// A URL that starts at `start`: where it ends, and its span when door 2
/// would not show it as written. Null when no URL starts there.
const UrlAt = struct { end: usize, span: ?SecretSpan };

fn urlAt(text: []const u8, start: usize, json_document: bool) ?UrlAt {
    const http = urlStartAt(text, start) orelse return null;
    var end = std.mem.findAnyPos(u8, text, start, url_end_bytes) orelse text.len;
    var runs_on = false;
    const stop = quoteStop(json_document, text, start);
    if (shellWordUserInfoEnd(text, start, end, json_document)) |user_info_end| {
        end = user_info_end;
        runs_on = true;
    } else if (end < text.len and !isUrlSpace(text[end]) and !closesJsonString(text, end, stop)) {
        const run_end = urlRunEnd(text, end + 1, stop);
        if (std.mem.findScalar(u8, text[end..run_end], '@') != null) {
            end = run_end;
            runs_on = true;
        }
    }
    if (!runs_on) end = proseUrlEnd(text, start, end);
    const url = text[start..end];
    if (isBareScheme(url)) return null;
    const hides = if (http) !url_reader.showsAsWritten(url) else std.mem.findAny(u8, url, "@?#;%") != null;
    if (!hides) return .{ .end = end, .span = null };
    return .{ .end = end, .span = .{ .prefix_end = start, .value_len = end - start, .kind = "url_credentials" } };
}

/// The keys and tokens that need no context around them. URLs are not
/// here: door 2 (`DoorSpans`) shows each one with `url_reader.writeDisplay`.
fn findKnownSecretSpan(text: []const u8, start: usize) ?SecretSpan {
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

/// `span`, a password or cookie value in `seg`, grown to the end of each
/// secret that starts inside it and runs past it: a key or token
/// (`findKnownSecretSpan`) or another password or cookie field
/// (`matchesPasswordOrCookie`). Masking resumes after a span, so without this
/// a span that ends inside `API_TOKEN="x y"`, or a quoted value that runs
/// into the next line and ends at the next field's opening quote, would hide
/// that field's key and show its value. It reads the span's units once; a
/// line inside it starts after each line break it reads, and an inner key,
/// token, or cookie it finds is stepped over, not searched again, so a run
/// such as `TOKEN=TOKEN=...` costs time in proportion to its length. An inner
/// password value is searched, since a flag inside it can take a longer
/// value.
fn coverSecrets(span_seg: Segment, span: SecretSpan) SecretSpan {
    var work: usize = cover_work_per_unit * (span_seg.end -| span.prefix_end) + cover_work_floor;
    var seg = span_seg;
    seg.work = &work;
    var covered = span;
    var at = span.prefix_end;
    var prev: ?u8 = null;
    var line_start: ?usize = null;
    var command: CommandStart = .{ .start = null };
    var skip_to = at;
    while (at < covered.prefix_end + covered.value_len and at < seg.end) {
        if (at >= skip_to) {
            // As `SegmentReader.ruleAt` does, a line start more than
            // max_field_line_bytes back is not known.
            const near_start = if (line_start) |start| (if (at - start <= max_field_line_bytes) start else null) else null;
            const rule: RuleAt = .{ .seg = seg, .at = at, .prev = prev, .line_start = near_start, .command_start = command.near(at) };
            const inner = findKnownSecretSpan(seg.text, at) orelse matchesPasswordOrCookie(rule);
            if (inner) |found| {
                const inner_end = found.prefix_end + found.value_len;
                if (inner_end > covered.prefix_end + covered.value_len) {
                    covered.value_len = inner_end - covered.prefix_end;
                    covered.quote = found.quote;
                    covered.inexact = covered.inexact or found.inexact;
                }
                // A key's or token's value, or a cookie's, which runs to its
                // line's end, holds nothing that ends later, so it is stepped
                // over. A password value ends at its quote or word, and a
                // flag or key inside it can take a longer value, so it is
                // searched, within the read budget (`Segment.takeWork`).
                if (!found.structured or std.mem.eql(u8, found.kind, "cookie")) skip_to = inner_end;
            }
        }
        const unit = seg.unitAt(at);
        prev = unit.byte;
        if (unit.byte == '\n') line_start = at + unit.len;
        command.read(unit, at + unit.len);
        at += unit.len;
    }
    return covered;
}

/// Whether `text` holds a credential token that `maskSecrets` masks on its
/// own, with no key in front: an AWS access key ID, an API key with a known
/// prefix, a Slack or GitHub token, or a `Bearer ` token. It uses the
/// matchers and prefix lists that `findSecretSpan` uses, so the token shapes
/// live in one place (R1.8).
pub fn hasSecretToken(text: []const u8) bool {
    for (0..text.len) |start| {
        if (matchesAwsAccessKey(text, start) != null) return true;
        if (start + 3 < text.len and matchesInlineKey(text, start) != null) return true;
    }
    return false;
}

/// The starts of the keys and tokens `matchesInlineKey` finds, without
/// `Bearer `, which holds a space.
const inline_key_prefixes = [_][]const u8{ "sk-", "sk_live_", "pk_live_", "github_pat_", "xoxb-", "xoxp-" };
const github_token_prefixes = [_][]const u8{ "ghp_", "gho_", "ghu_", "ghs_", "ghr_" };
const aws_key_prefixes = [_][]const u8{ "AKIA", "ASIA", "AIDA", "AGPA", "AROA", "ANPA" };

fn matchesInlineKey(text: []const u8, start: usize) ?SecretSpan {
    if (start > 0 and isTokenChar(text[start - 1])) return null;
    const prefixes = inline_key_prefixes ++ [_][]const u8{"Bearer "};
    for (prefixes) |prefix| {
        if (start + prefix.len < text.len and std.mem.startsWith(u8, text[start..], prefix)) {
            var end = start + prefix.len;
            while (end < text.len and isTokenChar(text[end])) : (end += 1) {}
            const total = end - start;
            if (total >= 16) return .{ .prefix_end = start, .value_len = total, .kind = "token" };
        }
    }
    if (matchesGithubToken(text, start)) |span| return span;
    return null;
}

fn matchesGithubToken(text: []const u8, start: usize) ?SecretSpan {
    if (start + 40 > text.len) return null;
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

fn matchesAwsAccessKey(text: []const u8, start: usize) ?SecretSpan {
    for (aws_key_prefixes) |prefix| {
        if (start + 20 > text.len or !std.mem.startsWith(u8, text[start..], prefix)) continue;
        const candidate = text[start .. start + 20];
        for (candidate) |c| {
            if (!(std.ascii.isUpper(c) or std.ascii.isDigit(c))) return null;
        }
        if (start > 0 and isTokenChar(text[start - 1])) return null;
        if (start + 20 < text.len and isTokenChar(text[start + 20])) return null;
        return .{ .prefix_end = start, .value_len = 20, .kind = "aws_access_key" };
    }
    return null;
}

fn matchesSensitiveAssignment(text: []const u8, start: usize) ?SecretSpan {
    if (start > 0 and isAssignmentKeyChar(text[start - 1])) return null;
    if (!isAssignmentKeyChar(text[start])) return null;

    var eq = start;
    while (eq < text.len and isAssignmentKeyChar(text[eq])) : (eq += 1) {}
    if (eq == start or eq >= text.len or text[eq] != '=') return null;
    const key = text[start..eq];
    if (!isSecretKey(key)) return null;

    const value_start = eq + 1;
    if (isTokenCount(key, text, value_start)) return null;
    if (secretAssignmentValueSpan(text, start, value_start)) |value| {
        return .{ .prefix_end = value.prefix_end, .value_len = value.value_len, .kind = "assignment", .quote = value.quote };
    }
    return null;
}

/// One unit of the text the password and cookie rules read: a byte, or in a
/// JSON string one escape, such as `\n` or `\"`, read as the byte it stands
/// for. A `\u` escape past ASCII reads as 0x80, which no rule matches.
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
    fn decode(self: Segment, from: usize, to: usize, buf: []u8) []const u8 {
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

    fn plain(text: []const u8, at: usize) RuleAt {
        const line_start = plainLineStart(text, at);
        return .{ .seg = .plain(text), .at = at, .prev = plainPrev(text, at), .line_start = line_start, .command_start = line_start };
    }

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
        '-' => return matchesPasswordFlag(rule) orelse matchesMysqlPassword(rule),
        'c', 'C' => if (matchesCookieHeader(rule)) |span| return span,
        else => {},
    }
    if (!isAssignmentKeyChar(first)) return null;
    if (rule.prev) |prev| {
        if (isAssignmentKeyChar(prev)) return null;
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
        if (!isWordGap(prev)) return null;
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
fn skipShellSpace(seg: Segment, at: usize) usize {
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

/// The value after the `password` token of a netrc entry: on a line that
/// starts with `machine` or `default` and names a `login` first, or on a line
/// of its own that holds only `password` and the value. A string that the
/// line opens before the token, as in
/// `echo 'machine h login u password p' >> ~/.netrc`, is read as the line.
fn matchesNetrcPassword(rule: RuleAt) ?SecretSpan {
    const seg = rule.seg;
    // A space or the quote that opens the string the line is in comes first.
    if (rule.prev) |prev| {
        if (!std.ascii.isWhitespace(prev) and prev != '\'' and prev != '"') return null;
    }
    const keyword_end = seg.matchWord(rule.at, "password", false) orelse return null;
    if (keyword_end >= seg.end or !isLineSpace(seg.unitAt(keyword_end).byte)) return null;
    const line_start = rule.line_start orelse return null;
    const open = openQuoteAt(seg, line_start, rule.at);
    const span = valueSpan(seg, seg.skipLineSpace(keyword_end), open, "netrc_password", false) orelse return null;
    const indent = seg.indentEnd(if (open) |quote| quote.begin else line_start);
    if (indent > rule.at) return null;
    var buf: [max_field_line_bytes]u8 = undefined;
    const before = seg.decode(indent, rule.at, &buf);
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
fn openQuoteAt(seg: Segment, line_start: usize, to: usize) ?OpenQuote {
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
        if (std.ascii.isAlphanumeric(prev)) return null;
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
    var name_end = at;
    while (name_end < seg.end) {
        const unit = seg.unitAt(name_end);
        if (!isTokenChar(unit.byte) and unit.byte != '%') break;
        name_end += unit.len;
    }
    if (name_end == at or name_end >= seg.end or seg.unitAt(name_end).byte != '=') return null;
    var i = name_end;
    var value_end = name_end;
    while (i < seg.end) {
        const unit = seg.unitAt(i);
        if (unit.byte == '\n' or unit.byte == '\r') break;
        if (unit.byte == '\\' or unit.byte == '\'' or unit.byte == '"') {
            if (quoteAt(seg, i)) |inner| {
                if (open != null and endsString(open.?, inner)) break;
                i = inner.end;
            } else i = backslashRunEnd(seg, i);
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
    const before = std.mem.trimEnd(u8, seg.decode(indent, rule.at, &before_buf), " \t");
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
fn valueSpan(seg: Segment, start: usize, open: ?OpenQuote, kind: []const u8, shell_word: bool) ?SecretSpan {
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
        if (!seg.takeWork(1)) return .{ .end = seg.end, .inexact = true, .quoted_parts = word.quoted_parts, .unquoted_text = word.unquoted_text };
        const unit = seg.unitAt(i);
        if (unit.byte == '\\' or unit.byte == '\'' or unit.byte == '"') {
            if (quoteAt(seg, i)) |quote| {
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
                if (!seg.takeWork(part_end.end - quote.end)) return .{ .end = seg.end, .inexact = true, .quoted_parts = word.quoted_parts, .unquoted_text = word.unquoted_text };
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
            i = shellEscapeEnd(seg, i);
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
            if (quoteAt(seg, i)) |quote| {
                if (escaped_string) break;
                i = quote.end;
            } else i = backslashRunEnd(seg, i);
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

/// Where the JSON string whose content starts at `begin` in `text` ends: at
/// its closing quote, or at the end of `text` when a cut ends it first.
/// Whether `at` in `text` is inside a word of key bytes, where no password
/// or cookie rule starts: right after a letter, digit, or `_` that is not the
/// letter of an escape such as `\n`. It lets the scan skip the rules at most
/// bytes.
fn insideWord(text: []const u8, at: usize) bool {
    if (at == 0 or !isAssignmentKeyChar(text[at - 1])) return false;
    return at < 2 or text[at - 2] != '\\';
}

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
    /// The start of the next unit in `seg`.
    unit_next: usize = 0,
    /// The byte of the last unit read in `seg`.
    prev: ?u8 = null,
    /// Where the line of the next unit starts in `seg`, if known.
    line_start: ?usize = 0,
    /// Where the shell command of the next unit starts in `seg`.
    command: CommandStart = .{ .start = 0 },
    /// The bytes of a JSON number or literal still to read.
    skip_to: usize = 0,
    /// The last JSON string read, when nothing but space has come after it.
    last_string: ?Segment = null,
    /// The key that a `:` after it makes the next string's member name.
    colon_key: ?Segment = null,
    /// The current string's member name, when it is a member's value.
    member_key: ?Segment = null,

    fn init(text: []const u8) SegmentReader {
        return .{ .text = text, .json = readsAsJsonDocument(text), .seg = .plain(text) };
    }

    /// A reader of `text` as plain text, standing at `at`.
    fn plainAt(text: []const u8, at: usize) SegmentReader {
        return .{
            .text = text,
            .json = false,
            .pos = at,
            .seg = .plain(text),
            .unit_next = at,
            .prev = plainPrev(text, at),
            .line_start = plainLineStart(text, at),
            .command = .{ .start = plainLineStart(text, at) },
        };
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
            if (at == self.unit_next) {
                const unit = self.seg.unitAt(at);
                self.unit_next = at + unit.len;
                self.prev = unit.byte;
                if (unit.byte == '\n') self.line_start = self.unit_next;
                self.command.read(unit, self.unit_next);
            }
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
                self.unit_next = at + 1;
                self.prev = null;
                self.line_start = at + 1;
                self.command = .{ .start = at + 1 };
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
        var start = self.unit_next;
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
        if (self.json and !self.in_string) return null;
        if (self.pos != self.unit_next or self.pos >= self.seg.end) return null;
        const line_start = if (self.line_start) |start|
            (if (self.pos - start <= max_field_line_bytes) start else null)
        else
            null;
        return .{ .seg = self.seg, .at = self.pos, .prev = self.prev, .line_start = line_start, .command_start = self.command.near(self.pos) };
    }
};

/// `json`, a JSON document, with the value of each member whose key names a
/// password or a cookie (`memberValueSpan`) written as `[redacted]`: the one
/// rule that reads a key and its value together, which a mask of each string
/// alone cannot. Only string contents change, so the document stays JSON.
/// Returns `json` when it masks nothing; otherwise the result is in `arena`.
pub fn maskJsonMemberSecrets(arena: std.mem.Allocator, json: []const u8) std.mem.Allocator.Error![]const u8 {
    var reader: SegmentReader = .init(json);
    if (!reader.json) return json;
    var out: std.ArrayList(u8) = .empty;
    var written: usize = 0;
    var at: usize = 0;
    while (at < json.len) : (at += 1) {
        if (!reader.advanceTo(at)) break;
        const span = reader.memberValue() orelse continue;
        try out.appendSlice(arena, json[written..span.prefix_end]);
        try out.appendSlice(arena, redaction_marker);
        written = span.prefix_end + span.value_len;
        at = written;
    }
    if (written == 0) return json;
    try out.appendSlice(arena, json[written..]);
    return out.items;
}

test "maskJsonMemberSecrets masks a password or cookie member's value and keeps the document JSON" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings(
        "{\"user\":\"u\",\"db_password\":\"[redacted]\",\"list\":[{\"Cookie\":\"[redacted]\"}],\"note\":\"password\"}",
        try maskJsonMemberSecrets(arena, "{\"user\":\"u\",\"db_password\":\"a\\\"b\",\"list\":[{\"Cookie\":\"sid=x\"}],\"note\":\"password\"}"),
    );
    for ([_][]const u8{ "{\"a\":\"b\"}", "plain password: x", "{\"Cookie\":\"no pair\"}" }) |text| {
        try std.testing.expectEqual(text.ptr, (try maskJsonMemberSecrets(arena, text)).ptr);
    }
}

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

fn isPureShellVariableReference(value: []const u8) bool {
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

    if (text[value_start] == '"' or text[value_start] == '\'') {
        const quote = text[value_start];
        const content_start = value_start + 1;
        var end = content_start;
        while (end < text.len and text[end] != '\n' and text[end] != '\r' and text[end] != quote) : (end += 1) {}
        const value_len = end - content_start;
        if (value_len >= 1) return .{ .prefix_end = content_start, .value_len = value_len, .quote = quote };
        return null;
    }

    if (assignment_start > 0 and text[assignment_start - 1] == '"') {
        var end = value_start;
        while (end < text.len and text[end] != '\n' and text[end] != '\r' and
            text[end] != '"') : (end += 1)
        {}
        const value_len = end - value_start;
        if (value_len >= 1) return .{ .prefix_end = value_start, .value_len = value_len, .quote = '"' };
        return null;
    }

    var end = value_start;
    while (end < text.len and text[end] != '\n' and text[end] != '\r' and !std.ascii.isWhitespace(text[end]) and text[end] != '"' and text[end] != '\'') : (end += 1) {}
    if (end == value_start) return null;
    return .{ .prefix_end = value_start, .value_len = end - value_start };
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
/// rule that `maskSecrets` and `url_reader` share (R1.8). Compared in any
/// case: the key is one of `secret_key_names`, or holds one of
/// `secret_key_parts`. Both lists also hold the names a tool's arguments
/// carry a credential under, such as an HTTP Basic `authorization`, whose
/// value has no token shape that a text rule could read. `credential` is a
/// whole name, not a part, since fx's own traces name a kind of credential
/// with `credential_source=`.
pub fn isSecretKey(key: []const u8) bool {
    for (secret_key_names) |name| {
        if (eqlIgnoreCase(key, name)) return true;
    }
    for (secret_key_parts) |part| {
        if (containsIgnoreCase(key, part)) return true;
    }
    return false;
}

const secret_key_names = [_][]const u8{ "passwd", "database_url", "credential", "credentials", "cookie", "set_cookie", "setcookie" };
const secret_key_parts = [_][]const u8{ "password", "api_key", "apikey", "secret", "token", "private_key", "privatekey", "access_key", "accesskey", "authorization" };

test "isSecretKey names each key the old tool argument key list masked, in any case" {
    // Finding #161: an MCP call's HTTP Basic `authorization` argument.
    for ([_][]const u8{ "authorization", "Authorization", "Proxy-Authorization", "credential", "Credentials", "cookie", "Set_Cookie", "setcookie", "privatekey", "accesskey" }) |key| {
        errdefer std.debug.print("key: {s}\n", .{key});
        try std.testing.expect(isSecretKey(key));
    }
    // fx's traces name a kind of credential, not a credential.
    for ([_][]const u8{ "credential_source", "cookie_policy", "url", "path", "name" }) |key| {
        errdefer std.debug.print("key: {s}\n", .{key});
        try std.testing.expect(!isSecretKey(key));
    }
}

/// The most digits a count of tokens has: a 64-bit count has 20.
const max_token_count_digits = 20;

/// Whether `key` and the value at `value_start` in `text` hold a count, as
/// fx's trace lines write (`image_tokens=0`, `prior_input_tokens=null`): the
/// key names a count of tokens (`namesTokenCount`), and the whole value is
/// `null` or at most `max_token_count_digits` decimal digits, up to a value
/// end (`isCountValueEnd`). A value that goes on past its digits, as a
/// Telegram bot token's `123456789:AAH...` does, is no count and stays masked.
fn isTokenCount(key: []const u8, text: []const u8, value_start: usize) bool {
    if (!namesTokenCount(key)) return false;
    var end = value_start;
    while (end < text.len and std.ascii.isDigit(text[end])) : (end += 1) {}
    if (end == value_start) {
        if (!std.mem.startsWith(u8, text[value_start..], "null")) return false;
        end += "null".len;
    } else if (end - value_start > max_token_count_digits) return false;
    return end == text.len or isCountValueEnd(text[end]);
}

/// Whether `byte` ends a count's value: a space, a line end, or the
/// punctuation after a value in a list or a structure.
fn isCountValueEnd(byte: u8) bool {
    return switch (byte) {
        ' ', '\t', '\r', '\n', ',', ';', '}', ')', '"' => true,
        else => false,
    };
}

/// Whether `key` names a count of tokens: it names a secret only by the word
/// `token`, and each `token` in it is the plural `tokens` that ends a word,
/// as in `input_tokens` or `estimated_tokens_before`. A key that names one
/// token, such as `TELEGRAM_BOT_TOKEN`, names a credential.
fn namesTokenCount(key: []const u8) bool {
    for (secret_key_names) |name| {
        if (eqlIgnoreCase(key, name)) return false;
    }
    var by_token = false;
    for (secret_key_parts) |part| {
        if (!containsIgnoreCase(key, part)) continue;
        if (!std.mem.eql(u8, part, "token")) return false;
        by_token = true;
    }
    if (!by_token) return false;
    var at: usize = 0;
    while (at + "token".len <= key.len) : (at += 1) {
        if (!std.ascii.startsWithIgnoreCase(key[at..], "token")) continue;
        const after = at + "token".len;
        if (after >= key.len or std.ascii.toLower(key[after]) != 's') return false;
        if (after + 1 < key.len and std.ascii.isAlphanumeric(key[after + 1])) return false;
    }
    return true;
}

/// Whether `word` holds a name or a part of the one key rule (`isSecretKey`),
/// also written with `-` or with no separator in place of `_`, such as
/// `x-api-key` or `privateKey`. Compared in any case. `fx ask --json` cuts
/// free text before the first line that holds such a word.
pub fn hasSecretKeyPart(word: []const u8) bool {
    inline for (secret_key_words) |part| {
        if (containsIgnoreCase(word, part)) return true;
    }
    return false;
}

/// Whether `text` ends with a name or a part of the key rule, as
/// `hasSecretKeyPart` reads them; a scan that feeds a word one byte at a
/// time asks this after each byte.
pub fn endsWithSecretKeyPart(text: []const u8) bool {
    if (text.len == 0 or !secret_key_word_last_bytes[std.ascii.toLower(text[text.len - 1])]) return false;
    inline for (secret_key_words) |part| {
        if (std.ascii.endsWithIgnoreCase(text, part)) return true;
    }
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

const secret_key_words: []const []const u8 = blk: {
    var words: []const []const u8 = &.{};
    for (secret_key_names ++ secret_key_parts) |name| {
        words = words ++ &[_][]const u8{ name, replaceUnderscores(name, "-"), replaceUnderscores(name, "") };
    }
    break :blk words;
};

fn replaceUnderscores(comptime name: []const u8, comptime separator: []const u8) []const u8 {
    comptime var out: []const u8 = "";
    inline for (name) |byte| out = out ++ if (byte == '_') separator else &[_]u8{byte};
    return out;
}

test "hasSecretKeyPart finds the key rule's names and parts with any separator and in any case" {
    const secret = [_][]const u8{ "client_secret", "API_TOKEN", "x-api-key", "privateKey", "Access-Key", "db_passwd", "DATABASE_URL", "databaseUrl", "max_tokens" };
    for (secret) |word| try std.testing.expect(hasSecretKeyPart(word));
    const plain = [_][]const u8{ "name", "owner", "region", "api", "key", "private", "pass" };
    for (plain) |word| try std.testing.expect(!hasSecretKeyPart(word));
}

fn firstDelimiter(text: []const u8, start: usize, delimiters: []const u8) usize {
    var index = start;
    while (index < text.len) : (index += 1) {
        if (std.mem.findScalar(u8, delimiters, text[index]) != null) return index;
    }
    return text.len;
}

fn isAssignmentKeyChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn isTokenChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.';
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

test "maskSecrets keeps a token count and masks a token secret" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Counts that fx's own trace lines write: a whole value of digits or null,
    // up to a value end, after a key whose every `token` is the plural `tokens`.
    const kept = [_][]const u8{
        "[effort_menu] event=closed image_tokens=0 skill_tokens=0 draft_restored=true",
        "[context_compaction] event=decision max_output_tokens=7000 estimated_tokens=15000",
        "prior_input_tokens=null fixed_tokens=888 measured_tokens=777",
        "tokens=120, input_tokens=99999999999999999999)",
        "{input_tokens=5;output_tokens=6}",
        "\"cache_read_tokens=0\"",
        "estimated_tokens_before=12\tafter_tokens=3",
    };
    for (kept) |text| {
        errdefer std.debug.print("kept case: {s}\n", .{text});
        try std.testing.expectEqualStrings(text, try maskSecrets(arena, text));
    }
    const masked = [_]struct { []const u8, []const u8 }{
        .{ "GITHUB_TOKEN=ghp_examplefaketoken1234567890 end", "GITHUB_TOKEN=[redacted] end" },
        .{ "access_token=abc123def456 end", "access_token=[redacted] end" },
        .{ "tokens=tok_test_abcdef123456 end", "tokens=[redacted] end" },
        // A Telegram bot token: digits, then a colon and the secret. The
        // digits are a prefix of the value, never a count.
        .{ "TELEGRAM_BOT_TOKEN=123456789:AAHtok_test_telegram end", "TELEGRAM_BOT_TOKEN=[redacted] end" },
        .{ "token=123abc end", "token=[redacted] end" },
        .{ "tokens=12:34 end", "tokens=[redacted] end" },
        .{ "api_token=0x1f end", "api_token=[redacted] end" },
        .{ "tokens=12.5 end", "tokens=[redacted] end" },
        // A number under a key that names one token is a credential.
        .{ "GITHUB_TOKEN=123456789012 end", "GITHUB_TOKEN=[redacted] end" },
        .{ "token=null end", "token=[redacted] end" },
        .{ "token_pass_remaining=79.92906 end", "token_pass_remaining=[redacted] end" },
        // Longer than any count, so it may be a credential.
        .{ "input_tokens=123456789012345678901 end", "input_tokens=[redacted] end" },
        .{ "input_tokens=120ms end", "input_tokens=[redacted] end" },
        // A number is still a secret under a key that names one by another word.
        .{ "password=123456 end", "password=[redacted] end" },
        .{ "api_key_tokens=42 end", "api_key_tokens=[redacted] end" },
    };
    for (masked) |case| {
        errdefer std.debug.print("masked case: {s}\n", .{case[1]});
        try std.testing.expectEqualStrings(case[1], try maskSecrets(arena, case[0]));
    }
    // A tool's payload, as `/trace` masks it.
    const payload = try maskToolSecrets(arena, "{\"command\":\"TELEGRAM_BOT_TOKEN=123456789:AAHtok_test_telegram ./bot\",\"input_tokens=120\":1}");
    try std.testing.expect(std.mem.find(u8, payload, "tok_test_") == null);
    try std.testing.expect(std.mem.find(u8, payload, "123456789") == null);
    try std.testing.expect(std.mem.find(u8, payload, "input_tokens=120") != null);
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
        try std.testing.expectEqualStrings(case.want, maskSecretsInto(&buf, case.input));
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
        try std.testing.expect(std.mem.startsWith(u8, masked, maskSecretsInto(&out_buf, text)));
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
        try std.testing.expectEqualStrings(masked, maskSecretsInto(&buf, input));
        var values: SecretValues = .{};
        const collected = try maskSecretsCutShortCollect(arena, input, &values);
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
        try std.testing.expectEqualStrings(case.want, maskSecretsInto(&buf, case.input));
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
        try std.testing.expectEqualStrings(masked, maskSecretsInto(&buf, input));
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
        try std.testing.expectEqualStrings(masked, maskSecretsInto(&buf, input));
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
    try std.testing.expectEqualStrings(want, maskSecretsInto(out, input));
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
    try std.testing.expectEqualStrings(want, maskSecretsInto(&out, cut));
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
        try std.testing.expectEqualStrings(masked, maskSecretsInto(&out, input));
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
        try std.testing.expectEqualStrings(want, maskSecretsInto(&buf, input));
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
        .masked = "clone [redacted URL]",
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

test "maskSecretsCutShortCollect matches maskSecretsCutShort and collects each whole value in order" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for (cut_short_cases) |case| {
        var values: SecretValues = .{};
        try std.testing.expectEqualStrings(
            try maskSecretsCutShort(arena, case.text),
            try maskSecretsCutShortCollect(arena, case.text, &values),
        );
    }

    const token = "ghp_" ++ repeat("A", 36);
    const assignment = "hunter2hunter2";
    const bearer = "Bearer " ++ repeat("B", 20);
    const text = "push " ++ token ++ " then API_KEY=" ++ assignment ++ " and Authorization: " ++ bearer ++ " done";
    var values: SecretValues = .{};
    const masked = try maskSecretsCutShortCollect(arena, text, &values);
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
    _ = try maskSecretsCutShortCollect(arena, long, &masked);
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
    // From #4624's deep review: the kept end started with the accent of the
    // character the cut left out, which joined the "…" before it.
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
    // basename never passes the cut (#4651's ship gate: without the clamp
    // the start underflows).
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

test "FXC-2296: maskSecrets and maskSecretsWith return OutOfMemory and never WriteFailed" {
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
