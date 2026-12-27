//! Parsed ignore pattern lists matching gitignore syntax and precedence.
//! Lists are immutable after `PatternList.parse`, own their bytes inside the
//! caller-supplied arena, and support concurrent allocation-free evaluation.

const std = @import("std");
const wildmatch = @import("wildmatch.zig");

/// Maximum size in bytes that callers read from a single ignore pattern file.
/// `PatternList.parse` does not enforce this cap on its `contents` slice.
pub const max_pattern_file_bytes: usize = 1024 * 1024;

/// Maximum `wildmatch` steps consumed by `.glob` rules within a single
/// `PatternList` per `decide` or `isPathExcluded` call.
const max_list_glob_steps: usize = 1 << 16;

/// Number of `PatternList` entries given dedicated stack budgets in
/// `isPathExcluded`; indices 0 and 1 (global excludes and `info/exclude`)
/// stay isolated from deeper lists, while indices at or above this cap share
/// an overflow budget.
const max_tracked_lists: usize = 256;

const ListBudgets = struct {
    tracked: [max_tracked_lists]usize,
    overflow: usize,

    fn get(self: *ListBudgets, idx: usize) *usize {
        return if (idx < max_tracked_lists) &self.tracked[idx] else &self.overflow;
    }
};

const Kind = enum(u3) {
    /// Matches any target (e.g. `*` or `**` unanchored; `**` anchored).
    any,
    /// Matches when `target` equals the stored (unescaped) pattern.
    exact,
    /// Matches when `target` starts with `pattern` (and tail has no `/` if anchored).
    prefix,
    /// Matches when `target` ends with `pattern` (and head has no `/` if anchored).
    suffix,
    /// Anchored only: matches when `rel` starts with `pattern` followed by `/`.
    subtree,
    /// Fallback evaluated via `wildmatch.matchBounded`.
    glob,
};

const RuleFlags = packed struct(u8) {
    kind: Kind,
    negated: bool,
    dir_only: bool,
    anchored: bool,
    /// True for a non-glob literal whose raw form escaped an ASCII uppercase
    /// byte (`\A`..`\Z`), which never matches when `fold_case` is `true`.
    reject_if_casefold: bool,
    _pad: u1 = 0,
};

const Rule = struct {
    offset: u32,
    len: u32,
    flags: RuleFlags,
};

const ParsedLine = struct {
    raw: []const u8,
    stored_len: usize,
    unescape: bool,
    flags: RuleFlags,
};

/// Compiled, immutable sequence of ignore rules scoped to a directory `base`.
/// All backing memory belongs to the arena passed to `parse`.
pub const PatternList = struct {
    base: []const u8,
    storage: []const u8,
    rules: []const Rule,

    /// Parses raw gitignore bytes `contents` rooted at `base` (either empty or
    /// ending with `'/'`). Copies `base` and all retained pattern bytes into
    /// `arena`; no reference to `base` or `contents` is retained. The caller
    /// owns `arena` and reclaims all returned memory by freeing or resetting
    /// it (`PatternList` has no `deinit`). On `error.OutOfMemory`, any partial
    /// allocation made during this call is freed before returning. Blank,
    /// comment, and invalid lines are skipped.
    pub fn parse(arena: std.mem.Allocator, base: []const u8, contents: []const u8) std.mem.Allocator.Error!PatternList {
        std.debug.assert(base.len == 0 or base[base.len - 1] == '/');

        const body = if (std.mem.startsWith(u8, contents, "\xEF\xBB\xBF")) contents[3..] else contents;

        var rule_count: usize = 0;
        var byte_count: usize = 0;
        var count_it = std.mem.splitScalar(u8, body, '\n');
        while (count_it.next()) |raw_line| {
            const parsed = parseLine(raw_line) orelse continue;
            rule_count += 1;
            byte_count += parsed.stored_len;
        }

        if (rule_count == 0) {
            return .{ .base = "", .storage = "", .rules = &.{} };
        }
        _ = std.math.cast(u32, byte_count) orelse return error.OutOfMemory;

        const owned_base = if (base.len == 0) "" else try arena.dupe(u8, base);
        errdefer if (owned_base.len > 0) arena.free(owned_base);

        const rules = try arena.alloc(Rule, rule_count);
        errdefer arena.free(rules);

        const storage_buf: []u8 = if (byte_count == 0) &.{} else try arena.alloc(u8, byte_count);

        var rule_idx: usize = 0;
        var byte_idx: usize = 0;
        var fill_it = std.mem.splitScalar(u8, body, '\n');
        while (fill_it.next()) |raw_line| {
            const parsed = parseLine(raw_line) orelse continue;
            const start = byte_idx;
            if (parsed.stored_len > 0) {
                if (parsed.unescape) {
                    var i: usize = 0;
                    while (i < parsed.raw.len) {
                        if (parsed.raw[i] == '\\') {
                            storage_buf[byte_idx] = parsed.raw[i + 1];
                            i += 2;
                        } else {
                            storage_buf[byte_idx] = parsed.raw[i];
                            i += 1;
                        }
                        byte_idx += 1;
                    }
                } else {
                    @memcpy(storage_buf[byte_idx..][0..parsed.stored_len], parsed.raw);
                    byte_idx += parsed.stored_len;
                }
            }
            rules[rule_idx] = .{
                .offset = @intCast(start),
                .len = @intCast(parsed.stored_len),
                .flags = parsed.flags,
            };
            rule_idx += 1;
        }
        std.debug.assert(rule_idx == rule_count);
        std.debug.assert(byte_idx == byte_count);

        return .{
            .base = owned_base,
            .storage = storage_buf,
            .rules = rules,
        };
    }
};

/// Outcome of matching a single path against a slice of `PatternList` values.
pub const Decision = enum {
    none,
    excluded,
    included,
};

/// Evaluates `path` alone (without checking ancestor directories) against
/// `lists`, ordered from lowest to highest precedence. The last matching rule
/// across applicable lists decides. Each list gets an independent `.glob` step
/// budget so one hostile list cannot starve another or skip non-glob rules.
pub fn decide(lists: []const *const PatternList, path: []const u8, is_dir: bool, fold_case: bool) Decision {
    if (lists.len == 0) return .none;
    return decideTrimmed(lists, trimNul(path), is_dir, fold_case, null);
}

/// Returns `true` if `decide` yields `.excluded` for any `'/'`-delimited
/// ancestor prefix of `path` (with `is_dir = true`) or for `path` itself.
/// Each list's `.glob` step budget is shared across ancestor prefixes without
/// sharing across distinct tracked lists.
pub fn isPathExcluded(lists: []const *const PatternList, path: []const u8, is_dir: bool, fold_case: bool) bool {
    if (lists.len == 0) return false;
    const trimmed = trimNul(path);
    const first_slash = std.mem.findScalar(u8, trimmed, '/') orelse {
        return decideTrimmed(lists, trimmed, is_dir, fold_case, null) == .excluded;
    };
    // Fill at runtime to avoid emitting a 2 KiB static constant.
    var budgets: ListBudgets = undefined;
    @memset(&budgets.tracked, max_list_glob_steps);
    budgets.overflow = max_list_glob_steps;
    var pos = first_slash;
    while (std.mem.findScalar(u8, trimmed[pos..], '/')) |rel_slash| {
        const slash = pos + rel_slash;
        pos = slash + 1;
        if (slash == 0 or trimmed[slash - 1] == '/') continue;
        if (decideTrimmed(lists, trimmed[0..slash], true, fold_case, &budgets) == .excluded) return true;
    }
    return decideTrimmed(lists, trimmed, is_dir, fold_case, &budgets) == .excluded;
}

noinline fn decideTrimmed(
    lists: []const *const PatternList,
    path: []const u8,
    is_dir: bool,
    fold_case: bool,
    shared_budgets: ?*ListBudgets,
) Decision {
    const basename = if (std.mem.findScalarLast(u8, path, '/')) |slash| path[slash + 1 ..] else path;

    var list_idx = lists.len;
    while (list_idx > 0) {
        list_idx -= 1;
        const list = lists[list_idx];
        if (list.rules.len == 0) continue;
        if (list.base.len > 0) {
            if (path.len <= list.base.len) continue;
            if (!eqlFold(path[0..list.base.len], list.base, fold_case)) continue;
        }
        const rel = path[list.base.len..];
        var local_budget: usize = max_list_glob_steps;
        const glob_budget = if (shared_budgets) |b| b.get(list_idx) else &local_budget;

        var rule_idx = list.rules.len;
        while (rule_idx > 0) {
            rule_idx -= 1;
            const rule = list.rules[rule_idx];
            if (rule.flags.dir_only and !is_dir) continue;
            if (rule.flags.reject_if_casefold and fold_case) continue;

            const pat = list.storage[rule.offset..][0..rule.len];
            const target = if (rule.flags.anchored) rel else basename;
            const matched = switch (rule.flags.kind) {
                .any => true,
                .exact => eqlFold(target, pat, fold_case),
                .prefix => target.len >= pat.len and
                    eqlFold(target[0..pat.len], pat, fold_case) and
                    (!rule.flags.anchored or std.mem.findScalar(u8, target[pat.len..], '/') == null),
                .suffix => target.len >= pat.len and
                    eqlFold(target[target.len - pat.len ..], pat, fold_case) and
                    (!rule.flags.anchored or std.mem.findScalar(u8, target[0 .. target.len - pat.len], '/') == null),
                .subtree => rel.len > pat.len and
                    rel[pat.len] == '/' and
                    eqlFold(rel[0..pat.len], pat, fold_case),
                .glob => if (glob_budget.* == 0) continue else wildmatch.matchBounded(
                    pat,
                    target,
                    .{ .pathname = true, .casefold = fold_case },
                    glob_budget,
                ),
            };
            if (matched) return if (rule.flags.negated) .included else .excluded;
        }
    }
    return .none;
}

noinline fn parseLine(raw_line: []const u8) ?ParsedLine {
    // Strip one trailing '\r' before NUL truncation (handles CRLF and EOF CR).
    var line = raw_line;
    if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];

    line = trimNul(line);
    line = trimTrailingUnescapedSpaces(line);
    if (line.len == 0 or line[0] == '#') return null;

    var negated = false;
    if (line[0] == '!') {
        negated = true;
        line = line[1..];
        if (line.len == 0) return null;
    }

    // Unconditionally strip one trailing '/' (even after '\', so `d\/` becomes
    // invalid `d\`, matching git 2.56.1).
    var dir_only = false;
    if (line[line.len - 1] == '/') {
        dir_only = true;
        line = line[0 .. line.len - 1];
        if (line.len == 0) return null;
    }

    var anchored = std.mem.findScalar(u8, line, '/') != null;
    if (line[0] == '/') {
        line = line[1..];
        if (line.len == 0) return null;
    }

    // Strip redundant leading "**/" before inspecting escapes and globs when
    // the remainder is non-empty and contains no '/'.
    {
        var stripped = line;
        while (std.mem.startsWith(u8, stripped, "**/")) stripped = stripped[3..];
        if (stripped.len != line.len and stripped.len > 0 and std.mem.findScalar(u8, stripped, '/') == null) {
            line = stripped;
            anchored = false;
        }
    }

    var has_glob = false;
    var has_escape = false;
    var has_escaped_upper = false;
    var unescaped_len: usize = 0;
    var all_stars = line.len > 0;
    var i: usize = 0;
    while (i < line.len) {
        const b = line[i];
        if (b == '\\') {
            if (i + 1 >= line.len) return null;
            has_escape = true;
            all_stars = false;
            if (std.ascii.isUpper(line[i + 1])) has_escaped_upper = true;
            unescaped_len += 1;
            i += 2;
        } else {
            if (b != '*') all_stars = false;
            if (b == '*' or b == '?' or b == '[') has_glob = true;
            unescaped_len += 1;
            i += 1;
        }
    }

    if (!has_glob) {
        return makeParsed(line, unescaped_len, has_escape, .exact, negated, dir_only, anchored, has_escaped_upper);
    }

    if (!has_escape) {
        if (all_stars and line.len > 0) {
            // `line.len >= 2` matches `***`+ acting as globstar in wildmatch.
            if (!anchored or line.len >= 2) {
                return makeParsed("", 0, false, .any, negated, dir_only, anchored, false);
            }
            return makeParsed("", 0, false, .prefix, negated, dir_only, true, false);
        }

        if (line.len > 3 and std.mem.endsWith(u8, line, "/**")) {
            const head = line[0 .. line.len - 3];
            if (std.mem.findAny(u8, head, "*?[") == null) {
                return makeParsed(head, head.len, false, .subtree, negated, dir_only, true, false);
            }
        }

        if (line[0] == '*') {
            const tail = line[1..];
            if (std.mem.findAny(u8, tail, "*?[/") == null) {
                return makeParsed(tail, tail.len, false, .suffix, negated, dir_only, anchored, false);
            }
        }

        if (line[line.len - 1] == '*') {
            const head = line[0 .. line.len - 1];
            if (std.mem.findAny(u8, head, "*?[") == null) {
                return makeParsed(head, head.len, false, .prefix, negated, dir_only, anchored, false);
            }
        }
    }

    return makeParsed(line, line.len, false, .glob, negated, dir_only, anchored, false);
}

fn makeParsed(
    raw: []const u8,
    stored_len: usize,
    unescape: bool,
    kind: Kind,
    negated: bool,
    dir_only: bool,
    anchored: bool,
    reject_if_casefold: bool,
) ParsedLine {
    return .{
        .raw = raw,
        .stored_len = stored_len,
        .unescape = unescape,
        .flags = .{
            .kind = kind,
            .negated = negated,
            .dir_only = dir_only,
            .anchored = anchored,
            .reject_if_casefold = reject_if_casefold,
        },
    };
}

fn trimTrailingUnescapedSpaces(line: []const u8) []const u8 {
    var end = line.len;
    while (end > 0 and line[end - 1] == ' ') end -= 1;
    if (end == line.len) return line;
    var bs: usize = 0;
    while (bs < end and line[end - 1 - bs] == '\\') bs += 1;
    return if (bs % 2 == 1) line[0 .. end + 1] else line[0..end];
}

fn trimNul(slice: []const u8) []const u8 {
    return if (std.mem.findScalar(u8, slice, 0)) |nul| slice[0..nul] else slice;
}

fn eqlFold(a: []const u8, b: []const u8, fold_case: bool) bool {
    return if (fold_case) std.ascii.eqlIgnoreCase(a, b) else std.mem.eql(u8, a, b);
}

fn expectSingle(contents: []const u8, path: []const u8, is_dir: bool, fold_case: bool, expected: Decision) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const list = try PatternList.parse(arena_state.allocator(), "", contents);
    const lists = [_]*const PatternList{&list};
    try std.testing.expectEqual(expected, decide(&lists, path, is_dir, fold_case));
}

test "ignore max_pattern_file_bytes matches contract" {
    try std.testing.expectEqual(@as(usize, 1024 * 1024), max_pattern_file_bytes);
}

test "ignore line parsing handles BOM, line endings, NUL, spaces, comments, and escapes" {
    try expectSingle("\xEF\xBB\xBFfoo\n", "foo", false, false, .excluded);
    try expectSingle("\xEF\xBB\xBFfoo\n", "\xEF\xBB\xBFfoo", false, false, .none);
    try expectSingle("\xEF\xBB\xBF#foo\n", "#foo", false, false, .none);
    try expectSingle("\xEF\xBB\xBF!foo\n", "foo", false, false, .included);
    try expectSingle("a\n\xEF\xBB\xBFfoo\n", "\xEF\xBB\xBFfoo", false, false, .excluded);
    try expectSingle("\xEF\xBB\xBF\xEF\xBB\xBFfoo\n", "\xEF\xBB\xBFfoo", false, false, .excluded);

    try expectSingle("foo\r\n", "foo", false, false, .excluded);
    try expectSingle("foo\r\r\n", "foo\r", false, false, .excluded);
    try expectSingle("foo\rbar\n", "foo\rbar", false, false, .excluded);
    try expectSingle("foo\rbar\n", "foo", false, false, .none);
    try expectSingle("foo\r", "foo", false, false, .excluded);
    try expectSingle("foo\r\r", "foo\r", false, false, .excluded);
    try expectSingle("foo\r\x00bar\n", "foo\r", false, false, .excluded);
    try expectSingle("foo\r \n", "foo\r", false, false, .excluded);
    try expectSingle("foo \x00bar\n", "foo", false, false, .excluded);
    try expectSingle("foo\\ \x00bar\n", "foo ", false, false, .excluded);
    try expectSingle("foo\\\x00bar\n", "foo", false, false, .none);
    try expectSingle("a\x00b/c\n", "x/a", false, false, .excluded);
    try expectSingle("d\x00/\n", "d", false, false, .excluded);

    try expectSingle("foo   \n", "foo", false, false, .excluded);
    try expectSingle("foo\t\n", "foo\t", false, false, .excluded);
    try expectSingle("foo\t \n", "foo\t", false, false, .excluded);
    try expectSingle("foo \t\n", "foo \t", false, false, .excluded);
    try expectSingle("foo\\ \n", "foo ", false, false, .excluded);
    try expectSingle("foo\\  \n", "foo ", false, false, .excluded);
    try expectSingle("foo\\\\ \n", "foo\\", false, false, .excluded);
    try expectSingle("foo\\\\\\ \n", "foo\\ ", false, false, .excluded);
    try expectSingle(" #foo\n", " #foo", false, false, .excluded);
    try expectSingle("\\#foo\n", "#foo", false, false, .excluded);
    try expectSingle("\\!foo\n", "!foo", false, false, .excluded);
    try expectSingle("!!foo\n", "!foo", false, false, .included);
    try expectSingle("!#a\n", "#a", false, false, .included);
    try expectSingle("!\n!   \n/\n//\n///\n!/\n!//\n", "a", true, false, .none);
    try expectSingle("foo\\\n\\\n*\\\n", "foo", false, false, .none);
    try expectSingle("foo\\\\\n", "foo\\", false, false, .excluded);
    try expectSingle("a\\/b\n", "a/b", false, false, .excluded);
    try expectSingle("a\\/b\n", "x/a/b", false, false, .none);
    try expectSingle("\\/a\n", "a", false, false, .none);
    try expectSingle("d\\/\n", "d", true, false, .none);
    try expectSingle("d\\/\n", "d\\", true, false, .none);
    try expectSingle("d\\\\/\n", "d\\", true, false, .excluded);
    try expectSingle("d\\\\/\n", "d\\", false, false, .none);
    try expectSingle("//foo\n", "foo", false, false, .none);
    try expectSingle("foo//\n", "foo", true, false, .none);
    try expectSingle("foo/\n", "foo", false, false, .none);
    try expectSingle("foo/\n", "foo", true, false, .excluded);
    try expectSingle("foo/\n", "sub/foo", true, false, .excluded);
}

test "ignore leading globstar stripping and literal-prefixed double-star boundaries" {
    // Trailing double-slash after globstar must not collapse into match-all.
    try expectSingle("**//\n", "dir", true, false, .none);
    try expectSingle("/**//\n", "dir", true, false, .none);
    try expectSingle("**/**//\n", "dir", true, false, .none);
    try expectSingle("**//\n", "a/dir", true, false, .none);

    // Non-empty slash-free remainder collapses to basename matching with metadata intact.
    try expectSingle("**/foo\n", "foo", false, false, .excluded);
    try expectSingle("**/foo\n", "a/b/foo", false, false, .excluded);
    try expectSingle("/**/**/foo\n", "a/b/foo", false, false, .excluded);
    try expectSingle("**/*.log\n", "a/b/app.log", false, false, .excluded);
    try expectSingle("**/a\\B\n", "x/aB", false, false, .excluded);
    try expectSingle("**/a\\B\n", "x/ab", false, true, .none);
    try expectSingle("**/a\\B\n", "x/aB", false, true, .none);
    try expectSingle("a/**\n", "a", true, false, .none);
    try expectSingle("a/**\n", "a/x", false, false, .excluded);
    try expectSingle("a/**/\n", "a", true, false, .none);
    try expectSingle("a/**/\n", "a/x", false, false, .none);
    try expectSingle("a/**/\n", "a/x", true, false, .excluded);

    // Literal- or wildcard-prefixed `**/` is segment-local and must not cross '/'.
    try expectSingle("v**/z\n", "vx/z", false, false, .excluded);
    try expectSingle("v**/z\n", "v/z", false, false, .excluded);
    try expectSingle("v**/z\n", "vx/y/z", false, false, .none);
    try expectSingle("a/v**/z\n", "a/vx/z", false, false, .excluded);
    try expectSingle("a/v**/z\n", "a/vx/y/z", false, false, .none);
    try expectSingle("p**/x/*\n", "pq/x/f", false, false, .excluded);
    try expectSingle("p**/x/*\n", "pq/r/x/f", false, false, .none);
    try expectSingle("?**/z\n", "ab/z", false, false, .excluded);
    try expectSingle("?**/z\n", "ab/c/z", false, false, .none);
    try expectSingle("[b]**/z\n", "bx/z", false, false, .excluded);
    try expectSingle("[b]**/z\n", "bx/y/z", false, false, .none);
}

test "ignore base prefix, precedence, casefold, and ancestor exclusion" {
    const testing = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const global = try PatternList.parse(arena, "", "*.log\nbuild/\n/*\n!/src\n");
    const sub = try PatternList.parse(arena, "Sub/", "!keep.log\n/local\n");
    const lists = [_]*const PatternList{ &global, &sub };

    try testing.expectEqual(Decision.excluded, decide(&lists, "top.txt", false, false));
    try testing.expectEqual(Decision.included, decide(&lists, "src", true, false));
    try testing.expectEqual(Decision.excluded, decide(&lists, "Sub/app.log", false, false));
    try testing.expectEqual(Decision.included, decide(&lists, "Sub/keep.log", false, false));
    try testing.expectEqual(Decision.excluded, decide(&lists, "sub/keep.log", false, false));
    try testing.expectEqual(Decision.included, decide(&lists, "sub/keep.log", false, true));
    try testing.expectEqual(Decision.excluded, decide(&lists, "Sub/local", false, false));
    try testing.expectEqual(Decision.none, decide(&lists, "Sub/nested/local", false, false));
    try testing.expectEqual(Decision.excluded, decide(&lists, "Sub", true, false));

    const anc_list = try PatternList.parse(arena, "", "out/\n!out/keep.txt\n");
    const anc = [_]*const PatternList{&anc_list};
    try testing.expectEqual(Decision.included, decide(&anc, "out/keep.txt", false, false));
    try testing.expect(isPathExcluded(&anc, "out/keep.txt", false, false));
    try testing.expect(!isPathExcluded(&anc, "out", false, false));

    // Consecutive slashes in non-canonical input do not pass trailing '/' ancestors.
    const star_list = try PatternList.parse(arena, "", "a/*\n");
    const stars = [_]*const PatternList{&star_list};
    try testing.expect(!isPathExcluded(&stars, "a//b", false, false));
    try testing.expect(isPathExcluded(&stars, "a/b", false, false));

    try testing.expectEqual(Decision.none, decide(&.{}, "anything", false, false));
    try testing.expect(!isPathExcluded(&.{}, "anything", false, false));
}

test "ignore parse copies owned bytes, skips allocation when empty, and frees on OOM" {
    const testing = std.testing;

    // Empty and comment-only files allocate zero bytes.
    var fail_all = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    const empty = try PatternList.parse(fail_all.allocator(), "sub/", "\xEF\xBB\xBF\n# note\n   \n!\n/\nfoo\\\n");
    try testing.expectEqual(@as(usize, 0), empty.rules.len);
    const empty_lists = [_]*const PatternList{&empty};
    try testing.expectEqual(Decision.none, decide(&empty_lists, "sub/a", false, false));

    // Mutating and freeing source buffers after parse does not affect matching.
    const base_buf = try testing.allocator.dupe(u8, "pkg/");
    const src_buf = try testing.allocator.dupe(u8, "*.tmp\n/exact\nfoo\\ \n");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const list = try PatternList.parse(arena_state.allocator(), base_buf, src_buf);
    @memset(base_buf, 'Z');
    @memset(src_buf, 'Z');
    testing.allocator.free(base_buf);
    testing.allocator.free(src_buf);
    const lists = [_]*const PatternList{&list};
    try testing.expectEqual(Decision.excluded, decide(&lists, "pkg/a.tmp", false, false));
    try testing.expectEqual(Decision.excluded, decide(&lists, "pkg/exact", false, false));
    try testing.expectEqual(Decision.excluded, decide(&lists, "pkg/foo ", false, false));

    // Partial OOM leaves zero leaked allocations on every failing index.
    const sample = "alpha\n*.log\n*\ndir/**\nfoo\\ bar\n";
    for (0..6) |fail_idx| {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_idx });
        const result = PatternList.parse(failing.allocator(), "sub/", sample) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        const alloc = failing.allocator();
        if (result.base.len > 0) alloc.free(result.base);
        if (result.storage.len > 0) alloc.free(result.storage);
        alloc.free(result.rules);
        break;
    }

    // All-any rule file (`byte_count == 0`) with OOM on rules slice also stays leak-free.
    for (0..4) |fail_idx| {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_idx });
        const result = PatternList.parse(failing.allocator(), "sub/", "*\n/*\n**\n") catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        const alloc = failing.allocator();
        if (result.base.len > 0) alloc.free(result.base);
        if (result.storage.len > 0) alloc.free(result.storage);
        alloc.free(result.rules);
        break;
    }
}

test "ignore fast paths agree with raw wildmatch across fixed-seed random patterns" {
    const tokens = [_][]const u8{
        "a",   "b",   "A",   "B",   "/",   "*",   "**", "*/", "**/", "/*", "/**",
        "?",   "\\",  "\\*", "\\A", "\\a", "\\ ", " ",  "\t", "!",   "#",  ".",
        "[a]", "[A]",
    };
    const rels = [_][]const u8{
        "a",    "b",     "A",   "a/b", "a/A", "a/b/c",
        "x/a",  "x/a/b", "a.b", "a.B", "ab",  "a b",
        "a ",   "a\t",   "a*",  "#a",  "!a",  "aB",
        "x/aB", "a/b/B",
    };
    var prng = std.Random.DefaultPrng.init(0x1900_1227_beef_0002);
    const rng = prng.random();
    var line_buf: [48]u8 = undefined;

    for (0..5000) |_| {
        const count = rng.uintLessThan(usize, 7);
        var len: usize = 0;
        for (0..count) |_| {
            const tok = tokens[rng.uintLessThan(usize, tokens.len)];
            if (len + tok.len > line_buf.len) break;
            @memcpy(line_buf[len..][0..tok.len], tok);
            len += tok.len;
        }
        const raw_line = line_buf[0..len];

        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const list = try PatternList.parse(arena_state.allocator(), "", raw_line);
        const lists = [_]*const PatternList{&list};

        // Reference line normalization matching parseLine without fast paths.
        var ref = trimTrailingUnescapedSpaces(raw_line);
        var has_ref = ref.len > 0 and ref[0] != '#';
        var ref_neg = false;
        var ref_dir = false;
        var ref_anc = false;
        if (has_ref and ref[0] == '!') {
            ref_neg = true;
            ref = ref[1..];
            has_ref = ref.len > 0;
        }
        if (has_ref and ref[ref.len - 1] == '/') {
            ref_dir = true;
            ref = ref[0 .. ref.len - 1];
            has_ref = ref.len > 0;
        }
        if (has_ref) {
            ref_anc = std.mem.findScalar(u8, ref, '/') != null;
            if (ref[0] == '/') {
                ref = ref[1..];
                has_ref = ref.len > 0;
            }
        }

        for (rels) |rel| {
            const base = if (std.mem.findScalarLast(u8, rel, '/')) |s| rel[s + 1 ..] else rel;
            for ([_]bool{ false, true }) |is_dir| {
                for ([_]bool{ false, true }) |fold| {
                    var expected: Decision = .none;
                    if (has_ref and (!ref_dir or is_dir)) {
                        const target = if (ref_anc) rel else base;
                        if (wildmatch.match(ref, target, .{ .pathname = true, .casefold = fold })) {
                            expected = if (ref_neg) .included else .excluded;
                        }
                    }
                    try std.testing.expectEqual(expected, decide(&lists, rel, is_dir, fold));
                }
            }
        }
    }
}

test "ignore per-list glob budget isolates lists and preserves fast paths" {
    const testing = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var long_name: [300]u8 = @splat('a');
    var bad_rule: [205]u8 = undefined;
    bad_rule[0] = '*';
    @memset(bad_rule[1..201], 'a');
    @memcpy(bad_rule[201..205], "[b]\n");

    // Earlier-listed `.glob` is skipped after later pathological `.glob` lines
    // exhaust this list's budget (rules are evaluated in reverse).
    const hostile_glob_src = try std.mem.concat(arena, u8, &.{ "*aaa*\n", &bad_rule, &bad_rule, &bad_rule, &bad_rule });
    const hostile_glob = try PatternList.parse(arena, "", hostile_glob_src);
    try testing.expectEqual(Kind.glob, hostile_glob.rules[0].flags.kind);
    try testing.expectEqual(Kind.glob, hostile_glob.rules[1].flags.kind);
    try testing.expectEqual(Decision.none, decide(&.{&hostile_glob}, &long_name, false, false));

    // `.exact` rules in the same list are not skipped when `.glob` budget hits zero.
    const hostile_exact_src = try std.mem.concat(arena, u8, &.{ &long_name, "\n", &bad_rule, &bad_rule, &bad_rule, &bad_rule });
    const hostile_exact = try PatternList.parse(arena, "", hostile_exact_src);
    try testing.expectEqual(Kind.exact, hostile_exact.rules[0].flags.kind);
    try testing.expectEqual(Decision.excluded, decide(&.{&hostile_exact}, &long_name, false, false));

    // Lower-precedence list keeps its own full `.glob` budget.
    const lower_glob = try PatternList.parse(arena, "", "*aaa*\n");
    try testing.expectEqual(Kind.glob, lower_glob.rules[0].flags.kind);
    try testing.expectEqual(Decision.excluded, decide(&.{ &lower_glob, &hostile_glob }, &long_name, false, false));

    // `isPathExcluded` shares each list's budget across ancestor prefixes while
    // keeping lower-precedence lists isolated.
    var seg: [240]u8 = @splat('a');
    var mid_rule: [165]u8 = undefined;
    mid_rule[0] = '*';
    @memset(mid_rule[1..161], 'a');
    @memcpy(mid_rule[161..165], "[b]\n");
    const prefix_hostile = try PatternList.parse(arena, "", try std.mem.concat(arena, u8, &.{ "a?z\n", &mid_rule }));
    try testing.expectEqual(Kind.glob, prefix_hostile.rules[0].flags.kind);
    try testing.expectEqual(Kind.glob, prefix_hostile.rules[1].flags.kind);
    const deep = try std.mem.concat(arena, u8, &.{ &seg, "/", &seg, "/", &seg, "/", &seg, "/abz" });
    // Single `decide` call on the full path still has enough budget for `a?z`.
    try testing.expectEqual(Decision.excluded, decide(&.{&prefix_hostile}, deep, false, false));
    // Across ancestor prefixes, cumulative `.glob` steps exhaust `prefix_hostile`.
    try testing.expect(!isPathExcluded(&.{&prefix_hostile}, deep, false, false));
    // A lower-precedence `.glob` still matches with its own untouched budget.
    const lower_leaf = try PatternList.parse(arena, "", "a?z\n");
    try testing.expect(isPathExcluded(&.{ &lower_leaf, &prefix_hostile }, deep, false, false));
}

const ignore_parse_buffer_bytes: usize = 4096;

fn fuzzIgnoreParse(_: void, smith: *std.testing.Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var buffer: [ignore_parse_buffer_bytes]u8 = undefined;
    const contents = buffer[0..smith.slice(&buffer)];
    const base: []const u8 = if (smith.value(bool)) "Sub/" else "";
    const list = PatternList.parse(arena_state.allocator(), base, contents) catch |err| switch (err) {
        error.OutOfMemory => return err,
    };
    const lists = [_]*const PatternList{&list};
    var path_buf: [256]u8 = undefined;
    const path = path_buf[0..smith.slice(&path_buf)];
    const is_dir = smith.value(bool);
    const fold_case = smith.value(bool);
    _ = decide(&lists, path, is_dir, fold_case);
    _ = isPathExcluded(&lists, path, is_dir, fold_case);
}

test "ignore_parse parses and matches without crashing or hanging on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzIgnoreParse, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "\xef\xbb\xbf# comment\n*.log\n!keep.log\n",
            "foo\r\nbar\r",
            "foo\r\x00bar\n",
            "foo\\  \nfoo\\\\ \nfoo\t \n",
            "!\n/\n//\n///\n!/\n!//\n",
            "**//\n/**//\n**/**//\n",
            "**/foo\n/**/**/foo\n**/a\\B\n",
            "v**/z\na/v**/z\np**/x/*\n",
            "a/**\na/**/\n/*\n**\n",
            "d\\/\nd\\\\/\na\\/b\n\\/a\n",
            "!!foo\n!#bar\n #baz\n\\!lit\n\\#hash\n",
            "foo\\\n*\\\n[a\\\n[[:bogus:]]\n",
            "*.[OA]\n*.[oa]\n[Z-a]\n[[:space:]]\n",
        }) ++ @import("fuzz_corpus").ignore_parse.*),
    });
}

test "every saved input of the ignore_parse fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").ignore_parse, ignore_parse_buffer_bytes);
}
