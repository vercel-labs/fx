const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const tool_dispatch = @import("../tooling/tool_dispatch.zig");
const Allocator = std.mem.Allocator;
const collections = @import("../shared/collections.zig");
const core_types = @import("../shared/types.zig");
const max_mcp_tool_tags: usize = 16;
/// The most bytes in an alias, the most a provider takes in a function's name.
pub const max_alias_bytes = 64;
/// A hashed alias ends in `_` and 8 lowercase hex digits.
const hash_end_bytes = 9;

/// One alias authority for a session. Retired names remain reserved so a later
/// catalog cannot silently assign an advertised name to a different tool.
///
/// A tool's alias is `mcp_<server>_<tool>` only when that name needs no change:
/// the server and the tool are only letters, digits, `-`, and `_`, the name
/// fits in 64 bytes, it is no built-in's, and no other configured server's
/// name overlaps the server's (`serversOverlap`), so no other tool could have
/// the same name. Every other tool's alias is the start of that name, `_`, and
/// 8 hex digits of the SHA-256 of its identity (`hashedAlias`). Neither depends
/// on the order fx saw tools in, the process, or the host, so no tool takes
/// another's name, and a tool whose hashed alias another holds gets none.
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
        const candidate = if (plainFits(server, tool) and !self.overlapsLocked(server) and builtins.lookup(base) == null)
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

    /// Locked by the caller.
    fn overlapsLocked(self: *const Registry, server: []const u8) bool {
        for (self.servers.items) |other| {
            if (std.mem.eql(u8, other, server)) continue;
            if (serversOverlap(server, other)) return true;
        }
        return false;
    }
};

/// Whether `mcp_<server>_<tool>` is the name as it is, with no byte changed
/// and in 64 bytes.
fn plainFits(server: []const u8, tool: []const u8) bool {
    if (server.len == 0 or tool.len == 0) return false;
    if (core_types.mcp_tool_prefix.len + server.len + 1 + tool.len > max_alias_bytes) return false;
    for (server) |byte| if (!isIdentifierByte(byte)) return false;
    for (tool) |byte| if (!isIdentifierByte(byte)) return false;
    return true;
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

/// The start of `base`, `_`, and 8 hex digits of the SHA-256 of `identity`;
/// at most `max_alias_bytes`. Owned by `alloc`.
fn hashedAlias(alloc: Allocator, base: []const u8, identity: []const u8) Allocator.Error![]u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(identity, &digest, .{});
    const hex = std.fmt.bytesToHex(digest[0..4].*, .lower);
    const start = base[0..@min(base.len, max_alias_bytes - hash_end_bytes)];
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
/// 8 lowercase hex digits, in at most `max_alias_bytes`.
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
/// from the code under test: the start of the plain name, `_`, and 8 hex
/// digits of the SHA-256 of `{len}:{server}{tool}`.
fn expectedHashedAlias(buf: []u8, plain: []const u8, server: []const u8, tool: []const u8) []const u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var len_buf: [20]u8 = undefined;
    hasher.update(std.mem.print(&len_buf, "{d}:", .{server.len}) catch unreachable);
    hasher.update(server);
    hasher.update(tool);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const start = plain[0..@min(plain.len, 64 - 9)];
    const hex = std.fmt.bytesToHex(digest[0..4].*, .lower);
    @memcpy(buf[0..start.len], start);
    buf[start.len] = '_';
    @memcpy(buf[start.len + 1 ..][0..8], &hex);
    return buf[0 .. start.len + 9];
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
