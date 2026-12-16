//! The AI Gateway provider routing list (`provider_order`): which provider
//! slugs it takes, and the one parser of its comma-separated text, which
//! `--provider-order` and `FX_PROVIDER_ORDER` use. Settings files hold the
//! same list as a JSON array, which `checkJson` checks.

const std = @import("std");
const testing_allocator = @import("testing_allocator.zig");

pub const max_entries: usize = 8;
pub const max_slug_bytes: usize = 64;

/// What a list takes, in the words every refusal of one uses.
const slugs_rule = std.fmt.comptimePrint("provider slugs (letters, digits, '-'), at most {d}, with no repeats", .{max_entries});
/// What the text form takes.
pub const text_rule = "comma-separated " ++ slugs_rule;

const whitespace = " \t\r\n";

/// A slug is the gateway's provider identifier, such as `anthropic`,
/// `bedrock`, or `vertexAnthropic`; case matters.
fn validSlug(slug: []const u8) bool {
    if (slug.len == 0 or slug.len > max_slug_bytes) return false;
    if (!std.ascii.isAlphanumeric(slug[0])) return false;
    for (slug) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-') return false;
    }
    return true;
}

/// Whether fx can send `slugs` as a routing list: each a valid slug, at most
/// `max_entries`, and none twice. An empty list clears an inherited one.
fn check(slugs: []const []const u8) bool {
    if (slugs.len > max_entries) return false;
    for (slugs, 0..) |slug, index| {
        if (!validSlug(slug)) return false;
        for (slugs[0..index]) |previous| {
            if (std.mem.eql(u8, previous, slug)) return false;
        }
    }
    return true;
}

/// Whether a settings file's `provider_order` value is a JSON array of
/// strings that `check` takes.
pub fn checkJson(value: std.json.Value) bool {
    if (value != .array or value.array.items.len > max_entries) return false;
    var slugs: [max_entries][]const u8 = undefined;
    for (value.array.items, 0..) |item, index| {
        if (item != .string) return false;
        slugs[index] = item.string;
    }
    return check(slugs[0..value.array.items.len]);
}

pub const Parsed = union(enum) {
    /// The text is blank, so it names no list.
    unset,
    /// Owned by the caller; free it with `free`.
    list: [][]const u8,
    /// Text fx cannot use, such as a bad slug or commas with no slug.
    invalid,
};

/// Parses "azure, anthropic" into its slugs, trimmed. Empty pieces between
/// commas are skipped, but text with no slug at all, such as ",", is invalid:
/// under `provider_strict` it would send requests with no restriction.
/// Checks every slug before it copies one.
pub fn parse(alloc: std.mem.Allocator, raw: []const u8) error{OutOfMemory}!Parsed {
    if (std.mem.trim(u8, raw, whitespace).len == 0) return .unset;
    var slugs: [max_entries][]const u8 = undefined;
    var count: usize = 0;
    var pieces = std.mem.tokenizeScalar(u8, raw, ',');
    while (pieces.next()) |piece| {
        const slug = std.mem.trim(u8, piece, whitespace);
        if (slug.len == 0) continue;
        if (count == max_entries) return .invalid;
        slugs[count] = slug;
        count += 1;
    }
    if (count == 0 or !check(slugs[0..count])) return .invalid;

    const list = try alloc.alloc([]const u8, count);
    var filled: usize = 0;
    errdefer {
        for (list[0..filled]) |slug| alloc.free(slug);
        alloc.free(list);
    }
    for (slugs[0..count]) |slug| {
        list[filled] = try alloc.dupe(u8, slug);
        filled += 1;
    }
    return .{ .list = list };
}

pub fn free(alloc: std.mem.Allocator, list: []const []const u8) void {
    for (list) |slug| alloc.free(slug);
    alloc.free(list);
}

test "parse trims slugs, skips empty pieces, and keeps case" {
    const alloc = std.testing.allocator;
    const parsed = try parse(alloc, " azure, anthropic ,,vertexAnthropic");
    defer free(alloc, parsed.list);
    try std.testing.expectEqual(@as(usize, 3), parsed.list.len);
    try std.testing.expectEqualStrings("azure", parsed.list[0]);
    try std.testing.expectEqualStrings("anthropic", parsed.list[1]);
    try std.testing.expectEqualStrings("vertexAnthropic", parsed.list[2]);
}

test "parse names blank text unset and commas with no slug invalid" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "", "  ", " \t\r\n" }) |raw| {
        try std.testing.expect((try parse(alloc, raw)) == .unset);
    }
    for ([_][]const u8{ ",", ",,,", " , , " }) |raw| {
        try std.testing.expect((try parse(alloc, raw)) == .invalid);
    }
}

test "parse refuses a bad slug, a repeat, and more than max_entries" {
    const alloc = std.testing.allocator;
    const long_slug: [max_slug_bytes + 1]u8 = @splat('a');
    for ([_][]const u8{ "azure,Bad Slug", "azure,azure", "-azure", "a,b,c,d,e,f,g,h,i", &long_slug }) |raw| {
        try std.testing.expect((try parse(alloc, raw)) == .invalid);
    }
    const eight = try parse(alloc, "a,b,c,d,e,f,g,h");
    defer free(alloc, eight.list);
    try std.testing.expectEqual(max_entries, eight.list.len);
}

test "parse takes a slug of max_slug_bytes" {
    const alloc = std.testing.allocator;
    const longest: [max_slug_bytes]u8 = @splat('a');
    const parsed = try parse(alloc, &longest);
    try std.testing.expect(parsed == .list);
    defer free(alloc, parsed.list);
    try std.testing.expectEqualStrings(&longest, parsed.list[0]);
}

fn parseForAllocationFailures(alloc: std.mem.Allocator) !void {
    const parsed = try parse(alloc, "azure,anthropic");
    free(alloc, parsed.list);
}

test "parse returns OutOfMemory, not invalid, when a copy fails" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, parseForAllocationFailures, .{});
}

test "checkJson takes the list check settings files use" {
    const alloc = std.testing.allocator;
    for ([_]struct { json: []const u8, ok: bool }{
        .{ .json = "[]", .ok = true },
        .{ .json = "[\"azure\",\"anthropic\"]", .ok = true },
        .{ .json = "[\"azure\",\"azure\"]", .ok = false },
        .{ .json = "[\"a\",\"b\",\"c\",\"d\",\"e\",\"f\",\"g\",\"h\",\"i\"]", .ok = false },
        .{ .json = "[\"Bad Slug\"]", .ok = false },
        .{ .json = "[1]", .ok = false },
        .{ .json = "\"azure\"", .ok = false },
    }) |case| {
        var value = try std.json.parseFromSlice(std.json.Value, alloc, case.json, .{});
        defer value.deinit();
        try std.testing.expectEqual(case.ok, checkJson(value.value));
    }
}

/// The most bytes of text the fuzz target reads: room for more than
/// `max_entries` slugs of `max_slug_bytes` each.
const fuzz_text_bytes = 1024;

const Verdict = enum { unset, list, invalid };

/// What `parse` decides for a text, worked out a second way for the fuzz
/// target. A piece is the text between two commas, or a comma and an end,
/// less the white space at its ends.
const Reference = struct {
    verdict: Verdict,
    /// The pieces that are not empty, up to one past `max_entries`.
    pieces: [max_entries + 1][]const u8 = undefined,
    count: usize = 0,
};

fn isWhiteSpace(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\r' or byte == '\n';
}

fn isSlugByte(byte: u8) bool {
    return (byte >= 'a' and byte <= 'z') or (byte >= 'A' and byte <= 'Z') or (byte >= '0' and byte <= '9') or byte == '-';
}

/// Text of white space alone names no list. Other text is a list when it has
/// one to `max_entries` pieces, each a slug of at most `max_slug_bytes` that
/// does not start with '-', and no piece twice; else it is invalid.
fn referenceParse(raw: []const u8) Reference {
    var result: Reference = .{ .verdict = .unset };
    for (raw) |byte| {
        if (!isWhiteSpace(byte)) break;
    } else return result;
    var piece_start: usize = 0;
    for (0..raw.len + 1) |index| {
        if (index < raw.len and raw[index] != ',') continue;
        var first = piece_start;
        var end = index;
        piece_start = index + 1;
        while (first < end and isWhiteSpace(raw[first])) first += 1;
        while (end > first and isWhiteSpace(raw[end - 1])) end -= 1;
        if (end == first) continue;
        if (result.count == result.pieces.len) break;
        result.pieces[result.count] = raw[first..end];
        result.count += 1;
    }
    result.verdict = if (referenceTakes(result.pieces[0..result.count])) .list else .invalid;
    return result;
}

fn referenceTakes(pieces: []const []const u8) bool {
    if (pieces.len == 0 or pieces.len > max_entries) return false;
    for (pieces, 0..) |piece, index| {
        if (piece.len > max_slug_bytes or piece[0] == '-') return false;
        for (piece) |byte| if (!isSlugByte(byte)) return false;
        for (pieces[index + 1 ..]) |later| if (std.mem.eql(u8, piece, later)) return false;
    }
    return true;
}

/// Fuzzed text: `parse` decides what `referenceParse` decides and keeps the
/// same slugs, a list it takes parses back the same from its slugs joined
/// again, and `checkJson` takes the pieces as a settings-file array exactly
/// when `parse` takes the text.
fn fuzzParse(_: void, smith: *std.testing.Smith) !void {
    const alloc = std.testing.allocator;
    var buffer: [fuzz_text_bytes]u8 = undefined;
    const raw = buffer[0..smith.slice(&buffer)];
    const want = referenceParse(raw);
    const parsed = try parse(alloc, raw);
    const got: Verdict = switch (parsed) {
        .unset => .unset,
        .list => .list,
        .invalid => .invalid,
    };
    try std.testing.expectEqual(want.verdict, got);
    if (parsed == .list) {
        defer free(alloc, parsed.list);
        try std.testing.expectEqual(want.count, parsed.list.len);
        for (want.pieces[0..want.count], parsed.list) |piece, slug| try std.testing.expectEqualStrings(piece, slug);
        const joined = try std.mem.join(alloc, " ,\t", parsed.list);
        defer alloc.free(joined);
        const again = try parse(alloc, joined);
        try std.testing.expect(again == .list);
        defer free(alloc, again.list);
        try std.testing.expectEqual(parsed.list.len, again.list.len);
        for (parsed.list, again.list) |slug, back| try std.testing.expectEqualStrings(slug, back);
    }
    if (want.count == 0) return;
    var array: std.json.Array = .init(alloc);
    defer array.deinit();
    for (want.pieces[0..want.count]) |piece| try array.append(.{ .string = piece });
    try std.testing.expectEqual(want.verdict == .list, checkJson(.{ .array = array }));
}

test "provider_order parse decides what its rule decides on fuzzed text, and a list it takes reads back the same" {
    const fuzz_seed = @import("fuzz_seed");
    const longest: [max_slug_bytes]u8 = @splat('a');
    const too_long: [max_slug_bytes + 1]u8 = @splat('a');
    const seeds = fuzz_seed.slices(.{
        "",
        " \t\r\n",
        ",",
        " , , ",
        "azure",
        " azure, anthropic ,,vertexAnthropic",
        "azure,\tanthropic\r\n",
        // Case matters, so these are two slugs.
        "azure,Azure",
        "azure,azure",
        "a,b,c,d,e,f,g,h",
        "a,b,c,d,e,f,g,h,i",
        "a,b,c,d,e,f,g,h,,,",
        "-azure",
        "azure-",
        "Bad Slug",
        "azure,\xff",
        "azure\x00",
        &longest,
        &too_long,
        longest ++ "," ++ too_long,
    });
    try fuzz_seed.expectSeedsReadWhole({}, fuzzParse, &seeds);
    try std.testing.fuzz({}, fuzzParse, .{ .corpus = &(seeds ++ @import("fuzz_corpus").provider_order_text.*) });
}

test "every saved input of the provider_order_text fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").provider_order_text, fuzz_text_bytes);
}
