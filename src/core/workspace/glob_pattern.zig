const std = @import("std");
const testing_allocator = @import("../shared/testing_allocator.zig");

const Allocator = std.mem.Allocator;

/// Maximum accepted glob pattern length in bytes.
pub const max_pattern_bytes: usize = 4096;

/// Maximum number of brace-expanded alternatives before `Pattern.compile` fails.
pub const max_brace_expansions: usize = 32;

const max_pattern_segments: usize = max_pattern_bytes + 1;

const OpenBrace = packed struct(u16) {
    index: u15,
    has_comma: bool,
};

comptime {
    std.debug.assert(max_pattern_bytes <= std.math.maxInt(u15));
}

const BraceGroup = struct {
    open: usize,
    close: usize,
};

const BraceScan = union(enum) {
    none,
    unmatched,
    group: BraceGroup,
};

/// Error set for compiling a borrowed glob pattern.
pub const CompileError = error{
    OutOfMemory,
    PatternTooLong,
    TooManyBraceExpansions,
};

/// Borrowed, pre-split glob pattern for matching workspace paths.
pub const Pattern = struct {
    /// One expanded brace alternative owned by a compiled `Pattern`.
    pub const Alternative = struct {
        raw: []const u8,
        segments: []const []const u8,
        has_path_separator: bool,

        fn deinit(self: Alternative, alloc: Allocator) void {
            if (self.has_path_separator) alloc.free(self.segments);
            alloc.free(self.raw);
        }

        /// Returns true when this single expanded alternative matches `candidate_path`.
        pub fn matchesPath(self: Alternative, candidate_path: []const u8) bool {
            if (!self.has_path_separator) {
                return matchSegment(self.raw, std.Io.Dir.path.basename(candidate_path));
            }
            return matchSegmented(self.segments, candidate_path);
        }

        /// Whether some path inside a root-level folder `dir_name` can match
        /// this alternative. False means the walker can skip that folder.
        fn canMatchBelowDir(self: Alternative, dir_name: []const u8) bool {
            if (!self.has_path_separator or self.segments.len == 0) return true;
            if (isDoubleStar(self.segments[0])) return true;
            return matchSegment(self.segments[0], dir_name);
        }

        fn maxDepth(self: Alternative) ?usize {
            return segmentedMaxDepth(self.has_path_separator, self.segments);
        }
    };

    raw: []const u8,
    segments: []const []const u8,
    has_path_separator: bool,
    alternatives: []const Alternative = &.{},

    /// Compiles a borrowed pattern. Caller owns any allocated slices and releases them with deinit.
    pub fn compile(alloc: Allocator, raw: []const u8) CompileError!Pattern {
        return compileWithAnchor(alloc, raw, false);
    }

    /// Compiles a borrowed pattern anchored to the search root even when `raw`
    /// (or an expanded brace alternative) contains no `/`, without mutating `raw`
    /// or shortening `max_pattern_bytes`.
    pub fn compileAnchored(alloc: Allocator, raw: []const u8) CompileError!Pattern {
        return compileWithAnchor(alloc, raw, true);
    }

    fn compileWithAnchor(alloc: Allocator, raw: []const u8, anchored: bool) CompileError!Pattern {
        if (raw.len > max_pattern_bytes) return error.PatternTooLong;

        const has_path_separator = anchored or std.mem.findScalar(u8, raw, '/') != null;
        if (try expandBraces(alloc, raw)) |expanded| {
            defer alloc.free(expanded);
            var initialized: usize = 0;
            errdefer for (expanded[initialized..]) |item| alloc.free(item);

            const alternatives = try alloc.alloc(Alternative, expanded.len);
            errdefer {
                for (alternatives[0..initialized]) |alt| alt.deinit(alloc);
                alloc.free(alternatives);
            }

            for (expanded) |item| {
                const alt_has_slash = anchored or std.mem.findScalar(u8, item, '/') != null;
                const alt_segments = if (alt_has_slash) try splitSegments(alloc, item) else &.{};
                alternatives[initialized] = .{
                    .raw = item,
                    .segments = alt_segments,
                    .has_path_separator = alt_has_slash,
                };
                initialized += 1;
            }

            return .{
                .raw = raw,
                .segments = &.{},
                .has_path_separator = has_path_separator,
                .alternatives = alternatives,
            };
        }

        if (!has_path_separator) {
            return .{
                .raw = raw,
                .segments = &.{},
                .has_path_separator = false,
            };
        }

        const segments = try splitSegments(alloc, raw);
        return .{
            .raw = raw,
            .segments = segments,
            .has_path_separator = true,
        };
    }

    /// Frees any owned segment and brace-expansion slices. The raw pattern bytes are borrowed.
    pub fn deinit(self: *Pattern, alloc: Allocator) void {
        if (self.alternatives.len > 0) {
            for (self.alternatives) |alt| alt.deinit(alloc);
            alloc.free(self.alternatives);
        } else if (self.has_path_separator) {
            alloc.free(self.segments);
        }
        self.* = .{
            .raw = "",
            .segments = &.{},
            .has_path_separator = false,
            .alternatives = &.{},
        };
    }

    /// Returns true when the pattern matches a path. Patterns without slash match the basename.
    pub fn matchesPath(self: Pattern, candidate_path: []const u8) bool {
        if (self.alternatives.len > 0) {
            for (self.alternatives) |alt| {
                if (alt.matchesPath(candidate_path)) return true;
            }
            return false;
        }
        if (!self.has_path_separator) {
            return matchSegment(self.raw, std.Io.Dir.path.basename(candidate_path));
        }
        return matchSegmented(self.segments, candidate_path);
    }

    /// Whether a path inside a root-level folder `dir_name` can match. False
    /// means no candidate at or below `dir_name/` can match, so a walker need
    /// not enter that folder.
    pub fn canMatchBelowDir(self: Pattern, dir_name: []const u8) bool {
        if (self.alternatives.len > 0) {
            for (self.alternatives) |alt| {
                if (alt.canMatchBelowDir(dir_name)) return true;
            }
            return false;
        }
        if (!self.has_path_separator or self.segments.len == 0) return true;
        if (isDoubleStar(self.segments[0])) return true;
        return matchSegment(self.segments[0], dir_name);
    }

    /// Returns true when a slash-free pattern matches a single basename.
    pub fn matchesBasename(self: Pattern, basename: []const u8) bool {
        if (self.has_path_separator) return false;
        if (self.alternatives.len > 0) {
            for (self.alternatives) |alt| {
                if (matchSegment(alt.raw, basename)) return true;
            }
            return false;
        }
        return matchSegment(self.raw, basename);
    }

    /// Returns the maximum 1-based path depth (segment count) this pattern can
    /// match, or null when it can match at arbitrary depth (a slash-free
    /// basename pattern, an empty segmented pattern, or one containing a `**`
    /// segment).
    pub fn maxDepth(self: Pattern) ?usize {
        if (self.alternatives.len > 0) {
            var max_depth: usize = 0;
            for (self.alternatives) |alt| {
                const depth = alt.maxDepth() orelse return null;
                if (depth > max_depth) max_depth = depth;
            }
            return max_depth;
        }
        return segmentedMaxDepth(self.has_path_separator, self.segments);
    }
};

fn segmentedMaxDepth(has_path_separator: bool, segments: []const []const u8) ?usize {
    if (!has_path_separator or segments.len == 0) return null;
    for (segments) |segment| {
        if (isDoubleStar(segment)) return null;
    }
    return segments.len;
}

fn splitSegments(alloc: Allocator, path: []const u8) Allocator.Error![]const []const u8 {
    var segments: std.ArrayList([]const u8) = .empty;
    errdefer segments.deinit(alloc);
    try appendSegments(alloc, path, &segments);
    return try segments.toOwnedSlice(alloc);
}

fn appendSegments(alloc: Allocator, path: []const u8, segments: *std.ArrayList([]const u8)) Allocator.Error!void {
    var rest = path;
    // Keep `"./"` as `&.{ "." }` (depth 1, rejects `""`) and leave `raw` and
    // `has_path_separator` untouched so single-segment `{./a.ts,b.ts}` stays root-anchored.
    while (rest.len > 2 and std.mem.startsWith(u8, rest, "./")) {
        rest = rest[2..];
    }
    while (rest.len > 0) {
        const slash = std.mem.findScalar(u8, rest, '/') orelse {
            try appendSegment(alloc, rest, segments);
            return;
        };
        try appendSegment(alloc, rest[0..slash], segments);
        rest = rest[slash + 1 ..];
    }
}

fn appendSegment(alloc: Allocator, segment: []const u8, segments: *std.ArrayList([]const u8)) Allocator.Error!void {
    if (isDoubleStar(segment) and segments.items.len > 0 and isDoubleStar(segments.items[segments.items.len - 1])) {
        return;
    }
    try segments.append(alloc, segment);
}

fn matchSegmented(pattern_segments: []const []const u8, candidate_path: []const u8) bool {
    const segment_count = pattern_segments.len;
    std.debug.assert(segment_count <= max_pattern_segments);

    var previous: [max_pattern_segments + 1]bool = @splat(false);
    var current: [max_pattern_segments + 1]bool = @splat(false);

    previous[0] = true;
    for (pattern_segments, 0..) |segment, index| {
        previous[index + 1] = previous[index] and isDoubleStar(segment);
    }

    var candidate_it = SegmentIterator.init(candidate_path);
    while (candidate_it.next()) |candidate_segment| {
        @memset(current[0 .. segment_count + 1], false);
        for (pattern_segments, 0..) |pattern_segment, index| {
            current[index + 1] = if (isDoubleStar(pattern_segment))
                current[index] or previous[index + 1]
            else
                previous[index] and matchSegment(pattern_segment, candidate_segment);
        }
        @memcpy(previous[0 .. segment_count + 1], current[0 .. segment_count + 1]);
    }

    return previous[segment_count];
}

const SegmentIterator = struct {
    rest: []const u8,

    fn init(path: []const u8) SegmentIterator {
        return .{ .rest = path };
    }

    fn next(self: *SegmentIterator) ?[]const u8 {
        if (self.rest.len == 0) return null;
        const slash = std.mem.findScalar(u8, self.rest, '/') orelse {
            const segment = self.rest;
            self.rest = "";
            return segment;
        };
        const segment = self.rest[0..slash];
        self.rest = self.rest[slash + 1 ..];
        return segment;
    }
};

fn isDoubleStar(segment: []const u8) bool {
    return std.mem.eql(u8, segment, "**");
}

/// Expands balanced `{a,b}` brace groups iteratively, returning owned slices or
/// null when `raw` has no expandable brace group or has unmatched braces.
fn expandBraces(alloc: Allocator, raw: []const u8) CompileError!?[][]u8 {
    if (std.mem.findScalar(u8, raw, '{') == null or
        std.mem.findScalar(u8, raw, ',') == null or
        std.mem.findScalar(u8, raw, '}') == null)
    {
        return null;
    }

    const stack = try alloc.alloc(OpenBrace, raw.len);
    defer alloc.free(stack);

    const first_group = switch (findFirstExpandableBrace(raw, stack)) {
        .none, .unmatched => return null,
        .group => |group| group,
    };
    const first_inner = raw[first_group.open + 1 .. first_group.close];
    const first_count = countBraceAlts(first_inner);
    if (first_count > max_brace_expansions) return error.TooManyBraceExpansions;

    var items: std.ArrayList([]u8) = .empty;
    var owned = true;
    defer if (owned) {
        for (items.items) |item| alloc.free(item);
        items.deinit(alloc);
    };

    try items.ensureTotalCapacity(alloc, first_count);
    var first_it: BraceAltIterator = .{ .inner = first_inner };
    while (first_it.next()) |alt| {
        items.appendAssumeCapacity(try joinBraceAlt(alloc, raw, first_group, alt));
    }

    var idx: usize = 0;
    while (idx < items.items.len) {
        const current = items.items[idx];
        if (std.mem.findScalar(u8, current, '{') == null or
            std.mem.findScalar(u8, current, ',') == null)
        {
            idx += 1;
            continue;
        }
        const group = switch (findFirstExpandableBrace(current, stack)) {
            .none => {
                idx += 1;
                continue;
            },
            .unmatched => return null,
            .group => |g| g,
        };
        const inner = current[group.open + 1 .. group.close];
        const alt_count = countBraceAlts(inner);
        if (alt_count > max_brace_expansions or items.items.len - 1 + alt_count > max_brace_expansions) {
            return error.TooManyBraceExpansions;
        }

        const base_len = items.items.len;
        try items.ensureUnusedCapacity(alloc, alt_count);
        var alt_it: BraceAltIterator = .{ .inner = inner };
        while (alt_it.next()) |alt| {
            items.appendAssumeCapacity(try joinBraceAlt(alloc, current, group, alt));
        }
        alloc.free(items.items[idx]);
        items.items[idx] = items.items[base_len];
        items.items[base_len] = items.items[items.items.len - 1];
        items.items.len -= 1;
    }

    // Deduplicate after expansion so the cap still bounds total expansion steps
    // on inputs with repeated identical groups such as `{,}{,}...`.
    deduplicate(alloc, &items);
    const result = try items.toOwnedSlice(alloc);
    owned = false;
    return result;
}

fn findFirstExpandableBrace(pattern: []const u8, stack: []OpenBrace) BraceScan {
    var top: usize = 0;
    var best: ?BraceGroup = null;
    for (pattern, 0..) |ch, i| {
        switch (ch) {
            '{' => {
                stack[top] = .{ .index = @intCast(i), .has_comma = false };
                top += 1;
            },
            ',' => {
                if (top > 0) stack[top - 1].has_comma = true;
            },
            '}' => {
                if (top == 0) return .unmatched;
                top -= 1;
                const entry = stack[top];
                if (entry.has_comma) {
                    const open: usize = entry.index;
                    if (best == null or open < best.?.open) {
                        best = .{ .open = open, .close = i };
                    }
                }
            },
            else => {},
        }
    }
    if (top != 0) return .unmatched;
    if (best) |group| return .{ .group = group };
    return .none;
}

const BraceAltIterator = struct {
    inner: []const u8,
    pos: usize = 0,
    done: bool = false,

    fn next(self: *BraceAltIterator) ?[]const u8 {
        if (self.done) return null;
        const start = self.pos;
        var depth: usize = 0;
        for (self.inner[self.pos..], self.pos..) |ch, i| {
            switch (ch) {
                '{' => depth += 1,
                '}' => depth -= 1,
                ',' => if (depth == 0) {
                    self.pos = i + 1;
                    return self.inner[start..i];
                },
                else => {},
            }
        }
        self.done = true;
        return self.inner[start..];
    }
};

fn countBraceAlts(inner: []const u8) usize {
    var it: BraceAltIterator = .{ .inner = inner };
    var count: usize = 0;
    while (it.next() != null) count += 1;
    return count;
}

fn joinBraceAlt(alloc: Allocator, source: []const u8, group: BraceGroup, alt: []const u8) Allocator.Error![]u8 {
    const prefix = source[0..group.open];
    const suffix = source[group.close + 1 ..];
    const out = try alloc.alloc(u8, prefix.len + alt.len + suffix.len);
    @memcpy(out[0..prefix.len], prefix);
    @memcpy(out[prefix.len .. prefix.len + alt.len], alt);
    @memcpy(out[prefix.len + alt.len ..], suffix);
    return out;
}

fn deduplicate(alloc: Allocator, items: *std.ArrayList([]u8)) void {
    var write: usize = 0;
    for (items.items) |candidate| {
        if (containsSlice(items.items[0..write], candidate)) {
            alloc.free(candidate);
            continue;
        }
        items.items[write] = candidate;
        write += 1;
    }
    items.items.len = write;
}

fn containsSlice(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

fn matchSegment(pattern: []const u8, candidate: []const u8) bool {
    var pattern_index: usize = 0;
    var candidate_index: usize = 0;
    var star_pattern_index: ?usize = null;
    var star_candidate_index: usize = 0;

    while (candidate_index < candidate.len) {
        if (pattern_index < pattern.len) {
            const token = pattern[pattern_index];
            if (token == '*') {
                while (pattern_index < pattern.len and pattern[pattern_index] == '*') {
                    pattern_index += 1;
                }
                if (pattern_index == pattern.len) return true;
                star_pattern_index = pattern_index;
                star_candidate_index = candidate_index;
                continue;
            }
            if (token == '?' or token == candidate[candidate_index]) {
                if (candidate[candidate_index] == '/') return false;
                pattern_index += 1;
                candidate_index += 1;
                continue;
            }
        }

        const retry_pattern_index = star_pattern_index orelse return false;
        star_candidate_index += 1;
        candidate_index = star_candidate_index;
        pattern_index = retry_pattern_index;
    }

    while (pattern_index < pattern.len and pattern[pattern_index] == '*') {
        pattern_index += 1;
    }
    return pattern_index == pattern.len;
}

fn expectCompiledMatch(pattern: []const u8, candidate_path: []const u8, expected: bool) !void {
    var compiled = try Pattern.compile(std.testing.allocator, pattern);
    defer compiled.deinit(std.testing.allocator);
    try std.testing.expectEqual(expected, compiled.matchesPath(candidate_path));
}

test "glob pattern matches recursive and segment wildcards" {
    try expectCompiledMatch("**/*.zig", "main.zig", true);
    try expectCompiledMatch("**/*.zig", "src/core/main.zig", true);
    try expectCompiledMatch("*.zig", "src/main.zig", true);
    try expectCompiledMatch("file?.zig", "dir/file1.zig", true);
    try expectCompiledMatch("file?.zig", "dir/file12.zig", false);
    try expectCompiledMatch("foo\\bar.txt", "src/foo\\bar.txt", true);
    try expectCompiledMatch("src/*.zig", "src/main.zig", true);
    try expectCompiledMatch("src/*.zig", "src/core/main.zig", false);
    try expectCompiledMatch("src/*.zig", "lib/src/main.zig", false);
}

test "glob pattern preserves globstar zero-or-more segment semantics" {
    try expectCompiledMatch("**", "", true);
    try expectCompiledMatch("src/", "src", true);
    try expectCompiledMatch("src/**", "src", true);
    try expectCompiledMatch("src/**", "src/core/main.zig", true);
    try expectCompiledMatch("src/**/main.zig", "src/main.zig", true);
    try expectCompiledMatch("src/**/main.zig", "src/core/nested/main.zig", true);
    try expectCompiledMatch("src/**/main.zig", "lib/src/core/main.zig", false);
}

test "glob pattern treats backslashes literally" {
    try expectCompiledMatch("dir\\*.zig", "dir\\main.zig", true);
    try expectCompiledMatch("dir\\*.zig", "dir/main.zig", false);
}

test "glob pattern handles adversarial repeated-star nonmatches without recursion" {
    const alloc = std.testing.allocator;
    const star_count = 1024;

    var consecutive = try alloc.alloc(u8, star_count + 1);
    defer alloc.free(consecutive);
    @memset(consecutive[0..star_count], '*');
    consecutive[star_count] = 'z';

    const candidate = try alloc.alloc(u8, star_count);
    defer alloc.free(candidate);
    @memset(candidate, 'a');

    var compiled_consecutive = try Pattern.compile(alloc, consecutive);
    defer compiled_consecutive.deinit(alloc);
    try std.testing.expect(!compiled_consecutive.matchesPath(candidate));

    var separated: std.Io.Writer.Allocating = .init(alloc);
    defer separated.deinit();
    var i: usize = 0;
    while (i < 512) : (i += 1) {
        try separated.writer.writeAll("*a");
    }
    try separated.writer.writeByte('z');
    const separated_pattern = try separated.toOwnedSlice();
    defer alloc.free(separated_pattern);

    var compiled_separated = try Pattern.compile(alloc, separated_pattern);
    defer compiled_separated.deinit(alloc);
    try std.testing.expect(!compiled_separated.matchesPath(candidate));
}

test "glob pattern rejects patterns beyond the maximum accepted length" {
    const alloc = std.testing.allocator;

    const accepted = try alloc.alloc(u8, max_pattern_bytes);
    defer alloc.free(accepted);
    @memset(accepted, 'a');
    var accepted_pattern = try Pattern.compile(alloc, accepted);
    defer accepted_pattern.deinit(alloc);
    try std.testing.expect(accepted_pattern.matchesPath(accepted));

    const rejected = try alloc.alloc(u8, max_pattern_bytes + 1);
    defer alloc.free(rejected);
    @memset(rejected, 'a');
    try std.testing.expectError(error.PatternTooLong, Pattern.compile(alloc, rejected));
}

fn expectMaxDepth(raw: []const u8, expected: ?usize) !void {
    var compiled = try Pattern.compile(std.testing.allocator, raw);
    defer compiled.deinit(std.testing.allocator);
    try std.testing.expectEqual(expected, compiled.maxDepth());
}

test "glob pattern maxDepth bounds non-recursive segmented patterns only" {
    try expectMaxDepth("", null);
    try expectMaxDepth("*", null);
    try expectMaxDepth("*.zig", null);
    try expectMaxDepth("foo.zig", null);
    try expectMaxDepth("**", null);
    try expectMaxDepth("**/", null);
    try expectMaxDepth("**/*.zig", null);
    try expectMaxDepth("src/**", null);
    try expectMaxDepth("src/**/main.zig", null);
    try expectMaxDepth("a\\b\\c", null);
    const empty_segmented: Pattern = .{ .raw = "/", .segments = &.{}, .has_path_separator = true };
    try std.testing.expectEqual(@as(?usize, null), empty_segmented.maxDepth());

    try expectMaxDepth("src/", 1);
    try expectMaxDepth("/", 1);
    try expectMaxDepth("a/*.zig", 2);
    try expectMaxDepth("a/b.zig", 2);
    try expectMaxDepth("a**b/c.zig", 2);
    try expectMaxDepth("***/c.zig", 2);
    try expectMaxDepth("a\\b/*.zig", 2);
    try expectMaxDepth("a//b", 3);
    try expectMaxDepth("*/fx*/build.zig", 3);
    try expectMaxDepth("*/*/fx/build.zig", 4);

    // Pin that embedded `**` and `***` stay single-segment in matchesPath.
    try expectCompiledMatch("a**b/c.zig", "axb/c.zig", true);
    try expectCompiledMatch("a**b/c.zig", "a/b/c.zig", false);
    try expectCompiledMatch("***/c.zig", "xyz/c.zig", true);
    try expectCompiledMatch("***/c.zig", "x/y/c.zig", false);
}

fn expectCompiledBasename(pattern: []const u8, basename: []const u8, expected: bool) !void {
    var compiled = try Pattern.compile(std.testing.allocator, pattern);
    defer compiled.deinit(std.testing.allocator);
    try std.testing.expectEqual(expected, compiled.matchesBasename(basename));
}

test "glob pattern expands bounded brace alternatives" {
    try expectCompiledMatch("{a,b}", "a", true);
    try expectCompiledMatch("{a,b}", "b", true);
    try expectCompiledMatch("{a,b}", "c", false);

    try expectCompiledMatch("{a,{b,c}}", "a", true);
    try expectCompiledMatch("{a,{b,c}}", "b", true);
    try expectCompiledMatch("{a,{b,c}}", "c", true);
    try expectCompiledMatch("{a,{b,c}}", "d", false);

    try expectCompiledMatch("{a,}", "a", true);
    try expectCompiledMatch("{a,}", "", true);
    try expectCompiledMatch("{a,}", "b", false);
    try expectCompiledMatch("{,b}", "", true);
    try expectCompiledMatch("{,b}", "b", true);
    try expectCompiledMatch("{,b}", "a", false);
    try expectCompiledMatch("{,}", "", true);
    try expectCompiledMatch("foo{,s}.txt", "foo.txt", true);
    try expectCompiledMatch("foo{,s}.txt", "foos.txt", true);

    try expectCompiledMatch("*.{js,jsx,ts,tsx}", "src/app.tsx", true);
    try expectCompiledMatch("*.{js,jsx,ts,tsx}", "src/app.mjs", false);
    try expectCompiledBasename("*.{js,jsx,ts,tsx}", "app.tsx", true);
    try expectCompiledBasename("*.{js,jsx,ts,tsx}", "app.css", false);

    try expectCompiledMatch("{src,tests}/**/*.zig", "src/main.zig", true);
    try expectCompiledMatch("{src,tests}/**/*.zig", "tests/unit/a.zig", true);
    try expectCompiledMatch("{src,tests}/**/*.zig", "lib/a.zig", false);
    try expectCompiledBasename("{src,tests}/**/*.zig", "main.zig", false);

    try expectCompiledMatch("{{a,b},{c,d}}", "d", true);
    try expectCompiledMatch("{{a,b},{c,d}}", "{a}", false);
    try expectCompiledMatch("{{a,b}}", "{a}", true);
    try expectCompiledMatch("{{a,b}}", "{b}", true);
    try expectCompiledMatch("{{a,b}}", "a", false);

    try expectCompiledMatch("{src/a.js,b.js}", "src/a.js", true);
    try expectCompiledMatch("{src/a.js,b.js}", "nested/b.js", true);
    try expectCompiledMatch("{src/a.js,b.js}", "lib/a.js", false);
    try expectCompiledBasename("{src/a.js,b.js}", "b.js", false);

    try expectMaxDepth("*.{ts,tsx}", null);
    try expectMaxDepth("{src,lib}/*.zig", 2);
    try expectMaxDepth("a/{b,c/{d,e}}.zig", 3);
    try expectMaxDepth("{src/a.js,b.js}", null);
    try expectMaxDepth("{src,tests}/**/*.zig", null);
    try expectMaxDepth("src/{*,**}/main.zig", null);
    try expectMaxDepth("{/,/}", 1);
}

test "glob pattern prunes root folders whose first segment cannot match" {
    const alloc = std.testing.allocator;
    var circuits = try Pattern.compile(alloc, "*circuits*/**/vercel.json");
    defer circuits.deinit(alloc);
    try std.testing.expect(circuits.canMatchBelowDir("circuits-site"));
    try std.testing.expect(circuits.canMatchBelowDir("my-circuits"));
    try std.testing.expect(!circuits.canMatchBelowDir("Documents"));
    try std.testing.expect(!circuits.canMatchBelowDir("Library"));
    try std.testing.expect(circuits.matchesPath("circuits-site/a/b/vercel.json"));
    try std.testing.expect(!circuits.matchesPath("Documents/a/b/vercel.json"));

    var delorean = try Pattern.compile(alloc, "*delorean*/**/.vercel/project.json");
    defer delorean.deinit(alloc);
    try std.testing.expect(delorean.canMatchBelowDir("delorean-app"));
    try std.testing.expect(!delorean.canMatchBelowDir("circuits-site"));

    var braces = try Pattern.compile(alloc, "{src,tests}/**/*.zig");
    defer braces.deinit(alloc);
    try std.testing.expect(braces.canMatchBelowDir("src"));
    try std.testing.expect(braces.canMatchBelowDir("tests"));
    try std.testing.expect(!braces.canMatchBelowDir("lib"));

    var unanchored = try Pattern.compile(alloc, "*.zig");
    defer unanchored.deinit(alloc);
    try std.testing.expect(unanchored.canMatchBelowDir("anything"));

    var starstar = try Pattern.compile(alloc, "**/*.zig");
    defer starstar.deinit(alloc);
    try std.testing.expect(starstar.canMatchBelowDir("anything"));

    var mixed_braces = try Pattern.compile(alloc, "{src/**,*.md}");
    defer mixed_braces.deinit(alloc);
    try std.testing.expect(mixed_braces.canMatchBelowDir("anything"));

    var one_segment = try Pattern.compileAnchored(alloc, "*.zig");
    defer one_segment.deinit(alloc);
    try std.testing.expect(one_segment.canMatchBelowDir("foo.zig"));
    try std.testing.expect(!one_segment.canMatchBelowDir("src"));
}

test "glob pattern deduplicates identical brace expansions" {
    const alloc = std.testing.allocator;
    var single = try Pattern.compile(alloc, "{a,a}{b,b}");
    defer single.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), single.alternatives.len);
    try std.testing.expectEqualStrings("ab", single.alternatives[0].raw);
    try std.testing.expect(single.matchesPath("ab"));
    try std.testing.expect(!single.matchesPath("aa"));

    var exts = try Pattern.compile(alloc, "*.{ts,ts,tsx}");
    defer exts.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), exts.alternatives.len);
    try std.testing.expect(exts.matchesPath("a.ts"));
    try std.testing.expect(exts.matchesPath("a.tsx"));

    var empty = try Pattern.compile(alloc, "{,}");
    defer empty.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), empty.alternatives.len);
    try std.testing.expectEqualStrings("", empty.alternatives[0].raw);
}

test "glob pattern keeps empty, single-item, and unmatched braces literal and enforces expansion cap" {
    const alloc = std.testing.allocator;
    try expectCompiledMatch("{a}", "{a}", true);
    try expectCompiledMatch("{a}", "a", false);
    try expectCompiledMatch("{}", "{}", true);
    try expectCompiledMatch("{}", "", false);
    try expectCompiledMatch("routes/{id}/{a,b}.ts", "routes/{id}/a.ts", true);
    try expectCompiledMatch("routes/{id}/{a,b}.ts", "routes/{id}/b.ts", true);

    try expectCompiledMatch("foo{a,b", "foo{a,b", true);
    try expectCompiledMatch("foo{a,b", "fooa", false);
    try expectCompiledMatch("foo}bar", "foo}bar", true);
    try expectCompiledMatch("{a,b}}", "{a,b}}", true);
    try expectCompiledMatch("{a,b}}", "a}", false);
    try expectCompiledMatch("{a,b}c{d", "{a,b}c{d", true);
    try expectCompiledMatch("{a,b{c,d}", "{a,b{c,d}", true);
    try expectCompiledMatch("a}b{c,d", "a}b{c,d", true);

    const thirty_two = "{0,1,2,3,4,5,6,7,8,9,a,b,c,d,e,f,g,h,i,j,k,l,m,n,o,p,q,r,s,t,u,v}";
    var at_cap = try Pattern.compile(alloc, thirty_two);
    defer at_cap.deinit(alloc);
    try std.testing.expectEqual(max_brace_expansions, at_cap.alternatives.len);
    try std.testing.expect(at_cap.matchesPath("v"));
    try std.testing.expect(!at_cap.matchesPath(thirty_two));

    var product_at_cap = try Pattern.compile(alloc, "{a,b}{c,d}{e,f}{g,h}{i,j}");
    defer product_at_cap.deinit(alloc);
    try std.testing.expectEqual(max_brace_expansions, product_at_cap.alternatives.len);
    try std.testing.expect(product_at_cap.matchesPath("acegi"));
    try std.testing.expect(product_at_cap.matchesPath("bdfhj"));

    const thirty_three = "{0,1,2,3,4,5,6,7,8,9,a,b,c,d,e,f,g,h,i,j,k,l,m,n,o,p,q,r,s,t,u,v,w}";
    try std.testing.expectError(error.TooManyBraceExpansions, Pattern.compile(alloc, thirty_three));
    try std.testing.expectError(error.TooManyBraceExpansions, Pattern.compile(alloc, "{a,b}{c,d}{e,f}{g,h}{i,j}{k,l}"));

    const too_long_braces = try alloc.alloc(u8, max_pattern_bytes + 1);
    defer alloc.free(too_long_braces);
    @memset(too_long_braces, 'a');
    @memcpy(too_long_braces[0..5], "{a,b}");
    try std.testing.expectError(error.PatternTooLong, Pattern.compile(alloc, too_long_braces));

    // Exact 4096-byte nested braces stay iterative on the heap stack.
    const depth = (max_pattern_bytes - 6) / 2;
    const nested = try alloc.alloc(u8, max_pattern_bytes);
    defer alloc.free(nested);
    @memset(nested[0..depth], '{');
    @memcpy(nested[depth .. depth + 6], "{a,bc}");
    @memset(nested[depth + 6 ..], '}');
    var compiled_nested = try Pattern.compile(alloc, nested);
    defer compiled_nested.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), compiled_nested.alternatives.len);

    const unmatched_nested = try alloc.alloc(u8, max_pattern_bytes);
    defer alloc.free(unmatched_nested);
    @memset(unmatched_nested, '{');
    unmatched_nested[max_pattern_bytes - 2] = ',';
    unmatched_nested[max_pattern_bytes - 1] = '}';
    var compiled_unmatched = try Pattern.compile(alloc, unmatched_nested);
    defer compiled_unmatched.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), compiled_unmatched.alternatives.len);
}

test "glob pattern treats square brackets literally for route paths" {
    try expectCompiledMatch("app/users/[id]/page.tsx", "app/users/[id]/page.tsx", true);
    try expectCompiledMatch("app/users/[id]/page.tsx", "app/users/i/page.tsx", false);
    try expectCompiledMatch("app/users/[id]/page.tsx", "app/users/d/page.tsx", false);
    try expectCompiledMatch("app/docs/[...slug]/page.tsx", "app/docs/[...slug]/page.tsx", true);
    try expectCompiledMatch("app/docs/[...slug]/page.tsx", "app/docs/s/page.tsx", false);
    try expectCompiledMatch("app/docs/[[...slug]]/page.tsx", "app/docs/[[...slug]]/page.tsx", true);
    try expectCompiledMatch("app/docs/[[...slug]]/page.tsx", "app/docs/[s]/page.tsx", false);
    try expectCompiledMatch("app/users/[id]/{page,layout}.tsx", "app/users/[id]/page.tsx", true);
    try expectCompiledMatch("app/users/[id]/{page,layout}.tsx", "app/users/[id]/layout.tsx", true);
    try expectCompiledMatch("app/users/[id]/{page,layout}.tsx", "app/users/i/page.tsx", false);
    // Brackets do not shield braces or commas during brace scanning.
    try expectCompiledMatch("{a[}],b}", "{a[}],b}", true);
    try expectCompiledMatch("{a[}],b}", "b", false);
}

fn expectNoAdjacentDoubleStars(segments: []const []const u8) !void {
    if (segments.len < 2) return;
    for (segments[0 .. segments.len - 1], segments[1..]) |prev, next| {
        try std.testing.expect(!(isDoubleStar(prev) and isDoubleStar(next)));
    }
}

test "glob pattern collapses adjacent double-star segments only" {
    const alloc = std.testing.allocator;

    var trailing = try Pattern.compile(alloc, "**/**");
    defer trailing.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), trailing.segments.len);
    try std.testing.expectEqualStrings("**", trailing.segments[0]);
    try std.testing.expectEqual(@as(?usize, null), trailing.maxDepth());
    try std.testing.expect(trailing.matchesPath(""));
    try std.testing.expect(trailing.matchesPath("a/b"));

    var leading = try Pattern.compile(alloc, "**/**/a");
    defer leading.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), leading.segments.len);
    try std.testing.expectEqualStrings("**", leading.segments[0]);
    try std.testing.expectEqualStrings("a", leading.segments[1]);
    try std.testing.expectEqual(@as(?usize, null), leading.maxDepth());
    try std.testing.expect(leading.matchesPath("a"));
    try std.testing.expect(leading.matchesPath("x/y/a"));
    try std.testing.expect(!leading.matchesPath("b"));

    var repeated = try Pattern.compile(alloc, "src/**/**/**/a");
    defer repeated.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 3), repeated.segments.len);
    try std.testing.expectEqualStrings("src", repeated.segments[0]);
    try std.testing.expectEqualStrings("**", repeated.segments[1]);
    try std.testing.expectEqualStrings("a", repeated.segments[2]);

    var braced = try Pattern.compile(alloc, "{**,src}/**/a");
    defer braced.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), braced.alternatives.len);
    try std.testing.expectEqual(@as(usize, 2), braced.alternatives[0].segments.len);
    try std.testing.expectEqualStrings("**", braced.alternatives[0].segments[0]);
    try std.testing.expectEqualStrings("a", braced.alternatives[0].segments[1]);
    try std.testing.expectEqual(@as(usize, 3), braced.alternatives[1].segments.len);
    try std.testing.expect(braced.matchesPath("a"));
    try std.testing.expect(braced.matchesPath("src/x/a"));

    var empty_separated = try Pattern.compile(alloc, "**//**");
    defer empty_separated.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 3), empty_separated.segments.len);
    try std.testing.expectEqualStrings("**", empty_separated.segments[0]);
    try std.testing.expectEqualStrings("", empty_separated.segments[1]);
    try std.testing.expectEqualStrings("**", empty_separated.segments[2]);
    try std.testing.expect(empty_separated.matchesPath("a//b"));
    try std.testing.expect(!empty_separated.matchesPath("a/b"));
    try std.testing.expect(!empty_separated.matchesPath(""));

    var triple_star = try Pattern.compile(alloc, "***/**");
    defer triple_star.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), triple_star.segments.len);
    try std.testing.expectEqualStrings("***", triple_star.segments[0]);
    try std.testing.expectEqualStrings("**", triple_star.segments[1]);
    try std.testing.expect(triple_star.matchesPath("a"));
    try std.testing.expect(triple_star.matchesPath("a/b"));
    try std.testing.expect(!triple_star.matchesPath(""));

    var embedded = try Pattern.compile(alloc, "a**/**");
    defer embedded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), embedded.segments.len);
    try std.testing.expectEqualStrings("a**", embedded.segments[0]);
    try std.testing.expectEqualStrings("**", embedded.segments[1]);
    try std.testing.expect(embedded.matchesPath("ax/b"));
    try std.testing.expect(!embedded.matchesPath("b/ax"));
}

test "glob pattern strips leading dot-slash segments while staying anchored" {
    const alloc = std.testing.allocator;

    try expectMaxDepth("{././src,lib}/*.ts", 2);
    try expectCompiledMatch("{././src,lib}/*.ts", "src/a.ts", true);
    try expectCompiledMatch("{././src,lib}/*.ts", "lib/b.ts", true);
    try expectCompiledMatch("{././src,lib}/*.ts", "nested/src/a.ts", false);

    try expectMaxDepth("./src/*.ts", 2);
    try expectCompiledMatch("./src/*.ts", "src/a.ts", true);
    try expectCompiledMatch("./src/*.ts", "nested/src/a.ts", false);

    try expectMaxDepth("{./a.ts,b.ts}", null);
    try expectCompiledMatch("{./a.ts,b.ts}", "a.ts", true);
    try expectCompiledMatch("{./a.ts,b.ts}", "nested/a.ts", false);
    try expectCompiledMatch("{./a.ts,b.ts}", "b.ts", true);
    try expectCompiledMatch("{./a.ts,b.ts}", "nested/b.ts", true);

    try expectMaxDepth("{./a.ts,./b.ts}", 1);
    try expectCompiledBasename("{./a.ts,./b.ts}", "a.ts", false);
    try expectCompiledMatch("{./a.ts,./b.ts}", "a.ts", true);
    try expectCompiledMatch("{./a.ts,./b.ts}", "nested/a.ts", false);

    var dot_slash = try Pattern.compile(alloc, "./");
    defer dot_slash.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), dot_slash.segments.len);
    try std.testing.expectEqualStrings(".", dot_slash.segments[0]);
    try std.testing.expectEqual(@as(?usize, 1), dot_slash.maxDepth());
    try std.testing.expect(!dot_slash.matchesPath(""));

    var braced_dot_slash = try Pattern.compile(alloc, "{./,./}");
    defer braced_dot_slash.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), braced_dot_slash.alternatives.len);
    try std.testing.expectEqualStrings("./", braced_dot_slash.alternatives[0].raw);
    try std.testing.expectEqual(@as(usize, 1), braced_dot_slash.alternatives[0].segments.len);
    try std.testing.expectEqualStrings(".", braced_dot_slash.alternatives[0].segments[0]);
    try std.testing.expectEqual(@as(?usize, 1), braced_dot_slash.maxDepth());
    try std.testing.expect(!braced_dot_slash.matchesPath(""));

    var distinct = try Pattern.compile(alloc, "{./a.ts,a.ts}");
    defer distinct.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), distinct.alternatives.len);
    try std.testing.expectEqualStrings("./a.ts", distinct.alternatives[0].raw);
    try std.testing.expectEqualStrings("a.ts", distinct.alternatives[1].raw);

    var dot_empty_brace = try Pattern.compile(alloc, ".{,}/**/*.yml");
    defer dot_empty_brace.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), dot_empty_brace.alternatives.len);
    try std.testing.expectEqualStrings("./**/*.yml", dot_empty_brace.alternatives[0].raw);
    try std.testing.expectEqual(@as(usize, 2), dot_empty_brace.alternatives[0].segments.len);
    try std.testing.expect(dot_empty_brace.matchesPath("src/public/p.yml"));
    try std.testing.expect(dot_empty_brace.matchesPath("p.yml"));
}

fn compileAndDeinitTwice(alloc: Allocator, raw: []const u8) !void {
    var compiled = Pattern.compile(alloc, raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PatternTooLong, error.TooManyBraceExpansions => return,
    };
    compiled.deinit(alloc);
    compiled.deinit(alloc);
}

test "glob pattern cleans up brace expansion allocations on OOM and repeated deinit" {
    const cases = [_][]const u8{
        "src/core/*.zig",
        "*.{js,jsx,ts,tsx}",
        "{src,lib}/**/*.{c,h}",
        "a/{b,c/{d,e}}.zig",
        "{src/a.js,b.js}",
        "{a,a}{b,b}",
        "{,}",
        "{./src,lib}/*.ts",
        "{././src,lib}/*.ts",
        "{./,./}",
        "**/**",
        "{**,src}/**/**/a",
        "{a,b}{c,d}{e,f}{g,h}{i,j}{k,l}",
    };
    for (cases) |raw| {
        try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, compileAndDeinitTwice, .{raw});
    }
}

fn compileAnchoredAndDeinitTwice(alloc: Allocator, raw: []const u8) !void {
    var compiled = Pattern.compileAnchored(alloc, raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PatternTooLong, error.TooManyBraceExpansions => return,
    };
    compiled.deinit(alloc);
    compiled.deinit(alloc);
}

test "glob pattern compileAnchored anchors slash-free patterns and brace alternatives" {
    const alloc = std.testing.allocator;

    {
        var pat = try Pattern.compileAnchored(alloc, "*.zig");
        defer pat.deinit(alloc);
        try std.testing.expect(pat.has_path_separator);
        try std.testing.expect(pat.matchesPath("a.zig"));
        try std.testing.expect(!pat.matchesPath("sub/a.zig"));
        try std.testing.expectEqual(@as(?usize, 1), pat.maxDepth());
        try std.testing.expect(!pat.matchesBasename("a.zig"));
    }

    {
        var pat = try Pattern.compileAnchored(alloc, "**");
        defer pat.deinit(alloc);
        try std.testing.expect(pat.has_path_separator);
        try std.testing.expect(pat.matchesPath("a"));
        try std.testing.expect(pat.matchesPath("a/b"));
        try std.testing.expectEqual(@as(?usize, null), pat.maxDepth());
        try std.testing.expect(!pat.matchesBasename("a"));
    }

    {
        var pat = try Pattern.compileAnchored(alloc, "**foo*");
        defer pat.deinit(alloc);
        try std.testing.expectEqual(@as(?usize, 1), pat.maxDepth());
        try std.testing.expect(pat.matchesPath("xfooy"));
        try std.testing.expect(!pat.matchesPath("sub/xfooy"));
    }

    {
        var pat = try Pattern.compileAnchored(alloc, "{a,b}");
        defer pat.deinit(alloc);
        try std.testing.expect(pat.has_path_separator);
        try std.testing.expectEqual(@as(?usize, 1), pat.maxDepth());
        try std.testing.expect(pat.matchesPath("a"));
        try std.testing.expect(pat.matchesPath("b"));
        try std.testing.expect(!pat.matchesPath("sub/a"));
        try std.testing.expect(!pat.matchesBasename("a"));
    }

    {
        var pat = try Pattern.compileAnchored(alloc, "{a/b,c}");
        defer pat.deinit(alloc);
        try std.testing.expectEqual(@as(?usize, 2), pat.maxDepth());
        for (pat.alternatives) |alt| try std.testing.expect(alt.has_path_separator);
        try std.testing.expect(pat.matchesPath("a/b"));
        try std.testing.expect(pat.matchesPath("c"));
        try std.testing.expect(!pat.matchesPath("sub/c"));
        try std.testing.expect(!pat.matchesPath("sub/a/b"));
    }

    {
        var pat = try Pattern.compileAnchored(alloc, "{./a,b}");
        defer pat.deinit(alloc);
        try std.testing.expectEqual(@as(?usize, 1), pat.maxDepth());
        try std.testing.expect(pat.matchesPath("a"));
        try std.testing.expect(pat.matchesPath("b"));
        try std.testing.expect(!pat.matchesPath("sub/a"));
        try std.testing.expect(!pat.matchesPath("sub/b"));
    }

    {
        var pat = try Pattern.compileAnchored(alloc, "{,}");
        defer pat.deinit(alloc);
        try std.testing.expect(!pat.matchesPath("a"));
    }

    {
        const accepted = try alloc.alloc(u8, max_pattern_bytes);
        defer alloc.free(accepted);
        @memset(accepted, 'a');
        var pat = try Pattern.compileAnchored(alloc, accepted);
        defer pat.deinit(alloc);
        try std.testing.expectEqual(@as(?usize, 1), pat.maxDepth());
        try std.testing.expect(pat.matchesPath(accepted));

        const rejected = try alloc.alloc(u8, max_pattern_bytes + 1);
        defer alloc.free(rejected);
        @memset(rejected, 'a');
        try std.testing.expectError(error.PatternTooLong, Pattern.compileAnchored(alloc, rejected));
    }

    const oom_cases = [_][]const u8{
        "",
        "*.zig",
        "**",
        "{a,b}",
        "{a/b,c}",
        "{./a,b}",
        "{,}",
        "{a,a}{b,b}",
        "{a,b}{c,d}{e,f}{g,h}{i,j}{k,l}",
    };
    for (oom_cases) |raw| {
        try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, compileAnchoredAndDeinitTwice, .{raw});
    }
}

const glob_pattern_compile_buffer_bytes: usize = max_pattern_bytes + 64;

fn fuzzGlobPatternCompile(_: void, smith: *std.testing.Smith) !void {
    const alloc = std.testing.allocator;
    var pattern_buffer: [glob_pattern_compile_buffer_bytes]u8 = undefined;
    var path_buffer: [128]u8 = undefined;
    const pattern = pattern_buffer[0..@intCast(smith.slice(&pattern_buffer))];
    const candidate = path_buffer[0..@intCast(smith.slice(&path_buffer))];

    var compiled = Pattern.compile(alloc, pattern) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.PatternTooLong => {
            try std.testing.expect(pattern.len > max_pattern_bytes);
            return;
        },
        error.TooManyBraceExpansions => {
            try std.testing.expect(pattern.len <= max_pattern_bytes);
            try std.testing.expect(std.mem.findScalar(u8, pattern, '{') != null);
            return;
        },
    };
    defer compiled.deinit(alloc);

    try std.testing.expect(pattern.len <= max_pattern_bytes);
    try std.testing.expect(compiled.alternatives.len <= max_brace_expansions);
    try std.testing.expectEqual(std.mem.findScalar(u8, pattern, '/') != null, compiled.has_path_separator);
    try expectNoAdjacentDoubleStars(compiled.segments);
    for (compiled.alternatives, 0..) |alt, i| {
        try std.testing.expect(alt.raw.len <= pattern.len);
        try std.testing.expectEqual(std.mem.findScalar(u8, alt.raw, '/') != null, alt.has_path_separator);
        try expectNoAdjacentDoubleStars(alt.segments);
        for (compiled.alternatives[i + 1 ..]) |other| {
            try std.testing.expect(!std.mem.eql(u8, alt.raw, other.raw));
        }
    }

    _ = compiled.maxDepth();
    try std.testing.expectEqual(compiled.matchesPath(candidate), compiled.matchesPath(candidate));
    if (compiled.has_path_separator) {
        try std.testing.expect(!compiled.matchesBasename(candidate));
    } else {
        try std.testing.expectEqual(compiled.matchesBasename("a.zig"), compiled.matchesPath("dir/a.zig"));
    }
    for ([_][]const u8{ "", "a", "src/main.zig", "app/users/[id]/page.tsx", ".github/ci.yml" }) |sample| {
        try std.testing.expectEqual(compiled.matchesPath(sample), compiled.matchesPath(sample));
    }

    var anchored = try Pattern.compileAnchored(alloc, pattern);
    defer anchored.deinit(alloc);

    try std.testing.expect(anchored.has_path_separator);
    try std.testing.expectEqual(compiled.alternatives.len, anchored.alternatives.len);
    try expectNoAdjacentDoubleStars(anchored.segments);
    for (anchored.alternatives) |alt| {
        try std.testing.expect(alt.has_path_separator);
        try expectNoAdjacentDoubleStars(alt.segments);
    }
    _ = anchored.maxDepth();
    try std.testing.expect(!anchored.matchesBasename(candidate));
    try std.testing.expectEqual(anchored.matchesPath(candidate), anchored.matchesPath(candidate));
    for ([_][]const u8{ "", "a", "src/main.zig", "app/users/[id]/page.tsx", ".github/ci.yml" }) |sample| {
        try std.testing.expectEqual(anchored.matchesPath(sample), anchored.matchesPath(sample));
    }
}

test "a glob pattern compiles or is refused, and a compiled pattern stays bounded and matches short paths for fuzzed bytes" {
    const fuzz_seed = @import("fuzz_seed");
    const tails: []const []const fuzz_seed.Read = &.{
        &.{},
        &.{.{ .bytes = "src/main.zig" }},
        &.{.{ .bytes = "app/users/[id]/page.tsx" }},
    };
    const seeds = fuzz_seed.slicesThen(.{
        "",
        "*.{ts,tsx}",
        "{src,tests}/**/*.zig",
        "{a,{b,c}}",
        "{a,a}{b,b}",
        "{,}",
        "foo{a,b",
        "app/users/[id]/page.tsx",
        "{a,b}{c,d}{e,f}{g,h}{i,j}{k,l}",
    }, tails);
    try fuzz_seed.expectSeedsReadWhole({}, fuzzGlobPatternCompile, &seeds);
    try std.testing.fuzz({}, fuzzGlobPatternCompile, .{
        .corpus = &(seeds ++ @import("fuzz_corpus").glob_pattern_compile.*),
    });
}

test "every saved input of the glob_pattern_compile fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").glob_pattern_compile, glob_pattern_compile_buffer_bytes);
}
