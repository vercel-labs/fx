//! The guarded keys of a settings file, read as data: each key's value in a canonical JSON form, at the top level and
//! under each `workspaces["<root>"]`. Pure: bytes in, entries out.

const std = @import("std");
const items = @import("items.zig");

/// One guarded key's value. `workspace` is null for the top level. All strings belong to the caller's arena.
pub const Entry = struct {
    workspace: ?[]const u8,
    key: []const u8,
    /// Canonical JSON: object keys sorted, no spaces.
    value: []const u8,
};

pub const Extracted = union(enum) {
    /// No file.
    absent,
    /// The file is not a JSON object fx can read: compared as raw bytes.
    unreadable,
    entries: []const Entry,
};

/// The guarded entries of `item` in `bytes`, in a stable order. Memory belongs to `arena`.
pub fn extract(arena: std.mem.Allocator, item: items.Item, bytes: ?[]const u8) std.mem.Allocator.Error!Extracted {
    const text = bytes orelse return .absent;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .unreadable,
    };
    if (parsed != .object) return .unreadable;
    var out: std.ArrayList(Entry) = .empty;
    try appendScope(arena, &out, item, null, parsed.object);
    if (items.hasWorkspaceScope(item)) {
        if (parsed.object.get("workspaces")) |workspaces| if (workspaces == .object) {
            for (try sortedKeys(arena, workspaces.object)) |name| {
                const scope = workspaces.object.get(name).?;
                if (scope == .object) try appendScope(arena, &out, item, name, scope.object);
            }
        };
    }
    return .{ .entries = out.items };
}

fn appendScope(arena: std.mem.Allocator, out: *std.ArrayList(Entry), item: items.Item, workspace: ?[]const u8, object: std.json.ObjectMap) !void {
    for (items.guardedKeys(item)) |key| {
        const value = object.get(key) orelse continue;
        // fx takes the last permission rule that matches, so the rules' order is part of their meaning.
        const text = if (std.mem.eql(u8, key, "permission")) try ordered(arena, value) else try canonical(arena, value);
        try out.append(arena, .{ .workspace = workspace, .key = key, .value = text });
    }
}

/// Whether a workspace's value of `key` replaces the top level's, as fx reads its settings
/// (`config_runtime.mergeWorkspaceOverridesFromValue`): `experimental` flag by flag, the others whole. The other guarded
/// keys are each workspace's own.
pub fn inheritsTopLevel(key: []const u8) bool {
    const inherited = [_][]const u8{ "permission", "permission_mode", "provider", "providers", "review_model", "yolo_acknowledged", "skill_symlink_authorities", "experimental" };
    for (inherited) |name| if (std.mem.eql(u8, name, key)) return true;
    return false;
}

/// Every workspace that `a` or `b` names, each once.
pub fn workspaceNames(arena: std.mem.Allocator, a: []const Entry, b: []const Entry) std.mem.Allocator.Error![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for ([_][]const Entry{ a, b }) |entries| for (entries) |entry| {
        const name = entry.workspace orelse continue;
        for (names.items) |seen| {
            if (std.mem.eql(u8, seen, name)) break;
        } else try names.append(arena, name);
    };
    return names.items;
}

/// `entries` as they apply in each of `workspaces`: the top level's entries, then each workspace's, where a key the
/// workspace inherits and does not set takes the top level's value, and its `experimental` takes the top level's flags
/// beneath its own. Memory belongs to `arena`.
pub fn effective(arena: std.mem.Allocator, entries: []const Entry, workspaces: []const []const u8) std.mem.Allocator.Error![]const Entry {
    var out: std.ArrayList(Entry) = .empty;
    for (entries) |entry| if (entry.workspace == null) try out.append(arena, entry);
    for (workspaces) |workspace| {
        for (entries) |entry| {
            const own = entry.workspace orelse continue;
            if (!std.mem.eql(u8, own, workspace)) continue;
            const top = find(entries, null, entry.key);
            const value = if (std.mem.eql(u8, entry.key, "experimental") and top != null) try flagsOver(arena, top.?.value, entry.value) else entry.value;
            try out.append(arena, .{ .workspace = workspace, .key = entry.key, .value = value });
        }
        for (entries) |entry| {
            if (entry.workspace != null or !inheritsTopLevel(entry.key)) continue;
            if (find(entries, workspace, entry.key) != null) continue;
            try out.append(arena, .{ .workspace = workspace, .key = entry.key, .value = entry.value });
        }
    }
    return out.items;
}

/// The top level's `experimental` flags with a workspace's own over them, as canonical JSON; the workspace's value
/// alone when either is not an object.
fn flagsOver(arena: std.mem.Allocator, top_text: []const u8, own_text: []const u8) std.mem.Allocator.Error![]const u8 {
    const top = std.json.parseFromSliceLeaky(std.json.Value, arena, top_text, .{}) catch return own_text;
    const own = std.json.parseFromSliceLeaky(std.json.Value, arena, own_text, .{}) catch return own_text;
    if (top != .object or own != .object) return own_text;
    var merged: std.json.ObjectMap = .empty;
    for (top.object.keys(), top.object.values()) |name, value| try merged.put(arena, name, value);
    for (own.object.keys(), own.object.values()) |name, value| try merged.put(arena, name, value);
    return canonical(arena, .{ .object = merged });
}

/// The entry for `key` in `workspace` (null: top level), or null.
pub fn find(entries: []const Entry, workspace: ?[]const u8, key: []const u8) ?Entry {
    for (entries) |entry| {
        if (!std.mem.eql(u8, entry.key, key)) continue;
        if (!optionalEql(entry.workspace, workspace)) continue;
        return entry;
    }
    return null;
}

pub fn optionalEql(a: ?[]const u8, b: ?[]const u8) bool {
    const left = a orelse return b == null;
    const right = b orelse return false;
    return std.mem.eql(u8, left, right);
}

/// Whether two extractions hold the same guarded values.
pub fn sameEntries(a: []const Entry, b: []const Entry) bool {
    if (a.len != b.len) return false;
    for (a) |entry| {
        const other = find(b, entry.workspace, entry.key) orelse return false;
        if (!std.mem.eql(u8, entry.value, other.value)) return false;
    }
    return true;
}

/// `value` as compact JSON with object keys sorted, so two files that differ only in key order or spacing compare
/// equal. Memory belongs to `arena`.
pub fn canonical(arena: std.mem.Allocator, value: std.json.Value) std.mem.Allocator.Error![]const u8 {
    return compact(arena, value, .sorted);
}

/// `value` as compact JSON with object keys in their order in the file, for values whose order has meaning.
pub fn ordered(arena: std.mem.Allocator, value: std.json.Value) std.mem.Allocator.Error![]const u8 {
    return compact(arena, value, .as_written);
}

const KeyOrder = enum { sorted, as_written };

fn compact(arena: std.mem.Allocator, value: std.json.Value, order: KeyOrder) std.mem.Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    writeCompact(arena, &out.writer, value, order) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        error.OutOfMemory => return error.OutOfMemory,
    };
    return out.written();
}

fn writeCompact(arena: std.mem.Allocator, writer: *std.Io.Writer, value: std.json.Value, order: KeyOrder) (std.Io.Writer.Error || std.mem.Allocator.Error)!void {
    switch (value) {
        .object => |object| {
            try writer.writeByte('{');
            const names = switch (order) {
                .sorted => try sortedKeys(arena, object),
                .as_written => object.keys(),
            };
            for (names, 0..) |name, index| {
                if (index > 0) try writer.writeByte(',');
                try std.json.Stringify.value(name, .{}, writer);
                try writer.writeByte(':');
                try writeCompact(arena, writer, object.get(name).?, order);
            }
            try writer.writeByte('}');
        },
        .array => |array| {
            try writer.writeByte('[');
            for (array.items, 0..) |element, index| {
                if (index > 0) try writer.writeByte(',');
                try writeCompact(arena, writer, element, order);
            }
            try writer.writeByte(']');
        },
        else => try std.json.Stringify.value(value, .{}, writer),
    }
}

fn sortedKeys(arena: std.mem.Allocator, object: std.json.ObjectMap) std.mem.Allocator.Error![]const []const u8 {
    const names = try arena.alloc([]const u8, object.count());
    for (object.keys(), 0..) |name, index| names[index] = name;
    std.mem.sort([]const u8, names, {}, lessThan);
    return names;
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

test "guarded keys are read at the top level and per workspace, and other keys are left out" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        \\{"theme":"dark","permission_mode":"auto","experimental":{"mods":true,"hooks":false},
        \\ "workspaces":{"/w":{"enabledMcpjsonServers":["docs"],"max_agent_steps":3}}}
    ;
    const extracted = try extract(arena, .settings, text);
    const entries = extracted.entries;
    try std.testing.expectEqual(@as(usize, 3), entries.len);
    try std.testing.expectEqualStrings("\"auto\"", find(entries, null, "permission_mode").?.value);
    try std.testing.expectEqualStrings("{\"hooks\":false,\"mods\":true}", find(entries, null, "experimental").?.value);
    try std.testing.expectEqualStrings("[\"docs\"]", find(entries, "/w", "enabledMcpjsonServers").?.value);
    try std.testing.expect(find(entries, null, "theme") == null);

    const reordered = try extract(arena, .settings, "{\"experimental\":{\"hooks\":false,\"mods\":true},\"theme\":\"light\",\"permission_mode\":\"auto\",\"workspaces\":{\"/w\":{\"enabledMcpjsonServers\":[\"docs\"]}}}");
    try std.testing.expect(sameEntries(entries, reordered.entries));
    try std.testing.expectEqual(Extracted.unreadable, try extract(arena, .settings, "not json"));
    try std.testing.expectEqual(Extracted.absent, try extract(arena, .settings, null));
}

test "claude settings guard only their hooks" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const extracted = try extract(arena_state.allocator(), .claude_settings, "{\"hooks\":{},\"permissions\":{\"allow\":[\"x\"]},\"workspaces\":{\"/w\":{\"hooks\":1}}}");
    try std.testing.expectEqual(@as(usize, 1), extracted.entries.len);
    try std.testing.expectEqualStrings("hooks", extracted.entries[0].key);
}
