//! The pure parts of the fx login store, which keeps one Vercel login per
//! login key side by side (`tests/tla/auth/LoginPerTeam.tla`, design B): the
//! key a login is filed under, the entry filed under it, which names the
//! login's team, account, and credential and holds no secret, and the index
//! that lists the keys and names the one a new chat starts on. The tokens
//! are kept once per account, in the credential an entry names: a Vercel
//! token belongs to the sign-in, and the team is only a request header, so
//! two teams of one account share one token and one renewal.
//! `oauth_session.zig` reads and writes them.

const std = @import("std");
const types = @import("../shared/types.zig");
const text_utils = @import("../shared/text_utils.zig");

const Allocator = std.mem.Allocator;

/// The key of a login with no team yet, such as one saved by a sign-in
/// before the person picks a team.
pub const no_team = "_";
/// Splits the account part from the team part. A team name never holds it
/// (`types.validGatewayTeam`), so a key reads back unambiguously.
const account_separator = '.';
/// Two parts of at most 128 bytes and the separator.
pub const max_key_bytes = 2 * 128 + 1;
/// The index lists at most this many keys; a longer one is refused.
pub const max_index_keys = 64;
/// The largest index: `max_index_keys` of the longest key, quoted.
pub const max_index_bytes = 24 * 1024;
const index_version: i64 = 2;
const entry_version: i64 = 2;
pub const max_entry_bytes = 2048;
/// The first byte of a credential id fx makes for a login that names no
/// account; an account id is a credential id as it is.
const made_credential_prefix = 'c';
/// Lowercase hex digits after the prefix of a made credential id.
const made_credential_hex_digits = 16;
/// The first byte of a per-team SSO grant credential id (`makeGrantId`).
const grant_credential_prefix = 'g';
/// Lowercase hex digits after the prefix of a grant credential id.
pub const grant_credential_hex_digits = 16;

pub const KeyBuffer = struct {
    bytes: [max_key_bytes]u8 = undefined,
    len: usize = 0,

    pub fn slice(self: *const KeyBuffer) []const u8 {
        return self.bytes[0..self.len];
    }

    pub fn set(self: *KeyBuffer, key: []const u8) error{InvalidLoginKey}!void {
        if (!validKey(key)) return error.InvalidLoginKey;
        @memcpy(self.bytes[0..key.len], key);
        self.len = key.len;
    }
};

/// The key a login is filed under: its team (`team_id`, else `team_slug`,
/// else `no_team`), after its account and the separator when the login
/// knows its account. Fails for a part that is not a valid name.
pub fn keyFor(
    buffer: *KeyBuffer,
    account_id: ?[]const u8,
    team_id: ?[]const u8,
    team_slug: ?[]const u8,
) error{InvalidLoginKey}!void {
    const team = team_id orelse team_slug orelse no_team;
    if (!types.validGatewayTeam(team)) return error.InvalidLoginKey;
    var len: usize = 0;
    if (account_id) |account| {
        if (!types.validGatewayTeam(account)) return error.InvalidLoginKey;
        @memcpy(buffer.bytes[0..account.len], account);
        buffer.bytes[account.len] = account_separator;
        len = account.len + 1;
    }
    @memcpy(buffer.bytes[len..][0..team.len], team);
    buffer.len = len + team.len;
}

/// Whether `key` is a key `keyFor` can make: a team name, optionally after an
/// account name and the separator.
pub fn validKey(key: []const u8) bool {
    if (key.len == 0 or key.len > max_key_bytes) return false;
    const split = std.mem.findScalar(u8, key, account_separator) orelse return types.validGatewayTeam(key);
    return types.validGatewayTeam(key[0..split]) and types.validGatewayTeam(key[split + 1 ..]);
}

/// Whether `key` names no team, with or without its account: the key a
/// sign-in files its login under before its team pick.
pub fn namesNoTeam(key: []const u8) bool {
    const team = if (std.mem.findScalar(u8, key, account_separator)) |split| key[split + 1 ..] else key;
    return std.mem.eql(u8, team, no_team);
}

/// Whether `key` names an account as well as a team.
pub fn hasAccount(key: []const u8) bool {
    return std.mem.findScalar(u8, key, account_separator) != null;
}

/// A credential id: the account id when the login names its account, else
/// one fx made (`makeCredentialId`). It names a file or Keychain item, so it
/// is a valid name (`types.validGatewayTeam`).
fn validCredentialId(credential: []const u8) bool {
    return types.validGatewayTeam(credential);
}

/// The credential id an entry names for the old one-login record, which
/// stays old fx's: the entry's tokens are that record's, read and renewed in
/// place, never copied (`tests/tla/auth/LoginPerTeam.tla` `OldLoginKept`).
/// No account or made id is ever this one (`credentialFor`).
pub const old_record_credential = "_auth";

/// Whether `credential` names the old one-login record.
pub fn namesOldRecord(credential: []const u8) bool {
    return std.mem.eql(u8, credential, old_record_credential);
}

pub const CredentialBuffer = struct {
    bytes: [128]u8 = undefined,
    len: usize = 0,

    pub fn slice(self: *const CredentialBuffer) []const u8 {
        return self.bytes[0..self.len];
    }

    pub fn set(self: *CredentialBuffer, credential: []const u8) error{InvalidCredentialId}!void {
        if (!validCredentialId(credential)) return error.InvalidCredentialId;
        @memcpy(self.bytes[0..credential.len], credential);
        self.len = credential.len;
    }
};

/// The credential a login uses: its account's, or a new one of its own,
/// from `random`, for a login that names no account.
pub fn credentialFor(buffer: *CredentialBuffer, account_id: ?[]const u8, random: [made_credential_hex_digits / 2]u8) error{InvalidCredentialId}!void {
    if (account_id) |account| {
        if (namesOldRecord(account)) return error.InvalidCredentialId;
        return buffer.set(account);
    }
    buffer.bytes[0] = made_credential_prefix;
    const hex = std.fmt.bytesToHex(random, .lower);
    @memcpy(buffer.bytes[1..][0..hex.len], &hex);
    buffer.len = 1 + hex.len;
}

/// Writes a fresh per-team SSO grant credential id (`g<16 lowercase hex>`) from
/// `random`. Always valid under `types.validGatewayTeam` and never equals
/// `old_record_credential`.
pub fn makeGrantId(buffer: *CredentialBuffer, random: [grant_credential_hex_digits / 2]u8) void {
    buffer.bytes[0] = grant_credential_prefix;
    const hex = std.fmt.bytesToHex(random, .lower);
    @memcpy(buffer.bytes[1..][0..hex.len], &hex);
    buffer.len = 1 + hex.len;
}

/// Whether `credential` is a grant credential id emitted by `makeGrantId`.
pub fn isGrantId(credential: []const u8) bool {
    if (credential.len != 1 + grant_credential_hex_digits) return false;
    if (credential[0] != grant_credential_prefix) return false;
    for (credential[1..]) |byte| {
        const is_lower_hex = (byte >= '0' and byte <= '9') or (byte >= 'a' and byte <= 'f');
        if (!is_lower_hex) return false;
    }
    return true;
}

/// An entry of the login store: the team and account of the login filed
/// under its key, and the credential that holds its tokens. No secret.
pub const Entry = struct {
    team_id: ?[]u8 = null,
    team_slug: ?[]u8 = null,
    account_id: ?[]u8 = null,
    /// For an entry that names the old record (`old_record_credential`):
    /// the account fx checked the record's login belongs to when the team
    /// was picked, which a chat on this entry keeps. Not part of the key.
    old_record_account: ?[]u8 = null,
    credential: []u8,

    pub fn deinit(self: *Entry, alloc: Allocator) void {
        if (self.team_id) |value| alloc.free(value);
        if (self.team_slug) |value| alloc.free(value);
        if (self.account_id) |value| alloc.free(value);
        if (self.old_record_account) |value| alloc.free(value);
        alloc.free(self.credential);
        self.* = undefined;
    }
};

/// Reads an entry. Anything but a version 2 object whose names are valid
/// is `error.InvalidLoginEntry`. The caller owns the result.
pub fn parseEntry(alloc: Allocator, bytes: []const u8) !Entry {
    if (bytes.len > max_entry_bytes) return error.InvalidLoginEntry;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidLoginEntry,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidLoginEntry;
    const object = parsed.value.object;
    const version = object.get("version") orelse return error.InvalidLoginEntry;
    if (version != .integer or version.integer != entry_version) return error.InvalidLoginEntry;
    const credential = object.get("credential") orelse return error.InvalidLoginEntry;
    if (credential != .string or !validCredentialId(credential.string)) return error.InvalidLoginEntry;

    var entry: Entry = .{ .credential = try alloc.dupe(u8, credential.string) };
    errdefer entry.deinit(alloc);
    entry.team_id = try optionalName(alloc, object, "team_id");
    entry.team_slug = try optionalName(alloc, object, "team_slug");
    entry.account_id = try optionalName(alloc, object, "account_id");
    entry.old_record_account = try optionalName(alloc, object, "old_record_account");
    return entry;
}

fn optionalName(alloc: Allocator, object: std.json.ObjectMap, field: []const u8) !?[]u8 {
    const value = object.get(field) orelse return null;
    switch (value) {
        .null => return null,
        .string => |name| {
            if (!types.validGatewayTeam(name)) return error.InvalidLoginEntry;
            return try alloc.dupe(u8, name);
        },
        else => return error.InvalidLoginEntry,
    }
}

/// Writes `entry` as `parseEntry` reads it. The caller owns the result.
pub fn stringifyEntry(alloc: Allocator, entry: Entry) Allocator.Error![]u8 {
    return writeEntry(alloc, entry) catch |err| switch (err) {
        // The allocating writer fails only when its allocation does.
        error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
    };
}

fn writeEntry(alloc: Allocator, entry: Entry) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const writer = &out.writer;
    try writer.print("{{\"version\":{d}", .{entry_version});
    if (entry.team_id) |value| try writeName(writer, "team_id", value);
    if (entry.team_slug) |value| try writeName(writer, "team_slug", value);
    if (entry.account_id) |value| try writeName(writer, "account_id", value);
    if (entry.old_record_account) |value| try writeName(writer, "old_record_account", value);
    try writeName(writer, "credential", entry.credential);
    try writer.writeAll("}\n");
    return out.toOwnedSlice();
}

fn writeName(writer: *std.Io.Writer, field: []const u8, value: []const u8) !void {
    try writer.print(",\"{s}\":", .{field});
    try text_utils.writeJsonCompact(value, writer);
}

/// The index of the login store. Owns every string.
pub const Index = struct {
    /// The key a new chat starts on.
    last: ?[]u8 = null,
    /// Every key whose entry is in use, each once.
    keys: std.ArrayList([]u8) = .empty,
    /// Keys retired after a terminal refresh refusal, sharing `max_index_keys`
    /// with `keys` and omitted from JSON when empty.
    ended_keys: std.ArrayList([]u8) = .empty,
    /// True when the last listed login was retired (leaving `keys` empty);
    /// omitted from JSON when false.
    last_ended: bool = false,

    pub fn deinit(self: *Index, alloc: Allocator) void {
        if (self.last) |value| alloc.free(value);
        for (self.keys.items) |key| alloc.free(key);
        self.keys.deinit(alloc);
        for (self.ended_keys.items) |key| alloc.free(key);
        self.ended_keys.deinit(alloc);
        self.* = undefined;
    }

    pub fn contains(self: *const Index, key: []const u8) bool {
        for (self.keys.items) |listed| {
            if (std.mem.eql(u8, listed, key)) return true;
        }
        return false;
    }

    pub fn containsEnded(self: *const Index, key: []const u8) bool {
        for (self.ended_keys.items) |ended| {
            if (std.mem.eql(u8, ended, key)) return true;
        }
        return false;
    }

    /// Removes `key` from `ended_keys` when present. Returns true if removed.
    pub fn removeEnded(self: *Index, alloc: Allocator, key: []const u8) bool {
        for (self.ended_keys.items, 0..) |ended, position| {
            if (!std.mem.eql(u8, ended, key)) continue;
            alloc.free(self.ended_keys.orderedRemove(position));
            return true;
        }
        return false;
    }

    /// Adds `key` to `ended_keys` when not already listed or ended, evicting
    /// the oldest ended keys if needed to keep `keys.len + ended_keys.len`
    /// within `max_index_keys`. Returns true if inserted.
    pub fn addEnded(self: *Index, alloc: Allocator, key: []const u8) !bool {
        if (!validKey(key)) return error.InvalidLoginKey;
        if (self.contains(key)) return error.InvalidLoginKey;
        if (self.containsEnded(key)) return false;
        if (self.keys.items.len >= max_index_keys) return error.TooManyLogins;
        const owned = try alloc.dupe(u8, key);
        errdefer alloc.free(owned);
        try self.ended_keys.ensureUnusedCapacity(alloc, 1);
        while (self.keys.items.len + self.ended_keys.items.len >= max_index_keys and self.ended_keys.items.len > 0) {
            alloc.free(self.ended_keys.orderedRemove(0));
        }
        self.ended_keys.appendAssumeCapacity(owned);
        return true;
    }

    /// Clears `ended_keys` and resets `last_ended`. Returns true if either changed.
    pub fn clearEnded(self: *Index, alloc: Allocator) bool {
        const changed = self.ended_keys.items.len > 0 or self.last_ended;
        for (self.ended_keys.items) |key| alloc.free(key);
        self.ended_keys.clearRetainingCapacity();
        self.last_ended = false;
        return changed;
    }

    /// Lists `key`, removing it from `ended_keys` (and evicting the oldest ended
    /// keys if needed to stay within `max_index_keys` total), clears
    /// `last_ended`, and makes `key` `last` when `make_last`.
    pub fn add(self: *Index, alloc: Allocator, key: []const u8, make_last: bool) !void {
        if (!validKey(key)) return error.InvalidLoginKey;
        if (!self.contains(key)) {
            if (self.keys.items.len >= max_index_keys) return error.TooManyLogins;
            const owned = try alloc.dupe(u8, key);
            errdefer alloc.free(owned);
            try self.keys.ensureUnusedCapacity(alloc, 1);
            _ = self.removeEnded(alloc, key);
            while (self.keys.items.len + self.ended_keys.items.len >= max_index_keys and self.ended_keys.items.len > 0) {
                alloc.free(self.ended_keys.orderedRemove(0));
            }
            self.keys.appendAssumeCapacity(owned);
        } else {
            _ = self.removeEnded(alloc, key);
        }
        self.last_ended = false;
        if (make_last) try self.setLast(alloc, key);
    }

    /// Stops listing `key`. When it was `last`, `last` becomes the first key
    /// left, or none.
    pub fn remove(self: *Index, alloc: Allocator, key: []const u8) !void {
        for (self.keys.items, 0..) |listed, position| {
            if (!std.mem.eql(u8, listed, key)) continue;
            alloc.free(self.keys.orderedRemove(position));
            break;
        }
        const last = self.last orelse return;
        if (!std.mem.eql(u8, last, key)) return;
        alloc.free(last);
        self.last = null;
        if (self.keys.items.len > 0) self.last = try alloc.dupe(u8, self.keys.items[0]);
    }

    fn setLast(self: *Index, alloc: Allocator, key: []const u8) !void {
        const owned = try alloc.dupe(u8, key);
        if (self.last) |old| alloc.free(old);
        self.last = owned;
    }
};

/// Reads an index. An object of a later version is
/// `error.NewerLoginIndex`, which a newer fx wrote and this one must not
/// rewrite (R3.5). Anything else but a version 2 object with valid, unique
/// keys, and a `last` that is one of them, is `error.InvalidLoginIndex`. The
/// caller owns the result.
pub fn parseIndex(alloc: Allocator, bytes: []const u8) !Index {
    if (bytes.len > max_index_bytes) return error.InvalidLoginIndex;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidLoginIndex,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidLoginIndex;
    const object = parsed.value.object;
    const version = object.get("version") orelse return error.InvalidLoginIndex;
    if (version == .integer and version.integer > index_version) return error.NewerLoginIndex;
    if (version != .integer or version.integer != index_version) return error.InvalidLoginIndex;
    const keys = object.get("keys") orelse return error.InvalidLoginIndex;
    if (keys != .array or keys.array.items.len > max_index_keys) return error.InvalidLoginIndex;

    var index: Index = .{};
    errdefer index.deinit(alloc);
    for (keys.array.items) |key| {
        if (key != .string or !validKey(key.string) or index.contains(key.string)) return error.InvalidLoginIndex;
        try index.add(alloc, key.string, false);
    }
    if (object.get("last")) |last| switch (last) {
        .null => {},
        .string => |key| {
            if (!index.contains(key)) return error.InvalidLoginIndex;
            try index.setLast(alloc, key);
        },
        else => return error.InvalidLoginIndex,
    };
    if (object.get("ended_keys")) |ended| {
        if (ended != .array) return error.InvalidLoginIndex;
        if (index.keys.items.len + ended.array.items.len > max_index_keys) return error.InvalidLoginIndex;
        for (ended.array.items) |key| {
            if (key != .string or !validKey(key.string) or index.contains(key.string) or index.containsEnded(key.string)) {
                return error.InvalidLoginIndex;
            }
            const owned = try alloc.dupe(u8, key.string);
            errdefer alloc.free(owned);
            try index.ended_keys.append(alloc, owned);
        }
    }
    if (object.get("last_ended")) |last_ended| {
        if (last_ended != .bool) return error.InvalidLoginIndex;
        if (last_ended.bool and index.keys.items.len > 0) return error.InvalidLoginIndex;
        index.last_ended = last_ended.bool;
    }
    return index;
}

/// Writes `index` as `parseIndex` reads it. The caller owns the result.
pub fn stringifyIndex(alloc: Allocator, index: *const Index) Allocator.Error![]u8 {
    return writeIndex(alloc, index) catch |err| switch (err) {
        // The allocating writer fails only when its allocation does.
        error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
    };
}

fn writeIndex(alloc: Allocator, index: *const Index) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const writer = &out.writer;
    try writer.print("{{\"version\":{d},\"last\":", .{index_version});
    try text_utils.writeJsonCompact(index.last, writer);
    try writer.writeAll(",\"keys\":[");
    for (index.keys.items, 0..) |key, position| {
        if (position > 0) try writer.writeAll(",");
        try text_utils.writeJsonCompact(key, writer);
    }
    try writer.writeAll("]");
    if (index.ended_keys.items.len > 0) {
        try writer.writeAll(",\"ended_keys\":[");
        for (index.ended_keys.items, 0..) |key, position| {
            if (position > 0) try writer.writeAll(",");
            try text_utils.writeJsonCompact(key, writer);
        }
        try writer.writeAll("]");
    }
    if (index.last_ended) {
        try writer.writeAll(",\"last_ended\":true");
    }
    try writer.writeAll("}\n");
    return out.toOwnedSlice();
}

test "a login's key is its team, after its account when it has one" {
    var key: KeyBuffer = .{};
    try keyFor(&key, null, "team_a", "a-slug");
    try std.testing.expectEqualStrings("team_a", key.slice());
    try keyFor(&key, null, null, "a-slug");
    try std.testing.expectEqualStrings("a-slug", key.slice());
    try keyFor(&key, null, null, null);
    try std.testing.expectEqualStrings(no_team, key.slice());
    try keyFor(&key, "user_x", "team_a", null);
    try std.testing.expectEqualStrings("user_x.team_a", key.slice());
    try std.testing.expect(hasAccount(key.slice()));
    try std.testing.expect(validKey(key.slice()));
}

test "a login key refuses a team or account that is not a valid name" {
    var key: KeyBuffer = .{};
    try std.testing.expectError(error.InvalidLoginKey, keyFor(&key, null, "../auth", null));
    try std.testing.expectError(error.InvalidLoginKey, keyFor(&key, "a.b", "team_a", null));
    try std.testing.expectError(error.InvalidLoginKey, keyFor(&key, null, "", null));
    try std.testing.expect(!validKey("a.b.c"));
    try std.testing.expect(!validKey(".team"));
    try std.testing.expect(!validKey("team/../x"));
    try std.testing.expect(!validKey(""));
}

test "an index adds a key once, makes it last, and names another key last when the last one goes" {
    const alloc = std.testing.allocator;
    var index: Index = .{};
    defer index.deinit(alloc);
    try index.add(alloc, "team_a", true);
    try index.add(alloc, "team_b", true);
    try index.add(alloc, "team_a", false);
    try std.testing.expectEqual(@as(usize, 2), index.keys.items.len);
    try std.testing.expectEqualStrings("team_b", index.last.?);
    try index.remove(alloc, "team_b");
    try std.testing.expectEqualStrings("team_a", index.last.?);
    try index.remove(alloc, "team_a");
    try std.testing.expect(index.last == null);
    try std.testing.expectEqual(@as(usize, 0), index.keys.items.len);
}

test "an index writes back what it read" {
    const alloc = std.testing.allocator;
    var index = try parseIndex(alloc, "{\"version\":2,\"last\":\"team_b\",\"keys\":[\"team_a\",\"user_x.team_b\",\"team_b\"]}");
    defer index.deinit(alloc);
    try std.testing.expectEqualStrings("team_b", index.last.?);
    const text = try stringifyIndex(alloc, &index);
    defer alloc.free(text);
    try std.testing.expectEqualStrings("{\"version\":2,\"last\":\"team_b\",\"keys\":[\"team_a\",\"user_x.team_b\",\"team_b\"]}\n", text);
}

test "an index refuses another version, a bad or repeated key, and a last key it does not list" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{
        "{\"version\":1,\"last\":null,\"keys\":[]}",
        "{\"version\":2,\"last\":null,\"keys\":[\"../x\"]}",
        "{\"version\":2,\"last\":null,\"keys\":[\"a\",\"a\"]}",
        "{\"version\":2,\"last\":\"b\",\"keys\":[\"a\"]}",
        "{\"version\":2,\"last\":7,\"keys\":[\"a\"]}",
        "{\"version\":2,\"keys\":{}}",
        "[]",
        "not json",
        "",
    }) |bytes| {
        try std.testing.expectError(error.InvalidLoginIndex, parseIndex(alloc, bytes));
    }
}

test "an index of a later version is a newer fx's, apart from one that is only bad" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.NewerLoginIndex, parseIndex(alloc, "{\"version\":3,\"last\":null,\"keys\":[]}"));
    try std.testing.expectError(error.NewerLoginIndex, parseIndex(alloc, "{\"version\":99,\"keys\":\"any shape\"}"));
    try std.testing.expectError(error.InvalidLoginIndex, parseIndex(alloc, "{\"version\":\"3\",\"last\":null,\"keys\":[]}"));
    try std.testing.expectError(error.InvalidLoginIndex, parseIndex(alloc, "{\"version\":2.5,\"last\":null,\"keys\":[]}"));
}

fn fuzzParseIndex(_: void, smith: *std.testing.Smith) anyerror!void {
    const alloc = std.testing.allocator;
    var buffer: [4096]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    var index = parseIndex(alloc, buffer[0..len]) catch |err| switch (err) {
        error.InvalidLoginIndex, error.NewerLoginIndex => return,
        else => return err,
    };
    defer index.deinit(alloc);
    for (index.keys.items) |key| try std.testing.expect(validKey(key));
    for (index.ended_keys.items) |key| {
        try std.testing.expect(validKey(key));
        try std.testing.expect(!index.contains(key));
    }
    try std.testing.expect(index.keys.items.len + index.ended_keys.items.len <= max_index_keys);
    try std.testing.expect(!(index.last_ended and index.keys.items.len > 0));
    if (index.last) |last| try std.testing.expect(index.contains(last));
    // What fx writes for that index reads back as the same index.
    const text = try stringifyIndex(alloc, &index);
    defer alloc.free(text);
    var again = try parseIndex(alloc, text);
    defer again.deinit(alloc);
    try std.testing.expectEqualDeep(index.last, again.last);
    try std.testing.expectEqual(index.keys.items.len, again.keys.items.len);
    for (index.keys.items, again.keys.items) |key, read| try std.testing.expectEqualStrings(key, read);
    try std.testing.expectEqual(index.ended_keys.items.len, again.ended_keys.items.len);
    for (index.ended_keys.items, again.ended_keys.items) |key, read| try std.testing.expectEqualStrings(key, read);
    try std.testing.expectEqual(index.last_ended, again.last_ended);
}

test "a login index parses or is refused on fuzzed bytes, and what parses writes back the same" {
    try std.testing.fuzz({}, fuzzParseIndex, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{\"version\":2,\"last\":\"team_a\",\"keys\":[\"team_a\",\"team_b\"]}\n",
            "{\"version\":2,\"last\":null,\"keys\":[]}",
            "{\"version\":2,\"last\":\"user_x.team_a\",\"keys\":[\"user_x.team_a\"]}",
            "{\"version\":2,\"last\":\"a\",\"keys\":[\"a\",\"a\"]}",
            "{\"version\":2,\"keys\":[\"../auth\"]}",
            "{\"version\":2,\"keys\":[\"\xe2\x80\xaeteam\"]}",
        }) ++ @import("fuzz_corpus").login_index.*),
    });
}

test "every saved input of the login_index fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").login_index, 4096);
}

test "an entry names its team, account, and credential, and writes back what it read" {
    const alloc = std.testing.allocator;
    var entry = try parseEntry(alloc, "{\"version\":2,\"team_id\":\"team_a\",\"team_slug\":\"a-slug\",\"account_id\":\"user_x\",\"credential\":\"user_x\"}");
    defer entry.deinit(alloc);
    try std.testing.expectEqualStrings("team_a", entry.team_id.?);
    try std.testing.expectEqualStrings("user_x", entry.credential);
    const text = try stringifyEntry(alloc, entry);
    defer alloc.free(text);
    try std.testing.expectEqualStrings("{\"version\":2,\"team_id\":\"team_a\",\"team_slug\":\"a-slug\",\"account_id\":\"user_x\",\"credential\":\"user_x\"}\n", text);
}

test "an entry refuses another version, a missing or bad credential, and a bad name" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{
        "{\"version\":1,\"credential\":\"c\"}",
        "{\"version\":2}",
        "{\"version\":2,\"credential\":\"../x\"}",
        "{\"version\":2,\"credential\":\"c\",\"team_id\":\"a.b\"}",
        "{\"version\":2,\"credential\":\"c\",\"access_token\":7,\"team_slug\":3}",
        "[]",
    }) |bytes| {
        try std.testing.expectError(error.InvalidLoginEntry, parseEntry(alloc, bytes));
    }
}

test "a login that names no account gets a credential of its own, and one that does uses its account's" {
    var credential: CredentialBuffer = .{};
    try credentialFor(&credential, "user_x", @splat(0));
    try std.testing.expectEqualStrings("user_x", credential.slice());
    try credentialFor(&credential, null, .{ 0, 1, 2, 3, 4, 5, 6, 0xff });
    try std.testing.expectEqualStrings("c00010203040506ff", credential.slice());
    try std.testing.expect(validCredentialId(credential.slice()));
}

test "no account's credential is the old record's, and an entry may name the old record" {
    var credential: CredentialBuffer = .{};
    try std.testing.expectError(error.InvalidCredentialId, credentialFor(&credential, old_record_credential, @splat(0)));
    try std.testing.expect(validCredentialId(old_record_credential));
    try std.testing.expect(namesOldRecord(old_record_credential));
    try std.testing.expect(!namesOldRecord("c00010203040506ff"));
}

fn fuzzParseEntry(_: void, smith: *std.testing.Smith) anyerror!void {
    const alloc = std.testing.allocator;
    var buffer: [max_entry_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    var entry = parseEntry(alloc, buffer[0..len]) catch |err| switch (err) {
        error.InvalidLoginEntry => return,
        else => return err,
    };
    defer entry.deinit(alloc);
    try std.testing.expect(validCredentialId(entry.credential));
    // What fx writes for that entry reads back as the same entry.
    const text = try stringifyEntry(alloc, entry);
    defer alloc.free(text);
    var again = try parseEntry(alloc, text);
    defer again.deinit(alloc);
    try std.testing.expectEqualStrings(entry.credential, again.credential);
    try std.testing.expectEqualDeep(entry.team_id, again.team_id);
    try std.testing.expectEqualDeep(entry.team_slug, again.team_slug);
    try std.testing.expectEqualDeep(entry.account_id, again.account_id);
}

test "a login store entry parses or is refused on fuzzed bytes, and what parses writes back the same" {
    try std.testing.fuzz({}, fuzzParseEntry, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{\"version\":2,\"team_id\":\"team_a\",\"team_slug\":\"a\",\"account_id\":\"user_x\",\"credential\":\"user_x\"}\n",
            "{\"version\":2,\"credential\":\"c0011223344556677\"}",
            "{\"version\":2,\"credential\":\"../auth\"}",
            "{\"version\":2,\"credential\":\"c\",\"team_id\":null,\"team_slug\":\"\xe2\x80\xae\"}",
            "{\"version\":2,\"credential\":\"c\",\"credential\":\"d\"}",
            "{}",
        }) ++ @import("fuzz_corpus").login_entry.*),
    });
}

test "every saved input of the login_entry fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").login_entry, max_entry_bytes);
}

test "an entry that names the old record keeps the account fx checked, which is no part of its key" {
    const alloc = std.testing.allocator;
    var entry = try parseEntry(alloc, "{\"version\":2,\"team_id\":\"team_b\",\"old_record_account\":\"user_x\",\"credential\":\"_auth\"}");
    defer entry.deinit(alloc);
    try std.testing.expectEqualStrings("user_x", entry.old_record_account.?);
    try std.testing.expect(entry.account_id == null);
    const written = try stringifyEntry(alloc, entry);
    defer alloc.free(written);
    try std.testing.expectEqualStrings("{\"version\":2,\"team_id\":\"team_b\",\"old_record_account\":\"user_x\",\"credential\":\"_auth\"}\n", written);
    try std.testing.expectError(error.InvalidLoginEntry, parseEntry(alloc, "{\"version\":2,\"old_record_account\":\"a.b\",\"credential\":\"_auth\"}"));
}

test "makeGrantId writes a lowercase grant id distinct from the old record" {
    var credential: CredentialBuffer = .{};
    makeGrantId(&credential, .{ 0, 1, 2, 3, 4, 5, 6, 0xff });
    try std.testing.expectEqualStrings("g00010203040506ff", credential.slice());
    try std.testing.expect(isGrantId(credential.slice()));
    try std.testing.expect(validCredentialId(credential.slice()));
    try std.testing.expect(!namesOldRecord(credential.slice()));
    try std.testing.expect(!isGrantId("c00010203040506ff"));
    try std.testing.expect(!isGrantId("g00010203040506FF"));
    try std.testing.expect(!isGrantId("g00010203040506f"));
    try std.testing.expect(!isGrantId("g00010203040506fff"));
    try std.testing.expect(!isGrantId("g00010203040506fg"));
    try std.testing.expect(!isGrantId(old_record_credential));
    try std.testing.expect(!isGrantId(""));
}

test "index ended_keys and last_ended omit defaults, share max_index_keys, and reject invalid shapes" {
    const alloc = std.testing.allocator;
    var index: Index = .{};
    defer index.deinit(alloc);

    try index.add(alloc, "team_a", true);
    try index.remove(alloc, "team_a");
    try std.testing.expect(try index.addEnded(alloc, "team_a"));
    try std.testing.expect(!try index.addEnded(alloc, "team_a"));
    index.last_ended = true;

    const encoded = try stringifyIndex(alloc, &index);
    defer alloc.free(encoded);
    try std.testing.expectEqualStrings("{\"version\":2,\"last\":null,\"keys\":[],\"ended_keys\":[\"team_a\"],\"last_ended\":true}\n", encoded);

    var decoded = try parseIndex(alloc, encoded);
    defer decoded.deinit(alloc);
    try std.testing.expect(decoded.last_ended);
    try std.testing.expect(decoded.containsEnded("team_a"));

    // Adding the key back clears it from ended_keys and clears last_ended.
    try decoded.add(alloc, "team_a", true);
    try std.testing.expect(!decoded.last_ended);
    try std.testing.expect(!decoded.containsEnded("team_a"));
    const clean = try stringifyIndex(alloc, &decoded);
    defer alloc.free(clean);
    try std.testing.expectEqualStrings("{\"version\":2,\"last\":\"team_a\",\"keys\":[\"team_a\"]}\n", clean);

    // Empty ended_keys and false last_ended are omitted when re-serialized.
    var empty_defaults = try parseIndex(alloc, "{\"version\":2,\"last\":null,\"keys\":[],\"ended_keys\":[],\"last_ended\":false}");
    defer empty_defaults.deinit(alloc);
    const empty_text = try stringifyIndex(alloc, &empty_defaults);
    defer alloc.free(empty_text);
    try std.testing.expectEqualStrings("{\"version\":2,\"last\":null,\"keys\":[]}\n", empty_text);

    // Evicts oldest ended key so live keys stay within max_index_keys total.
    var capped: Index = .{};
    defer capped.deinit(alloc);
    var key_buf: [32]u8 = undefined;
    for (0..max_index_keys) |i| {
        const k = try std.mem.print(&key_buf, "ended_{d}", .{i});
        _ = try capped.addEnded(alloc, k);
    }
    try std.testing.expectEqual(max_index_keys, capped.ended_keys.items.len);
    try capped.add(alloc, "live_1", true);
    try std.testing.expectEqual(@as(usize, 1), capped.keys.items.len);
    try std.testing.expectEqual(max_index_keys - 1, capped.ended_keys.items.len);
    try std.testing.expect(!capped.containsEnded("ended_0"));
    try std.testing.expect(capped.clearEnded(alloc));
    try std.testing.expect(!capped.clearEnded(alloc));

    for ([_][]const u8{
        "{\"version\":2,\"last\":\"a\",\"keys\":[\"a\"],\"ended_keys\":[\"a\"]}",
        "{\"version\":2,\"last\":null,\"keys\":[],\"ended_keys\":[\"a\",\"a\"]}",
        "{\"version\":2,\"last\":null,\"keys\":[],\"ended_keys\":[\"../x\"]}",
        "{\"version\":2,\"last\":null,\"keys\":[],\"ended_keys\":{}}",
        "{\"version\":2,\"last\":\"a\",\"keys\":[\"a\"],\"last_ended\":true}",
        "{\"version\":2,\"last\":null,\"keys\":[],\"last_ended\":1}",
    }) |bad| {
        try std.testing.expectError(error.InvalidLoginIndex, parseIndex(alloc, bad));
    }
}
