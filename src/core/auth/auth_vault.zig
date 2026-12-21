//! In-memory, reference-counted credential vault with single-owner refresh
//! coordination and listener notifications (`J-19`).
//!
//! Lock hierarchy:
//! `AuthVault.mutex` is a leaf lock. Never hold it across I/O, never hold it
//! while calling any `VaultListener` callback (`ListenerFn`), and never hold it
//! while acquiring `worker_mutex`, `subagent_authority_mutex`, or any `flock`
//! (`cred_lock -> logins.lock`). Snapshot release on eviction, overwrite, or
//! invalidation also happens strictly outside `AuthVault.mutex`.

const std = @import("std");
const builtin = @import("builtin");
const credential_authority = @import("credential_authority.zig");
const io_mod = @import("../shared/io.zig");
const oauth_session = @import("oauth_session.zig");
const secret = @import("secret.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

const max_listeners: usize = 32;
pub const max_slots: usize = 128;

const max_refresh_wait_ms: i64 = 60_000;
const refresh_poll_ms: i64 = 5;
const source_count: usize = std.enums.values(types.CredentialSource).len;

const RouteKey = struct {
    source: types.CredentialSource,
    account_id: [128]u8 = undefined,
    account_len: usize = 0,
    team_id: [128]u8 = undefined,
    team_len: usize = 0,

    pub fn from(identity: credential_authority.CredentialIdentity) error{NameTooLong}!RouteKey {
        return fromParts(identity.source, identity.account_id, identity.team_id);
    }

    pub fn fromParts(
        source: types.CredentialSource,
        account_id: ?[]const u8,
        team_id: ?[]const u8,
    ) error{NameTooLong}!RouteKey {
        var key: RouteKey = .{ .source = source };
        if (account_id) |value| {
            if (value.len > key.account_id.len) return error.NameTooLong;
            @memcpy(key.account_id[0..value.len], value);
            key.account_len = value.len;
        }
        if (team_id) |value| {
            if (value.len > key.team_id.len) return error.NameTooLong;
            @memcpy(key.team_id[0..value.len], value);
            key.team_len = value.len;
        }
        return key;
    }

    pub fn eql(self: RouteKey, other: RouteKey) bool {
        return self.source == other.source and
            std.mem.eql(u8, self.account_id[0..self.account_len], other.account_id[0..other.account_len]) and
            std.mem.eql(u8, self.team_id[0..self.team_len], other.team_id[0..other.team_len]);
    }

    pub fn accountSlice(self: *const RouteKey) ?[]const u8 {
        return if (self.account_len > 0) self.account_id[0..self.account_len] else null;
    }

    pub fn teamSlice(self: *const RouteKey) ?[]const u8 {
        return if (self.team_len > 0) self.team_id[0..self.team_len] else null;
    }
};

const TokenSnapshot = struct {
    refcount: std.atomic.Value(u32),
    alloc: Allocator,
    source: types.CredentialSource,
    token: []u8,
    account_id: ?[]u8,
    grant_id: ?[]u8,
    team_id: ?[]u8,
    team_slug: ?[]u8,
    refresh_after_ms: ?i64,
    epoch: u64,

    pub fn identity(self: *const TokenSnapshot) credential_authority.CredentialIdentity {
        return .{
            .source = self.source,
            .account_id = self.account_id,
            .grant_id = self.grant_id,
            .team_id = self.team_id,
        };
    }

    pub fn gatewayTeam(self: *const TokenSnapshot) ?[]const u8 {
        return self.team_id orelse self.team_slug;
    }

    pub fn retain(self: *TokenSnapshot) void {
        const prev = self.refcount.fetchAdd(1, .monotonic);
        std.debug.assert(prev > 0);
    }

    pub fn release(self: *TokenSnapshot) void {
        const prev = self.refcount.fetchSub(1, .acq_rel);
        std.debug.assert(prev > 0);
        if (prev != 1) return;
        const alloc = self.alloc;
        secret.zeroAndFree(alloc, self.token);
        if (self.account_id) |value| alloc.free(value);
        if (self.grant_id) |value| alloc.free(value);
        if (self.team_id) |value| alloc.free(value);
        if (self.team_slug) |value| alloc.free(value);
        alloc.destroy(self);
    }
};

fn createSnapshot(
    alloc: Allocator,
    source: types.CredentialSource,
    token: []const u8,
    account_id: ?[]const u8,
    grant_id: ?[]const u8,
    team_id: ?[]const u8,
    team_slug: ?[]const u8,
    refresh_after_ms: ?i64,
) Allocator.Error!*TokenSnapshot {
    const snapshot = try alloc.create(TokenSnapshot);
    errdefer alloc.destroy(snapshot);
    const token_copy = try alloc.dupe(u8, token);
    errdefer secret.zeroAndFree(alloc, token_copy);
    const account_copy = if (account_id) |value| try alloc.dupe(u8, value) else null;
    errdefer if (account_copy) |value| alloc.free(value);
    const grant_copy = if (grant_id) |value| try alloc.dupe(u8, value) else null;
    errdefer if (grant_copy) |value| alloc.free(value);
    const team_id_copy = if (team_id) |value| try alloc.dupe(u8, value) else null;
    errdefer if (team_id_copy) |value| alloc.free(value);
    const team_slug_copy = if (team_slug) |value| try alloc.dupe(u8, value) else null;
    errdefer if (team_slug_copy) |value| alloc.free(value);
    snapshot.* = .{
        .refcount = .init(1),
        .alloc = alloc,
        .source = source,
        .token = token_copy,
        .account_id = account_copy,
        .grant_id = grant_copy,
        .team_id = team_id_copy,
        .team_slug = team_slug_copy,
        .refresh_after_ms = refresh_after_ms,
        .epoch = 0,
    };
    return snapshot;
}

const VaultLease = struct {
    vault: *AuthVault,
    snapshot: *TokenSnapshot,
    source: types.CredentialSource,
    released: bool = false,

    pub fn deinit(self: *VaultLease) void {
        if (self.released) return;
        self.released = true;
        const prev = self.vault.active_leases[@as(usize, @backingInt(self.source))].fetchSub(1, .acq_rel);
        std.debug.assert(prev > 0);
        self.snapshot.release();
    }

    pub fn token(self: VaultLease) []const u8 {
        return self.snapshot.token;
    }

    pub fn identity(self: VaultLease) credential_authority.CredentialIdentity {
        return self.snapshot.identity();
    }

    pub fn gatewayTeam(self: VaultLease) ?[]const u8 {
        return self.snapshot.gatewayTeam();
    }
};

pub const Event = enum { invalidated, signed_out, switched, refreshed };

const ListenerId = struct {
    index: usize,
    generation: u64,
};

const ListenerFn = *const fn (ctx: ?*anyopaque, event: Event, source: ?types.CredentialSource, epoch: u64) void;

pub const Listener = struct {
    ctx: ?*anyopaque = null,
    callback: ListenerFn,
};

const RefreshClaim = enum { acquired, wait_yield, cancelled, completed };

fn noopListener(_: ?*anyopaque, _: Event, _: ?types.CredentialSource, _: u64) void {}

const ListenerSlot = struct {
    active: bool = false,
    generation: u64 = 0,
    listener: Listener = .{ .callback = noopListener },
};

const Slot = struct {
    key: RouteKey,
    snapshot: ?*TokenSnapshot = null,
    refreshing: bool = false,
    last_used_seq: u64 = 0,
};

pub const AuthVault = struct {
    mutex: std.Io.Mutex = .init,
    slots: std.ArrayList(Slot) = .empty,
    listeners: [max_listeners]ListenerSlot = @splat(.{}),
    next_generation: u64 = 1,
    active_leases: [source_count]std.atomic.Value(u32) = @splat(.init(0)),
    // Protected by `mutex` rather than an atomic u64 so `AuthVault` stays
    // portable to 32-bit wasm without 64-bit atomics.
    epoch: u64 = 0,
    access_seq: u64 = 0,
    route_binding: oauth_session.RouteBinding = .init(),

    pub fn init() AuthVault {
        return .{};
    }

    pub fn deinit(self: *AuthVault, alloc: Allocator) void {
        for (self.slots.items) |*slot| {
            if (slot.snapshot) |snapshot| {
                snapshot.release();
                slot.snapshot = null;
            }
        }
        self.slots.deinit(alloc);
        self.listeners = @splat(.{});
        self.route_binding.clear();
    }

    pub fn currentEpoch(self: *AuthVault) u64 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.epoch;
    }

    pub fn routeBinding(self: *AuthVault) *oauth_session.RouteBinding {
        return &self.route_binding;
    }

    pub fn put(
        self: *AuthVault,
        alloc: Allocator,
        source: types.CredentialSource,
        token: []const u8,
        account_id: ?[]const u8,
        grant_id: ?[]const u8,
        team_id: ?[]const u8,
        team_slug: ?[]const u8,
        refresh_after_ms: ?i64,
        event: Event,
    ) !u64 {
        const key = try RouteKey.fromParts(source, account_id, team_id);
        const snapshot = try createSnapshot(alloc, source, token, account_id, grant_id, team_id, team_slug, refresh_after_ms);
        var snapshot_owned = true;
        errdefer if (snapshot_owned) snapshot.release();

        var old_snapshot: ?*TokenSnapshot = null;
        const new_epoch = blk: {
            const io = io_mod.getIo();
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            const slot = try self.findOrInsertSlotLocked(alloc, key, &old_snapshot);
            if (slot.snapshot) |prev| old_snapshot = prev;
            self.epoch += 1;
            self.access_seq += 1;
            snapshot.epoch = self.epoch;
            slot.snapshot = snapshot;
            slot.last_used_seq = self.access_seq;
            snapshot_owned = false;
            break :blk self.epoch;
        };

        if (old_snapshot) |prev| prev.release();
        self.notifyListeners(event, source, new_epoch);
        return new_epoch;
    }

    pub fn acquireLease(self: *AuthVault, key: RouteKey) ?VaultLease {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const slot = self.findSlotLocked(key) orelse return null;
        const snapshot = slot.snapshot orelse return null;
        snapshot.retain();
        self.access_seq += 1;
        slot.last_used_seq = self.access_seq;
        _ = self.active_leases[@as(usize, @backingInt(key.source))].fetchAdd(1, .acq_rel);
        return .{
            .vault = self,
            .snapshot = snapshot,
            .source = key.source,
        };
    }

    pub fn acquireSourceLease(self: *AuthVault, source: types.CredentialSource) ?VaultLease {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var best: ?*Slot = null;
        for (self.slots.items) |*slot| {
            if (slot.key.source != source or slot.snapshot == null) continue;
            if (best == null or slot.last_used_seq >= best.?.last_used_seq) {
                best = slot;
            }
        }
        const slot = best orelse return null;
        const snapshot = slot.snapshot.?;
        snapshot.retain();
        self.access_seq += 1;
        slot.last_used_seq = self.access_seq;
        _ = self.active_leases[@as(usize, @backingInt(source))].fetchAdd(1, .acq_rel);
        return .{
            .vault = self,
            .snapshot = snapshot,
            .source = source,
        };
    }

    pub fn activeLeaseCount(self: *const AuthVault, source: types.CredentialSource) usize {
        return self.active_leases[@as(usize, @backingInt(source))].load(.acquire);
    }

    pub fn activeGatewayLeaseCount(self: *const AuthVault) usize {
        return self.activeLeaseCount(.vercel_oidc_token) +
            self.activeLeaseCount(.ai_gateway_api_key) +
            self.activeLeaseCount(.fx_login) +
            self.activeLeaseCount(.stored_key) +
            self.activeLeaseCount(.host_managed);
    }

    pub fn invalidate(self: *AuthVault, source: ?types.CredentialSource, event: Event) u64 {
        var released: [max_slots]*TokenSnapshot = undefined;
        var released_count: usize = 0;
        const new_epoch = blk: {
            const io = io_mod.getIo();
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            for (self.slots.items) |*slot| {
                if (source) |wanted| {
                    if (slot.key.source != wanted) continue;
                }
                if (slot.snapshot) |snapshot| {
                    released[released_count] = snapshot;
                    released_count += 1;
                    slot.snapshot = null;
                }
            }
            self.epoch += 1;
            break :blk self.epoch;
        };

        for (released[0..released_count]) |snapshot| snapshot.release();
        self.notifyListeners(event, source, new_epoch);
        return new_epoch;
    }

    pub fn invalidateRoute(self: *AuthVault, key: RouteKey, event: Event) u64 {
        var released: ?*TokenSnapshot = null;
        const new_epoch = blk: {
            const io = io_mod.getIo();
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (self.findSlotLocked(key)) |slot| {
                released = slot.snapshot;
                slot.snapshot = null;
            }
            self.epoch += 1;
            break :blk self.epoch;
        };

        if (released) |snapshot| snapshot.release();
        self.notifyListeners(event, key.source, new_epoch);
        return new_epoch;
    }

    pub fn beginRefresh(
        self: *AuthVault,
        alloc: Allocator,
        key: RouteKey,
        cancel_flag: ?*const std.atomic.Value(bool),
    ) !RefreshClaim {
        if (isCancelled(cancel_flag)) return .cancelled;
        const io = io_mod.getIo();
        var evicted: ?*TokenSnapshot = null;
        const acquired = blk: {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            const slot = try self.findOrInsertSlotLocked(alloc, key, &evicted);
            if (!slot.refreshing) {
                slot.refreshing = true;
                self.access_seq += 1;
                slot.last_used_seq = self.access_seq;
                break :blk true;
            }
            break :blk false;
        };
        if (evicted) |snapshot| snapshot.release();
        if (acquired) return .acquired;

        if (comptime builtin.target.cpu.arch == .wasm32) return .wait_yield;

        const started_ms = io_mod.awakeMilliTimestamp();
        while (true) {
            if (isCancelled(cancel_flag)) return .cancelled;
            if (io_mod.awakeMilliTimestamp() -| started_ms >= max_refresh_wait_ms) return .cancelled;
            // `std.Io.sleep` fails only when the task is cancelled (R3.1).
            io.sleep(.fromMilliseconds(refresh_poll_ms), .awake) catch return .cancelled;
            self.mutex.lockUncancelable(io);
            const still_refreshing = if (self.findSlotLocked(key)) |slot| slot.refreshing else false;
            self.mutex.unlock(io);
            if (!still_refreshing) return .completed;
        }
    }

    pub fn finishRefresh(self: *AuthVault, key: RouteKey) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.findSlotLocked(key)) |slot| {
            slot.refreshing = false;
        }
    }

    pub fn addListener(self: *AuthVault, listener: Listener) error{TooManyListeners}!ListenerId {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (&self.listeners, 0..) |*slot, index| {
            if (slot.active) continue;
            const generation = self.next_generation;
            self.next_generation +%= 1;
            if (self.next_generation == 0) self.next_generation = 1;
            slot.* = .{
                .active = true,
                .generation = generation,
                .listener = listener,
            };
            return .{ .index = index, .generation = generation };
        }
        return error.TooManyListeners;
    }

    pub fn removeListener(self: *AuthVault, id: ListenerId) void {
        if (id.index >= max_listeners) return;
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const slot = &self.listeners[id.index];
        if (slot.active and slot.generation == id.generation) {
            slot.active = false;
        }
    }

    fn findSlotLocked(self: *AuthVault, key: RouteKey) ?*Slot {
        for (self.slots.items) |*slot| {
            if (slot.key.eql(key)) return slot;
        }
        return null;
    }

    /// Finds `key`'s slot, appends a new one while under `max_slots`, or evicts
    /// the oldest non-refreshing slot (preferring an already-invalidated empty
    /// slot) so memory stays bounded without failing sign-in (R3.7). Any
    /// evicted snapshot is returned via `evicted_snapshot` for release outside
    /// `self.mutex`.
    fn findOrInsertSlotLocked(
        self: *AuthVault,
        alloc: Allocator,
        key: RouteKey,
        evicted_snapshot: *?*TokenSnapshot,
    ) Allocator.Error!*Slot {
        if (self.findSlotLocked(key)) |existing| return existing;
        if (self.slots.items.len < max_slots) {
            try self.slots.append(alloc, .{ .key = key });
            return &self.slots.items[self.slots.items.len - 1];
        }
        var victim: ?*Slot = null;
        for (self.slots.items) |*slot| {
            if (slot.refreshing) continue;
            if (victim) |current| {
                const slot_empty = slot.snapshot == null;
                const current_empty = current.snapshot == null;
                if (slot_empty and !current_empty) {
                    victim = slot;
                } else if (slot_empty == current_empty and slot.last_used_seq < current.last_used_seq) {
                    victim = slot;
                }
            } else {
                victim = slot;
            }
        }
        const chosen = victim orelse return error.OutOfMemory;
        evicted_snapshot.* = chosen.snapshot;
        chosen.* = .{ .key = key };
        return chosen;
    }

    fn notifyListeners(self: *AuthVault, event: Event, source: ?types.CredentialSource, epoch: u64) void {
        const SnapshotEntry = struct {
            id: ListenerId,
            listener: Listener,
        };
        var pending: [max_listeners]SnapshotEntry = undefined;
        var count: usize = 0;
        const io = io_mod.getIo();
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            for (self.listeners, 0..) |slot, index| {
                if (!slot.active) continue;
                pending[count] = .{
                    .id = .{ .index = index, .generation = slot.generation },
                    .listener = slot.listener,
                };
                count += 1;
            }
        }
        for (pending[0..count]) |entry| {
            const still_active = blk: {
                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);
                const slot = self.listeners[entry.id.index];
                break :blk slot.active and slot.generation == entry.id.generation;
            };
            if (still_active) {
                entry.listener.callback(entry.listener.ctx, event, source, epoch);
            }
        }
    }
};

fn isCancelled(cancel_flag: ?*const std.atomic.Value(bool)) bool {
    const flag = cancel_flag orelse return false;
    return flag.load(.acquire);
}

test "AuthVault wipes token bytes when snapshot refcount reaches zero" {
    const testing_allocator = @import("../shared/testing_allocator.zig");
    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_VAULT_TOKEN" };
    const alloc = scan.allocator();
    var vault = AuthVault.init();
    defer vault.deinit(alloc);

    const epoch1 = try vault.put(alloc, .fx_login, "SECRET_VAULT_TOKEN", "acct_test_1", "g0011223344556677", "team_1", "team-one", 10_000, .refreshed);
    try std.testing.expectEqual(@as(u64, 1), epoch1);
    const key = try RouteKey.fromParts(.fx_login, "acct_test_1", "team_1");
    try std.testing.expectEqualStrings("acct_test_1", key.accountSlice().?);
    try std.testing.expectEqualStrings("team_1", key.teamSlice().?);

    var lease = vault.acquireLease(key).?;
    try std.testing.expectEqualStrings("SECRET_VAULT_TOKEN", lease.token());
    try std.testing.expectEqualStrings("team_1", lease.gatewayTeam().?);
    try std.testing.expectEqual(@as(usize, 1), vault.activeLeaseCount(.fx_login));
    try std.testing.expectEqual(@as(usize, 1), vault.activeGatewayLeaseCount());

    const epoch2 = vault.invalidate(.fx_login, .invalidated);
    try std.testing.expectEqual(@as(u64, 2), epoch2);
    try std.testing.expect(vault.acquireLease(key) == null);
    // Lease stays valid and counted until released (idempotently).
    try std.testing.expectEqualStrings("SECRET_VAULT_TOKEN", lease.token());
    lease.deinit();
    lease.deinit();
    try std.testing.expectEqual(@as(usize, 0), vault.activeLeaseCount(.fx_login));
    try std.testing.expectEqual(@as(usize, 0), vault.activeGatewayLeaseCount());
    try scan.expectWiped();
}

test "AuthVault supports re-entrant listeners and unsubscribe during dispatch" {
    const alloc = std.testing.allocator;
    var vault = AuthVault.init();
    defer vault.deinit(alloc);
    const key = try RouteKey.fromParts(.fx_login, "acct_test_1", "team_1");
    _ = try vault.put(alloc, .fx_login, "tok-1", "acct_test_1", null, "team_1", null, null, .switched);

    const State = struct {
        vault: *AuthVault,
        key: RouteKey,
        first_id: ListenerId = .{ .index = 0, .generation = 0 },
        second_id: ListenerId = .{ .index = 0, .generation = 0 },
        first_calls: usize = 0,
        second_calls: usize = 0,
        observed_epoch: u64 = 0,
        reentered_lease: bool = false,

        fn onFirst(raw: ?*anyopaque, _: Event, _: ?types.CredentialSource, epoch: u64) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.first_calls += 1;
            self.observed_epoch = self.vault.currentEpoch();
            std.debug.assert(self.observed_epoch == epoch);
            if (self.vault.acquireLease(self.key)) |lease_val| {
                var lease = lease_val;
                self.reentered_lease = true;
                lease.deinit();
            }
            self.vault.removeListener(self.first_id);
            self.vault.removeListener(self.second_id);
            if (self.first_calls == 1) {
                _ = self.vault.invalidate(.chatgpt_subscription, .invalidated);
            }
        }

        fn onSecond(raw: ?*anyopaque, _: Event, _: ?types.CredentialSource, _: u64) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.second_calls += 1;
        }
    };

    var state: State = .{ .vault = &vault, .key = key };
    state.first_id = try vault.addListener(.{ .ctx = &state, .callback = State.onFirst });
    state.second_id = try vault.addListener(.{ .ctx = &state, .callback = State.onSecond });

    _ = vault.invalidateRoute(key, .signed_out);
    try std.testing.expectEqual(@as(usize, 1), state.first_calls);
    try std.testing.expectEqual(@as(usize, 0), state.second_calls);
    try std.testing.expectEqual(@as(u64, 2), state.observed_epoch);
    try std.testing.expect(!state.reentered_lease);
    try std.testing.expectEqual(@as(u64, 3), vault.currentEpoch());
}

test "AuthVault enforces single refresh owner and honors cancellation" {
    const alloc = std.testing.allocator;
    var vault = AuthVault.init();
    defer vault.deinit(alloc);
    const key = try RouteKey.fromParts(.fx_login, "acct_test_1", "team_1");

    try std.testing.expectEqual(RefreshClaim.acquired, try vault.beginRefresh(alloc, key, null));
    const cancelled = std.atomic.Value(bool).init(true);
    try std.testing.expectEqual(RefreshClaim.cancelled, try vault.beginRefresh(alloc, key, &cancelled));
    if (comptime builtin.target.cpu.arch == .wasm32) {
        try std.testing.expectEqual(RefreshClaim.wait_yield, try vault.beginRefresh(alloc, key, null));
    }
    vault.finishRefresh(key);
    try std.testing.expectEqual(RefreshClaim.acquired, try vault.beginRefresh(alloc, key, null));
    vault.finishRefresh(key);

    // acquireSourceLease selects the most recently updated/used slot for a source.
    _ = try vault.put(alloc, .fx_login, "tok-a", "acct_test_1", null, "team_1", null, null, .refreshed);
    _ = try vault.put(alloc, .fx_login, "tok-b", "acct_test_1", null, "team_2", null, null, .refreshed);
    var latest = vault.acquireSourceLease(.fx_login).?;
    defer latest.deinit();
    try std.testing.expectEqualStrings("tok-b", latest.token());
    _ = vault.routeBinding();
}
