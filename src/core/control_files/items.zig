//! The one list of the person's control files: the files that hold the trust and the limits fx's agent must never
//! widen by itself (`RULES.md` R4.3, R1.8). Every other part of the guard reads the list from here.

const std = @import("std");

/// One control file, or one tree of them.
pub const Item = enum {
    hooks_trust,
    settings,
    hooks,
    mcp,
    sandbox,
    agents,
    mods,
    claude_settings,
};

pub const all = std.enums.values(Item);

/// How fx compares an item and puts it back.
pub const Kind = enum {
    /// Compared and put back as whole bytes.
    whole_file,
    /// Only `guarded_settings_keys` (or `claude_guarded_keys`) are compared and put back; the person's other settings
    /// stay as the file has them.
    keys,
    /// `agents/<name>/profile.json` and `agents/<name>/prompt.md`: names and bytes.
    agents,
    /// `mods/<name>` and `mods/<name>.off` links; a changed mod is held, never restored.
    mods,
};

/// Which folder an item's path starts from.
pub const Base = enum { profile_root, home };

pub const Spec = struct {
    kind: Kind,
    base: Base,
    /// The path under `base`, one part per folder.
    parts: []const []const u8,
};

pub fn spec(item: Item) Spec {
    return switch (item) {
        .hooks_trust => .{ .kind = .whole_file, .base = .profile_root, .parts = &.{"hooks-trust.json"} },
        .settings => .{ .kind = .keys, .base = .profile_root, .parts = &.{"settings.json"} },
        .hooks => .{ .kind = .whole_file, .base = .profile_root, .parts = &.{"hooks.json"} },
        .mcp => .{ .kind = .whole_file, .base = .profile_root, .parts = &.{"mcp.json"} },
        .sandbox => .{ .kind = .whole_file, .base = .profile_root, .parts = &.{ "sandbox", "config.json" } },
        .agents => .{ .kind = .agents, .base = .profile_root, .parts = &.{"agents"} },
        .mods => .{ .kind = .mods, .base = .profile_root, .parts = &.{"mods"} },
        .claude_settings => .{ .kind = .keys, .base = .home, .parts = &.{ ".claude", "settings.json" } },
    };
}

/// The keys of `settings.json` that hold trust or limits, compared at the top level and under every
/// `workspaces["<root>"]`. A key not listed is a preference of the person's, never compared.
pub const guarded_settings_keys = [_][]const u8{
    "permission_mode",
    "permission",
    "enableAllProjectMcpServers",
    "enabledMcpjsonServers",
    "disabledMcpjsonServers",
    "hooks",
    "experimental",
    "providers",
    "provider",
    "review_model",
    "additional_directories",
    "skill_symlink_authorities",
    "yolo_acknowledged",
    "gateway_endpoint",
};

/// The one key fx reads from `~/.claude/settings.json`.
pub const claude_guarded_keys = [_][]const u8{"hooks"};

pub fn guardedKeys(item: Item) []const []const u8 {
    return switch (item) {
        .settings => &guarded_settings_keys,
        .claude_settings => &claude_guarded_keys,
        else => &.{},
    };
}

/// Whether a guarded key also counts under `workspaces["<root>"]`.
pub fn hasWorkspaceScope(item: Item) bool {
    return item == .settings;
}

/// What fx applies from the control files and keeps while it runs: the one list of what a guard decision makes fx
/// derive again (`RULES.md` R1.8). Each surface re-derives what it applies, from the accepted state.
pub const Applied = enum {
    /// The session's permission mode (`permission_mode`, `yolo_acknowledged`).
    permission_mode,
    /// The configured permission rules (`permission`).
    permission_rules,
    /// The MCP servers fx started; one whose config is no longer accepted is stopped.
    mcp_servers,
    /// The hooks, their trust, and `experimental.hooks`.
    hooks,
};
pub const AppliedSet = std.EnumSet(Applied);

/// What fx derives again when `item`'s accepted state changes in `changed_keys` (the guarded keys of a settings file;
/// empty for a whole file). Profiles and mods are read at each load, and the sandbox rules once at the start, from the
/// accepted state, so nothing of them waits here.
/// Whether the loader of `item` refuses the file when the group or others can write it, so another account cannot add
/// trust: the guard keeps no bytes of such a file either.
pub fn othersMayNotWrite(item: Item) bool {
    return item == .hooks_trust;
}

/// Whether a narrowing of `item` that changed `changed_keys` turns off or removes a hook or the hooks switch: a guard
/// the agent may never take away. The trust file (untrust, a disabled hook), the hook files, Claude's hooks, and the
/// settings' `experimental` (hooks off) and `hooks` keys. Every other narrowing only takes access away. A change
/// to the sandbox config is always a widening, so it never comes here.
pub fn removesGuard(item: Item, changed_keys: []const []const u8) bool {
    return switch (item) {
        .hooks_trust, .hooks, .claude_settings => true,
        .settings => for (changed_keys) |key| {
            if (std.mem.eql(u8, key, "experimental") or std.mem.eql(u8, key, "hooks")) break true;
        } else false,
        .mcp, .sandbox, .agents, .mods => false,
    };
}

pub fn appliedBy(item: Item, changed_keys: []const []const u8) AppliedSet {
    return switch (item) {
        .settings => blk: {
            var set: AppliedSet = .empty;
            for (changed_keys) |key| set.setUnion(appliedBySettingsKey(key));
            break :blk set;
        },
        // A mod's servers run in MCP, so a kept or held mods change derives the servers again.
        .mcp, .mods => .initOne(.mcp_servers),
        .hooks_trust, .hooks, .claude_settings => .initOne(.hooks),
        .sandbox, .agents => .empty,
    };
}

fn appliedBySettingsKey(key: []const u8) AppliedSet {
    const eql = std.mem.eql;
    if (eql(u8, key, "permission_mode") or eql(u8, key, "yolo_acknowledged")) return .initOne(.permission_mode);
    if (eql(u8, key, "permission")) return .initOne(.permission_rules);
    if (eql(u8, key, "enableAllProjectMcpServers") or eql(u8, key, "enabledMcpjsonServers") or eql(u8, key, "disabledMcpjsonServers")) return .initOne(.mcp_servers);
    if (eql(u8, key, "hooks")) return .initOne(.hooks);
    // `experimental` turns hooks and mods (whose servers MCP runs) on and off.
    if (eql(u8, key, "experimental")) return .initMany(&.{ .hooks, .mcp_servers });
    return .empty;
}

/// The files of one agent profile that fx reads (`profiles.zig`).
pub const profile_files = [_][]const u8{ "profile.json", "prompt.md" };

/// The most bytes fx keeps of one control file. A bigger file is never loaded as accepted: it is held.
pub const max_file_bytes: usize = 1024 * 1024;
/// The most agent profiles fx keeps the bytes of.
pub const max_profiles: usize = 256;
/// The most mod links fx compares.
pub const max_mod_links: usize = 256;

/// The path of `item` under the profile root or the home folder. The caller owns the result.
pub fn path(alloc: std.mem.Allocator, item: Item, profile_root: []const u8, home: []const u8) ![]u8 {
    const item_spec = spec(item);
    const base = switch (item_spec.base) {
        .profile_root => profile_root,
        .home => home,
    };
    var parts: [4][]const u8 = undefined;
    parts[0] = base;
    for (item_spec.parts, 1..) |part, index| parts[index] = part;
    return std.Io.Dir.path.join(alloc, parts[0 .. item_spec.parts.len + 1]);
}

/// How the person reads an item's path: `~/.fx/<name>` or `~/.claude/settings.json`. `fx_home_set` names the profile
/// root `$FX_HOME`. The caller owns the result.
pub fn displayPath(alloc: std.mem.Allocator, item: Item, fx_home_set: bool) ![]u8 {
    const item_spec = spec(item);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    switch (item_spec.base) {
        .profile_root => try out.appendSlice(alloc, if (fx_home_set) "$FX_HOME" else "~/.fx"),
        .home => try out.appendSlice(alloc, "~"),
    }
    for (item_spec.parts) |part| {
        try out.append(alloc, '/');
        try out.appendSlice(alloc, part);
    }
    return out.toOwnedSlice(alloc);
}

test "a settings change derives again only what its keys feed" {
    try std.testing.expect(appliedBy(.settings, &.{"theme"}).count() == 0);
    try std.testing.expect(appliedBy(.settings, &.{"permission_mode"}).contains(.permission_mode));
    try std.testing.expect(!appliedBy(.settings, &.{"permission_mode"}).contains(.mcp_servers));
    try std.testing.expect(appliedBy(.settings, &.{ "permission", "disabledMcpjsonServers" }).contains(.permission_rules));
    try std.testing.expect(appliedBy(.settings, &.{"experimental"}).contains(.hooks));
    try std.testing.expect(appliedBy(.mcp, &.{}).contains(.mcp_servers));
}

test "every item has a path under its base and a display path" {
    const alloc = std.testing.allocator;
    for (all) |item| {
        const full = try path(alloc, item, "/Users/example/.fx", "/Users/example");
        defer alloc.free(full);
        try std.testing.expect(std.mem.startsWith(u8, full, "/Users/example/"));
        const shown = try displayPath(alloc, item, false);
        defer alloc.free(shown);
        try std.testing.expect(shown[0] == '~');
    }
    const trust = try path(alloc, .hooks_trust, "/Users/example/.fx", "/Users/example");
    defer alloc.free(trust);
    try std.testing.expectEqualStrings("/Users/example/.fx/hooks-trust.json", trust);
    const claude = try displayPath(alloc, .claude_settings, true);
    defer alloc.free(claude);
    try std.testing.expectEqualStrings("~/.claude/settings.json", claude);
    const sandbox = try displayPath(alloc, .sandbox, true);
    defer alloc.free(sandbox);
    try std.testing.expectEqualStrings("$FX_HOME/sandbox/config.json", sandbox);
}
