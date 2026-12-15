//! A bounded table of totals with one entry for each open chat, keyed by the
//! chat's trace number (`diagnostics.openChat`). A `/trace` reports the
//! totals of its own chat, so another chat's work never counts as its own.
//! Each recorder keeps its table under the lock of its own rings, so a trace
//! reads a chat's totals and records as one state.

const std = @import("std");

/// Chats whose totals are kept at once. A chat opened while the table is
/// full keeps none, and its trace says that its totals are unknown.
pub const capacity: usize = 32;

pub fn ChatTotals(comptime Totals: type) type {
    return struct {
        const Self = @This();

        /// The chat of each entry; 0 marks a free entry.
        chats: [capacity]u64 = @splat(0),
        totals: [capacity]Totals = @splat(.{}),

        /// Starts empty totals for `chat`. Does nothing for 0, for a chat
        /// that has them already, or when the table is full.
        pub fn open(self: *Self, chat: u64) void {
            if (chat == 0 or self.indexOf(chat) != null) return;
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

        /// Adds a record of `chat` with `addTo` to the totals it counts in:
        /// its chat's, or every open chat's when it names none, since every
        /// chat's trace lists such a record. A chat that keeps no totals
        /// counts nothing.
        pub fn add(self: *Self, chat: u64, comptime addTo: anytype, record: anytype) void {
            for (self.chats, &self.totals) |entry, *totals| {
                if (entry == 0) continue;
                if (chat == 0 or entry == chat) addTo(totals, record);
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
        }

        fn indexOf(self: *const Self, chat: u64) ?usize {
            return std.mem.indexOfScalar(u64, &self.chats, chat);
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
    table.add(7, TestCounts.addCalls, @as(u64, 2));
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
    table.add(0, TestCounts.addCalls, @as(u64, 1));
    table.add(2, TestCounts.addCalls, @as(u64, 5));
    table.add(3, TestCounts.addCalls, @as(u64, 7));
    try testing.expectEqual(@as(u64, 1), table.get(1).?.calls);
    try testing.expectEqual(@as(u64, 6), table.get(2).?.calls);
    try testing.expectEqual(@as(?TestCounts, null), table.get(3));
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
