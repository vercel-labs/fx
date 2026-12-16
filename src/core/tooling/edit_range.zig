const std = @import("std");

const Allocator = std.mem.Allocator;

const version_prefix = "v1:";
const digest_len: usize = 32;
const digest_hex_len: usize = digest_len * 2;
/// Bounded wire length for `v1:<u64>:<u64>:<64-hex>` (at most 109 bytes).
pub const max_token_bytes: usize = 128;

pub const malformed_words = "edit_range is malformed";
pub const malformed_message =
    "edit_file failed: " ++ malformed_words ++ "; call read_file with for_edit=true and pass the returned edit_range verbatim";

const binding_domain = "fx-edit-range-v1";

pub const Digest = [digest_len]u8;

const LineSeparator = enum {
    none,
    lf,
    crlf,

    fn bytes(self: LineSeparator) []const u8 {
        return switch (self) {
            .none => "",
            .lf => "\n",
            .crlf => "\r\n",
        };
    }
};

pub const Token = struct {
    start_line: usize,
    line_count: usize,
    digest: Digest,
};

const LineSpan = struct {
    start_byte: usize,
    end_byte: usize,
    final_separator: LineSeparator,
};

fn computeDigest(
    canonical_path: []const u8,
    file_content_hash: Digest,
    start_line: usize,
    line_count: usize,
) Digest {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(binding_domain);
    hasher.update(&.{0});

    var len_bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &len_bytes, @as(u64, canonical_path.len), .little);
    hasher.update(&len_bytes);
    hasher.update(canonical_path);
    hasher.update(&file_content_hash);

    var start_bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &start_bytes, @as(u64, start_line), .little);
    hasher.update(&start_bytes);

    var count_bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &count_bytes, @as(u64, line_count), .little);
    hasher.update(&count_bytes);

    return hasher.finalResult();
}

/// Builds a verified range token for a valid 1-based non-empty line range.
pub fn create(
    canonical_path: []const u8,
    file_content_hash: Digest,
    start_line: usize,
    line_count: usize,
) ?Token {
    if (start_line == 0 or line_count == 0) return null;
    _ = std.math.add(usize, start_line - 1, line_count) catch return null;
    return .{
        .start_line = start_line,
        .line_count = line_count,
        .digest = computeDigest(canonical_path, file_content_hash, start_line, line_count),
    };
}

/// Formats `token` into `buf` in its canonical ASCII form and returns the slice.
pub fn format(token: Token, buf: *[max_token_bytes]u8) []const u8 {
    const hex = std.fmt.bytesToHex(token.digest, .lower);
    return std.mem.print(
        buf,
        "{s}{d}:{d}:{s}",
        .{ version_prefix, token.start_line, token.line_count, &hex },
    ) catch unreachable;
}

/// Strictly decodes a canonical `edit_range` token or returns null.
pub fn parse(raw: []const u8) ?Token {
    if (raw.len > max_token_bytes) return null;
    if (!std.mem.startsWith(u8, raw, version_prefix)) return null;

    const rest = raw[version_prefix.len..];
    const first_colon = std.mem.findScalar(u8, rest, ':') orelse return null;
    const start_str = rest[0..first_colon];
    const after_first = rest[first_colon + 1 ..];
    const second_colon = std.mem.findScalar(u8, after_first, ':') orelse return null;
    const count_str = after_first[0..second_colon];
    const hex_str = after_first[second_colon + 1 ..];
    if (hex_str.len != digest_hex_len) return null;

    const start_line = parseCanonicalPositive(start_str) orelse return null;
    const line_count = parseCanonicalPositive(count_str) orelse return null;
    _ = std.math.add(usize, start_line - 1, line_count) catch return null;
    const digest = parseLowerHexDigest(hex_str) orelse return null;

    return .{
        .start_line = start_line,
        .line_count = line_count,
        .digest = digest,
    };
}

/// Verifies that `token` matches `canonical_path` and `file_content_hash`.
pub fn verify(
    token: Token,
    canonical_path: []const u8,
    file_content_hash: Digest,
) bool {
    const expected = computeDigest(
        canonical_path,
        file_content_hash,
        token.start_line,
        token.line_count,
    );
    return std.crypto.timing_safe.eql(Digest, token.digest, expected);
}

/// Locates the exact byte span of 1-based lines `[start_line, start_line + line_count)`
/// in `content`, using the same `\n` line boundary convention as `read_file`.
pub fn locateLineSpan(
    content: []const u8,
    start_line: usize,
    line_count: usize,
) ?LineSpan {
    if (start_line == 0 or line_count == 0) return null;
    const end_line = std.math.add(usize, start_line - 1, line_count) catch return null;

    var line_number: usize = 1;
    var line_start: usize = 0;
    var range_start: ?usize = null;
    while (line_start < content.len) : (line_number += 1) {
        const nl_pos = std.mem.findScalarPos(u8, content, line_start, '\n');
        const line_end = if (nl_pos) |pos| pos + 1 else content.len;
        if (line_number == start_line) range_start = line_start;
        if (line_number == end_line) {
            const sep: LineSeparator = if (nl_pos) |pos|
                if (pos > line_start and content[pos - 1] == '\r') .crlf else .lf
            else
                .none;
            return .{
                .start_byte = range_start.?,
                .end_byte = line_end,
                .final_separator = sep,
            };
        }
        if (nl_pos == null) break;
        line_start = line_end;
    }
    return null;
}

/// Replaces `span` in `content` with `new_string`, deleting the range on empty
/// `new_string` and preserving `span.final_separator` for non-empty replacements.
/// Caller owns the returned slice.
pub fn replaceLineSpan(
    alloc: Allocator,
    content: []const u8,
    span: LineSpan,
    new_string: []const u8,
    max_bytes: usize,
) error{ OutOfMemory, ResultTooLarge }![]u8 {
    var body: []const u8 = "";
    var trailing_sep: []const u8 = "";
    if (new_string.len > 0) {
        switch (span.final_separator) {
            .none => {
                body = new_string;
                trailing_sep = "";
            },
            .lf, .crlf => {
                body = stripSingleTrailingNewline(new_string);
                trailing_sep = span.final_separator.bytes();
            },
        }
    }

    const prefix_len = span.start_byte;
    const suffix_len = content.len - span.end_byte;
    var after_len = std.math.add(usize, prefix_len, body.len) catch return error.ResultTooLarge;
    after_len = std.math.add(usize, after_len, trailing_sep.len) catch return error.ResultTooLarge;
    after_len = std.math.add(usize, after_len, suffix_len) catch return error.ResultTooLarge;
    if (after_len > max_bytes) return error.ResultTooLarge;

    const after = try alloc.alloc(u8, after_len);
    var offset: usize = 0;
    @memcpy(after[offset .. offset + prefix_len], content[0..prefix_len]);
    offset += prefix_len;
    @memcpy(after[offset .. offset + body.len], body);
    offset += body.len;
    @memcpy(after[offset .. offset + trailing_sep.len], trailing_sep);
    offset += trailing_sep.len;
    @memcpy(after[offset..], content[span.end_byte..]);
    return after;
}

fn stripSingleTrailingNewline(text: []const u8) []const u8 {
    if (std.mem.endsWith(u8, text, "\r\n")) return text[0 .. text.len - 2];
    if (std.mem.endsWith(u8, text, "\n")) return text[0 .. text.len - 1];
    return text;
}

fn parseCanonicalPositive(text: []const u8) ?usize {
    if (text.len == 0) return null;
    if (text[0] < '1' or text[0] > '9') return null;
    for (text[1..]) |byte| {
        if (byte < '0' or byte > '9') return null;
    }
    return std.fmt.parseInt(usize, text, 10) catch null;
}

fn parseLowerHexDigest(hex: []const u8) ?Digest {
    if (hex.len != digest_hex_len) return null;
    var out: Digest = undefined;
    for (&out, 0..) |*byte, index| {
        const hi = lowerHexNibble(hex[index * 2]) orelse return null;
        const lo = lowerHexNibble(hex[index * 2 + 1]) orelse return null;
        byte.* = (@as(u8, hi) << 4) | lo;
    }
    return out;
}

fn lowerHexNibble(byte: u8) ?u4 {
    return switch (byte) {
        '0'...'9' => @intCast(byte - '0'),
        'a'...'f' => @intCast(byte - 'a' + 10),
        else => null,
    };
}

const testing = std.testing;

fn sha256(bytes: []const u8) Digest {
    var out: Digest = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &out, .{});
    return out;
}

test "edit_range token formats, parses, and verifies canonical path, version, and range" {
    const hash_a = sha256("one\ntwo\n");
    const hash_b = sha256("one\ntwo!\n");
    const token = create("/workspace/a.txt", hash_a, 2, 1) orelse return error.TestUnexpectedResult;

    var buf: [max_token_bytes]u8 = undefined;
    const formatted = format(token, &buf);
    try testing.expect(formatted.len <= max_token_bytes);
    try testing.expect(std.mem.startsWith(u8, formatted, "v1:2:1:"));

    const parsed = parse(formatted) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(token.start_line, parsed.start_line);
    try testing.expectEqual(token.line_count, parsed.line_count);
    try testing.expectEqualSlices(u8, &token.digest, &parsed.digest);

    try testing.expect(verify(parsed, "/workspace/a.txt", hash_a));
    try testing.expect(!verify(parsed, "/workspace/b.txt", hash_a));
    try testing.expect(!verify(parsed, "/workspace/a.txt", hash_b));

    var shifted = parsed;
    shifted.start_line = 1;
    try testing.expect(!verify(shifted, "/workspace/a.txt", hash_a));

    var widened = parsed;
    widened.line_count = 2;
    try testing.expect(!verify(widened, "/workspace/a.txt", hash_a));
}

test "edit_range parse rejects malformed, non-canonical, and overflowing tokens" {
    const valid_hex = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const upper_hex = "0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF";
    for ([_][]const u8{
        "",
        "v2:1:1:" ++ valid_hex,
        "v1:0:1:" ++ valid_hex,
        "v1:1:0:" ++ valid_hex,
        "v1:01:1:" ++ valid_hex,
        "v1:1:01:" ++ valid_hex,
        "v1:+1:1:" ++ valid_hex,
        "v1:1:1:" ++ upper_hex,
        "v1:1:1:" ++ valid_hex[0..63],
        "v1:1:1:" ++ valid_hex ++ "0",
        "v1:1:1:" ++ valid_hex ++ ":extra",
        " v1:1:1:" ++ valid_hex,
        "v1:1:1:" ++ valid_hex ++ "\n",
        "v1:18446744073709551615:2:" ++ valid_hex,
    }) |raw| {
        try testing.expectEqual(@as(?Token, null), parse(raw));
    }
    try testing.expectEqual(@as(?Token, null), create("/a", sha256("x"), 0, 1));
    try testing.expectEqual(@as(?Token, null), create("/a", sha256("x"), 1, 0));
    try testing.expectEqual(@as(?Token, null), create("/a", sha256("x"), std.math.maxInt(usize), 2));
}

test "edit_range locateLineSpan and replaceLineSpan distinguish LF, CRLF, EOF without newline, and deletion" {
    const alloc = testing.allocator;
    const lf = "one\ntwo\nthree\n";
    const crlf = "one\r\ntwo\r\nthree\r\n";
    const no_eof = "one\ntwo";

    const Case = struct {
        content: []const u8,
        start: usize,
        count: usize,
        sep: LineSeparator,
        new_string: []const u8,
        want: []const u8,
    };
    for ([_]Case{
        .{ .content = lf, .start = 2, .count = 1, .sep = .lf, .new_string = "TWO", .want = "one\nTWO\nthree\n" },
        .{ .content = lf, .start = 2, .count = 1, .sep = .lf, .new_string = "TWO\n", .want = "one\nTWO\nthree\n" },
        .{ .content = lf, .start = 2, .count = 1, .sep = .lf, .new_string = "\n", .want = "one\n\nthree\n" },
        .{ .content = lf, .start = 2, .count = 1, .sep = .lf, .new_string = "", .want = "one\nthree\n" },
        .{ .content = crlf, .start = 2, .count = 1, .sep = .crlf, .new_string = "TWO", .want = "one\r\nTWO\r\nthree\r\n" },
        .{ .content = crlf, .start = 2, .count = 1, .sep = .crlf, .new_string = "TWO\n", .want = "one\r\nTWO\r\nthree\r\n" },
        .{ .content = crlf, .start = 2, .count = 1, .sep = .crlf, .new_string = "TWO\r\n", .want = "one\r\nTWO\r\nthree\r\n" },
        .{ .content = crlf, .start = 2, .count = 1, .sep = .crlf, .new_string = "", .want = "one\r\nthree\r\n" },
        .{ .content = no_eof, .start = 2, .count = 1, .sep = .none, .new_string = "TWO", .want = "one\nTWO" },
        .{ .content = no_eof, .start = 2, .count = 1, .sep = .none, .new_string = "", .want = "one\n" },
    }) |case| {
        const span = locateLineSpan(case.content, case.start, case.count) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(case.sep, span.final_separator);
        const replaced = try replaceLineSpan(alloc, case.content, span, case.new_string, 1024);
        defer alloc.free(replaced);
        try testing.expectEqualStrings(case.want, replaced);
    }

    try testing.expectEqual(@as(?LineSpan, null), locateLineSpan("", 1, 1));
    try testing.expectEqual(@as(?LineSpan, null), locateLineSpan(lf, 4, 1));
    try testing.expectEqual(@as(?LineSpan, null), locateLineSpan(lf, 3, 2));
    try testing.expectEqual(@as(?LineSpan, null), locateLineSpan(no_eof, 2, 2));

    const lf_span = locateLineSpan(lf, 2, 1) orelse return error.TestUnexpectedResult;
    try testing.expectError(error.ResultTooLarge, replaceLineSpan(alloc, lf, lf_span, "0123456789", 10));
}

const fuzz_buffer_bytes = 256;

fn fuzzParseEditRange(_: void, smith: *testing.Smith) anyerror!void {
    var buffer: [fuzz_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    const input = buffer[0..len];
    const token = parse(input) orelse return;
    try testing.expect(token.start_line >= 1);
    try testing.expect(token.line_count >= 1);
    _ = std.math.add(usize, token.start_line - 1, token.line_count) catch return error.TestUnexpectedResult;

    var out: [max_token_bytes]u8 = undefined;
    const formatted = format(token, &out);
    try testing.expectEqualStrings(input, formatted);
    const reparsed = parse(formatted) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(token.start_line, reparsed.start_line);
    try testing.expectEqual(token.line_count, reparsed.line_count);
    try testing.expectEqualSlices(u8, &token.digest, &reparsed.digest);
}

test "an edit_range token decodes or is refused on fuzzed bytes, and what decodes writes back the same" {
    try testing.fuzz({}, fuzzParseEditRange, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "v1:1:1:0000000000000000000000000000000000000000000000000000000000000000",
            "v1:42:7:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
            "v1:01:1:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
            "v1:1:1:0123456789ABCDEF0123456789abcdef0123456789abcdef0123456789abcdef",
            "v1:18446744073709551615:2:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
            "v2:1:1:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
        }) ++ @import("fuzz_corpus").edit_range.*),
    });
}

test "every saved input of the edit_range fuzz target starts with the length of the bytes it holds" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").edit_range, fuzz_buffer_bytes);
}
