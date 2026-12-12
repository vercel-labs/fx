const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const tool_dispatch = @import("../tooling/tool_dispatch.zig");
const Allocator = std.mem.Allocator;
const collections = @import("../shared/collections.zig");
const core_types = @import("../shared/types.zig");
const max_mcp_tool_tags: usize = 16;
/// The most bytes in an alias, the most a provider takes in a function's name.
pub const max_alias_bytes = 64;
/// A hashed alias ends in `_` and 16 lowercase hex digits.
const hash_hex_digits = 16;
const hash_end_bytes = 1 + hash_hex_digits;
/// How many bytes of its plain name a hashed alias keeps before `_` and the hex.
pub const hashed_start_bytes = max_alias_bytes - hash_end_bytes;

/// One alias authority for a session. Retired names remain reserved so a later
/// catalog cannot silently assign an advertised name to a different tool.
///
/// A tool's alias is `mcp_<server>_<tool>` only when that name needs no change:
/// the server and the tool are only letters, digits, `-`, and `_`, the name
/// fits in 64 bytes, it does not end the way a hashed alias does, it is no
/// built-in's, and no other configured server's name overlaps the server's
/// (`serversOverlap`), so no other tool could have the same name. Every other
/// tool's alias is the start of that name, `_`, and 16 hex digits of the
/// SHA-256 of its identity (`hashedAlias`). So a plain alias never has a hashed
/// alias's shape, and neither depends on the order fx saw tools in, the
/// process, or the host: no tool takes another's name, and a tool whose hashed
/// alias another holds gets none.
///
/// The alias is only what the model calls. The rules, grants, and hooks match
/// a tool's permission name (`permissionNameOf`), which comes from its
/// identity alone and never changes with the other servers.
///
/// When the configured servers change (`setServers`), a tool's alias can
/// change: its old name stays reserved for it, so it names that tool or none.
pub const Registry = struct {
    const max_aliases: usize = 64 * 1024;
    alloc: Allocator,
    mutex: std.Io.Mutex = .init,
    /// Each tool's identity, owned, and its alias now, which `aliases` owns.
    by_identity: collections.StringArrayMap([]const u8) = .empty,
    /// Every alias given out, owned, with the identity and server it is for.
    aliases: collections.StringArrayMap(Owner) = .empty,
    /// The configured servers, owned.
    servers: std.ArrayList([]u8) = .empty,
    /// The identities refused a name (`error.McpToolNameTaken`) that the
    /// person was told about, owned, so each is told once.
    told: collections.StringArrayMap(void) = .empty,
    /// The current aliases of the tools on the lists the catalog has loaded
    /// now (`setLive`), each with the server that owns it. Both are borrowed
    /// from `aliases` and `by_identity`, whose keys stay until the registry is
    /// destroyed. A name kept only as a reservation, a tool's name from before
    /// the servers changed, or a name whose tool's list failed, needs a login,
    /// or is held is not in it.
    live: collections.StringArrayMap([]const u8) = .empty,

    const Owner = struct {
        /// Borrowed from the key of `by_identity`.
        identity: []const u8,
        /// Borrowed from the key of `by_identity`.
        server: []const u8,
    };

    pub fn init(alloc: Allocator) Registry {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Registry) void {
        for (self.by_identity.keys()) |identity| self.alloc.free(identity);
        self.by_identity.deinit(self.alloc);
        for (self.aliases.keys()) |alias| self.alloc.free(alias);
        self.aliases.deinit(self.alloc);
        for (self.servers.items) |server| self.alloc.free(server);
        self.servers.deinit(self.alloc);
        for (self.told.keys()) |identity| self.alloc.free(identity);
        self.told.deinit(self.alloc);
        self.live.deinit(self.alloc);
    }

    /// The server whose tool has `alias` as its current alias on a list the
    /// catalog has loaded now (`live`), or null: one hash lookup, whatever the
    /// number of tools. Borrowed until the registry is destroyed. A plain
    /// alias kept only as a reservation after the servers changed, as when
    /// `docs` had `mcp_docs_prod_delete_2` before `docs_prod` joined, is not
    /// live. A live alias can still read like an older fx's name of another
    /// server's tool, as a 64-byte alias of server A's tool `2` reads like the
    /// numbered name of a tool of server A with one more letter, which is no
    /// overlap. So a caller compares the owner with the server it asks for.
    pub fn liveOwner(self: *Registry, alias: []const u8) ?[]const u8 {
        const io = @import("../shared/io.zig").getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.live.get(alias);
    }

    /// Makes `now`, the aliases of the tools on the lists the catalog has
    /// loaded, the live ones (`liveOwner`). A name that is not a tool's
    /// current alias is left out. Built once per change of the catalog's
    /// lists, never per lookup. Out of memory leaves no alias live, so every
    /// name reads as no listed tool's, as before fx asked.
    pub fn setLive(self: *Registry, now: []const []const u8) Allocator.Error!void {
        const io = @import("../shared/io.zig").getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.live.clearRetainingCapacity();
        errdefer self.live.clearRetainingCapacity();
        try self.live.ensureTotalCapacity(self.alloc, now.len);
        for (now) |alias| {
            const entry = self.aliases.getEntry(alias) orelse continue;
            const current = self.by_identity.get(entry.value_ptr.identity) orelse continue;
            if (!std.mem.eql(u8, current, alias)) continue;
            self.live.putAssumeCapacity(entry.key_ptr.*, entry.value_ptr.server);
        }
    }

    /// Borrows the server identity until the registry is destroyed.
    pub fn serverName(self: *Registry, alias: []const u8) ?[]const u8 {
        const io = @import("../shared/io.zig").getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const owner = self.aliases.get(alias) orelse return null;
        return owner.server;
    }

    /// The configured servers whose names decide which tools may keep their
    /// plain alias. Copies `names`.
    pub fn setServers(self: *Registry, names: []const []const u8) Allocator.Error!void {
        var copies: std.ArrayList([]u8) = .empty;
        errdefer {
            for (copies.items) |copy| self.alloc.free(copy);
            copies.deinit(self.alloc);
        }
        try copies.ensureTotalCapacity(self.alloc, names.len);
        for (names) |server| copies.appendAssumeCapacity(try self.alloc.dupe(u8, server));
        const io = @import("../shared/io.zig").getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.servers.items) |server| self.alloc.free(server);
        self.servers.deinit(self.alloc);
        self.servers = copies;
    }

    /// Returns an owned alias. Concurrent startup, refresh, and recovery share
    /// this assignment; published catalogs never own the reservation storage.
    /// `error.McpToolNameTaken`: the name the tool would get is another
    /// tool's or a built-in's, so it gets none.
    pub fn name(self: *Registry, alloc: Allocator, builtins: tool_dispatch.Registry, server: []const u8, tool: []const u8) (Allocator.Error || error{ McpToolNameLimitExceeded, McpToolNameTaken })![]u8 {
        const io = @import("../shared/io.zig").getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const identity = try fmt_rt.allocPrint(self.alloc, "{d}:{s}{s}", .{ server.len, server, tool });
        defer self.alloc.free(identity);
        const base = buildBaseToolName(self.alloc, server, tool) catch return error.OutOfMemory;
        defer self.alloc.free(base);
        const candidate = if (plainFits(server, tool, base) and !self.overlapsLocked(server) and builtins.lookup(base) == null)
            try self.alloc.dupe(u8, base)
        else
            try hashedAlias(self.alloc, base, identity);
        defer self.alloc.free(candidate);
        if (self.by_identity.get(identity)) |current| {
            if (std.mem.eql(u8, current, candidate)) return alloc.dupe(u8, current);
        }
        if (builtins.lookup(candidate) != null) return error.McpToolNameTaken;
        if (self.aliases.getEntry(candidate)) |held| {
            // A name this tool held before, as when the servers change back.
            if (!std.mem.eql(u8, held.value_ptr.identity, identity)) return error.McpToolNameTaken;
            self.by_identity.getPtr(identity).?.* = held.key_ptr.*;
            return alloc.dupe(u8, held.key_ptr.*);
        }
        if (self.aliases.count() >= max_aliases) return error.McpToolNameLimitExceeded;
        const result = try alloc.dupe(u8, candidate);
        errdefer alloc.free(result);
        const owned_alias = try self.alloc.dupe(u8, candidate);
        errdefer self.alloc.free(owned_alias);
        try self.aliases.ensureUnusedCapacity(self.alloc, 1);
        const owned_key = if (self.by_identity.getKeyPtr(identity)) |key| key.* else key: {
            const key = try self.alloc.dupe(u8, identity);
            errdefer self.alloc.free(key);
            try self.by_identity.put(self.alloc, key, owned_alias);
            break :key key;
        };
        self.by_identity.getPtr(owned_key).?.* = owned_alias;
        const server_end = owned_key.len - tool.len;
        self.aliases.putAssumeCapacityNoClobber(owned_alias, .{ .identity = owned_key, .server = owned_key[server_end - server.len .. server_end] });
        return result;
    }

    /// True the first time it is asked about a tool `name` refused, so the
    /// person hears of it once; false after that, and once `max_aliases`
    /// tools were told.
    pub fn firstRefusal(self: *Registry, server: []const u8, tool: []const u8) Allocator.Error!bool {
        const io = @import("../shared/io.zig").getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const identity = try fmt_rt.allocPrint(self.alloc, "{d}:{s}{s}", .{ server.len, server, tool });
        if (self.told.contains(identity) or self.told.count() >= max_aliases) {
            self.alloc.free(identity);
            return false;
        }
        errdefer self.alloc.free(identity);
        try self.told.put(self.alloc, identity, {});
        return true;
    }

    /// Locked by the caller.
    fn overlapsLocked(self: *const Registry, server: []const u8) bool {
        for (self.servers.items) |other| {
            if (std.mem.eql(u8, other, server)) continue;
            if (serversOverlap(server, other)) return true;
        }
        return false;
    }
};

/// The server of an MCP tool's identity, `{server byte length}:{server}{tool}`
/// (`hashedAliasOf`, `Registry.name`), borrowed from `identity`; null when
/// `identity` is empty or not of that shape.
pub fn serverOfIdentity(identity: []const u8) ?[]const u8 {
    const colon = std.mem.findScalar(u8, identity, ':') orelse return null;
    const len = std.fmt.parseInt(usize, identity[0..colon], 10) catch return null;
    const rest = identity[colon + 1 ..];
    if (len > rest.len) return null;
    return rest[0..len];
}

test "an identity names its server, and a malformed one names none" {
    try std.testing.expectEqualStrings("fixture", serverOfIdentity("7:fixturex").?);
    try std.testing.expectEqualStrings("a:b", serverOfIdentity("3:a:btool").?);
    try std.testing.expectEqualStrings("", serverOfIdentity("0:tool").?);
    for ([_][]const u8{ "", "fixture", "x:fixture", "9:short", "-1:a" }) |identity| {
        try std.testing.expect(serverOfIdentity(identity) == null);
    }
}

/// Whether `name` is `permissionNameOf(server, tool)`, without allocating.
pub fn permissionNameIs(name: []const u8, server: []const u8, tool: []const u8) bool {
    const server_segment = if (server.len == 0) "server" else server;
    const tool_segment = if (tool.len == 0) "tool" else tool;
    const prefix = core_types.mcp_tool_prefix;
    if (name.len != prefix.len + server_segment.len + 1 + tool_segment.len) return false;
    if (!std.mem.startsWith(u8, name, prefix)) return false;
    var at = prefix.len;
    for (server_segment) |byte| {
        if (name[at] != segmentByte(byte)) return false;
        at += 1;
    }
    if (name[at] != '_') return false;
    at += 1;
    for (tool_segment) |byte| {
        if (name[at] != segmentByte(byte)) return false;
        at += 1;
    }
    return true;
}

/// Whether `mcp_<server>_<tool>` is the name as it is, with no byte changed,
/// in 64 bytes, and not shaped like a hashed alias, which a plain alias then
/// could equal.
fn plainFits(server: []const u8, tool: []const u8, base: []const u8) bool {
    if (server.len == 0 or tool.len == 0) return false;
    if (base.len > max_alias_bytes) return false;
    for (server) |byte| if (!isIdentifierByte(byte)) return false;
    for (tool) |byte| if (!isIdentifierByte(byte)) return false;
    return !isHashedAlias(base);
}

/// Whether the plain aliases of two servers' tools could be the same name:
/// the servers spell the same segment, or one's segment and `_` start the
/// other's, as `a` and `a_b` do (`mcp_a_b_c` is `a`'s `b_c` and `a_b`'s `c`).
pub fn serversOverlap(left: []const u8, right: []const u8) bool {
    const a = if (left.len == 0) "server" else left;
    const b = if (right.len == 0) "server" else right;
    const short, const long = if (a.len <= b.len) .{ a, b } else .{ b, a };
    for (short, long[0..short.len]) |x, y| {
        if (segmentByte(x) != segmentByte(y)) return false;
    }
    return short.len == long.len or segmentByte(long[short.len]) == '_';
}

fn segmentByte(byte: u8) u8 {
    return if (isIdentifierByte(byte)) byte else '_';
}

/// The start of `base`, `_`, and 16 hex digits of the SHA-256 of `identity`;
/// at most `max_alias_bytes`. Owned by `alloc`.
fn hashedAlias(alloc: Allocator, base: []const u8, identity: []const u8) Allocator.Error![]u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(identity, &digest, .{});
    const hex = std.fmt.bytesToHex(digest[0 .. hash_hex_digits / 2].*, .lower);
    const start = base[0..@min(base.len, hashed_start_bytes)];
    return std.mem.concat(alloc, u8, &.{ start, "_", &hex });
}

/// The hashed alias of `tool` on `server`, as `Registry.name` gives it to a
/// tool that may not keep its plain name, without giving it out. Owned by
/// `alloc`.
pub fn hashedAliasOf(alloc: Allocator, server: []const u8, tool: []const u8) Allocator.Error![]u8 {
    const identity = try fmt_rt.allocPrint(alloc, "{d}:{s}{s}", .{ server.len, server, tool });
    defer alloc.free(identity);
    const base = buildBaseToolName(alloc, server, tool) catch return error.OutOfMemory;
    defer alloc.free(base);
    return hashedAlias(alloc, base, identity);
}

/// Whether `alias` has the shape of a hashed alias: `mcp_`, a start, `_`, and
/// 16 lowercase hex digits, in at most `max_alias_bytes`.
pub fn isHashedAlias(alias: []const u8) bool {
    if (!core_types.isMcpToolName(alias) or alias.len > max_alias_bytes) return false;
    if (alias.len < core_types.mcp_tool_prefix.len + hash_end_bytes) return false;
    const end = alias[alias.len - hash_end_bytes ..];
    if (end[0] != '_') return false;
    for (end[1..]) |byte| if (!std.ascii.isDigit(byte) and !(byte >= 'a' and byte <= 'f')) return false;
    return true;
}

/// Match the configured namespace without allocating or interpreting tool arguments.
pub fn matchesServer(name: []const u8, server_name: []const u8) bool {
    if (!core_types.isMcpToolName(name)) return false;
    const source = if (server_name.len == 0) "server" else server_name;
    const segment = name[core_types.mcp_tool_prefix.len..];
    for (source, 0..) |byte, index| {
        if (index >= segment.len) return false;
        const normalized = if (isIdentifierByte(byte)) byte else '_';
        if (segment[index] != normalized) return false;
    }
    return segment.len > source.len and segment[source.len] == '_';
}

/// A tool's permission name: `mcp_<server>_<tool>` with every byte that is
/// not a letter, a digit, `-`, or `_` written as `_`, never cut, hashed, or
/// numbered, and the same whatever other servers are configured. The
/// permission rules, session grants, admission, the safety review's target,
/// and hooks match it, so a rule matches what it matched when an older fx gave
/// a tool this name as its alias. It is also the plain alias a tool keeps when
/// `Registry` lets it. Owned by `alloc`.
pub fn permissionNameOf(alloc: Allocator, server: []const u8, tool: []const u8) Allocator.Error![]u8 {
    return buildBaseToolName(alloc, server, tool) catch error.OutOfMemory;
}

/// The plain alias `tool` on `server` keeps when `Registry` lets it:
/// `permissionNameOf`.
pub const plainAliasOf = permissionNameOf;

/// Whether a rule that names `name` names an MCP tool the way only an older
/// fx did (`hasOlderFxAliasShape`). An allow of it may cover no tool now: an
/// allow matches a tool's alias, never a name cut short or numbered. A deny
/// or ask of it still holds each tool an older fx could have given it
/// (`olderFxAliasOf`). False when a tool in `known`, the permission names of
/// the tools fx has listed, has that name. A tool fx has not listed yet may
/// have it too, so a caller says "if".
pub fn ruleNamesOlderAlias(name: []const u8, known: []const []const u8) bool {
    if (!hasOlderFxAliasShape(name)) return false;
    for (known) |permission_name| if (std.mem.eql(u8, permission_name, name)) return false;
    return true;
}

/// Whether `name` can be no tool's alias, judged from `servers`, the trusted
/// ones, alone, so an allow that names it exactly matches only a permission
/// name and fx asks: a name over `max_alias_bytes`, or a plain-shaped name
/// that only servers whose tools are all hashed, because each overlaps
/// another of `servers`, could own. A server's tool with a byte a plain
/// alias can't have is hashed too, which only its list shows.
pub fn namesNoAlias(name: []const u8, servers: []const []const u8) bool {
    if (!core_types.isMcpToolName(name)) return false;
    if (name.len > max_alias_bytes) return true;
    if (isHashedAlias(name)) return false;
    var owners: usize = 0;
    for (servers) |server| {
        if (!matchesServer(name, server)) continue;
        owners += 1;
        const hashed_all = for (servers) |other| {
            if (!std.mem.eql(u8, other, server) and serversOverlap(server, other)) break true;
        } else false;
        if (!hashed_all) return false;
    }
    return owners > 0;
}

/// Whether `pattern`, an MCP rule's name with a wildcard, spells out more
/// than `hashed_start_bytes` before its first wildcard, so it can match no
/// hashed alias: those keep only that many bytes of the plain name before
/// `_` and the hex. An allow written so covers no tool whose name is hashed,
/// and fx asks for those.
pub fn wildcardMissesHashed(pattern: []const u8) bool {
    if (!core_types.isMcpToolName(pattern)) return false;
    const first = std.mem.findAny(u8, pattern, "*?") orelse return false;
    return first > hashed_start_bytes;
}

test "a wildcard that spells out more than a hashed alias keeps can match no hashed alias" {
    try std.testing.expectEqual(@as(usize, 47), hashed_start_bytes);
    try std.testing.expect(wildcardMissesHashed("mcp_tttttttttttttttttttt-long-server-name-for-the-gate-check-xyz_*"));
    try std.testing.expect(!wildcardMissesHashed("mcp_files_*"));
    try std.testing.expect(!wildcardMissesHashed("mcp_tttttttttttttttttttt-long-server-name-for-t*"));
    try std.testing.expect(!wildcardMissesHashed("mcp_tttttttttttttttttttt-long-server-name-for-the-gate-check-xyz_send"));
    try std.testing.expect(!wildcardMissesHashed("shell"));
}

/// The names of the rules in `rules` that allow an MCP tool by one exact
/// name, which a caller checks for a name that is no tool's alias.
/// Borrowed from `rules`; the slice is owned by `alloc`.
pub fn exactAllowNames(alloc: Allocator, rules: core_types.PermissionRuleSet) Allocator.Error![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    errdefer names.deinit(alloc);
    for (rules.rules) |rule| {
        if (rule.action != .allow or !core_types.isMcpToolName(rule.permission)) continue;
        if (std.mem.findScalar(u8, rule.permission, '*') != null or std.mem.findScalar(u8, rule.permission, '?') != null) continue;
        try names.append(alloc, rule.permission);
    }
    return names.toOwnedSlice(alloc);
}

test "an exact allow is known to name no tool's alias from the trusted servers alone" {
    // a and a_b overlap, so every tool of both is hashed, and mcp_a_b_c is no alias.
    try std.testing.expect(namesNoAlias("mcp_a_b_c", &.{ "a", "a_b" }));
    try std.testing.expect(!namesNoAlias("mcp_a_b_c", &.{ "a", "files" }));
    try std.testing.expect(!namesNoAlias("mcp_files_read_page", &.{"files"}));
    // A hashed alias is an alias; a name no server could own is not judged.
    try std.testing.expect(!namesNoAlias("mcp_a_b_c_0123456789abcdef", &.{ "a", "a_b" }));
    try std.testing.expect(!namesNoAlias("mcp_other_x", &.{ "a", "a_b" }));
    try std.testing.expect(namesNoAlias("mcp_prefix-repro-server-whose-name-is-long-enough-to-hash-each-tool_send_message", &.{}));
    var rules = [_]core_types.PermissionRule{
        .{ .permission = @constCast("mcp_a_b_c"), .pattern = @constCast("*"), .action = .allow },
        .{ .permission = @constCast("mcp_a_*"), .pattern = @constCast("*"), .action = .allow },
        .{ .permission = @constCast("mcp_files_read"), .pattern = @constCast("*"), .action = .deny },
        .{ .permission = @constCast("shell"), .pattern = @constCast("*"), .action = .allow },
    };
    const names = try exactAllowNames(std.testing.allocator, .{ .rules = &rules });
    defer std.testing.allocator.free(names);
    try std.testing.expectEqual(@as(usize, 1), names.len);
    try std.testing.expectEqualStrings("mcp_a_b_c", names[0]);
}

/// Whether `name` has a shape that an fx before hashed aliases gave a tool and
/// fx gives none now: an MCP name of 64 bytes that does not end in a hash, as
/// a name cut short was, or one that ends in `_` and a number from 2, as a
/// name taken by another tool was. A tool whose plain name has that shape
/// still has it, so a caller says "if".
pub fn hasOlderFxAliasShape(name: []const u8) bool {
    if (!core_types.isMcpToolName(name) or name.len > max_alias_bytes or isHashedAlias(name)) return false;
    return name.len == max_alias_bytes or olderNumberedStart(name) != null;
}

/// How many bytes of `name` an older fx kept before the `_` and number from 2
/// it ended the name with, or null when `name` has no such ending. A hashed
/// alias is a name fx gives now, though its hex can be all digits, and the
/// kept start holds more than `mcp_`, as each tool's name did.
fn olderNumberedStart(name: []const u8) ?usize {
    if (!core_types.isMcpToolName(name) or name.len > max_alias_bytes or isHashedAlias(name)) return null;
    var start = name.len;
    while (start > 0 and std.ascii.isDigit(name[start - 1])) start -= 1;
    if (start == name.len or name[start - 1] != '_') return null;
    const kept = start - 1;
    if (kept <= core_types.mcp_tool_prefix.len) return null;
    const number = name[start..];
    if (number[0] == '0' or std.mem.eql(u8, number, "1")) return null;
    return kept;
}

/// Whether an fx before hashed aliases could have given the tool whose
/// permission name is `permission_name` the alias `name`: that name cut at
/// `max_alias_bytes`, or cut to make room for `_` and a number from 2, then
/// that ending, as a tool took when another had its name. Which tool got a
/// number hung on the order fx listed them, so a numbered name fits every tool
/// with that start. A deny or ask written with such a name keeps holding its
/// tool, so an upgrade never makes a rule more permissive; it never allows.
/// Neither allocates.
pub fn olderFxAliasOf(name: []const u8, permission_name: []const u8) bool {
    if (name.len > max_alias_bytes or !core_types.isMcpToolName(name)) return false;
    if (permission_name.len > max_alias_bytes and std.mem.eql(u8, name, permission_name[0..max_alias_bytes])) return true;
    const kept = olderNumberedStart(name) orelse return false;
    const room = max_alias_bytes - (name.len - kept);
    return std.mem.eql(u8, name[0..kept], permission_name[0..@min(permission_name.len, room)]);
}

test "a registry answers whether a name is a live alias among 20,000 numbered tools, and never for a name only reserved" {
    const alloc = std.testing.allocator;
    var registry = Registry.init(alloc);
    defer registry.deinit();
    try registry.setServers(&.{"fixture"});
    const count = 20_000;
    var given: std.ArrayList([]u8) = .empty;
    defer {
        for (given.items) |alias| alloc.free(alias);
        given.deinit(alloc);
    }
    var buf: [32]u8 = undefined;
    for (0..count) |index| {
        const tool = try std.mem.print(&buf, "t{d}_2", .{index});
        try given.append(alloc, try registry.name(alloc, .{}, "fixture", tool));
    }
    // Given out, but no list holds them yet.
    try std.testing.expect(registry.liveOwner("mcp_fixture_t0_2") == null);
    try registry.setLive(given.items);
    try std.testing.expect(registry.liveOwner("mcp_fixture_t0_2") != null);
    try std.testing.expect(registry.liveOwner("mcp_fixture_t19999_2") != null);
    try std.testing.expect(registry.liveOwner("mcp_fixture_t20000_2") == null);
    try std.testing.expect(registry.liveOwner("mcp_fixture_t0") == null);
    // The list went away, as when it failed or needs a login.
    try registry.setLive(&.{});
    try std.testing.expect(registry.liveOwner("mcp_fixture_t0_2") == null);
}

test "a plain alias a server held before an overlapping server joined is not live, so it never stands for that server's tool" {
    const alloc = std.testing.allocator;
    var registry = Registry.init(alloc);
    defer registry.deinit();
    // docs alone: its `prod_delete_2` keeps the plain alias, the name an older fx gave docs_prod's `delete`.
    try registry.setServers(&.{"docs"});
    const plain = try registry.name(alloc, .{}, "docs", "prod_delete_2");
    defer alloc.free(plain);
    try std.testing.expectEqualStrings("mcp_docs_prod_delete_2", plain);
    try registry.setLive(&.{plain});
    try std.testing.expect(registry.liveOwner(plain) != null);
    // docs_prod joins: docs' tools get hashed aliases, and the catalog loads both lists again.
    try registry.setServers(&.{ "docs", "docs_prod" });
    const hashed = try registry.name(alloc, .{}, "docs", "prod_delete_2");
    defer alloc.free(hashed);
    try std.testing.expect(isHashedAlias(hashed));
    const delete = try registry.name(alloc, .{}, "docs_prod", "delete");
    defer alloc.free(delete);
    // Even a stale list that still names the plain alias does not make it live: it is no tool's current alias.
    try registry.setLive(&.{ hashed, delete, plain });
    try std.testing.expect(registry.liveOwner(plain) == null);
    try std.testing.expect(registry.liveOwner(hashed) != null);
    try std.testing.expect(registry.liveOwner(delete) != null);
}

test "a live alias names its own server, so a numbered name that reads like another server's tool is told apart (#127)" {
    const alloc = std.testing.allocator;
    // A is 58 bytes and B is A with one more letter. They do not overlap, so both keep plain aliases.
    const a = "a" ++ @as([57]u8, @splat('s'));
    const b = a ++ "x";
    try std.testing.expect(!serversOverlap(a, b));
    var registry = Registry.init(alloc);
    defer registry.deinit();
    try registry.setServers(&.{ a, b });
    // A's tool `2` keeps the 64-byte plain alias `mcp_<A>_2`, which is also the numbered name an older fx gave
    // B's tool `t`: the room for `_2` cut B's name inside its server segment.
    const decoy = try registry.name(alloc, .{}, a, "2");
    defer alloc.free(decoy);
    try std.testing.expectEqualStrings("mcp_" ++ a ++ "_2", decoy);
    const victim = try permissionNameOf(alloc, b, "t");
    defer alloc.free(victim);
    try std.testing.expect(olderFxAliasOf(decoy, victim));
    try registry.setLive(&.{decoy});
    // The alias is live, and its owner is A, not B, so a caller asking for B's tool sees another server's name.
    try std.testing.expectEqualStrings(a, registry.liveOwner(decoy).?);
    try std.testing.expect(!std.mem.eql(u8, registry.liveOwner(decoy).?, b));
}

test "a cut name of a server of 60 bytes or more can be the live alias of no other server's tool" {
    const alloc = std.testing.allocator;
    // `mcp_` and the first 60 bytes of a longer server's name is the name an older fx cut its tool's name to.
    // For another server's tool to have it as its alias, that server's name and `_` must start the longer one,
    // which is an overlap, so that tool's alias is hashed and the cut name is no live alias.
    const short = @as([58]u8, @splat('a'));
    const long = short ++ "_zbc";
    try std.testing.expect(serversOverlap(&short, long));
    var registry = Registry.init(alloc);
    defer registry.deinit();
    try registry.setServers(&.{ &short, long });
    const tool = try registry.name(alloc, .{}, &short, "z");
    defer alloc.free(tool);
    try std.testing.expect(isHashedAlias(tool));
    try registry.setLive(&.{tool});
    const victim = try permissionNameOf(alloc, long, "t");
    defer alloc.free(victim);
    const cut = victim[0..max_alias_bytes];
    try std.testing.expect(olderFxAliasOf(cut, victim));
    try std.testing.expect(registry.liveOwner(cut) == null);
}

test "a name an older fx cut or numbered fits only the tools it could have named" {
    const long = "mcp_a-server-name-long-enough-that-an-older-fx-cut-its-tool-names_send_message";
    try std.testing.expect(olderFxAliasOf(long[0..64], long));
    try std.testing.expect(!olderFxAliasOf(long[0..63], long));
    try std.testing.expect(!olderFxAliasOf(long, long));
    // A number took the room the cut left: `_2` follows the first 62 bytes.
    const numbered = long[0..62] ++ "_2";
    try std.testing.expect(olderFxAliasOf(numbered, long));
    try std.testing.expect(!olderFxAliasOf(long[0..61] ++ "_2", long));
    try std.testing.expect(olderFxAliasOf("mcp_fixture_get_item_2", "mcp_fixture_get_item"));
    try std.testing.expect(olderFxAliasOf("mcp_fixture_get_item_12", "mcp_fixture_get_item"));
    for ([_][]const u8{ "mcp_fixture_get_item_1", "mcp_fixture_get_item_02", "mcp_fixture_get_item", "mcp_fixture_get_item_", "mcp_fixture_get_items_2", "read_file_2" }) |name| {
        errdefer std.debug.print("name: {s}\n", .{name});
        try std.testing.expect(!olderFxAliasOf(name, "mcp_fixture_get_item"));
    }
}

test "a hashed alias whose hex is all digits is no older numbered name, so it fits only its own tool" {
    const server = "a-server-name-long-enough-that-an-older-fx-cut-its-tool-names";
    const alloc = std.testing.allocator;
    // Found by a search: this tool's hex has no letter and starts with 1 to 9,
    // as about one tool in 2,000 has, so it reads like `_` and a number.
    const hashed = try hashedAliasOf(alloc, server, "tool_1054");
    defer alloc.free(hashed);
    try std.testing.expectEqualStrings("mcp_a-server-name-long-enough-that-an-older-fx-_5454970473835212", hashed);
    const sibling = try permissionNameOf(alloc, server, "safe_read");
    defer alloc.free(sibling);
    try std.testing.expect(!olderFxAliasOf(hashed, sibling));
    const own = try permissionNameOf(alloc, server, "tool_1054");
    defer alloc.free(own);
    try std.testing.expect(!olderFxAliasOf(hashed, own));
    try std.testing.expect(!hasOlderFxAliasShape(hashed));
}

/// Checks that `name` fits none of a few tools as an older fx's name.
fn expectNoOlderNameFits(name: []const u8) !void {
    try std.testing.expect(!olderFxAliasOf(name, "mcp_fixture_echo"));
    try std.testing.expect(!olderFxAliasOf(name, "mcp_a"));
    try std.testing.expect(!olderFxAliasOf(name, "mcp_"));
}

test "a numbered name must keep more than mcp_ before its number" {
    const digits = "mcp_" ++ @as([60]u8, @splat('2'));
    try expectNoOlderNameFits(digits);
    try expectNoOlderNameFits("mcp__2");
    try expectNoOlderNameFits("mcp_2");
    // At 64 bytes it could still be a tool's name cut short, so it fits only that tool.
    try std.testing.expect(olderFxAliasOf(digits, digits ++ "_tool"));
    try std.testing.expect(!hasOlderFxAliasShape("mcp__2"));
    // One byte of the server is enough.
    try std.testing.expect(olderFxAliasOf("mcp_a_2", "mcp_a"));
    try std.testing.expect(hasOlderFxAliasShape("mcp_a_2"));
}

/// Whether server `server_name` could have given `name`: it is in the
/// server's namespace (`matchesServer`), or it is a hashed alias whose start
/// agrees with `mcp_<server>_` as far as both go. Neither allocates.
pub fn couldOwn(name: []const u8, server_name: []const u8) bool {
    if (matchesServer(name, server_name)) return true;
    if (!isHashedAlias(name)) return false;
    const start = name[core_types.mcp_tool_prefix.len .. name.len - hash_end_bytes];
    const source = if (server_name.len == 0) "server" else server_name;
    for (start, 0..) |byte, index| {
        if (index == source.len) return byte == '_';
        if (byte != segmentByte(source[index])) return false;
    }
    return true;
}

fn buildBaseToolName(alloc: Allocator, server_name: []const u8, tool_name: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    try out.writer.writeAll(core_types.mcp_tool_prefix);
    if (server_name.len == 0) {
        try out.writer.writeAll("server");
    } else {
        try writeSanitizedSegment(&out.writer, server_name);
    }
    try out.writer.writeByte('_');
    if (tool_name.len == 0) {
        try out.writer.writeAll("tool");
    } else {
        try writeSanitizedSegment(&out.writer, tool_name);
    }

    return try out.toOwnedSlice();
}

fn writeSanitizedSegment(writer: *std.Io.Writer, segment: []const u8) !void {
    for (segment) |byte| {
        if (isIdentifierByte(byte)) {
            try writer.writeByte(byte);
        } else {
            try writer.writeByte('_');
        }
    }
}

test "session tool aliases survive replacement and cannot retarget a collision" {
    const alloc = std.testing.allocator;
    var registry = Registry.init(alloc);
    defer registry.deinit();
    const first = try registry.name(alloc, .{}, "a/b", "c");
    defer alloc.free(first);
    const collision = try registry.name(alloc, .{}, "a_b", "c");
    defer alloc.free(collision);
    try std.testing.expect(!std.mem.eql(u8, first, collision));
    const refreshed = try registry.name(alloc, .{}, "a/b", "c");
    defer alloc.free(refreshed);
    try std.testing.expectEqualStrings(first, refreshed);
    const recovered = try registry.name(alloc, .{}, "a_b", "c");
    defer alloc.free(recovered);
    try std.testing.expectEqualStrings(collision, recovered);
}

/// A server name long enough that `mcp_<server>_` alone passes 64 bytes.
const long_server = "alias-cut-repro-server-name-that-is-longer-than-sixty-bytes-xx";

/// The hashed alias the tests expect for an identity, computed here apart
/// from the code under test: the start of the plain name, `_`, and 16 hex
/// digits of the SHA-256 of `{len}:{server}{tool}`.
fn expectedHashedAlias(buf: []u8, plain: []const u8, server: []const u8, tool: []const u8) []const u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var len_buf: [20]u8 = undefined;
    hasher.update(std.mem.print(&len_buf, "{d}:", .{server.len}) catch unreachable);
    hasher.update(server);
    hasher.update(tool);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const start = plain[0..@min(plain.len, 64 - 17)];
    const hex = std.fmt.bytesToHex(digest[0..8].*, .lower);
    @memcpy(buf[0..start.len], start);
    buf[start.len] = '_';
    @memcpy(buf[start.len + 1 ..][0..16], &hex);
    return buf[0 .. start.len + 17];
}

test "a long server's tool gets the same alias whatever order the registry sees its tools in" {
    const alloc = std.testing.allocator;
    var first = Registry.init(alloc);
    defer first.deinit();
    const alpha_first = try first.name(alloc, .{}, long_server, "alpha");
    defer alloc.free(alpha_first);
    const beta_second = try first.name(alloc, .{}, long_server, "beta");
    defer alloc.free(beta_second);

    var second = Registry.init(alloc);
    defer second.deinit();
    const beta_first = try second.name(alloc, .{}, long_server, "beta");
    defer alloc.free(beta_first);
    const alpha_second = try second.name(alloc, .{}, long_server, "alpha");
    defer alloc.free(alpha_second);

    try std.testing.expectEqualStrings(alpha_first, alpha_second);
    try std.testing.expectEqualStrings(beta_second, beta_first);
    try std.testing.expect(!std.mem.eql(u8, alpha_first, beta_second));
}

test "two registries that each see one tool of a long server give the tools different aliases" {
    const alloc = std.testing.allocator;
    var one = Registry.init(alloc);
    defer one.deinit();
    const alpha = try one.name(alloc, .{}, long_server, "alpha");
    defer alloc.free(alpha);
    var other = Registry.init(alloc);
    defer other.deinit();
    const beta = try other.name(alloc, .{}, long_server, "beta");
    defer alloc.free(beta);
    try std.testing.expect(!std.mem.eql(u8, alpha, beta));

    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(expectedHashedAlias(&buf, "mcp_" ++ long_server ++ "_alpha", long_server, "alpha"), alpha);
    try std.testing.expectEqual(@as(usize, max_alias_bytes), alpha.len);
}

test "a name of only safe bytes on a server no other overlaps keeps the bytes it always had" {
    const alloc = std.testing.allocator;
    var registry = Registry.init(alloc);
    defer registry.deinit();
    const exact_fit_server = "sssssssssssssssssssssssssssssssssssssssssssssssss";
    const cases = [_]struct { server: []const u8, tool: []const u8, alias: []const u8 }{
        .{ .server = "fixture", .tool = "echo", .alias = "mcp_fixture_echo" },
        .{ .server = "my-srv_2", .tool = "step_2", .alias = "mcp_my-srv_2_step_2" },
        .{ .server = "1password", .tool = "item2Get_v3", .alias = "mcp_1password_item2Get_v3" },
        .{ .server = "linear", .tool = "getIssue", .alias = "mcp_linear_getIssue" },
        // Exactly 64 bytes: still the plain name.
        .{ .server = exact_fit_server, .tool = "abcdefghij", .alias = "mcp_" ++ exact_fit_server ++ "_abcdefghij" },
    };
    for (cases) |case| {
        const alias = try registry.name(alloc, .{}, case.server, case.tool);
        defer alloc.free(alias);
        try std.testing.expectEqualStrings(case.alias, alias);
    }
    try std.testing.expectEqual(@as(usize, max_alias_bytes), cases[4].alias.len);
}

test "a name fx would have to change to fit takes the hashed alias of its own identity" {
    const alloc = std.testing.allocator;
    var registry = Registry.init(alloc);
    defer registry.deinit();
    const cases = [_]struct { server: []const u8, tool: []const u8, plain: []const u8 }{
        .{ .server = "Team notes", .tool = "echo", .plain = "mcp_Team_notes_echo" },
        .{ .server = "caf\xc3\xa9", .tool = "lire", .plain = "mcp_caf___lire" },
        .{ .server = "files", .tool = "read.page", .plain = "mcp_files_read_page" },
        .{ .server = "", .tool = "", .plain = "mcp_server_tool" },
    };
    for (cases) |case| {
        const alias = try registry.name(alloc, .{}, case.server, case.tool);
        defer alloc.free(alias);
        var buf: [64]u8 = undefined;
        try std.testing.expectEqualStrings(expectedHashedAlias(&buf, case.plain, case.server, case.tool), alias);
    }
}

test "two tools whose plain aliases would be the same get one each whatever the order, and never a number" {
    const alloc = std.testing.allocator;
    var buf: [64]u8 = undefined;
    const dotted_hashed = expectedHashedAlias(&buf, "mcp_files_read_page", "files", "read.page");
    for ([_]bool{ false, true }) |dotted_first| {
        var registry = Registry.init(alloc);
        defer registry.deinit();
        const first = try registry.name(alloc, .{}, "files", if (dotted_first) "read.page" else "read_page");
        defer alloc.free(first);
        const second = try registry.name(alloc, .{}, "files", if (dotted_first) "read_page" else "read.page");
        defer alloc.free(second);
        const dotted = if (dotted_first) first else second;
        const plain = if (dotted_first) second else first;
        try std.testing.expectEqualStrings("mcp_files_read_page", plain);
        try std.testing.expectEqualStrings(dotted_hashed, dotted);
    }
}

test "a tool whose name is another's gets none, and is told once" {
    const alloc = std.testing.allocator;
    var registry = Registry.init(alloc);
    defer registry.deinit();
    // `a`'s `b_c` took `mcp_a_b_c` while `a` was the only server; when only
    // `a_b` is left, its `c` would take that name, which stays `a`'s.
    try registry.setServers(&.{"a"});
    const holder = try registry.name(alloc, .{}, "a", "b_c");
    defer alloc.free(holder);
    try std.testing.expectEqualStrings("mcp_a_b_c", holder);
    try registry.setServers(&.{"a_b"});
    try std.testing.expectError(error.McpToolNameTaken, registry.name(alloc, .{}, "a_b", "c"));
    try std.testing.expectError(error.McpToolNameTaken, registry.name(alloc, .{}, "a_b", "c"));
    try std.testing.expect(try registry.firstRefusal("a_b", "c"));
    try std.testing.expect(!try registry.firstRefusal("a_b", "c"));
    // The holder keeps its name.
    try std.testing.expectEqualStrings("a", registry.serverName("mcp_a_b_c").?);
}

test "a plain alias never has a hashed alias's shape, so no tool's plain name is another's hashed one" {
    const alloc = std.testing.allocator;
    var registry = Registry.init(alloc);
    defer registry.deinit();
    // A tool whose plain name ends in `_` and 16 hex digits is hashed too.
    const shaped = try registry.name(alloc, .{}, "s", "x_0123456789abcdef");
    defer alloc.free(shaped);
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(expectedHashedAlias(&buf, "mcp_s_x_0123456789abcdef", "s", "x_0123456789abcdef"), shaped);
    try std.testing.expect(!std.mem.eql(u8, shaped, "mcp_s_x_0123456789abcdef"));
    // A long server's hashed tool, and the tool of the server its start
    // spells that is named by the hash: two names, each its own tool's.
    const long = long_server ++ "-and-more";
    const hashed = try registry.name(alloc, .{}, long, "send_message");
    defer alloc.free(hashed);
    try std.testing.expect(isHashedAlias(hashed));
    const short = hashed["mcp_".len .. hashed.len - 17];
    const lookalike = try registry.name(alloc, .{}, short, hashed[hashed.len - 16 ..]);
    defer alloc.free(lookalike);
    try std.testing.expect(isHashedAlias(lookalike));
    try std.testing.expect(!std.mem.eql(u8, hashed, lookalike));
    try std.testing.expectEqualStrings(long, registry.serverName(hashed).?);
    try std.testing.expectEqualStrings(short, registry.serverName(lookalike).?);
}

test "an older fx's cut or numbered alias is never another tool's name now" {
    const alloc = std.testing.allocator;
    var registry = Registry.init(alloc);
    defer registry.deinit();
    const old_cut = "mcp_alias-cut-repro-server-name-that-is-longer-than-sixty-bytes-";
    const old_numbered = "mcp_alias-cut-repro-server-name-that-is-longer-than-sixty-byte_2";
    for ([_][]const u8{ "alpha", "beta", "gamma" }) |tool| {
        const alias = try registry.name(alloc, .{}, long_server, tool);
        defer alloc.free(alias);
        try std.testing.expect(!std.mem.eql(u8, alias, old_cut));
        try std.testing.expect(!std.mem.eql(u8, alias, old_numbered));
    }
    try std.testing.expect(registry.serverName(old_cut) == null);
    try std.testing.expect(registry.serverName(old_numbered) == null);
    // `a/b`'s `c` once took `mcp_a_b_c_2` after `a_b`'s `c`; now it takes its hashed alias.
    const plain = try registry.name(alloc, .{}, "a_b", "c");
    defer alloc.free(plain);
    const changed = try registry.name(alloc, .{}, "a/b", "c");
    defer alloc.free(changed);
    try std.testing.expectEqualStrings("mcp_a_b_c", plain);
    try std.testing.expect(isHashedAlias(changed));
    try std.testing.expect(registry.serverName("mcp_a_b_c_2") == null);
}

test "a server added later that overlaps changes its tools' aliases, and the old name stays its tool's or no one's" {
    const alloc = std.testing.allocator;
    var registry = Registry.init(alloc);
    defer registry.deinit();
    try registry.setServers(&.{"a"});
    const before = try registry.name(alloc, .{}, "a", "b_c");
    defer alloc.free(before);
    try std.testing.expectEqualStrings("mcp_a_b_c", before);
    try registry.setServers(&.{ "a", "a_b" });
    const after = try registry.name(alloc, .{}, "a", "b_c");
    defer alloc.free(after);
    const other = try registry.name(alloc, .{}, "a_b", "c");
    defer alloc.free(other);
    try std.testing.expect(isHashedAlias(after) and isHashedAlias(other));
    try std.testing.expect(!std.mem.eql(u8, after, other));
    // The old plain name still belongs to `a`, so `a_b` never takes it.
    try std.testing.expectEqualStrings("a", registry.serverName("mcp_a_b_c").?);
    // When `a_b` goes again, `a`'s tool takes back the name it had.
    try registry.setServers(&.{"a"});
    const again = try registry.name(alloc, .{}, "a", "b_c");
    defer alloc.free(again);
    try std.testing.expectEqualStrings("mcp_a_b_c", again);
}

test "a tool's permission name is its plain name whatever its alias, and two tools that share one keep their own aliases" {
    const alloc = std.testing.allocator;
    var registry = Registry.init(alloc);
    defer registry.deinit();
    try registry.setServers(&.{ "a", "a_b", "files" });
    const a = try registry.name(alloc, .{}, "a", "b_c");
    defer alloc.free(a);
    const a_b = try registry.name(alloc, .{}, "a_b", "c");
    defer alloc.free(a_b);
    const files = try registry.name(alloc, .{}, "files", "read.page");
    defer alloc.free(files);
    // Both share the permission name mcp_a_b_c, and neither has it as its alias.
    try std.testing.expect(isHashedAlias(a) and isHashedAlias(a_b) and isHashedAlias(files));
    try std.testing.expect(!std.mem.eql(u8, a, a_b));
    try std.testing.expect(permissionNameIs("mcp_a_b_c", "a", "b_c") and permissionNameIs("mcp_a_b_c", "a_b", "c"));
    try std.testing.expect(permissionNameIs("mcp_files_read_page", "files", "read.page"));
    try std.testing.expectEqualStrings("a", registry.serverName(a).?);
    try std.testing.expectEqualStrings("a_b", registry.serverName(a_b).?);
    try std.testing.expect(registry.serverName("mcp_a_b_c") == null);
}

test "a hashed alias is known by its shape, and belongs only to a server whose name its start agrees with" {
    const hashed = "mcp_alias-cut-repro-server-name-that-is-longer-_9b9218b0a64d282f";
    try std.testing.expect(isHashedAlias(hashed));
    try std.testing.expect(isHashedAlias("mcp_files_read_page_1ab767d02ee36b6a"));
    try std.testing.expect(!isHashedAlias("mcp_alias-cut-repro-server-name-that-is-longer-than-sixty-bytes-"));
    try std.testing.expect(!isHashedAlias("mcp_a_b_c_2"));
    try std.testing.expect(!isHashedAlias("mcp_files_read_page_1AB767D02EE36B6A"));
    try std.testing.expect(!isHashedAlias("read_file_1ab767d02ee36b6a"));

    try std.testing.expect(couldOwn(hashed, long_server));
    try std.testing.expect(couldOwn(hashed, "alias-cut-repro-server-name-that-is-longer-than-six"));
    try std.testing.expect(!couldOwn(hashed, "alias-cut-repro"));
    try std.testing.expect(!couldOwn(hashed, "other"));
    try std.testing.expect(couldOwn("mcp_files_read_page_1ab767d02ee36b6a", "files"));
    try std.testing.expect(couldOwn("mcp_files_read_page_1ab767d02ee36b6a", "files_read"));
    try std.testing.expect(!couldOwn("mcp_files_read_page_1ab767d02ee36b6a", "file"));
    try std.testing.expect(!couldOwn("mcp_files_read_page_1ab767d02ee36b6a", "filesystem"));
    // A plain alias still needs the whole server name and "_".
    try std.testing.expect(couldOwn("mcp_fixture_echo", "fixture"));
    try std.testing.expect(!couldOwn("mcp_fixture_echo", "fix"));
}

test "a name only an older fx gave has that shape, and a name fx gives now does not" {
    try std.testing.expect(hasOlderFxAliasShape("mcp_alias-cut-repro-server-name-that-is-longer-than-sixty-bytes-"));
    try std.testing.expect(hasOlderFxAliasShape("mcp_alias-cut-repro-server-name-that-is-longer-than-sixty-byte_2"));
    try std.testing.expect(hasOlderFxAliasShape("mcp_a_b_c_2"));
    try std.testing.expect(hasOlderFxAliasShape("mcp_a_b_c_12"));
    try std.testing.expect(!hasOlderFxAliasShape("mcp_a_b_c_1"));
    try std.testing.expect(!hasOlderFxAliasShape("mcp_a_b_c_02"));
    try std.testing.expect(!hasOlderFxAliasShape("mcp_fixture_echo"));
    try std.testing.expect(!hasOlderFxAliasShape("mcp_alias-cut-repro-server-name-that-is-longer-_9b9218b0a64d282f"));
    try std.testing.expect(!hasOlderFxAliasShape("shell_2"));
    try std.testing.expect(!hasOlderFxAliasShape("mcp_2"));
}

test "a rule is known to name a tool the way only an older fx did, unless a listed tool has that permission name" {
    const cut = "mcp_alias-cut-repro-server-name-that-is-longer-than-sixty-bytes-";
    try std.testing.expect(ruleNamesOlderAlias(cut, &.{}));
    try std.testing.expect(ruleNamesOlderAlias("mcp_fixture_get_item_2", &.{"mcp_fixture_get_item"}));
    // A tool whose own name ends in a number has that permission name.
    try std.testing.expect(!ruleNamesOlderAlias("mcp_my-srv_step_2", &.{"mcp_my-srv_step_2"}));
    try std.testing.expect(!ruleNamesOlderAlias(cut, &.{cut}));
    // A plain name, a hashed alias, and a built-in's name are no older fx's.
    try std.testing.expect(!ruleNamesOlderAlias("mcp_a_b_c", &.{}));
    try std.testing.expect(!ruleNamesOlderAlias("mcp_fixture_get_item_8010c6f790f03b57", &.{}));
    try std.testing.expect(!ruleNamesOlderAlias("shell", &.{}));
}

test "an alias stays within 64 bytes of a function name's bytes, the same for the same identity, on fuzzed server and tool bytes" {
    try std.testing.fuzz({}, fuzzAlias, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "\x07\x00fixtureecho",
            "\x3e\x00" ++ long_server ++ "alpha",
            "\x01\x03aa_bb_c",
            "\x0a\x00caf\xc3\xa9 notelire.page",
            "\x00\x00\x1b]0;x\x07",
            "\x05\x03a/b_ca_bc",
        }) ++ @import("fuzz_corpus").mcp_tool_alias.*),
    });
}

test "every saved input of the mcp_tool_alias fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").mcp_tool_alias, mcp_tool_alias_buffer_bytes);
}

/// The most bytes of an input that `fuzzAlias` reads. A saved input past it
/// reads as empty.
const mcp_tool_alias_buffer_bytes = 512;

/// The first byte says how many of the bytes after the second name the
/// server, the second how many after those name another configured server,
/// and the rest name the tool. Two registries with those servers, one fresh,
/// give the identity the same alias, of at most 64 letters, digits, `-`, and
/// `_`, that its server could own, and hashed whenever the servers overlap.
/// The alias is hashed exactly when it is not the plain name, and the
/// permission name is the plain name.
fn fuzzAlias(_: void, smith: *std.testing.Smith) !void {
    var buffer: [mcp_tool_alias_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    const input = buffer[0..len];
    const rest = if (input.len < 2) input[input.len..] else input[2..];
    // Each length is a byte, so both together can pass 255: add them as usize.
    const server_len: usize = if (input.len < 2) 0 else @min(input[0], rest.len);
    const other_len: usize = if (input.len < 2) 0 else @min(input[1], rest.len - server_len);
    const server = rest[0..server_len];
    const other = rest[server_len..][0..other_len];
    const tool = rest[server_len + other_len ..];

    const alloc = std.testing.allocator;
    var one = Registry.init(alloc);
    defer one.deinit();
    var fresh = Registry.init(alloc);
    defer fresh.deinit();
    try one.setServers(&.{ server, other });
    try fresh.setServers(&.{ other, server });
    // A tool of the other server first, so `one` holds a name `fresh` does not.
    const neighbor = one.name(alloc, .{}, other, tool) catch |err| switch (err) {
        error.McpToolNameTaken => null,
        else => return err,
    };
    defer if (neighbor) |name| alloc.free(name);
    const first = one.name(alloc, .{}, server, tool) catch |err| switch (err) {
        // Its name is the neighbor's: it gets none, never the neighbor's.
        error.McpToolNameTaken => return,
        else => return err,
    };
    defer alloc.free(first);
    const again = try one.name(alloc, .{}, server, tool);
    defer alloc.free(again);
    const other_fresh = try fresh.name(alloc, .{}, server, tool);
    defer alloc.free(other_fresh);

    try std.testing.expectEqualStrings(first, again);
    try std.testing.expectEqualStrings(first, other_fresh);
    try std.testing.expect(first.len > 0 and first.len <= max_alias_bytes);
    for (first) |byte| try std.testing.expect(isIdentifierByte(byte));
    try std.testing.expect(core_types.isMcpToolName(first));
    try std.testing.expect(couldOwn(first, server));
    try std.testing.expectEqualStrings(server, one.serverName(first).?);
    if (!std.mem.eql(u8, server, other) and serversOverlap(server, other)) try std.testing.expect(isHashedAlias(first));
    if (neighbor) |name| if (!std.mem.eql(u8, server, other)) try std.testing.expect(!std.mem.eql(u8, name, first));
    // An alias is the plain name and not hashed-shaped, or hashed-shaped and
    // not the plain name, so a plain alias never equals a hashed one.
    const plain = try permissionNameOf(alloc, server, tool);
    defer alloc.free(plain);
    try std.testing.expect(std.mem.eql(u8, first, plain) != isHashedAlias(first));
    // The permission name is the identity's, whatever the alias is.
    try std.testing.expect(permissionNameIs(plain, server, tool));
    // A hashed alias is a name fx gives now, never an older fx's numbered
    // name, even when its hex is all digits, so a rule on it covers its own
    // tool and no sibling that shares its start.
    if (isHashedAlias(first)) {
        try std.testing.expect(!hasOlderFxAliasShape(first));
        try std.testing.expect(!olderFxAliasOf(first, plain));
    }
}

pub fn tagsFor(alloc: Allocator, server_name: []const u8, tool_name: []const u8) ![]const []u8 {
    var tags: std.ArrayList([]u8) = .empty;
    errdefer collections.freeStringList(alloc, &tags);

    try appendTag(alloc, &tags, "mcp");
    try appendTagTokens(alloc, &tags, server_name);
    try appendTagTokens(alloc, &tags, tool_name);

    return try tags.toOwnedSlice(alloc);
}

fn appendTagTokens(alloc: Allocator, tags: *std.ArrayList([]u8), text: []const u8) !void {
    var start: ?usize = null;
    for (text, 0..) |byte, index| {
        if (isIdentifierByte(byte)) {
            if (start == null) start = index;
            continue;
        }
        if (start) |s| {
            try appendTag(alloc, tags, text[s..index]);
            start = null;
        }
    }
    if (start) |s| try appendTag(alloc, tags, text[s..]);
}

fn appendTag(alloc: Allocator, tags: *std.ArrayList([]u8), raw: []const u8) !void {
    if (raw.len == 0 or tags.items.len >= max_mcp_tool_tags) return;

    const normalized = try std.ascii.allocLowerString(alloc, raw);
    errdefer alloc.free(normalized);
    for (tags.items) |tag| {
        if (std.mem.eql(u8, tag, normalized)) {
            alloc.free(normalized);
            return;
        }
    }
    try tags.append(alloc, normalized);
}

pub fn isIdentifierByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-';
}
