//! Bounded, thread-safe store of Google AI Ultra plan pauses keyed by account
//! hash (`Key`), so one account's monthly allowance 429 does not pause another
//! account's requests.
//!
//! All storage lives inline in `Store` with zero heap allocation and is
//! zero-initialized so a module-level default stays in `.bss`. When full,
//! pausing a new key evicts the least recently updated entry.

const std = @import("std");
const io_mod = @import("../shared/io.zig");
const google_plan_pause = @import("google_plan_pause.zig");

/// Opaque hash identifying an account/login (intended for `LoginRef.hash()`),
/// kept as a plain integer so this store stays allocation-free and decoupled
/// from login representation.
pub const Key = u64;

/// Key used by the single-account process facade in `google_plan_pause.zig`.
pub const default_key: Key = 0;

/// Maximum distinct keys retained in one `Store`.
pub const max_entries: usize = 32;

const Entry = struct {
    occupied: bool = false,
    key: Key = default_key,
    updated_seq: u64 = 0,
    state: google_plan_pause.State = .{},
};

pub const Store = struct {
    mutex: std.Io.Mutex = .init,
    // Starts at 0 so a static `Store` stays zero-initialized in `.bss`;
    // `nextSeqLocked` assigns strictly increasing values beginning at 1.
    next_seq: u64 = 0,
    entries: [max_entries]Entry = @splat(.{}),

    pub fn init() Store {
        return .{};
    }

    /// Returns the recorded pause state for `key`, or an unpaused default state.
    pub fn currentFor(self: *Store, key: Key) google_plan_pause.State {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const entry = self.findLocked(key) orelse return .{};
        return entry.state;
    }

    /// Applies `google_plan_pause.decide` to `key`'s current pause state.
    pub fn decideFor(self: *Store, key: Key, sender: google_plan_pause.Sender, now_ms: i64) google_plan_pause.Decision {
        return google_plan_pause.decide(self.currentFor(key), sender, now_ms);
    }

    /// Pauses `key` after a monthly allowance 429 at `now_ms`.
    pub fn pauseFor(self: *Store, key: Key, now_ms: i64, reset_after_s: ?u64) void {
        const state = google_plan_pause.pausedAt(now_ms, reset_after_s);
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const entry = self.slotForWriteLocked(key);
        entry.state = state;
        entry.updated_seq = self.nextSeqLocked();
    }

    /// Clears only `key`'s pause entry, leaving all other keys unchanged.
    pub fn clearFor(self: *Store, key: Key) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.findLocked(key)) |entry| entry.* = .{};
    }

    /// Clears every entry in the store.
    pub fn clearAll(self: *Store) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.entries = @splat(.{});
        self.next_seq = 0;
    }

    fn findLocked(self: *Store, key: Key) ?*Entry {
        for (&self.entries) |*entry| {
            if (entry.occupied and entry.key == key) return entry;
        }
        return null;
    }

    fn slotForWriteLocked(self: *Store, key: Key) *Entry {
        var free: ?*Entry = null;
        var oldest: *Entry = &self.entries[0];
        for (&self.entries) |*entry| {
            if (entry.occupied) {
                if (entry.key == key) return entry;
                if (free == null and entry.updated_seq < oldest.updated_seq) oldest = entry;
            } else if (free == null) {
                free = entry;
            }
        }
        const chosen = free orelse oldest;
        chosen.* = .{ .occupied = true, .key = key };
        return chosen;
    }

    fn nextSeqLocked(self: *Store) u64 {
        self.next_seq += 1;
        return self.next_seq;
    }
};

const testing = std.testing;

test "plan pause store: isolates accounts and defaults to unpaused" {
    var store: Store = .init();
    const acct_1: Key = 1;
    const acct_2: Key = 2;

    try testing.expectEqual(google_plan_pause.State{}, store.currentFor(acct_1));
    try testing.expectEqual(google_plan_pause.State{}, store.currentFor(default_key));

    store.pauseFor(acct_1, 10_000, 300);
    try testing.expectEqual(google_plan_pause.State{ .paused = true, .reset_at_ms = 310_000 }, store.currentFor(acct_1));
    try testing.expectEqual(google_plan_pause.State{}, store.currentFor(acct_2));

    store.pauseFor(acct_2, 20_000, null);
    try testing.expectEqual(google_plan_pause.State{ .paused = true, .reset_at_ms = null }, store.currentFor(acct_2));
    try testing.expectEqual(google_plan_pause.State{ .paused = true, .reset_at_ms = 310_000 }, store.currentFor(acct_1));
}

test "plan pause store: decideFor respects sender, reset window, and isolation" {
    var store: Store = .init();
    const paused_acct: Key = 101;
    const other_acct: Key = 202;

    try testing.expectEqual(google_plan_pause.Decision.send, store.decideFor(paused_acct, .automatic, 0));

    store.pauseFor(paused_acct, 1_000, 300);
    try testing.expectEqual(google_plan_pause.Decision.skip, store.decideFor(paused_acct, .automatic, 300_999));
    try testing.expectEqual(google_plan_pause.Decision.send, store.decideFor(paused_acct, .person, 300_999));
    try testing.expectEqual(google_plan_pause.Decision.send, store.decideFor(paused_acct, .automatic, 301_000));
    try testing.expectEqual(google_plan_pause.Decision.send, store.decideFor(other_acct, .automatic, 1_500));

    store.pauseFor(paused_acct, std.math.maxInt(i64) - 5, std.math.maxInt(u64));
    try testing.expectEqual(@as(?i64, std.math.maxInt(i64)), store.currentFor(paused_acct).reset_at_ms);
}

test "plan pause store: updating an existing key at capacity does not evict and refreshes recency" {
    var store: Store = .init();
    for (1..max_entries + 1) |i| {
        const key: Key = @intCast(i);
        store.pauseFor(key, @intCast(i * 1_000), 600);
    }

    // Refresh key 1 while full; every existing key stays, and key 2 is now oldest.
    store.pauseFor(1, 99_000, null);
    for (1..max_entries + 1) |i| {
        const key: Key = @intCast(i);
        try testing.expect(store.currentFor(key).paused);
    }
    try testing.expectEqual(@as(?i64, null), store.currentFor(1).reset_at_ms);

    // Inserting the 33rd key evicts key 2 (oldest updated), not key 1.
    const extra: Key = @intCast(max_entries + 1);
    store.pauseFor(extra, 100_000, 300);
    try testing.expect(!store.currentFor(2).paused);
    try testing.expect(store.currentFor(1).paused);
    try testing.expect(store.currentFor(extra).paused);
    for (3..max_entries + 1) |i| {
        try testing.expect(store.currentFor(@intCast(i)).paused);
    }
}

test "plan pause store: reading a key does not refresh its eviction order" {
    var store: Store = .init();
    for (1..max_entries + 1) |i| {
        store.pauseFor(@intCast(i), 0, null);
    }
    try testing.expect(store.currentFor(1).paused);
    try testing.expectEqual(google_plan_pause.Decision.skip, store.decideFor(1, .automatic, 0));

    store.pauseFor(@intCast(max_entries + 1), 0, null);
    try testing.expect(!store.currentFor(1).paused);
    try testing.expect(store.currentFor(2).paused);
}

test "plan pause store: clearFor isolates other keys and clearAll resets everything" {
    var store: Store = .init();
    for (0..4) |i| {
        store.pauseFor(@intCast(i), 0, 300);
    }

    store.clearFor(1);
    store.clearFor(999);
    try testing.expect(store.currentFor(0).paused);
    try testing.expect(!store.currentFor(1).paused);
    try testing.expect(store.currentFor(2).paused);
    try testing.expect(store.currentFor(3).paused);

    // A cleared slot is reused when filling to capacity without evicting an active key.
    for (4..max_entries + 1) |i| {
        store.pauseFor(@intCast(i), 0, 300);
    }
    try testing.expect(store.currentFor(0).paused);

    store.clearAll();
    for (0..max_entries + 1) |i| {
        try testing.expectEqual(google_plan_pause.State{}, store.currentFor(@intCast(i)));
    }
}
