//! File names as a file system that folds names compares them, for the permission checks that refuse a change, ask
//! the person, or send it to review. On case-insensitive APFS, a few non-ASCII letters name the same file as ASCII
//! text (`hookſ.json` opens `hooks.json`), HFS+ and casefolded Linux folders leave some code points out of a name, and
//! exFAT on macOS stores a dot as a private-use code point. A check that compares names as ASCII only would miss such
//! a spelling of a protected name, while the file system opens the protected file.
//!
//! Comparisons fold both sides as they go and allocate nothing. They cover only the folds that turn a name into ASCII
//! text, which every protected name is; they do not compare other letters by case or normalize accents. A match can only add a refusal, a question, or a
//! review, so a name that a case-sensitive volume keeps apart costs at most one more of those. Never use these
//! functions where a match grants something, such as a folder an allow covers: folding there would widen the grant.

const std = @import("std");
const wildcard = @import("wildcard.zig");

const Mapping = struct { code_point: u21, ascii: []const u8 };

/// The non-ASCII code points that a file system reads as ASCII text: every code point whose canonical decomposition
/// and full case folding is ASCII (case-insensitive APFS compares names that way), and U+F029, which exFAT on macOS
/// reads as a dot. Other code points in U+F020 to U+F029 stand for characters no protected name holds.
const ascii_mappings = [_]Mapping{
    .{ .code_point = 0x00DF, .ascii = "ss" },
    .{ .code_point = 0x017F, .ascii = "s" },
    .{ .code_point = 0x037E, .ascii = ";" },
    .{ .code_point = 0x1E9E, .ascii = "ss" },
    .{ .code_point = 0x1FEF, .ascii = "`" },
    .{ .code_point = 0x212A, .ascii = "k" },
    .{ .code_point = 0xF029, .ascii = "." },
    .{ .code_point = 0xFB00, .ascii = "ff" },
    .{ .code_point = 0xFB01, .ascii = "fi" },
    .{ .code_point = 0xFB02, .ascii = "fl" },
    .{ .code_point = 0xFB03, .ascii = "ffi" },
    .{ .code_point = 0xFB04, .ascii = "ffl" },
    .{ .code_point = 0xFB05, .ascii = "st" },
    .{ .code_point = 0xFB06, .ascii = "st" },
};

const Range = struct { first: u21, last: u21 };

/// Unicode's default-ignorable code points. Casefolded Linux folders leave all of them out of a name and HFS+ some of
/// them; dropping one that a file system keeps only adds a match.
const ignorable_ranges = [_]Range{
    .{ .first = 0x00AD, .last = 0x00AD },
    .{ .first = 0x034F, .last = 0x034F },
    .{ .first = 0x061C, .last = 0x061C },
    .{ .first = 0x115F, .last = 0x1160 },
    .{ .first = 0x17B4, .last = 0x17B5 },
    .{ .first = 0x180B, .last = 0x180F },
    .{ .first = 0x200B, .last = 0x200F },
    .{ .first = 0x202A, .last = 0x202E },
    .{ .first = 0x2060, .last = 0x206F },
    .{ .first = 0x3164, .last = 0x3164 },
    .{ .first = 0xFE00, .last = 0xFE0F },
    .{ .first = 0xFEFF, .last = 0xFEFF },
    .{ .first = 0xFFA0, .last = 0xFFA0 },
    .{ .first = 0xFFF0, .last = 0xFFF8 },
    .{ .first = 0x1BCA0, .last = 0x1BCA3 },
    .{ .first = 0x1D173, .last = 0x1D17A },
    .{ .first = 0xE0000, .last = 0xE0FFF },
};

fn asciiFor(code_point: u21) ?[]const u8 {
    for (ascii_mappings) |mapping| {
        if (mapping.code_point == code_point) return mapping.ascii;
    }
    return null;
}

fn isIgnorable(code_point: u21) bool {
    for (ignorable_ranges) |range| {
        if (code_point >= range.first and code_point <= range.last) return true;
    }
    return false;
}

/// The code point of `length` bytes at `start` in `text`, or null when those bytes are not valid UTF-8.
fn decode(text: []const u8, start: usize, length: u3) ?u21 {
    if (start + length > text.len) return null;
    const bytes = text[start .. start + length];
    return switch (length) {
        2 => std.unicode.utf8Decode2(bytes[0..2].*) catch null,
        3 => std.unicode.utf8Decode3(bytes[0..3].*) catch null,
        4 => std.unicode.utf8Decode4(bytes[0..4].*) catch null,
        else => null,
    };
}

/// The bytes of `text` as this file compares them, one at a time: ASCII in lower case, a mapped code
/// point as its ASCII text, an ignorable code point as nothing, and every other byte, including invalid UTF-8, as it
/// is. No byte other than `/` itself becomes `/`.
const Folded = struct {
    text: []const u8,
    index: usize = 0,
    pending: []const u8 = "",

    fn next(self: *Folded) ?u8 {
        if (self.pending.len > 0) {
            const byte = self.pending[0];
            self.pending = self.pending[1..];
            return byte;
        }
        while (self.index < self.text.len) {
            const start = self.index;
            const byte = self.text[start];
            if (byte < 0x80) {
                self.index += 1;
                return std.ascii.toLower(byte);
            }
            const length = std.unicode.utf8ByteSequenceLength(byte) catch 1;
            const decoded = decode(self.text, start, length) orelse {
                self.index += 1;
                return byte;
            };
            self.index = start + length;
            if (isIgnorable(decoded)) continue;
            const out = asciiFor(decoded) orelse self.text[start..self.index];
            self.pending = out[1..];
            return out[0];
        }
        return null;
    }
};

/// Whether `a` and `b`, names or paths, are the same once ASCII case, the mapped code points, and ignorable code
/// points are folded.
pub fn eql(a: []const u8, b: []const u8) bool {
    var left: Folded = .{ .text = a };
    var right: Folded = .{ .text = b };
    while (true) {
        const left_byte = left.next();
        const right_byte = right.next();
        if (left_byte == null or right_byte == null) return left_byte == null and right_byte == null;
        if (left_byte.? != right_byte.?) return false;
    }
}

/// The rest of `path` after `folder` and a `/`, as `path` writes it, when `path` lies inside `folder` with names
/// compared as `eql` compares them; null otherwise. The rest is a slice of `path`, so callers never cut `path` at `folder`'s length,
/// which folding can change.
pub fn restInside(folder: []const u8, path: []const u8) ?[]const u8 {
    var folder_bytes: Folded = .{ .text = folder };
    var path_bytes: Folded = .{ .text = path };
    while (folder_bytes.next()) |byte| {
        const other = path_bytes.next() orelse return null;
        if (byte != other) return null;
    }
    // `folder` must end where a code point of `path` ends, at a separator: `s` is no folder of `ßh/x`.
    if (path_bytes.pending.len > 0) return null;
    const separator = path_bytes.next() orelse return null;
    if (separator != '/') return null;
    return path[path_bytes.index..];
}

/// Whether `path` lies inside `folder` with names compared as `eql` compares them.
pub fn isInside(folder: []const u8, path: []const u8) bool {
    return restInside(folder, path) != null;
}

/// Whether `candidate` matches the permission-rule `pattern` with both compared as `eql` compares them: `*` matches
/// any run of folded bytes, including none, and `?` matches one folded byte, as `wildcard.match` does for bytes as
/// written. A `*` or `?` can take part of a letter that folds to several bytes (`s*` matches `ßx`), so it matches
/// more than a file system would, which suits only checks that refuse, ask, or review. Use it only alongside the
/// exact match, never in its place: folding drops ignorable code points and shortens some characters, so a `?`
/// that counts bytes as written can match where it would not here.
pub fn globMatch(pattern: []const u8, candidate: []const u8) bool {
    var pattern_bytes: Folded = .{ .text = pattern };
    var candidate_bytes: Folded = .{ .text = candidate };
    var star: ?Folded = null;
    var star_candidate: Folded = candidate_bytes;
    while (true) {
        var candidate_next = candidate_bytes;
        const candidate_byte = candidate_next.next() orelse break;
        var pattern_next = pattern_bytes;
        if (pattern_next.next()) |pattern_byte| {
            if (pattern_byte == '*') {
                star = pattern_next;
                star_candidate = candidate_bytes;
                pattern_bytes = pattern_next;
                continue;
            }
            if (pattern_byte == '?' or pattern_byte == candidate_byte) {
                pattern_bytes = pattern_next;
                candidate_bytes = candidate_next;
                continue;
            }
        }
        // Let the last `*` take one more candidate byte, and match the rest again.
        pattern_bytes = star orelse return false;
        _ = star_candidate.next();
        candidate_bytes = star_candidate;
    }
    while (pattern_bytes.next()) |pattern_byte| {
        if (pattern_byte != '*') return false;
    }
    return true;
}

/// Whether `candidate` is the folder a permission-rule pattern `<folder>/**` names, or inside it, with names compared
/// as `eql` compares them. False for any other pattern, including a bare `/**`.
pub fn directoryTreeMatches(pattern: []const u8, candidate: []const u8) bool {
    if (!std.mem.endsWith(u8, pattern, "/**") or pattern.len == "/**".len) return false;
    const folder = pattern[0 .. pattern.len - "/**".len];
    return eql(folder, candidate) or isInside(folder, candidate);
}

/// Whether `text` ends with `suffix` with names compared as `eql` compares them: some tail of `text` that starts at a
/// character boundary equals `suffix`. This fits only a suffix that no mapping's ASCII text can end partway into, such
/// as `.git`; `x` + U+00DF ends with `ss` here but not with `s`.
pub fn endsWith(text: []const u8, suffix: []const u8) bool {
    var start = text.len;
    while (true) {
        if (eql(text[start..], suffix)) return true;
        if (start == 0) return false;
        start -= 1;
        // Step back to the first byte of a character, so a tail never starts inside a UTF-8 sequence.
        while (start > 0 and text[start] & 0xC0 == 0x80) start -= 1;
    }
}

test "names that a folding file system reads as the same are equal, and other names are not" {
    const same = [_][2][]const u8{
        .{ "hooks.json", "HOOKS.JSON" },
        .{ "hooks.json", "hook\u{17F}.json" },
        .{ "hooks.json", "hoo\u{212A}s.json" },
        .{ ".ssh", ".\u{DF}h" },
        .{ ".ssh", ".\u{1E9E}h" },
        .{ "config", "con\u{FB01}g" },
        .{ "hooks-trust.json", "hooks-tru\u{FB06}.json" },
        .{ "hooks-trust.json", "hooks-tru\u{FB05}.json" },
        .{ "office", "o\u{FB03}ce" },
        .{ ".fx", "\u{F029}fx" },
        .{ "hooks.json", "hoo\u{200C}ks.json" },
        .{ "hooks.json", "hooks.json\u{FEFF}" },
        .{ "hooks.json", "hooks\u{E0001}.json" },
        .{ "", "\u{200B}" },
    };
    for (same) |pair| {
        std.testing.expect(eql(pair[0], pair[1])) catch |err| {
            std.debug.print("{s} vs {s}\n", .{ pair[0], pair[1] });
            return err;
        };
        try std.testing.expect(eql(pair[1], pair[0]));
    }
    const different = [_][2][]const u8{
        .{ "hooks.json", "hooks\u{307}.json" },
        .{ "hooks.json", "hook\u{FF53}.json" },
        .{ "i.json", "\u{130}.json" },
        .{ "i.json", "\u{131}.json" },
        .{ "strasse.md", "stra\u{DF}e.mdx" },
        .{ "hooks.json", "hooks.jso" },
        .{ "a/b", "a\u{C0}\u{AF}b" },
        .{ "a/b", "a\u{F022}b" },
    };
    for (different) |pair| {
        std.testing.expect(!eql(pair[0], pair[1])) catch |err| {
            std.debug.print("{s} vs {s}\n", .{ pair[0], pair[1] });
            return err;
        };
    }
}

test "invalid UTF-8 compares as its bytes and never becomes a separator or a dot" {
    try std.testing.expect(eql("a\xC0\xAFb", "a\xC0\xAFb"));
    try std.testing.expect(!eql("a/b", "a\xC0\xAFb"));
    try std.testing.expect(!eql("a.b", "a\xC0\xAEb"));
    try std.testing.expect(!eql("a", "a\xE2\x80"));
    try std.testing.expect(eql("a\xE2\x80", "A\xE2\x80"));
    try std.testing.expect(!eql("ab", "a\xEDb"));
    // A surrogate and an overlong three-byte form are invalid, so they compare as their bytes.
    try std.testing.expect(!eql("a", "a\xED\xA0\x80"));
    try std.testing.expect(!eql("a/", "a\xE0\x80\xAF"));
    try std.testing.expect(eql("a\xED\xA0\x80", "A\xED\xA0\x80"));
}

test "no mapping holds a separator" {
    for (ascii_mappings) |mapping| {
        try std.testing.expect(mapping.ascii.len > 0);
        try std.testing.expect(std.mem.findScalar(u8, mapping.ascii, '/') == null);
        for (mapping.ascii) |byte| try std.testing.expect(byte < 0x80);
    }
}

test "a pattern matches a candidate with both folded, and `*` and `?` keep their meaning" {
    try std.testing.expect(globMatch("Secrets.env", "secrets.env"));
    try std.testing.expect(globMatch("*.ENV", "config/local.env"));
    try std.testing.expect(globMatch("secrets.env", "secret\u{17F}.env"));
    try std.testing.expect(globMatch(".ssh/*", ".\u{DF}h/id"));
    try std.testing.expect(globMatch("s?cret*", "SECRETS.ENV"));
    try std.testing.expect(globMatch("*", ""));
    try std.testing.expect(globMatch("a*b*c", "AxxBxxC"));
    try std.testing.expect(!globMatch("secrets.env", "secrets.env.bak"));
    try std.testing.expect(!globMatch("secrets.env", "\u{FF53}ecrets.env"));
    try std.testing.expect(!globMatch("?", ""));
    try std.testing.expect(!globMatch("a*b", "ac"));
}

test "every exact wildcard match of ASCII names is also a folded match, and they agree when nothing differs in case" {
    const alphabet = "aA/*?";
    const candidates = "aA/";
    var pattern_buffer: [4]u8 = undefined;
    var candidate_buffer: [4]u8 = undefined;
    var pattern_len: usize = 0;
    while (pattern_len <= 3) : (pattern_len += 1) {
        var pattern_code: usize = 0;
        while (pattern_code < std.math.pow(usize, alphabet.len, pattern_len)) : (pattern_code += 1) {
            var code = pattern_code;
            for (pattern_buffer[0..pattern_len]) |*byte| {
                byte.* = alphabet[code % alphabet.len];
                code /= alphabet.len;
            }
            const pattern = pattern_buffer[0..pattern_len];
            var candidate_len: usize = 0;
            while (candidate_len <= 3) : (candidate_len += 1) {
                var candidate_code: usize = 0;
                while (candidate_code < std.math.pow(usize, candidates.len, candidate_len)) : (candidate_code += 1) {
                    var rest = candidate_code;
                    for (candidate_buffer[0..candidate_len]) |*byte| {
                        byte.* = candidates[rest % candidates.len];
                        rest /= candidates.len;
                    }
                    const candidate = candidate_buffer[0..candidate_len];
                    const exact = wildcard.match(pattern, candidate);
                    const folded = globMatch(pattern, candidate);
                    if (exact) try std.testing.expect(folded);
                    const has_upper = std.mem.findScalar(u8, pattern, 'A') != null or std.mem.findScalar(u8, candidate, 'A') != null;
                    if (!has_upper) try std.testing.expectEqual(exact, folded);
                }
            }
        }
    }
}

/// `text` folded into `buffer`, as `globMatch` reads it; for tests.
fn foldedForTest(buffer: []u8, text: []const u8) []const u8 {
    var bytes: Folded = .{ .text = text };
    var len: usize = 0;
    while (bytes.next()) |byte| : (len += 1) buffer[len] = byte;
    return buffer[0..len];
}

test "a folded wildcard match is the byte wildcard match of the folded texts, over mapped letters, ignorables, and invalid bytes" {
    const pieces = [_][]const u8{ "a", "S", "s", "/", "*", "?", "\u{DF}", "\u{17F}", "\u{212A}", "\u{FB03}", "\u{F029}", "\u{200B}", "\u{E9}", "\xC0", "\xE2\x80" };
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();
    var pattern_buffer: [64]u8 = undefined;
    var candidate_buffer: [64]u8 = undefined;
    var folded_pattern: [64]u8 = undefined;
    var folded_candidate: [64]u8 = undefined;
    for (0..20_000) |_| {
        var pattern_len: usize = 0;
        for (0..random.uintLessThan(usize, 6)) |_| {
            const piece = pieces[random.uintLessThan(usize, pieces.len)];
            @memcpy(pattern_buffer[pattern_len..][0..piece.len], piece);
            pattern_len += piece.len;
        }
        var candidate_len: usize = 0;
        for (0..random.uintLessThan(usize, 6)) |_| {
            var piece = pieces[random.uintLessThan(usize, pieces.len)];
            if (std.mem.eql(u8, piece, "*") or std.mem.eql(u8, piece, "?")) piece = "a";
            @memcpy(candidate_buffer[candidate_len..][0..piece.len], piece);
            candidate_len += piece.len;
        }
        const pattern = pattern_buffer[0..pattern_len];
        const candidate = candidate_buffer[0..candidate_len];
        const expected = wildcard.match(foldedForTest(&folded_pattern, pattern), foldedForTest(&folded_candidate, candidate));
        std.testing.expectEqual(expected, globMatch(pattern, candidate)) catch |err| {
            std.debug.print("pattern {x} candidate {x}\n", .{ pattern, candidate });
            return err;
        };
    }
}

test "a folder pattern matches the folder and what is inside it, folded" {
    try std.testing.expect(directoryTreeMatches("Secrets/**", "secrets"));
    try std.testing.expect(directoryTreeMatches("Secrets/**", "secrets/a/b"));
    try std.testing.expect(directoryTreeMatches(".ssh/**", ".\u{DF}h/id"));
    try std.testing.expect(!directoryTreeMatches("Secrets/**", "secretsx/a"));
    try std.testing.expect(!directoryTreeMatches("/**", "/tmp"));
    try std.testing.expect(!directoryTreeMatches("Secrets/*", "secrets/a"));
}

test "no mapping holds a wildcard" {
    for (ascii_mappings) |mapping| {
        try std.testing.expect(std.mem.findScalar(u8, mapping.ascii, '*') == null);
        try std.testing.expect(std.mem.findScalar(u8, mapping.ascii, '?') == null);
    }
}

test "a name ends with a suffix when some tail of it folds to the suffix" {
    try std.testing.expect(endsWith("mirror.git", ".git"));
    try std.testing.expect(endsWith("mirror.GIT", ".git"));
    try std.testing.expect(endsWith("mirror.gi\u{200C}t", ".git"));
    try std.testing.expect(endsWith("mirror\u{F029}git", ".git"));
    try std.testing.expect(endsWith(".git", ".git"));
    try std.testing.expect(endsWith("anything", ""));
    try std.testing.expect(!endsWith("mirror.gitx", ".git"));
    try std.testing.expect(!endsWith("git", ".git"));
    try std.testing.expect(!endsWith("mirror.g\u{FF49}t", ".git"));
    // A tail never starts inside a multi-byte character.
    try std.testing.expect(endsWith("x\u{DF}", "ss"));
    try std.testing.expect(!endsWith("x\u{DF}", "s"));
}

test "the rest inside a folder is the path as written after the folder's separator" {
    try std.testing.expectEqualStrings("hooks.json", restInside("/Users/example/.fx", "/Users/example/.fx/hooks.json").?);
    try std.testing.expectEqualStrings("hook\u{17F}.json", restInside("/Users/example/.fx", "/Users/example/.FX/hook\u{17F}.json").?);
    try std.testing.expectEqualStrings("x/y", restInside("/a/ss", "/a/\u{DF}/x/y").?);
    try std.testing.expectEqualStrings("x", restInside("/a/\u{DF}", "/a/ss/x").?);
    try std.testing.expectEqualStrings("x", restInside("/a/tasks", "/a/ta\u{17F}\u{212A}s/x").?);
    try std.testing.expectEqualStrings("x", restInside("/a/b", "/a/b\u{200C}/x").?);
    // A folder that ends inside a folded code point, a longer name, or the folder itself is no folder of the path.
    try std.testing.expect(restInside("/a/s", "/a/\u{DF}h/x") == null);
    try std.testing.expect(restInside("/a/ctrl", "/a/ctrl-notes.txt") == null);
    try std.testing.expect(restInside("/a/ctrl", "/a/ctrl") == null);
    try std.testing.expect(restInside("/a/ctrl", "/a") == null);
    try std.testing.expect(isInside("/a/ctrl", "/a/CTRL/x"));
}
