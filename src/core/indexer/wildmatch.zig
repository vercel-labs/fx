//! Byte-wise glob matching for repository ignore rules and conditional config
//! patterns. Matching is pure, iterative, allocation-free, and thread-safe,
//! with a bounded internal step budget so adversarial inputs fail open.

const std = @import("std");

/// Options controlling path-separator and ASCII case-folding behavior.
pub const Flags = struct {
    pathname: bool = false,
    casefold: bool = false,
};

/// Default upper bound on matching loop steps and scanned bytes per call to
/// `match` before returning `false` on pathological inputs.
const default_max_match_steps: usize = 1 << 16;

const GlobKind = enum {
    /// Matches any sequence of bytes, including '/'.
    any_star,
    /// Matches "" or any prefix ending immediately after '/'.
    any_dirs,
};

const GlobMark = struct {
    p: usize,
    t: usize,
    kind: GlobKind,
};

const SegMark = struct {
    p: usize,
    t: usize,
};

const BracketOutcome = enum {
    matched,
    unmatched,
    invalid,
};

const BracketResult = struct {
    outcome: BracketOutcome,
    next_p: usize,
};

const ScanOutcome = union(enum) {
    found: usize,
    end,
    exhausted,
};

/// Returns `true` if `text` fully matches `pattern` under `flags`.
/// Both slices stop at their first NUL byte (`0x00`), checked lazily.
/// Malformed patterns and inputs exceeding the default step budget return `false`.
pub fn match(pattern: []const u8, text: []const u8, flags: Flags) bool {
    var budget: usize = default_max_match_steps;
    return matchBounded(pattern, text, flags, &budget);
}

/// Package-internal variant of `match` that draws from a caller-owned step
/// `budget`. Every loop iteration and byte scan (including trailing `*`, `**/`
/// backtracking, `*` collapse, and bracket/`[:` scans) decrements `budget`
/// before advancing; exhaustion returns `false`.
pub fn matchBounded(pattern: []const u8, text: []const u8, flags: Flags, budget: *usize) bool {
    var p: usize = 0;
    var t: usize = 0;
    var glob: ?GlobMark = null;
    var seg: ?SegMark = null;

    while (true) {
        if (!takeStep(budget)) return false;

        if (atEnd(pattern, p)) {
            if (atEnd(text, t)) return true;
        } else switch (pattern[p]) {
            '*' => {
                const star_start = p;
                var star_end = p + 1;
                while (!atEnd(pattern, star_end) and pattern[star_end] == '*') {
                    if (!takeStep(budget)) return false;
                    star_end += 1;
                }
                if (!flags.pathname) {
                    if (atEnd(pattern, star_end)) return true;
                    glob = .{ .p = star_end, .t = t, .kind = .any_star };
                    seg = null;
                    p = star_end;
                    continue;
                }
                const run_len = star_end - star_start;
                const at_seg_start = star_start == 0 or pattern[star_start - 1] == '/';
                if (run_len >= 2 and at_seg_start) {
                    if (atEnd(pattern, star_end)) return true;
                    if (pattern[star_end] == '/') {
                        glob = .{ .p = star_end + 1, .t = t, .kind = .any_dirs };
                        seg = null;
                        p = star_end + 1;
                        continue;
                    }
                    if (pattern[star_end] == '\\' and !atEnd(pattern, star_end + 1) and pattern[star_end + 1] == '/') {
                        glob = .{ .p = star_end, .t = t, .kind = .any_star };
                        seg = null;
                        p = star_end;
                        continue;
                    }
                }
                if (atEnd(pattern, star_end)) {
                    switch (scanTo(text, t, '/', budget)) {
                        .found => seg = null,
                        .end => return true,
                        .exhausted => return false,
                    }
                } else {
                    seg = .{ .p = star_end, .t = t };
                    p = star_end;
                    continue;
                }
            },
            '\\' => {
                if (atEnd(pattern, p + 1)) return false;
                // Escaped pattern byte stays unfolded to match git 2.56.1.
                if (!atEnd(text, t) and foldByte(text[t], flags.casefold) == pattern[p + 1]) {
                    p += 2;
                    t += 1;
                    continue;
                }
            },
            '?' => {
                if (!atEnd(text, t) and !(flags.pathname and text[t] == '/')) {
                    p += 1;
                    t += 1;
                    continue;
                }
            },
            '[' => {
                if (!atEnd(text, t) and !(flags.pathname and text[t] == '/')) {
                    const res = matchBracket(pattern, p + 1, text[t], flags.casefold, budget);
                    switch (res.outcome) {
                        .matched => {
                            p = res.next_p;
                            t += 1;
                            continue;
                        },
                        .unmatched => {},
                        .invalid => return false,
                    }
                }
            },
            else => |lit| {
                if (!atEnd(text, t) and foldByte(text[t], flags.casefold) == foldByte(lit, flags.casefold)) {
                    p += 1;
                    t += 1;
                    continue;
                }
            },
        }

        if (seg) |*s| {
            if (!atEnd(text, s.t) and text[s.t] != '/') {
                s.t += 1;
                p = s.p;
                t = s.t;
                continue;
            }
            seg = null;
        }
        if (glob) |*g| {
            switch (g.kind) {
                .any_star => {
                    if (atEnd(text, g.t)) return false;
                    g.t += 1;
                },
                .any_dirs => switch (scanTo(text, g.t, '/', budget)) {
                    .found => |slash| g.t = slash + 1,
                    .end, .exhausted => return false,
                },
            }
            p = g.p;
            t = g.t;
            continue;
        }
        return false;
    }
}

fn matchBracket(pat: []const u8, start_after_open: usize, t: u8, casefold: bool, budget: *usize) BracketResult {
    var i = start_after_open;
    if (atEnd(pat, i)) return .{ .outcome = .invalid, .next_p = i };

    var negated = false;
    if (pat[i] == '!' or pat[i] == '^') {
        negated = true;
        i += 1;
        if (atEnd(pat, i)) return .{ .outcome = .invalid, .next_p = i };
    }

    const t_fold = foldByte(t, casefold);
    var matched = false;
    var first = true;
    var cached_rbracket: usize = 0;

    while (true) {
        if (!takeStep(budget)) return .{ .outcome = .invalid, .next_p = i };
        if (atEnd(pat, i)) return .{ .outcome = .invalid, .next_p = i };
        if (!first and pat[i] == ']') {
            return .{
                .outcome = if (matched != negated) .matched else .unmatched,
                .next_p = i + 1,
            };
        }
        first = false;

        if (pat[i] == '[' and !atEnd(pat, i + 1) and pat[i + 1] == ':') {
            const name_start = i + 2;
            if (cached_rbracket < name_start) {
                switch (scanTo(pat, name_start, ']', budget)) {
                    .found => |idx| cached_rbracket = idx,
                    .end, .exhausted => return .{ .outcome = .invalid, .next_p = name_start },
                }
            }
            if (cached_rbracket > name_start and pat[cached_rbracket - 1] == ':') {
                const name = pat[name_start .. cached_rbracket - 1];
                const hit = matchPosixClass(name, t, casefold) orelse return .{ .outcome = .invalid, .next_p = i };
                if (hit) matched = true;
                i = cached_rbracket + 1;
                continue;
            }
        }

        const lo = readBracketByte(pat, &i) orelse return .{ .outcome = .invalid, .next_p = i };
        // Single bracket elements stay unfolded to match git 2.56.1.
        if (t_fold == lo) matched = true;

        if (!atEnd(pat, i) and pat[i] == '-' and !atEnd(pat, i + 1) and pat[i + 1] != ']') {
            i += 1;
            const hi = readBracketByte(pat, &i) orelse return .{ .outcome = .invalid, .next_p = i };
            if (lo <= hi) {
                if ((t >= lo and t <= hi) or
                    (casefold and std.ascii.isAlphabetic(t) and (t ^ 0x20) >= lo and (t ^ 0x20) <= hi))
                {
                    matched = true;
                }
            }
        }
    }
}

fn readBracketByte(pat: []const u8, i: *usize) ?u8 {
    if (pat[i.*] == '\\') {
        if (atEnd(pat, i.* + 1)) return null;
        const b = pat[i.* + 1];
        i.* += 2;
        return b;
    }
    const b = pat[i.*];
    i.* += 1;
    return b;
}

/// Evaluates the 12 supported ASCII character classes. Returns `null` when
/// `name` is not recognized.
fn matchPosixClass(name: []const u8, t: u8, casefold: bool) ?bool {
    if (name.len < 5 or name.len > 6) return null;
    if (std.mem.eql(u8, name, "alnum")) return std.ascii.isAlphanumeric(t);
    if (std.mem.eql(u8, name, "alpha")) return std.ascii.isAlphabetic(t);
    if (std.mem.eql(u8, name, "blank")) return t == ' ' or t == '\t';
    if (std.mem.eql(u8, name, "cntrl")) return std.ascii.isControl(t);
    if (std.mem.eql(u8, name, "digit")) return std.ascii.isDigit(t);
    if (std.mem.eql(u8, name, "graph")) return std.ascii.isGraphical(t);
    if (std.mem.eql(u8, name, "lower")) return if (casefold) std.ascii.isAlphabetic(t) else std.ascii.isLower(t);
    if (std.mem.eql(u8, name, "print")) return std.ascii.isPrint(t);
    if (std.mem.eql(u8, name, "punct")) return std.ascii.isPunctuation(t);
    if (std.mem.eql(u8, name, "space")) return t == ' ' or t == '\t' or t == '\n' or t == '\r';
    if (std.mem.eql(u8, name, "upper")) return if (casefold) std.ascii.isAlphabetic(t) else std.ascii.isUpper(t);
    if (std.mem.eql(u8, name, "xdigit")) return std.ascii.isHex(t);
    return null;
}

fn foldByte(b: u8, casefold: bool) u8 {
    return if (casefold) std.ascii.toLower(b) else b;
}

fn atEnd(slice: []const u8, i: usize) bool {
    return i >= slice.len or slice[i] == 0;
}

fn takeStep(budget: *usize) bool {
    if (budget.* == 0) return false;
    budget.* -= 1;
    return true;
}

fn scanTo(slice: []const u8, start: usize, needle: u8, budget: *usize) ScanOutcome {
    var i = start;
    while (!atEnd(slice, i)) {
        if (!takeStep(budget)) return .exhausted;
        if (slice[i] == needle) return .{ .found = i };
        i += 1;
    }
    return .end;
}

test "wildmatch literals, escapes, single-segment stars, and question marks" {
    const testing = std.testing;
    try testing.expect(match("", "", .{}));
    try testing.expect(!match("", "a", .{}));
    try testing.expect(match("abc", "abc", .{}));
    try testing.expect(!match("abc", "ab", .{}));
    try testing.expect(!match("abc", "abcd", .{}));

    try testing.expect(match("*", "", .{}));
    try testing.expect(match("*", "a/b", .{}));
    try testing.expect(match("*", "", .{ .pathname = true }));
    try testing.expect(match("*", "abc", .{ .pathname = true }));
    try testing.expect(!match("*", "a/b", .{ .pathname = true }));
    try testing.expect(match("a*b", "ax/yb", .{}));
    try testing.expect(!match("a*b", "ax/yb", .{ .pathname = true }));

    try testing.expect(match("a?c", "a/c", .{}));
    try testing.expect(!match("a?c", "a/c", .{ .pathname = true }));
    try testing.expect(match("a?c", "abc", .{ .pathname = true }));

    try testing.expect(match("a\\*b", "a*b", .{}));
    try testing.expect(!match("a\\*b", "axb", .{}));
    try testing.expect(match("a\\?b", "a?b", .{}));
    try testing.expect(match("a\\\\b", "a\\b", .{}));
    try testing.expect(match("a\\a", "aa", .{}));
    try testing.expect(match("a\\/b", "a/b", .{ .pathname = true }));
    try testing.expect(!match("\\", "", .{}));
    try testing.expect(!match("a\\", "a", .{}));
    try testing.expect(!match("*\\", "abc", .{}));
}

test "wildmatch globstar, consecutive stars, and escaped slashes" {
    const testing = std.testing;
    const path: Flags = .{ .pathname = true };

    try testing.expect(match("**", "", path));
    try testing.expect(match("**", "/", path));
    try testing.expect(match("**", "//", path));
    try testing.expect(match("**", "a/b", path));
    try testing.expect(match("**/", "", path));
    try testing.expect(match("**/", "/", path));
    try testing.expect(match("**/", "a/", path));
    try testing.expect(!match("**/", "a", path));
    try testing.expect(!match("**/", "", .{}));

    try testing.expect(!match("/**", "", path));
    try testing.expect(match("/**", "/", path));
    try testing.expect(match("/**", "/a/b", path));
    try testing.expect(!match("/**", "a/b", path));
    try testing.expect(!match("/**/", "", path));
    try testing.expect(match("/**/", "/", path));
    try testing.expect(match("/**/", "/a/b/", path));
    try testing.expect(!match("/**/", "/a", path));

    try testing.expect(match("**/a", "a", path));
    try testing.expect(match("**/a", "/a", path));
    try testing.expect(match("**/a", "//a", path));
    try testing.expect(match("**/a", "x/y/a", path));
    try testing.expect(!match("**/a", "xa", path));
    try testing.expect(!match("**/a", "a", .{}));
    try testing.expect(match("**/a", "x/a", .{}));

    try testing.expect(match("a/**/b", "a/b", path));
    try testing.expect(match("a/**/b", "a//b", path));
    try testing.expect(match("a/**/b", "a/x/y/b", path));
    try testing.expect(!match("a/**/b", "ab", path));
    try testing.expect(!match("a/**/b", "a/b", .{}));

    try testing.expect(match("a/***/b", "a/b", path));
    try testing.expect(match("a/***/b", "a/x/y/b", path));
    try testing.expect(match("a/****/b", "a/b", path));
    try testing.expect(match("a/***", "a/1/2/3", path));
    try testing.expect(match("***/foo", "foo", path));

    try testing.expect(!match("a/**", "a", path));
    try testing.expect(match("a/**", "a/", path));
    try testing.expect(match("a/**", "a/b/c", path));
    try testing.expect(!match("a/**/", "a", path));
    try testing.expect(match("a/**/", "a/", path));
    try testing.expect(match("a/**/", "a/b/", path));
    try testing.expect(!match("a/**/", "a/b", path));

    try testing.expect(match("a\\/**/b", "a/b", path));
    try testing.expect(match("a\\/**/b", "a/x/y/b", path));
    try testing.expect(!match("a/**\\/b", "a/b", path));
    try testing.expect(match("a/**\\/b", "a//b", path));
    try testing.expect(match("a/**\\/b", "a/x/b", path));
    try testing.expect(match("a/**\\/b", "a/x/y/b", path));
    try testing.expect(!match("a/**\\//b", "a//b", path));
    try testing.expect(match("a/**\\//b", "a///b", path));
    try testing.expect(match("a/**\\//b", "a/x//b", path));
    try testing.expect(match("a/**\\\\/", "a/x\\/", path));
    try testing.expect(!match("a/**\\\\/", "a/x/y\\/", path));

    try testing.expect(!match("a**", "a/b", path));
    try testing.expect(!match("**a", "x/a", path));
    try testing.expect(!match("v**/z", "vx/y/z", path));
    try testing.expect(match("v**/z", "vx/z", path));
    try testing.expect(!match("a/**\\*", "a/b/c*", path));
    try testing.expect(match("a/**\\*", "a/b*", path));
    try testing.expect(!match("a/\\**/b", "a/x/b", path));
    try testing.expect(match("a/\\**/b", "a/*/b", path));

    try testing.expect(match("**/a*", "a/a1", path));
    try testing.expect(!match("**/a*", "a/b/c", path));
    try testing.expect(match("**/a*b/c*d", "a1b/x/a2b/c3d", path));
    try testing.expect(match("a/**/b/c*d", "a/b/c1/b/c2d", path));
    try testing.expect(match("a/**\\/*x", "a/1x/2/3x", path));
    try testing.expect(match("/Users/example/work/**", "/Users/example/work/repo/.git", path));
}

test "wildmatch brackets, POSIX classes, and malformed bracket handling" {
    const testing = std.testing;
    const path: Flags = .{ .pathname = true };

    try testing.expect(match("[abc]", "b", .{}));
    try testing.expect(!match("[abc]", "d", .{}));
    try testing.expect(!match("[!a]", "a", .{}));
    try testing.expect(match("[!a]", "b", .{}));
    try testing.expect(!match("[^a]", "a", .{}));
    try testing.expect(match("[^a]", "b", .{}));
    try testing.expect(match("[\\!a]", "!", .{}));
    try testing.expect(match("[\\^a]", "^", .{}));

    try testing.expect(match("[]a]", "]", .{}));
    try testing.expect(match("[]]", "]", .{}));
    try testing.expect(!match("[!]]", "]", .{}));
    try testing.expect(!match("[^]]", "]", .{}));
    try testing.expect(match("[]-a]", "_", .{}));
    try testing.expect(match("[a-]", "-", .{}));
    try testing.expect(match("[-a]", "-", .{}));
    try testing.expect(match("[--]", "-", .{}));
    try testing.expect(match("[---]", "-", .{}));
    try testing.expect(match("[--0]", ".", .{}));
    try testing.expect(match("[a-]]", "a]", .{}));

    try testing.expect(match("[z-a]", "z", .{}));
    try testing.expect(!match("[z-a]", "m", .{}));
    try testing.expect(!match("[z-a]", "a", .{}));
    try testing.expect(match("[z-a-c]", "z", .{}));
    try testing.expect(match("[z-a-c]", "-", .{}));
    try testing.expect(match("[z-a-c]", "c", .{}));
    try testing.expect(!match("[z-a-c]", "b", .{}));
    try testing.expect(match("[a-c-e]", "-", .{}));
    try testing.expect(!match("[a-c-e]", "d", .{}));

    try testing.expect(match("[a\\-c]", "-", .{}));
    try testing.expect(!match("[a\\-c]", "b", .{}));
    try testing.expect(match("[a-\\c]", "b", .{}));
    try testing.expect(match("[\\a-c]", "b", .{}));
    try testing.expect(match("[\\]]", "]", .{}));
    try testing.expect(match("[\\\\]", "\\", .{}));

    try testing.expect(match("a[b/c]d", "abd", path));
    try testing.expect(!match("a[b/c]d", "a/d", path));
    try testing.expect(match("a[b/c]d", "a/d", .{}));
    try testing.expect(!match("a[!b]d", "a/d", path));
    try testing.expect(match("a[!b]d", "a/d", .{}));
    try testing.expect(!match("a[.-0]d", "a/d", path));
    try testing.expect(match("a[.-0]d", "a/d", .{}));
    try testing.expect(!match("a[/]d", "a/d", path));
    try testing.expect(match("a[/]d", "a/d", .{}));

    try testing.expect(match("[[:alnum:]]", "Z", .{}));
    try testing.expect(match("[[:alpha:]]", "a", .{}));
    try testing.expect(match("[[:blank:]]", "\t", .{}));
    try testing.expect(match("[[:blank:]]", " ", .{}));
    try testing.expect(match("[[:cntrl:]]", "\x0b", .{}));
    try testing.expect(match("[[:cntrl:]]", "\x7f", .{}));
    try testing.expect(match("[[:digit:]]", "7", .{}));
    try testing.expect(match("[[:graph:]]", "/", .{}));
    try testing.expect(!match("[[:graph:]]", "/", path));
    try testing.expect(match("[[:lower:]]", "m", .{}));
    try testing.expect(!match("[[:lower:]]", "M", .{}));
    try testing.expect(match("[[:print:]]", " ", .{}));
    try testing.expect(match("[[:print:]]", "/", .{}));
    try testing.expect(!match("[[:print:]]", "/", path));
    try testing.expect(match("[[:punct:]]", "!", .{}));
    try testing.expect(match("[[:punct:]]", "/", .{}));
    try testing.expect(!match("[[:punct:]]", "/", path));
    try testing.expect(!match("[[:punct:]]", "a", .{}));
    try testing.expect(match("[[:space:]]", " ", .{}));
    try testing.expect(match("[[:space:]]", "\t", .{}));
    try testing.expect(match("[[:space:]]", "\n", .{}));
    try testing.expect(match("[[:space:]]", "\r", .{}));
    try testing.expect(!match("[[:space:]]", "\x0b", .{}));
    try testing.expect(!match("[[:space:]]", "\x0c", .{}));
    try testing.expect(match("[[:upper:]]", "Q", .{}));
    try testing.expect(!match("[[:upper:]]", "q", .{}));
    try testing.expect(match("[[:xdigit:]]", "F", .{}));
    try testing.expect(!match("[[:xdigit:]]", "g", .{}));

    try testing.expect(match("[[:alpha:]-z]", "-", .{}));
    try testing.expect(!match("[[:alpha:]-z]", "5", .{}));
    try testing.expect(match("[[:alpha:]--0]", ".", .{}));
    try testing.expect(match("[a-[:digit:]]", "a]", .{}));
    try testing.expect(match("[a-[:digit:]]", "d]", .{}));
    try testing.expect(match("[Z-[:digit:]]", "[]", .{}));
    try testing.expect(match("[[.a.]]", "a]", .{}));
    try testing.expect(match("[[=a=]]", "a]", .{}));
    try testing.expect(match("[[:a-z]", "[", .{}));
    try testing.expect(match("[[:a-z]", ":", .{}));
    try testing.expect(match("[[:a-z]", "m", .{}));
    try testing.expect(match("[[:]", ":", .{}));
    try testing.expect(match("[[:a-z]:]]", "a:]]", .{}));
    try testing.expect(match("[[:a]b[:alpha:]]", "aba]", .{}));
    try testing.expect(!match("[[:a-:]", "a", .{}));

    for ([_][]const u8{
        "[",            "[]",             "[!",           "[^",          "[!]",        "[^]",
        "[a\\",         "[a-\\",          "[a-z",         "[[:ascii:]]", "[[:word:]]", "[[:ALPHA:]]",
        "[[:bogus:]]",  "[[::]]",         "[a[:bogus:]]", "[[:digit:]",  "[[:",        "*[a",
        "*[[:bogus:]]", "a[[:alpha\\:]]",
    }) |bad| {
        try testing.expect(!match(bad, "a", .{}));
    }

    try testing.expect(match("[\xc0-\xc5]", "\xc3", .{}));
    try testing.expect(!match("[\xc0-\xc5]", "\xe3", .{}));
    try testing.expect(match("[\x7f-\x81]", "\x80", .{}));
}

test "wildmatch casefold semantics and NUL truncation" {
    const testing = std.testing;
    const cf: Flags = .{ .casefold = true };
    const both: Flags = .{ .pathname = true, .casefold = true };

    try testing.expect(match("A", "a", cf));
    try testing.expect(match("A*", "ab", cf));
    try testing.expect(match("*A", "xa", cf));
    try testing.expect(match("\\a", "A", cf));
    try testing.expect(match("[a]", "A", cf));
    try testing.expect(match("*.[oa]", "foo.O", both));

    // Escaped uppercase and standalone uppercase in brackets match git 2.56.1.
    try testing.expect(!match("\\A", "a", cf));
    try testing.expect(!match("\\A", "A", cf));
    try testing.expect(!match("A\\B", "ab", cf));
    try testing.expect(!match("*\\A", "xA", cf));
    try testing.expect(!match("[A]", "a", cf));
    try testing.expect(!match("[A]", "A", cf));
    try testing.expect(!match("*.[OA]", "foo.o", both));
    try testing.expect(!match("*.[OA]", "foo.O", both));
    try testing.expect(!match("[Z-A]", "z", cf));
    try testing.expect(match("[!A]", "a", cf));
    try testing.expect(match("[!A]", "A", cf));
    try testing.expect(match("[!\\A]", "a", cf));

    try testing.expect(match("[A-A]", "a", cf));
    try testing.expect(match("[A-A]", "A", cf));
    try testing.expect(match("[\\A-\\A]", "a", cf));
    try testing.expect(match("*.[A-B]", "x.a", both));
    try testing.expect(match("[Z-a]", "A", cf));
    try testing.expect(match("[Z-a]", "z", cf));
    try testing.expect(match("[Z-a]", "[", cf));
    try testing.expect(!match("[Z-a]", "m", cf));
    try testing.expect(match("[a-C]", "a", cf));
    try testing.expect(match("[a-C]", "A", cf));
    try testing.expect(!match("[a-C]", "b", cf));
    try testing.expect(match("[z-a]", "Z", cf));

    try testing.expect(match("[[:upper:]]", "a", cf));
    try testing.expect(match("[[:upper:]]", "A", cf));
    try testing.expect(match("[[:lower:]]", "a", cf));
    try testing.expect(match("[[:lower:]]", "A", cf));
    try testing.expect(!match("\xc3\x89", "\xc3\xa9", cf));

    try testing.expect(match("abc\x00xyz", "abc\x00uvw", .{}));
    try testing.expect(!match("a[b\x00]", "ab", .{}));
    try testing.expect(!match("a\\\x00b", "a", .{}));
}

test "wildmatch stays bounded on pathological inputs and enforces step cap" {
    const testing = std.testing;
    var pat_buf: [1024]u8 = undefined;
    var txt_buf: [2048]u8 = undefined;

    pat_buf[0] = '*';
    @memset(pat_buf[1..513], 'a');
    pat_buf[513] = 'b';
    @memset(&txt_buf, 'a');
    txt_buf[txt_buf.len - 1] = 'b';
    // Exceeds max_match_steps due to quadratic mismatch length; fails open.
    try testing.expect(!match(pat_buf[0..514], &txt_buf, .{}));

    var bracket_buf: [1024]u8 = undefined;
    bracket_buf[0] = '*';
    bracket_buf[1] = '[';
    @memset(bracket_buf[2..1022], 'a');
    bracket_buf[1022] = ']';
    bracket_buf[1023] = 'b';
    try testing.expect(!match(&bracket_buf, txt_buf[0..256], .{ .pathname = true }));

    // Many alternating wildcards must not trigger exponential blowup.
    var stars_buf: [201]u8 = undefined;
    for (0..100) |idx| {
        stars_buf[idx * 2] = '*';
        stars_buf[idx * 2 + 1] = 'a';
    }
    stars_buf[200] = 'b';
    try testing.expect(!match(&stars_buf, txt_buf[0..150], .{ .pathname = true }));

    // Arbitrary random long byte slices never crash or hang.
    var prng = std.Random.DefaultPrng.init(0x5eed_1227_cafe_0003);
    const rng = prng.random();
    var rand_pat: [512]u8 = undefined;
    var rand_txt: [512]u8 = undefined;
    for (0..200) |_| {
        rng.bytes(&rand_pat);
        rng.bytes(&rand_txt);
        _ = match(&rand_pat, &rand_txt, .{ .pathname = rng.boolean(), .casefold = rng.boolean() });
    }
}

fn oracleMatch(pat: []const u8, txt: []const u8, flags: Flags) bool {
    const Tok = union(enum) {
        lit: u8,
        esc: u8,
        any_one,
        seg_star,
        any_star,
        any_dirs,
        bracket: usize,
    };
    var toks: [32]Tok = undefined;
    var ntok: usize = 0;
    var p: usize = 0;
    while (p < pat.len) {
        if (pat[p] == '*') {
            const start = p;
            while (p < pat.len and pat[p] == '*') p += 1;
            if (!flags.pathname) {
                toks[ntok] = .any_star;
            } else if (p - start >= 2 and (start == 0 or pat[start - 1] == '/')) {
                if (p == pat.len) {
                    toks[ntok] = .any_star;
                } else if (pat[p] == '/') {
                    toks[ntok] = .any_dirs;
                    p += 1;
                } else if (p + 1 < pat.len and pat[p] == '\\' and pat[p + 1] == '/') {
                    toks[ntok] = .any_star;
                } else {
                    toks[ntok] = .seg_star;
                }
            } else {
                toks[ntok] = .seg_star;
            }
            ntok += 1;
        } else if (pat[p] == '\\') {
            if (p + 1 >= pat.len) return false;
            toks[ntok] = .{ .esc = pat[p + 1] };
            ntok += 1;
            p += 2;
        } else if (pat[p] == '?') {
            toks[ntok] = .any_one;
            ntok += 1;
            p += 1;
        } else if (pat[p] == '[') {
            var b: usize = 1024;
            const probe = matchBracket(pat, p + 1, 'a', flags.casefold, &b);
            if (probe.outcome == .invalid) return false;
            toks[ntok] = .{ .bracket = p + 1 };
            ntok += 1;
            p = probe.next_p;
        } else {
            toks[ntok] = .{ .lit = pat[p] };
            ntok += 1;
            p += 1;
        }
    }

    var prev: [24]bool = @splat(false);
    var curr: [24]bool = @splat(false);
    prev[0] = true;
    for (toks[0..ntok]) |tok| {
        curr = @splat(false);
        for (0..txt.len + 1) |t| {
            if (!prev[t]) continue;
            switch (tok) {
                .any_star => {
                    for (t..txt.len + 1) |u| curr[u] = true;
                },
                .seg_star => {
                    for (t..txt.len + 1) |u| {
                        curr[u] = true;
                        if (u < txt.len and txt[u] == '/') break;
                    }
                },
                .any_dirs => {
                    curr[t] = true;
                    for (t..txt.len) |u| {
                        if (txt[u] == '/') curr[u + 1] = true;
                    }
                },
                .any_one => {
                    if (t < txt.len and !(flags.pathname and txt[t] == '/')) curr[t + 1] = true;
                },
                .lit => |c| {
                    if (t < txt.len and foldByte(txt[t], flags.casefold) == foldByte(c, flags.casefold)) curr[t + 1] = true;
                },
                .esc => |c| {
                    if (t < txt.len and foldByte(txt[t], flags.casefold) == c) curr[t + 1] = true;
                },
                .bracket => |start| {
                    if (t < txt.len and !(flags.pathname and txt[t] == '/')) {
                        var b: usize = 1024;
                        if (matchBracket(pat, start, txt[t], flags.casefold, &b).outcome == .matched) curr[t + 1] = true;
                    }
                },
            }
        }
        prev = curr;
    }
    return prev[txt.len];
}

test "wildmatch agrees with DP oracle across fixed-seed random inputs" {
    const pieces = [_][]const u8{
        "a",    "b",     "A",           "B",   "/",   "*",    "**",  "***", "**/",
        "?",    "\\/",   "\\a",         "\\A", "\\*", "\\\\", "[a]", "[A]", "[a/b]",
        "[!a]", "[Z-a]", "[[:upper:]]", "[",
    };
    const chars = "abAB/*\\";
    var prng = std.Random.DefaultPrng.init(0x5eed_1227_cafe_0001);
    const rng = prng.random();

    var pat_buf: [64]u8 = undefined;
    var txt_buf: [20]u8 = undefined;
    for (0..6000) |_| {
        const count = rng.uintLessThan(usize, 8);
        var plen: usize = 0;
        for (0..count) |_| {
            const piece = pieces[rng.uintLessThan(usize, pieces.len)];
            if (plen + piece.len > 30) break;
            @memcpy(pat_buf[plen..][0..piece.len], piece);
            plen += piece.len;
        }
        const tlen = rng.uintLessThan(usize, 14);
        for (0..tlen) |idx| txt_buf[idx] = chars[rng.uintLessThan(usize, chars.len)];

        const flags: Flags = .{
            .pathname = rng.boolean(),
            .casefold = rng.boolean(),
        };
        const pat = pat_buf[0..plen];
        const txt = txt_buf[0..tlen];
        try std.testing.expectEqual(oracleMatch(pat, txt, flags), match(pat, txt, flags));
    }
}

test "wildmatch lazy NUL truncation and matchBounded step budget" {
    const testing = std.testing;
    const path: Flags = .{ .pathname = true };

    try testing.expect(match("a/**/", "a/\x00b", path));
    try testing.expect(!match("a/**/", "a/b\x00/", path));
    try testing.expect(match("a/**/", "a/b/\x00c", path));
    try testing.expect(match("**/", "x/\x00", path));
    try testing.expect(!match("**/", "x\x00/", path));
    try testing.expect(!match("a[\x00]", "ab", .{}));
    try testing.expect(!match("a[b-\x00]", "ab", .{}));
    try testing.expect(!match("a[[:alpha\x00:]]", "ab", .{}));
    try testing.expect(match("a\x00*", "a", .{}));
    try testing.expect(!match("a\x00*", "ab", .{}));
    try testing.expect(match("a*", "a\x00/b", path));
    try testing.expect(!match("a*", "a/\x00b", path));
    try testing.expect(!match("a\\\x00/", "a/", path));
    try testing.expect(match("a/**\x00/b", "a/x/y/z", path));
    try testing.expect(!match("a/**\\\x00/", "a/x/y", path));

    var zero: usize = 0;
    try testing.expect(!matchBounded("", "", .{}, &zero));
    try testing.expectEqual(@as(usize, 0), zero);

    const huge = try testing.allocator.alloc(u8, 256 * 1024);
    defer testing.allocator.free(huge);
    @memset(huge, 'a');
    var tiny: usize = 16;
    try testing.expect(!matchBounded("a*", huge, path, &tiny));
    try testing.expectEqual(@as(usize, 0), tiny);

    var tiny_dirs: usize = 16;
    try testing.expect(!matchBounded("**/", huge, path, &tiny_dirs));
    try testing.expectEqual(@as(usize, 0), tiny_dirs);

    // Trailing double-star succeeds in O(1) without scanning a huge text tail.
    var small_glob: usize = 8;
    try testing.expect(matchBounded("**", huge, path, &small_glob));
    try testing.expect(small_glob > 0);
}

const wildmatch_match_buffer_bytes: usize = 4096;

fn fuzzWildmatchMatch(_: void, smith: *std.testing.Smith) anyerror!void {
    var pat_buf: [wildmatch_match_buffer_bytes]u8 = undefined;
    const pat = pat_buf[0..smith.slice(&pat_buf)];
    var txt_buf: [wildmatch_match_buffer_bytes]u8 = undefined;
    const txt = txt_buf[0..smith.slice(&txt_buf)];
    const flags: Flags = .{
        .pathname = smith.value(bool),
        .casefold = smith.value(bool),
    };
    _ = match(pat, txt, flags);
}

test "wildmatch_match returns without crashing or hanging on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzWildmatchMatch, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "*",
            "**",
            "**/",
            "/**/",
            "a/**/b",
            "a/***/b",
            "a/**\\/b",
            "a\\/**/b",
            "v**/z",
            "*.[oa]",
            "*.[OA]",
            "[!a-z]",
            "[^]a]",
            "[Z-a]",
            "[[:alpha:]-z]",
            "[[:space:]]",
            "[[:bogus:]]",
            "[[:a-z]:]]",
            "[[:a]b[:alpha:]]",
            "[a\\",
            "a\\",
            "a\x00*",
            "a[[:alpha\x00:]]",
            "/Users/example/work/**",
        }) ++ @import("fuzz_corpus").wildmatch_match.*),
    });
}

test "every saved input of the wildmatch_match fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").wildmatch_match, wildmatch_match_buffer_bytes);
}
