//! The AI Gateway provider routing list (`provider_order`): which provider
//! slugs it takes, and the one parser of its comma-separated text, which
//! `--provider-order` and `FX_PROVIDER_ORDER` use. Settings files hold the
//! same list as a JSON array, which `checkJson` checks.

const std = @import("std");
const testing_allocator = @import("testing_allocator.zig");

pub const max_entries: usize = 8;
pub const max_slug_bytes: usize = 64;

/// What a list takes, in the words every refusal of one uses.
pub const slugs_rule = std.fmt.comptimePrint("provider slugs (letters, digits, '-'), at most {d}, with no repeats", .{max_entries});
/// What the text form takes.
pub const text_rule = "comma-separated " ++ slugs_rule;

const whitespace = " \t\r\n";

/// A slug is the gateway's provider identifier, such as `anthropic`,
/// `bedrock`, or `vertexAnthropic`; case matters.
pub fn validSlug(slug: []const u8) bool {
    if (slug.len == 0 or slug.len > max_slug_bytes) return false;
    if (!std.ascii.isAlphanumeric(slug[0])) return false;
    for (slug) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-') return false;
    }
    return true;
}

/// Whether fx can send `slugs` as a routing list: each a valid slug, at most
/// `max_entries`, and none twice. An empty list clears an inherited one.
pub fn check(slugs: []const []const u8) bool {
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
