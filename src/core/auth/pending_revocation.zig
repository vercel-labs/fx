//! Sign-outs that a provider did not confirm, kept so that fx can revoke
//! their tokens later.
//!
//! A logout keeps the tokens here before it sends the revocation and forgets
//! them once the provider confirms it, so a refused, unanswered, or
//! interrupted revocation leaves them kept. The next `fx login` or
//! `fx logout` for the same provider sends them again (`retry`), and so does
//! every TUI start, on a worker. A sign-out kept longer than `max_age_ms` is
//! dropped without a request.
//!
//! A sign-out dropped before fx could revoke it for any other reason, past
//! `max_entries` or `max_record_bytes` or in a record fx could not read, is
//! counted in the record (`List.dropped`), and the next retry reports the
//! count, so its caller can tell the person (`DroppedNotice`). The count
//! stays in the record until that caller says the person was told
//! (`endDropped`), so an fx that dies first, such as by a closed window's
//! SIGHUP, leaves it for the next retry (`tests/tla/auth/KeptDropped.tla`
//! `NeverLost`).
//!
//! MCP logins keep theirs the same way, with what their revocation needs
//! (`mcp_host/kept_sign_outs.zig`), and `fx mcp login` and `fx mcp logout`
//! retry them.
//!
//! Codex and Grok keep theirs in a private file in the profile folder, next to
//! their logins. The fx login, Google, and MCP logins keep theirs in the macOS
//! Keychain when their login's store is there (`Place.of`, `mcpPlace`), each
//! with a marker file that holds no token, so that a start with nothing kept
//! reads no Keychain item; otherwise in a private profile file. On a Keychain
//! install, an existing plaintext record merges into the Keychain and is removed
//! only after the Keychain write is verified. Each source's record changes only
//! under its own lock file, which is held for one read and one write but never
//! across a request to the provider.
//!
//! The fx that sends a sign-out leases it for as long as that can take, so
//! another fx's retry at the same time does not send it again. A sender whose
//! request failed gives its lease back (`release`), so the next retry sends
//! it while that fx stays open. A lease whose process is gone, killed during
//! the request, no longer holds it back.

const std = @import("std");
const text_utils = @import("../shared/text_utils.zig");
const builtin = @import("builtin");
const debug_trace = @import("../shared/debug_trace.zig");
const host_target = @import("../hosts/target.zig");
const native_keychain = @import("../hosts/native_keychain.zig");
const io_mod = @import("../shared/io.zig");
const leased_lock = @import("../shared/leased_lock.zig");
const process_tree = @import("../execution/process_tree.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const oauth = @import("oauth.zig");
const google_session = @import("google_session.zig");
const oauth_session = @import("oauth_session.zig");
const oauth_transport = @import("oauth_transport.zig");
const secret = @import("secret.zig");
const session_presence = @import("session_presence.zig");
const subscription_session = @import("subscription_session.zig");

const Allocator = std.mem.Allocator;

pub const Source = enum {
    codex,
    grok,
    google,
    fx_login,
    mcp,

    fn files(self: Source) Files {
        return switch (self) {
            .codex => .{ .record = "chatgpt-revocations.json", .lock = "chatgpt-revocations.lock", .label = "Codex kept sign-outs" },
            .grok => .{ .record = "grok-revocations.json", .lock = "grok-revocations.lock", .label = "Grok kept sign-outs" },
            .google => .{ .record = "google-revocations.json", .lock = "google-revocations.lock", .label = "Google kept sign-outs", .keychain_marker = "google-revocations.keychain" },
            .fx_login => .{ .record = "auth-revocations.json", .lock = "auth-revocations.lock", .label = "fx login kept sign-outs", .keychain_marker = "auth-revocations.keychain" },
            .mcp => .{ .record = "mcp-revocations.json", .lock = "mcp-revocations.lock", .label = "MCP kept sign-outs", .keychain_marker = "mcp-revocations.keychain" },
        };
    }
};

const Files = struct {
    record: []const u8,
    lock: []const u8,
    /// Names the lock in debug trace lines.
    label: []const u8,
    /// The marker file while the record is in the Keychain. Empty for a
    /// source that never keeps it there.
    keychain_marker: []const u8 = "",
};

/// What a warning adds when a sign-out's tokens are kept to revoke later.
pub const retry_later = "fx will try again later";

/// How long a sign-out stays kept. Its tokens have most likely expired at the
/// provider by then.
pub const max_age_ms: i64 = 30 * std.time.ms_per_day;
/// The most sign-outs kept for one source. Keeping one more drops the oldest,
/// and counts it (`List.dropped`).
pub const max_entries: usize = 8;
/// One sign-out always fits: its nine fields, each escaped six bytes for one
/// at most, take under 220 KiB.
pub const max_record_bytes: usize = 256 * 1024;
const max_field_bytes: usize = 4 * 1024;
const schema_version: i64 = 1;
/// The lock is held for one read and one write, a Keychain call at most each,
/// and its holder stamps it before each (`leased_lock`).
const lock_wait_ms: i64 = native_keychain.keychain_call_ms + leased_lock.slack_ms;
/// Caps how far ahead of `now_ms` a persisted lease may extend.
const max_persisted_lease_ms: i64 = 5 * std.time.ms_per_min;

/// The tokens of one sign-out, and what sending its revocation again takes.
/// Borrowed. A field its source does not use is empty.
pub const Tokens = struct {
    /// Identifies the sign-out. For an MCP login, the token its revocation
    /// sends: the refresh token when it has one, else the access token.
    refresh_token: []const u8,
    /// The fx login's access token and issuer, and the client id of the fx
    /// login and of an MCP login.
    access_token: []const u8 = "",
    issuer: []const u8 = "",
    client_id: []const u8 = "",
    /// An MCP login's revocation (`mcp_host/kept_sign_outs.zig`): the kind of
    /// token `refresh_token` is, where it goes, how the client authenticates,
    /// and the server signed in to, which decides the endpoints it may use.
    token_type_hint: []const u8 = "",
    revocation_endpoint: []const u8 = "",
    client_secret: []const u8 = "",
    client_auth: []const u8 = "",
    server_url: []const u8 = "",

    fn valid(self: Tokens) bool {
        if (self.refresh_token.len == 0) return false;
        inline for (field_names) |name| {
            if (@field(self, name).len > max_field_bytes) return false;
        }
        return true;
    }
};

/// Every field of `Tokens`, in the order a record writes them.
const field_names = .{ "refresh_token", "access_token", "issuer", "client_id", "token_type_hint", "revocation_endpoint", "client_secret", "client_auth", "server_url" };
/// The fields after `refresh_token`, which a record leaves out when empty.
const optional_field_names = .{ "access_token", "issuer", "client_id", "token_type_hint", "revocation_endpoint", "client_secret", "client_auth", "server_url" };

comptime {
    std.debug.assert(field_names.len == @typeInfo(Tokens).@"struct".field_names.len);
    std.debug.assert(optional_field_names.len + 1 == field_names.len);
}

/// The fx that is sending a sign-out now, until `until_ms` on the wall clock.
/// `keep` returns the one it takes, so its sender can give it back (`release`).
pub const Lease = struct {
    pid: i64,
    until_ms: i64,

    /// A lease for this process, for as long as sending one sign-out of
    /// `source` can take.
    fn mine(source: Source, now_ms: i64) Lease {
        return .{ .pid = processId(), .until_ms = now_ms +| sendBudgetMs(source) };
    }

    /// Whether a live fx, this one included, holds it now.
    fn live(self: Lease, alloc: Allocator, now_ms: i64) bool {
        return self.until_ms > now_ms and self.until_ms <= now_ms +| max_persisted_lease_ms and processAlive(alloc, self.pid);
    }
};

/// How long sending one sign-out can take: each of its requests within the
/// transport's limit, plus the lock's slack. The fx login asks for its
/// issuer's endpoints, then revokes two tokens (`login_flow.revokeTokens`).
fn sendBudgetMs(source: Source) i64 {
    const requests: i64 = if (source == .fx_login) 3 else 1;
    return requests * oauth_transport.default_request_timeout_ms + leased_lock.slack_ms;
}

fn processId() i64 {
    if (comptime host_target.is_wasm) return 0;
    return std.c.getpid();
}

/// A zombie, an fx that exited before its parent reaped it, counts as gone.
/// A check that fails counts as alive, so the lease still ends at its time.
fn processAlive(alloc: Allocator, pid: i64) bool {
    if (pid <= 0 or pid > std.math.maxInt(std.posix.pid_t)) return false;
    return process_tree.processIsAlive(alloc, @intCast(pid)) catch true;
}

/// One kept sign-out. Every field is owned and zeroed when released; release
/// it with `deinit`.
const Entry = struct {
    saved_at_ms: i64,
    /// The fields of `Tokens`, by the same names.
    refresh_token: []u8 = &.{},
    access_token: []u8 = &.{},
    issuer: []u8 = &.{},
    client_id: []u8 = &.{},
    token_type_hint: []u8 = &.{},
    revocation_endpoint: []u8 = &.{},
    client_secret: []u8 = &.{},
    client_auth: []u8 = &.{},
    server_url: []u8 = &.{},
    /// Who is sending it now, when anyone is.
    lease: ?Lease = null,

    fn clone(self: Entry, alloc: Allocator) !Entry {
        var copy = try init(alloc, self.saved_at_ms, self.asTokens());
        copy.lease = self.lease;
        return copy;
    }

    /// Whether a live fx, this one included, is sending it now.
    fn beingSent(self: Entry, alloc: Allocator, now_ms: i64) bool {
        const lease = self.lease orelse return false;
        return lease.live(alloc, now_ms);
    }

    fn init(alloc: Allocator, saved_at_ms: i64, tokens: Tokens) !Entry {
        var entry: Entry = .{ .saved_at_ms = saved_at_ms };
        // A field not copied yet is empty, which `deinit` skips.
        errdefer entry.deinit(alloc);
        inline for (field_names) |name| {
            const value = @field(tokens, name);
            if (value.len != 0) @field(entry, name) = try alloc.dupe(u8, value);
        }
        return entry;
    }

    fn deinit(self: *Entry, alloc: Allocator) void {
        inline for (field_names) |name| secret.zeroAndFree(alloc, @field(self, name));
        self.* = undefined;
    }

    fn asTokens(self: Entry) Tokens {
        var tokens: Tokens = .{ .refresh_token = self.refresh_token };
        inline for (optional_field_names) |name| @field(tokens, name) = @field(self, name);
        return tokens;
    }
};

/// The part of a record's dropped count that one retry tells the person now,
/// and the lease of the fx that tells it.
const Telling = struct {
    count: u32,
    lease: Lease,
};

/// The kept sign-outs of one source, oldest first.
const List = struct {
    entries: std.ArrayList(Entry) = .empty,
    /// Sign-outs dropped before fx could revoke them, which nobody told the
    /// person of yet: past `max_entries` or `max_record_bytes`, or in a record
    /// fx could not read, which counts as one since its count is unknown.
    /// Expired and unusable sign-outs are dropped on purpose and not counted.
    dropped: u32 = 0,
    /// The part of `dropped` that a retry tells now. Never more than
    /// `dropped`, so the told end takes out exactly what it held
    /// (`tests/tla/auth/KeptDropped.tla` `HoldInRecord`).
    telling: ?Telling = null,

    /// Takes the dropped count for a retry to tell, held with `lease`, and
    /// returns it: 0 when nothing is dropped, or when another live fx tells
    /// it now. A hold whose fx died, or whose lease ended, is taken again.
    fn claimDropped(self: *List, alloc: Allocator, lease: Lease, now_ms: i64) u32 {
        if (self.dropped == 0) return 0;
        if (self.telling) |held| if (held.lease.live(alloc, now_ms)) {
            debug_trace.logf("auth", "dropped kept sign-outs left to the fx that tells them count={d} pid={d}", .{ held.count, held.lease.pid });
            return 0;
        };
        self.telling = .{ .count = self.dropped, .lease = lease };
        return self.dropped;
    }

    /// Ends `lease`'s hold on the dropped count, and returns whether the list
    /// changed. Told takes the held count out; not told leaves it for the next
    /// retry. A hold that another retry took after `lease` ended stays, and
    /// that retry tells it too.
    fn endTelling(self: *List, lease: Lease, end: DroppedEnd) bool {
        const held = self.telling orelse return false;
        if (!std.meta.eql(held.lease, lease)) return false;
        if (end == .told) self.dropped -|= held.count;
        self.telling = null;
        return true;
    }

    fn deinit(self: *List, alloc: Allocator) void {
        for (self.entries.items) |*entry| entry.deinit(alloc);
        self.entries.deinit(alloc);
        self.* = undefined;
    }

    fn find(self: List, refresh_token: []const u8) ?usize {
        for (self.entries.items, 0..) |entry, index| {
            if (std.mem.eql(u8, entry.refresh_token, refresh_token)) return index;
        }
        return null;
    }

    fn removeAt(self: *List, alloc: Allocator, index: usize) void {
        var removed = self.entries.orderedRemove(index);
        removed.deinit(alloc);
    }

    /// Drops every sign-out kept longer than `max_age_ms` and returns whether
    /// the list changed. A saved time after `now_ms`, from a clock that was
    /// set back, becomes `now_ms`, so that sign-out still expires.
    fn expire(self: *List, alloc: Allocator, source: Source, now_ms: i64) bool {
        var changed = false;
        var index: usize = 0;
        while (index < self.entries.items.len) {
            const entry = &self.entries.items[index];
            if (entry.saved_at_ms > now_ms) {
                entry.saved_at_ms = now_ms;
                changed = true;
            }
            const age_ms = now_ms -| entry.saved_at_ms;
            if (age_ms > max_age_ms) {
                debug_trace.logf("auth", "kept sign-out dropped reason=expired source={t} age_ms={d}", .{ source, age_ms });
                self.removeAt(alloc, index);
                changed = true;
                continue;
            }
            index += 1;
        }
        return changed;
    }

    /// Adds a sign-out unless its refresh token is already kept, with
    /// `lease` when its sender is about to send it. Past `max_entries`,
    /// drops the oldest.
    fn add(self: *List, alloc: Allocator, source: Source, tokens: Tokens, now_ms: i64, lease: ?Lease) !void {
        if (self.find(tokens.refresh_token)) |index| {
            if (lease != null) self.entries.items[index].lease = lease;
            return;
        }
        var entry = try Entry.init(alloc, now_ms, tokens);
        errdefer entry.deinit(alloc);
        entry.lease = lease;
        try self.entries.append(alloc, entry);
        while (self.entries.items.len > max_entries) {
            debug_trace.logf("auth", "kept sign-out dropped reason=limit source={t} limit={d}", .{ source, max_entries });
            self.dropOldest(alloc);
        }
    }

    /// Drops the oldest sign-out unrevoked, and counts it for the next
    /// retry to report.
    fn dropOldest(self: *List, alloc: Allocator) void {
        self.removeAt(alloc, 0);
        self.dropped +|= 1;
    }

    fn remove(self: *List, alloc: Allocator, refresh_token: []const u8) bool {
        const index = self.find(refresh_token) orelse return false;
        self.removeAt(alloc, index);
        return true;
    }
};

/// Reads a record that `stringify` wrote. A sign-out whose refresh token came
/// earlier is skipped, and past `max_entries` the oldest are dropped and
/// counted. A record without `dropped`, from an older fx, counts none, and one
/// without `telling` has nobody telling it. An older fx that rewrites the
/// record leaves `telling` out and tells the whole count itself.
fn parse(alloc: Allocator, bytes: []const u8) !List {
    if (bytes.len > max_record_bytes) return error.InvalidKeptSignOuts;
    // The parse's arena holds the tokens, so every block it gives back is wiped.
    var wiping: secret.Wiping = .init(alloc);
    var parsed = std.json.parseFromSlice(std.json.Value, wiping.allocator(), bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidKeptSignOuts,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidKeptSignOuts;
    const object = parsed.value.object;
    const version = object.get("version") orelse return error.InvalidKeptSignOuts;
    if (version != .integer or version.integer != schema_version) return error.InvalidKeptSignOuts;
    const entries = object.get("entries") orelse return error.InvalidKeptSignOuts;
    if (entries != .array) return error.InvalidKeptSignOuts;

    var list: List = .{};
    errdefer list.deinit(alloc);
    list.dropped = std.math.cast(u32, try integerField(object, "dropped")) orelse return error.InvalidKeptSignOuts;
    const telling = std.math.cast(u32, try integerField(object, "telling")) orelse return error.InvalidKeptSignOuts;
    const teller_pid = try integerField(object, "teller_pid");
    const telling_until_ms = try integerField(object, "telling_until_ms");
    // A hold is part of the count; more than the count holds all of it.
    const held_count = @min(telling, list.dropped);
    if (held_count != 0 and teller_pid != 0) {
        list.telling = .{ .count = held_count, .lease = .{ .pid = teller_pid, .until_ms = telling_until_ms } };
    }
    for (entries.array.items) |item| {
        if (item != .object) return error.InvalidKeptSignOuts;
        const saved_at = item.object.get("saved_at_ms") orelse return error.InvalidKeptSignOuts;
        if (saved_at != .integer) return error.InvalidKeptSignOuts;
        var tokens: Tokens = .{ .refresh_token = try field(item.object, "refresh_token", .required) };
        inline for (optional_field_names) |name| @field(tokens, name) = try field(item.object, name, .optional);
        if (!tokens.valid()) return error.InvalidKeptSignOuts;
        const pid = try integerField(item.object, "sender_pid");
        const until_ms = try integerField(item.object, "sending_until_ms");
        if (list.find(tokens.refresh_token) != null) continue;
        var entry = try Entry.init(alloc, saved_at.integer, tokens);
        errdefer entry.deinit(alloc);
        if (pid != 0) entry.lease = .{ .pid = pid, .until_ms = until_ms };
        try list.entries.append(alloc, entry);
    }
    while (list.entries.items.len > max_entries) list.dropOldest(alloc);
    return list;
}

/// An optional integer field, 0 when it is absent.
fn integerField(object: std.json.ObjectMap, name: []const u8) !i64 {
    const value = object.get(name) orelse return 0;
    if (value != .integer) return error.InvalidKeptSignOuts;
    return value.integer;
}

fn field(object: std.json.ObjectMap, name: []const u8, presence: enum { required, optional }) ![]const u8 {
    const value = object.get(name) orelse return if (presence == .required) error.InvalidKeptSignOuts else "";
    if (value != .string) return error.InvalidKeptSignOuts;
    return value.string;
}

/// The record's text. The caller owns it and releases it with
/// `secret.zeroAndFree`.
fn stringify(alloc: Allocator, list: List) ![]u8 {
    // Every block the writer outgrows holds the tokens written so far. Its
    // result comes straight from `alloc`.
    var wiping: secret.Wiping = .init(alloc);
    var out: std.Io.Writer.Allocating = .init(wiping.allocator());
    errdefer out.deinit();
    try out.writer.print("{{\"version\":{d},\"entries\":[", .{schema_version});
    for (list.entries.items, 0..) |entry, index| {
        if (index != 0) try out.writer.writeByte(',');
        try out.writer.print("{{\"saved_at_ms\":{d},\"refresh_token\":", .{entry.saved_at_ms});
        try text_utils.writeJsonCompact(entry.refresh_token, &out.writer);
        inline for (optional_field_names) |name| {
            const value = @field(entry, name);
            if (value.len != 0) {
                try out.writer.writeAll(",\"" ++ name ++ "\":");
                try text_utils.writeJsonCompact(value, &out.writer);
            }
        }
        if (entry.lease) |lease| {
            try out.writer.print(",\"sender_pid\":{d},\"sending_until_ms\":{d}", .{ lease.pid, lease.until_ms });
        }
        try out.writer.writeByte('}');
    }
    try out.writer.writeByte(']');
    if (list.dropped != 0) try out.writer.print(",\"dropped\":{d}", .{list.dropped});
    if (list.telling) |held| {
        try out.writer.print(",\"telling\":{d},\"teller_pid\":{d},\"telling_until_ms\":{d}", .{ held.count, held.lease.pid, held.lease.until_ms });
    }
    try out.writer.writeAll("}\n");
    return out.toOwnedSlice();
}

/// The record's text, after dropping the oldest sign-outs until it fits
/// `max_record_bytes`. One sign-out always fits (`Tokens.valid`).
fn fittedText(alloc: Allocator, source: Source, list: *List) ![]u8 {
    while (true) {
        const text = try stringify(alloc, list.*);
        if (text.len <= max_record_bytes or list.entries.items.len <= 1) return text;
        secret.zeroAndFree(alloc, text);
        debug_trace.logf("auth", "kept sign-out dropped reason=size source={t} limit={d}", .{ source, max_record_bytes });
        list.dropOldest(alloc);
    }
}

/// Holds the fx login's record in the Keychain.
const KeychainBackend = struct {
    context: ?*anyopaque = null,
    /// Null when there is no item.
    load_fn: *const fn (?*anyopaque, Allocator) anyerror!?[]u8,
    store_fn: *const fn (?*anyopaque, []const u8) anyerror!void,
    delete_fn: *const fn (?*anyopaque, Allocator) anyerror!void,
};

const native_keychain_backend: KeychainBackend = .{
    .load_fn = nativeKeychainLoad,
    .store_fn = nativeKeychainStore,
    .delete_fn = nativeKeychainDelete,
};

fn nativeKeychainLoad(_: ?*anyopaque, alloc: Allocator) anyerror!?[]u8 {
    return native_keychain.loadOAuthPendingRevocations(alloc) catch |err| switch (err) {
        error.KeychainItemNotFound => null,
        else => err,
    };
}

fn nativeKeychainStore(_: ?*anyopaque, value: []const u8) anyerror!void {
    return native_keychain.storeOAuthPendingRevocations(value);
}

fn nativeKeychainDelete(_: ?*anyopaque, alloc: Allocator) anyerror!void {
    _ = try native_keychain.deleteOAuthPendingRevocations(alloc);
}

/// Google logins' record, in its own Keychain item.
const google_keychain_backend: KeychainBackend = .{
    .load_fn = googleKeychainLoad,
    .store_fn = googleKeychainStore,
    .delete_fn = googleKeychainDelete,
};

fn googleKeychainLoad(_: ?*anyopaque, alloc: Allocator) anyerror!?[]u8 {
    return native_keychain.loadGooglePendingRevocations(alloc) catch |err| switch (err) {
        error.KeychainItemNotFound => null,
        else => err,
    };
}

fn googleKeychainStore(_: ?*anyopaque, value: []const u8) anyerror!void {
    return native_keychain.storeGooglePendingRevocations(value);
}

fn googleKeychainDelete(_: ?*anyopaque, alloc: Allocator) anyerror!void {
    _ = try native_keychain.deleteGooglePendingRevocations(alloc);
}

/// MCP logins' record, in its own Keychain item.
const mcp_keychain_backend: KeychainBackend = .{
    .load_fn = mcpKeychainLoad,
    .store_fn = mcpKeychainStore,
    .delete_fn = mcpKeychainDelete,
};

fn mcpKeychainLoad(_: ?*anyopaque, alloc: Allocator) anyerror!?[]u8 {
    return native_keychain.loadMcpPendingRevocations(alloc) catch |err| switch (err) {
        error.KeychainItemNotFound => null,
        else => err,
    };
}

fn mcpKeychainStore(_: ?*anyopaque, value: []const u8) anyerror!void {
    return native_keychain.storeMcpPendingRevocations(value);
}

fn mcpKeychainDelete(_: ?*anyopaque, alloc: Allocator) anyerror!void {
    _ = try native_keychain.deleteMcpPendingRevocations(alloc);
}

/// Whether opening a record may create the profile folder.
const Open = enum { existing, create };

/// Where a source's record is.
pub const Place = struct {
    source: Source,
    /// Set for the fx login when its login is in the Keychain, and for MCP
    /// logins when their credential store is.
    keychain: ?KeychainBackend = null,
    /// The home folder whose profile folder holds the record; null for the
    /// process's own.
    home: ?[]const u8 = null,
    /// The folder that holds the profile folder, in place of `home`'s, set
    /// by tests.
    parent: ?std.Io.Dir = null,

    fn keychainBackendFor(source: Source) ?KeychainBackend {
        return switch (source) {
            .fx_login => native_keychain_backend,
            .google => google_keychain_backend,
            .mcp => mcp_keychain_backend,
            .codex, .grok => null,
        };
    }

    /// Resolves a source's store location from whether its login's store uses
    /// the Keychain.
    fn ofWithLoginInKeychain(source: Source, login_in_keychain: bool) Place {
        if (!login_in_keychain) return .{ .source = source };
        return .{ .source = source, .keychain = keychainBackendFor(source) };
    }

    pub fn of(source: Source) Place {
        // libfx hosts keep logins themselves; the Keychain code is macOS-only.
        if (comptime host_target.is_wasm) return .{ .source = source };
        const login_in_keychain = switch (source) {
            .fx_login => oauth_session.storesInKeychain(),
            .google => google_session.storesInKeychain(),
            .codex, .grok, .mcp => false,
        };
        return ofWithLoginInKeychain(source, login_in_keychain);
    }

    /// The profile folder, or null when there is none and `open` is `.existing`.
    fn openProfile(self: Place, open: Open) !?io_mod.VerifiedDir {
        if (comptime host_target.is_wasm) return null;
        var opened: ?std.Io.Dir = null;
        defer if (opened) |dir| dir.close(io_mod.getIo());
        const parent = self.parent orelse blk: {
            const home = self.home orelse io_mod.homeDir() orelse return null;
            opened = std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(home), .{ .iterate = true }) catch |err| switch (err) {
                error.FileNotFound => return null,
                else => return err,
            };
            break :blk opened.?;
        };
        if (open == .create) return try io_mod.openOrCreateVerifiedPrivateDirFromDir(parent, profile_paths.rootName());
        var verified_parent: io_mod.VerifiedDir = .{ .dir = parent };
        return subscription_session.openExistingPrivateFxDir(&verified_parent) catch |err| switch (err) {
            error.FileNotFound => null,
            else => err,
        };
    }

    /// Whether a record seems to exist, checked without the lock: a record
    /// that another fx writes at the same time waits for the next retry.
    fn recordExists(self: Place) !bool {
        var fx_dir = (try self.openProfile(.existing)) orelse return false;
        defer fx_dir.close();
        const files = self.source.files();
        if (self.keychain != null and try fileExistsInDir(fx_dir.dir, files.keychain_marker)) {
            return true;
        }
        return fileExistsInDir(fx_dir.dir, files.record);
    }
};

fn fileExistsInDir(dir: std.Io.Dir, name: []const u8) !bool {
    if (name.len == 0) return false;
    var current = (try session_presence.openCurrent(dir, name)) orelse return false;
    current.file.close(io_mod.getIo());
    return true;
}

/// Merges an unmigrated plaintext file record into the Keychain list, preserving
/// oldest-first order by `saved_at_ms` without duplicating entries already in
/// the Keychain. Consumes `legacy`.
fn mergeLegacyIntoKeychain(alloc: Allocator, source: Source, keychain: *List, legacy: *List) !void {
    const dropped = @max(keychain.dropped, legacy.dropped);
    var telling = keychain.telling;
    if (telling == null) {
        if (legacy.telling) |held| {
            if (held.count <= dropped) telling = held;
        }
    }
    var merged: List = .{
        .dropped = dropped,
        .telling = telling,
    };
    errdefer merged.deinit(alloc);

    var ki: usize = 0;
    var li: usize = 0;
    while (ki < keychain.entries.items.len or li < legacy.entries.items.len) {
        if (li < legacy.entries.items.len and keychain.find(legacy.entries.items[li].refresh_token) != null) {
            li += 1;
            continue;
        }
        const take_keychain = if (ki >= keychain.entries.items.len)
            false
        else if (li >= legacy.entries.items.len)
            true
        else
            keychain.entries.items[ki].saved_at_ms <= legacy.entries.items[li].saved_at_ms;

        const entry = if (take_keychain) blk: {
            const item = keychain.entries.items[ki];
            ki += 1;
            break :blk item;
        } else blk: {
            const item = legacy.entries.items[li];
            li += 1;
            break :blk item;
        };
        if (merged.find(entry.refresh_token) != null) continue;
        var copy = try entry.clone(alloc);
        errdefer copy.deinit(alloc);
        try merged.entries.append(alloc, copy);
    }
    while (merged.entries.items.len > max_entries) {
        debug_trace.logf("auth", "kept sign-out dropped reason=limit source={t} limit={d}", .{ source, max_entries });
        merged.dropOldest(alloc);
    }
    keychain.deinit(alloc);
    keychain.* = merged;
}

/// A source's record, read and written under its lock.
const Mutation = struct {
    place: Place,
    fx_dir: io_mod.VerifiedDir,
    lock: io_mod.TimedAdvisoryLock,
    /// The lease's last stamp, on the awake clock.
    stamp_ms: i64,
    /// Set by `load` when it dropped a record it could not read.
    dropped_unreadable: bool = false,
    /// Set by `load` when a plaintext record exists on disk while this source
    /// uses the Keychain, so `save` verifies the Keychain write and removes the
    /// plaintext file afterward.
    legacy_file_present: bool = false,

    fn begin(place: Place, open: Open) !?Mutation {
        var fx_dir = (try place.openProfile(open)) orelse return null;
        errdefer fx_dir.close();
        const files = place.source.files();
        const taken = try leased_lock.acquire(&fx_dir, files.lock, io_mod.awakeMilliTimestamp(), lock_wait_ms, .{}, "auth", files.label);
        return .{ .place = place, .fx_dir = fx_dir, .lock = taken.lock, .stamp_ms = taken.stamp_ms };
    }

    fn deinit(self: *Mutation) void {
        self.lock.release();
        self.fx_dir.close();
        self.* = undefined;
    }

    /// Stamps the lease again before a Keychain call.
    fn restamp(self: *Mutation) void {
        self.stamp_ms = leased_lock.restamp(self.lock.file, "auth", self.place.source.files().label);
    }

    /// The kept sign-outs. A record that is unsafe or does not parse can never
    /// be revoked from, so it is dropped with a trace line and counted as one
    /// dropped sign-out; a record that cannot be read now returns the error,
    /// so nothing overwrites it.
    fn load(self: *Mutation, alloc: Allocator) !List {
        if (self.place.keychain) |keychain| {
            var list = try self.loadKeychainList(alloc, keychain);
            errdefer list.deinit(alloc);
            var legacy = (try self.loadLegacyFileList(alloc)) orelse return list;
            defer legacy.deinit(alloc);
            self.legacy_file_present = true;
            try mergeLegacyIntoKeychain(alloc, self.place.source, &list, &legacy);
            return list;
        }
        return (try self.loadFileList(alloc)) orelse .{};
    }

    fn loadKeychainList(self: *Mutation, alloc: Allocator, keychain: KeychainBackend) !List {
        self.restamp();
        const bytes = (keychain.load_fn(keychain.context, alloc) catch |err| switch (err) {
            error.StreamTooLong => return self.dropUnreadable(err),
            else => return err,
        }) orelse {
            const marker = self.place.source.files().keychain_marker;
            if (marker.len != 0) self.deleteFile(marker) catch |err|
                debug_trace.logf("auth", "stale pending revocation marker not removed source={t} err={t}", .{ self.place.source, err });
            return .{};
        };
        defer secret.zeroAndFree(alloc, bytes);
        return parse(alloc, bytes) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return self.dropUnreadable(err),
        };
    }

    fn loadLegacyFileList(self: *Mutation, alloc: Allocator) !?List {
        const bytes = (self.readFileRecord(alloc) catch |err| switch (err) {
            error.InsecureKeptSignOuts, error.StreamTooLong => return self.dropUnreadable(err),
            else => return err,
        }) orelse return null;
        defer secret.zeroAndFree(alloc, bytes);
        return parse(alloc, bytes) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return self.dropUnreadable(err),
        };
    }

    fn loadFileList(self: *Mutation, alloc: Allocator) !?List {
        return self.loadLegacyFileList(alloc);
    }

    fn dropUnreadable(self: *Mutation, err: anyerror) List {
        debug_trace.logf("auth", "kept sign-outs dropped reason=unreadable source={t} err={t}", .{ self.place.source, err });
        self.dropped_unreadable = true;
        return .{ .dropped = 1 };
    }

    fn readFileRecord(self: *Mutation, alloc: Allocator) !?[]u8 {
        var current = (try session_presence.openCurrent(self.fx_dir.dir, self.place.source.files().record)) orelse return null;
        defer current.file.close(io_mod.getIo());
        const stat = current.stat;
        if (stat.kind != .file or stat.nlink != 1 or stat.permissions.toMode() & 0o077 != 0) return error.InsecureKeptSignOuts;
        // The read buffer grows and shrinks around the tokens. Its result
        // comes straight from `alloc`.
        var wiping: secret.Wiping = .init(alloc);
        return try io_mod.readFileToEnd(wiping.allocator(), &current.file, max_record_bytes + 1);
    }

    fn verifyKeychainWrite(self: *Mutation, alloc: Allocator, keychain: KeychainBackend, expected: []const u8) !void {
        self.restamp();
        const persisted = (try keychain.load_fn(keychain.context, alloc)) orelse return error.KeptSignOutsKeychainWriteMismatch;
        defer secret.zeroAndFree(alloc, persisted);
        if (!std.mem.eql(u8, expected, persisted)) return error.KeptSignOutsKeychainWriteMismatch;
    }

    /// Writes `list`, or removes the record when it keeps nothing and has no
    /// dropped sign-outs left to report.
    fn save(self: *Mutation, alloc: Allocator, list: *List) !void {
        if (list.entries.items.len == 0 and list.dropped == 0) return self.clear(alloc);
        const text = try fittedText(alloc, self.place.source, list);
        defer secret.zeroAndFree(alloc, text);
        if (self.place.keychain) |keychain| {
            const marker = self.place.source.files().keychain_marker;
            const had_marker = fileExistsInDir(self.fx_dir.dir, marker) catch true;
            var stored = false;
            try io_mod.durableReplaceVerified(alloc, &self.fx_dir, marker, "1\n");
            errdefer if (!had_marker and !stored) self.deleteFile(marker) catch |err|
                debug_trace.logf("auth", "pending revocation marker cleanup failed source={t} err={t}", .{ self.place.source, err });
            self.restamp();
            try keychain.store_fn(keychain.context, text);
            if (self.legacy_file_present) {
                try self.verifyKeychainWrite(alloc, keychain, text);
            }
            stored = true;
            if (self.legacy_file_present) {
                try self.deleteFile(self.place.source.files().record);
                self.legacy_file_present = false;
            }
            return;
        }
        try io_mod.durableReplaceVerified(alloc, &self.fx_dir, self.place.source.files().record, text);
    }

    fn clear(self: *Mutation, alloc: Allocator) !void {
        if (self.place.keychain) |keychain| {
            self.restamp();
            try keychain.delete_fn(keychain.context, alloc);
            try self.deleteFile(self.place.source.files().keychain_marker);
            if (self.legacy_file_present) {
                try self.deleteFile(self.place.source.files().record);
                self.legacy_file_present = false;
            }
            return;
        }
        try self.deleteFile(self.place.source.files().record);
    }

    fn deleteFile(self: *Mutation, name: []const u8) !void {
        self.fx_dir.dir.deleteFile(io_mod.getIo(), name) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        const durable: io_mod.DurableOps = .{};
        durable.sync_dir(durable.ctx, self.fx_dir.dir) catch |err| {
            debug_trace.logf("auth", "kept sign-outs removal not durable source={t} err={t}", .{ self.place.source, err });
        };
    }
};

/// Where MCP logins keep their sign-outs: beside their credential store, in
/// the profile folder under `home`, or in the Keychain when `keychain` says
/// the store is there (`mcp_host/credentials.zig`). `home` is borrowed.
pub fn mcpPlace(home: []const u8, keychain: bool) Place {
    if (comptime host_target.is_wasm) return .{ .source = .mcp, .home = home };
    const use_keychain = keychain and native_keychain.mayUseKeychain();
    return .{ .source = .mcp, .home = home, .keychain = if (use_keychain) mcp_keychain_backend else null };
}

/// Whether MCP logins may have sign-outs kept under `home`, in the Keychain
/// or a file, checked by the file or marker alone, without the lock.
pub fn mcpMayHaveKept(home: []const u8) bool {
    for ([_]bool{ false, true }) |keychain| {
        const exists = mcpPlace(home, keychain).recordExists() catch |err| blk: {
            debug_trace.logf("auth", "kept sign-outs not looked for source=mcp err={t}", .{err});
            break :blk false;
        };
        if (exists) return true;
    }
    return false;
}

/// Keeps a sign-out's tokens before its revocation is sent, leased to this
/// process while it sends them. Returns that lease, or null when they were
/// not kept; the debug trace then says why. Not for `.mcp`, which uses
/// `keepIn`.
pub fn keep(alloc: Allocator, source: Source, tokens: Tokens) ?Lease {
    return keepIn(alloc, .of(source), tokens);
}

/// Keeps a sign-out's tokens without a lease, for when no request sends them
/// now, such as when fx exits. The next `retry`, in this process or another,
/// sends them. Returns whether they were kept; when they were not, the debug
/// trace says why. Not for `.mcp`.
pub fn keepUnleased(alloc: Allocator, source: Source, tokens: Tokens) bool {
    const place: Place = .of(source);
    keepAt(alloc, place, tokens, io_mod.milliTimestamp(), null) catch |err| {
        debug_trace.logf("auth", "sign-out not kept source={t} err={t}", .{ place.source, err });
        return false;
    };
    return true;
}

/// `keep`, at `place`.
pub fn keepIn(alloc: Allocator, place: Place, tokens: Tokens) ?Lease {
    const now_ms = io_mod.milliTimestamp();
    const lease: Lease = .mine(place.source, now_ms);
    keepAt(alloc, place, tokens, now_ms, lease) catch |err| {
        debug_trace.logf("auth", "sign-out not kept source={t} err={t}", .{ place.source, err });
        return null;
    };
    return lease;
}

/// Gives back `lease`, which `keep` returned, on the kept sign-out of
/// `refresh_token` once its revocation failed: no request sends it now, so
/// the next retry, in this fx or another, sends it again. A lease another
/// sender took meanwhile stays. A lease that cannot be given back ends at
/// its time.
pub fn release(alloc: Allocator, source: Source, refresh_token: []const u8, lease: Lease) void {
    releaseIn(alloc, .of(source), refresh_token, lease);
}

/// `release`, at `place`.
pub fn releaseIn(alloc: Allocator, place: Place, refresh_token: []const u8, lease: Lease) void {
    releaseLease(alloc, place, lease, .{ .refresh_token = refresh_token });
}

fn keepAt(alloc: Allocator, place: Place, tokens: Tokens, now_ms: i64, lease: ?Lease) !void {
    if (!tokens.valid()) return error.InvalidKeptSignOut;
    var mutation = (try Mutation.begin(place, .create)) orelse return error.KeptSignOutsUnavailable;
    defer mutation.deinit();
    var list = try mutation.load(alloc);
    defer list.deinit(alloc);
    _ = list.expire(alloc, place.source, now_ms);
    try list.add(alloc, place.source, tokens, now_ms, lease);
    try mutation.save(alloc, &list);
}

/// Forgets a kept sign-out once its provider confirmed the revocation, or
/// when its login turned out not to be removed. A sign-out that cannot be
/// forgotten stays kept, and a later retry revokes it again, which is
/// harmless.
pub fn forget(alloc: Allocator, source: Source, refresh_token: []const u8) void {
    forgetIn(alloc, .of(source), refresh_token);
}

/// `forget`, at `place`.
pub fn forgetIn(alloc: Allocator, place: Place, refresh_token: []const u8) void {
    forgetAt(alloc, place, refresh_token) catch |err| {
        debug_trace.logf("auth", "kept sign-out not forgotten source={t} err={t}", .{ place.source, err });
    };
}

/// Whether the person was told of the dropped sign-outs a retry reported.
pub const DroppedEnd = enum { told, not_told };

/// Ends the hold that `outcome`'s retry took on the dropped count it
/// reported. Told takes that count out of the record; not told, such as
/// when the terminal hung up or the TUI quit first, leaves it for the next
/// retry, in this fx too. An fx that dies first ends nothing, and its hold
/// ends with it (`tests/tla/auth/KeptDropped.tla` `NeverLost`). Without a
/// dropped count, it reads nothing.
pub fn endDropped(alloc: Allocator, source: Source, outcome: RetryOutcome, end: DroppedEnd) void {
    endDroppedIn(alloc, .of(source), outcome, end);
}

/// `endDropped`, at `place`.
pub fn endDroppedIn(alloc: Allocator, place: Place, outcome: RetryOutcome, end: DroppedEnd) void {
    const lease = outcome.dropped_lease orelse return;
    endDroppedAt(alloc, place, lease, end) catch |err| {
        // The hold stays until this fx exits or its lease ends; then the
        // next retry tells the count, once more if it was told.
        debug_trace.logf("auth", "dropped kept sign-outs hold not ended source={t} count={d} end={t} err={t}", .{ place.source, outcome.dropped, end, err });
    };
}

fn endDroppedAt(alloc: Allocator, place: Place, lease: Lease, end: DroppedEnd) !void {
    var mutation = (try Mutation.begin(place, .existing)) orelse return;
    defer mutation.deinit();
    var list = try mutation.load(alloc);
    defer list.deinit(alloc);
    if (!list.endTelling(lease, end) and !mutation.dropped_unreadable and !mutation.legacy_file_present) return;
    try mutation.save(alloc, &list);
}

fn forgetAt(alloc: Allocator, place: Place, refresh_token: []const u8) !void {
    var mutation = (try Mutation.begin(place, .existing)) orelse return;
    defer mutation.deinit();
    var list = try mutation.load(alloc);
    defer list.deinit(alloc);
    if (!list.remove(alloc, refresh_token) and !mutation.dropped_unreadable and !mutation.legacy_file_present) return;
    try mutation.save(alloc, &list);
}

/// Whether a failed revocation could succeed later. One that never can, such
/// as an issuer without a revocation endpoint, is not kept: a retry would only
/// repeat the request.
pub fn retryable(err: anyerror) bool {
    return switch (err) {
        error.RevocationEndpointMissing,
        error.InvalidOAuthEndpoint,
        error.InvalidIssuer,
        error.InvalidE2EOAuthEndpoint,
        error.InvalidE2EOAuthIssuer,
        error.KeptSignOutUnusable,
        => false,
        else => true,
    };
}

/// Revokes one kept sign-out at its provider. An error that is not
/// `retryable`, such as `error.KeptSignOutUnusable`, means it can never be
/// revoked, and `retry` drops it.
pub const Revoker = struct {
    context: *const anyopaque,
    run: *const fn (context: *const anyopaque, alloc: Allocator, tokens: Tokens) anyerror!void,
};

pub const RetryOutcome = struct {
    /// Sign-outs the provider confirmed.
    revoked: usize = 0,
    /// A revocation failed; it and the ones after it stay kept.
    failed: bool = false,
    /// Sign-outs dropped before fx could revoke them that nobody told the
    /// person of yet (`List.dropped`). The caller tells the person, with
    /// `DroppedNotice`, then ends this retry's hold on them with
    /// `endDropped`.
    dropped: u32 = 0,
    /// This retry's lease on `dropped` in the record; null when it holds none.
    dropped_lease: ?Lease = null,
};

/// What fx tells the person about kept sign-outs it dropped before it could
/// revoke them: "2 earlier Codex sign-outs were dropped before fx could revoke
/// them; they may stay active until they expire." Format it with `{f}`.
pub const DroppedNotice = struct {
    count: u32,
    /// Whose sign-outs they were, such as "Codex"; empty for several
    /// providers at once.
    provider: []const u8 = "",

    pub fn format(self: DroppedNotice, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{d} earlier ", .{self.count});
        if (self.provider.len != 0) try writer.print("{s} ", .{self.provider});
        try writer.writeAll(if (self.count == 1)
            "sign-out was dropped before fx could revoke it; it may stay active until it expires."
        else
            "sign-outs were dropped before fx could revoke them; they may stay active until they expire.");
    }
};

/// Revokes every sign-out kept for `source`, oldest first, and forgets each
/// one that its provider confirms. It leaves alone the ones another live fx
/// is sending, and leases the rest while it sends them. A failure leaves the
/// rest of that provider's sign-outs for the next retry, since it is likely
/// down: for an MCP login, the rest of that server's, so the other servers'
/// still go. It gives back the lease on the ones a failure leaves kept, so
/// the next retry, also in this fx, sends them again, such as the one
/// `fx login` runs once it signed in. Runs `before` once, before the first
/// request. Reports how many sign-outs were dropped unrevoked that nobody
/// told the person of, and holds that count in the record until the caller
/// ends the hold (`endDropped`); a retry at the same time reports none of
/// it. A retry that fails before it saves the record reports none.
pub fn retry(alloc: Allocator, source: Source, revoker: Revoker, before: ?oauth.BeforeRevocation) RetryOutcome {
    return retryIn(alloc, .of(source), revoker, before);
}

/// `retry`, at `place`.
pub fn retryIn(alloc: Allocator, place: Place, revoker: Revoker, before: ?oauth.BeforeRevocation) RetryOutcome {
    return retryAt(alloc, place, io_mod.milliTimestamp(), revoker, before) catch |err| {
        debug_trace.logf("auth", "kept sign-outs not retried source={t} err={t}", .{ place.source, err });
        return .{ .failed = true };
    };
}

fn retryAt(alloc: Allocator, place: Place, now_ms: i64, revoker: Revoker, before: ?oauth.BeforeRevocation) !RetryOutcome {
    if (!try place.recordExists()) return .{};
    const lease: Lease = .mine(place.source, now_ms);
    var kept = blk: {
        var mutation = (try Mutation.begin(place, .existing)) orelse return .{};
        defer mutation.deinit();
        var list = try mutation.load(alloc);
        defer list.deinit(alloc);
        var changed = list.expire(alloc, place.source, now_ms);
        var claimed: List = .{};
        errdefer claimed.deinit(alloc);
        for (list.entries.items) |*entry| {
            if (entry.beingSent(alloc, now_ms)) continue;
            entry.lease = lease;
            // A copy the list could not take holds the tokens, so it is wiped
            // and freed here (RULES S3).
            var copy = try entry.clone(alloc);
            errdefer copy.deinit(alloc);
            try claimed.entries.append(alloc, copy);
            changed = true;
        }
        // The dropped count stays in the record, held for this retry, so an
        // fx that dies before its caller tells it leaves it for the next one.
        claimed.dropped = list.claimDropped(alloc, lease, now_ms);
        if (changed or claimed.dropped != 0 or mutation.legacy_file_present) try mutation.save(alloc, &list);
        break :blk claimed;
    };
    defer kept.deinit(alloc);

    var outcome: RetryOutcome = .{ .dropped = kept.dropped, .dropped_lease = if (kept.dropped != 0) lease else null };
    if (kept.entries.items.len == 0) return outcome;
    if (before) |notice| notice.run(notice.context);
    // The servers that failed this retry, by `server_url`: each one is likely
    // down, so its later sign-outs wait for the next retry. Codex, Grok, and
    // the fx login keep no server URL, so their first failure stops the
    // retry; one MCP server that fails leaves the others to go on.
    var failed_servers: std.ArrayList([]const u8) = .empty;
    defer failed_servers.deinit(alloc);
    for (kept.entries.items) |entry| {
        const skipped = for (failed_servers.items) |url| {
            if (std.mem.eql(u8, url, entry.server_url)) break true;
        } else false;
        if (skipped) continue;
        revoker.run(revoker.context, alloc, entry.asTokens()) catch |err| switch (retryable(err)) {
            false => {
                debug_trace.logf("auth", "kept sign-out dropped reason=unusable source={t} err={t}", .{ place.source, err });
                forgetAt(alloc, place, entry.refresh_token) catch |forget_err| {
                    debug_trace.logf("auth", "kept sign-out not forgotten source={t} err={t}", .{ place.source, forget_err });
                };
                continue;
            },
            true => {
                debug_trace.logf("auth", "kept sign-out retry failed source={t} err={t}; it and its server's later ones stay kept", .{ place.source, err });
                outcome.failed = true;
                releaseLease(alloc, place, lease, .{ .server_url = entry.server_url });
                failed_servers.append(alloc, entry.server_url) catch |append_err| {
                    debug_trace.logf("auth", "kept sign-outs retry stopped source={t} err={t}; the rest stay kept", .{ place.source, append_err });
                    return outcome;
                };
                continue;
            },
        };
        outcome.revoked += 1;
        forgetAt(alloc, place, entry.refresh_token) catch |err| {
            debug_trace.logf("auth", "kept sign-out not forgotten source={t} err={t}", .{ place.source, err });
        };
    }
    return outcome;
}

/// The kept sign-outs whose lease a failed sender gives back.
const Released = union(enum) {
    /// Every one of a server's, once a retry's revocation there failed.
    server_url: []const u8,
    /// The one a logout or a cancelled sign-in sent.
    refresh_token: []const u8,

    fn has(self: Released, entry: Entry) bool {
        return switch (self) {
            .server_url => |url| std.mem.eql(u8, entry.server_url, url),
            .refresh_token => |token| std.mem.eql(u8, entry.refresh_token, token),
        };
    }
};

/// Gives back `lease` on the kept sign-outs `released` names once their
/// revocation failed: no request sends them now, so the next retry, in this
/// fx too, sends them again. A lease another sender took meanwhile stays.
fn releaseLease(alloc: Allocator, place: Place, lease: Lease, released: Released) void {
    releaseLeaseAt(alloc, place, lease, released) catch |err| {
        debug_trace.logf("auth", "kept sign-out lease not given back source={t} err={t}; it ends at its time", .{ place.source, err });
    };
}

fn releaseLeaseAt(alloc: Allocator, place: Place, lease: Lease, released: Released) !void {
    var mutation = (try Mutation.begin(place, .existing)) orelse return;
    defer mutation.deinit();
    var list = try mutation.load(alloc);
    defer list.deinit(alloc);
    var changed = false;
    for (list.entries.items) |*entry| {
        const held = entry.lease orelse continue;
        if (!std.meta.eql(held, lease)) continue;
        if (!released.has(entry.*)) continue;
        entry.lease = null;
        changed = true;
    }
    if (!changed and !mutation.dropped_unreadable and !mutation.legacy_file_present) return;
    try mutation.save(alloc, &list);
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;
const day_ms = std.time.ms_per_day;
/// The fx login's marker file while its record is in the Keychain.
const keychain_marker = Source.fx_login.files().keychain_marker;

fn testPlace(tmp: *testing.TmpDir, source: Source) Place {
    return .{ .source = source, .parent = tmp.dir };
}

/// The refresh tokens kept at `place`, oldest first. The caller frees the
/// outer slice and each token.
fn keptTokens(alloc: Allocator, place: Place) ![][]u8 {
    var mutation = (try Mutation.begin(place, .existing)) orelse return &.{};
    defer mutation.deinit();
    var list = try mutation.load(alloc);
    defer list.deinit(alloc);
    const out = try alloc.alloc([]u8, list.entries.items.len);
    for (list.entries.items, 0..) |entry, index| out[index] = try alloc.dupe(u8, entry.refresh_token);
    return out;
}

fn freeTokens(alloc: Allocator, tokens: [][]u8) void {
    for (tokens) |token| alloc.free(token);
    alloc.free(tokens);
}

/// Checks the sign-outs kept at `place`, for the tests of this file and its callers.
pub fn expectKept(place: Place, expected: []const []const u8) !void {
    const alloc = testing.allocator;
    const kept = try keptTokens(alloc, place);
    defer freeTokens(alloc, kept);
    try testing.expectEqual(expected.len, kept.len);
    for (expected, kept) |want, got| try testing.expectEqualStrings(want, got);
}

/// A revoker that refuses the tokens in `refuse`, records the ones it was
/// sent, and runs `during` once, before its first answer, as another fx can.
const FakeRevoker = struct {
    refuse: []const []const u8 = &.{},
    unusable: []const []const u8 = &.{},
    sent: std.ArrayList([]u8) = .empty,
    during: ?*const fn (*FakeRevoker) anyerror!void = null,
    place: ?Place = null,

    fn revoker(self: *FakeRevoker) Revoker {
        return .{ .context = self, .run = run };
    }

    fn deinit(self: *FakeRevoker) void {
        for (self.sent.items) |token| testing.allocator.free(token);
        self.sent.deinit(testing.allocator);
    }

    fn run(context: *const anyopaque, alloc: Allocator, tokens: Tokens) anyerror!void {
        _ = alloc;
        const self: *FakeRevoker = @ptrCast(@alignCast(@constCast(context)));
        try self.sent.append(testing.allocator, try testing.allocator.dupe(u8, tokens.refresh_token));
        if (self.during) |during| {
            self.during = null;
            try during(self);
        }
        for (self.unusable) |token| if (std.mem.eql(u8, token, tokens.refresh_token)) return error.KeptSignOutUnusable;
        for (self.refuse) |token| if (std.mem.eql(u8, token, tokens.refresh_token)) return error.RevocationRefused;
    }
};

fn writeRecord(tmp: *testing.TmpDir, name: []const u8, bytes: []const u8, mode: u32) !void {
    var fx_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(tmp.dir, profile_paths.rootName());
    defer fx_dir.close();
    try io_mod.durableReplaceVerified(testing.allocator, &fx_dir, name, bytes);
    if (mode != 0o600) {
        var file = try fx_dir.dir.openFile(io_mod.getIo(), name, .{ .mode = .read_only });
        defer file.close(io_mod.getIo());
        try file.setPermissions(io_mod.getIo(), std.Io.File.Permissions.fromMode(@intCast(mode)));
    }
}

/// How many times `needle` occurs in the record file itself, before the
/// parser drops duplicates or old sign-outs.
fn countInRecord(tmp: *testing.TmpDir, name: []const u8, needle: []const u8) !usize {
    var fx_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(tmp.dir, profile_paths.rootName());
    defer fx_dir.close();
    var file = try fx_dir.dir.openFile(io_mod.getIo(), name, .{ .mode = .read_only });
    defer file.close(io_mod.getIo());
    const bytes = try io_mod.readFileToEnd(testing.allocator, &file, max_record_bytes + 1);
    defer testing.allocator.free(bytes);
    return std.mem.count(u8, bytes, needle);
}

fn recordMode(tmp: *testing.TmpDir, name: []const u8) !?u32 {
    var fx_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(tmp.dir, profile_paths.rootName());
    defer fx_dir.close();
    var file = fx_dir.dir.openFile(io_mod.getIo(), name, .{ .mode = .read_only }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(io_mod.getIo());
    const stat = try file.stat(io_mod.getIo());
    return @intCast(stat.permissions.toMode() & 0o777);
}

test "a fake fx login Keychain keeps the kept sign-outs out of the macOS Keychain" {
    var fake: oauth_session.FakeOAuthKeychain = .{ .alloc = std.testing.allocator };
    defer fake.deinit();
    fake.install();
    defer oauth_session.FakeOAuthKeychain.uninstall();
    try std.testing.expect(Place.of(.fx_login).keychain == null);
}

test "a kept sign-out is a private record that a confirmed retry removes" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const place = testPlace(&tmp, .codex);
    try keepAt(testing.allocator, place, .{ .refresh_token = "refresh-1" }, 10 * day_ms, null);
    try testing.expectEqual(@as(?u32, 0o600), try recordMode(&tmp, "chatgpt-revocations.json"));
    try expectKept(place, &.{"refresh-1"});

    var fake: FakeRevoker = .{};
    defer fake.deinit();
    const outcome = try retryAt(testing.allocator, place, 10 * day_ms, fake.revoker(), null);
    try testing.expectEqual(@as(usize, 1), outcome.revoked);
    try testing.expect(!outcome.failed);
    try testing.expectEqual(@as(usize, 1), fake.sent.items.len);
    try testing.expectEqualStrings("refresh-1", fake.sent.items[0]);
    try testing.expectEqual(@as(?u32, null), try recordMode(&tmp, "chatgpt-revocations.json"));
}

test "a retry that runs out of memory at any allocation leaks no copy of a kept sign-out and wipes each one it gives back" {
    // Safe build modes overwrite every block `free` gives back, so the scan
    // tells a wipe from that overwrite only in ReleaseFast and ReleaseSmall builds.
    const testing_allocator = @import("../shared/testing_allocator.zig");
    const refresh_mark = "SECRET_MARK_REFRESH";
    const secret_mark = "SECRET_MARK_CLIENT";
    var long_token: [3000]u8 = @splat('r');
    @memcpy(long_token[0..refresh_mark.len], refresh_mark);
    const tokens: Tokens = .{
        .refresh_token = &long_token,
        .token_type_hint = "refresh_token",
        .revocation_endpoint = "https://auth.example.com/revoke",
        .client_id = "cid",
        .client_secret = secret_mark ++ "-client-secret",
        .client_auth = "client_secret_post",
        .server_url = "https://mcp.example.com/mcp",
    };
    for ([_][]const u8{ refresh_mark, secret_mark }) |mark| {
        errdefer std.debug.print("needle: {s}\n", .{mark});
        // Each run refuses one allocation, the `fail_index`th, until a run asks
        // for fewer. The testing allocator's leak check names any copy left
        // over, and the scan any block given back with the mark still in it.
        var scan: testing_allocator.ReleaseScan = .{ .needle = mark };
        var fail_index: usize = 0;
        while (true) : (fail_index += 1) {
            var tmp = testing.tmpDir(.{ .iterate = true });
            defer tmp.cleanup();
            const place = testPlace(&tmp, .mcp);
            try keepAt(testing.allocator, place, tokens, 1, null);
            var fake: FakeRevoker = .{};
            defer fake.deinit();
            var once: testing_allocator.OneShotFailure = .{ .child = scan.allocator(), .fail_index = fail_index };
            // The run fails at the refused allocation; only the checks after it matter.
            _ = retryAt(once.allocator(), place, 2, fake.revoker(), null) catch {};
            if (!once.induced) break;
        }
        try testing.expect(fail_index > 0);
        try scan.expectWiped();
    }
}

test "a refused retry keeps the sign-out and the ones after it" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const place = testPlace(&tmp, .grok);
    try keepAt(testing.allocator, place, .{ .refresh_token = "a" }, 1, null);
    try keepAt(testing.allocator, place, .{ .refresh_token = "b" }, 2, null);
    try keepAt(testing.allocator, place, .{ .refresh_token = "c" }, 3, null);

    var fake: FakeRevoker = .{ .refuse = &.{"b"} };
    defer fake.deinit();
    const outcome = try retryAt(testing.allocator, place, 4, fake.revoker(), null);
    try testing.expectEqual(@as(usize, 1), outcome.revoked);
    try testing.expect(outcome.failed);
    // It stopped at the refusal: "c" was never sent.
    try testing.expectEqual(@as(usize, 2), fake.sent.items.len);
    try expectKept(place, &.{ "b", "c" });
}

test "an MCP server that refuses keeps only its own sign-outs back, and the other servers' still go" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const place = testPlace(&tmp, .mcp);
    const refusing = "https://refusing.example.com/mcp";
    const working = "https://working.example.com/mcp";
    try keepAt(testing.allocator, place, .{ .refresh_token = "refused-1", .server_url = refusing }, 1, null);
    try keepAt(testing.allocator, place, .{ .refresh_token = "works-1", .server_url = working }, 2, null);
    try keepAt(testing.allocator, place, .{ .refresh_token = "refused-2", .server_url = refusing }, 3, null);
    try keepAt(testing.allocator, place, .{ .refresh_token = "works-2", .server_url = working }, 4, null);

    var fake: FakeRevoker = .{ .refuse = &.{"refused-1"} };
    defer fake.deinit();
    const outcome = try retryAt(testing.allocator, place, 5, fake.revoker(), null);
    try testing.expectEqual(@as(usize, 2), outcome.revoked);
    try testing.expect(outcome.failed);
    // The refusing server got one request; its second sign-out waits.
    try testing.expectEqual(@as(usize, 3), fake.sent.items.len);
    try testing.expectEqualStrings("refused-1", fake.sent.items[0]);
    try testing.expectEqualStrings("works-1", fake.sent.items[1]);
    try testing.expectEqualStrings("works-2", fake.sent.items[2]);
    try expectKept(place, &.{ "refused-1", "refused-2" });

    // The refusing server's sign-outs are no longer leased, so the next
    // retry in this fx sends both.
    var again: FakeRevoker = .{};
    defer again.deinit();
    const next = try retryAt(testing.allocator, place, 6, again.revoker(), null);
    try testing.expectEqual(@as(usize, 2), next.revoked);
    try expectKept(place, &.{});
}

test "a sign-out kept exactly 30 days is retried and one kept longer is dropped unsent" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const place = testPlace(&tmp, .codex);
    const now = 100 * day_ms;
    try keepAt(testing.allocator, place, .{ .refresh_token = "old" }, now - max_age_ms - 1, null);
    try keepAt(testing.allocator, place, .{ .refresh_token = "edge" }, now - max_age_ms, null);

    var fake: FakeRevoker = .{ .refuse = &.{"edge"} };
    defer fake.deinit();
    _ = try retryAt(testing.allocator, place, now, fake.revoker(), null);
    try testing.expectEqual(@as(usize, 1), fake.sent.items.len);
    try testing.expectEqualStrings("edge", fake.sent.items[0]);
    try expectKept(place, &.{"edge"});
}

test "a saved time after now, from a clock set back, still expires 30 days later" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const place = testPlace(&tmp, .codex);
    try keepAt(testing.allocator, place, .{ .refresh_token = "future" }, 500 * day_ms, null);

    var fake: FakeRevoker = .{ .refuse = &.{"future"} };
    defer fake.deinit();
    // The clock reads 400 days now: the sign-out counts from here.
    _ = try retryAt(testing.allocator, place, 400 * day_ms, fake.revoker(), null);
    try expectKept(place, &.{"future"});
    _ = try retryAt(testing.allocator, place, 430 * day_ms + 1, fake.revoker(), null);
    try expectKept(place, &.{});
    try testing.expectEqual(@as(usize, 1), fake.sent.items.len);
}

test "the same refresh token is kept once" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const place = testPlace(&tmp, .codex);
    try keepAt(testing.allocator, place, .{ .refresh_token = "same" }, 1, null);
    try keepAt(testing.allocator, place, .{ .refresh_token = "same" }, 2, null);
    try expectKept(place, &.{"same"});
    try testing.expectEqual(@as(usize, 1), try countInRecord(&tmp, "chatgpt-revocations.json", "\"same\""));
}

test "keeping more sign-outs than the limit drops the oldest" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const place = testPlace(&tmp, .grok);
    var names: [max_entries + 2][8]u8 = undefined;
    for (&names, 0..) |*name, index| {
        const text = try std.mem.print(name, "t{d:0>7}", .{index});
        try keepAt(testing.allocator, place, .{ .refresh_token = text }, @intCast(index), null);
    }
    const kept = try keptTokens(testing.allocator, place);
    defer freeTokens(testing.allocator, kept);
    try testing.expectEqual(max_entries, kept.len);
    try testing.expectEqualStrings("t0000002", kept[0]);
    try testing.expectEqualStrings("t0000009", kept[max_entries - 1]);
    try testing.expectEqual(max_entries, try countInRecord(&tmp, "grok-revocations.json", "\"refresh_token\""));
}

/// Keeps `count` sign-outs at `place`, the first named "t0000000", one
/// millisecond apart.
fn keepNumbered(place: Place, count: usize) !void {
    var name: [8]u8 = undefined;
    for (0..count) |index| {
        const token = try std.mem.print(&name, "t{d:0>7}", .{index});
        try keepAt(testing.allocator, place, .{ .refresh_token = token }, @intCast(index), null);
    }
}

test "a sign-out dropped past the limit is reported dropped by the next retry, once" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const place = testPlace(&tmp, .codex);
    try keepNumbered(place, max_entries + 1);

    // The provider refuses, so every sign-out stays kept after both retries.
    var fake: FakeRevoker = .{ .refuse = &.{"t0000001"} };
    defer fake.deinit();
    const first = try retryAt(testing.allocator, place, 100, fake.revoker(), null);
    try testing.expectEqual(@as(u32, 1), first.dropped);
    try testing.expect(first.failed);
    endDroppedIn(testing.allocator, place, first, .told);
    const second = try retryAt(testing.allocator, place, 101, fake.revoker(), null);
    try testing.expectEqual(@as(u32, 0), second.dropped);
    const kept = try keptTokens(testing.allocator, place);
    defer freeTokens(testing.allocator, kept);
    try testing.expectEqual(max_entries, kept.len);
}

test "a record fx cannot read is reported as one dropped sign-out, once" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const place = testPlace(&tmp, .codex);
    try writeRecord(&tmp, "chatgpt-revocations.json", "{\"version\":1,\"entries\":[{\"refr", 0o600);
    var fake: FakeRevoker = .{};
    defer fake.deinit();
    const first = try retryAt(testing.allocator, place, 1, fake.revoker(), null);
    try testing.expectEqual(@as(u32, 1), first.dropped);
    try testing.expectEqual(@as(usize, 0), fake.sent.items.len);
    // The count of one stays in a record of its own until the person is told.
    try testing.expectEqual(@as(?u32, 0o600), try recordMode(&tmp, "chatgpt-revocations.json"));
    endDroppedIn(testing.allocator, place, first, .told);
    try testing.expectEqual(@as(?u32, null), try recordMode(&tmp, "chatgpt-revocations.json"));
    const second = try retryAt(testing.allocator, place, 2, fake.revoker(), null);
    try testing.expectEqual(@as(u32, 0), second.dropped);

    // A keep that replaces such a record keeps the count for the next retry.
    try writeRecord(&tmp, "chatgpt-revocations.json", "{}", 0o600);
    try keepAt(testing.allocator, place, .{ .refresh_token = "new" }, 3, null);
    const third = try retryAt(testing.allocator, place, 4, fake.revoker(), null);
    try testing.expectEqual(@as(u32, 1), third.dropped);
    try testing.expectEqual(@as(usize, 1), third.revoked);
}

/// Saves a record at `place` that keeps no sign-out, only `dropped` and the
/// hold `telling` on it, as an earlier fx left it.
fn saveDropped(place: Place, dropped: u32, telling: ?Telling) !void {
    var mutation = (try Mutation.begin(place, .create)).?;
    defer mutation.deinit();
    var list: List = .{ .dropped = dropped, .telling = telling };
    defer list.deinit(testing.allocator);
    try mutation.save(testing.allocator, &list);
}

/// The record at `place` as it reads now. The caller frees it with `deinit`.
fn loadList(place: Place) !List {
    var mutation = (try Mutation.begin(place, .existing)).?;
    defer mutation.deinit();
    return mutation.load(testing.allocator);
}

test "a record that holds only a dropped count stays until the person is told" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const place = testPlace(&tmp, .grok);
    try saveDropped(place, 2, null);
    try testing.expectEqual(@as(?u32, 0o600), try recordMode(&tmp, "grok-revocations.json"));
    // Forgetting a sign-out that is not kept leaves the count.
    try forgetAt(testing.allocator, place, "absent");
    try testing.expectEqual(@as(?u32, 0o600), try recordMode(&tmp, "grok-revocations.json"));

    var fake: FakeRevoker = .{};
    defer fake.deinit();
    const outcome = try retryAt(testing.allocator, place, 1, fake.revoker(), null);
    try testing.expectEqual(@as(u32, 2), outcome.dropped);
    // The retry reported it, but fx could still die before it tells.
    try testing.expectEqual(@as(?u32, 0o600), try recordMode(&tmp, "grok-revocations.json"));
    endDroppedIn(testing.allocator, place, outcome, .told);
    try testing.expectEqual(@as(?u32, null), try recordMode(&tmp, "grok-revocations.json"));
}

test "a sign-out dropped to fit the record's size is reported dropped by the next retry" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const place = testPlace(&tmp, .mcp);
    // Eight sign-outs with every field at its limit pass `max_record_bytes`.
    var field_text: [max_field_bytes]u8 = @splat('f');
    for (0..max_entries) |index| {
        field_text[0] = 'a' + @as(u8, @intCast(index));
        var tokens: Tokens = .{ .refresh_token = &field_text };
        inline for (optional_field_names) |name| @field(tokens, name) = &field_text;
        try keepAt(testing.allocator, place, tokens, @intCast(index), null);
    }
    var fake: FakeRevoker = .{};
    defer fake.deinit();
    const outcome = try retryAt(testing.allocator, place, max_entries, fake.revoker(), null);
    try testing.expectEqual(@as(u32, 1), outcome.dropped);
    try testing.expectEqual(@as(usize, max_entries - 1), outcome.revoked);
}

test "the dropped count is written only when set, reads back, and a record without it reads as none dropped" {
    const alloc = testing.allocator;
    var none = try parse(alloc, "{\"version\":1,\"entries\":[{\"saved_at_ms\":1,\"refresh_token\":\"r\"}]}");
    defer none.deinit(alloc);
    try testing.expectEqual(@as(u32, 0), none.dropped);
    const plain = try stringify(alloc, none);
    defer secret.zeroAndFree(alloc, plain);
    try testing.expect(std.mem.find(u8, plain, "dropped") == null);

    none.dropped = 3;
    const counted = try stringify(alloc, none);
    defer secret.zeroAndFree(alloc, counted);
    try testing.expectEqualStrings("{\"version\":1,\"entries\":[{\"saved_at_ms\":1,\"refresh_token\":\"r\"}],\"dropped\":3}\n", counted);
    var again = try parse(alloc, counted);
    defer again.deinit(alloc);
    try testing.expectEqual(@as(u32, 3), again.dropped);
    try testing.expectEqual(@as(usize, 1), again.entries.items.len);

    // A hand-made record past `max_entries` counts the ones it drops.
    var over: std.Io.Writer.Allocating = .init(alloc);
    defer over.deinit();
    try over.writer.writeAll("{\"version\":1,\"dropped\":1,\"entries\":[");
    for (0..max_entries + 2) |index| {
        if (index != 0) try over.writer.writeByte(',');
        try over.writer.print("{{\"saved_at_ms\":{d},\"refresh_token\":\"t{d}\"}}", .{ index, index });
    }
    try over.writer.writeAll("]}");
    var trimmed = try parse(alloc, over.written());
    defer trimmed.deinit(alloc);
    try testing.expectEqual(@as(u32, 3), trimmed.dropped);
    try testing.expectEqual(max_entries, trimmed.entries.items.len);

    for ([_][]const u8{ "-1", "4294967296", "1.5", "\"2\"" }) |bad| {
        var text: [80]u8 = undefined;
        const record = try std.mem.print(&text, "{{\"version\":1,\"entries\":[],\"dropped\":{s}}}", .{bad});
        try testing.expectError(error.InvalidKeptSignOuts, parse(alloc, record));
    }
}

test "the dropped notice says how many, and whose when it names a provider" {
    var buffer: [256]u8 = undefined;
    try testing.expectEqualStrings(
        "1 earlier Codex sign-out was dropped before fx could revoke it; it may stay active until it expires.",
        try std.mem.print(&buffer, "{f}", .{DroppedNotice{ .count = 1, .provider = "Codex" }}),
    );
    try testing.expectEqualStrings(
        "2 earlier sign-outs were dropped before fx could revoke them; they may stay active until they expire.",
        try std.mem.print(&buffer, "{f}", .{DroppedNotice{ .count = 2 }}),
    );
}

test "dropped sign-outs nobody was told of are told by the next retry, in this fx too" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const place = testPlace(&tmp, .codex);
    var fake: FakeRevoker = .{};
    defer fake.deinit();
    try saveDropped(place, 2, null);
    const missed = try retryAt(testing.allocator, place, 0, fake.revoker(), null);
    try testing.expectEqual(@as(u32, 2), missed.dropped);
    endDroppedIn(testing.allocator, place, missed, .not_told);
    const told = try retryAt(testing.allocator, place, 0, fake.revoker(), null);
    try testing.expectEqual(@as(u32, 2), told.dropped);
    endDroppedIn(testing.allocator, place, told, .told);
    try testing.expectEqual(@as(u32, 0), (try retryAt(testing.allocator, place, 0, fake.revoker(), null)).dropped);
    try testing.expect(!try place.recordExists());

    // Next to a kept sign-out, the count stays while the sign-out is sent.
    try keepAt(testing.allocator, place, .{ .refresh_token = "kept-refresh" }, 0, null);
    {
        var list = try loadList(place);
        defer list.deinit(testing.allocator);
        list.dropped = 1;
        var mutation = (try Mutation.begin(place, .existing)).?;
        defer mutation.deinit();
        try mutation.save(testing.allocator, &list);
    }
    const outcome = try retryAt(testing.allocator, place, 0, fake.revoker(), null);
    try testing.expectEqual(@as(u32, 1), outcome.dropped);
    try testing.expectEqual(@as(usize, 1), outcome.revoked);
    try testing.expect(try place.recordExists());
    endDroppedIn(testing.allocator, place, outcome, .told);
    try testing.expect(!try place.recordExists());
}

test "a dropped count whose fx died before it told it is told by the next retry" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const place = testPlace(&tmp, .mcp);
    var fake: FakeRevoker = .{};
    defer fake.deinit();
    // No process has this ID: its fx was killed, such as by a closed
    // window's SIGHUP, while its retry still sent the sign-outs.
    const gone: i64 = std.math.maxInt(i32);
    try saveDropped(place, 3, .{ .count = 3, .lease = .{ .pid = gone, .until_ms = 50_000 } });
    const outcome = try retryAt(testing.allocator, place, 1_000, fake.revoker(), null);
    try testing.expectEqual(@as(u32, 3), outcome.dropped);
    endDroppedIn(testing.allocator, place, outcome, .told);
    try testing.expect(!try place.recordExists());
}

test "a retry leaves the dropped count to a live fx that tells it until its lease ends" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const place = testPlace(&tmp, .grok);
    var fake: FakeRevoker = .{};
    defer fake.deinit();
    try saveDropped(place, 2, null);
    const first = try retryAt(testing.allocator, place, 1_000, fake.revoker(), null);
    try testing.expectEqual(@as(u32, 2), first.dropped);
    // Another retry at the same time, in this fx or another, tells nothing.
    const meanwhile = try retryAt(testing.allocator, place, 1_001, fake.revoker(), null);
    try testing.expectEqual(@as(u32, 0), meanwhile.dropped);
    try testing.expectEqual(@as(?Lease, null), meanwhile.dropped_lease);
    // Once the first one's lease ends, a retry takes the count again and tells it too.
    const late = try retryAt(testing.allocator, place, first.dropped_lease.?.until_ms, fake.revoker(), null);
    try testing.expectEqual(@as(u32, 2), late.dropped);
    // The first one's end leaves alone the hold the late one took.
    endDroppedIn(testing.allocator, place, first, .told);
    {
        var list = try loadList(place);
        defer list.deinit(testing.allocator);
        try testing.expectEqual(@as(u32, 2), list.dropped);
        try testing.expectEqual(late.dropped_lease.?, list.telling.?.lease);
    }
    endDroppedIn(testing.allocator, place, late, .told);
    try testing.expect(!try place.recordExists());
}

test "a told end takes out only what its retry held, so a drop meanwhile is told next" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const place = testPlace(&tmp, .codex);
    var fake: FakeRevoker = .{};
    defer fake.deinit();
    try keepNumbered(place, max_entries + 1);
    const outcome = try retryAt(testing.allocator, place, 100, fake.revoker(), null);
    try testing.expectEqual(@as(u32, 1), outcome.dropped);
    // Another fx keeps one more than the limit while this one tells.
    try keepNumbered(place, max_entries + 1);
    endDroppedIn(testing.allocator, place, outcome, .told);
    var list = try loadList(place);
    defer list.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 1), list.dropped);
    try testing.expectEqual(@as(?Telling, null), list.telling);
}

test "a retry with nothing dropped holds nothing" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const place = testPlace(&tmp, .codex);
    var fake: FakeRevoker = .{ .refuse = &.{"kept"} };
    defer fake.deinit();
    try keepAt(testing.allocator, place, .{ .refresh_token = "kept" }, 0, null);
    const outcome = try retryAt(testing.allocator, place, 1, fake.revoker(), null);
    try testing.expectEqual(@as(u32, 0), outcome.dropped);
    try testing.expectEqual(@as(?Lease, null), outcome.dropped_lease);
    var list = try loadList(place);
    defer list.deinit(testing.allocator);
    try testing.expectEqual(@as(?Telling, null), list.telling);
}

test "a hold on the dropped count reads back, older records read with none, and a hold past the count holds all of it" {
    const alloc = testing.allocator;
    var held: List = .{ .dropped = 3, .telling = .{ .count = 2, .lease = .{ .pid = 7, .until_ms = 9 } } };
    const text = try stringify(alloc, held);
    defer secret.zeroAndFree(alloc, text);
    try testing.expectEqualStrings("{\"version\":1,\"entries\":[],\"dropped\":3,\"telling\":2,\"teller_pid\":7,\"telling_until_ms\":9}\n", text);
    var again = try parse(alloc, text);
    defer again.deinit(alloc);
    try testing.expectEqual(held.telling, again.telling);
    held.deinit(alloc);

    // An older fx wrote no hold, or rewrote the record and left it out.
    var older = try parse(alloc, "{\"version\":1,\"entries\":[],\"dropped\":3}");
    defer older.deinit(alloc);
    try testing.expectEqual(@as(?Telling, null), older.telling);
    var no_pid = try parse(alloc, "{\"version\":1,\"entries\":[],\"dropped\":3,\"telling\":2}");
    defer no_pid.deinit(alloc);
    try testing.expectEqual(@as(?Telling, null), no_pid.telling);
    var past = try parse(alloc, "{\"version\":1,\"entries\":[],\"dropped\":1,\"telling\":5,\"teller_pid\":7,\"telling_until_ms\":9}");
    defer past.deinit(alloc);
    try testing.expectEqual(@as(u32, 1), past.telling.?.count);
    var nothing = try parse(alloc, "{\"version\":1,\"entries\":[],\"telling\":5,\"teller_pid\":7,\"telling_until_ms\":9}");
    defer nothing.deinit(alloc);
    try testing.expectEqual(@as(?Telling, null), nothing.telling);

    for ([_][]const u8{ "-1", "4294967296", "1.5", "\"2\"" }) |bad| {
        var buffer: [96]u8 = undefined;
        const record = try std.mem.print(&buffer, "{{\"version\":1,\"entries\":[],\"dropped\":3,\"telling\":{s},\"teller_pid\":7}}", .{bad});
        try testing.expectError(error.InvalidKeptSignOuts, parse(alloc, record));
    }
}

test "an empty, cut off, other-version, oversized, or shared record is dropped and replaced" {
    const cases = [_]struct { bytes: []const u8, mode: u32 }{
        .{ .bytes = "", .mode = 0o600 },
        .{ .bytes = "{\"version\":1,\"entries\":[{\"saved_at_ms\":1,\"refr", .mode = 0o600 },
        .{ .bytes = "{\"version\":2,\"entries\":[]}", .mode = 0o600 },
        .{ .bytes = "{\"version\":1,\"entries\":[{\"saved_at_ms\":1,\"refresh_token\":\"\"}]}", .mode = 0o600 },
        .{ .bytes = "{\"version\":1,\"entries\":[{\"saved_at_ms\":1,\"refresh_token\":\"x\"}]}", .mode = 0o644 },
    };
    for (cases) |case| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const place = testPlace(&tmp, .codex);
        try writeRecord(&tmp, "chatgpt-revocations.json", case.bytes, case.mode);
        try keepAt(testing.allocator, place, .{ .refresh_token = "new" }, 1, null);
        try expectKept(place, &.{"new"});
        try testing.expectEqual(@as(?u32, 0o600), try recordMode(&tmp, "chatgpt-revocations.json"));
    }

    // A record past the limit is too long to read.
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const big = try testing.allocator.alloc(u8, max_record_bytes + 2);
    defer testing.allocator.free(big);
    @memset(big, ' ');
    try writeRecord(&tmp, "chatgpt-revocations.json", big, 0o600);
    var fake: FakeRevoker = .{};
    defer fake.deinit();
    const outcome = try retryAt(testing.allocator, testPlace(&tmp, .codex), 1, fake.revoker(), null);
    try testing.expectEqual(@as(usize, 0), fake.sent.items.len);
    try testing.expectEqual(@as(u32, 1), outcome.dropped);
    // Only the count of one stays, until the person is told.
    try testing.expectEqual(@as(?u32, 0o600), try recordMode(&tmp, "chatgpt-revocations.json"));
    endDroppedIn(testing.allocator, testPlace(&tmp, .codex), outcome, .told);
    try testing.expectEqual(@as(?u32, null), try recordMode(&tmp, "chatgpt-revocations.json"));
}

test "tokens that are empty or too long are not kept" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const place = testPlace(&tmp, .fx_login);
    try testing.expectError(error.InvalidKeptSignOut, keepAt(testing.allocator, place, .{ .refresh_token = "" }, 1, null));
    const long = try testing.allocator.alloc(u8, max_field_bytes + 1);
    defer testing.allocator.free(long);
    @memset(long, 'a');
    try testing.expectError(error.InvalidKeptSignOut, keepAt(testing.allocator, place, .{ .refresh_token = "r", .access_token = long }, 1, null));
    try testing.expectEqual(@as(?u32, null), try recordMode(&tmp, "auth-revocations.json"));
}

test "a sign-out its revoker calls unusable is dropped and the retry goes on" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const place = testPlace(&tmp, .fx_login);
    try keepAt(testing.allocator, place, .{ .refresh_token = "broken" }, 1, null);
    try keepAt(testing.allocator, place, .{ .refresh_token = "fine", .access_token = "access", .issuer = "https://vercel.com", .client_id = "cl" }, 2, null);
    var fake: FakeRevoker = .{ .unusable = &.{"broken"} };
    defer fake.deinit();
    const outcome = try retryAt(testing.allocator, place, 3, fake.revoker(), null);
    try testing.expectEqual(@as(usize, 1), outcome.revoked);
    try testing.expect(!outcome.failed);
    try expectKept(place, &.{});
}

test "the fx login's sign-out keeps its issuer, client id, and both tokens" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const place = testPlace(&tmp, .fx_login);
    try keepAt(testing.allocator, place, .{ .refresh_token = "refresh", .access_token = "access", .issuer = "https://vercel.com", .client_id = "cl_1" }, 1, null);
    var mutation = (try Mutation.begin(place, .existing)).?;
    defer mutation.deinit();
    var list = try mutation.load(testing.allocator);
    defer list.deinit(testing.allocator);
    const kept = list.entries.items[0].asTokens();
    try testing.expectEqualStrings("refresh", kept.refresh_token);
    try testing.expectEqualStrings("access", kept.access_token);
    try testing.expectEqualStrings("https://vercel.com", kept.issuer);
    try testing.expectEqualStrings("cl_1", kept.client_id);
}

test "an MCP login's sign-out keeps its revocation in its own private record" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const place = testPlace(&tmp, .mcp);
    const tokens: Tokens = .{
        .refresh_token = "refresh",
        .client_id = "client",
        .token_type_hint = "refresh_token",
        .revocation_endpoint = "https://auth.example.com/revoke",
        .client_secret = "secret \"quoted\"",
        .client_auth = "client_secret_basic",
        .server_url = "https://mcp.example.com/mcp",
    };
    try keepAt(testing.allocator, place, tokens, 1, null);
    try testing.expectEqual(@as(?u32, 0o600), try recordMode(&tmp, "mcp-revocations.json"));
    try testing.expectEqual(@as(?u32, null), try recordMode(&tmp, "auth-revocations.json"));

    var mutation = (try Mutation.begin(place, .existing)).?;
    defer mutation.deinit();
    var list = try mutation.load(testing.allocator);
    defer list.deinit(testing.allocator);
    const kept = list.entries.items[0].asTokens();
    inline for (field_names) |name| try testing.expectEqualStrings(@field(tokens, name), @field(kept, name));
}

test "MCP sign-outs are kept under their credential store's home, and found there without the lock" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(home);
    try testing.expect(!mcpMayHaveKept(home));
    const place = mcpPlace(home, false);
    try keepAt(testing.allocator, place, .{ .refresh_token = "r", .revocation_endpoint = "https://as/revoke" }, 1, null);
    try testing.expect(mcpMayHaveKept(home));
    try testing.expectEqual(@as(?u32, 0o600), try recordMode(&tmp, "mcp-revocations.json"));

    var fake: FakeRevoker = .{};
    defer fake.deinit();
    _ = try retryAt(testing.allocator, place, 2, fake.revoker(), null);
    try testing.expectEqual(@as(usize, 1), fake.sent.items.len);
    try testing.expect(!mcpMayHaveKept(home));
}

test "an MCP Keychain record has its own marker, apart from the fx login's" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var keychain: MemoryKeychain = .{};
    defer keychain.deinit();
    const place: Place = .{ .source = .mcp, .keychain = keychain.backend(), .parent = tmp.dir };
    try keepAt(testing.allocator, place, .{ .refresh_token = "r", .revocation_endpoint = "https://as/revoke" }, 1, null);
    try testing.expectEqual(@as(?u32, 0o600), try recordMode(&tmp, "mcp-revocations.keychain"));
    try testing.expectEqual(@as(?u32, null), try recordMode(&tmp, keychain_marker));
    try testing.expectEqual(@as(?u32, null), try recordMode(&tmp, "mcp-revocations.json"));
    // The fx login's record, which is somewhere else, still reads as empty.
    var fake: FakeRevoker = .{};
    defer fake.deinit();
    _ = try retryAt(testing.allocator, testPlace(&tmp, .fx_login), 2, fake.revoker(), null);
    try testing.expectEqual(@as(usize, 0), fake.sent.items.len);
}

test "pending revocation backend selection uses profile file when FX_DISABLE_KEYCHAIN is on" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("FX_DISABLE_KEYCHAIN", "1");
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    try testing.expect(mcpPlace("/Users/example", true).keychain == null);
}

test "google kept sign-outs select Keychain on macOS with switch off and profile file with switch on" {
    try testing.expectEqualStrings("google-revocations.keychain", Source.google.files().keychain_marker);

    const kc = Place.ofWithLoginInKeychain(.google, true);
    try testing.expect(kc.keychain != null);
    try testing.expectEqual(google_keychain_backend.load_fn, kc.keychain.?.load_fn);
    try testing.expectEqual(google_keychain_backend.store_fn, kc.keychain.?.store_fn);
    try testing.expectEqual(google_keychain_backend.delete_fn, kc.keychain.?.delete_fn);
    try testing.expect(Place.ofWithLoginInKeychain(.google, false).keychain == null);
    try testing.expect(Place.ofWithLoginInKeychain(.codex, true).keychain == null);
    try testing.expect(Place.ofWithLoginInKeychain(.grok, true).keychain == null);
}

fn expectNoTokenInDir(dir: std.Io.Dir, needle: []const u8) !void {
    var iter = dir.iterate();
    while (try iter.next(io_mod.getIo())) |entry| {
        if (entry.kind == .directory) {
            var child = try dir.openDir(io_mod.getIo(), entry.name, .{ .iterate = true, .follow_symlinks = false });
            defer child.close(io_mod.getIo());
            try expectNoTokenInDir(child, needle);
            continue;
        }
        if (entry.kind != .file) continue;
        const data = try dir.readFileAlloc(io_mod.getIo(), entry.name, testing.allocator, .limited(1024 * 1024));
        defer testing.allocator.free(data);
        try testing.expect(std.mem.find(u8, data, needle) == null);
    }
}

test "google kept sign-outs migrate plaintext google-revocations.json into Keychain without losing entries" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const file_place = testPlace(&tmp, .google);
    try keepAt(testing.allocator, file_place, .{ .refresh_token = "1//fxsentinel-k8-legacy-a" }, 10, null);
    try keepAt(testing.allocator, file_place, .{ .refresh_token = "1//fxsentinel-k8-legacy-b" }, 20, null);
    try testing.expectEqual(@as(?u32, 0o600), try recordMode(&tmp, "google-revocations.json"));

    var keychain: MemoryKeychain = .{};
    defer keychain.deinit();
    const kc_place: Place = .{ .source = .google, .keychain = keychain.backend(), .parent = tmp.dir };

    // A retry whose provider refuses still migrates the plaintext record into the Keychain.
    var fake: FakeRevoker = .{ .refuse = &.{"1//fxsentinel-k8-legacy-a"} };
    defer fake.deinit();
    const outcome = try retryAt(testing.allocator, kc_place, 30, fake.revoker(), null);
    try testing.expect(outcome.failed);
    try testing.expectEqual(@as(usize, 0), outcome.revoked);
    try testing.expect(keychain.value != null);
    try testing.expect(std.mem.find(u8, keychain.value.?, "1//fxsentinel-k8-legacy-a") != null);
    try testing.expect(std.mem.find(u8, keychain.value.?, "1//fxsentinel-k8-legacy-b") != null);
    try testing.expectEqual(@as(?u32, 0o600), try recordMode(&tmp, "google-revocations.keychain"));
    try testing.expectEqual(@as(?u32, null), try recordMode(&tmp, "google-revocations.json"));
    // Leak sweep: no refresh token remains in any file under temp HOME after migration.
    try expectNoTokenInDir(tmp.dir, "fxsentinel-k8-legacy-");
}

test "google migration keeps every entry across crashes at each step and removes plaintext only after verified write" {
    const legacy_a = "1//fxsentinel-k8-crash-a";
    const legacy_b = "1//fxsentinel-k8-crash-b";
    const kc_c = "1//fxsentinel-k8-crash-c";

    // Step 1: Keychain write fails -> plaintext file stays intact, no marker written.
    {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const file_place = testPlace(&tmp, .google);
        try keepAt(testing.allocator, file_place, .{ .refresh_token = legacy_a }, 10, null);
        try keepAt(testing.allocator, file_place, .{ .refresh_token = legacy_b }, 20, null);

        var keychain: MemoryKeychain = .{ .fail_store = true };
        defer keychain.deinit();
        const kc_place: Place = .{ .source = .google, .keychain = keychain.backend(), .parent = tmp.dir };
        try testing.expectError(error.KeychainWriteFailed, keepAt(testing.allocator, kc_place, .{ .refresh_token = kc_c }, 30, null));
        try testing.expectEqual(@as(?u32, 0o600), try recordMode(&tmp, "google-revocations.json"));
        try testing.expectEqual(@as(?u32, null), try recordMode(&tmp, "google-revocations.keychain"));
        try expectKept(file_place, &.{ legacy_a, legacy_b });
    }

    // Step 2: Keychain read-back verification mismatches -> plaintext stays intact, no marker written.
    {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const file_place = testPlace(&tmp, .google);
        try keepAt(testing.allocator, file_place, .{ .refresh_token = legacy_a }, 10, null);

        var keychain: MemoryKeychain = .{ .corrupt_readback = true };
        defer keychain.deinit();
        const kc_place: Place = .{ .source = .google, .keychain = keychain.backend(), .parent = tmp.dir };
        try testing.expectError(error.KeptSignOutsKeychainWriteMismatch, keepAt(testing.allocator, kc_place, .{ .refresh_token = legacy_b }, 20, null));
        try testing.expectEqual(@as(?u32, 0o600), try recordMode(&tmp, "google-revocations.json"));
        try testing.expectEqual(@as(?u32, null), try recordMode(&tmp, "google-revocations.keychain"));
        try expectKept(file_place, &.{legacy_a});
    }

    // Step 3: Kill after verified Keychain write and before marker write -> next run merges
    // idempotently without losing entries or double-counting drops, writes marker, deletes plaintext.
    {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try writeRecord(
            &tmp,
            "google-revocations.json",
            "{\"version\":1,\"entries\":[{\"saved_at_ms\":10,\"refresh_token\":\"" ++ legacy_a ++ "\"},{\"saved_at_ms\":20,\"refresh_token\":\"" ++ legacy_b ++ "\"}],\"dropped\":2}\n",
            0o600,
        );
        var keychain: MemoryKeychain = .{};
        defer keychain.deinit();
        // Simulate state right after verified Keychain store, before marker and before plaintext delete.
        keychain.value = try testing.allocator.dupe(
            u8,
            "{\"version\":1,\"entries\":[{\"saved_at_ms\":10,\"refresh_token\":\"" ++ legacy_a ++ "\"},{\"saved_at_ms\":20,\"refresh_token\":\"" ++ legacy_b ++ "\"},{\"saved_at_ms\":30,\"refresh_token\":\"" ++ kc_c ++ "\"}],\"dropped\":2}\n",
        );
        const kc_place: Place = .{ .source = .google, .keychain = keychain.backend(), .parent = tmp.dir };

        var fake: FakeRevoker = .{ .refuse = &.{legacy_a} };
        defer fake.deinit();
        const outcome = try retryAt(testing.allocator, kc_place, 40, fake.revoker(), null);
        try testing.expect(outcome.failed);
        try testing.expectEqual(@as(u32, 2), outcome.dropped);
        try expectKept(kc_place, &.{ legacy_a, legacy_b, kc_c });
        try testing.expectEqual(@as(?u32, 0o600), try recordMode(&tmp, "google-revocations.keychain"));
        try testing.expectEqual(@as(?u32, null), try recordMode(&tmp, "google-revocations.json"));
        try expectNoTokenInDir(tmp.dir, "fxsentinel-k8-crash-");
    }

    // Step 4: Kill after marker write and before plaintext delete -> next run merges idempotently
    // and deletes plaintext, keeping every entry in oldest-first order.
    {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const file_place = testPlace(&tmp, .google);
        try keepAt(testing.allocator, file_place, .{ .refresh_token = legacy_a }, 10, null);
        try writeRecord(&tmp, "google-revocations.keychain", "1\n", 0o600);

        var keychain: MemoryKeychain = .{};
        defer keychain.deinit();
        keychain.value = try testing.allocator.dupe(
            u8,
            "{\"version\":1,\"entries\":[{\"saved_at_ms\":25,\"refresh_token\":\"" ++ kc_c ++ "\"}]}\n",
        );
        const kc_place: Place = .{ .source = .google, .keychain = keychain.backend(), .parent = tmp.dir };

        var fake: FakeRevoker = .{ .refuse = &.{legacy_a} };
        defer fake.deinit();
        const outcome = try retryAt(testing.allocator, kc_place, 30, fake.revoker(), null);
        try testing.expect(outcome.failed);
        try expectKept(kc_place, &.{ legacy_a, kc_c });
        try testing.expectEqual(@as(?u32, 0o600), try recordMode(&tmp, "google-revocations.keychain"));
        try testing.expectEqual(@as(?u32, null), try recordMode(&tmp, "google-revocations.json"));
        try expectNoTokenInDir(tmp.dir, "fxsentinel-k8-crash-");
    }

    // Step 5: Legacy entries all expired on retry -> clear removes Keychain, marker, and plaintext.
    {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const file_place = testPlace(&tmp, .google);
        try keepAt(testing.allocator, file_place, .{ .refresh_token = legacy_a }, 10, null);

        var keychain: MemoryKeychain = .{};
        defer keychain.deinit();
        const kc_place: Place = .{ .source = .google, .keychain = keychain.backend(), .parent = tmp.dir };

        var fake: FakeRevoker = .{};
        defer fake.deinit();
        const outcome = try retryAt(testing.allocator, kc_place, 10 + max_age_ms + 1, fake.revoker(), null);
        try testing.expectEqual(@as(usize, 0), outcome.revoked);
        try testing.expect(!outcome.failed);
        try testing.expect(keychain.value == null);
        try testing.expectEqual(@as(?u32, null), try recordMode(&tmp, "google-revocations.keychain"));
        try testing.expectEqual(@as(?u32, null), try recordMode(&tmp, "google-revocations.json"));
        try expectNoTokenInDir(tmp.dir, "fxsentinel-k8-crash-");
    }
}

test "google kept sign-out on Keychain writes zero tokens to temp HOME and wipes migrated heap buffers" {
    const testing_allocator = @import("../shared/testing_allocator.zig");
    const sentinel = "1//fxsentinel-k8-leak-sweep-secret";
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var keychain: MemoryKeychain = .{};
    defer keychain.deinit();
    const kc_place: Place = .{ .source = .google, .keychain = keychain.backend(), .parent = tmp.dir };

    // Fresh keep directly to Keychain: zero token bytes anywhere under temp HOME.
    try keepAt(testing.allocator, kc_place, .{ .refresh_token = sentinel }, 100, null);
    try testing.expect(keychain.value != null);
    try testing.expect(std.mem.find(u8, keychain.value.?, sentinel) != null);
    try testing.expectEqual(@as(?u32, 0o600), try recordMode(&tmp, "google-revocations.keychain"));
    try testing.expectEqual(@as(?u32, null), try recordMode(&tmp, "google-revocations.json"));
    try expectNoTokenInDir(tmp.dir, sentinel);

    // Migrating a 1200-byte plaintext token wipes every heap buffer freed along the way.
    var tmp_mig = testing.tmpDir(.{ .iterate = true });
    defer tmp_mig.cleanup();
    var long: [1200]u8 = @splat('g');
    const mark = "GOOGLE_MIGRATE_MARK";
    @memcpy(long[0..mark.len], mark);
    try keepAt(testing.allocator, testPlace(&tmp_mig, .google), .{ .refresh_token = &long }, 10, null);

    var kc_mig: MemoryKeychain = .{};
    defer kc_mig.deinit();
    const mig_place: Place = .{ .source = .google, .keychain = kc_mig.backend(), .parent = tmp_mig.dir };
    var scan: testing_allocator.ReleaseScan = .{ .needle = mark };
    try keepAt(scan.allocator(), mig_place, .{ .refresh_token = "1//second-token" }, 20, null);
    try testing.expectEqual(@as(?u32, null), try recordMode(&tmp_mig, "google-revocations.json"));
    try expectNoTokenInDir(tmp_mig.dir, mark);
    try scan.expectWiped();
}

test "with FX_DISABLE_KEYCHAIN=1 google kept sign-outs stay in google-revocations.json" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("FX_DISABLE_KEYCHAIN", "1");
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    const place = Place.of(.google);
    try testing.expect(place.keychain == null);
    try keepAt(alloc, place, .{ .refresh_token = "1//fxsentinel-k8-file-mode" }, 10, null);
    try testing.expectEqual(@as(?u32, 0o600), try recordMode(&tmp, "google-revocations.json"));
    try testing.expectEqual(@as(?u32, null), try recordMode(&tmp, "google-revocations.keychain"));
    try expectKept(place, &.{"1//fxsentinel-k8-file-mode"});
}

test "a sign-out a live fx is sending is left to it until its lease ends" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const place = testPlace(&tmp, .codex);
    // This test's own process is the live sender.
    try keepAt(testing.allocator, place, .{ .refresh_token = "in-flight" }, 1_000, .{ .pid = processId(), .until_ms = 2_000 });
    var fake: FakeRevoker = .{};
    defer fake.deinit();
    _ = try retryAt(testing.allocator, place, 1_500, fake.revoker(), null);
    try testing.expectEqual(@as(usize, 0), fake.sent.items.len);
    try expectKept(place, &.{"in-flight"});
    _ = try retryAt(testing.allocator, place, 2_001, fake.revoker(), null);
    try testing.expectEqual(@as(usize, 1), fake.sent.items.len);
    try expectKept(place, &.{});
}

test "a sign-out whose sender is gone is sent at once" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const place = testPlace(&tmp, .grok);
    // No process has this ID: its fx was killed while it sent the sign-out.
    const gone: i64 = std.math.maxInt(i32);
    try keepAt(testing.allocator, place, .{ .refresh_token = "orphan" }, 1_000, .{ .pid = gone, .until_ms = 50_000 });
    var fake: FakeRevoker = .{};
    defer fake.deinit();
    const outcome = try retryAt(testing.allocator, place, 1_500, fake.revoker(), null);
    try testing.expectEqual(@as(usize, 1), outcome.revoked);
    try expectKept(place, &.{});
}

test "a sign-out whose sender exited but is not reaped yet is sent at once" {
    if (comptime builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const place = testPlace(&tmp, .codex);
    // The child exits at once, and stays a zombie until it is waited for.
    var child = try std.process.spawn(testing.io, .{
        .argv = &.{ "/bin/sh", "-c", "exit 0" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer _ = child.wait(testing.io) catch {};
    const pid: i64 = child.id.?;
    var waited: usize = 0;
    while (processAlive(testing.allocator, pid) and waited < 200) : (waited += 1) io_mod.sleep(10 * std.time.ns_per_ms);
    try testing.expect(!processAlive(testing.allocator, pid));
    try keepAt(testing.allocator, place, .{ .refresh_token = "zombie" }, 1_000, .{ .pid = pid, .until_ms = 50_000 });
    var fake: FakeRevoker = .{};
    defer fake.deinit();
    const outcome = try retryAt(testing.allocator, place, 1_500, fake.revoker(), null);
    try testing.expectEqual(@as(usize, 1), outcome.revoked);
}

/// Another retry in this fx while `fake` sends its first sign-out. It must
/// find that sign-out leased and send nothing.
fn retryMeanwhile(fake: *FakeRevoker) anyerror!void {
    var meanwhile: FakeRevoker = .{};
    defer meanwhile.deinit();
    const outcome = try retryAt(testing.allocator, fake.place.?, 11, meanwhile.revoker(), null);
    if (meanwhile.sent.items.len != 0 or outcome.revoked != 0) return error.SentTwice;
}

test "a retry leases what it sends, so a retry at the same time skips it" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const place = testPlace(&tmp, .codex);
    try keepAt(testing.allocator, place, .{ .refresh_token = "once" }, 1, null);
    var first: FakeRevoker = .{ .during = retryMeanwhile, .place = place };
    defer first.deinit();
    const outcome = try retryAt(testing.allocator, place, 10, first.revoker(), null);
    // The retry meanwhile sent nothing, or this request would have failed.
    try testing.expectEqual(@as(usize, 1), outcome.revoked);
    try testing.expect(!outcome.failed);
    try testing.expectEqual(@as(usize, 1), first.sent.items.len);
    try expectKept(place, &.{});
}

test "a retry that a refusal ends gives its lease back, so the next retry in this fx sends what stays kept" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const place = testPlace(&tmp, .fx_login);
    try keepAt(testing.allocator, place, .{ .refresh_token = "refused" }, 1, null);
    try keepAt(testing.allocator, place, .{ .refresh_token = "after" }, 2, null);
    var first: FakeRevoker = .{ .refuse = &.{"refused"} };
    defer first.deinit();
    const failed = try retryAt(testing.allocator, place, 10, first.revoker(), null);
    try testing.expect(failed.failed);
    // "after" waited behind the refusal, unsent.
    try testing.expectEqual(@as(usize, 1), first.sent.items.len);
    try expectKept(place, &.{ "refused", "after" });

    // The provider confirms again within the first lease's time, as for
    // the retry `fx login` runs once it signed in.
    var second: FakeRevoker = .{};
    defer second.deinit();
    const confirmed = try retryAt(testing.allocator, place, 11, second.revoker(), null);
    try testing.expectEqual(@as(usize, 2), confirmed.revoked);
    try testing.expect(!confirmed.failed);
    try testing.expectEqual(@as(usize, 2), second.sent.items.len);
    try expectKept(place, &.{});
}

/// Another sender, in this fx, leases the sign-out `fake` sends while its
/// request is out.
fn leaseMeanwhile(fake: *FakeRevoker) anyerror!void {
    try keepAt(testing.allocator, fake.place.?, .{ .refresh_token = "contested" }, 5, .{ .pid = processId(), .until_ms = 99_999 });
}

test "a refused retry leaves alone a lease another sender took meanwhile" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const place = testPlace(&tmp, .grok);
    try keepAt(testing.allocator, place, .{ .refresh_token = "contested" }, 1, null);
    var first: FakeRevoker = .{ .refuse = &.{"contested"}, .during = leaseMeanwhile, .place = place };
    defer first.deinit();
    _ = try retryAt(testing.allocator, place, 10, first.revoker(), null);
    var second: FakeRevoker = .{};
    defer second.deinit();
    _ = try retryAt(testing.allocator, place, 11, second.revoker(), null);
    try testing.expectEqual(@as(usize, 0), second.sent.items.len);
    try expectKept(place, &.{"contested"});
}

test "a failed sender gives back its own lease on the sign-out it sent, and no other lease" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const place = testPlace(&tmp, .codex);
    const mine: Lease = .{ .pid = processId(), .until_ms = 50_000 };
    const another: Lease = .{ .pid = processId(), .until_ms = 50_001 };
    try keepAt(testing.allocator, place, .{ .refresh_token = "sent" }, 1, mine);
    // The same lease on a sign-out this sender did not send stays, and so
    // does another sender's on one it did not send.
    try keepAt(testing.allocator, place, .{ .refresh_token = "also-mine" }, 2, mine);
    try keepAt(testing.allocator, place, .{ .refresh_token = "contested" }, 3, another);
    releaseIn(testing.allocator, place, "sent", mine);
    releaseIn(testing.allocator, place, "contested", mine);

    var fake: FakeRevoker = .{};
    defer fake.deinit();
    const outcome = try retryAt(testing.allocator, place, 10, fake.revoker(), null);
    try testing.expectEqual(@as(usize, 1), outcome.revoked);
    try testing.expectEqual(@as(usize, 1), fake.sent.items.len);
    try testing.expectEqualStrings("sent", fake.sent.items[0]);
    try expectKept(place, &.{ "also-mine", "contested" });
}

test "keep returns the lease it takes, which release gives back" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const place = testPlace(&tmp, .grok);
    const lease = keepIn(testing.allocator, place, .{ .refresh_token = "logout" }).?;
    try testing.expectEqual(processId(), lease.pid);
    // Leased to this live fx: a retry now leaves it.
    var before: FakeRevoker = .{};
    defer before.deinit();
    _ = retryIn(testing.allocator, place, before.revoker(), null);
    try testing.expectEqual(@as(usize, 0), before.sent.items.len);

    releaseIn(testing.allocator, place, "logout", lease);
    var after: FakeRevoker = .{};
    defer after.deinit();
    const outcome = retryIn(testing.allocator, place, after.revoker(), null);
    try testing.expectEqual(@as(usize, 1), outcome.revoked);
    try expectKept(place, &.{});
}

test "a retry with nothing kept sends nothing and creates no file" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for (std.enums.values(Source)) |source| {
        var fake: FakeRevoker = .{};
        defer fake.deinit();
        const outcome = try retryAt(testing.allocator, testPlace(&tmp, source), 1, fake.revoker(), null);
        try testing.expectEqual(@as(usize, 0), outcome.revoked);
        try testing.expectEqual(@as(usize, 0), fake.sent.items.len);
    }
    // There was no profile folder, and the retries made none.
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io_mod.getIo(), profile_paths.rootName(), .{}));
}

fn keepAnother(fake: *FakeRevoker) anyerror!void {
    try keepAt(testing.allocator, fake.place.?, .{ .refresh_token = "added-meanwhile" }, 5, null);
}

test "a sign-out another fx keeps during a retry survives the retry's removal" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const place = testPlace(&tmp, .codex);
    try keepAt(testing.allocator, place, .{ .refresh_token = "first" }, 1, null);
    // While the retry waits for the provider, another fx's logout keeps a
    // new sign-out. The retry then forgets only the one it revoked.
    var fake: FakeRevoker = .{ .during = keepAnother, .place = place };
    defer fake.deinit();
    const outcome = try retryAt(testing.allocator, place, 6, fake.revoker(), null);
    try testing.expectEqual(@as(usize, 1), outcome.revoked);
    try expectKept(place, &.{"added-meanwhile"});
}

/// An in-memory Keychain item for the fx login's record.
const MemoryKeychain = struct {
    value: ?[]u8 = null,
    loads: usize = 0,
    fail_store: bool = false,
    corrupt_readback: bool = false,

    fn backend(self: *MemoryKeychain) KeychainBackend {
        return .{ .context = self, .load_fn = load, .store_fn = store, .delete_fn = delete };
    }

    fn deinit(self: *MemoryKeychain) void {
        if (self.value) |value| testing.allocator.free(value);
    }

    fn load(context: ?*anyopaque, alloc: Allocator) anyerror!?[]u8 {
        const self: *MemoryKeychain = @ptrCast(@alignCast(context.?));
        self.loads += 1;
        const value = self.value orelse return null;
        if (self.corrupt_readback and value.len > 1) return try alloc.dupe(u8, value[0 .. value.len - 1]);
        return try alloc.dupe(u8, value);
    }

    fn store(context: ?*anyopaque, value: []const u8) anyerror!void {
        const self: *MemoryKeychain = @ptrCast(@alignCast(context.?));
        if (self.fail_store) return error.KeychainWriteFailed;
        if (self.value) |old| testing.allocator.free(old);
        self.value = try testing.allocator.dupe(u8, value);
    }

    fn delete(context: ?*anyopaque, alloc: Allocator) anyerror!void {
        _ = alloc;
        const self: *MemoryKeychain = @ptrCast(@alignCast(context.?));
        if (self.value) |old| testing.allocator.free(old);
        self.value = null;
    }
};

test "the fx login's Keychain record has a token-free marker, and a start with none reads no item" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var keychain: MemoryKeychain = .{};
    defer keychain.deinit();
    const place: Place = .{ .source = .fx_login, .keychain = keychain.backend(), .parent = tmp.dir };

    var fake: FakeRevoker = .{};
    defer fake.deinit();
    _ = try retryAt(testing.allocator, place, 1, fake.revoker(), null);
    try testing.expectEqual(@as(usize, 0), keychain.loads);

    try keepAt(testing.allocator, place, .{ .refresh_token = "refresh", .access_token = "access", .issuer = "https://vercel.com", .client_id = "cl" }, 1, null);
    try testing.expect(keychain.value != null);
    try testing.expectEqual(@as(?u32, 0o600), try recordMode(&tmp, keychain_marker));
    try testing.expectEqual(@as(?u32, null), try recordMode(&tmp, "auth-revocations.json"));

    const outcome = try retryAt(testing.allocator, place, 2, fake.revoker(), null);
    try testing.expectEqual(@as(usize, 1), outcome.revoked);
    try testing.expect(keychain.value == null);
    try testing.expectEqual(@as(?u32, null), try recordMode(&tmp, keychain_marker));
}

test "a Keychain that refuses the write keeps nothing and leaves no marker" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var keychain: MemoryKeychain = .{ .fail_store = true };
    defer keychain.deinit();
    const place: Place = .{ .source = .fx_login, .keychain = keychain.backend(), .parent = tmp.dir };
    try testing.expectError(error.KeychainWriteFailed, keepAt(testing.allocator, place, .{ .refresh_token = "r" }, 1, null));
    try testing.expectEqual(@as(?u32, null), try recordMode(&tmp, keychain_marker));
}

const FakeOrderedKeychain = struct {
    value: ?[]u8 = null,
    loads: usize = 0,
    store_calls: usize = 0,
    fail_store: bool = false,
    tmp: ?*testing.TmpDir = null,
    marker_name: []const u8 = keychain_marker,
    marker_mode_on_store: ?u32 = null,
    store_saw_marker_check: bool = false,

    fn backend(self: *FakeOrderedKeychain) KeychainBackend {
        return .{ .context = self, .load_fn = load, .store_fn = store, .delete_fn = delete };
    }

    fn deinit(self: *FakeOrderedKeychain) void {
        if (self.value) |value| testing.allocator.free(value);
    }

    fn load(context: ?*anyopaque, alloc: Allocator) anyerror!?[]u8 {
        const self: *FakeOrderedKeychain = @ptrCast(@alignCast(context.?));
        self.loads += 1;
        const value = self.value orelse return null;
        return try alloc.dupe(u8, value);
    }

    fn store(context: ?*anyopaque, value: []const u8) anyerror!void {
        const self: *FakeOrderedKeychain = @ptrCast(@alignCast(context.?));
        self.store_calls += 1;
        if (self.tmp) |tmp| {
            self.marker_mode_on_store = recordMode(tmp, self.marker_name) catch null;
            self.store_saw_marker_check = true;
        }
        if (self.fail_store) return error.KeychainWriteFailed;
        if (self.value) |old| testing.allocator.free(old);
        self.value = try testing.allocator.dupe(u8, value);
    }

    fn delete(context: ?*anyopaque, alloc: Allocator) anyerror!void {
        _ = alloc;
        const self: *FakeOrderedKeychain = @ptrCast(@alignCast(context.?));
        if (self.value) |old| testing.allocator.free(old);
        self.value = null;
    }
};

test "pending revocation writes Keychain marker durably before storing Keychain item" {
    for ([_]Source{ .fx_login, .google, .mcp }) |source| {
        const marker = source.files().keychain_marker;
        // Fresh write directly to Keychain.
        {
            var tmp = testing.tmpDir(.{ .iterate = true });
            defer tmp.cleanup();
            var kc: FakeOrderedKeychain = .{ .tmp = &tmp, .marker_name = marker };
            defer kc.deinit();
            const place: Place = .{ .source = source, .keychain = kc.backend(), .parent = tmp.dir };
            try keepAt(testing.allocator, place, .{ .refresh_token = "tok-order-1" }, 100, null);
            try testing.expectEqual(@as(usize, 1), kc.store_calls);
            try testing.expect(kc.store_saw_marker_check);
            try testing.expectEqual(@as(?u32, 0o600), kc.marker_mode_on_store);
            try testing.expectEqual(@as(?u32, 0o600), try recordMode(&tmp, marker));

            // Subsequent update keeps marker present before store_fn executes.
            kc.marker_mode_on_store = null;
            kc.store_saw_marker_check = false;
            try keepAt(testing.allocator, place, .{ .refresh_token = "tok-order-2" }, 110, null);
            try testing.expectEqual(@as(usize, 2), kc.store_calls);
            try testing.expect(kc.store_saw_marker_check);
            try testing.expectEqual(@as(?u32, 0o600), kc.marker_mode_on_store);
        }
        // Migration from plaintext file also writes marker before store_fn.
        {
            var tmp = testing.tmpDir(.{ .iterate = true });
            defer tmp.cleanup();
            try keepAt(testing.allocator, testPlace(&tmp, source), .{ .refresh_token = "tok-legacy" }, 50, null);
            var kc: FakeOrderedKeychain = .{ .tmp = &tmp, .marker_name = marker };
            defer kc.deinit();
            const place: Place = .{ .source = source, .keychain = kc.backend(), .parent = tmp.dir };
            try keepAt(testing.allocator, place, .{ .refresh_token = "tok-next" }, 60, null);
            try testing.expectEqual(@as(?u32, 0o600), kc.marker_mode_on_store);
            try testing.expectEqual(@as(?u32, 0o600), try recordMode(&tmp, marker));
            try testing.expectEqual(@as(?u32, null), try recordMode(&tmp, source.files().record));
        }
    }
}

test "pending revocation removes stale Keychain marker when item is absent" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var kc: FakeOrderedKeychain = .{};
    defer kc.deinit();
    const place: Place = .{ .source = .fx_login, .keychain = kc.backend(), .parent = tmp.dir };
    try writeRecord(&tmp, keychain_marker, "1\n", 0o600);

    var fake: FakeRevoker = .{};
    defer fake.deinit();
    const first = try retryAt(testing.allocator, place, 10, fake.revoker(), null);
    try testing.expectEqual(@as(usize, 0), first.revoked);
    try testing.expect(!first.failed);
    try testing.expectEqual(@as(u32, 0), first.dropped);
    try testing.expectEqual(@as(usize, 1), kc.loads);
    try testing.expectEqual(@as(?u32, null), try recordMode(&tmp, keychain_marker));

    const second = try retryAt(testing.allocator, place, 20, fake.revoker(), null);
    try testing.expectEqual(@as(usize, 0), second.revoked);
    try testing.expect(!second.failed);
    try testing.expectEqual(@as(usize, 1), kc.loads);
}

test "pending revocation preserves existing Keychain marker when updating fails" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var kc: FakeOrderedKeychain = .{};
    defer kc.deinit();
    const place: Place = .{ .source = .fx_login, .keychain = kc.backend(), .parent = tmp.dir };

    try keepAt(testing.allocator, place, .{ .refresh_token = "first" }, 1, null);
    try testing.expectEqual(@as(?u32, 0o600), try recordMode(&tmp, keychain_marker));

    kc.fail_store = true;
    try testing.expectError(error.KeychainWriteFailed, keepAt(testing.allocator, place, .{ .refresh_token = "second" }, 2, null));
    try testing.expectEqual(@as(?u32, 0o600), try recordMode(&tmp, keychain_marker));

    kc.fail_store = false;
    var fake: FakeRevoker = .{};
    defer fake.deinit();
    const outcome = try retryAt(testing.allocator, place, 3, fake.revoker(), null);
    try testing.expectEqual(@as(usize, 1), outcome.revoked);
    try testing.expectEqual(@as(usize, 1), fake.sent.items.len);
    try testing.expectEqualStrings("first", fake.sent.items[0]);
    try testing.expectEqual(@as(?u32, null), try recordMode(&tmp, keychain_marker));
    try testing.expect(kc.value == null);

    // A stale marker with an empty Keychain is cleared even if the subsequent store fails.
    try writeRecord(&tmp, keychain_marker, "1\n", 0o600);
    kc.fail_store = true;
    try testing.expectError(error.KeychainWriteFailed, keepAt(testing.allocator, place, .{ .refresh_token = "third" }, 4, null));
    try testing.expectEqual(@as(?u32, null), try recordMode(&tmp, keychain_marker));
}

test "pending revocation caps persisted lease lifetime against future timestamps" {
    const cap_ms: i64 = 5 * std.time.ms_per_min;
    const now: i64 = 1_000_000;
    const pid = processId();

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const place = testPlace(&tmp, .fx_login);

    try keepAt(testing.allocator, place, .{ .refresh_token = "within-budget" }, now, .{ .pid = pid, .until_ms = now + sendBudgetMs(.fx_login) });
    try keepAt(testing.allocator, place, .{ .refresh_token = "at-cap" }, now, .{ .pid = pid, .until_ms = now + cap_ms });
    try keepAt(testing.allocator, place, .{ .refresh_token = "past-cap" }, now, .{ .pid = pid, .until_ms = now + cap_ms + 1 });
    try keepAt(testing.allocator, place, .{ .refresh_token = "hour-ahead" }, now, .{ .pid = pid, .until_ms = now + 60 * 60 * 1000 });
    try keepAt(testing.allocator, place, .{ .refresh_token = "max-int" }, now, .{ .pid = pid, .until_ms = std.math.maxInt(i64) });

    var fake: FakeRevoker = .{};
    defer fake.deinit();
    const outcome = try retryAt(testing.allocator, place, now, fake.revoker(), null);
    try testing.expectEqual(@as(usize, 3), outcome.revoked);
    try expectKept(place, &.{ "within-budget", "at-cap" });

    // A future-pinned dropped-count hold is also reclaimed immediately.
    try saveDropped(place, 2, .{ .count = 2, .lease = .{ .pid = pid, .until_ms = std.math.maxInt(i64) } });
    const dropped = try retryAt(testing.allocator, place, now, fake.revoker(), null);
    try testing.expectEqual(@as(u32, 2), dropped.dropped);
    endDroppedIn(testing.allocator, place, dropped, .told);

    // Overflow guard at maxInt(i64).
    const edge: Lease = .{ .pid = pid, .until_ms = std.math.maxInt(i64) };
    try testing.expect(!edge.live(testing.allocator, std.math.maxInt(i64)));
}

test "pending revocation Keychain marker and lease invariants hold over randomized operations" {
    const seed: u64 = 0x7065_6e64_2026;
    const cap_ms: i64 = 5 * std.time.ms_per_min;
    const pid = processId();
    const all_tokens = [_][]const u8{ "ka", "kb", "kc", "kd", "ke", "kf", "kg", "kh" };
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();

    for (0..40) |trial| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var kc: FakeOrderedKeychain = .{ .tmp = &tmp, .marker_name = keychain_marker };
        defer kc.deinit();
        const place: Place = .{ .source = .fx_login, .keychain = kc.backend(), .parent = tmp.dir };
        var model: std.ArrayList(struct { token: u8, saved: i64, lease_until: ?i64 }) = .empty;
        defer model.deinit(testing.allocator);
        var now: i64 = 100 * day_ms;

        for (0..30) |step| {
            now += random.intRangeAtMost(i64, 1, 20_000);
            const tok_idx = random.intRangeAtMost(u8, 0, all_tokens.len - 1);
            const tok = all_tokens[tok_idx];
            const op = random.intRangeAtMost(u8, 0, 5);
            kc.fail_store = false;
            switch (op) {
                0, 1 => {
                    const fail = op == 1;
                    const lease_kind = random.intRangeAtMost(u8, 0, 4);
                    const lease: ?Lease = switch (lease_kind) {
                        0 => null,
                        1 => .{ .pid = pid, .until_ms = now + 10_000 },
                        2 => .{ .pid = pid, .until_ms = now - 1 },
                        3 => .{ .pid = pid, .until_ms = now + 60 * 60 * 1000 },
                        else => .{ .pid = pid, .until_ms = std.math.maxInt(i64) },
                    };
                    kc.fail_store = fail;
                    const res = keepAt(testing.allocator, place, .{ .refresh_token = tok }, now, lease);
                    if (fail) {
                        try testing.expectError(error.KeychainWriteFailed, res);
                    } else {
                        try res;
                        var found: ?usize = null;
                        for (model.items, 0..) |item, i| if (item.token == tok_idx) {
                            found = i;
                            break;
                        };
                        if (found) |i| {
                            if (lease) |l| model.items[i].lease_until = l.until_ms;
                        } else {
                            try model.append(testing.allocator, .{
                                .token = tok_idx,
                                .saved = now,
                                .lease_until = if (lease) |l| l.until_ms else null,
                            });
                        }
                    }
                },
                2 => {
                    // Simulate crash after writing marker and before storing Keychain item.
                    try writeRecord(&tmp, keychain_marker, "1\n", 0o600);
                },
                3 => {
                    const refuse_all = random.boolean();
                    var fake: FakeRevoker = .{ .refuse = if (refuse_all) &all_tokens else &.{} };
                    defer fake.deinit();
                    const outcome = try retryAt(testing.allocator, place, now, fake.revoker(), null);
                    var expected_revoked: usize = 0;
                    var i: usize = 0;
                    while (i < model.items.len) {
                        const live = if (model.items[i].lease_until) |u| u > now and u <= now +| cap_ms else false;
                        if (!live) {
                            if (refuse_all) {
                                model.items[i].lease_until = null;
                                i += 1;
                            } else {
                                _ = model.orderedRemove(i);
                                expected_revoked += 1;
                            }
                        } else i += 1;
                    }
                    if (!refuse_all and outcome.revoked != expected_revoked) {
                        std.debug.print("fuzz seed=0x{x} trial={d} step={d} revoked={d} want={d}\n", .{ seed, trial, step, outcome.revoked, expected_revoked });
                        return error.TestUnexpectedResult;
                    }
                    if (model.items.len == 0) {
                        if (try recordMode(&tmp, keychain_marker) != null) {
                            std.debug.print("fuzz seed=0x{x} trial={d} step={d} stale marker left after retry\n", .{ seed, trial, step });
                            return error.TestUnexpectedResult;
                        }
                        const loads_before = kc.loads;
                        _ = try retryAt(testing.allocator, place, now, fake.revoker(), null);
                        try testing.expectEqual(loads_before, kc.loads);
                    }
                },
                4 => {
                    try forgetAt(testing.allocator, place, tok);
                    for (model.items, 0..) |item, i| if (item.token == tok_idx) {
                        _ = model.orderedRemove(i);
                        break;
                    };
                },
                else => {
                    for (model.items) |item| try forgetAt(testing.allocator, place, all_tokens[item.token]);
                    model.clearRetainingCapacity();
                },
            }
            const has_item = kc.value != null;
            if (has_item != (model.items.len > 0)) {
                std.debug.print("fuzz seed=0x{x} trial={d} step={d} op={d} has_item={} model_len={d}\n", .{ seed, trial, step, op, has_item, model.items.len });
                return error.TestUnexpectedResult;
            }
            if (has_item) {
                if (try recordMode(&tmp, keychain_marker) != @as(?u32, 0o600)) {
                    std.debug.print("fuzz seed=0x{x} trial={d} step={d} op={d} orphaned Keychain item\n", .{ seed, trial, step, op });
                    return error.TestUnexpectedResult;
                }
                if (kc.store_saw_marker_check and kc.marker_mode_on_store != @as(?u32, 0o600)) {
                    std.debug.print("fuzz seed=0x{x} trial={d} step={d} op={d} stored without marker\n", .{ seed, trial, step, op });
                    return error.TestUnexpectedResult;
                }
            }
        }
    }
}

test "a record that cannot be written keeps nothing and leaves what is there" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var fx_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(tmp.dir, profile_paths.rootName());
    defer fx_dir.close();
    // A folder where the record belongs can be neither read nor replaced.
    try fx_dir.dir.createDir(io_mod.getIo(), "chatgpt-revocations.json", .default_dir);
    if (keepAt(testing.allocator, testPlace(&tmp, .codex), .{ .refresh_token = "r" }, 1, null)) |_| return error.TestExpectedError else |_| {}
    const stat = try fx_dir.dir.statFile(io_mod.getIo(), "chatgpt-revocations.json", .{ .follow_symlinks = false });
    try testing.expectEqual(std.Io.File.Kind.directory, stat.kind);
}

test "kept sign-outs match a plain list model over random keep, forget, and expire steps" {
    var prng: std.Random.DefaultPrng = .init(0x5157_2026);
    const random = prng.random();
    for (0..40) |_| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const place = testPlace(&tmp, .grok);
        // The model: refresh token and saved time, oldest first.
        var model: std.ArrayList(struct { token: u8, saved: i64 }) = .empty;
        defer model.deinit(testing.allocator);
        var now: i64 = 1000 * day_ms;
        for (0..30) |_| {
            now += random.intRangeAtMost(i64, 0, 12 * day_ms);
            const token = random.intRangeAtMost(u8, 0, 11);
            const text = [_]u8{ 'k', 'a' + token };
            switch (random.intRangeAtMost(u8, 0, 2)) {
                0 => {
                    try keepAt(testing.allocator, place, .{ .refresh_token = &text }, now, null);
                    var index: usize = 0;
                    while (index < model.items.len) {
                        if (now - model.items[index].saved > max_age_ms) _ = model.orderedRemove(index) else index += 1;
                    }
                    var known = false;
                    for (model.items) |item| known = known or item.token == token;
                    if (!known) try model.append(testing.allocator, .{ .token = token, .saved = now });
                    while (model.items.len > max_entries) _ = model.orderedRemove(0);
                },
                1 => {
                    try forgetAt(testing.allocator, place, &text);
                    for (model.items, 0..) |item, index| {
                        if (item.token == token) {
                            _ = model.orderedRemove(index);
                            break;
                        }
                    }
                },
                else => {
                    // A retry the provider refuses at once only expires.
                    var fake: FakeRevoker = .{ .refuse = &.{ "ka", "kb", "kc", "kd", "ke", "kf", "kg", "kh", "ki", "kj", "kk", "kl" } };
                    defer fake.deinit();
                    _ = try retryAt(testing.allocator, place, now, fake.revoker(), null);
                    var index: usize = 0;
                    while (index < model.items.len) {
                        if (now - model.items[index].saved > max_age_ms) _ = model.orderedRemove(index) else index += 1;
                    }
                },
            }
            const kept = try keptTokens(testing.allocator, place);
            defer freeTokens(testing.allocator, kept);
            try testing.expectEqual(model.items.len, kept.len);
            for (model.items, kept) |want, got| {
                const want_text = [_]u8{ 'k', 'a' + want.token };
                try testing.expectEqualSlices(u8, &want_text, got);
            }
        }
    }
}

test "many keep and retry rounds on one record end with nothing kept" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const place = testPlace(&tmp, .codex);
    var name: [16]u8 = undefined;
    for (0..300) |round| {
        const token = try std.mem.print(&name, "round-{d}", .{round});
        try keepAt(testing.allocator, place, .{ .refresh_token = token }, @intCast(round), null);
        if (round % 3 == 2) {
            var fake: FakeRevoker = .{};
            defer fake.deinit();
            const outcome = try retryAt(testing.allocator, place, @intCast(round), fake.revoker(), null);
            try testing.expectEqual(@as(usize, 3), outcome.revoked);
        }
    }
    try expectKept(place, &.{});
}

test "the retry notice runs once and only when something is kept" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const place = testPlace(&tmp, .codex);
    const Counter = struct {
        var runs: usize = 0;
        fn run(_: *const anyopaque) void {
            runs += 1;
        }
    };
    const notice: oauth.BeforeRevocation = .{ .context = &Counter.runs, .run = Counter.run };
    var fake: FakeRevoker = .{};
    defer fake.deinit();
    _ = try retryAt(testing.allocator, place, 1, fake.revoker(), notice);
    try testing.expectEqual(@as(usize, 0), Counter.runs);
    try keepAt(testing.allocator, place, .{ .refresh_token = "a" }, 1, null);
    try keepAt(testing.allocator, place, .{ .refresh_token = "b" }, 1, null);
    _ = try retryAt(testing.allocator, place, 1, fake.revoker(), notice);
    try testing.expectEqual(@as(usize, 1), Counter.runs);
}

test "keeping and forgetting a sign-out gives back no block that still holds its tokens" {
    const testing_allocator = @import("../shared/testing_allocator.zig");
    // A short token, and one long enough to outgrow a buffer that grows.
    var long: [1200]u8 = @splat('x');
    @memcpy(long[0.."SECRET_MARK".len], "SECRET_MARK");
    for ([_][]const u8{ "SECRET_MARK", &long }) |token| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        const alloc = scan.allocator();
        const place = testPlace(&tmp, .fx_login);
        // Keeping writes the record; forgetting reads and parses it back.
        try keepAt(alloc, place, .{ .refresh_token = token, .access_token = token, .issuer = "https://vercel.com", .client_id = "cl_test" }, 1, null);
        try forgetAt(alloc, place, token);
        try expectKept(place, &.{});
        try scan.expectWiped();
    }
}

/// The most bytes of an input that `fuzzRecord` reads. A saved input past it
/// reads as empty.
const kept_sign_outs_buffer_bytes = 4096;

fn fuzzRecord(_: void, smith: *testing.Smith) !void {
    var buffer: [kept_sign_outs_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    const alloc = testing.allocator;
    var list = parse(alloc, buffer[0..len]) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.InvalidKeptSignOuts => return,
    };
    defer list.deinit(alloc);
    try testing.expect(list.entries.items.len <= max_entries);

    // What parses writes back the same.
    const text = try stringify(alloc, list);
    defer secret.zeroAndFree(alloc, text);
    var again = try parse(alloc, text);
    defer again.deinit(alloc);
    try testing.expectEqual(list.entries.items.len, again.entries.items.len);
    try testing.expectEqual(list.dropped, again.dropped);
    try testing.expectEqual(list.telling, again.telling);
    if (list.telling) |held| try testing.expect(held.count != 0 and held.count <= list.dropped);
    for (list.entries.items, again.entries.items) |want, got| {
        try testing.expectEqual(want.saved_at_ms, got.saved_at_ms);
        inline for (field_names) |name| try testing.expectEqualStrings(@field(want, name), @field(got, name));
    }

    // Any saved time expires without overflow, at any clock reading.
    for ([_]i64{ std.math.minInt(i64), 0, std.math.maxInt(i64) }) |now| {
        _ = again.expire(alloc, .codex, now);
    }
}

test "a kept sign-out record parses or is refused on fuzzed bytes, and what parses writes back the same" {
    try testing.fuzz({}, fuzzRecord, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "{\"version\":1,\"entries\":[]}",
            "{\"version\":1,\"entries\":[{\"saved_at_ms\":1,\"refresh_token\":\"r\"}]}",
            "{\"version\":1,\"entries\":[{\"saved_at_ms\":-9223372036854775808,\"refresh_token\":\"r\",\"access_token\":\"a\",\"issuer\":\"https://vercel.com\",\"client_id\":\"c\"}]}",
            "{\"version\":1,\"entries\":[{\"saved_at_ms\":1,\"refresh_token\":\"r\"},{\"saved_at_ms\":2,\"refresh_token\":\"r\"}]}",
            "{\"version\":1,\"entries\":[{\"saved_at_ms\":1,\"refresh_token\":\"r\",\"client_id\":\"c\",\"token_type_hint\":\"refresh_token\",\"revocation_endpoint\":\"https://as/revoke\",\"client_secret\":\"s\",\"client_auth\":\"client_secret_basic\",\"server_url\":\"https://mcp\"}]}",
            "{\"version\":1,\"entries\":[{\"saved_at_ms\":1,\"refresh_token\":\"r\",\"client_secret\":7}]}",
            "{\"version\":1,\"entries\":[{\"saved_at_ms\":1.5,\"refresh_token\":\"r\"}]}",
            "{\"version\":1,\"entries\":[],\"dropped\":3}",
            "{\"version\":1,\"entries\":[],\"dropped\":3,\"telling\":2,\"teller_pid\":7,\"telling_until_ms\":9}",
            "{\"version\":1,\"entries\":[],\"dropped\":1,\"telling\":4294967295,\"teller_pid\":-1,\"telling_until_ms\":-9223372036854775808}",
            "{\"version\":1,\"entries\":[{\"saved_at_ms\":1,\"refresh_token\":\"\\u0000\\ud800\"}]}",
            "[1,2,3]",
        }) ++ @import("fuzz_corpus").kept_sign_outs.*),
    });
}

test "every saved input of the kept_sign_outs fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").kept_sign_outs, kept_sign_outs_buffer_bytes);
}
