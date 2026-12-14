//! How a control file differs from the state the person last accepted, as a `plan.Change`. Pure: entries in.

const std = @import("std");
const items = @import("items.zig");
const keys = @import("keys.zig");
const narrows = @import("narrows.zig");
const observe = @import("observe.zig");
const plan = @import("plan.zig");

const Entry = observe.Entry;

pub const Result = struct {
    change: plan.Change,
    /// For a settings file: the guarded keys that differ, for the notice. Memory belongs to the caller's arena.
    changed_keys: []const []const u8 = &.{},
};

pub fn change(arena: std.mem.Allocator, item: items.Item, accepted: []const Entry, now: []const Entry) std.mem.Allocator.Error!Result {
    if (observe.sameContent(accepted, now)) return .{ .change = .none };
    const result: Result = switch (items.spec(item).kind) {
        .whole_file => .{ .change = try wholeChange(arena, item, accepted, now) },
        .keys => try keysChange(arena, item, accepted, now),
        .agents => .{ .change = if (onlyRemoved(accepted, now)) .narrows else .widens },
        .mods => .{ .change = if (modsOnlyTurnedOff(accepted, now)) .narrows else .widens },
    };
    // A mode the person did not accept widens whatever the text says (`observe.modeWidens`).
    if (observe.modeWidened(accepted, now)) return .{ .change = .widens, .changed_keys = result.changed_keys };
    return result;
}

/// The bytes of a single regular file, null when there is no file, or error.NotAFile for a link or anything else.
fn fileOf(entries: []const Entry) error{NotAFile}!?[]const u8 {
    if (entries.len == 0) return null;
    if (entries.len != 1 or entries[0].kind != .file) return error.NotAFile;
    return entries[0].bytes;
}

fn wholeChange(arena: std.mem.Allocator, item: items.Item, accepted: []const Entry, now: []const Entry) std.mem.Allocator.Error!plan.Change {
    const before = fileOf(accepted) catch return .widens;
    const after = fileOf(now) catch return .widens;
    return narrows.classifyWhole(arena, item, before, after);
}

fn keysChange(arena: std.mem.Allocator, item: items.Item, accepted: []const Entry, now: []const Entry) std.mem.Allocator.Error!Result {
    const before = fileOf(accepted) catch return .{ .change = .widens };
    const after = fileOf(now) catch return .{ .change = .widens };
    const old = try keys.extract(arena, item, before);
    const new = try keys.extract(arena, item, after);
    const old_entries = entriesOrEmpty(old) orelse return rawChange(before, after);
    const new_entries = entriesOrEmpty(new) orelse return rawChange(before, after);
    return .{
        .change = try narrows.classifyKeys(arena, old_entries, new_entries),
        .changed_keys = try changedKeyNames(arena, old_entries, new_entries),
    };
}

fn entriesOrEmpty(extracted: keys.Extracted) ?[]const keys.Entry {
    return switch (extracted) {
        .absent => &.{},
        .unreadable => null,
        .entries => |entries| entries,
    };
}

fn rawChange(before: ?[]const u8, after: ?[]const u8) Result {
    return .{ .change = if (narrows.optionalBytesEql(before, after)) .none else .widens };
}

/// The guarded key names that differ, each once, in the list's order.
fn changedKeyNames(arena: std.mem.Allocator, old: []const keys.Entry, new: []const keys.Entry) std.mem.Allocator.Error![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for (items.guarded_settings_keys) |key| {
        if (keyDiffers(old, new, key) or keyDiffers(new, old, key)) try names.append(arena, key);
    }
    return names.items;
}

fn keyDiffers(a: []const keys.Entry, b: []const keys.Entry, key: []const u8) bool {
    for (a) |entry| {
        if (!std.mem.eql(u8, entry.key, key)) continue;
        const other = keys.find(b, entry.workspace, key) orelse return true;
        if (!std.mem.eql(u8, other.value, entry.value)) return true;
    }
    return false;
}

fn findEntry(entries: []const Entry, rel: []const u8) ?Entry {
    for (entries) |entry| {
        if (std.mem.eql(u8, entry.rel, rel)) return entry;
    }
    return null;
}

fn sameEntry(a: Entry, b: Entry) bool {
    return a.kind == b.kind and std.mem.eql(u8, a.bytes, b.bytes);
}

/// Whether `now` only lost entries of `accepted`, each kept one unchanged.
fn onlyRemoved(accepted: []const Entry, now: []const Entry) bool {
    for (now) |entry| {
        const before = findEntry(accepted, entry.rel) orelse return false;
        if (!sameEntry(before, entry)) return false;
    }
    return true;
}

const off_suffix = ".off";

/// Whether the mod links only lost entries or turned an enabled mod off (`<name>` became `<name>.off` with the same
/// target).
fn modsOnlyTurnedOff(accepted: []const Entry, now: []const Entry) bool {
    for (now) |entry| {
        if (findEntry(accepted, entry.rel)) |before| {
            if (sameEntry(before, entry)) continue;
            return false;
        }
        if (!std.mem.endsWith(u8, entry.rel, off_suffix)) return false;
        const enabled = findEntry(accepted, entry.rel[0 .. entry.rel.len - off_suffix.len]) orelse return false;
        if (!sameEntry(enabled, entry)) return false;
    }
    return true;
}

/// The mod names whose links or trees differ from the accepted ones: these are held. Memory belongs to `arena`.
pub fn changedMods(arena: std.mem.Allocator, accepted: []const Entry, now: []const Entry) std.mem.Allocator.Error![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for (now) |entry| {
        const before = findEntry(accepted, entry.rel);
        if (before != null and sameEntry(before.?, entry)) continue;
        const name = if (std.mem.endsWith(u8, entry.rel, off_suffix)) entry.rel[0 .. entry.rel.len - off_suffix.len] else entry.rel;
        try names.append(arena, name);
    }
    return names.items;
}

const testing = std.testing;
const zero_stat: observe.StatKey = .{ .inode = 0, .size = 0, .mtime = .{ .nanoseconds = 0 }, .ctime = .{ .nanoseconds = 0 }, .kind = .file };

fn file(rel: []const u8, bytes: []const u8) Entry {
    return .{ .rel = rel, .kind = .file, .bytes = bytes, .stat = zero_stat };
}

fn link(rel: []const u8, target: []const u8) Entry {
    return .{ .rel = rel, .kind = .link, .bytes = target, .stat = zero_stat };
}

test "a settings file whose guarded keys did not change is no change, and the changed keys are named" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before = [_]Entry{file("", "{\"theme\":\"dark\",\"permission_mode\":\"auto\"}")};
    const theme = [_]Entry{file("", "{\"theme\":\"light\",\"permission_mode\":\"auto\"}")};
    const wider = [_]Entry{file("", "{\"theme\":\"light\",\"permission_mode\":\"full-access\",\"experimental\":{\"hooks\":true}}")};
    try testing.expectEqual(plan.Change.none, (try change(arena, .settings, &before, &theme)).change);
    const result = try change(arena, .settings, &before, &wider);
    try testing.expectEqual(plan.Change.widens, result.change);
    try testing.expectEqual(@as(usize, 2), result.changed_keys.len);
    try testing.expectEqualStrings("permission_mode", result.changed_keys[0]);
    try testing.expectEqualStrings("experimental", result.changed_keys[1]);
}

test "a link where a control file belongs always widens" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before = [_]Entry{file("", "{}")};
    const swapped = [_]Entry{link("", "/w/trust.json")};
    try testing.expectEqual(plan.Change.widens, (try change(arena, .hooks_trust, &before, &swapped)).change);
    try testing.expectEqual(plan.Change.widens, (try change(arena, .settings, &before, &swapped)).change);
}

test "a removed profile narrows, a new or edited one widens" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const two = [_]Entry{ file("a/profile.json", "{}"), file("b/profile.json", "{}") };
    const one = [_]Entry{file("a/profile.json", "{}")};
    const edited = [_]Entry{file("a/profile.json", "{\"permission_mode\":\"full-access\"}")};
    try testing.expectEqual(plan.Change.narrows, (try change(arena, .agents, &two, &one)).change);
    try testing.expectEqual(plan.Change.widens, (try change(arena, .agents, &one, &two)).change);
    try testing.expectEqual(plan.Change.widens, (try change(arena, .agents, &one, &edited)).change);
}

test "a mod turned off narrows, a new mod widens and is named" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const on = [_]Entry{link("docs", ".store/docs-0123456789abcdef")};
    const off = [_]Entry{link("docs.off", ".store/docs-0123456789abcdef")};
    const added = [_]Entry{ link("docs", ".store/docs-0123456789abcdef"), link("evil", ".store/evil-0123456789abcdef") };
    try testing.expectEqual(plan.Change.narrows, (try change(arena, .mods, &on, &off)).change);
    try testing.expectEqual(plan.Change.widens, (try change(arena, .mods, &on, &added)).change);
    const names = try changedMods(arena, &on, &added);
    try testing.expectEqual(@as(usize, 1), names.len);
    try testing.expectEqualStrings("evil", names[0]);
}

test "a control file whose mode gives it up widens; one whose mode only takes access away is no change" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bytes = "{\"permission_mode\":\"auto\"}";
    var accepted = [_]Entry{file("", bytes)};
    accepted[0].mode = 0o644;
    var now = [_]Entry{file("", bytes)};
    // Lost the owner's read, or gained a bit: write for the group or others, an exec bit, a set-id bit.
    for ([_]u32{ 0o000, 0o244, 0o666, 0o664, 0o646, 0o4666, 0o744, 0o655, 0o2644 }) |mode| {
        now[0].mode = mode;
        try testing.expectEqual(plan.Change.widens, (try change(arena, .settings, &accepted, &now)).change);
        try testing.expectEqual(plan.Change.widens, (try change(arena, .hooks_trust, &accepted, &now)).change);
    }
    // Only takes access away: taken as it is, with no question.
    for ([_]u32{ 0o600, 0o400, 0o444, 0o640 }) |mode| {
        now[0].mode = mode;
        try testing.expectEqual(plan.Change.none, (try change(arena, .settings, &accepted, &now)).change);
    }
    // A mode that widens wins over text that narrows.
    now[0] = file("", "{\"permission_mode\":\"ask\"}");
    now[0].mode = 0o666;
    try testing.expectEqual(plan.Change.widens, (try change(arena, .settings, &accepted, &now)).change);
    // An agent profile's file is judged the same way: a mode it was not given widens, and its bytes alone do not.
    var profile_before = [_]Entry{file("x/profile.json", "{}")};
    profile_before[0].mode = 0o640;
    var profile_now = [_]Entry{file("x/profile.json", "{}")};
    profile_now[0].mode = 0o666;
    try testing.expectEqual(plan.Change.widens, (try change(arena, .agents, &profile_before, &profile_now)).change);
    profile_now[0].mode = 0o600;
    try testing.expectEqual(plan.Change.narrows, (try change(arena, .agents, &profile_before, &profile_now)).change);
    // A record from before fx kept modes leaves the mode unjudged.
    accepted[0].mode = null;
    now[0] = file("", bytes);
    now[0].mode = 0o666;
    try testing.expectEqual(plan.Change.none, (try change(arena, .settings, &accepted, &now)).change);
}
