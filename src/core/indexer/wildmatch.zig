//! Byte-wise glob matching for repository ignore rules and conditional config
//! patterns. Matching is pure, iterative, allocation-free, and thread-safe,
//! with bounded per-call step and bracket-scan budgets so adversarial inputs
//! terminate cleanly.

const std = @import("std");

/// Options controlling path-separator and ASCII case-folding behavior.
pub const Flags = struct {
    pathname: bool = false,
    casefold: bool = false,
};

/// Package-internal 3-way match result distinguishing non-match (including
/// malformed syntax) from per-call budget exhaustion.
pub const Outcome = enum {
    unmatched,
    matched,
    exhausted,
};

/// Independent upper bound on matching loop steps and scanned bytes per call
/// outside bracket parsing before returning `.exhausted`.
const max_match_steps: usize = 20_000;

/// Independent upper bound on bracket-parse bytes scanned per call (clamped
/// below to `max_match_steps` based on `pattern.len`).
const max_bracket_scan_bytes: usize = 1 << 20;

/// Bitmask for ASCII uppercase letters `'A'..'Z'` (bytes 65..90) inside word 1
/// (bytes 64..127) of a 256-bit bracket bitmap.
const ascii_upper_mask: u64 = 0x07ff_fffe;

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

const BracketEntry = struct {
    start: usize,
    next_p: usize,
    bits: [4]u64,
};

const BracketCache = struct {
    entries: [4]BracketEntry = undefined,
    count: u8 = 0,
    next_evict: u2 = 0,
};

const ParseBracketResult = union(enum) {
    ok: BracketEntry,
    invalid,
    exhausted,
};

const BracketByte = union(enum) {
    byte: u8,
    invalid,
    exhausted,
};

const ScanOutcome = union(enum) {
    found: usize,
    end,
    exhausted,
};

/// Returns `true` if `text` fully matches `pattern` under `flags`.
/// Both slices stop at their first NUL byte (`0x00`), checked lazily.
/// Malformed patterns and inputs exceeding the per-call budget return `false`.
pub fn match(pattern: []const u8, text: []const u8, flags: Flags) bool {
    return matchChecked(pattern, text, flags) == .matched;
}

/// Package-internal variant of `match` that reports `.exhausted` separately
/// from `.unmatched`. Every call receives independent step and bracket-scan
/// budgets; malformed syntax encountered within budget yields `.unmatched`,
/// while exhausting either budget yields `.exhausted`.
pub fn matchChecked(pattern: []const u8, text: []const u8, flags: Flags) Outcome {
    var p: usize = 0;
    var t: usize = 0;
    var step_budget: usize = max_match_steps;
    var scan_budget: usize = std.math.clamp(pattern.len, max_match_steps, max_bracket_scan_bytes);
    var brackets: BracketCache = .{};
    var glob: ?GlobMark = null;
    var seg: ?SegMark = null;

    while (true) {
        if (!takeStep(&step_budget)) return .exhausted;

        if (atEnd(pattern, p)) {
            if (atEnd(text, t)) return .matched;
        } else switch (pattern[p]) {
            '*' => {
                const star_start = p;
                var star_end = p + 1;
                while (!atEnd(pattern, star_end) and pattern[star_end] == '*') {
                    if (!takeStep(&step_budget)) return .exhausted;
                    star_end += 1;
                }
                if (!flags.pathname) {
                    if (atEnd(pattern, star_end)) return .matched;
                    glob = .{ .p = star_end, .t = t, .kind = .any_star };
                    seg = null;
                    p = star_end;
                    continue;
                }
                const run_len = star_end - star_start;
                const at_seg_start = star_start == 0 or pattern[star_start - 1] == '/';
                if (run_len >= 2 and at_seg_start) {
                    if (atEnd(pattern, star_end)) return .matched;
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
                    switch (scanTo(text, t, '/', &step_budget)) {
                        .found => seg = null,
                        .end => return .matched,
                        .exhausted => return .exhausted,
                    }
                } else {
                    seg = .{ .p = star_end, .t = t };
                    p = star_end;
                    continue;
                }
            },
            '\\' => {
                if (atEnd(pattern, p + 1)) return .unmatched;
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
                    const start = p + 1;
                    const entry: *const BracketEntry = blk: {
                        for (brackets.entries[0..brackets.count]) |*cached| {
                            if (cached.start == start) break :blk cached;
                        }
                        const parsed = switch (parseBracket(pattern, start, flags.casefold, &scan_budget)) {
                            .ok => |b| b,
                            .invalid => return .unmatched,
                            .exhausted => return .exhausted,
                        };
                        const slot: usize = if (brackets.count < 4) s: {
                            const idx = brackets.count;
                            brackets.count += 1;
                            break :s idx;
                        } else s: {
                            const idx = brackets.next_evict;
                            brackets.next_evict +%= 1;
                            break :s idx;
                        };
                        brackets.entries[slot] = parsed;
                        break :blk &brackets.entries[slot];
                    };
                    const c = text[t];
                    if ((entry.bits[c >> 6] >> @truncate(c)) & 1 != 0) {
                        p = entry.next_p;
                        t += 1;
                        continue;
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
                    if (atEnd(text, g.t)) return .unmatched;
                    g.t += 1;
                },
                .any_dirs => switch (scanTo(text, g.t, '/', &step_budget)) {
                    .found => |slash| g.t = slash + 1,
                    .end => return .unmatched,
                    .exhausted => return .exhausted,
                },
            }
            p = g.p;
            t = g.t;
            continue;
        }
        return .unmatched;
    }
}

noinline fn parseBracket(pat: []const u8, start: usize, casefold: bool, scan_budget: *usize) ParseBracketResult {
    var i = start;
    if (atEnd(pat, i)) return .invalid;

    var negated = false;
    if (pat[i] == '!' or pat[i] == '^') {
        if (!takeStep(scan_budget)) return .exhausted;
        negated = true;
        i += 1;
        if (atEnd(pat, i)) return .invalid;
    }

    const content_start = i;
    var bits: [4]u64 = .{ 0, 0, 0, 0 };
    var cached_rbracket: usize = 0;

    while (true) {
        if (atEnd(pat, i)) return .invalid;
        if (!chargeBracketByte(i, cached_rbracket, scan_budget)) return .exhausted;
        if (i > content_start and pat[i] == ']') {
            if (negated) {
                for (&bits) |*w| w.* = ~w.*;
            }
            return .{ .ok = .{ .start = start, .next_p = i + 1, .bits = bits } };
        }

        if (pat[i] == '[' and !atEnd(pat, i + 1) and pat[i + 1] == ':') {
            const name_start = i + 2;
            if (cached_rbracket < name_start) {
                if (!chargeBracketByte(i + 1, cached_rbracket, scan_budget)) return .exhausted;
                switch (scanTo(pat, name_start, ']', scan_budget)) {
                    .found => |idx| cached_rbracket = idx,
                    .end => return .invalid,
                    .exhausted => return .exhausted,
                }
            }
            if (cached_rbracket > name_start and pat[cached_rbracket - 1] == ':') {
                const name = pat[name_start .. cached_rbracket - 1];
                const mask = posixMask(name, casefold) orelse return .invalid;
                bits[0] |= mask[0];
                bits[1] |= mask[1];
                i = cached_rbracket + 1;
                continue;
            }
        }

        const lo = switch (readBracketByte(pat, &i, cached_rbracket, scan_budget)) {
            .byte => |b| b,
            .invalid => return .invalid,
            .exhausted => return .exhausted,
        };
        // Single bracket elements stay unfolded to match git 2.56.1.
        if (!casefold) {
            setBit(&bits, lo);
        } else if (lo >= 'a' and lo <= 'z') {
            setBit(&bits, lo);
            setBit(&bits, lo ^ 0x20);
        } else if (lo < 'A' or lo > 'Z') {
            setBit(&bits, lo);
        }

        if (!atEnd(pat, i) and pat[i] == '-' and !atEnd(pat, i + 1) and pat[i + 1] != ']') {
            if (!chargeBracketByte(i, cached_rbracket, scan_budget)) return .exhausted;
            i += 1;
            if (!chargeBracketByte(i, cached_rbracket, scan_budget)) return .exhausted;
            const hi = switch (readBracketByte(pat, &i, cached_rbracket, scan_budget)) {
                .byte => |b| b,
                .invalid => return .invalid,
                .exhausted => return .exhausted,
            };
            if (lo <= hi) {
                setBitRange(&bits, lo, hi, casefold);
            }
        }
    }
}

fn readBracketByte(pat: []const u8, i: *usize, cached_rbracket: usize, scan_budget: *usize) BracketByte {
    if (pat[i.*] == '\\') {
        if (atEnd(pat, i.* + 1)) return .invalid;
        if (!chargeBracketByte(i.* + 1, cached_rbracket, scan_budget)) return .exhausted;
        const b = pat[i.* + 1];
        i.* += 2;
        return .{ .byte = b };
    }
    const b = pat[i.*];
    i.* += 1;
    return .{ .byte = b };
}

fn chargeBracketByte(idx: usize, cached_rbracket: usize, scan_budget: *usize) bool {
    if (idx <= cached_rbracket) return true;
    return takeStep(scan_budget);
}

fn setBit(bits: *[4]u64, b: u8) void {
    bits[b >> 6] |= @as(u64, 1) << @truncate(b);
}

fn setBitRange(bits: *[4]u64, lo: u8, hi: u8, casefold: bool) void {
    const w_lo: usize = lo >> 6;
    const w_hi: usize = hi >> 6;
    const lo_mask: u64 = ~@as(u64, 0) << @truncate(lo);
    const hi_mask: u64 = ~@as(u64, 0) >> @truncate(~hi);
    if (w_lo == w_hi) {
        bits[w_lo] |= lo_mask & hi_mask;
    } else {
        bits[w_lo] |= lo_mask;
        for (bits[w_lo + 1 .. w_hi]) |*w| w.* = ~@as(u64, 0);
        bits[w_hi] |= hi_mask;
    }
    if (casefold) {
        const folded = (bits[1] & ascii_upper_mask) | ((bits[1] >> 32) & ascii_upper_mask);
        bits[1] |= folded | (folded << 32);
    }
}

/// Returns the ASCII 128-bit mask (word 0 = 0..63, word 1 = 64..127) for the
/// 12 supported character classes, or `null` when `name` is unrecognized.
fn posixMask(name: []const u8, casefold: bool) ?[2]u64 {
    if (name.len < 5 or name.len > 6) return null;
    const upper: [2]u64 = .{ 0, ascii_upper_mask };
    const lower: [2]u64 = .{ 0, ascii_upper_mask << 32 };
    const alpha: [2]u64 = .{ 0, upper[1] | lower[1] };
    const digit: [2]u64 = .{ @as(u64, 0x03ff) << 48, 0 };
    const alnum: [2]u64 = .{ digit[0], alpha[1] };
    const xdigit: [2]u64 = .{ digit[0], (@as(u64, 0x7e) << 32) | 0x7e };
    const blank: [2]u64 = .{ (@as(u64, 1) << 9) | (@as(u64, 1) << 32), 0 };
    const space: [2]u64 = .{ blank[0] | (@as(u64, 1) << 10) | (@as(u64, 1) << 13), 0 };
    const cntrl: [2]u64 = .{ 0x0000_0000_ffff_ffff, @as(u64, 1) << 63 };
    const print: [2]u64 = .{ 0xffff_ffff_0000_0000, 0x7fff_ffff_ffff_ffff };
    const graph: [2]u64 = .{ print[0] & ~(@as(u64, 1) << 32), print[1] };
    const punct: [2]u64 = .{ graph[0] & ~alnum[0], graph[1] & ~alnum[1] };

    if (std.mem.eql(u8, name, "alnum")) return alnum;
    if (std.mem.eql(u8, name, "alpha")) return alpha;
    if (std.mem.eql(u8, name, "blank")) return blank;
    if (std.mem.eql(u8, name, "cntrl")) return cntrl;
    if (std.mem.eql(u8, name, "digit")) return digit;
    if (std.mem.eql(u8, name, "graph")) return graph;
    if (std.mem.eql(u8, name, "lower")) return if (casefold) alpha else lower;
    if (std.mem.eql(u8, name, "print")) return print;
    if (std.mem.eql(u8, name, "punct")) return punct;
    if (std.mem.eql(u8, name, "space")) return space;
    if (std.mem.eql(u8, name, "upper")) return if (casefold) alpha else upper;
    if (std.mem.eql(u8, name, "xdigit")) return xdigit;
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
    // Exceeds max_match_steps due to quadratic mismatch length; fails open in `match`.
    try testing.expectEqual(Outcome.exhausted, matchChecked(pat_buf[0..514], &txt_buf, .{}));
    try testing.expect(!match(pat_buf[0..514], &txt_buf, .{}));

    var bracket_buf: [1024]u8 = undefined;
    bracket_buf[0] = '*';
    bracket_buf[1] = '[';
    @memset(bracket_buf[2..1022], 'a');
    bracket_buf[1022] = ']';
    bracket_buf[1023] = 'b';
    try testing.expectEqual(Outcome.unmatched, matchChecked(&bracket_buf, txt_buf[0..256], .{ .pathname = true }));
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
        bracket: BracketEntry,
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
            const entry = switch (parseBracket(pat, p + 1, flags.casefold, &b)) {
                .ok => |e| e,
                .invalid, .exhausted => return false,
            };
            toks[ntok] = .{ .bracket = entry };
            ntok += 1;
            p = entry.next_p;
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
                .bracket => |entry| {
                    if (t < txt.len and !(flags.pathname and txt[t] == '/')) {
                        const c = txt[t];
                        if ((entry.bits[c >> 6] >> @truncate(c)) & 1 != 0) curr[t + 1] = true;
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

test "wildmatch lazy NUL truncation, scanTo, and Outcome.exhausted" {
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

    var b_found: usize = 5;
    try testing.expectEqual(ScanOutcome{ .found = 2 }, scanTo("ab/c", 0, '/', &b_found));
    try testing.expectEqual(@as(usize, 2), b_found);

    var b_end: usize = 5;
    try testing.expectEqual(ScanOutcome.end, scanTo("ab\x00/", 0, '/', &b_end));
    try testing.expectEqual(@as(usize, 3), b_end);

    var b_exhaust: usize = 2;
    try testing.expectEqual(ScanOutcome.exhausted, scanTo("ab/c", 0, '/', &b_exhaust));
    try testing.expectEqual(@as(usize, 0), b_exhaust);

    const huge = try testing.allocator.alloc(u8, max_match_steps + 1024);
    defer testing.allocator.free(huge);
    @memset(huge, 'a');
    try testing.expectEqual(Outcome.exhausted, matchChecked("a*", huge, path));
    try testing.expect(!match("a*", huge, path));
    try testing.expectEqual(Outcome.exhausted, matchChecked("**/", huge, path));
    try testing.expect(!match("**/", huge, path));
    // Trailing double-star succeeds in O(1) without scanning a huge text tail.
    try testing.expectEqual(Outcome.matched, matchChecked("**", huge, path));

    const many_stars = try testing.allocator.alloc(u8, max_match_steps + 10);
    defer testing.allocator.free(many_stars);
    @memset(many_stars[0 .. many_stars.len - 1], '*');
    many_stars[many_stars.len - 1] = 'z';
    try testing.expectEqual(Outcome.exhausted, matchChecked(many_stars, "a", .{}));
    try testing.expect(!match(many_stars, "a", .{}));
}

test "wildmatch posixMask matches ASCII predicates for all bytes" {
    const testing = std.testing;
    const names = [_][]const u8{
        "alnum", "alpha", "blank", "cntrl", "digit", "graph",
        "lower", "print", "punct", "space", "upper", "xdigit",
    };
    for ([_]bool{ false, true }) |cf| {
        for (names) |name| {
            const mask = posixMask(name, cf) orelse return error.TestUnexpectedResult;
            for (0..256) |raw| {
                const c: u8 = @intCast(raw);
                const got = if (c < 128) (mask[c >> 6] >> @truncate(c)) & 1 != 0 else false;
                const want = if (std.mem.eql(u8, name, "alnum"))
                    std.ascii.isAlphanumeric(c)
                else if (std.mem.eql(u8, name, "alpha"))
                    std.ascii.isAlphabetic(c)
                else if (std.mem.eql(u8, name, "blank"))
                    c == ' ' or c == '\t'
                else if (std.mem.eql(u8, name, "cntrl"))
                    std.ascii.isControl(c)
                else if (std.mem.eql(u8, name, "digit"))
                    std.ascii.isDigit(c)
                else if (std.mem.eql(u8, name, "graph"))
                    std.ascii.isGraphical(c)
                else if (std.mem.eql(u8, name, "lower"))
                    if (cf) std.ascii.isAlphabetic(c) else std.ascii.isLower(c)
                else if (std.mem.eql(u8, name, "print"))
                    std.ascii.isPrint(c)
                else if (std.mem.eql(u8, name, "punct"))
                    std.ascii.isPunctuation(c)
                else if (std.mem.eql(u8, name, "space"))
                    c == ' ' or c == '\t' or c == '\n' or c == '\r'
                else if (std.mem.eql(u8, name, "upper"))
                    if (cf) std.ascii.isAlphabetic(c) else std.ascii.isUpper(c)
                else
                    std.ascii.isHex(c);
                try testing.expectEqual(want, got);
            }
        }
        try testing.expectEqual(@as(?[2]u64, null), posixMask("", cf));
        try testing.expectEqual(@as(?[2]u64, null), posixMask("ascii", cf));
        try testing.expectEqual(@as(?[2]u64, null), posixMask("word", cf));
        try testing.expectEqual(@as(?[2]u64, null), posixMask("ALPHA", cf));
    }
    const space_mask = posixMask("space", false).?;
    try testing.expectEqual(@as(u64, 0), (space_mask[0] >> 0x0b) & 1);
    try testing.expectEqual(@as(u64, 0), (space_mask[0] >> 0x0c) & 1);
}

test "wildmatch setBitRange and bracket casefold match scalar oracle" {
    const testing = std.testing;
    for ([_]bool{ false, true }) |cf| {
        for (0..256) |lo_u| {
            var expected: [4]u64 = .{ 0, 0, 0, 0 };
            for (lo_u..256) |hi_u| {
                const hi: u8 = @intCast(hi_u);
                expected[hi >> 6] |= @as(u64, 1) << @truncate(hi);
                if (cf and std.ascii.isAlphabetic(hi)) {
                    const flipped = hi ^ 0x20;
                    expected[flipped >> 6] |= @as(u64, 1) << @truncate(flipped);
                }
                var got: [4]u64 = .{ 0, 0, 0, 0 };
                setBitRange(&got, @intCast(lo_u), hi, cf);
                try testing.expectEqual(expected, got);
            }
        }
    }

    const cf: Flags = .{ .casefold = true };
    try testing.expectEqual(Outcome.unmatched, matchChecked("[A]", "a", cf));
    try testing.expectEqual(Outcome.matched, matchChecked("[a]", "A", cf));
    try testing.expectEqual(Outcome.matched, matchChecked("[A-A]", "a", cf));
    try testing.expectEqual(Outcome.matched, matchChecked("[Z-a]", "A", cf));
    try testing.expectEqual(Outcome.matched, matchChecked("[Z-a]", "z", cf));
    try testing.expectEqual(Outcome.unmatched, matchChecked("[Z-A]", "z", cf));
    try testing.expectEqual(Outcome.unmatched, matchChecked("[Z-A]", "A", cf));
    try testing.expectEqual(Outcome.matched, matchChecked("[a-C]", "A", cf));
    try testing.expectEqual(Outcome.unmatched, matchChecked("[a-C]", "b", cf));
    try testing.expectEqual(Outcome.matched, matchChecked("[a-A]", "A", cf));
    try testing.expectEqual(Outcome.unmatched, matchChecked("[a-A]", "b", cf));

    const bounds = [_]u8{ 0, 63, 64, 127, 128, 191, 192, 255 };
    for (bounds) |b| {
        var bits: [4]u64 = .{ 0, 0, 0, 0 };
        setBitRange(&bits, b, b, false);
        try testing.expect((bits[b >> 6] >> @truncate(b)) & 1 != 0);
        try testing.expectEqual(@as(u32, 1), @popCount(bits[0]) + @popCount(bits[1]) + @popCount(bits[2]) + @popCount(bits[3]));
    }
}

test "wildmatch BracketCache handles huge brackets, single-charging fallback, and thrash" {
    const testing = std.testing;
    const alloc = testing.allocator;

    // 70 KB bracket cached once across 200 `*` backtracks.
    const huge_pat = try alloc.alloc(u8, 70_004);
    defer alloc.free(huge_pat);
    huge_pat[0] = '*';
    huge_pat[1] = '[';
    @memset(huge_pat[2..70_002], 'a');
    huge_pat[70_002] = ']';
    huge_pat[70_003] = 'b';
    var txt: [201]u8 = undefined;
    @memset(txt[0..200], 'a');
    txt[200] = 'b';
    try testing.expectEqual(Outcome.matched, matchChecked(huge_pat, &txt, .{ .pathname = true }));

    // Non-POSIX `[:` fallback (~520 KB) charges each byte at most once.
    const fb_len = 520_000;
    const fb_pat = try alloc.alloc(u8, fb_len + 4);
    defer alloc.free(fb_pat);
    @memcpy(fb_pat[0..3], "[[:");
    @memset(fb_pat[3 .. fb_len + 3], 'a');
    fb_pat[fb_len + 3] = ']';
    try testing.expectEqual(Outcome.matched, matchChecked(fb_pat, "a", .{}));
    try testing.expectEqual(Outcome.unmatched, matchChecked(fb_pat, "z", .{}));

    // Repeated non-POSIX `[:a` prefixes (~520 KB) stay within clamped scan_budget.
    const reps = 173_333;
    const rep_pat = try alloc.alloc(u8, reps * 3 + 2);
    defer alloc.free(rep_pat);
    rep_pat[0] = '[';
    for (0..reps) |idx| @memcpy(rep_pat[1 + idx * 3 ..][0..3], "[:a");
    rep_pat[reps * 3 + 1] = ']';
    try testing.expectEqual(Outcome.matched, matchChecked(rep_pat, "[", .{}));
    try testing.expectEqual(Outcome.unmatched, matchChecked(rep_pat, "z", .{}));

    // 5 distinct 5 KB brackets thrash the 4-slot FIFO cache and exhaust scan_budget.
    var thrash: std.ArrayList(u8) = .empty;
    defer thrash.deinit(alloc);
    try thrash.append(alloc, '*');
    for (0..5) |_| {
        try thrash.append(alloc, '[');
        try thrash.appendNTimes(alloc, 'a', 5000);
        try thrash.append(alloc, ']');
    }
    try thrash.append(alloc, 'z');
    try testing.expectEqual(Outcome.exhausted, matchChecked(thrash.items, "aaaaaaaaaa", .{}));
    try testing.expect(!match(thrash.items, "aaaaaaaaaa", .{}));

    // Malformed syntax within budget is `.unmatched`, never `.exhausted`.
    try testing.expectEqual(Outcome.unmatched, matchChecked("[a[:bogus:]]", "a", .{}));
    try testing.expectEqual(Outcome.unmatched, matchChecked("[a\\", "a", .{}));

    // Unclosed bracket exceeding max_bracket_scan_bytes returns `.exhausted`.
    const over = try alloc.alloc(u8, max_bracket_scan_bytes + 8);
    defer alloc.free(over);
    over[0] = '[';
    @memset(over[1..], 'a');
    try testing.expectEqual(Outcome.exhausted, matchChecked(over, "a", .{}));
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
