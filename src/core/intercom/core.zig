//! Shared pure state and constants for Intercom (`std`-only, zero `std.c`).

const std = @import("std");
const contact = @import("contact.zig");

/// Last-observed chat fields for one offered session slot. Comparing against
/// `RecordState` avoids re-serializing and hashing an unchanged contact on
/// every main-loop tick.
pub const RecordState = struct {
    title_hash: [32]u8 = @splat(0),
    title_len: u16 = 0,
    mode_hash: u64 = 0,
    state: contact.State = .idle,
    blocked: ?contact.Blocked = null,
    activity_ms: i64 = 0,
    initialized: bool = false,
    dirty: bool = true,

    /// Updates `self` from the current chat snapshot. Marks `dirty = true` and
    /// refreshes `activity_ms` whenever title, mode, state, or blocked changes.
    pub fn update(
        self: *RecordState,
        title: []const u8,
        mode: []const u8,
        state: contact.State,
        blocked: ?contact.Blocked,
        now_ms: i64,
    ) void {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(title, &digest, .{});
        const mode_hash = std.hash.Wyhash.hash(0, mode);
        const len: u16 = @intCast(@min(title.len, contact.max_title_bytes));
        const changed = !self.initialized or
            self.title_len != len or
            self.mode_hash != mode_hash or
            self.state != state or
            self.blocked != blocked or
            !std.mem.eql(u8, &self.title_hash, &digest);
        if (!changed) return;
        self.title_hash = digest;
        self.title_len = len;
        self.mode_hash = mode_hash;
        self.state = state;
        self.blocked = blocked;
        self.activity_ms = now_ms;
        self.initialized = true;
        self.dirty = true;
    }
};

test "RecordState marks dirty only on observed field changes" {
    var rs: RecordState = .{};
    rs.update("api", "auto", .idle, null, 100);
    try std.testing.expect(rs.dirty);
    try std.testing.expectEqual(@as(i64, 100), rs.activity_ms);
    rs.dirty = false;
    rs.update("api", "auto", .idle, null, 200);
    try std.testing.expect(!rs.dirty);
    try std.testing.expectEqual(@as(i64, 100), rs.activity_ms);
    rs.update("api", "auto", .working, null, 300);
    try std.testing.expect(rs.dirty);
    try std.testing.expectEqual(@as(i64, 300), rs.activity_ms);
}
