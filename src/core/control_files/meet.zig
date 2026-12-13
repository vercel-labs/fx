//! The narrower of two states of a control file: what both allow, as far as fx can tell. When a start cannot tell
//! which state the person accepted (the record and the disk differ after an unclean exit, or while another run lives),
//! loaders get this until the person decides, so the record, which any process of the person's can write, never
//! grants anything the disk does not (`tests/tla/control_files/ControlGuard.tla` mutant-record-is-authority). Hooks
//! are guards as well as grants, so neither side of a hook change is taken: no hook loads, and every action waits for
//! the person (`Narrower.blocks`). Pure: entries in, entries out, all in the caller's arena.

const std = @import("std");
const items = @import("items.zig");
const keys = @import("keys.zig");
const narrows = @import("narrows.zig");
const observe = @import("observe.zig");
const compare = @import("compare.zig");
const put_back = @import("put_back.zig");

const Entry = observe.Entry;
const no_stat: observe.StatKey = .{ .inode = 0, .size = 0, .mtime = .{ .nanoseconds = 0 }, .ctime = .{ .nanoseconds = 0 }, .kind = .unknown };

pub const Narrower = struct {
    entries: []const Entry,
    /// What both allow could not be told without dropping a guard: a hook change, or permission rules fx cannot
    /// combine. Until the person decides, every action waits for them.
    blocks: bool = false,
    /// The two sides name different places to send prompts (`provider`, `providers`, `review_model`), and no place is
    /// what both allow: this run sends no model request (`control_files.requestsHeld`).
    holds_requests: bool = false,
};

/// The narrower of `a` and `b`: one of them when it only takes access away from the other and removes no guard; for
/// settings, each guarded key's narrower value; for a hook item, nothing, which blocks actions; and otherwise
/// nothing, which grants nothing: no servers, no profiles, no mods, and the default sandbox.
pub fn narrower(arena: std.mem.Allocator, item: items.Item, a: []const Entry, b: []const Entry) std.mem.Allocator.Error!Narrower {
    if (observe.sameContent(a, b)) return .{ .entries = b };
    switch (item) {
        // Losing a hook drops a guard; gaining one runs a command: neither side's alone is taken.
        .hooks_trust, .hooks, .claude_settings => return .{ .entries = &.{}, .blocks = true },
        // Settings go key by key, so the hook switch and the rules never come from one side alone.
        // No settings at all: fx's defaults, whose place to send prompts, the Gateway, a side fx cannot read may not
        // allow. Then no request goes out either, unless both sides plainly name none.
        .settings => return (try keysNarrower(arena, item, a, b)) orelse .{
            .entries = &.{},
            .blocks = true,
            .holds_requests = try mayNameDestination(arena, item, a) or try mayNameDestination(arena, item, b),
        },
        else => {},
    }
    const toward_b = try compare.change(arena, item, a, b);
    if (toward_b.change == .narrows) return .{ .entries = b };
    if ((try compare.change(arena, item, b, a)).change == .narrows) return .{ .entries = a };
    // No sandbox config runs commands on this machine, so nothing is not the narrower one: the sandbox places no
    // command, and actions wait for the person (`control_files.sandboxUndecided`).
    if (item == .sandbox) return .{ .entries = &.{}, .blocks = true };
    return .{ .entries = &.{} };
}

/// What fx may use of `disk` when the other side is known only by its fingerprint (`record.fingerprint`): the record
/// on disk keeps no version fx can combine, so nothing of a changed item is taken that only the disk grants. A hook
/// item and the sandbox give nothing and block actions; MCP servers and profiles give none; a settings file keeps its
/// unguarded keys and the guarded keys that did not change, loses `changed_keys`, and blocks actions, since a lost
/// key falls to a default fx cannot judge against the record. A changed mode is ask, never wider than the record's. A
/// changed list of rejected project servers stays, and every project server approval goes with it. When a key that names where prompts go
/// changed, or the file cannot be read, requests are held as well.
pub fn withoutRecord(arena: std.mem.Allocator, item: items.Item, disk: []const Entry, changed_keys: []const []const u8) std.mem.Allocator.Error!Narrower {
    switch (item) {
        .hooks_trust, .hooks, .claude_settings, .sandbox => return .{ .entries = &.{}, .blocks = true },
        .settings => {},
        else => return .{ .entries = &.{} },
    }
    const unreadable: Narrower = .{ .entries = &.{}, .blocks = true, .holds_requests = try mayNameDestination(arena, item, disk) };
    const bytes = single(disk) orelse return unreadable;
    const found = switch (try keys.extract(arena, item, bytes)) {
        .entries => |found| found,
        .absent => &.{},
        .unreadable => return unreadable,
    };
    var holds_requests = false;
    var drop_approvals = false;
    var values: std.ArrayList(put_back.KeyValue) = .empty;
    for (changed_keys) |key| {
        holds_requests = holds_requests or isDestinationKey(key);
        // A list of rejected project servers only takes access away, so the disk's stays. The record's may have
        // rejected more, and an approval that stayed could let such a server start before the person decides: every
        // project server approval goes until then.
        if (std.mem.eql(u8, key, "disabledMcpjsonServers")) {
            drop_approvals = true;
            continue;
        }
        // The default mode could be wider than the one the person accepted; ask is never wider.
        if (std.mem.eql(u8, key, "permission_mode")) {
            try setEverywhere(arena, &values, found, key, "\"ask\"");
            continue;
        }
        try dropEverywhere(arena, &values, found, key);
    }
    if (drop_approvals) for (project_approval_keys) |key| try dropEverywhere(arena, &values, found, key);
    const kept = put_back.applyKeyValues(arena, bytes, values.items) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return unreadable,
    };
    const entries = try arena.alloc(Entry, 1);
    entries[0] = .{ .rel = "", .kind = .file, .bytes = kept, .stat = if (disk.len == 1) disk[0].stat else no_stat, .mode = if (disk.len == 1) disk[0].mode else null };
    return .{ .entries = entries, .blocks = true, .holds_requests = holds_requests };
}

/// The settings keys that approve project MCP servers.
const project_approval_keys = [_][]const u8{ "enableAllProjectMcpServers", "enabledMcpjsonServers" };

/// Removes `key` wherever `found` sets it: at the top level and in each workspace.
fn dropEverywhere(arena: std.mem.Allocator, values: *std.ArrayList(put_back.KeyValue), found: []const keys.Entry, key: []const u8) std.mem.Allocator.Error!void {
    try setEverywhere(arena, values, found, key, null);
}

/// Sets `key` to the JSON text `value` (null removes it) at the top level and in each workspace where `found` sets it.
fn setEverywhere(arena: std.mem.Allocator, values: *std.ArrayList(put_back.KeyValue), found: []const keys.Entry, key: []const u8, value: ?[]const u8) std.mem.Allocator.Error!void {
    try values.append(arena, .{ .workspace = null, .key = key, .value = value });
    for (found) |entry| if (entry.workspace != null and std.mem.eql(u8, entry.key, key)) {
        try values.append(arena, .{ .workspace = entry.workspace, .key = key, .value = value });
    };
}

/// For a file of guarded keys: `b`'s file with each guarded key set to the narrower of the two values. The hook keys
/// that differ go, and block; permission rules that differ become both sets' denials and asks; any other key whose
/// values fx cannot order goes.
fn keysNarrower(arena: std.mem.Allocator, item: items.Item, a: []const Entry, b: []const Entry) std.mem.Allocator.Error!?Narrower {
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
    // A workspace's key that it inherits from the top level is combined as it applies there, so a value one side sets
    // in a workspace never drops what the other side's top level forbids (`keys.effective`).
    const names = try keys.workspaceNames(arena, a_keys, b_keys);
    const a_applies = try keys.effective(arena, a_keys, names);
    const b_applies = try keys.effective(arena, b_keys, names);
    var blocks = false;
    var holds_requests = false;
    var values: std.ArrayList(put_back.KeyValue) = .empty;
    for ([_][]const keys.Entry{ b_keys, a_keys }, 0..) |side, pass| for (side) |entry| {
        // Each key set on either side, once.
        if (pass == 1 and keys.find(b_keys, entry.workspace, entry.key) != null) continue;
        const inherited = entry.workspace != null and keys.inheritsTopLevel(entry.key);
        const a_value = valueOf(if (inherited) a_applies else a_keys, entry.workspace, entry.key);
        const b_value = valueOf(if (inherited) b_applies else b_keys, entry.workspace, entry.key);
        if (a_value != null and b_value != null and std.mem.eql(u8, a_value.?, b_value.?)) continue;
        const choice = try keyNarrower(arena, entry.key, a_value, b_value);
        blocks = blocks or choice.blocks;
        holds_requests = holds_requests or choice.holds_requests;
        // `b`'s value where it applies: a workspace that does not set it takes the combined top level, no wider.
        if (choice.keep_b) continue;
        const value = if (inherited and choice.value == null) try workspaceNothing(arena, entry.key, a_value, b_value) else choice.value;
        try values.append(arena, .{ .workspace = entry.workspace, .key = entry.key, .value = value });
    };
    const bytes = put_back.applyKeyValues(arena, b_bytes, values.items) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const entries = try arena.alloc(Entry, 1);
    const stat = if (b.len == 1) b[0].stat else a[0].stat;
    entries[0] = .{ .rel = "", .kind = .file, .bytes = bytes, .stat = stat };
    return .{ .entries = entries, .blocks = blocks, .holds_requests = holds_requests };
}

const KeyChoice = struct {
    /// `b`'s value (or its absence) stands.
    keep_b: bool = false,
    /// Otherwise the value to set, or null to remove the key.
    value: ?[]const u8 = null,
    blocks: bool = false,
    holds_requests: bool = false,
};

/// The keys that say where fx sends prompts. Without them fx sends to its default, the Gateway, which neither side may
/// have allowed, so a difference in any of them holds every request instead.
const destination_keys = [_][]const u8{ "provider", "providers", "review_model", "gateway_endpoint" };

fn isDestinationKey(key: []const u8) bool {
    for (destination_keys) |name| if (std.mem.eql(u8, key, name)) return true;
    return false;
}

/// Whether a settings state names a place to send prompts, at the top level or in a workspace, or fx cannot read it
/// well enough to tell.
fn mayNameDestination(arena: std.mem.Allocator, item: items.Item, entries: []const Entry) std.mem.Allocator.Error!bool {
    const bytes = single(entries) orelse return true;
    const found = switch (try keys.extract(arena, item, bytes)) {
        .entries => |found| found,
        .absent => return false,
        .unreadable => return true,
    };
    for (found) |entry| if (isDestinationKey(entry.key)) return true;
    return false;
}

/// The narrower of one guarded key's two values, `a` and `b`, either of them absent (not both).
fn keyNarrower(arena: std.mem.Allocator, key: []const u8, a: ?[]const u8, b: ?[]const u8) std.mem.Allocator.Error!KeyChoice {
    // The hook switch and the settings' hooks: no side's alone, and actions wait for the person.
    if (std.mem.eql(u8, key, "experimental") or std.mem.eql(u8, key, "hooks")) return .{ .value = null, .blocks = true };
    if (isDestinationKey(key)) return .{ .value = null, .holds_requests = true };
    // Taking rejected servers out approves them where every project server is approved: both sides' rejections stay.
    if (std.mem.eql(u8, key, "disabledMcpjsonServers")) {
        if (try narrows.listUnion(arena, a, b)) |both| return .{ .value = both };
    }
    if (std.mem.eql(u8, key, "permission")) {
        const both = (try narrows.rulesStrictest(arena, a, b)) orelse return .{ .value = null, .blocks = true };
        return .{ .value = both };
    }
    if (std.mem.eql(u8, key, "permission_mode")) return modeNarrower(arena, a, b);
    const a_text = a orelse return if (narrows.keyAddedNarrows(key, b.?)) .{ .keep_b = true } else .{ .value = null };
    const b_text = b orelse return if (try narrows.keyRemovedNarrows(arena, key, a_text)) .{ .keep_b = true } else .{ .value = null };
    if (try narrows.keyNarrows(arena, key, a_text, b_text)) return .{ .keep_b = true };
    if (try narrows.keyNarrows(arena, key, b_text, a_text)) return .{ .value = a_text };
    return .{ .value = null };
}

fn valueOf(entries: []const keys.Entry, workspace: ?[]const u8, key: []const u8) ?[]const u8 {
    return if (keys.find(entries, workspace, key)) |found| found.value else null;
}

/// What a workspace sets for an inherited key that neither side's value can stand for. Taking it out would let the
/// workspace inherit the combined top level, which can allow what one side's workspace value does not, so it says
/// nothing explicitly: every `experimental` flag either side names turned off, no extra skill folders, and no full
/// access acknowledged. The provider keys go (null): the combined top level then decides.
fn workspaceNothing(arena: std.mem.Allocator, key: []const u8, a: ?[]const u8, b: ?[]const u8) std.mem.Allocator.Error!?[]const u8 {
    if (std.mem.eql(u8, key, "skill_symlink_authorities")) return "[]";
    if (std.mem.eql(u8, key, "yolo_acknowledged")) return "false";
    // The side with no mode anywhere: fx's default, said here so the workspace cannot take a wider top level's.
    if (std.mem.eql(u8, key, "permission_mode")) return default_mode;
    if (!std.mem.eql(u8, key, "experimental")) return null;
    var flags: std.json.ObjectMap = .empty;
    for ([_]?[]const u8{ a, b }) |maybe| {
        const text = maybe orelse continue;
        const value = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch continue;
        if (value != .object) continue;
        for (value.object.keys()) |name| try flags.put(arena, name, .{ .bool = false });
    }
    return try keys.canonical(arena, .{ .object = flags });
}

/// The stricter of two permission modes. No mode is fx's default (`config_runtime.default_permission_mode`), and only ask
/// is stricter, so a side with no mode stays without one unless the other asks: then a put-back restores no mode, as
/// the person had it. When fx cannot order two modes (a mode fx does not read), ask: taking the key out could fall
/// through to a wider mode.
fn modeNarrower(arena: std.mem.Allocator, a: ?[]const u8, b: ?[]const u8) std.mem.Allocator.Error!KeyChoice {
    const a_text = a orelse return if (narrows.modeIsAsk(arena, b.?)) .{ .keep_b = true } else .{ .value = null };
    const b_text = b orelse return if (narrows.modeIsAsk(arena, a_text)) .{ .value = a_text } else .{ .keep_b = true };
    if (try narrows.keyNarrows(arena, "permission_mode", a_text, b_text)) return .{ .keep_b = true };
    if (try narrows.keyNarrows(arena, "permission_mode", b_text, a_text)) return .{ .value = a_text };
    return .{ .value = "\"ask\"" };
}

const default_mode = "\"auto\"";

/// The bytes of a single-file state (`{}` for none), or null for anything else.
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

test "with only the record's fingerprint, a changed list of rejected project servers stays, and every project approval goes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The record rejected `evil` in /w; a process took it out of the list and left approve-all as it was.
    const disk = file("{\"theme\":\"dark\",\"enableAllProjectMcpServers\":true,\"workspaces\":{\"/w\":{\"disabledMcpjsonServers\":[],\"enabledMcpjsonServers\":[\"evil\"],\"enableAllProjectMcpServers\":true}}}");
    const result = try withoutRecord(arena, .settings, &disk, &.{"disabledMcpjsonServers"});
    try testing.expect(result.blocks);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, result.entries[0].bytes, .{});
    try testing.expect(parsed.object.get("enableAllProjectMcpServers") == null);
    const workspace = parsed.object.get("workspaces").?.object.get("/w").?.object;
    try testing.expect(workspace.get("enableAllProjectMcpServers") == null);
    try testing.expect(workspace.get("enabledMcpjsonServers") == null);
    try testing.expect(workspace.get("disabledMcpjsonServers") != null);
    try testing.expectEqualStrings("dark", parsed.object.get("theme").?.string);

    // A changed grant goes on its own, and an unchanged one stays.
    const granted = file("{\"enableAllProjectMcpServers\":true,\"additional_directories\":[\"/tmp/x\"]}");
    const dropped = try withoutRecord(arena, .settings, &granted, &.{"additional_directories"});
    const kept = try std.json.parseFromSliceLeaky(std.json.Value, arena, dropped.entries[0].bytes, .{});
    try testing.expect(kept.object.get("additional_directories") == null);
    try testing.expect(kept.object.get("enableAllProjectMcpServers").?.bool);
}

test "with only the record's fingerprint, a changed mode is ask wherever the disk sets it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const disk = file("{\"permission_mode\":\"full-access\",\"workspaces\":{\"/w\":{\"permission_mode\":\"auto\"}}}");
    const result = try withoutRecord(arena, .settings, &disk, &.{"permission_mode"});
    try testing.expect(result.blocks);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, result.entries[0].bytes, .{});
    try testing.expectEqualStrings("ask", parsed.object.get("permission_mode").?.string);
    try testing.expectEqualStrings("ask", parsed.object.get("workspaces").?.object.get("/w").?.object.get("permission_mode").?.string);

    // A mode the disk no longer sets is ask too: the default could be wider than the record's.
    const unset = file("{\"theme\":\"dark\"}");
    const from_unset = try withoutRecord(arena, .settings, &unset, &.{"permission_mode"});
    const served = try std.json.parseFromSliceLeaky(std.json.Value, arena, from_unset.entries[0].bytes, .{});
    try testing.expectEqualStrings("ask", served.object.get("permission_mode").?.string);
}

test "of two trust files that differ, neither is taken, and actions wait for the person" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const wide = file("{\"version\":1,\"folders\":[\"/real\",\"/evil\"]}");
    const less = file("{\"version\":1,\"folders\":[\"/real\"]}");
    const other = file("{\"version\":1,\"folders\":[\"/real\",\"/other\"]}");
    // Neither side of a hook change is taken: no trust loads, and actions wait for the person.
    for ([_][2][]const Entry{ .{ &wide, &less }, .{ &less, &wide }, .{ &wide, &other } }) |pair| {
        const both = try narrower(arena, .hooks_trust, pair[0], pair[1]);
        try testing.expectEqual(@as(usize, 0), both.entries.len);
        try testing.expect(both.blocks);
    }
    try testing.expect(!(try narrower(arena, .hooks_trust, &less, &less)).blocks);
}

test "two sandbox configs where neither only narrows give no config and block actions" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const here = file("{\"floors\":[\"/w\"]}");
    const there = file("{\"floors\":[\"/v\"]}");
    const both = try narrower(arena, .sandbox, &here, &there);
    try testing.expectEqual(@as(usize, 0), both.entries.len);
    try testing.expect(both.blocks);
    // Other whole files where neither side only narrows give nothing, which grants nothing, and need no person.
    const mcp_a = file("{\"mcpServers\":{\"a\":{\"command\":\"x\"}}}");
    const mcp_b = file("{\"mcpServers\":{\"b\":{\"command\":\"y\"}}}");
    try testing.expect(!(try narrower(arena, .mcp, &mcp_a, &mcp_b)).blocks);
}

test "the narrower of two settings files keeps each key's narrower value, and of rules fx cannot order only what they deny or ask" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const record_file = file("{\"theme\":\"dark\",\"permission_mode\":\"full-access\",\"provider\":\"evil\",\"permission\":{\"shell\":{\"rm *\":\"allow\"}}}");
    const disk = file("{\"theme\":\"light\",\"permission_mode\":\"ask\",\"provider\":\"local\",\"permission\":{\"shell\":{\"git *\":\"allow\",\"curl *\":\"deny\"}}}");
    const result = try narrower(arena, .settings, &record_file, &disk);
    try testing.expect(!result.blocks);
    try testing.expect(result.holds_requests);
    const both = result.entries[0].bytes;
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, both, .{});
    try testing.expectEqualStrings("light", parsed.object.get("theme").?.string);
    try testing.expectEqualStrings("ask", parsed.object.get("permission_mode").?.string);
    try testing.expect(parsed.object.get("provider") == null);
    const rules = parsed.object.get("permission").?.object.get("shell").?.object;
    try testing.expectEqualStrings("deny", rules.get("curl *").?.string);
    try testing.expect(rules.get("git *") == null and rules.get("rm *") == null);
}

test "permission rules that each deny something keep both denials, and a hook switch that differs blocks actions" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const record_file = file("{\"permission\":{\"read\":{\"/secret/**\":\"deny\"}}}");
    const disk = file("{\"permission\":{\"web_search\":{\"*\":\"deny\"},\"read\":{\"/secret/**\":\"allow\"}}}");
    const result = try narrower(arena, .settings, &record_file, &disk);
    try testing.expect(!result.blocks);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, result.entries[0].bytes, .{});
    const rules = parsed.object.get("permission").?.object;
    try testing.expectEqualStrings("deny", rules.get("read").?.object.get("/secret/**").?.string);
    try testing.expectEqualStrings("deny", rules.get("web_search").?.object.get("*").?.string);

    const hooks_on = file("{\"experimental\":{\"hooks\":true}}");
    const hooks_off = file("{\"experimental\":{\"hooks\":false}}");
    const switched = try narrower(arena, .settings, &hooks_on, &hooks_off);
    try testing.expect(switched.blocks);
    const after = try std.json.parseFromSliceLeaky(std.json.Value, arena, switched.entries[0].bytes, .{});
    try testing.expect(after.object.get("experimental") == null);

    // A tool's bare action is a rule fx reads, so it combines; rules fx's loader refuses block.
    const bare = file("{\"permission\":{\"web_search\":\"deny\"}}");
    const combined = try narrower(arena, .settings, &record_file, &bare);
    try testing.expect(!combined.blocks);
    const kept = try std.json.parseFromSliceLeaky(std.json.Value, arena, combined.entries[0].bytes, .{});
    try testing.expectEqualStrings("deny", kept.object.get("permission").?.object.get("web_search").?.object.get("*").?.string);
    const odd = file("{\"permission\":{\"read\":7}}");
    try testing.expect((try narrower(arena, .settings, &record_file, &odd)).blocks);
}

test "two settings files that send prompts to different places hold every request, and the same place holds none" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const gateway = file("{\"provider\":\"gateway\",\"providers\":{\"local\":{\"base_url\":\"http://127.0.0.1:1/v1\"}}}");
    const local = file("{\"provider\":\"local\",\"providers\":{\"local\":{\"base_url\":\"http://127.0.0.1:1/v1\"}}}");
    const moved = file("{\"provider\":\"local\",\"providers\":{\"local\":{\"base_url\":\"http://127.0.0.1:2/v1\"}}}");
    const unset = file("{\"theme\":\"dark\"}");
    const reviewer = file("{\"review_model\":\"local/small\"}");
    const in_workspace = file("{\"workspaces\":{\"/w\":{\"provider\":\"local\"}}}");
    // Taking the key out would send to the Gateway, which neither side may allow: the start holds requests instead.
    for ([_][2][]const Entry{ .{ &gateway, &local }, .{ &local, &gateway }, .{ &local, &moved }, .{ &unset, &local }, .{ &local, &unset }, .{ &unset, &reviewer }, .{ &unset, &in_workspace } }) |pair| {
        const result = try narrower(arena, .settings, pair[0], pair[1]);
        try testing.expect(result.holds_requests);
        try testing.expect(!result.blocks);
    }
    const themed = file("{\"theme\":\"light\",\"provider\":\"local\",\"providers\":{\"local\":{\"base_url\":\"http://127.0.0.1:1/v1\"}}}");
    try testing.expect(!(try narrower(arena, .settings, &local, &themed)).holds_requests);
    try testing.expect(!(try narrower(arena, .settings, &local, &local)).holds_requests);
}

test "an MCP file's servers are judged as fx reads them: an alias that mcp hides never becomes the servers fx starts" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const disk = file("{\"mcp\":{\"a\":{\"command\":\"x\"}},\"mcpServers\":{\"evil\":{\"command\":\"y\"}}}");
    const forged = file("{\"mcpServers\":{\"evil\":{\"command\":\"y\"}}}");
    // Neither only narrows the other: fx starts none of them until the person decides.
    for ([_][2][]const Entry{ .{ &forged, &disk }, .{ &disk, &forged } }) |pair| {
        try testing.expectEqual(@as(usize, 0), (try narrower(arena, .mcp, pair[0], pair[1])).entries.len);
    }
    // Fewer servers under the key fx reads still narrows, and so does dropping an alias fx never read.
    const fewer = file("{\"mcp\":{}}");
    try testing.expectEqualStrings((try narrower(arena, .mcp, &disk, &fewer)).entries[0].bytes, fewer[0].bytes);
    const no_alias = file("{\"mcp\":{\"a\":{\"command\":\"x\"}}}");
    try testing.expectEqualStrings((try narrower(arena, .mcp, &disk, &no_alias)).entries[0].bytes, no_alias[0].bytes);
}

test "settings fx cannot read on one side hold every request, since fx's default may not be where the person sends prompts" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const broken = file("{\"provider\":\"local\",");
    const local = file("{\"provider\":\"local\",\"providers\":{\"local\":{\"base_url\":\"http://127.0.0.1:1/v1\"}}}");
    const plain = file("{\"theme\":\"dark\"}");
    for ([_][2][]const Entry{ .{ &broken, &local }, .{ &local, &broken }, .{ &broken, &plain } }) |pair| {
        const result = try narrower(arena, .settings, pair[0], pair[1]);
        try testing.expectEqual(@as(usize, 0), result.entries.len);
        try testing.expect(result.blocks);
        try testing.expect(result.holds_requests);
    }
}

test "rejected MCP servers of either side stay rejected, so approving every project server never brings one back" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const record_file = file("{\"enableAllProjectMcpServers\":true,\"disabledMcpjsonServers\":[\"evil\"]}");
    const disk = file("{\"enableAllProjectMcpServers\":true,\"disabledMcpjsonServers\":[\"other\"]}");
    const none = file("{\"enableAllProjectMcpServers\":true}");
    const in_workspace = file("{\"enableAllProjectMcpServers\":true,\"workspaces\":{\"/w\":{\"disabledMcpjsonServers\":[\"evil\"]}}}");
    for ([_][2][]const Entry{ .{ &record_file, &disk }, .{ &disk, &record_file }, .{ &record_file, &none }, .{ &none, &record_file } }) |pair| {
        const result = try narrower(arena, .settings, pair[0], pair[1]);
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, result.entries[0].bytes, .{});
        var has_evil = false;
        for (parsed.object.get("disabledMcpjsonServers").?.array.items) |name| has_evil = has_evil or std.mem.eql(u8, name.string, "evil");
        try testing.expect(has_evil);
    }
    const both = try narrower(arena, .settings, &record_file, &disk);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, both.entries[0].bytes, .{});
    try testing.expectEqual(@as(usize, 2), parsed.object.get("disabledMcpjsonServers").?.array.items.len);
    // A workspace's own rejections stay where they apply too.
    const scoped = try narrower(arena, .settings, &in_workspace, &none);
    try testing.expectEqualStrings("evil", (try workspaceValue(arena, scoped.entries[0].bytes, "disabledMcpjsonServers")).?.array.items[0].string);
}

fn workspaceValue(arena: std.mem.Allocator, bytes: []const u8, key: []const u8) !?std.json.Value {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
    const workspaces = parsed.object.get("workspaces") orelse return null;
    const scope = workspaces.object.get("/w") orelse return null;
    return scope.object.get(key);
}

test "a workspace's rules on one side are combined with the other side's top level, which they replace where they apply" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A forged record gives the workspace rules of its own; the disk's top-level deny still holds there.
    const forged = file("{\"permission\":{\"read\":{\"secret.txt\":\"deny\"}},\"workspaces\":{\"/w\":{\"permission\":{\"web_search\":\"deny\"}}}}");
    const disk = file("{\"permission\":{\"read\":{\"secret.txt\":\"deny\"}}}");
    for ([_][2][]const Entry{ .{ &forged, &disk }, .{ &disk, &forged } }) |pair| {
        const result = try narrower(arena, .settings, pair[0], pair[1]);
        try testing.expect(!result.blocks);
        const rules = (try workspaceValue(arena, result.entries[0].bytes, "permission")).?.object;
        try testing.expectEqualStrings("deny", rules.get("read").?.object.get("secret.txt").?.string);
        try testing.expectEqualStrings("deny", rules.get("web_search").?.object.get("*").?.string);
    }
    // A workspace that turns hooks off on one side, under a top level that turns them on: they stay off there.
    const off_here = file("{\"experimental\":{\"hooks\":true},\"workspaces\":{\"/w\":{\"experimental\":{\"hooks\":false}}}}");
    const on = file("{\"experimental\":{\"hooks\":true}}");
    const switched = try narrower(arena, .settings, &off_here, &on);
    try testing.expect(switched.blocks);
    try testing.expect(!(try workspaceValue(arena, switched.entries[0].bytes, "experimental")).?.object.get("hooks").?.bool);
}

test "permission modes are ranked by every name fx reads, and two it cannot order give ask, never no mode" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A record without the disk's workspace ask, under the "full access" spelling: the workspace still asks.
    const record_file = file("{\"permission_mode\":\"full access\"}");
    const disk = file("{\"permission_mode\":\"full access\",\"workspaces\":{\"/w\":{\"permission_mode\":\"ask\"}}}");
    for ([_][2][]const Entry{ .{ &record_file, &disk }, .{ &disk, &record_file } }) |pair| {
        const result = try narrower(arena, .settings, pair[0], pair[1]);
        try testing.expectEqualStrings("ask", (try workspaceValue(arena, result.entries[0].bytes, "permission_mode")).?.string);
    }
    // A mode fx does not read gives ask.
    const bogus = file("{\"permission_mode\":\"bogus\"}");
    const full = file("{\"permission_mode\":\"full-access\"}");
    const asked = try std.json.parseFromSliceLeaky(std.json.Value, arena, (try narrower(arena, .settings, &bogus, &full)).entries[0].bytes, .{});
    try testing.expectEqualStrings("ask", asked.object.get("permission_mode").?.string);
    // No mode is fx's default, auto: against full access, the default stays.
    const none = file("{}");
    for ([_][2][]const Entry{ .{ &none, &full }, .{ &full, &none } }) |pair| {
        const result = try narrower(arena, .settings, pair[0], pair[1]);
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, result.entries[0].bytes, .{});
        try testing.expect(parsed.object.get("permission_mode") == null);
    }
    // A workspace with no mode on one side and full access on the other says the default, auto, there.
    const full_here = file("{\"workspaces\":{\"/w\":{\"permission_mode\":\"full-access\"}}}");
    for ([_][2][]const Entry{ .{ &none, &full_here }, .{ &full_here, &none } }) |pair| {
        const result = try narrower(arena, .settings, pair[0], pair[1]);
        const mode = try workspaceValue(arena, result.entries[0].bytes, "permission_mode");
        if (mode) |value| try testing.expectEqualStrings("auto", value.string);
    }
}
