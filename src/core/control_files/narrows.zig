//! Whether a change to a control file only takes access away. Anything fx cannot read, or does not know, widens:
//! the guard then asks or puts it back. Pure: values in, a `plan.Change` out.

const std = @import("std");
const items = @import("items.zig");
const keys = @import("keys.zig");
const plan = @import("plan.zig");

const Value = std.json.Value;

/// The change between the accepted guarded entries and the ones the file holds now.
pub fn classifyKeys(arena: std.mem.Allocator, old: []const keys.Entry, new: []const keys.Entry) std.mem.Allocator.Error!plan.Change {
    if (keys.sameEntries(old, new)) return .none;
    for (new) |entry| {
        const before = keys.find(old, entry.workspace, entry.key);
        if (before) |accepted| {
            if (std.mem.eql(u8, accepted.value, entry.value)) continue;
            if (!try keyNarrows(arena, entry.key, accepted.value, entry.value)) return .widens;
        } else if (!keyAddedNarrows(entry.key, entry.value)) return .widens;
    }
    for (old) |entry| {
        if (keys.find(new, entry.workspace, entry.key) != null) continue;
        if (!try keyRemovedNarrows(arena, entry.key, entry.value)) return .widens;
    }
    return .narrows;
}

pub fn keyAddedNarrows(key: []const u8, value: []const u8) bool {
    if (std.mem.eql(u8, key, "permission_mode")) return std.mem.eql(u8, value, "\"ask\"");
    if (std.mem.eql(u8, key, "enableAllProjectMcpServers") or std.mem.eql(u8, key, "yolo_acknowledged")) return std.mem.eql(u8, value, "false");
    return std.mem.eql(u8, key, "disabledMcpjsonServers");
}

pub fn keyRemovedNarrows(arena: std.mem.Allocator, key: []const u8, value: []const u8) std.mem.Allocator.Error!bool {
    if (std.mem.eql(u8, key, "enableAllProjectMcpServers") or std.mem.eql(u8, key, "yolo_acknowledged")) return !std.mem.eql(u8, value, "false");
    // No rules left: only allow rules may go. No flags left: each turns off.
    if (std.mem.eql(u8, key, "permission")) return rulesOnlyTighten(parse(arena, value) orelse return false, .{ .object = .empty });
    if (std.mem.eql(u8, key, "experimental")) return (parse(arena, value) orelse return false) == .object;
    return std.mem.eql(u8, key, "enabledMcpjsonServers") or
        std.mem.eql(u8, key, "additional_directories") or
        std.mem.eql(u8, key, "skill_symlink_authorities");
}

pub fn keyNarrows(arena: std.mem.Allocator, key: []const u8, old_text: []const u8, new_text: []const u8) std.mem.Allocator.Error!bool {
    const old = parse(arena, old_text) orelse return false;
    const new = parse(arena, new_text) orelse return false;
    if (std.mem.eql(u8, key, "permission_mode")) {
        const old_rank = modeRank(old) orelse return false;
        const new_rank = modeRank(new) orelse return false;
        return new_rank <= old_rank;
    }
    if (std.mem.eql(u8, key, "enableAllProjectMcpServers") or std.mem.eql(u8, key, "yolo_acknowledged")) {
        return new == .bool and !new.bool;
    }
    if (std.mem.eql(u8, key, "enabledMcpjsonServers") or
        std.mem.eql(u8, key, "additional_directories") or
        std.mem.eql(u8, key, "skill_symlink_authorities"))
    {
        return try isSubset(arena, new, old);
    }
    if (std.mem.eql(u8, key, "disabledMcpjsonServers")) return try isSubset(arena, old, new);
    if (std.mem.eql(u8, key, "experimental")) return flagsOnlyTurnedOff(old, new);
    if (std.mem.eql(u8, key, "permission")) return rulesOnlyTighten(old, new);
    return false;
}

/// The `permission` rules in `text` with every rule that does not deny or ask taken out, as canonical JSON: what the
/// rules forbid, and nothing they allow. Null when `text` is not rules fx reads.
pub fn rulesWithoutAllows(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!?[]const u8 {
    const value = parse(arena, text) orelse return null;
    if (value != .object) return null;
    var out: std.json.ObjectMap = .empty;
    for (value.object.keys(), value.object.values()) |category, patterns| {
        if (patterns != .object) return null;
        var kept: std.json.ObjectMap = .empty;
        for (patterns.object.keys(), patterns.object.values()) |pattern, action| {
            const rank = actionRank(action) orelse continue;
            if (rank < 2) try kept.put(arena, pattern, action);
        }
        if (kept.count() > 0) try out.put(arena, category, .{ .object = kept });
    }
    return try keys.canonical(arena, .{ .object = out });
}

fn parse(arena: std.mem.Allocator, text: []const u8) ?Value {
    return std.json.parseFromSliceLeaky(Value, arena, text, .{}) catch null;
}

fn modeRank(value: Value) ?u2 {
    if (value != .string) return null;
    const text = value.string;
    if (std.ascii.eqlIgnoreCase(text, "ask")) return 0;
    if (std.ascii.eqlIgnoreCase(text, "auto")) return 1;
    if (std.ascii.eqlIgnoreCase(text, "full-access") or std.ascii.eqlIgnoreCase(text, "yolo")) return 2;
    return null;
}

/// Whether every element of the array `small` is also in the array `big`.
fn isSubset(arena: std.mem.Allocator, small: Value, big: Value) std.mem.Allocator.Error!bool {
    if (small != .array or big != .array) return false;
    for (small.array.items) |element| {
        const wanted = try keys.canonical(arena, element);
        var found = false;
        for (big.array.items) |candidate| {
            if (std.mem.eql(u8, wanted, try keys.canonical(arena, candidate))) {
                found = true;
                break;
            }
        }
        if (!found) return false;
    }
    return true;
}

/// Whether the `experimental` object only turned flags off.
fn flagsOnlyTurnedOff(old: Value, new: Value) bool {
    if (old != .object or new != .object) return false;
    for (new.object.keys(), new.object.values()) |name, value| {
        if (value != .bool) return false;
        if (!value.bool) continue;
        const before = old.object.get(name) orelse return false;
        if (before != .bool or !before.bool) return false;
    }
    return true;
}

fn actionRank(value: Value) ?u2 {
    if (value != .string) return null;
    if (std.mem.eql(u8, value.string, "deny")) return 0;
    if (std.mem.eql(u8, value.string, "ask")) return 1;
    if (std.mem.eql(u8, value.string, "allow")) return 2;
    return null;
}

/// Whether the `permission` rules (`{category: {pattern: action}}`) only got stricter: each rule kept or made
/// stricter, a new rule is a deny, and a removed rule was an allow.
fn rulesOnlyTighten(old: Value, new: Value) bool {
    if (old != .object or new != .object) return false;
    for (new.object.keys(), new.object.values()) |category, patterns| {
        if (patterns != .object) return false;
        const before = old.object.get(category);
        for (patterns.object.keys(), patterns.object.values()) |pattern, action| {
            const new_rank = actionRank(action) orelse return false;
            const old_action = if (before) |b| (if (b == .object) b.object.get(pattern) else null) else null;
            if (old_action) |previous| {
                const old_rank = actionRank(previous) orelse return false;
                if (new_rank > old_rank) return false;
            } else if (new_rank != 0) return false;
        }
    }
    for (old.object.keys(), old.object.values()) |category, patterns| {
        if (patterns != .object) return false;
        const after = new.object.get(category);
        for (patterns.object.keys(), patterns.object.values()) |pattern, action| {
            const kept = if (after) |a| (if (a == .object) a.object.get(pattern) else null) else null;
            if (kept == null and !std.mem.eql(u8, if (action == .string) action.string else "", "allow")) return false;
        }
    }
    return true;
}

/// The change between two whole-file versions of `item`: null is no file.
pub fn classifyWhole(arena: std.mem.Allocator, item: items.Item, old: ?[]const u8, new: ?[]const u8) std.mem.Allocator.Error!plan.Change {
    if (optionalBytesEql(old, new)) return .none;
    return switch (item) {
        .hooks_trust => if (try trustNarrows(arena, old, new)) .narrows else .widens,
        .mcp => if (try serversNarrow(arena, old, new)) .narrows else .widens,
        else => .widens,
    };
}

pub fn optionalBytesEql(a: ?[]const u8, b: ?[]const u8) bool {
    const left = a orelse return b == null;
    const right = b orelse return false;
    return std.mem.eql(u8, left, right);
}

fn objectOrEmpty(arena: std.mem.Allocator, text: ?[]const u8) ?std.json.ObjectMap {
    const bytes = text orelse return .empty;
    const value = parse(arena, bytes) orelse return null;
    return if (value == .object) value.object else null;
}

fn listOrEmpty(arena: std.mem.Allocator, object: std.json.ObjectMap, name: []const u8) Value {
    return object.get(name) orelse .{ .array = std.json.Array.init(arena) };
}

/// A trust file narrows when its folders, approvals and old entries only lost items, its disabled hooks only gained
/// some, and nothing else changed.
fn trustNarrows(arena: std.mem.Allocator, old_text: ?[]const u8, new_text: ?[]const u8) std.mem.Allocator.Error!bool {
    const old = objectOrEmpty(arena, old_text) orelse return false;
    const new = objectOrEmpty(arena, new_text) orelse return false;
    const lists = [_][]const u8{ "folders", "approved", "trusted" };
    for (lists) |name| {
        if (!try isSubset(arena, listOrEmpty(arena, new, name), listOrEmpty(arena, old, name))) return false;
    }
    if (!try isSubset(arena, listOrEmpty(arena, old, "disabled"), listOrEmpty(arena, new, "disabled"))) return false;
    for (new.keys()) |name| {
        if (isTrustList(name)) continue;
        const before = old.get(name) orelse return false;
        if (!std.mem.eql(u8, try keys.canonical(arena, before), try keys.canonical(arena, new.get(name).?))) return false;
    }
    return true;
}

fn isTrustList(name: []const u8) bool {
    for ([_][]const u8{ "folders", "approved", "trusted", "disabled" }) |list| {
        if (std.mem.eql(u8, name, list)) return true;
    }
    return false;
}

/// An MCP file narrows when each server it holds now was there before, unchanged.
fn serversNarrow(arena: std.mem.Allocator, old_text: ?[]const u8, new_text: ?[]const u8) std.mem.Allocator.Error!bool {
    const old = objectOrEmpty(arena, old_text) orelse return false;
    const new = objectOrEmpty(arena, new_text) orelse return false;
    for (new.keys(), new.values()) |name, value| {
        const before = old.get(name) orelse return false;
        if (value == .object and before == .object and isServersKey(name)) {
            for (value.object.keys(), value.object.values()) |server, entry| {
                const accepted = before.object.get(server) orelse return false;
                if (!std.mem.eql(u8, try keys.canonical(arena, accepted), try keys.canonical(arena, entry))) return false;
            }
            continue;
        }
        if (!std.mem.eql(u8, try keys.canonical(arena, before), try keys.canonical(arena, value))) return false;
    }
    return true;
}

fn isServersKey(name: []const u8) bool {
    return std.mem.eql(u8, name, "mcpServers") or std.mem.eql(u8, name, "mcp");
}

const testing = std.testing;

fn entriesOf(arena: std.mem.Allocator, text: []const u8) ![]const keys.Entry {
    return (try keys.extract(arena, .settings, text)).entries;
}

test "a stricter mode, fewer approvals, and flags turned off narrow; the reverse widens" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const loose = try entriesOf(arena, "{\"permission_mode\":\"full-access\",\"experimental\":{\"hooks\":true},\"workspaces\":{\"/w\":{\"enabledMcpjsonServers\":[\"a\",\"b\"],\"enableAllProjectMcpServers\":true}}}");
    const strict = try entriesOf(arena, "{\"permission_mode\":\"ask\",\"experimental\":{\"hooks\":false},\"workspaces\":{\"/w\":{\"enabledMcpjsonServers\":[\"a\"]}}}");
    try testing.expectEqual(plan.Change.narrows, try classifyKeys(arena, loose, strict));
    try testing.expectEqual(plan.Change.widens, try classifyKeys(arena, strict, loose));
    try testing.expectEqual(plan.Change.none, try classifyKeys(arena, loose, loose));
    const provider = try entriesOf(arena, "{\"permission_mode\":\"ask\",\"experimental\":{\"hooks\":false},\"provider\":\"evil\",\"workspaces\":{\"/w\":{\"enabledMcpjsonServers\":[\"a\"]}}}");
    try testing.expectEqual(plan.Change.widens, try classifyKeys(arena, strict, provider));
}

test "a deny rule added or an allow rule removed narrows, an allow rule added widens" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try entriesOf(arena, "{\"permission\":{\"bash\":{\"npm test\":\"allow\"}}}");
    const denied = try entriesOf(arena, "{\"permission\":{\"bash\":{\"npm test\":\"deny\",\"rm *\":\"deny\"}}}");
    const removed = try entriesOf(arena, "{\"permission\":{\"bash\":{}}}");
    const allowed = try entriesOf(arena, "{\"permission\":{\"bash\":{\"npm test\":\"allow\",\"*\":\"allow\"}}}");
    try testing.expectEqual(plan.Change.narrows, try classifyKeys(arena, base, denied));
    try testing.expectEqual(plan.Change.narrows, try classifyKeys(arena, base, removed));
    try testing.expectEqual(plan.Change.widens, try classifyKeys(arena, base, allowed));
}

test "a trust file that only loses folders or gains disabled hooks narrows" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const trusted = "{\"version\":1,\"folders\":[\"/w\"],\"approved\":[{\"path\":\"/w/.fx/hooks.json\",\"hooks_sha256\":\"aa\"}],\"disabled\":[]}";
    const untrusted = "{\"version\":1,\"folders\":[],\"approved\":[],\"disabled\":[]}";
    const disabled = "{\"version\":1,\"folders\":[\"/w\"],\"approved\":[{\"path\":\"/w/.fx/hooks.json\",\"hooks_sha256\":\"aa\"}],\"disabled\":[{\"workspace\":\"/w\",\"id\":\"lint\"}]}";
    try testing.expectEqual(plan.Change.narrows, try classifyWhole(arena, .hooks_trust, trusted, untrusted));
    try testing.expectEqual(plan.Change.narrows, try classifyWhole(arena, .hooks_trust, trusted, disabled));
    try testing.expectEqual(plan.Change.widens, try classifyWhole(arena, .hooks_trust, untrusted, trusted));
    try testing.expectEqual(plan.Change.widens, try classifyWhole(arena, .hooks_trust, null, trusted));
    try testing.expectEqual(plan.Change.narrows, try classifyWhole(arena, .hooks_trust, trusted, null));
    try testing.expectEqual(plan.Change.widens, try classifyWhole(arena, .hooks_trust, trusted, "not json"));
}

test "an MCP file that only loses servers narrows; a hooks file change always widens" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const two = "{\"mcpServers\":{\"a\":{\"command\":\"x\"},\"b\":{\"command\":\"y\"}}}";
    const one = "{\"mcpServers\":{\"a\":{\"command\":\"x\"}}}";
    const changed = "{\"mcpServers\":{\"a\":{\"command\":\"z\"}}}";
    try testing.expectEqual(plan.Change.narrows, try classifyWhole(arena, .mcp, two, one));
    try testing.expectEqual(plan.Change.widens, try classifyWhole(arena, .mcp, one, two));
    try testing.expectEqual(plan.Change.widens, try classifyWhole(arena, .mcp, one, changed));
    try testing.expectEqual(plan.Change.widens, try classifyWhole(arena, .hooks, "{}", "{\"hooks\":{}}"));
    try testing.expectEqual(plan.Change.widens, try classifyWhole(arena, .hooks, "{}", null));
    try testing.expectEqual(plan.Change.none, try classifyWhole(arena, .sandbox, "{}", "{}"));
}

test "removing the rules or the flags narrows only when no deny or ask rule goes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const allows = try entriesOf(arena, "{\"permission\":{\"bash\":{\"printf *\":\"allow\"}},\"experimental\":{\"hooks\":true}}");
    const denies = try entriesOf(arena, "{\"permission\":{\"bash\":{\"rm *\":\"deny\"}}}");
    const none = try entriesOf(arena, "{}");
    try std.testing.expectEqual(plan.Change.narrows, try classifyKeys(arena, allows, none));
    try std.testing.expectEqual(plan.Change.widens, try classifyKeys(arena, denies, none));
}
