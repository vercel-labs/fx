const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

/// Backslashes read to count a run before an escaped byte, in test builds,
/// so a test can check that a run is read once and not once per pair.
pub var backslash_reads_for_test: usize = 0;

pub fn leftTrim(line: []const u8) []const u8 {
    var i: usize = 0;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {}
    return line[i..];
}

pub fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t';
}

pub fn isBlankMarkdownLine(line: []const u8) bool {
    return std.mem.trim(u8, line, " \t").len == 0;
}

pub fn isAsciiAlpha(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z');
}

pub fn isAsciiAlphaNumeric(c: u8) bool {
    return isAsciiAlpha(c) or (c >= '0' and c <= '9');
}

pub fn isAsciiWordByte(c: u8) bool {
    return isAsciiAlphaNumeric(c) or c == '_';
}

pub fn isAsciiWhitespace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0b or c == 0x0c;
}

pub fn isTrailingUrlPunctuation(c: u8) bool {
    return c == '.' or c == ',' or c == ';' or c == ':' or c == '!' or c == '?';
}

fn isEscapablePunctuation(byte: u8) bool {
    return switch (byte) {
        '!', '"', '#', '$', '%', '&', '\'', '(', ')', '*', '+', ',', '-', '.', '/', ':', ';', '<', '=', '>', '?', '@', '[', '\\', ']', '^', '_', '`', '{', '|', '}', '~' => true,
        else => false,
    };
}

pub fn isEscapedPunctuationAt(text: []const u8, index: usize) bool {
    if (index == 0 or index >= text.len or !isEscapablePunctuation(text[index])) return false;

    var slash_count: usize = 0;
    var cursor = index;
    while (cursor > 0 and text[cursor - 1] == '\\') : (cursor -= 1) {
        if (builtin.is_test) backslash_reads_for_test += 1;
        slash_count += 1;
    }
    return slash_count % 2 == 1;
}

/// `isEscapedPunctuationAt` for a scan whose indexes only move forward. It
/// keeps the run of backslashes it counted last, so a later index in the same
/// run, as each pair of a long run is, reads none of it again, and a run is
/// read about once in all. The answers are those of `isEscapedPunctuationAt`.
/// One reader serves one text, which must not change while it is read.
pub const EscapeReader = struct {
    /// The run of backslashes `text[run_start..run_end]` counted last.
    run_start: usize = 0,
    run_end: usize = 0,

    pub fn escapedAt(self: *EscapeReader, text: []const u8, index: usize) bool {
        if (index == 0 or index >= text.len or !isEscapablePunctuation(text[index])) return false;
        const last = index - 1;
        if (text[last] != '\\') return false;
        if (last < self.run_start or last >= self.run_end) {
            var start = last;
            while (start > 0 and text[start - 1] == '\\') {
                // The run counted last ends right here, so it goes on back
                // to that run's start.
                if (start == self.run_end and self.run_start < self.run_end) {
                    start = self.run_start;
                    break;
                }
                if (builtin.is_test) backslash_reads_for_test += 1;
                start -= 1;
            }
            self.run_start = start;
            self.run_end = index;
        }
        return (index - self.run_start) % 2 == 1;
    }
};

pub fn appendEscapedPunctuation(alloc: Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    var escapes: EscapeReader = .{};
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '\\' and i + 1 < text.len and escapes.escapedAt(text, i + 1)) {
            try out.append(alloc, text[i + 1]);
            i += 2;
            continue;
        }
        try out.append(alloc, text[i]);
        i += 1;
    }
}

pub fn withoutTerminalHardBreakMarker(line: []const u8, line_has_lf: bool) []const u8 {
    if (!line_has_lf or line.len == 0 or line[line.len - 1] != '\\') return line;

    var slash_start = line.len;
    while (slash_start > 0 and line[slash_start - 1] == '\\') : (slash_start -= 1) {}
    if ((line.len - slash_start) % 2 == 0) return line;
    return line[0 .. line.len - 1];
}

pub fn nthLine(buf: []const u8, n: usize) ?[]const u8 {
    var idx: usize = 0;
    var start: usize = 0;
    while (start < buf.len) {
        const end = std.mem.findScalarPos(u8, buf, start, '\n') orelse buf.len;
        if (idx == n) return buf[start..end];
        idx += 1;
        start = end + 1;
    }
    return null;
}

test "appendEscapedPunctuation reads a long run of backslashes once" {
    const alloc = std.testing.allocator;
    const run = try alloc.alloc(u8, 16 * 1024);
    defer alloc.free(run);
    @memset(run, '\\');
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    backslash_reads_for_test = 0;
    try appendEscapedPunctuation(alloc, &out, run);
    // Each `\\` pair is one escaped backslash.
    try std.testing.expectEqual(run.len / 2, out.items.len);
    try std.testing.expect(backslash_reads_for_test <= 2 * run.len);
}

test "EscapeReader answers as isEscapedPunctuationAt for every short text and forward jump" {
    const alphabet = [_]u8{ '\\', '*', 'a', ' ', 0xc3 };
    var text_buf: [7]u8 = undefined;
    for (0..text_buf.len + 1) |len| {
        var digits: [7]usize = @splat(0);
        while (true) {
            for (0..len) |i| text_buf[i] = alphabet[digits[i]];
            const text = text_buf[0..len];
            // Each step size reads every index, every other one, and so on;
            // the last also jumps past the end, which answers false.
            for (1..4) |step| {
                var reader: EscapeReader = .{};
                var index: usize = 0;
                while (index <= len + 1) : (index += step) {
                    try std.testing.expectEqual(isEscapedPunctuationAt(text, index), reader.escapedAt(text, index));
                }
            }
            var carry: usize = 0;
            while (carry < len) : (carry += 1) {
                digits[carry] += 1;
                if (digits[carry] < alphabet.len) break;
                digits[carry] = 0;
            }
            if (carry == len) break;
        }
    }
}
