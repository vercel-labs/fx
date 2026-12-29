//! The values set in fx's settings files as dotted `key=value` entries, for
//! `fx config list` and `fx config get`.

const std = @import("std");
const env_settings = @import("env_settings.zig");
const experiment_build = @import("experiment_build.zig");
const settings_keys = @import("settings_keys.zig");

const Allocator = std.mem.Allocator;

pub const Origin = enum {
    /// A project `.fx.json`.
    project,
    /// The top level of the profile `settings.json`.
    global,
    /// This workspace's override inside the profile `settings.json`.
    workspace,
    /// An `FX_*` variable set for this process.
    env,
    /// Nothing sets it, so fx uses its built-in value.
    default,
};

pub const Scope = enum { all, global, workspace };

pub const Entry = struct {
    /// Dotted key under its current name, such as `status_line.context`.
    key: []const u8,
    /// Borrowed from the parsed file or the environment.
    value: std.json.Value,
    origin: Origin,
    /// The variable an `env` entry comes from, such as `FX_MAX_AGENT_STEPS`.
    variable: ?[]const u8 = null,
};

pub const Files = struct {
    /// The parsed profile `settings.json`, or null when it is absent.
    profile: ?std.json.Value = null,
    /// The parsed project `.fx.json`, or null when it is absent.
    project: ?std.json.Value = null,
    /// The workspace whose override applies, as `workspaces` stores it.
    workspace_root: []const u8,
};

pub const Entries = struct {
    items: []Entry,

    pub fn deinit(self: *Entries, alloc: Allocator) void {
        for (self.items) |entry| alloc.free(entry.key);
        alloc.free(self.items);
        self.* = undefined;
    }
};

/// Every value set in `files` for `scope`, lowest precedence first: the
/// project-safe keys of `.fx.json`, the profile's own settings, then this
/// workspace's override. A key that repeats takes its last entry. Unknown and
/// retired keys are left out; `settings_keys.findUnknown` reports them.
/// Caller deinits the result, whose values borrow from `files`.
pub fn collect(alloc: Allocator, files: Files, scope: Scope) !Entries {
    return collectFor(alloc, files, scope, experiment_build.included);
}

fn collectFor(alloc: Allocator, files: Files, scope: Scope, comptime include_experiments: bool) !Entries {
    var list: std.ArrayList(Entry) = .empty;
    errdefer {
        for (list.items) |entry| alloc.free(entry.key);
        list.deinit(alloc);
    }

    if (scope == .all) {
        if (files.project) |project| {
            if (project == .object) try appendSettings(alloc, &list, project.object, .project, include_experiments);
        }
    }
    if (files.profile) |profile| {
        if (profile == .object) {
            if (scope != .workspace) try appendSettings(alloc, &list, profile.object, .global, include_experiments);
            if (scope != .global) {
                if (workspaceOverride(profile.object, files.workspace_root)) |override| {
                    try appendSettings(alloc, &list, override, .workspace, include_experiments);
                }
            }
        }
    }
    return .{ .items = try list.toOwnedSlice(alloc) };
}

/// Adds the `FX_*` setting overrides as the last, highest-precedence entries,
/// as fx applies them. Their values stay borrowed from `overrides`.
pub fn appendEnv(alloc: Allocator, entries: *Entries, overrides: []const env_settings.Override) !void {
    if (overrides.len == 0) return;
    const start = entries.items.len;
    const grown = try alloc.alloc(Entry, start + overrides.len);
    errdefer alloc.free(grown);
    @memcpy(grown[0..start], entries.items);
    var added: usize = 0;
    errdefer for (grown[start..][0..added]) |entry| alloc.free(entry.key);
    for (overrides, grown[start..]) |override, *slot| {
        slot.* = .{ .key = try alloc.dupe(u8, override.key), .value = override.value, .origin = .env, .variable = override.variable };
        added += 1;
    }
    alloc.free(entries.items);
    entries.items = grown;
}

/// The entries for `key` and the keys under it, such as every `status_line.*`
/// for `status_line`, keeping only the entry fx uses for each. Caller frees the
/// returned slice; its entries borrow from `entries`.
pub fn lookup(alloc: Allocator, entries: []const Entry, key: []const u8) ![]Entry {
    var found: std.ArrayList(Entry) = .empty;
    errdefer found.deinit(alloc);
    for (entries, 0..) |entry, index| {
        if (!coveredBy(entry.key, key)) continue;
        if (overriddenLater(entries[index + 1 ..], entry.key)) continue;
        try found.append(alloc, entry);
    }
    return found.toOwnedSlice(alloc);
}

fn coveredBy(entry_key: []const u8, key: []const u8) bool {
    if (!std.mem.startsWith(u8, entry_key, key)) return false;
    return entry_key.len == key.len or entry_key[key.len] == '.';
}

fn overriddenLater(rest: []const Entry, key: []const u8) bool {
    for (rest) |later| {
        if (std.mem.eql(u8, later.key, key)) return true;
    }
    return false;
}

fn workspaceOverride(profile: std.json.ObjectMap, workspace_root: []const u8) ?std.json.ObjectMap {
    const workspaces = profile.get("workspaces") orelse return null;
    if (workspaces != .object) return null;
    const override = workspaces.object.get(workspace_root) orelse return null;
    if (override != .object) return null;
    return override.object;
}

fn appendSettings(alloc: Allocator, list: *std.ArrayList(Entry), object: std.json.ObjectMap, origin: Origin, comptime include_experiments: bool) !void {
    const key_list = comptime settings_keys.keysFor(include_experiments);
    var iterator = object.iterator();
    while (iterator.next()) |entry| {
        const name = entry.key_ptr.*;
        const key = settings_keys.findIn(&key_list, name) orelse continue;
        switch (key.where) {
            .retired, .editor => continue,
            .profile => if (origin == .project) continue,
            .project_safe => {},
        }
        // fx reads such a key only from the profile's top level.
        if (origin == .workspace and key.top_level_only) continue;
        // Workspace overrides are shown as their own origin.
        if (std.mem.eql(u8, name, "workspaces")) continue;
        if (key.renamedTo()) |current| {
            try appendRenamed(alloc, list, entry.value_ptr.*, object.get(current), settings_keys.findIn(&key_list, current).?, origin);
            continue;
        }
        try appendValue(alloc, list, name, entry.value_ptr.*, origin, key);
    }
}

/// Shows a setting saved under its older name, such as `statusLine`, under its
/// current one, leaving out each value the current key also sets, since that
/// one wins, and each bad switch, which fx ignores.
fn appendRenamed(
    alloc: Allocator,
    list: *std.ArrayList(Entry),
    older: std.json.Value,
    current: ?std.json.Value,
    key: settings_keys.Key,
    origin: Origin,
) !void {
    if (older != .object) {
        if (current == null) try appendValue(alloc, list, key.name, older, origin, key);
        return;
    }
    const shadow: ?std.json.ObjectMap = if (current) |value| (if (value == .object) value.object else null) else null;
    var iterator = older.object.iterator();
    while (iterator.next()) |child| {
        if (!key.hasChild(child.key_ptr.*)) continue;
        if (shadow) |object| if (object.contains(child.key_ptr.*)) continue;
        if (settings_keys.badOlderSwitch(key, child.key_ptr.*, child.value_ptr.*)) continue;
        const child_key = try std.mem.concat(alloc, u8, &.{ key.name, ".", child.key_ptr.* });
        defer alloc.free(child_key);
        try appendValue(alloc, list, child_key, child.value_ptr.*, origin, null);
    }
}

fn appendValue(
    alloc: Allocator,
    list: *std.ArrayList(Entry),
    key: []const u8,
    value: std.json.Value,
    origin: Origin,
    setting: ?settings_keys.Key,
) !void {
    if (value == .object and value.object.count() > 0) {
        var iterator = value.object.iterator();
        while (iterator.next()) |child| {
            if (std.mem.eql(u8, key, "tool_placement") and @import("tool_placement.zig").disabled(child.key_ptr.*)) continue;
            if (setting) |known| {
                if (known.children().len > 0 and !known.hasChild(child.key_ptr.*)) continue;
                if (known.hasSecretChild(child.key_ptr.*)) {
                    // Secret experiment switches apply only as top-level profile booleans.
                    if (origin != .global or child.value_ptr.* != .bool) continue;
                }
            }
            const child_key = try std.mem.concat(alloc, u8, &.{ key, ".", child.key_ptr.* });
            defer alloc.free(child_key);
            try appendValue(alloc, list, child_key, child.value_ptr.*, origin, null);
        }
        return;
    }
    try list.ensureUnusedCapacity(alloc, 1);
    list.appendAssumeCapacity(.{ .key = try alloc.dupe(u8, key), .value = value, .origin = origin });
}

fn parseForTest(text: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, std.testing.allocator, text, .{});
}

test "entries follow precedence and flatten nested values" {
    const alloc = std.testing.allocator;
    var profile = try parseForTest(
        \\{"fast_mode":true,"maxxing_mode":1,"fast_mdoe":2,"model":"a/b",
        \\ "status_line":{"context":true,"contxt":false},
        \\ "models":{"codex":"gpt"},"provider_order":["x","y"],
        \\ "workspaces":{"/w":{"fast_mode":false,"effort":"high"},"/other":{"effort":"low"}}}
    );
    defer profile.deinit();
    var project = try parseForTest(
        \\{"max_agent_steps":5,"model":"ignored/in-project","fast_mdoe":1}
    );
    defer project.deinit();

    var entries = try collect(alloc, .{ .profile = profile.value, .project = project.value, .workspace_root = "/w" }, .all);
    defer entries.deinit(alloc);

    const expected = [_]struct { key: []const u8, origin: Origin }{
        .{ .key = "max_agent_steps", .origin = .project },
        .{ .key = "fast_mode", .origin = .global },
        .{ .key = "model", .origin = .global },
        .{ .key = "status_line.context", .origin = .global },
        .{ .key = "models.codex", .origin = .global },
        .{ .key = "provider_order", .origin = .global },
        .{ .key = "fast_mode", .origin = .workspace },
        .{ .key = "effort", .origin = .workspace },
    };
    try std.testing.expectEqual(expected.len, entries.items.len);
    for (expected, entries.items) |want, got| {
        try std.testing.expectEqualStrings(want.key, got.key);
        try std.testing.expectEqual(want.origin, got.origin);
    }
    try std.testing.expect(entries.items[5].value == .array);
}

test "an older name shows under the current one, which wins any value both set" {
    const alloc = std.testing.allocator;
    var profile = try parseForTest(
        \\{"status_line":{"context":true},"statusLine":{"context":false,"session":true,"workspace":"yes"},
        \\ "notifications":{"max":true},
        \\ "workspaces":{"/w":{"notifications":{"turn_end":true}}}}
    );
    defer profile.deinit();
    var entries = try collect(alloc, .{ .profile = profile.value, .workspace_root = "/w" }, .all);
    defer entries.deinit(alloc);

    const expected = [_]struct { key: []const u8, value: bool, origin: Origin }{
        .{ .key = "status_line.context", .value = true, .origin = .global },
        .{ .key = "status_line.session", .value = true, .origin = .global },
        .{ .key = "sound.max", .value = true, .origin = .global },
        .{ .key = "sound.turn_end", .value = true, .origin = .workspace },
    };
    try std.testing.expectEqual(expected.len, entries.items.len);
    for (expected, entries.items) |want, got| {
        try std.testing.expectEqualStrings(want.key, got.key);
        try std.testing.expectEqual(want.value, got.value.bool);
        try std.testing.expectEqual(want.origin, got.origin);
    }
}

test "scopes pick the profile's own settings or this workspace's override" {
    const alloc = std.testing.allocator;
    var profile = try parseForTest(
        \\{"fast_mode":true,"workspaces":{"/w":{"effort":"high"}}}
    );
    defer profile.deinit();
    var project = try parseForTest(
        \\{"max_agent_steps":5}
    );
    defer project.deinit();
    const files: Files = .{ .profile = profile.value, .project = project.value, .workspace_root = "/w" };

    var global = try collect(alloc, files, .global);
    defer global.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), global.items.len);
    try std.testing.expectEqualStrings("fast_mode", global.items[0].key);

    var workspace = try collect(alloc, files, .workspace);
    defer workspace.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), workspace.items.len);
    try std.testing.expectEqualStrings("effort", workspace.items[0].key);

    var none = try collect(alloc, .{ .workspace_root = "/w" }, .all);
    defer none.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), none.items.len);
}

test "a workspace override never shows a key that only the top level sets" {
    const alloc = std.testing.allocator;
    var profile = try parseForTest(
        \\{"fast_talker":{"codex":{"model":"top/model"}},
        \\ "workspaces":{"/w":{"fast_talker":{"codex":{"model":"ignored/model"}},
        \\ "gateway_endpoint":{"base_url":"http://127.0.0.1:1"},"providers":{"local":{}},
        \\ "shortcuts":{"alt+m":"/fast"},"effort":"high"}}}
    );
    defer profile.deinit();
    const files: Files = .{ .profile = profile.value, .workspace_root = "/w" };

    var workspace = try collect(alloc, files, .workspace);
    defer workspace.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), workspace.items.len);
    try std.testing.expectEqualStrings("effort", workspace.items[0].key);

    var all = try collect(alloc, files, .all);
    defer all.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), all.items.len);
    try std.testing.expectEqualStrings("fast_talker.codex.model", all.items[0].key);
    try std.testing.expectEqualStrings("top/model", all.items[0].value.string);
    try std.testing.expectEqual(Origin.global, all.items[0].origin);
}

test "secret experiment entries require a top-level profile boolean" {
    const alloc = std.testing.allocator;
    var project = try parseForTest("{\"experimental\":{\"walkie_talkie\":true}}");
    defer project.deinit();

    // Workspace-only secret experiment is dropped while non-secret workspace switches stay.
    {
        var profile = try parseForTest(
            \\{"workspaces":{"/w":{"experimental":{"walkie_talkie":true,"hooks":true}}}}
        );
        defer profile.deinit();
        const files: Files = .{ .profile = profile.value, .project = project.value, .workspace_root = "/w" };
        for ([_]Scope{ .all, .workspace }) |scope| {
            var entries = try collect(alloc, files, scope);
            defer entries.deinit(alloc);
            try std.testing.expectEqual(@as(usize, 1), entries.items.len);
            try std.testing.expectEqualStrings("experimental.hooks", entries.items[0].key);
            try std.testing.expectEqual(Origin.workspace, entries.items[0].origin);
        }
    }

    // Workspace override cannot shadow a top-level boolean secret experiment.
    {
        var profile = try parseForTest(
            \\{"experimental":{"walkie_talkie":true},
            \\ "workspaces":{"/w":{"experimental":{"walkie_talkie":false}}}}
        );
        defer profile.deinit();
        var entries = try collect(alloc, .{ .profile = profile.value, .project = project.value, .workspace_root = "/w" }, .all);
        defer entries.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), entries.items.len);
        try std.testing.expectEqualStrings("experimental.walkie_talkie", entries.items[0].key);
        try std.testing.expectEqual(Origin.global, entries.items[0].origin);
        try std.testing.expect(entries.items[0].value == .bool and entries.items[0].value.bool);
    }

    // Top-level false stays visible as a global boolean.
    {
        var profile = try parseForTest("{\"experimental\":{\"walkie_talkie\":false}}");
        defer profile.deinit();
        var entries = try collect(alloc, .{ .profile = profile.value, .workspace_root = "/w" }, .all);
        defer entries.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), entries.items.len);
        try std.testing.expect(entries.items[0].value == .bool and !entries.items[0].value.bool);
    }

    // Non-boolean top-level values (including nested objects) are dropped.
    for ([_][]const u8{
        "{\"experimental\":{\"walkie_talkie\":\"true\"}}",
        "{\"experimental\":{\"walkie_talkie\":1}}",
        "{\"experimental\":{\"walkie_talkie\":null}}",
        "{\"experimental\":{\"walkie_talkie\":[]}}",
        "{\"experimental\":{\"walkie_talkie\":{\"nested\":true}}}",
    }) |json| {
        var profile = try parseForTest(json);
        defer profile.deinit();
        for ([_]Scope{ .all, .global }) |scope| {
            var entries = try collect(alloc, .{ .profile = profile.value, .workspace_root = "/w" }, scope);
            defer entries.deinit(alloc);
            try std.testing.expectEqual(@as(usize, 0), entries.items.len);
        }
    }
}

test "lookup keeps the entry fx uses for each key under the name" {
    const alloc = std.testing.allocator;
    var profile = try parseForTest(
        \\{"fast_mode":true,"status_line":{"context":true,"session":true},
        \\ "provider":"codex","provider_order":["x"],
        \\ "workspaces":{"/w":{"fast_mode":false,"status_line":{"context":false}}}}
    );
    defer profile.deinit();
    var entries = try collect(alloc, .{ .profile = profile.value, .workspace_root = "/w" }, .all);
    defer entries.deinit(alloc);

    const fast = try lookup(alloc, entries.items, "fast_mode");
    defer alloc.free(fast);
    try std.testing.expectEqual(@as(usize, 1), fast.len);
    try std.testing.expectEqual(Origin.workspace, fast[0].origin);
    try std.testing.expect(!fast[0].value.bool);

    const status = try lookup(alloc, entries.items, "status_line");
    defer alloc.free(status);
    try std.testing.expectEqual(@as(usize, 2), status.len);
    try std.testing.expectEqualStrings("status_line.session", status[0].key);
    try std.testing.expectEqual(Origin.global, status[0].origin);
    try std.testing.expectEqualStrings("status_line.context", status[1].key);
    try std.testing.expectEqual(Origin.workspace, status[1].origin);

    const provider = try lookup(alloc, entries.items, "provider");
    defer alloc.free(provider);
    try std.testing.expectEqual(@as(usize, 1), provider.len);
    try std.testing.expectEqualStrings("codex", provider[0].value.string);

    const missing = try lookup(alloc, entries.items, "effort");
    defer alloc.free(missing);
    try std.testing.expectEqual(@as(usize, 0), missing.len);
}

test "collect frees its keys when it runs out of memory" {
    var profile = try parseForTest(
        \\{"fast_mode":true,"status_line":{"context":true},"models":{"codex":"gpt"},
        \\ "workspaces":{"/w":{"effort":"high"}}}
    );
    defer profile.deinit();
    try std.testing.checkAllAllocationFailures(
        @import("../shared/testing_allocator.zig").no_resize,
        struct {
            fn run(alloc: Allocator, value: std.json.Value) !void {
                var entries = try collect(alloc, .{ .profile = value, .workspace_root = "/w" }, .all);
                entries.deinit(alloc);
            }
        }.run,
        .{profile.value},
    );
}

test "stable collect omits experimental and experimental-only secondary settings" {
    const alloc = std.testing.allocator;
    var profile = try parseForTest(
        \\{"fast_mode":true,"env_allow":["GH_TOKEN"],"sandbox_team":"acme","sandbox_project":"web",
        \\ "experimental":{"hooks":true,"inline_tool_images":true,"sandbox_execution":true}}
    );
    defer profile.deinit();
    var entries = try collectFor(alloc, .{ .profile = profile.value, .workspace_root = "/w" }, .all, false);
    defer entries.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), entries.items.len);
    try std.testing.expectEqualStrings("fast_mode", entries.items[0].key);
}
