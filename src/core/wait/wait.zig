//! A wait the person can feel: something fx waits for before it can go on.
//!
//! Each owner keeps the wait it is in: a waiting prompt the setup step that
//! holds it, and the worker its turn's start, which `/trace` shows
//! (`TurnWait`). The activity row names none of them: it says Working on
//! one clock from the prompt's Enter (`turn_clock.PromptClock`).

const std = @import("std");

pub const Name = enum {
    /// The frame, the worker's adoption, or the worker start before a turn.
    starting_turn,
    /// The start-up read of the saved sign-in from the Keychain.
    reading_keychain,
    /// A refresh of the AI Gateway sign-in.
    refreshing_sign_in,
    /// A provider switch the person started, preparing its sign-in.
    switching_provider,
    /// A team switch the person started, checking the team's sign-in and
    /// model list.
    switching_team,
    /// The Token Pass check for the request's sign-in.
    checking_token_pass,
    /// The skill refresh a prompt waits for before its first request.
    loading_skills,
    /// The reload of a changed MCP config a prompt waits for before its
    /// turn starts.
    loading_mcp_config,
};

pub const Wait = struct {
    name: Name,
    started_ms: i64,
};

/// The wait an owner is in after it notes `name` at `now_ms`: the same
/// wait keeps the time it started, and another wait starts now.
pub fn begin(current: ?Wait, name: Name, now_ms: i64) Wait {
    if (current) |wait| {
        if (wait.name == name) return wait;
    }
    return .{ .name = name, .started_ms = now_ms };
}

/// What a running turn waits for: its own start, from its begin until its
/// first step begins. Its owner keeps it under one lock.
pub const TurnWait = struct {
    own: ?Wait = null,

    /// A turn begins and waits to start.
    pub fn begin(self: *TurnWait, now_ms: i64) void {
        self.own = .{ .name = .starting_turn, .started_ms = now_ms };
    }

    /// The turn's first step begins and says the turn works, so it no
    /// longer waits to start.
    pub fn settle(self: *TurnWait) void {
        self.own = null;
    }

    /// The turn ends, or a cancel stops it: no wait until the next turn
    /// begins.
    pub fn end(self: *TurnWait) void {
        self.own = null;
    }

    /// The wait the turn is in now, or null.
    pub fn current(self: TurnWait) ?Wait {
        return self.own;
    }
};

test "a wait that goes on keeps its start, and a new one starts now" {
    const first = begin(null, .reading_keychain, 1_000);
    try std.testing.expectEqual(Wait{ .name = .reading_keychain, .started_ms = 1_000 }, first);
    try std.testing.expectEqual(first, begin(first, .reading_keychain, 4_000));
    try std.testing.expectEqual(Wait{ .name = .loading_skills, .started_ms = 4_000 }, begin(first, .loading_skills, 4_000));
}

test "a turn waits to start from its begin until its first request, and not after it ends" {
    var turn: TurnWait = .{};
    try std.testing.expectEqual(@as(?Wait, null), turn.current());
    turn.begin(1_000);
    try std.testing.expectEqual(@as(?Wait, .{ .name = .starting_turn, .started_ms = 1_000 }), turn.current());
    turn.settle();
    try std.testing.expectEqual(@as(?Wait, null), turn.current());
    turn.begin(2_000);
    turn.end();
    try std.testing.expectEqual(@as(?Wait, null), turn.current());
}
