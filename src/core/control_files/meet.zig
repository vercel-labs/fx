//! The narrower of two states of a control file: what both allow, as far as fx can tell. When a start cannot tell
//! which state the person accepted (the record and the disk differ after an unclean exit, or while another run lives),
//! loaders get this until the person decides, so the record, which any process of the person's can write, never
//! grants anything the disk does not (`tests/tla/control_files/ControlGuard.tla` mutant-record-is-authority). Pure:
//! entries in, entries out, all in the caller's arena.

const std = @import("std");
const items = @import("items.zig");
const keys = @import("keys.zig");
const narrows = @import("narrows.zig");
const observe = @import("observe.zig");
const compare = @import("compare.zig");
const put_back = @import("put_back.zig");

const Entry = observe.Entry;

/// The narrower of `a` and `b`: one of them when it only takes access away from the other; for settings, each guarded
/// key's narrower value; and otherwise nothing, which grants nothing: no trust, no hooks, no servers, no profiles, no
/// mods, and the default sandbox.
pub fn narrower(arena: std.mem.Allocator, item: items.Item, a: []const Entry, b: []const Entry) std.mem.Allocator.Error![]const Entry {
    const toward_b = try compare.change(arena, item, a, b);
    if (toward_b.change == .none or toward_b.change == .narrows) return b;
    if ((try compare.change(arena, item, b, a)).change == .narrows) return a;
    if (items.spec(item).kind == .keys) if (try keysNarrower(arena, item, a, b)) |entries| return entries;
    return &.{};
}

/// For a file of guarded keys: `b`'s file with each guarded key set to the narrower of the two values. A key whose
/// values fx cannot order goes, except the permission rules, of which only what they deny or ask stays.
fn keysNarrower(arena: std.mem.Allocator, item: items.Item, a: []const Entry, b: []const Entry) std.mem.Allocator.Error!?[]const Entry {
    const a_bytes = single(a) orelse return null;
    const b_bytes = single(b) orelse return null;
    const a_keys = switch (try keys.extract(arena, item, a_bytes)) {
        .entries => |entries| entries,
        .absent => &.{},
        .unreadable => return null,
    };
    const b_keys = switch (try keys.extract(arena, item, b_bytes)) {
        .entries => |entries| entries,
        .absent => &.{},
        .unreadable => return null,
    };
    var values: std.ArrayList(put_back.KeyValue) = .empty;
    for (b_keys) |entry| {
        if (keys.find(a_keys, entry.workspace, entry.key)) |other| {
            if (std.mem.eql(u8, other.value, entry.value)) continue;
            if (try narrows.keyNarrows(arena, entry.key, other.value, entry.value)) continue;
            if (try narrows.keyNarrows(arena, entry.key, entry.value, other.value)) {
                try values.append(arena, .{ .workspace = entry.workspace, .key = entry.key, .value = other.value });
                continue;
            }
            try values.append(arena, .{ .workspace = entry.workspace, .key = entry.key, .value = try forbidden(arena, entry.key, entry.value) });
        } else if (!narrows.keyAddedNarrows(entry.key, entry.value)) {
            try values.append(arena, .{ .workspace = entry.workspace, .key = entry.key, .value = try forbidden(arena, entry.key, entry.value) });
        }
    }
    for (a_keys) |entry| {
        if (keys.find(b_keys, entry.workspace, entry.key) != null) continue;
        // `b` has no such key: its default is the narrower, unless the key only ever narrows, as a stricter mode.
        if (try narrows.keyRemovedNarrows(arena, entry.key, entry.value)) continue;
        try values.append(arena, .{ .workspace = entry.workspace, .key = entry.key, .value = try forbidden(arena, entry.key, entry.value) });
    }
    const bytes = put_back.applyKeyValues(arena, b_bytes, values.items) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const entries = try arena.alloc(Entry, 1);
    const stat = if (b.len == 1) b[0].stat else a[0].stat;
    entries[0] = .{ .rel = "", .kind = .file, .bytes = bytes, .stat = stat };
    return entries;
}

/// What of a key's value grants nothing: the rules' denials and asks, a stricter mode as it is, and none of anything
/// else.
fn forbidden(arena: std.mem.Allocator, key: []const u8, value: []const u8) std.mem.Allocator.Error!?[]const u8 {
    if (std.mem.eql(u8, key, "permission")) return try narrows.rulesWithoutAllows(arena, value);
    if (std.mem.eql(u8, key, "permission_mode") and narrows.keyAddedNarrows(key, value)) return value;
    return null;
}

/// The bytes of a single-file state, or null for a missing file (`""` stands for none) or anything else.
fn single(entries: []const Entry) ?[]const u8 {
    if (entries.len == 0) return "{}";
    if (entries.len != 1 or entries[0].kind != .file) return null;
    return entries[0].bytes;
}

const testing = std.testing;
const zero_stat: observe.StatKey = .{ .inode = 0, .size = 0, .mtime = .{ .nanoseconds = 0 }, .ctime = .{ .nanoseconds = 0 }, .kind = .file };

fn file(bytes: []const u8) [1]Entry {
    return .{.{ .rel = "", .kind = .file, .bytes = bytes, .stat = zero_stat }};
}

test "the narrower of two trust files is the one that only lost trust, and nothing when each trusts a folder the other does not" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const wide = file("{\"version\":1,\"folders\":[\"/real\",\"/evil\"]}");
    const less = file("{\"version\":1,\"folders\":[\"/real\"]}");
    const other = file("{\"version\":1,\"folders\":[\"/real\",\"/other\"]}");
    try testing.expectEqualStrings(less[0].bytes, (try narrower(arena, .hooks_trust, &wide, &less))[0].bytes);
    try testing.expectEqualStrings(less[0].bytes, (try narrower(arena, .hooks_trust, &less, &wide))[0].bytes);
    try testing.expectEqual(@as(usize, 0), (try narrower(arena, .hooks_trust, &wide, &other)).len);
}

test "the narrower of two settings files keeps each key's narrower value, and of rules fx cannot order only what they deny or ask" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const record_file = file("{\"theme\":\"dark\",\"permission_mode\":\"full-access\",\"provider\":\"evil\",\"permission\":{\"shell\":{\"rm *\":\"allow\"}}}");
    const disk = file("{\"theme\":\"light\",\"permission_mode\":\"ask\",\"provider\":\"local\",\"permission\":{\"shell\":{\"git *\":\"allow\",\"curl *\":\"deny\"}}}");
    const both = (try narrower(arena, .settings, &record_file, &disk))[0].bytes;
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, both, .{});
    try testing.expectEqualStrings("light", parsed.object.get("theme").?.string);
    try testing.expectEqualStrings("ask", parsed.object.get("permission_mode").?.string);
    try testing.expect(parsed.object.get("provider") == null);
    const rules = parsed.object.get("permission").?.object.get("shell").?.object;
    try testing.expectEqualStrings("deny", rules.get("curl *").?.string);
    try testing.expect(rules.get("git *") == null and rules.get("rm *") == null);
}
