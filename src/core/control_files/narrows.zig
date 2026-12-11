//! Whether a change to a control file only takes access away. Anything fx cannot read, or does not know, widens:
//! the guard then asks or puts it back. Pure: values in, a `plan.Change` out.

const std = @import("std");
const items = @import("items.zig");
const keys = @import("keys.zig");
const plan = @import("plan.zig");

const Value = std.json.Value;

/// The change between the accepted guarded entries and the ones the file holds now. It narrows only when each value
/// narrows where it is set and where it applies: a workspace that stops setting a key it inherits takes the top level's
/// value, which can allow more (`keys.effective`).
pub fn classifyKeys(arena: std.mem.Allocator, old: []const keys.Entry, new: []const keys.Entry) std.mem.Allocator.Error!plan.Change {
    if (keys.sameEntries(old, new)) return .none;
    if (try classifyEntries(arena, old, new) == .widens) return .widens;
    const names = try keys.workspaceNames(arena, old, new);
    if (try classifyEntries(arena, try keys.effective(arena, old, names), try keys.effective(arena, new, names)) == .widens) return .widens;
    return .narrows;
}

fn classifyEntries(arena: std.mem.Allocator, old: []const keys.Entry, new: []const keys.Entry) std.mem.Allocator.Error!plan.Change {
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
    if (std.mem.eql(u8, key, "permission")) return rulesOnlyTighten(arena, parse(arena, value) orelse return false, .{ .object = .empty });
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
    if (std.mem.eql(u8, key, "permission")) return rulesOnlyTighten(arena, old, new);
    return false;
}

/// Both `permission` rule sets at once, as JSON in the order fx reads it: every deny and ask of either, the stricter
/// where both name a pattern, and no allow. fx takes the last rule that matches, so every ask comes before every deny,
/// and an ask that could not is made a deny: a call that either side denies is denied, and one that either side asks
/// about is asked. Null when either is not rules fx reads: then no safe combination is known.
pub fn rulesStrictest(arena: std.mem.Allocator, a_text: ?[]const u8, b_text: ?[]const u8) std.mem.Allocator.Error!?[]const u8 {
    var both: std.ArrayList(Rule) = .empty;
    for ([_]?[]const u8{ a_text, b_text }) |maybe| {
        const text = maybe orelse continue;
        const rules = try ruleList(arena, parse(arena, text) orelse return null) orelse return null;
        for (rules) |rule| {
            if (rule.rank == allow_rank) continue;
            if (findRule(both.items, rule)) |index| {
                both.items[index].rank = @min(both.items[index].rank, rule.rank);
            } else try both.append(arena, rule);
        }
    }
    // Categories that only ask first, then the others, each with its asks before its denies.
    var categories: std.ArrayList([]const u8) = .empty;
    for ([_]bool{ false, true }) |with_denies| {
        for (both.items) |rule| {
            if (containsString(categories.items, rule.category)) continue;
            if (categoryDenies(both.items, rule.category) == with_denies) try categories.append(arena, rule.category);
        }
    }
    var out: std.json.ObjectMap = .empty;
    var denied = false;
    for (categories.items) |category| {
        var patterns: std.json.ObjectMap = .empty;
        var category_denies = false;
        for ([_]u2{ ask_rank, deny_rank }) |rank| {
            for (both.items) |rule| {
                if (rule.rank != rank or !std.mem.eql(u8, rule.category, category)) continue;
                const kept: u2 = if (rank == ask_rank and denied) deny_rank else rank;
                try patterns.put(arena, rule.pattern, .{ .string = if (kept == deny_rank) "deny" else "ask" });
                category_denies = category_denies or kept == deny_rank;
            }
        }
        denied = denied or category_denies;
        try out.put(arena, category, .{ .object = patterns });
    }
    return try keys.ordered(arena, .{ .object = out });
}

const deny_rank: u2 = 0;
const ask_rank: u2 = 1;
const allow_rank: u2 = 2;

/// One permission rule as fx's loader reads it (`config_runtime.parsePermissionConfig`).
const Rule = struct { category: []const u8, pattern: []const u8, rank: u2 };

/// The rules of a `permission` value in the loader's order: a bare action is every tool's `*`, a tool's bare action is
/// its `*`, names and patterns are trimmed, and actions are read in any case. Null when the loader refuses the value,
/// or when two rules name the same tool and pattern, which fx cannot tell apart.
fn ruleList(arena: std.mem.Allocator, value: Value) std.mem.Allocator.Error!?[]const Rule {
    var out: std.ArrayList(Rule) = .empty;
    switch (value) {
        .string => try out.append(arena, .{ .category = "*", .pattern = "*", .rank = actionRank(value) orelse return null }),
        .object => |categories| for (categories.keys(), categories.values()) |raw_category, patterns| {
            const category = std.mem.trim(u8, raw_category, " \t\r\n");
            if (category.len == 0) return null;
            switch (patterns) {
                .string => try out.append(arena, .{ .category = category, .pattern = "*", .rank = actionRank(patterns) orelse return null }),
                .object => |pattern_map| for (pattern_map.keys(), pattern_map.values()) |raw_pattern, action| {
                    const rule: Rule = .{ .category = category, .pattern = std.mem.trim(u8, raw_pattern, " \t\r\n"), .rank = actionRank(action) orelse return null };
                    if (findRule(out.items, rule) != null) return null;
                    try out.append(arena, rule);
                },
                else => return null,
            }
        },
        else => return null,
    }
    return out.items;
}

fn findRule(rules: []const Rule, wanted: Rule) ?usize {
    for (rules, 0..) |rule, index| {
        if (std.mem.eql(u8, rule.category, wanted.category) and std.mem.eql(u8, rule.pattern, wanted.pattern)) return index;
    }
    return null;
}

fn categoryDenies(rules: []const Rule, category: []const u8) bool {
    for (rules) |rule| if (rule.rank == deny_rank and std.mem.eql(u8, rule.category, category)) return true;
    return false;
}

fn containsString(list: []const []const u8, wanted: []const u8) bool {
    for (list) |name| if (std.mem.eql(u8, name, wanted)) return true;
    return false;
}

fn parse(arena: std.mem.Allocator, text: []const u8) ?Value {
    return std.json.parseFromSliceLeaky(Value, arena, text, .{}) catch null;
}

/// A permission mode's rank, read as fx's loader reads it (`types.PermissionMode.parse`): ask, auto, then full access
/// by any of its names.
fn modeRank(value: Value) ?u2 {
    if (value != .string) return null;
    const text = value.string;
    if (std.ascii.eqlIgnoreCase(text, "ask")) return 0;
    if (std.ascii.eqlIgnoreCase(text, "auto")) return 1;
    if (std.ascii.eqlIgnoreCase(text, "full-access") or std.ascii.eqlIgnoreCase(text, "full access") or std.ascii.eqlIgnoreCase(text, "yolo")) return 2;
    return null;
}

/// Whether the permission mode `text` is ask, the strictest, by any spelling fx reads.
pub fn modeIsAsk(arena: std.mem.Allocator, text: []const u8) bool {
    return (modeRank(parse(arena, text) orelse return false) orelse return false) == 0;
}

/// Whether every element of the array `small` is also in the array `big`.
/// Every element of the JSON lists `a` and `b`, once each, in order of first sight, as canonical JSON. A side that is
/// absent or not a list adds nothing; null when neither is a list.
pub fn listUnion(arena: std.mem.Allocator, a_text: ?[]const u8, b_text: ?[]const u8) std.mem.Allocator.Error!?[]const u8 {
    var out = std.json.Array.init(arena);
    var seen: std.ArrayList([]const u8) = .empty;
    var any = false;
    for ([_]?[]const u8{ a_text, b_text }) |maybe| {
        const list = parse(arena, maybe orelse continue) orelse continue;
        if (list != .array) continue;
        any = true;
        for (list.array.items) |element| {
            const text = try keys.canonical(arena, element);
            if (containsString(seen.items, text)) continue;
            try seen.append(arena, text);
            try out.append(element);
        }
    }
    if (!any) return null;
    return try keys.canonical(arena, .{ .array = out });
}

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
    if (std.ascii.eqlIgnoreCase(value.string, "deny")) return deny_rank;
    if (std.ascii.eqlIgnoreCase(value.string, "ask")) return ask_rank;
    if (std.ascii.eqlIgnoreCase(value.string, "allow")) return allow_rank;
    return null;
}

/// Whether the `permission` rules only got stricter. fx takes the last rule that matches, and a stricter action
/// matches at least the calls a looser one does, so they do when each kept rule's action stays or gets stricter and the
/// kept rules keep their order, every new rule is a deny, and every removed rule was an allow.
fn rulesOnlyTighten(arena: std.mem.Allocator, old_value: Value, new_value: Value) std.mem.Allocator.Error!bool {
    const old = try ruleList(arena, old_value) orelse return false;
    const new = try ruleList(arena, new_value) orelse return false;
    var last_kept: ?usize = null;
    for (new) |rule| {
        const index = findRule(old, rule) orelse {
            if (rule.rank != deny_rank) return false;
            continue;
        };
        if (rule.rank > old[index].rank) return false;
        if (last_kept) |previous| if (index < previous) return false;
        last_kept = index;
    }
    for (old) |rule| {
        if (findRule(new, rule) == null and rule.rank != allow_rank) return false;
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

/// An MCP file narrows when each server fx reads from it now was read before, unchanged. fx reads `mcp` when the file
/// has it and `mcpServers` only otherwise (`mcp/project_config.zig` parseProfileDocument), so servers under an alias
/// that `mcp` hides count for neither side.
fn serversNarrow(arena: std.mem.Allocator, old_text: ?[]const u8, new_text: ?[]const u8) std.mem.Allocator.Error!bool {
    const old = objectOrEmpty(arena, old_text) orelse return false;
    const new = objectOrEmpty(arena, new_text) orelse return false;
    if (readServers(new)) |now| {
        const before = readServers(old) orelse return false;
        if (now == .object and before == .object) {
            for (now.object.keys(), now.object.values()) |server, entry| {
                const accepted = before.object.get(server) orelse return false;
                if (!std.mem.eql(u8, try keys.canonical(arena, accepted), try keys.canonical(arena, entry))) return false;
            }
        } else if (!std.mem.eql(u8, try keys.canonical(arena, before), try keys.canonical(arena, now))) return false;
    }
    for (new.keys(), new.values()) |name, value| {
        if (isServersKey(name)) continue;
        const before = old.get(name) orelse return false;
        if (!std.mem.eql(u8, try keys.canonical(arena, before), try keys.canonical(arena, value))) return false;
    }
    return true;
}

/// The servers fx reads from an MCP file: `mcp` when present, else `mcpServers`.
fn readServers(object: std.json.ObjectMap) ?Value {
    return object.get("mcp") orelse object.get("mcpServers");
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

test "permission rules moved so an allow comes after a deny widens, since fx takes the last rule that matches" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const denied_last = try entriesOf(arena, "{\"permission\":{\"read\":{\"*\":\"allow\",\"secret*\":\"deny\"}}}");
    const allowed_last = try entriesOf(arena, "{\"permission\":{\"read\":{\"secret*\":\"deny\",\"*\":\"allow\"}}}");
    try testing.expectEqual(plan.Change.widens, try classifyKeys(arena, denied_last, allowed_last));
    // A deny put in anywhere, and an allow taken out, still only narrow.
    const deny_first = try entriesOf(arena, "{\"permission\":{\"read\":{\"*.env\":\"deny\",\"*\":\"allow\",\"secret*\":\"deny\"}}}");
    try testing.expectEqual(plan.Change.narrows, try classifyKeys(arena, denied_last, deny_first));
}

test "a workspace that stops setting a key it inherits widens when the top level's value allows more" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The workspace's own rules replace the top level's: without them, the top level's allow applies there.
    const own_rules = try entriesOf(arena, "{\"permission\":{\"bash\":{\"*\":\"allow\"}},\"workspaces\":{\"/w\":{\"permission\":{\"read\":{\"x\":\"allow\"}}}}}");
    const top_rules = try entriesOf(arena, "{\"permission\":{\"bash\":{\"*\":\"allow\"}}}");
    try testing.expectEqual(plan.Change.widens, try classifyKeys(arena, own_rules, top_rules));
    // With no top-level rules, taking out an allow-only workspace set still narrows.
    const only_workspace = try entriesOf(arena, "{\"workspaces\":{\"/w\":{\"permission\":{\"read\":{\"x\":\"allow\"}}}}}");
    try testing.expectEqual(plan.Change.narrows, try classifyKeys(arena, only_workspace, try entriesOf(arena, "{}")));
    // A workspace's hooks switch off, taken out under a top level that turns hooks on, turns them on there.
    const off_here = try entriesOf(arena, "{\"experimental\":{\"hooks\":true},\"workspaces\":{\"/w\":{\"experimental\":{\"hooks\":false}}}}");
    const on = try entriesOf(arena, "{\"experimental\":{\"hooks\":true}}");
    try testing.expectEqual(plan.Change.widens, try classifyKeys(arena, off_here, on));
}

test "permission rules are read as fx's loader reads them: bare actions, spaces and any case" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expect(try keyNarrows(arena, "permission", "{\"read\":{\"*\":\"allow\"}}", "{\"read\":\"deny\"}"));
    try testing.expect(try keyNarrows(arena, "permission", "{\"read\":{\"*\":\"allow\"}}", "{\" read \":{\" * \":\"Deny\"}}"));
    try testing.expect(!try keyNarrows(arena, "permission", "{\"read\":\"deny\"}", "{\"read\":{\"*\":\"allow\"}}"));
    try testing.expect(try keyNarrows(arena, "permission", "\"allow\"", "\"ask\""));
    try testing.expect(try keyNarrows(arena, "permission_mode", "\"full access\"", "\"auto\""));
    try testing.expect(!try keyNarrows(arena, "permission_mode", "\"ask\"", "\"Full Access\""));
    // Rules fx's loader refuses, or two rules it cannot tell apart, never narrow.
    try testing.expect(!try keyNarrows(arena, "permission", "{}", "{\"read\":{\"*\":\"maybe\"}}"));
    try testing.expect(!try keyNarrows(arena, "permission", "{}", "{\"read\":{\"a\":\"deny\",\" a\":\"deny\"}}"));
}

test "both rule sets at once keep every deny and ask of either, in an order where no ask outranks a deny" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings(
        "{\"read\":{\"*.txt\":\"ask\",\"secret.txt\":\"deny\"},\"web_search\":{\"*\":\"deny\"}}",
        (try rulesStrictest(arena, "{\"read\":{\"secret.txt\":\"deny\"}}", "{\"web_search\":\"deny\",\"read\":{\"*.txt\":\"ask\",\"*\":\"allow\"}}")).?,
    );
    // An ask that would come after another tool's deny becomes a deny: the call is never asked where a side denies it.
    try testing.expectEqualStrings(
        "{\"bash\":{\"x\":\"ask\"},\"read\":{\"a\":\"deny\"},\"write\":{\"y\":\"deny\",\"z\":\"deny\"}}",
        (try rulesStrictest(arena, "{\"read\":{\"a\":\"deny\"}}", "{\"bash\":{\"x\":\"ask\"},\"write\":{\"y\":\"ask\",\"z\":\"deny\"}}")).?,
    );
    try testing.expectEqualStrings("{\"*\":{\"*\":\"deny\"}}", (try rulesStrictest(arena, "\"deny\"", "{\"read\":{\"a\":\"allow\"}}")).?);
    try testing.expect((try rulesStrictest(arena, "{\"read\":{\"a\":\"deny\"}}", "{\"read\":7}")) == null);
}
