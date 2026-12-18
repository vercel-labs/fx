//! What Google last said about the tier of a Gemini API key, for this
//! process: whether the key's project is on Google's free tier.
//!
//! Google reports no tier and no cost to a tool that holds only an API key.
//! Only a 429 says something, through its quota ids: they end in `FreeTier`
//! on the free tier and name other quotas on a paid one
//! (`gemini_errors.tierEvidence`). The mark keeps the newest such 429 and the
//! key it came from, as a hash, so another key never shows it, and a 429 that
//! names a paid quota clears it. It is never saved: a restart forgets it until
//! Google says it again (`tests/tla/gemini_usage/GeminiUsage.tla`
//! LabelFromGoogle, LabelUsed).
//!
//! The process keeps one mark, shared by every agent in it, behind `mutex`.

const std = @import("std");
const io_mod = @import("../shared/io.zig");

const Mark = struct {
    key: u64 = 0,
    free_tier: bool = false,
};

fn keyHash(key: []const u8) u64 {
    return std.hash.Wyhash.hash(0, key);
}

var mutex: std.Io.Mutex = .init;
var shared: Mark = .{};

/// Keeps what a 429 on `key` said: free tier or not.
pub fn note(key: []const u8, free_tier: bool) void {
    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    shared = .{ .key = keyHash(key), .free_tier = free_tier };
}

/// Whether Google's newest tier evidence in this process says `key` is on
/// the free tier.
pub fn freeTier(key: []const u8) bool {
    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    return shared.free_tier and shared.key == keyHash(key);
}

/// Forgets the mark, as a new process starts without one.
pub fn clear() void {
    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    shared = .{};
}

const testing = std.testing;

test "a free-tier 429 marks only the key it came from" {
    defer clear();
    try testing.expect(!freeTier("AIza-key-one"));
    note("AIza-key-one", true);
    try testing.expect(freeTier("AIza-key-one"));
    try testing.expect(!freeTier("AIza-key-two"));
}

test "a 429 that names a paid quota clears the key's mark, and the newest key's evidence wins" {
    defer clear();
    note("AIza-key-one", true);
    note("AIza-key-one", false);
    try testing.expect(!freeTier("AIza-key-one"));
    note("AIza-key-one", true);
    note("AIza-key-two", true);
    try testing.expect(freeTier("AIza-key-two"));
    try testing.expect(!freeTier("AIza-key-one"));
    clear();
    try testing.expect(!freeTier("AIza-key-two"));
}
