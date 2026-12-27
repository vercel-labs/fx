//! When a session joins its shared owner again after it lost it, with no call
//! (`tests/tla/mcp_host/SharedServers.tla` HealsWithoutCall). The first try
//! goes at once; a try that fails waits 1, 2, 4, 8 and 8 s before the next,
//! and after five failed tries the session stops trying until the next need
//! or call (`RULES.md` D5, RULES D10). Pure: the caller passes the time.
const std = @import("std");

/// The waits after each failed try, in milliseconds.
const retry_after_ms = [_]i64{ 1_000, 2_000, 4_000, 8_000, 8_000 };

pub const Heal = struct {
    /// When the next try goes; null while no heal waits.
    due_ms: ?i64 = null,
    failures: u8 = 0,

    /// The owner went away: try at once.
    pub fn start(now_ms: i64) Heal {
        return .{ .due_ms = now_ms };
    }

    /// Whether a try should go now.
    pub fn due(h: Heal, now_ms: i64) bool {
        const at = h.due_ms orelse return false;
        return now_ms >= at;
    }

    /// How long until the next try, for the runtime's wait; null when none waits.
    pub fn waitMs(h: Heal, now_ms: i64) ?i64 {
        const at = h.due_ms orelse return null;
        return @max(0, at - now_ms);
    }

    /// A try began: nothing is due until it ends.
    pub fn tried(h: Heal) Heal {
        return .{ .due_ms = null, .failures = h.failures };
    }

    /// The try failed: the next one waits, or the heal stops after the last wait.
    pub fn failed(h: Heal, now_ms: i64) Heal {
        if (h.failures >= retry_after_ms.len) return .{};
        return .{ .due_ms = now_ms + retry_after_ms[h.failures], .failures = h.failures + 1 };
    }
};

const testing = std.testing;

test "a heal tries at once, then after 1, 2, 4, 8 and 8 s, then stops" {
    var now: i64 = 10_000;
    var heal = Heal.start(now);
    try testing.expect(heal.due(now));
    var waits: [6]?i64 = undefined;
    for (&waits) |*wait| {
        heal = heal.tried();
        try testing.expect(!heal.due(now));
        heal = heal.failed(now);
        wait.* = heal.waitMs(now);
        if (wait.*) |ms| {
            try testing.expect(!heal.due(now + ms - 1));
            now += ms;
            try testing.expect(heal.due(now));
        }
    }
    try testing.expectEqualSlices(?i64, &.{ 1_000, 2_000, 4_000, 8_000, 8_000, null }, &waits);
    // Stopped: nothing is due however long it waits.
    try testing.expect(!heal.due(now + 1_000_000));
    try testing.expectEqual(@as(?i64, null), heal.waitMs(now));
}

test "a new loss starts the count again" {
    var heal = Heal.start(0).tried().failed(0).tried().failed(1_000);
    try testing.expectEqual(@as(u8, 2), heal.failures);
    heal = Heal.start(5_000);
    try testing.expectEqual(@as(u8, 0), heal.failures);
    try testing.expectEqual(@as(?i64, 0), heal.waitMs(5_000));
}
