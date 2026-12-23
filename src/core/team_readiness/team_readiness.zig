//! Decides what fx knows about each Vercel team of an fx login before the
//! person picks one, which row the team list offers, and what a pick does.
//!
//! The team list (`/v2/teams`) can mark a team `limited`: the login has not
//! signed in to it, for example through the team's SAML single sign-on. fx
//! asks AI Gateway for every other team's model list when the list loads,
//! and the answers decide each row. Only a lasting answer refuses a team; a
//! passing failure is asked again within a cap. A team that needs a sign-in
//! is never refused: picking it starts Vercel's step-up sign-in for that
//! team.
//!
//! The module performs no I/O, reads no clock, never allocates, and imports
//! only the standard library. Its callers carry out its answers.
//! `tests/tla/team_readiness/TeamPick.tla` models it (design A, `list_check`).
const std = @import("std");

/// Requests fx sends for one team's model list before it stops asking
/// (`tests/tla/team_readiness/TeamPick.tla` RetriesBounded, MaxTries).
pub const max_tries_per_team: u8 = 2;

/// How long fx waits before it asks again after a passing failure.
pub const retry_wait_ms: u32 = 1_000;

/// Teams fx checks when the list loads. A row past the cap is checked when
/// the person picks it.
pub const max_checked_teams: usize = 16;

/// Model list requests in flight at once while the list loads.
pub const max_checks_in_flight: usize = 4;

/// How long the list waits for its checks before it opens. A team still
/// unanswered then stays `unchecked`, and a pick of it asks first.
pub const max_check_wait_ms: u32 = 4_000;

/// Why `/v2/teams` marked a team `limited`.
pub const LimitedBy = struct {
    scope: bool = false,
    mfa: bool = false,
    invalidated: bool = false,
};

/// One team as the team list describes it.
pub const Listed = struct {
    limited: bool = false,
    limited_by: LimitedBy = .{},
    saml_enforced: bool = false,
};

/// The answer to one model list request for a team.
pub const Answer = union(enum) {
    /// HTTP 200 with this many models.
    models: usize,
    /// Any other HTTP status.
    http_status: u16,
    /// No answer: the connection failed or the request timed out.
    no_answer,
};

/// Why AI Gateway will not serve a team for this login.
pub const Refusal = enum {
    /// HTTP 403.
    no_access,
    /// HTTP 401 for this team, while the login may work for others.
    login_not_accepted_here,
    /// HTTP 200 with an empty model list.
    no_models,
    /// Another 4xx status, such as 402.
    refused,
};

/// What fx knows about one team.
pub const State = union(enum) {
    /// Not asked yet: past `max_checked_teams`, or the check was cancelled.
    unchecked,
    usable,
    refused: struct { reason: Refusal, http_status: u16 },
    /// The login must sign in to this team first; `saml` says whether the
    /// team enforces SAML single sign-on.
    needs_team_sign_in: struct { saml: bool },
    /// A passing failure that lasted through every try. `http_status` is 0
    /// when there was no answer.
    busy: struct { http_status: u16 },

    /// Whether this probed row may be offered without first prompting for a
    /// team sign-in. `.unchecked` rows past `max_checked_teams` are handled
    /// after probed and saved rows in `defaultIndex`.
    fn probedOfferable(self: State) bool {
        return switch (self) {
            .usable, .busy => true,
            .unchecked, .refused, .needs_team_sign_in => false,
        };
    }
};

/// The state a team starts in, from the team list alone. A `limited` team
/// needs a sign-in and gets no request; every other team is asked.
pub fn fromList(listed: Listed) State {
    if (!listed.limited) return .unchecked;
    return .{ .needs_team_sign_in = .{ .saml = listed.saml_enforced } };
}

/// What fx does after one answer.
pub const Next = union(enum) {
    settled: State,
    /// Ask again after this many milliseconds.
    retry_after_ms: u32,
};

/// Turns the answer to request number `tries_before + 1` into a state, or a
/// retry while a passing failure has tries left
/// (`tests/tla/team_readiness/TeamPick.tla` PassingNeverRefused, RetriesBounded).
pub fn afterAnswer(tries_before: u8, answer: Answer) Next {
    const passing_status: u16 = switch (answer) {
        .models => |count| return .{ .settled = if (count > 0)
            .usable
        else
            .{ .refused = .{ .reason = .no_models, .http_status = 200 } } },
        .no_answer => 0,
        .http_status => |status| switch (status) {
            401 => return refusedWith(.login_not_accepted_here, status),
            403 => return refusedWith(.no_access, status),
            429, 500...599 => status,
            else => return refusedWith(.refused, status),
        },
    };
    if (tries_before + 1 < max_tries_per_team) return .{ .retry_after_ms = retry_wait_ms };
    return .{ .settled = .{ .busy = .{ .http_status = passing_status } } };
}

fn refusedWith(reason: Refusal, status: u16) Next {
    return .{ .settled = .{ .refused = .{ .reason = reason, .http_status = status } } };
}

/// Whether AI Gateway refused the login itself: every team fx asked about
/// answered 401. A 401 for one team while another team is served or still
/// open is that team's refusal (`tests/tla/team_readiness/TeamPick.tla` TeamLevel401NotLogin).
/// `rows` is a slice whose items have a `state: State` field.
pub fn loginRefusedEverywhere(rows: anytype) bool {
    var asked: usize = 0;
    for (rows) |row| switch (row.state) {
        .needs_team_sign_in => {},
        .refused => |refused| {
            if (refused.reason != .login_not_accepted_here) return false;
            asked += 1;
        },
        .unchecked, .usable, .busy => return false,
    };
    return asked > 0;
}

/// The row the list offers: the saved team when probed usable/busy or
/// `.unchecked`, else the first `.usable`, else the first `.busy`, else the
/// saved or first `.needs_team_sign_in`, else the first `.unchecked` (ahead of
/// a `.refused` saved row, preserving `TeamPick.tla` NeverDefaultKnownRefused),
/// else the saved team, else `0` (`tests/tla/team_readiness/TeamPick.tla`
/// NeverDefaultKnownRefused, KnowableDefaultNotRefused). `rows` is a slice
/// whose items have a `state: State` field.
pub fn defaultIndex(rows: anytype, saved: ?usize) usize {
    if (saved) |index| {
        if (index < rows.len and (rows[index].state.probedOfferable() or rows[index].state == .unchecked)) return index;
    }
    for (rows, 0..) |row, index| {
        if (row.state == .usable) return index;
    }
    for (rows, 0..) |row, index| {
        if (row.state == .busy) return index;
    }
    if (saved) |index| {
        if (index < rows.len and rows[index].state == .needs_team_sign_in) return index;
    }
    for (rows, 0..) |row, index| {
        if (row.state == .needs_team_sign_in) return index;
    }
    for (rows, 0..) |row, index| {
        if (row.state == .unchecked) return index;
    }
    if (saved) |index| {
        if (index < rows.len) return index;
    }
    return 0;
}

/// The mark a team row shows, or "" for a team fx can use or has not asked
/// about. The TUI team column and `fx teams` show the same marks.
pub fn rowMark(state: State) []const u8 {
    return switch (state) {
        .usable, .unchecked => "",
        .busy => "AI Gateway busy",
        .needs_team_sign_in => |needs| if (needs.saml) "needs SSO sign-in" else "needs sign-in",
        .refused => |refused| switch (refused.reason) {
            .no_access => "no access",
            .login_not_accepted_here => "no access (HTTP 401)",
            .no_models => "no models",
            .refused => "refused by AI Gateway",
        },
    };
}

/// What a pick of a row does.
pub const PickPlan = enum {
    /// Switch now, with the model list fx already has.
    switch_now,
    /// Switch, and warn that AI Gateway did not answer for the team.
    switch_with_warning,
    /// Ask AI Gateway about the team first.
    check_first,
    /// Say why the team cannot be used, and keep the list open.
    show_refusal,
    /// Start Vercel's step-up sign-in for the team, and wait for it.
    sign_in_to_team,
};

pub fn pickPlan(state: State) PickPlan {
    return switch (state) {
        .usable => .switch_now,
        .busy => .switch_with_warning,
        .unchecked => .check_first,
        .refused => .show_refusal,
        .needs_team_sign_in => .sign_in_to_team,
    };
}

/// What fx does when a sign-in of a new fx login finishes: a team sign-in
/// (`afterTeamSignIn`) or `fx login vercel` (`afterSignIn`).
const SignInPlan = enum {
    /// Save the new login and select the team.
    select,
    /// Save the new login and select the team, with the warning that AI
    /// Gateway did not answer for it.
    select_with_warning,
    /// Keep the old login: the team still needs a sign-in for the new one.
    keep_old_still_limited,
    /// Keep the old login: AI Gateway refuses the team for the new one.
    keep_old_refused,
    /// Keep the old login: the new login's team list has no such team, for
    /// example because the browser signed in to another Vercel account.
    keep_old_team_missing,
    /// Keep the old login: AI Gateway did not answer the check of the team,
    /// or fx could not read its answer, so the check did not pass. Only
    /// `afterSignIn` plans it; a team sign-in saves such a login with a
    /// warning instead.
    keep_old_not_checked,
};

/// Decides from the target team's state with the new login, or null when
/// the new login's team list does not have the team
/// (`tests/tla/team_readiness/TeamPick.tla` SsoSuccessSelectsTeam, OldLoginKeptOnFailedSso).
pub fn afterTeamSignIn(target_with_new_login: ?State) SignInPlan {
    const state = target_with_new_login orelse return .keep_old_team_missing;
    return switch (state) {
        .usable => .select,
        .busy, .unchecked => .select_with_warning,
        .needs_team_sign_in => .keep_old_still_limited,
        .refused => .keep_old_refused,
    };
}

/// What fx does when any sign-in of a new fx login finishes, before it saves
/// the login: `fx login vercel`, the TUI's sign-in, or a team sign-in.
/// `had_login` says an fx login is saved now. `target_with_new_login` is the
/// state, with the new login, of the team the new login would be saved
/// with, or null when the new login has no such team. A new login replaces a
/// saved one only when its check passes: AI Gateway serves that team. With no
/// saved login nothing is lost, so the new one is saved and fx needs no check
/// (`tests/tla/team_readiness/TeamPick.tla` RefusedTeamNeverReplacesLogin).
pub fn afterSignIn(had_login: bool, target_with_new_login: ?State) SignInPlan {
    if (!had_login) return .select;
    const state = target_with_new_login orelse return .keep_old_team_missing;
    return switch (state) {
        .usable => .select,
        .busy, .unchecked => .keep_old_not_checked,
        .needs_team_sign_in => .keep_old_still_limited,
        .refused => .keep_old_refused,
    };
}

/// Whether a sign-in's plan saves the new login. Every other plan
/// keeps the old login and revokes the new one.
pub fn savesNewLogin(plan: SignInPlan) bool {
    return switch (plan) {
        .select, .select_with_warning => true,
        .keep_old_still_limited, .keep_old_refused, .keep_old_team_missing, .keep_old_not_checked => false,
    };
}

/// Whether a team the old login could use is lost with the new one. A SAML
/// grant belongs to one login, so a step-up for one team can lose another
/// (`tests/tla/team_readiness/TeamPick.tla` SwapLossTold). `with_new_login` is null when the new
/// login's team list no longer has the team.
fn lostWithNewLogin(with_old_login: State, with_new_login: ?State) bool {
    if (with_old_login != .usable) return false;
    const now = with_new_login orelse return true;
    return now == .refused or now == .needs_team_sign_in;
}

/// Like `lostWithNewLogin`, except when `skip_missing` is true (such as when
/// the new login's team list was truncated), a team absent from the new list
/// (`with_new_login == null`) is treated as unknown rather than lost.
pub fn lostWithNewLoginTruncated(with_old_login: State, with_new_login: ?State, skip_missing: bool) bool {
    if (skip_missing and with_new_login == null) return false;
    return lostWithNewLogin(with_old_login, with_new_login);
}

test "the team list alone decides which teams need a sign-in and get no request" {
    try std.testing.expectEqual(State.unchecked, fromList(.{}));
    try std.testing.expectEqualDeep(
        State{ .needs_team_sign_in = .{ .saml = true } },
        fromList(.{ .limited = true, .limited_by = .{ .scope = true }, .saml_enforced = true }),
    );
    try std.testing.expectEqualDeep(
        State{ .needs_team_sign_in = .{ .saml = false } },
        fromList(.{ .limited = true, .limited_by = .{ .mfa = true } }),
    );
    // SAML on a team the login is signed in to is not a limit.
    try std.testing.expectEqual(State.unchecked, fromList(.{ .saml_enforced = true }));
}

test "only a lasting answer refuses a team, and a passing failure is asked again within the cap" {
    const cases = [_]struct { tries_before: u8, answer: Answer, want: Next }{
        .{ .tries_before = 0, .answer = .{ .models = 270 }, .want = .{ .settled = .usable } },
        .{ .tries_before = 0, .answer = .{ .models = 0 }, .want = .{ .settled = .{ .refused = .{ .reason = .no_models, .http_status = 200 } } } },
        .{ .tries_before = 0, .answer = .{ .http_status = 401 }, .want = .{ .settled = .{ .refused = .{ .reason = .login_not_accepted_here, .http_status = 401 } } } },
        .{ .tries_before = 0, .answer = .{ .http_status = 403 }, .want = .{ .settled = .{ .refused = .{ .reason = .no_access, .http_status = 403 } } } },
        .{ .tries_before = 0, .answer = .{ .http_status = 402 }, .want = .{ .settled = .{ .refused = .{ .reason = .refused, .http_status = 402 } } } },
        .{ .tries_before = 0, .answer = .{ .http_status = 429 }, .want = .{ .retry_after_ms = retry_wait_ms } },
        .{ .tries_before = 0, .answer = .{ .http_status = 503 }, .want = .{ .retry_after_ms = retry_wait_ms } },
        .{ .tries_before = 0, .answer = .no_answer, .want = .{ .retry_after_ms = retry_wait_ms } },
        .{ .tries_before = 1, .answer = .{ .http_status = 429 }, .want = .{ .settled = .{ .busy = .{ .http_status = 429 } } } },
        .{ .tries_before = 1, .answer = .{ .http_status = 503 }, .want = .{ .settled = .{ .busy = .{ .http_status = 503 } } } },
        .{ .tries_before = 1, .answer = .no_answer, .want = .{ .settled = .{ .busy = .{ .http_status = 0 } } } },
        .{ .tries_before = 1, .answer = .{ .models = 3 }, .want = .{ .settled = .usable } },
    };
    for (cases) |case| try std.testing.expectEqualDeep(case.want, afterAnswer(case.tries_before, case.answer));
}

test "no answer sequence asks a team more than max_tries_per_team times" {
    const answers = [_]Answer{ .{ .http_status = 429 }, .{ .http_status = 500 }, .{ .http_status = 599 }, .no_answer };
    for (answers) |first| for (answers) |second| for (answers) |third| {
        var tries: u8 = 0;
        const sequence = [_]Answer{ first, second, third };
        for (sequence) |answer| {
            const next = afterAnswer(tries, answer);
            tries += 1;
            if (next == .settled) break;
        }
        try std.testing.expect(tries <= max_tries_per_team);
    };
}

/// A team row for the tests: the decisions read only its `state`.
const TestRow = struct { state: State };

fn testRows(comptime states: []const State) [states.len]TestRow {
    var rows: [states.len]TestRow = undefined;
    for (states, 0..) |state, index| rows[index] = .{ .state = state };
    return rows;
}

test "a 401 on one team is that team's refusal; a 401 on every asked team is the login's" {
    const refused_401: State = .{ .refused = .{ .reason = .login_not_accepted_here, .http_status = 401 } };
    const sso: State = .{ .needs_team_sign_in = .{ .saml = true } };
    try std.testing.expect(loginRefusedEverywhere(&testRows(&.{ refused_401, refused_401, sso })));
    try std.testing.expect(!loginRefusedEverywhere(&testRows(&.{ refused_401, .usable })));
    try std.testing.expect(!loginRefusedEverywhere(&testRows(&.{ refused_401, .{ .busy = .{ .http_status = 503 } } })));
    try std.testing.expect(!loginRefusedEverywhere(&testRows(&.{ refused_401, .{ .refused = .{ .reason = .no_access, .http_status = 403 } } })));
    try std.testing.expect(!loginRefusedEverywhere(&testRows(&.{ refused_401, .unchecked })));
    // Teams that only need a sign-in were never asked, so they prove nothing.
    try std.testing.expect(!loginRefusedEverywhere(&testRows(&.{ sso, sso })));
    try std.testing.expect(!loginRefusedEverywhere(&testRows(&.{})));
}

test "the default row is never a team fx knows it cannot use while another row may serve" {
    const refused: State = .{ .refused = .{ .reason = .no_access, .http_status = 403 } };
    const sso: State = .{ .needs_team_sign_in = .{ .saml = true } };
    const busy: State = .{ .busy = .{ .http_status = 503 } };
    const cases = [_]struct { rows: []const TestRow, saved: ?usize, want: usize }{
        // The reported case: the saved team needs SAML sign-in, another team works.
        .{ .rows = &testRows(&.{ sso, .usable }), .saved = 0, .want = 1 },
        .{ .rows = &testRows(&.{ .usable, refused }), .saved = 1, .want = 0 },
        .{ .rows = &testRows(&.{ refused, busy }), .saved = 0, .want = 1 },
        .{ .rows = &testRows(&.{ .usable, busy }), .saved = 1, .want = 1 },
        .{ .rows = &testRows(&.{ .usable, .usable }), .saved = null, .want = 0 },
        // Only a sign-in can help: offer the team that needs it.
        .{ .rows = &testRows(&.{ refused, sso }), .saved = 0, .want = 1 },
        .{ .rows = &testRows(&.{ sso, refused, sso }), .saved = 2, .want = 2 },
        // Nothing can help: the saved row stays.
        .{ .rows = &testRows(&.{ refused, refused }), .saved = 1, .want = 1 },
        .{ .rows = &testRows(&.{ refused, refused }), .saved = 9, .want = 0 },
    };
    for (cases) |case| try std.testing.expectEqual(case.want, defaultIndex(case.rows, case.saved));
}

test "a team row shows a mark only when fx cannot use the team as it is" {
    try std.testing.expectEqualStrings("", rowMark(.usable));
    try std.testing.expectEqualStrings("", rowMark(.unchecked));
    try std.testing.expectEqualStrings("AI Gateway busy", rowMark(.{ .busy = .{ .http_status = 503 } }));
    try std.testing.expectEqualStrings("needs SSO sign-in", rowMark(.{ .needs_team_sign_in = .{ .saml = true } }));
    try std.testing.expectEqualStrings("needs sign-in", rowMark(.{ .needs_team_sign_in = .{ .saml = false } }));
    try std.testing.expectEqualStrings("no access", rowMark(.{ .refused = .{ .reason = .no_access, .http_status = 403 } }));
    try std.testing.expectEqualStrings("no access (HTTP 401)", rowMark(.{ .refused = .{ .reason = .login_not_accepted_here, .http_status = 401 } }));
    try std.testing.expectEqualStrings("no models", rowMark(.{ .refused = .{ .reason = .no_models, .http_status = 200 } }));
    try std.testing.expectEqualStrings("refused by AI Gateway", rowMark(.{ .refused = .{ .reason = .refused, .http_status = 402 } }));
}

test "every state has exactly one pick plan" {
    try std.testing.expectEqual(PickPlan.switch_now, pickPlan(.usable));
    try std.testing.expectEqual(PickPlan.switch_with_warning, pickPlan(.{ .busy = .{ .http_status = 0 } }));
    try std.testing.expectEqual(PickPlan.check_first, pickPlan(.unchecked));
    try std.testing.expectEqual(PickPlan.show_refusal, pickPlan(.{ .refused = .{ .reason = .no_models, .http_status = 200 } }));
    try std.testing.expectEqual(PickPlan.sign_in_to_team, pickPlan(.{ .needs_team_sign_in = .{ .saml = true } }));
}

test "a team sign-in replaces the login only when the new login can use the team" {
    try std.testing.expectEqual(SignInPlan.select, afterTeamSignIn(.usable));
    try std.testing.expectEqual(SignInPlan.select_with_warning, afterTeamSignIn(.{ .busy = .{ .http_status = 503 } }));
    try std.testing.expectEqual(SignInPlan.select_with_warning, afterTeamSignIn(.unchecked));
    try std.testing.expectEqual(SignInPlan.keep_old_still_limited, afterTeamSignIn(.{ .needs_team_sign_in = .{ .saml = true } }));
    try std.testing.expectEqual(SignInPlan.keep_old_refused, afterTeamSignIn(.{ .refused = .{ .reason = .no_access, .http_status = 403 } }));
    try std.testing.expectEqual(SignInPlan.keep_old_team_missing, afterTeamSignIn(null));
}

test "a new login replaces a saved one only when AI Gateway serves its team, and with none saved it is always saved" {
    const states = [_]?State{
        .usable,
        .unchecked,
        .{ .busy = .{ .http_status = 0 } },
        .{ .busy = .{ .http_status = 429 } },
        .{ .busy = .{ .http_status = 503 } },
        .{ .needs_team_sign_in = .{ .saml = false } },
        .{ .needs_team_sign_in = .{ .saml = true } },
        .{ .refused = .{ .reason = .no_access, .http_status = 403 } },
        .{ .refused = .{ .reason = .login_not_accepted_here, .http_status = 401 } },
        .{ .refused = .{ .reason = .no_models, .http_status = 200 } },
        .{ .refused = .{ .reason = .refused, .http_status = 402 } },
        null,
    };
    for (states) |state| {
        try std.testing.expectEqual(SignInPlan.select, afterSignIn(false, state));
        const served = if (state) |value| value == .usable else false;
        try std.testing.expectEqual(served, savesNewLogin(afterSignIn(true, state)));
    }
}

test "a new login whose check got no answer fx can read keeps the saved login, while a team sign-in still saves it with a warning" {
    const unanswered = [_]State{ .unchecked, .{ .busy = .{ .http_status = 0 } }, .{ .busy = .{ .http_status = 503 } } };
    for (unanswered) |state| {
        try std.testing.expect(!savesNewLogin(afterSignIn(true, state)));
        try std.testing.expectEqual(SignInPlan.select_with_warning, afterTeamSignIn(state));
    }
    for (unanswered) |state| try std.testing.expectEqual(SignInPlan.keep_old_not_checked, afterSignIn(true, state));
    try std.testing.expectEqual(SignInPlan.keep_old_refused, afterSignIn(true, .{ .refused = .{ .reason = .no_access, .http_status = 403 } }));
    try std.testing.expectEqual(SignInPlan.keep_old_still_limited, afterSignIn(true, .{ .needs_team_sign_in = .{ .saml = true } }));
    try std.testing.expectEqual(SignInPlan.keep_old_team_missing, afterSignIn(true, null));
}

test "only a plan that selects the team saves the new login" {
    try std.testing.expect(savesNewLogin(.select));
    try std.testing.expect(savesNewLogin(.select_with_warning));
    try std.testing.expect(!savesNewLogin(.keep_old_still_limited));
    try std.testing.expect(!savesNewLogin(.keep_old_refused));
    try std.testing.expect(!savesNewLogin(.keep_old_team_missing));
}

test "a team the old login could use and the new one cannot is reported as lost" {
    // Dec 3: the step-up for Internal Playground lost Vercel Labs.
    try std.testing.expect(lostWithNewLogin(.usable, .{ .needs_team_sign_in = .{ .saml = true } }));
    try std.testing.expect(lostWithNewLogin(.usable, null));
    try std.testing.expect(lostWithNewLogin(.usable, .{ .refused = .{ .reason = .login_not_accepted_here, .http_status = 401 } }));
    try std.testing.expect(!lostWithNewLogin(.usable, .usable));
    try std.testing.expect(!lostWithNewLogin(.usable, .{ .busy = .{ .http_status = 429 } }));
    try std.testing.expect(!lostWithNewLogin(.{ .needs_team_sign_in = .{ .saml = true } }, null));
}

test "lostWithNewLoginTruncated skips missing teams only when skip_missing is true" {
    try std.testing.expect(lostWithNewLoginTruncated(.usable, null, false));
    try std.testing.expect(!lostWithNewLoginTruncated(.usable, null, true));
    try std.testing.expect(lostWithNewLoginTruncated(.usable, .{ .needs_team_sign_in = .{ .saml = true } }, true));
    try std.testing.expect(lostWithNewLoginTruncated(.usable, .{ .refused = .{ .reason = .no_access, .http_status = 403 } }, true));
    try std.testing.expect(!lostWithNewLoginTruncated(.usable, .usable, true));
    try std.testing.expect(!lostWithNewLoginTruncated(.usable, .{ .busy = .{ .http_status = 503 } }, true));
}

test "defaultIndex never promotes unchecked rows past max_checked_teams over probed or saved rows" {
    const refused: State = .{ .refused = .{ .reason = .no_access, .http_status = 403 } };
    const sso: State = .{ .needs_team_sign_in = .{ .saml = true } };
    const busy: State = .{ .busy = .{ .http_status = 503 } };

    var all_refused_then_unchecked: [20]TestRow = undefined;
    for (0..max_checked_teams) |i| all_refused_then_unchecked[i] = .{ .state = refused };
    for (max_checked_teams..20) |i| all_refused_then_unchecked[i] = .{ .state = .unchecked };

    // An unprobed row beats a known-refused saved row (`NeverDefaultKnownRefused`).
    try std.testing.expectEqual(@as(usize, max_checked_teams), defaultIndex(&all_refused_then_unchecked, 3));
    // Saved unprobed row stays when no probed row is usable/busy.
    try std.testing.expectEqual(@as(usize, 18), defaultIndex(&all_refused_then_unchecked, 18));
    // With all probed rows refused and no saved or needs_team_sign_in row, fall back to first unchecked.
    try std.testing.expectEqual(@as(usize, max_checked_teams), defaultIndex(&all_refused_then_unchecked, null));

    // A probed needs_team_sign_in row beats unprobed #17.
    var with_sso = all_refused_then_unchecked;
    with_sso[5] = .{ .state = sso };
    with_sso[9] = .{ .state = sso };
    try std.testing.expectEqual(@as(usize, 5), defaultIndex(&with_sso, 2));
    try std.testing.expectEqual(@as(usize, 5), defaultIndex(&with_sso, null));
    try std.testing.expectEqual(@as(usize, 9), defaultIndex(&with_sso, 9));

    // Probed usable beats probed busy (when neither is saved), while a saved
    // unchecked row past `max_checked_teams` keeps its selection.
    var with_usable = all_refused_then_unchecked;
    with_usable[4] = .{ .state = busy };
    with_usable[7] = .{ .state = .usable };
    try std.testing.expectEqual(@as(usize, 7), defaultIndex(&with_usable, null));
    try std.testing.expectEqual(@as(usize, 18), defaultIndex(&with_usable, 18));
}
