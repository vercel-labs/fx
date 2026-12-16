//! A bounded table of totals with one entry for each open chat, keyed by the
//! chat's trace number (`diagnostics.openChat`). A `/trace` reports the
//! totals of its own chat, so another chat's work never counts as its own.
//! Each recorder keeps its table under the lock of its own rings, so a trace
//! reads a chat's totals and records as one state.

const std = @import("std");

/// Chats whose totals are kept at once. A chat opened while the table is
/// full keeps none, and its trace says that its totals are unknown.
pub const capacity: usize = 32;

/// Whether a record of `record_chat`, kept while `newest` was the newest
/// open chat (`ChatTotals.newest`), belongs to `chat`: a record of `chat`
/// does, and so does one that names no chat if `chat` was open when it was
/// kept. These are the totals `ChatTotals.add` counted it in, so a chat that
/// opens later never lists an earlier record that names no chat.
pub fn belongsTo(record_chat: u64, newest: u64, chat: u64) bool {
    return record_chat == chat or (record_chat == 0 and chat <= newest);
}

pub fn ChatTotals(comptime Totals: type) type {
    return struct {
        const Self = @This();

        /// The chat of each entry; 0 marks a free entry.
        chats: [capacity]u64 = @splat(0),
        totals: [capacity]Totals = @splat(.{}),
        /// The newest chat opened, with totals or without. Chat numbers only
        /// grow and chats open in order, so every chat open now is this one
        /// or an older one. A record keeps it (`belongsTo`).
        newest: u64 = 0,

        /// Starts empty totals for `chat`. Does nothing for 0, for a chat
        /// that has them already, or when the table is full.
        pub fn open(self: *Self, chat: u64) void {
            if (chat == 0) return;
            self.newest = @max(self.newest, chat);
            if (self.indexOf(chat) != null) return;
            const free = self.indexOf(0) orelse return;
            self.chats[free] = chat;
            self.totals[free] = .{};
        }

        /// Drops `chat`'s totals and frees its entry.
        pub fn close(self: *Self, chat: u64) void {
            if (chat == 0) return;
            const index = self.indexOf(chat) orelse return;
            self.chats[index] = 0;
        }

        /// Adds a record of `chat`, kept while `newest` was the newest open
        /// chat, with `addTo` to the totals of each chat it belongs to
        /// (`belongsTo`): its own chat's, or, when it names none, those of
        /// every chat open when it was kept. A chat that keeps no totals
        /// counts nothing.
        pub fn add(self: *Self, chat: u64, newest: u64, comptime addTo: anytype, record: anytype) void {
            for (self.chats, &self.totals) |entry, *totals| {
                if (entry == 0) continue;
                if (belongsTo(chat, newest, entry)) addTo(totals, record);
            }
        }

        /// A copy of `chat`'s totals, or null when it keeps none.
        pub fn get(self: *const Self, chat: u64) ?Totals {
            if (chat == 0) return null;
            for (self.chats, 0..) |entry, index| {
                if (entry == chat) return self.totals[index];
            }
            return null;
        }

        pub fn clear(self: *Self) void {
            self.chats = @splat(0);
            self.newest = 0;
        }

        fn indexOf(self: *const Self, chat: u64) ?usize {
            return std.mem.findScalar(u64, &self.chats, chat);
        }
    };
}

const testing = std.testing;

const TestCounts = struct {
    calls: u64 = 0,

    fn addCalls(self: *TestCounts, calls: u64) void {
        self.calls += calls;
    }
};

test "a chat's totals start empty when it opens and go when it closes" {
    var table: ChatTotals(TestCounts) = .{};
    try testing.expectEqual(@as(?TestCounts, null), table.get(7));
    table.open(7);
    table.add(7, table.newest, TestCounts.addCalls, @as(u64, 2));
    try testing.expectEqual(@as(u64, 2), table.get(7).?.calls);
    // Opening it again keeps what it counted.
    table.open(7);
    try testing.expectEqual(@as(u64, 2), table.get(7).?.calls);
    table.close(7);
    try testing.expectEqual(@as(?TestCounts, null), table.get(7));
    // A chat opened again later starts from zero.
    table.open(7);
    try testing.expectEqual(@as(u64, 0), table.get(7).?.calls);
}

test "a record that names no chat counts in every open chat, and another chat's in none" {
    var table: ChatTotals(TestCounts) = .{};
    table.open(1);
    table.open(2);
    table.add(0, table.newest, TestCounts.addCalls, @as(u64, 1));
    table.add(2, table.newest, TestCounts.addCalls, @as(u64, 5));
    table.add(3, table.newest, TestCounts.addCalls, @as(u64, 7));
    try testing.expectEqual(@as(u64, 1), table.get(1).?.calls);
    try testing.expectEqual(@as(u64, 6), table.get(2).?.calls);
    try testing.expectEqual(@as(?TestCounts, null), table.get(3));
}

test "a record that names no chat belongs only to the chats open when it was kept" {
    var table: ChatTotals(TestCounts) = .{};
    table.open(1);
    const kept_before_2 = table.newest;
    table.add(0, kept_before_2, TestCounts.addCalls, @as(u64, 1));
    table.open(2);
    // An evicted record counted later still counts only where it belongs.
    table.add(0, kept_before_2, TestCounts.addCalls, @as(u64, 1));
    try testing.expectEqual(@as(u64, 2), table.get(1).?.calls);
    try testing.expect(belongsTo(0, kept_before_2, 1));
    try testing.expect(!belongsTo(0, kept_before_2, 2));
    try testing.expectEqual(@as(u64, 0), table.get(2).?.calls);
    // A record that names its chat belongs to that chat alone.
    try testing.expect(belongsTo(2, kept_before_2, 2));
    try testing.expect(!belongsTo(2, table.newest, 1));
    // A chat opened while the table is full still moves the newest chat on.
    for (3..capacity + 3) |chat| table.open(chat);
    try testing.expectEqual(@as(?TestCounts, null), table.get(capacity + 2));
    try testing.expectEqual(@as(u64, capacity + 2), table.newest);
}

test "chat 0 and a chat opened while the table is full keep no totals" {
    var table: ChatTotals(TestCounts) = .{};
    table.open(0);
    try testing.expectEqual(@as(?TestCounts, null), table.get(0));
    for (1..capacity + 1) |chat| table.open(chat);
    table.open(capacity + 1);
    try testing.expectEqual(@as(?TestCounts, null), table.get(capacity + 1));
    try testing.expect(table.get(capacity) != null);
    // A closed chat frees its entry for the next one.
    table.close(3);
    table.open(capacity + 1);
    try testing.expect(table.get(capacity + 1) != null);
}
