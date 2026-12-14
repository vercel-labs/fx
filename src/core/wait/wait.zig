//! A wait the person can feel: something fx waits for before it can go on.
//!
//! Each owner publishes the wait it is in, and the activity row shows the
//! one `shown` picks, in the wait's fixed words and with its seconds. The
//! same list tells the event loop to wake the row for those seconds.

const std = @import("std");

/// How long a wait lasts before the activity row names it, so a fast
/// machine sees nothing new.
pub const wait_grace_ms: i64 = 300;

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

    /// The words the activity row shows for this wait.
    pub fn words(name: Name) []const u8 {
        return switch (name) {
            .starting_turn => "Working",
            .reading_keychain => "Reading saved sign-in",
            .refreshing_sign_in => "Refreshing sign-in",
            .switching_provider => "Switching provider",
            .switching_team => "Switching team",
            .checking_token_pass => "Checking Token Pass",
            .loading_skills => "Loading skills",
            .loading_mcp_config => "Loading MCP config",
        };
    }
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

/// The oldest of `waits`, which the activity row is about.
pub fn oldest(waits: []const ?Wait) ?Wait {
    var found: ?Wait = null;
    for (waits) |entry| {
        const wait = entry orelse continue;
        if (found == null or wait.started_ms < found.?.started_ms) found = wait;
    }
    return found;
}

/// The wait the activity row shows: the oldest one, once it has lasted
/// `wait_grace_ms`. Null while no wait has lasted that long.
pub fn shown(waits: []const ?Wait, now_ms: i64) ?Wait {
    const wait = oldest(waits) orelse return null;
    if (now_ms - wait.started_ms < wait_grace_ms) return null;
    return wait;
}

/// The beat of a shown wait's row: its bullet blinks on each one, and its
/// seconds count on every second one, so the row changes only then.
pub const row_edge_ms: i64 = 500;

/// When the activity row for `waits` next looks different after `now_ms`:
/// when the oldest wait's grace ends, then on each `row_edge_ms` of its
/// clock. Null with no wait.
pub fn nextChangeMs(waits: []const ?Wait, now_ms: i64) ?i64 {
    const wait = oldest(waits) orelse return null;
    const grace_end = wait.started_ms + wait_grace_ms;
    if (now_ms < grace_end) return grace_end;
    const edges_passed = @divFloor(now_ms - wait.started_ms, row_edge_ms);
    return wait.started_ms + (edges_passed + 1) * row_edge_ms;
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

    /// The turn ends, or a cancel stops it: no wait shows until the next
    /// turn begins.
    pub fn end(self: *TurnWait) void {
        self.own = null;
    }

    /// The wait the turn shows now, or null.
    pub fn current(self: TurnWait) ?Wait {
        return self.own;
    }
};

/// The whole seconds the wait has lasted at `now_ms`.
pub fn seconds(wait: Wait, now_ms: i64) i64 {
    return @divFloor(@max(0, now_ms - wait.started_ms), std.time.ms_per_s);
}

test "the activity row shows no wait until the oldest has lasted the grace" {
    const loading_skills: Wait = .{ .name = .loading_skills, .started_ms = 10_000 };
    try std.testing.expectEqual(@as(?Wait, null), shown(&.{ loading_skills, null }, 10_000));
    try std.testing.expectEqual(@as(?Wait, null), shown(&.{ loading_skills, null }, 10_000 + wait_grace_ms - 1));
    try std.testing.expectEqual(@as(?Wait, loading_skills), shown(&.{ loading_skills, null }, 10_000 + wait_grace_ms));
    try std.testing.expectEqual(@as(?Wait, null), shown(&.{ null, null }, 50_000));
    try std.testing.expectEqual(@as(?Wait, null), shown(&.{}, 50_000));
    // A clock that moved back counts as no wait yet.
    try std.testing.expectEqual(@as(?Wait, null), shown(&.{loading_skills}, 9_000));
}

test "the activity row shows the oldest wait, wherever it is in the list" {
    const older: Wait = .{ .name = .refreshing_sign_in, .started_ms = 1_000 };
    const newer: Wait = .{ .name = .loading_skills, .started_ms = 2_000 };
    try std.testing.expectEqual(@as(?Wait, older), shown(&.{ newer, older }, 5_000));
    try std.testing.expectEqual(@as(?Wait, older), shown(&.{ older, null, newer }, 5_000));
    // Once the oldest has lasted the grace, it shows, even while the newer one has not.
    try std.testing.expectEqual(@as(?Wait, older), shown(&.{ older, newer }, 2_000 + wait_grace_ms - 1));
}

test "a wait counts whole seconds from its start" {
    const wait: Wait = .{ .name = .starting_turn, .started_ms = 1_000 };
    try std.testing.expectEqual(@as(i64, 0), seconds(wait, 1_999));
    try std.testing.expectEqual(@as(i64, 1), seconds(wait, 2_000));
    try std.testing.expectEqual(@as(i64, 61), seconds(wait, 62_500));
    try std.testing.expectEqual(@as(i64, 0), seconds(wait, 500));
}

test "a wait that goes on keeps its start, and a new one starts now" {
    const first = begin(null, .reading_keychain, 1_000);
    try std.testing.expectEqual(Wait{ .name = .reading_keychain, .started_ms = 1_000 }, first);
    try std.testing.expectEqual(first, begin(first, .reading_keychain, 4_000));
    try std.testing.expectEqual(Wait{ .name = .loading_skills, .started_ms = 4_000 }, begin(first, .loading_skills, 4_000));
}

test "every wait has fixed words in sentence case" {
    for (std.enums.values(Name)) |name| {
        const words = name.words();
        try std.testing.expect(words.len > 0);
        try std.testing.expect(std.ascii.isUpper(words[0]));
        try std.testing.expect(words[words.len - 1] != '.');
    }
    try std.testing.expectEqualStrings("Loading skills", Name.loading_skills.words());
    try std.testing.expectEqualStrings("Reading saved sign-in", Name.reading_keychain.words());
    try std.testing.expectEqualStrings("Refreshing sign-in", Name.refreshing_sign_in.words());
    try std.testing.expectEqualStrings("Checking Token Pass", Name.checking_token_pass.words());
    try std.testing.expectEqualStrings("Loading MCP config", Name.loading_mcp_config.words());
    try std.testing.expectEqualStrings("Working", Name.starting_turn.words());
    try std.testing.expectEqualStrings("Switching provider", Name.switching_provider.words());
    try std.testing.expectEqualStrings("Switching team", Name.switching_team.words());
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

test "a wait row next changes when its grace ends, then at each blink edge" {
    const skills: Wait = .{ .name = .loading_skills, .started_ms = 10_000 };
    try std.testing.expectEqual(@as(?i64, null), nextChangeMs(&.{ null, null }, 10_000));
    try std.testing.expectEqual(@as(?i64, 10_000 + wait_grace_ms), nextChangeMs(&.{ skills, null }, 10_000));
    try std.testing.expectEqual(@as(?i64, 10_000 + wait_grace_ms), nextChangeMs(&.{ skills, null }, 10_000 + wait_grace_ms - 1));
    // Once shown, its bullet and its seconds change only on the blink's beat.
    try std.testing.expectEqual(@as(?i64, 10_500), nextChangeMs(&.{skills}, 10_000 + wait_grace_ms));
    try std.testing.expectEqual(@as(?i64, 11_000), nextChangeMs(&.{skills}, 10_500));
    try std.testing.expectEqual(@as(?i64, 12_500), nextChangeMs(&.{skills}, 12_499));
    // The oldest wait decides.
    const newer: Wait = .{ .name = .refreshing_sign_in, .started_ms = 10_200 };
    try std.testing.expectEqual(@as(?i64, 11_000), nextChangeMs(&.{ newer, skills }, 10_700));
    // A clock that moved back waits for the grace from the start.
    try std.testing.expectEqual(@as(?i64, 10_000 + wait_grace_ms), nextChangeMs(&.{skills}, 9_000));
}
