//! The Google AI Ultra plan's one account-level pause after its monthly
//! allowance runs out.
//!
//! Every supported Gemini model draws from one monthly pool, so a monthly
//! allowance 429 on any plan request pauses every plan request of the
//! account: each model, agent, and purpose, not one model's key. While the
//! pause holds, only the first step of a turn the person started goes to
//! Google, with the compaction that makes room for it, since that is the
//! person trying again. A request fx sends on its own, such as a title, a
//! subagent's, the safety reviewer's, a compaction between steps, or the next
//! step of a turn, is not sent. The pause ends when its reset time
//! passes, which Google names only with a Retry-After of 300 seconds or more,
//! or when a plan request succeeds.
//!
//! The person's own retry goes out even before a known reset time: Google's
//! window is rolling and its Retry-After can be a default, the person may
//! have signed in to another account, and one refused request costs no
//! allowance. Holding the person's prompt on fx's copy of the state could
//! lock them out for days when that copy is wrong.
//!
//! `decide` is the rule and reads nothing else. The process keeps one copy of
//! the state, shared by every agent in it, behind `mutex`.

const std = @import("std");
const io_mod = @import("../shared/io.zig");

pub const Sender = enum {
    /// The first step of a turn the person started.
    person,
    /// A request fx sends on its own.
    automatic,
};

pub const Decision = enum { send, skip };

pub const State = struct {
    paused: bool = false,
    /// Wall-clock milliseconds at which the allowance resets, when Google
    /// named it.
    reset_at_ms: ?i64 = null,
};

pub fn decide(state: State, sender: Sender, now_ms: i64) Decision {
    if (!state.paused) return .send;
    if (resetPassed(state, now_ms)) return .send;
    return switch (sender) {
        .person => .send,
        .automatic => .skip,
    };
}

/// The state after a monthly allowance 429 at `now_ms`. `reset_after_s` is
/// set only for a Retry-After of 300 seconds or more (`gemini_errors.zig`).
pub fn pausedAt(now_ms: i64, reset_after_s: ?u64) State {
    const seconds = reset_after_s orelse return .{ .paused = true };
    const wait_ms: i64 = std.math.cast(i64, seconds *| std.time.ms_per_s) orelse std.math.maxInt(i64);
    return .{ .paused = true, .reset_at_ms = now_ms +| wait_ms };
}

/// Whole seconds until the reset, rounded up, or null when no reset is known
/// or it has passed.
pub fn secondsUntilReset(state: State, now_ms: i64) ?u64 {
    const reset_at = state.reset_at_ms orelse return null;
    if (now_ms >= reset_at) return null;
    const remaining_ms: u64 = @intCast(reset_at - now_ms);
    return @divCeil(remaining_ms, std.time.ms_per_s);
}

fn resetPassed(state: State, now_ms: i64) bool {
    const reset_at = state.reset_at_ms orelse return false;
    return now_ms >= reset_at;
}

var mutex: std.Io.Mutex = .init;
var shared: State = .{};

/// The process's pause as it is now.
pub fn current() State {
    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    return shared;
}

/// Pauses every plan request after a monthly allowance 429.
pub fn pause(now_ms: i64, reset_after_s: ?u64) void {
    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    shared = pausedAt(now_ms, reset_after_s);
}

/// Ends the pause: a plan request succeeded, so the allowance is back.
pub fn clear() void {
    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    shared = .{};
}

const testing = std.testing;

test "no pause sends every request" {
    try testing.expectEqual(Decision.send, decide(.{}, .automatic, 0));
    try testing.expectEqual(Decision.send, decide(.{}, .person, 0));
}

test "a pause without a reset skips what fx sends on its own and sends the person's retry" {
    const state = pausedAt(1_000, null);
    try testing.expectEqual(@as(?i64, null), state.reset_at_ms);
    try testing.expectEqual(Decision.skip, decide(state, .automatic, 1_000));
    try testing.expectEqual(Decision.skip, decide(state, .automatic, std.math.maxInt(i64)));
    try testing.expectEqual(Decision.send, decide(state, .person, 1_000));
}

test "a pause with a reset ends when the reset passes" {
    const state = pausedAt(10_000, 300);
    try testing.expectEqual(@as(?i64, 310_000), state.reset_at_ms);
    try testing.expectEqual(Decision.skip, decide(state, .automatic, 309_999));
    try testing.expectEqual(Decision.send, decide(state, .person, 309_999));
    try testing.expectEqual(Decision.send, decide(state, .automatic, 310_000));
}

test "seconds until the reset round up and end at the reset" {
    const state = pausedAt(0, 26 * std.time.s_per_day);
    try testing.expectEqual(@as(?u64, 26 * std.time.s_per_day), secondsUntilReset(state, 0));
    try testing.expectEqual(@as(?u64, 1), secondsUntilReset(state, 26 * std.time.ms_per_day - 1));
    try testing.expectEqual(@as(?u64, null), secondsUntilReset(state, 26 * std.time.ms_per_day));
    try testing.expectEqual(@as(?u64, null), secondsUntilReset(pausedAt(0, null), 0));
}

test "an absurd reset saturates instead of overflowing" {
    const state = pausedAt(std.math.maxInt(i64) - 5, std.math.maxInt(u64));
    try testing.expectEqual(@as(?i64, std.math.maxInt(i64)), state.reset_at_ms);
    try testing.expectEqual(Decision.skip, decide(state, .automatic, std.math.maxInt(i64) - 1));
}

test "the process pause is shared and cleared by a success" {
    defer clear();
    pause(0, null);
    try testing.expect(current().paused);
    clear();
    try testing.expectEqual(State{}, current());
}
