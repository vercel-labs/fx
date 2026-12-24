const std = @import("std");
const input_loop_guard = @import("../shared/input_loop_guard.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const testing_listener = @import("../shared/testing_listener.zig");
const testing_event = @import("../shared/testing_event.zig");
const builtin = @import("builtin");
const auth_runtime = @import("auth_runtime.zig");
const credentials = @import("credentials.zig");
const chatgpt_session = @import("chatgpt_session.zig");
const google_session = @import("google_session.zig");
const grok_session = @import("grok_session.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const display_width = @import("../shared/display_width.zig");
const host = @import("../hosts/host.zig");
const host_target = @import("../hosts/target.zig");
const io_mod = @import("../shared/io.zig");
const login_store = @import("login_store.zig");
const oauth = @import("oauth.zig");
const oauth_session = @import("oauth_session.zig");
const oauth_transport = @import("oauth_transport.zig");
const pending_revocation = @import("pending_revocation.zig");
const poll_once = @import("../shared/poll_once.zig");
const secret = @import("secret.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");
const terminal_env = @import("../shared/terminal_env.zig");
const terminal_hangup = @import("../shared/terminal_hangup.zig");
const team_readiness = @import("../team_readiness/team_readiness.zig");
const sign_in_trace = @import("sign_in_trace.zig");
const signal_disposition = @import("../shared/signal_disposition.zig");
const token_pass_check = @import("../gateway/token_pass_check.zig");
const save_gate = @import("save_gate.zig");
const uncommitted_grant = @import("uncommitted_grant.zig");
const test_builtin_gateway = if (builtin.is_test)
    @import("../../builtins/gateway.zig")
else
    struct {};
const test_vt = if (builtin.is_test)
    @import("../terminal/engine.zig")
else
    struct {};

const Allocator = std.mem.Allocator;
const teams_endpoint = "https://api.vercel.com/v2/teams";
/// Teams requested per `/v2/teams` page.
const teams_page_limit: usize = 100;
/// A team list page returns full team objects, so it can far exceed the
/// OAuth transport's default response limit.
const teams_response_max_bytes: usize = 8 * 1024 * 1024;
/// The cap of a page's first request. The transport reserves and zeroes the
/// whole cap for each request, so a page asks for 1 MiB first and asks again
/// with `teams_response_max_bytes` only when its reply is larger.
const teams_page_first_max_bytes: usize = 1024 * 1024;
/// Pages of `/v2/teams` fx reads, up to `max_team_pages * teams_page_limit` (5,000) teams.
const max_team_pages: usize = 50;
/// Hard cap on total unique teams kept across all `/v2/teams` pages even if an
/// upstream server ignores `limit=100`.
const max_total_teams: usize = max_team_pages * teams_page_limit;
/// Maximum byte length accepted for a `pagination.next` cursor.
const max_team_cursor_bytes: usize = 1024;
/// Maximum byte length accepted for a team's display name before falling back
/// to its slug.
const max_team_name_bytes: usize = 4096;
/// Maximum teams probed lazily when loading the team list (`team_readiness.max_checked_teams`).
const max_probed_teams: usize = team_readiness.max_checked_teams;
/// Advisory warning shown when `/v2/teams` reached `max_team_pages` or `max_total_teams`.
pub const truncated_teams_warning: []const u8 = "Showing the first 5,000 Vercel teams; some teams may be omitted.";
/// Advisory warning shown when `/v2/teams` stopped early due to an invalid
/// cursor, a cursor loop, or a failure on page 2+.
const incomplete_teams_warning: []const u8 = "Could not load all Vercel teams; some teams may be omitted.";

const TruncationReason = enum { none, limit_reached, incomplete };

pub fn truncationWarning(reason: TruncationReason) ?[]const u8 {
    return switch (reason) {
        .none => null,
        .limit_reached => truncated_teams_warning,
        .incomplete => incomplete_teams_warning,
    };
}

fn truncationWarningFor(reason: TruncationReason, truncated: bool) ?[]const u8 {
    if (truncationWarning(reason)) |warning| return warning;
    return if (truncated) truncated_teams_warning else null;
}
const poll_wait_slice_ms: u64 = 100;
const poll_request_timeout_ms: i64 = 15_000;
const max_transient_poll_backoff_ms: u64 = 30 * std.time.ms_per_s;
const max_poll_interval_ms = std.math.maxInt(u64) / std.time.ns_per_ms;

const LoginError = error{
    ClientIdMissing,
    LoginTimedOut,
    NoSession,
    SessionChanged,
    NoRefreshToken,
    NoTeams,
    InvalidTeamSelection,
    TeamNeedsSignIn,
    FxLoginAccountChanged,
    AccountMismatchDeclined,
};

const LogoutError = error{SessionDeleteFailed};

const shared_credential_updated_notice = "Updated the saved login shared by other teams on this account.";
const unknown_account_label = "unknown";

/// Formats the cross-account SSO mismatch diagnostic shared by TUI, CLI, and
/// ACP (`RULES.md` R1.4, R4.6). Caller owns the returned slice and frees it
/// with `alloc`.
pub fn formatSsoAccountMismatch(
    alloc: Allocator,
    expected_account_id: []const u8,
    actual_account_id: []const u8,
) Allocator.Error![]u8 {
    return alloc.print(
        "SSO sign-in returned account \"{f}\", which does not match your current account \"{f}\".",
        .{
            text_utils.terminalSafe(actual_account_id),
            text_utils.terminalSafe(expected_account_id),
        },
    );
}

/// An uncommitted SSO sign-in whose returned account did not match the caller's
/// expected account. Callers resolve it via `SignInRuntime.confirmSsoAccountMismatch`
/// or `SignInRuntime.declineSsoAccountMismatch`.
pub const PendingAccountMismatch = struct {
    selection: TeamSelection,
    expected_account_id: []u8,
    actual_account_id: ?[]u8,

    pub fn deinit(self: *PendingAccountMismatch, alloc: Allocator) void {
        self.selection.deinit(alloc);
        alloc.free(self.expected_account_id);
        if (self.actual_account_id) |value| alloc.free(value);
        self.* = undefined;
    }

    pub fn actualDisplay(self: *const PendingAccountMismatch) []const u8 {
        return self.actual_account_id orelse unknown_account_label;
    }
};

pub const remote_revocation_warning = "Warning: signed out locally, but the remote session could not be revoked.";
/// `remote_revocation_warning`, when the session's tokens are kept and fx
/// revokes them later (`pending_revocation`).
pub const remote_revocation_retry_warning = remote_revocation_warning ++ " " ++ pending_revocation.retry_later ++ ".";

pub const LogoutResult = struct {
    session_deleted: bool = false,
    local_durability_failed: bool = false,
    remote_revocation_failed: bool = false,
    /// The unconfirmed revocation's tokens are kept, and fx revokes them later.
    retry_kept: bool = false,
};

pub const Team = struct {
    id: []u8,
    slug: []u8,
    name: []u8,
    /// What the team list says about the login's access to the team.
    listed: team_readiness.Listed = .{},
    /// What fx knows about the team; `checkTeams` fills it in.
    state: team_readiness.State = .unchecked,

    pub fn deinit(self: *Team, alloc: Allocator) void {
        alloc.free(self.id);
        alloc.free(self.slug);
        alloc.free(self.name);
        self.* = undefined;
    }

    pub fn clone(self: Team, alloc: Allocator) Allocator.Error!Team {
        var copy = try dupeTeam(alloc, self.id, self.slug, self.name, self.listed);
        copy.state = self.state;
        return copy;
    }
};

const SelectedTeam = struct {
    id: []u8,
    slug: []u8,

    pub fn deinit(self: *SelectedTeam, alloc: Allocator) void {
        alloc.free(self.id);
        alloc.free(self.slug);
        self.* = undefined;
    }
};

fn selectionMatchesTeam(session: oauth_session.Session, selected: Team) bool {
    if (session.team_id) |id| return std.mem.eql(u8, id, selected.id);
    if (session.team_slug) |slug| return std.mem.eql(u8, slug, selected.slug);
    return false;
}

pub const TeamSelection = struct {
    session: ?oauth_session.Session = null,
    /// Wall-clock timestamp (ms) when `session` was issued or last refreshed by
    /// this selection, used to compute `validationCredential().refresh_after_ms`.
    refreshed_at_ms: ?i64 = null,
    teams: std.ArrayList(Team) = .empty,
    /// True when pagination stopped before the end (`truncation != .none`).
    truncated: bool = false,
    truncation: TruncationReason = .none,

    pub fn truncationWarning(self: TeamSelection) ?[]const u8 {
        return truncationWarningFor(self.truncation, self.truncated);
    }

    pub fn deinit(self: *TeamSelection, alloc: Allocator) void {
        if (self.session) |*session| session.deinit(alloc);
        freeTeams(alloc, &self.teams);
        self.* = .{};
    }

    pub fn take(self: *TeamSelection) TeamSelection {
        const selection = self.*;
        self.* = .{};
        return selection;
    }

    pub fn currentTeam(self: *const TeamSelection) ?[]const u8 {
        const session = self.session orelse return null;
        return session.team_id orelse session.team_slug;
    }

    /// Returns an owned candidate for authenticated Gateway validation without
    /// changing the durable session. The caller must deinitialize the result.
    pub fn validationCredential(
        self: *const TeamSelection,
        alloc: Allocator,
        selected_index: usize,
    ) !credentials.Credential {
        const session = self.session orelse return LoginError.NoSession;
        if (selected_index >= self.teams.items.len) return LoginError.InvalidTeamSelection;
        const selected = self.teams.items[selected_index];

        const is_no_team = session.team_id == null and session.team_slug == null;
        var stored_target: ?oauth_session.Session = if (!is_no_team and !selectionMatchesTeam(session, selected))
            oauth_session.loadStoredTeam(alloc, session.account_id, selected.id, selected.slug) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            }
        else
            null;
        defer if (stored_target) |*stored| stored.deinit(alloc);
        const effective = stored_target orelse session;
        const refreshed_at_ms: ?i64 = if (stored_target != null) null else self.refreshed_at_ms;

        const token = try alloc.dupe(u8, effective.access_token);
        errdefer secret.zeroAndFree(alloc, token);
        const account_id = if (effective.account_id) |value| try alloc.dupe(u8, value) else null;
        errdefer if (account_id) |value| alloc.free(value);
        const team_id = try alloc.dupe(u8, selected.id);
        errdefer alloc.free(team_id);
        const team_slug = try alloc.dupe(u8, selected.slug);
        errdefer alloc.free(team_slug);
        return .{
            .token = token,
            .source = .fx_login,
            .account_id = account_id,
            .team_id = team_id,
            .team_slug = team_slug,
            .refresh_after_ms = credentials.credentialRefreshAfterMs(effective.expires_at_ms, refreshed_at_ms),
        };
    }

    /// Refreshes `self.session` through the session mutation lock when its
    /// refresh deadline has passed (accounting for `self.refreshed_at_ms`).
    /// Returns true when `self.session` was refreshed and replaced in place,
    /// updating `self.refreshed_at_ms`. Returns `LoginError.SessionChanged` if
    /// the stored login moved or rotated outside this selection.
    pub fn refreshIfNeededWith(
        self: *TeamSelection,
        alloc: Allocator,
        transport: oauth_transport.Provider,
        binding: ?*oauth_session.RouteBinding,
    ) !bool {
        const session = self.session orelse return LoginError.NoSession;
        const now_ms = io_mod.milliTimestamp();
        if (credentials.credentialRefreshAfterMs(session.expires_at_ms, self.refreshed_at_ms) > now_ms) return false;

        var mutation = (try oauth_session.beginSessionMutationWith(alloc, session, binding)) orelse return LoginError.SessionChanged;
        defer mutation.deinit();
        var current = (try mutation.load(alloc)) orelse return LoginError.SessionChanged;
        errdefer current.deinit(alloc);
        if (!sameCredentialState(session, current)) return LoginError.SessionChanged;

        try credentials.refreshFxSession(alloc, transport, &mutation, &current);
        const refreshed_at_ms = io_mod.milliTimestamp();
        if (self.session) |*old| old.deinit(alloc);
        self.session = current;
        self.refreshed_at_ms = refreshed_at_ms;
        return true;
    }

    pub fn select(self: *const TeamSelection, alloc: Allocator, selected_index: usize) !SelectedTeam {
        return self.selectWith(alloc, selected_index, null);
    }

    pub fn selectWith(
        self: *const TeamSelection,
        alloc: Allocator,
        selected_index: usize,
        binding: ?*oauth_session.RouteBinding,
    ) !SelectedTeam {
        const session = self.session orelse return LoginError.NoSession;
        if (selected_index >= self.teams.items.len) return LoginError.InvalidTeamSelection;
        const selected = self.teams.items[selected_index];

        const selected_team_id = try alloc.dupe(u8, selected.id);
        errdefer alloc.free(selected_team_id);
        const selected_team_slug = try alloc.dupe(u8, selected.slug);
        errdefer alloc.free(selected_team_slug);

        const is_no_team = session.team_id == null and session.team_slug == null;
        const same_team = selectionMatchesTeam(session, selected);
        var switch_to_stored = false;
        var is_isolated_grant = false;
        {
            // The pick changes the login this list came from, by its own key.
            var mutation = (try oauth_session.beginSessionMutationWith(alloc, session, binding)) orelse return LoginError.SessionChanged;
            defer mutation.deinit();
            var current = (try mutation.load(alloc)) orelse return LoginError.SessionChanged;
            defer current.deinit(alloc);
            if (!sameCredentialState(session, current)) return LoginError.SessionChanged;

            is_isolated_grant = if (comptime @typeInfo(oauth_session.Mutation) == .@"union") switch (mutation) {
                .key => |*km| login_store.isGrantId(km.credential.slice()) and !login_store.namesNoTeam(km.key.slice()),
                .old_record => false,
            } else false;

            if (!same_team and is_isolated_grant) {
                switch_to_stored = true;
            } else if (!same_team and !is_no_team) {
                if (try oauth_session.loadStoredTeam(alloc, session.account_id, selected.id, selected.slug)) |stored_val| {
                    var stored = stored_val;
                    stored.deinit(alloc);
                    switch_to_stored = true;
                }
            }

            if (!switch_to_stored) {
                if (current.team_id) |value| alloc.free(value);
                if (current.team_slug) |value| alloc.free(value);
                current.team_id = selected_team_id;
                current.team_slug = selected_team_slug;
                defer {
                    current.team_id = null;
                    current.team_slug = null;
                }
                try mutation.save(alloc, current);
                auth_runtime.resetRequestPathCredentialVerification();
            }
        }

        if (switch_to_stored) {
            const switched = try oauth_session.switchToStoredTeamWith(
                alloc,
                session.account_id,
                selected.id,
                selected.slug,
                binding,
            );
            if (!switched) {
                if (is_isolated_grant) {
                    return if (comptime host_target.is_wasm) error.TeamSignInUnavailable else LoginError.TeamNeedsSignIn;
                }
                return LoginError.SessionChanged;
            }
            auth_runtime.resetRequestPathCredentialVerification();
        }
        return .{
            .id = selected_team_id,
            .slug = selected_team_slug,
        };
    }
};

/// Asks AI Gateway for one team's model list with `credential`, and says
/// what it answered. The context must outlive every `checkTeams` call.
pub const TeamChecker = struct {
    context: ?*anyopaque = null,
    check_fn: *const fn (
        ?*anyopaque,
        Allocator,
        credentials.Credential,
        *std.atomic.Value(bool),
    ) Allocator.Error!team_readiness.Answer,

    pub fn check(
        self: TeamChecker,
        alloc: Allocator,
        credential: credentials.Credential,
        cancel_flag: *std.atomic.Value(bool),
    ) Allocator.Error!team_readiness.Answer {
        return self.check_fn(self.context, alloc, credential, cancel_flag);
    }
};

/// One team's check: its requests, retried as `team_readiness` says.
const TeamCheckJob = struct {
    alloc: Allocator,
    checker: TeamChecker,
    credential: credentials.Credential,
    cancel_flag: *std.atomic.Value(bool),
    tries: u8 = 0,
    state: team_readiness.State = .unchecked,
    failure: ?Allocator.Error = null,

    fn run(self: *TeamCheckJob) void {
        while (!self.cancel_flag.load(.acquire)) {
            const answer = self.checker.check(self.alloc, self.credential, self.cancel_flag) catch |err| {
                self.failure = err;
                return;
            };
            if (self.cancel_flag.load(.acquire)) return;
            const next = team_readiness.afterAnswer(self.tries, answer);
            self.tries += 1;
            switch (next) {
                .settled => |state| {
                    self.state = state;
                    return;
                },
                .retry_after_ms => |wait_ms| sleepUnlessCancelled(self.cancel_flag, wait_ms),
            }
        }
    }
};

/// Sleeps `wait_ms` in short steps, so a cancel ends the wait at once.
fn sleepUnlessCancelled(cancel_flag: *const std.atomic.Value(bool), wait_ms: u32) void {
    const step_ms: u32 = 50;
    var waited_ms: u32 = 0;
    while (waited_ms < wait_ms and !cancel_flag.load(.acquire)) : (waited_ms += step_ms) {
        io_mod.sleep(@as(u64, step_ms) * std.time.ns_per_ms);
    }
}

/// Checks each team of `selection` that the list does not mark limited, up
/// to `team_readiness.max_checked_teams`, with `max_checks_in_flight` at
/// once, and stores what fx learned in each team's `state`. A cancel, or
/// `team_readiness.max_check_wait_ms` without every answer, leaves the teams
/// not yet answered `unchecked`.
pub fn checkTeams(
    alloc: Allocator,
    selection: *TeamSelection,
    checker: TeamChecker,
    cancel_flag: *std.atomic.Value(bool),
) Allocator.Error!void {
    return checkTeamsWithin(alloc, selection, checker, cancel_flag, team_readiness.max_check_wait_ms);
}

/// Stops the checks when the caller cancels or `limit_ms` passes, through
/// the flag every check request watches.
const CheckDeadline = struct {
    outer: *const std.atomic.Value(bool),
    limit_ms: u32,
    stop: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    reached: bool = false,

    fn watch(self: *CheckDeadline) void {
        const step_ms: u32 = 25;
        var waited_ms: u32 = 0;
        while (!self.done.load(.acquire)) : (waited_ms += step_ms) {
            if (self.outer.load(.acquire)) break;
            if (waited_ms >= self.limit_ms) {
                self.reached = true;
                break;
            }
            io_mod.sleep(@as(u64, step_ms) * std.time.ns_per_ms);
        }
        self.stop.store(true, .release);
    }
};

fn checkTeamsWithin(
    alloc: Allocator,
    selection: *TeamSelection,
    checker: TeamChecker,
    cancel_flag: *std.atomic.Value(bool),
    limit_ms: u32,
) Allocator.Error!void {
    var deadline: CheckDeadline = .{ .outer = cancel_flag, .limit_ms = limit_ms };
    // Without a thread to spare, only the caller's cancel stops the checks.
    var watcher = io_mod.getIo().concurrent(CheckDeadline.watch, .{&deadline}) catch null;
    const stop_flag = if (watcher != null) &deadline.stop else cancel_flag;
    defer if (watcher) |*future| {
        deadline.done.store(true, .release);
        future.await(io_mod.getIo());
    };
    try checkTeamsUntil(alloc, selection, checker, stop_flag);
    deadline.done.store(true, .release);
    if (watcher) |*future| {
        future.await(io_mod.getIo());
        watcher = null;
    }
    if (deadline.reached) {
        var unchecked: usize = 0;
        for (selection.teams.items) |team| {
            if (team.state == .unchecked) unchecked += 1;
        }
        debug_trace.logf("auth", "team checks stopped reason=time_limit limit_ms={d} unchecked={d}", .{ limit_ms, unchecked });
        sign_in_trace.record(.team_check, true, "outcome=time_limit limit_ms={d} unchecked={d}", .{ limit_ms, unchecked });
    }
}

fn checkTeamsUntil(
    alloc: Allocator,
    selection: *TeamSelection,
    checker: TeamChecker,
    cancel_flag: *std.atomic.Value(bool),
) Allocator.Error!void {
    const session = selection.session orelse return;
    var checkable: std.ArrayList(usize) = .empty;
    defer checkable.deinit(alloc);
    for (selection.teams.items, 0..) |team, index| {
        if (team.state != .unchecked) {
            // The list already says why a team needs a sign-in. A team that
            // `checkOneTeam` answered has its own record, with its tries.
            if (team.state == .needs_team_sign_in) traceTeamCheck(index, team, 0);
            continue;
        }
        if (checkable.items.len == max_probed_teams) continue;
        try checkable.append(alloc, index);
    }
    var start: usize = 0;
    while (start < checkable.items.len and !cancel_flag.load(.acquire)) {
        const batch = checkable.items[start..@min(start + team_readiness.max_checks_in_flight, checkable.items.len)];
        try checkTeamBatch(alloc, selection, session.access_token, batch, checker, cancel_flag);
        start += batch.len;
    }
}

/// Checks the team at `index` on this thread, unless the list already says
/// it needs a sign-in. A cancel leaves it `unchecked`.
fn checkOneTeam(
    alloc: Allocator,
    selection: *TeamSelection,
    index: usize,
    checker: TeamChecker,
    cancel_flag: *std.atomic.Value(bool),
) Allocator.Error!void {
    const session = selection.session orelse return;
    const team = &selection.teams.items[index];
    if (team.state != .unchecked) return;
    var job: TeamCheckJob = .{
        .alloc = alloc,
        .checker = checker,
        // Borrowed: the token and the team outlive the check.
        .credential = .{ .token = @constCast(session.access_token), .source = .fx_login, .team_id = team.id, .team_slug = team.slug },
        .cancel_flag = cancel_flag,
    };
    job.run();
    if (job.failure) |err| return err;
    team.state = job.state;
    traceTeamCheck(index, team.*, job.tries);
}

fn checkTeamBatch(
    alloc: Allocator,
    selection: *TeamSelection,
    access_token: []const u8,
    batch: []const usize,
    checker: TeamChecker,
    cancel_flag: *std.atomic.Value(bool),
) Allocator.Error!void {
    var jobs: [team_readiness.max_checks_in_flight]TeamCheckJob = undefined;
    var futures: [team_readiness.max_checks_in_flight]?std.Io.Future(void) = @splat(null);
    for (batch, 0..) |team_index, slot| {
        const team = selection.teams.items[team_index];
        jobs[slot] = .{
            .alloc = alloc,
            .checker = checker,
            // Borrowed: the token and the team outlive the batch.
            .credential = .{ .token = @constCast(access_token), .source = .fx_login, .team_id = team.id, .team_slug = team.slug },
            .cancel_flag = cancel_flag,
        };
        futures[slot] = io_mod.getIo().concurrent(TeamCheckJob.run, .{&jobs[slot]}) catch null;
        // Without a thread to spare, the check runs here.
        if (futures[slot] == null) jobs[slot].run();
    }
    // Every job of the batch lives in this frame, so all of them finish
    // before any failure returns (RULES.md R3.9).
    for (futures[0..batch.len]) |*slot_future| {
        if (slot_future.*) |*future| future.await(io_mod.getIo());
        slot_future.* = null;
    }
    for (jobs[0..batch.len]) |job| {
        if (job.failure) |err| return err;
    }
    for (batch, 0..) |team_index, slot| {
        const team = &selection.teams.items[team_index];
        team.state = jobs[slot].state;
        traceTeamCheck(team_index, team.*, jobs[slot].tries);
    }
}

/// The warning when fx switched to a team that AI Gateway did not answer
/// for. `http_status` 0 means fx could not reach AI Gateway. The team list
/// and `fx teams` share it. The team's name comes from Vercel, so it is
/// written terminal-safe. The caller owns the returned text.
pub fn teamUnansweredText(alloc: Allocator, team_label: []const u8, http_status: u16) Allocator.Error![]u8 {
    if (http_status == 0) {
        return alloc.print("fx could not reach AI Gateway to check {f}. fx switched to it; check your network connection if your next prompt fails.", .{text_utils.terminalSafe(team_label)});
    }
    return alloc.print("AI Gateway did not answer for {f} (HTTP {d}). fx switched to it and retries on your next prompt.", .{ text_utils.terminalSafe(team_label), http_status });
}

/// Why fx kept the team and the provider when a team pick must also switch
/// to AI Gateway and AI Gateway did not answer. `http_status` 0 means fx
/// could not reach AI Gateway. The team list and `fx teams` share it. The
/// caller owns the returned text.
pub fn teamUnansweredSwitchText(alloc: Allocator, team_label: []const u8, http_status: u16) Allocator.Error![]u8 {
    if (http_status == 0) {
        return alloc.print("fx could not reach AI Gateway to check {f}, so it did not switch to AI Gateway. Check your network connection or firewall. The current team and provider are unchanged.", .{text_utils.terminalSafe(team_label)});
    }
    return alloc.print("AI Gateway did not answer for {f} (HTTP {d}), so fx did not switch to AI Gateway. Try again in a moment. The current team and provider are unchanged.", .{ text_utils.terminalSafe(team_label), http_status });
}

test "a team AI Gateway did not answer for gets the same words with and without an HTTP status" {
    const alloc = std.testing.allocator;
    const Case = struct { switched: bool, status: u16, want: []const u8 };
    for ([_]Case{
        .{ .switched = true, .status = 0, .want = "fx could not reach AI Gateway to check Labs. fx switched to it; check your network connection if your next prompt fails." },
        .{ .switched = true, .status = 503, .want = "AI Gateway did not answer for Labs (HTTP 503). fx switched to it and retries on your next prompt." },
        .{ .switched = false, .status = 0, .want = "fx could not reach AI Gateway to check Labs, so it did not switch to AI Gateway. Check your network connection or firewall. The current team and provider are unchanged." },
        .{ .switched = false, .status = 429, .want = "AI Gateway did not answer for Labs (HTTP 429), so fx did not switch to AI Gateway. Try again in a moment. The current team and provider are unchanged." },
    }) |case| {
        const text = if (case.switched) try teamUnansweredText(alloc, "Labs", case.status) else try teamUnansweredSwitchText(alloc, "Labs", case.status);
        defer alloc.free(text);
        try std.testing.expectEqualStrings(case.want, text);
    }
}

test "a team AI Gateway did not answer for has its name drawn as text" {
    const alloc = std.testing.allocator;
    const name = "Labs\x1b]0;t\x07\u{009b}31m\u{202e}";
    for ([_]bool{ true, false }) |switched| {
        for ([_]u16{ 0, 503 }) |status| {
            const text = if (switched) try teamUnansweredText(alloc, name, status) else try teamUnansweredSwitchText(alloc, name, status);
            defer alloc.free(text);
            try std.testing.expect(std.mem.find(u8, text, "Labs\\x1b]0;t\\x07\\u{009b}31m\\u{202e}") != null);
            try expectNoRawEscapes(text);
        }
    }
}

/// Fails when `text` holds ESC, BEL, a C1 CSI, or a BiDi override as is.
fn expectNoRawEscapes(text: []const u8) !void {
    try std.testing.expect(std.mem.findScalar(u8, text, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, text, 0x07) == null);
    try std.testing.expect(std.mem.find(u8, text, "\u{009b}") == null);
    try std.testing.expect(std.mem.find(u8, text, "\u{202e}") == null);
}

test "team picker rows draw escapes in a team's name and slug as text" {
    const alloc = std.testing.allocator;
    const plain: Team = .{ .id = @constCast("team_h"), .slug = @constCast("labs\u{009b}"), .name = @constCast("Labs\x1b]0;t\x07\u{202e}") };
    var refused = plain;
    refused.state = .{ .refused = .{ .reason = .no_models, .http_status = 0 } };
    const shown = "Labs\\x1b]0;t\\x07\\u{202e} (labs\\u{009b})";

    for ([_]struct { team: Team, current: bool }{ .{ .team = plain, .current = true }, .{ .team = refused, .current = false } }) |case| {
        const row = try teamPickerRow(alloc, case.team, case.current);
        defer alloc.free(row);
        try std.testing.expect(std.mem.startsWith(u8, row, shown ++ " ("));
        try expectNoRawEscapes(row);
    }

    // The numbered list a choices file answers.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "choices.txt", .data = "1\n" });
    const choices = try tmp.dir.openFile(std.testing.io, "choices.txt", .{});
    defer choices.close(std.testing.io);
    var out_buf: [4096]u8 = undefined;
    var out = std.Io.Writer.fixed(&out_buf);
    const teams = [_]Team{ plain, refused };
    try std.testing.expectEqual(@as(usize, 0), try pickTeamFromLines(alloc, &teams, 0, choices, .{ .ctx = &out, .write = writeTeamOutputForTest }));
    try std.testing.expect(std.mem.find(u8, out.buffered(), "  1. " ++ shown ++ " (default)\n") != null);
    try expectNoRawEscapes(out.buffered());
}

/// Records each team fx cannot use as it is, with why, in the sign-in ring
/// for `/trace` (`tests/tla/team_readiness/TeamPick.tla` RefusalRecorded).
/// The record names the team by its row in the list, counted from 1, and
/// never by its id or name.
pub fn traceTeamCheck(index: usize, team: Team, tries: u8) void {
    const row = index + 1;
    switch (team.state) {
        .usable, .unchecked => {},
        .refused => |refused| recordTeamCheck("team={d} outcome=refused reason={t} http_status={d} tries={d}", .{ row, refused.reason, refused.http_status, tries }),
        .busy => |busy| recordTeamCheck("team={d} outcome=busy reason=passing http_status={d} tries={d}", .{ row, busy.http_status, tries }),
        .needs_team_sign_in => |needs| recordTeamCheck("team={d} outcome={s} reason={s} http_status=0 tries=0", .{
            row,
            if (needs.saml) "needs_sso" else "needs_sign_in",
            limitedReason(team.listed.limited_by),
        }),
    }
}

/// Writes one `traceTeamCheck` row to the sign-in ring and to the debug
/// trace, so `fx teams`, which has no `/trace`, keeps it in `FX_TRACE_LOG`.
fn recordTeamCheck(comptime fmt: []const u8, args: anytype) void {
    sign_in_trace.record(.team_check, true, fmt, args);
    debug_trace.logf("auth", "team check " ++ fmt, args);
}

fn limitedReason(limited_by: team_readiness.LimitedBy) []const u8 {
    if (limited_by.scope) return "limited_scope";
    if (limited_by.mfa) return "limited_mfa";
    if (limited_by.invalidated) return "limited_invalidated";
    return "limited";
}

pub const TeamValidationResult = enum {
    accepted,
    rejected,
    /// AI Gateway did not answer, and the caller cannot switch without its
    /// answer: nothing is saved.
    unanswered,
};

const SignInState = enum {
    idle,
    polling,
    /// The save passed its gate and writes; a cancel now is too late.
    saving,
    succeeded,
    failed,
    cancelled,
};

pub const SignInSnapshot = struct {
    state: SignInState = .idle,
    /// The flow is polling but its device code is still being requested.
    preparing: bool = false,
    verification_uri: []const u8 = "",
    verification_uri_complete: ?[]const u8 = null,
    user_code: []const u8 = "",
    accepts_manual_code: bool = false,
    /// True when an SSO sign-in returned a different account and awaits explicit
    /// confirmation via `SignInRuntime.confirmSsoAccountMismatch` or
    /// `SignInRuntime.declineSsoAccountMismatch`.
    awaiting_account_mismatch_confirmation: bool = false,
};

pub const max_manual_code_bytes: usize = 4096;

/// While a command holds bracketed paste mode for its whole run on a
/// terminal (`decision_line.OneShot.beginSpan`), what a sign-in reads from
/// stdin goes through the command's paste tracker too, so the command's end
/// finishes a paste or line the read took part of before the terminal goes
/// back. The command sets it, on the thread
/// that reads, and clears it at its end.
const StdinWatch = struct {
    ctx: *anyopaque,
    note: *const fn (*anyopaque, []const u8) void,
};
pub var stdin_watch: ?StdinWatch = null;

/// Every byte a sign-in reads from stdin, for `stdin_watch`.
pub fn noteStdinBytes(bytes: []const u8) void {
    const watch = stdin_watch orelse return;
    watch.note(watch.ctx, bytes);
}

/// `code` without bracketed paste markers, in `buffer`: a code pasted while
/// paste mode is on comes between `ESC [ 200 ~` and `ESC [ 201 ~`, which are
/// no part of it. A code longer than `buffer` is returned as is.
fn withoutPasteMarkers(buffer: []u8, code: []const u8) []const u8 {
    if (code.len > buffer.len) return code;
    var kept: usize = 0;
    var index: usize = 0;
    while (index < code.len) {
        const rest = code[index..];
        if (std.mem.startsWith(u8, rest, "\x1b[200~") or std.mem.startsWith(u8, rest, "\x1b[201~")) {
            index += 6;
            continue;
        }
        buffer[kept] = code[index];
        kept += 1;
        index += 1;
    }
    return buffer[0..kept];
}

pub const SignInCompletion = union(enum) {
    vercel: TeamSelection,
    chatgpt: chatgpt_session.Session,
    grok: grok_session.Session,
    google: google_session.Account,

    pub fn deinit(self: *SignInCompletion, alloc: Allocator) void {
        switch (self.*) {
            .vercel => |*selection| selection.deinit(alloc),
            .chatgpt => |*session| session.deinit(alloc),
            .grok => |*session| session.deinit(alloc),
            .google => |*account| account.deinit(alloc),
        }
        self.* = .{ .vercel = .{} };
    }

    pub fn take(self: *SignInCompletion) SignInCompletion {
        const completion = self.*;
        self.* = .{ .vercel = .{} };
        return completion;
    }
};

pub const SignInTransition = union(enum) {
    none,
    succeeded: SignInCompletion,
    failed: anyerror,
    cancelled,
};

/// Atomic result of `SignInRuntime.cancelOutcome`, distinguishing an active
/// cancellation from a save already past its gate or an unpolled terminal
/// `.succeeded`/`.failed` transition waiting for `pollTransition`.
pub const CancelOutcome = enum {
    cancelled,
    saving,
    pending_settlement,
    idle,
};

pub const PreparedLogin = struct {
    metadata: oauth.Metadata,
    device: oauth.DeviceAuthorization,
    client_id: []u8,

    pub fn deinit(self: *PreparedLogin, alloc: Allocator) void {
        self.metadata.deinit(alloc);
        self.device.deinit(alloc);
        alloc.free(self.client_id);
        self.* = undefined;
    }
};

const BrowserPreparedOptions = struct {
    issuer: []const u8,
    authorization_endpoint_suffix: []const u8,
    /// Ownership transfers to the returned login on success.
    token_endpoint: []u8,
    /// Ownership transfers to the returned login on success.
    verification_uri: []u8,
    client_id: []const u8,
    expires_in: i64,
};

/// Builds the device-shaped storage used by browser OAuth flows. On failure,
/// caller-owned option fields remain owned by the caller.
pub fn prepareBrowserLogin(
    alloc: Allocator,
    options: BrowserPreparedOptions,
) !PreparedLogin {
    const issuer = try alloc.dupe(u8, options.issuer);
    errdefer alloc.free(issuer);
    const authorization_endpoint = try alloc.print(
        "{s}{s}",
        .{
            std.mem.trimEnd(u8, options.issuer, "/"),
            options.authorization_endpoint_suffix,
        },
    );
    errdefer alloc.free(authorization_endpoint);
    const device_code = try alloc.dupe(u8, "");
    errdefer secret.zeroAndFree(alloc, device_code);
    const user_code = try alloc.dupe(u8, "");
    errdefer alloc.free(user_code);
    const client_id = try alloc.dupe(u8, options.client_id);
    errdefer alloc.free(client_id);

    return .{
        .metadata = .{
            .issuer = issuer,
            .device_authorization_endpoint = authorization_endpoint,
            .token_endpoint = options.token_endpoint,
        },
        .device = .{
            .device_code = device_code,
            .user_code = user_code,
            .verification_uri = options.verification_uri,
            .expires_in = options.expires_in,
            .interval = 1,
        },
        .client_id = client_id,
    };
}

const CompleteSignInFn = *const fn (
    ?*anyopaque,
    Allocator,
    oauth_transport.Provider,
    []const u8,
    []const u8,
    *oauth.TokenSet,
) anyerror!SignInCompletion;
/// Saves a sign-in's login. It passes `SaveGate.enter` under its store's
/// lock, right before it writes, and returns `error.Cancelled` when the gate
/// refuses.
const SaveSignInFn = *const fn (?*anyopaque, Allocator, SignInCompletion, SaveGate) anyerror!void;
pub const SaveGate = save_gate.SaveGate;
const FinishSignInFn = *const fn (?*anyopaque, Allocator, bool) void;
const DeinitSignInContextFn = *const fn (?*anyopaque, Allocator) void;
const SubmitManualCodeFn = *const fn (?*anyopaque, Allocator, []const u8) anyerror!void;

const SignInRuntimeDeps = struct {
    ctx: ?*anyopaque = null,
    deinit_ctx: ?DeinitSignInContextFn = null,
    oauth_transport: oauth_transport.Provider = oauth_transport.unavailable_provider,
    poll: LoginPollDeps = .{},
    complete: CompleteSignInFn = completeSignIn,
    save: SaveSignInFn = saveSignIn,
    finish: ?FinishSignInFn = null,
    submit_manual_code: ?SubmitManualCodeFn = null,
    /// A Vercel team id the sign-in page asks for, so the page requires
    /// that team's sign-in, such as its SAML single sign-on. Borrowed from
    /// `ctx`, which outlives the flow.
    device_team_id: ?[]const u8 = null,
    /// Where the attempt writes the address of its own cancel flag before
    /// its worker starts, for a `ctx` that checks it.
    cancel_slot: ?**std.atomic.Value(bool) = null,
    /// Extracts a held cross-account SSO sign-in when `complete` rejects with
    /// an account mismatch so the runtime can keep it uncommitted for
    /// confirmation.
    take_mismatch: ?*const fn (?*anyopaque) ?PendingAccountMismatch = null,
};

/// What a team sign-in needs besides the sign-in itself.
const TeamSignInOptions = struct {
    team_id: []const u8,
    /// When set, a returned session with a missing or different `account_id` is
    /// held uncommitted for explicit confirmation instead of saving at once.
    expected_account_id: ?[]const u8 = null,
    /// Checks the teams with the new login; null skips the checks.
    checker: ?TeamChecker = null,
    /// Frees `checker`'s context when the sign-in ends. Runs once, also
    /// when the sign-in does not start.
    checker_deinit: ?*const fn (?*anyopaque, Allocator) void = null,
};

/// The sign-in runtime's context during a team sign-in.
const TeamSignInContext = struct {
    team_id: []u8,
    expected_account_id: ?[]u8 = null,
    route_binding: ?*oauth_session.RouteBinding = null,
    grant_id: ?login_store.CredentialBuffer = null,
    account_mismatch: ?PendingAccountMismatch = null,
    checker: ?TeamChecker,
    checker_deinit: ?*const fn (?*anyopaque, Allocator) void,
    cancel_flag: *std.atomic.Value(bool),

    fn of(raw: ?*anyopaque) *TeamSignInContext {
        return @ptrCast(@alignCast(raw.?));
    }

    fn takeMismatch(raw: ?*anyopaque) ?PendingAccountMismatch {
        const self = of(raw);
        const pending = self.account_mismatch orelse return null;
        self.account_mismatch = null;
        return pending;
    }

    fn deinit(raw: ?*anyopaque, alloc: Allocator) void {
        const self = of(raw);
        if (self.account_mismatch) |*pending| pending.deinit(alloc);
        releaseChecker(alloc, self.checker, self.checker_deinit);
        if (self.expected_account_id) |expected| alloc.free(expected);
        alloc.free(self.team_id);
        alloc.destroy(self);
    }
};

fn releaseChecker(alloc: Allocator, checker: ?TeamChecker, checker_deinit: ?*const fn (?*anyopaque, Allocator) void) void {
    const release = checker_deinit orelse return;
    release(if (checker) |value| value.context else null, alloc);
}

/// `url` with `team_id=<team_id>` added to its query, before any fragment.
/// Vercel's device page then requires that team's sign-in. A team id is
/// letters, digits, `_`, and `-`; any other byte is an error.
fn withTeamQuery(alloc: Allocator, url: []const u8, team_id: []const u8) ![]u8 {
    if (team_id.len == 0) return error.InvalidTeamId;
    for (team_id) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') return error.InvalidTeamId;
    }
    const fragment_at = std.mem.findScalar(u8, url, '#') orelse url.len;
    const base = url[0..fragment_at];
    if (hasQueryParam(base, "team_id")) return alloc.dupe(u8, url);
    const separator: []const u8 = if (std.mem.findScalar(u8, base, '?') == null)
        "?"
    else if (std.mem.endsWith(u8, base, "?") or std.mem.endsWith(u8, base, "&"))
        ""
    else
        "&";
    return alloc.print("{s}{s}team_id={s}{s}", .{ base, separator, team_id, url[fragment_at..] });
}

fn hasQueryParam(base_without_fragment: []const u8, name: []const u8) bool {
    const query_at = std.mem.findScalar(u8, base_without_fragment, '?') orelse return false;
    var pairs = std.mem.splitScalar(u8, base_without_fragment[query_at + 1 ..], '&');
    while (pairs.next()) |pair| {
        if (std.mem.eql(u8, std.mem.sliceTo(pair, '='), name)) return true;
    }
    return false;
}

/// Points the device page of `device` at `team_id`: the page the browser
/// opens, `verification_uri_complete`, and the page the sign-in screen links
/// to, `verification_uri`. A page opened by hand without the team would
/// sign in without the team's own sign-in, so both carry it, as the link
/// that Vercel's CLI opens does (`team_id` on the complete URL).
fn addTeamToDevice(alloc: Allocator, device: *oauth.DeviceAuthorization, team_id: []const u8) !void {
    const url = try withTeamQuery(alloc, device.verification_uri_complete orelse device.verification_uri, team_id);
    errdefer alloc.free(url);
    const shown = try alloc.dupe(u8, url);
    alloc.free(device.verification_uri);
    device.verification_uri = shown;
    if (device.verification_uri_complete) |old| alloc.free(old);
    device.verification_uri_complete = url;
}

/// The tokens of a sign-in that fx dropped after a cancel or a failed
/// completion. The provider granted them, so the caller revokes them. Every
/// field is owned.
pub const DiscardedSignIn = struct {
    access_token: []u8,
    refresh_token: ?[]u8,
    /// The fx login's issuer, or empty for a subscription.
    issuer: []u8,
    client_id: []u8,

    pub fn copy(alloc: Allocator, access_token: []const u8, refresh_token: ?[]const u8, issuer: []const u8, client_id: []const u8) Allocator.Error!DiscardedSignIn {
        const access = try alloc.dupe(u8, access_token);
        errdefer secret.zeroAndFree(alloc, access);
        const refresh = if (refresh_token) |value| try alloc.dupe(u8, value) else null;
        errdefer if (refresh) |value| secret.zeroAndFree(alloc, value);
        const owned_issuer = try alloc.dupe(u8, issuer);
        errdefer alloc.free(owned_issuer);
        return .{ .access_token = access, .refresh_token = refresh, .issuer = owned_issuer, .client_id = try alloc.dupe(u8, client_id) };
    }

    /// The tokens a completion holds, or null when it holds none, such as a
    /// team sign-in that already revoked its login.
    fn ofCompletion(alloc: Allocator, completion: *const SignInCompletion) Allocator.Error!?DiscardedSignIn {
        return switch (completion.*) {
            .vercel => |selection| if (selection.session) |session|
                try copy(alloc, session.access_token, session.refresh_token, session.issuer, session.client_id)
            else
                null,
            .chatgpt => |session| try copy(alloc, session.access_token, session.refresh_token, "", ""),
            .grok => |session| try copy(alloc, session.access_token, session.refresh_token, "", ""),
            .google => |account| try copy(alloc, account.access_token, account.refresh_token, "", account.client_id),
        };
    }

    /// What `pending_revocation` keeps to revoke these tokens for `source`,
    /// or null when they cannot be revoked: every source needs the refresh
    /// token. The result borrows from `self`.
    pub fn keptTokens(self: *const DiscardedSignIn, source: pending_revocation.Source) ?pending_revocation.Tokens {
        const refresh = self.refresh_token orelse return null;
        return switch (source) {
            .fx_login => .{ .refresh_token = refresh, .access_token = self.access_token, .issuer = self.issuer, .client_id = self.client_id },
            .codex, .grok, .google => .{ .refresh_token = refresh },
            .mcp => null,
        };
    }

    pub fn deinit(self: *DiscardedSignIn, alloc: Allocator) void {
        secret.zeroAndFree(alloc, self.access_token);
        if (self.refresh_token) |value| secret.zeroAndFree(alloc, value);
        alloc.free(self.issuer);
        alloc.free(self.client_id);
        self.* = undefined;
    }
};

/// Tokens a retired sign-in attempt dropped after its provider granted them,
/// with the source that attempt signed in to, so the caller revokes them as
/// that source even after a newer sign-in started (`SignInRuntime.takeLate`).
const LateSignIn = struct {
    tokens: DiscardedSignIn,
    source: credentials.Source,
};

/// One sign-in attempt, from its start to its end, with everything its worker
/// uses: its flow, its deps and their context, its own cancel flag, and the
/// tokens it drops. The worker reaches the runtime only to publish, under the
/// runtime's mutex, while the attempt is still the current one, so a cancel
/// retires an attempt at once and never waits for its poll (R2.1).
const Attempt = struct {
    alloc: Allocator,
    deps: SignInRuntimeDeps,
    flow: ?PreparedLogin,
    poll_state: ?LoginPollState,
    /// The source the attempt signs in to, for revoking what it drops.
    source: credentials.Source,
    cancel: std.atomic.Value(bool) = .init(false),
    /// A token the poll got after the cancel (`LoginPollDeps.granted_after_cancel`).
    /// Only the worker writes it.
    granted_after_cancel: ?oauth.TokenSet = null,
    /// The tokens the attempt dropped after its provider granted them. Only
    /// the worker writes it, until the attempt ended.
    discarded: ?DiscardedSignIn = null,
    /// Whether the attempt saved its sign-in, for `deps.finish`.
    saved: bool = false,
    finish_told: bool = false,
    /// Set as the worker's last step; a cooperative attempt sets it when it
    /// ends.
    done: std.Io.Event = .unset,
    future: ?std.Io.Future(void) = null,
    /// The next attempt on `SignInRuntime.retired`.
    next: ?*Attempt = null,

    /// Any thread that frees an attempt may reap it.
    const struct_alloc = std.heap.c_allocator;

    fn create(alloc: Allocator, prepared: ?PreparedLogin, deps: SignInRuntimeDeps, poll_state: ?LoginPollState, source: credentials.Source) Allocator.Error!*Attempt {
        const attempt = try struct_alloc.create(Attempt);
        attempt.* = .{ .alloc = alloc, .deps = deps, .flow = prepared, .poll_state = poll_state, .source = source };
        attempt.deps.poll.cancel_flag = &attempt.cancel;
        attempt.deps.poll.granted_after_cancel = &attempt.granted_after_cancel;
        if (attempt.deps.cancel_slot) |slot| slot.* = &attempt.cancel;
        return attempt;
    }

    fn cancelled(self: *const Attempt) bool {
        return self.cancel.load(.seq_cst);
    }

    /// Tells `deps.finish` once how the attempt ended, outside the runtime's
    /// lock. A disconnected browser cannot turn a committed credential into a
    /// failed sign-in.
    fn tellFinish(self: *Attempt) void {
        if (self.finish_told) return;
        self.finish_told = true;
        const finish = self.deps.finish orelse return;
        finish(self.deps.ctx, self.alloc, self.saved);
    }

    /// Keeps a copy of a token set's secrets that a cancel or a failed
    /// completion dropped, for the caller to revoke. On the worker.
    fn keepDiscardedToken(self: *Attempt, token: *const oauth.TokenSet) void {
        const flow = if (self.flow) |*prepared| prepared else return;
        if (self.discarded != null or token.access_token.len == 0) return;
        self.discarded = DiscardedSignIn.copy(self.alloc, token.access_token, token.refresh_token, flow.metadata.issuer, flow.client_id) catch {
            debug_trace.logf("auth", "sign-in dropped granted tokens it did not save reason=out_of_memory", .{});
            return;
        };
        debug_trace.logf("auth", "sign-in kept granted tokens it did not save to revoke them", .{});
    }

    /// `keepDiscardedToken` for a completion, which holds the tokens once
    /// the provider's completion took them out of the token set.
    fn keepDiscardedCompletion(self: *Attempt, completion: *const SignInCompletion) void {
        if (self.discarded != null) return;
        self.discarded = DiscardedSignIn.ofCompletion(self.alloc, completion) catch {
            debug_trace.logf("auth", "sign-in dropped granted tokens after cancel reason=out_of_memory", .{});
            return;
        };
        if (self.discarded != null) debug_trace.logf("auth", "sign-in kept granted tokens after cancel to revoke them", .{});
    }

    /// Moves the token the poll got after a cancel into `discarded`.
    fn keepGrantedAfterCancel(self: *Attempt) void {
        var token = self.granted_after_cancel orelse return;
        self.granted_after_cancel = null;
        defer token.deinit(self.alloc);
        self.keepDiscardedToken(&token);
    }

    /// Frees the attempt once it ended, and returns the tokens it dropped,
    /// which the caller now owns.
    fn destroy(self: *Attempt) ?DiscardedSignIn {
        self.tellFinish();
        self.keepGrantedAfterCancel();
        const discarded = self.discarded;
        if (self.flow) |*prepared| prepared.deinit(self.alloc);
        if (self.deps.deinit_ctx) |deinit_ctx| deinit_ctx(self.deps.ctx, self.alloc);
        struct_alloc.destroy(self);
        return discarded;
    }

    /// Awaits the ended worker, as a finished wait, then frees the attempt.
    fn reap(self: *Attempt) ?DiscardedSignIn {
        if (self.future) |*future| {
            const finished_wait = input_loop_guard.beginFinishedWait(self.done.isSet());
            future.await(io_mod.getIo());
            finished_wait.end();
        }
        return self.destroy();
    }
};

pub const SignInRuntime = struct {
    const Self = @This();

    mutex: std.Io.Mutex = .init,
    state_changed: std.Io.Condition = .init,
    state: SignInState = .idle,
    completion: ?SignInCompletion = null,
    failure: ?anyerror = null,
    /// The running attempt. Guarded by `mutex`.
    attempt: ?*Attempt = null,
    /// Attempts a cancel stopped, which may still run. Each is freed once it
    /// ended (`reapRetired`), and its late tokens go to `late`.
    retired: ?*Attempt = null,
    /// The source the next attempt signs in to; the caller sets it before a
    /// start, so a retired attempt's late tokens are revoked as that source.
    source: credentials.Source = .fx_login,
    /// Set once when a device code requested on the worker becomes ready, so
    /// the input loop can open the browser for it.
    browser_pending: bool = false,
    /// The SHA-256 of the access token the newest sign-in saved, so a request
    /// that waits for this sign-in can tell the login it saved, before its
    /// team is chosen, from one another fx process saved. Guarded by `mutex`.
    saved_token_digest: ?[std.crypto.hash.sha2.Sha256.digest_length]u8 = null,
    /// The tokens of the sign-in that a failed completion dropped, until
    /// `takeDiscarded`. Set when its attempt ended (`pollTransition`).
    discarded: ?DiscardedSignIn = null,
    /// The tokens retired attempts dropped, each with its source, until
    /// `takeLate`.
    late: std.ArrayList(LateSignIn) = .empty,
    /// Optional per-runtime route binding for reading and saving the fx login;
    /// null leaves the sign-in transient (standalone CLI behavior). Borrowed
    /// and must outlive active sign-in attempts.
    route_binding: ?*oauth_session.RouteBinding = null,
    /// True once when the last non-SSO save replaced a credential shared with
    /// other teams on the same account. Guarded by `mutex`.
    replaced_shared_credential: bool = false,
    /// Uncommitted cross-account SSO sign-in awaiting confirmation. Promoted
    /// from `staged_account_mismatch` by `pollTransition` once the attempt's
    /// worker has set `done`. Guarded by `mutex`.
    pending_account_mismatch: ?PendingAccountMismatch = null,
    /// Cross-account SSO sign-in published by the worker before `pollTransition`
    /// observes `attempt.done`. Guarded by `mutex`.
    staged_account_mismatch: ?PendingAccountMismatch = null,

    /// Starts an fx login sign-in. On native hosts the issuer discovery and
    /// device-code request run on the sign-in worker, so the input loop never
    /// waits on them; `snapshot().preparing` holds until the code arrives.
    pub fn start(
        self: *Self,
        alloc: Allocator,
        transport: oauth_transport.Provider,
    ) !bool {
        const context = try alloc.create(FxSignInContext);
        context.* = .{
            .runtime = self,
            .checker = null,
            .cancel_flag = undefined,
        };
        const deps: SignInRuntimeDeps = .{
            .ctx = context,
            .deinit_ctx = FxSignInContext.deinit,
            .oauth_transport = transport,
            .complete = completeFxSignIn,
            .save = saveFxSignIn,
            .cancel_slot = &context.cancel_flag,
        };
        if (comptime host_target.is_wasm) {
            const prepared = prepareLogin(alloc, transport) catch |err| {
                alloc.destroy(context);
                return err;
            };
            return self.startPrepared(alloc, prepared, deps);
        }
        return self.startPreparedWithMode(alloc, null, deps, false);
    }

    /// Starts a sign-in for one Vercel team that the current login is not
    /// signed in to, such as a team with SAML single sign-on: Vercel's
    /// step-up sign-in. When it succeeds, fx lists and checks the teams with
    /// the new login, and saves it only when `team_readiness.afterTeamSignIn`
    /// says so; else it revokes the new login and the old one stays. The
    /// completion always has the new login's teams, and has its session
    /// only when it was saved.
    pub fn startTeamSignIn(
        self: *Self,
        alloc: Allocator,
        transport: oauth_transport.Provider,
        options: TeamSignInOptions,
    ) !bool {
        if (comptime host_target.is_wasm) {
            releaseChecker(alloc, options.checker, options.checker_deinit);
            return error.TeamSignInUnavailable;
        }
        const context = alloc.create(TeamSignInContext) catch |err| {
            releaseChecker(alloc, options.checker, options.checker_deinit);
            return err;
        };
        const team_id = alloc.dupe(u8, options.team_id) catch |err| {
            alloc.destroy(context);
            releaseChecker(alloc, options.checker, options.checker_deinit);
            return err;
        };
        const expected_account_id: ?[]u8 = if (options.expected_account_id) |expected|
            alloc.dupe(u8, expected) catch |err| {
                alloc.free(team_id);
                alloc.destroy(context);
                releaseChecker(alloc, options.checker, options.checker_deinit);
                return err;
            }
        else
            null;
        self.mutex.lockUncancelable(io_mod.getIo());
        const binding = self.route_binding;
        self.mutex.unlock(io_mod.getIo());
        context.* = .{
            .team_id = team_id,
            .expected_account_id = expected_account_id,
            .route_binding = binding,
            .checker = options.checker,
            .checker_deinit = options.checker_deinit,
            // The attempt's own flag, through `cancel_slot`.
            .cancel_flag = undefined,
        };
        // From here the deps own the context: every path frees it.
        return self.startPreparedWithMode(alloc, null, .{
            .ctx = context,
            .deinit_ctx = TeamSignInContext.deinit,
            .oauth_transport = transport,
            .complete = completeTeamSignIn,
            .save = saveTeamSignIn,
            .device_team_id = context.team_id,
            .cancel_slot = &context.cancel_flag,
            .take_mismatch = TeamSignInContext.takeMismatch,
        }, false);
    }

    /// Returns `shared_credential_updated_notice` once when the most recent
    /// non-SSO save replaced a credential shared by other teams on the same
    /// account.
    pub fn takeReplacedSharedCredentialNotice(self: *Self) ?[]const u8 {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (!self.replaced_shared_credential) return null;
        self.replaced_shared_credential = false;
        return shared_credential_updated_notice;
    }

    /// Returns the pending cross-account SSO sign-in awaiting confirmation, if
    /// any. Borrowed from `self` on the owner thread until confirmed, declined,
    /// cancelled, or superseded by a new sign-in.
    pub fn setRouteBinding(self: *Self, binding: ?*oauth_session.RouteBinding) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.route_binding = binding;
    }

    pub fn pendingAccountMismatch(self: *const Self) ?*const PendingAccountMismatch {
        const mutable = @constCast(self);
        mutable.mutex.lockUncancelable(io_mod.getIo());
        defer mutable.mutex.unlock(io_mod.getIo());
        return if (self.pending_account_mismatch) |*pending| pending else null;
    }

    /// Persists the pending cross-account SSO sign-in held by `self` and
    /// returns the owned `TeamSelection`.
    pub fn confirmSsoAccountMismatch(self: *Self, alloc: Allocator) !TeamSelection {
        self.mutex.lockUncancelable(io_mod.getIo());
        var pending = self.pending_account_mismatch orelse {
            self.mutex.unlock(io_mod.getIo());
            return LoginError.NoSession;
        };
        self.pending_account_mismatch = null;
        const binding = self.route_binding;
        self.mutex.unlock(io_mod.getIo());
        defer pending.deinit(alloc);

        const session = pending.selection.session orelse return LoginError.NoSession;
        if (pending.selection.teams.items.len == 0) {
            if (comptime !host_target.is_wasm) keepUnsavedSession(alloc, session, LoginError.NoTeams);
            return LoginError.NoTeams;
        }
        _ = oauth_session.saveSsoGrantWith(alloc, session, save_gate.open, binding) catch |err| {
            debug_trace.logf("auth", "confirmed SSO mismatch save failed err={s}", .{@errorName(err)});
            if (comptime !host_target.is_wasm) keepUnsavedSession(alloc, session, err);
            return signInPersistenceError(err);
        };
        auth_runtime.resetRequestPathCredentialVerification();
        self.mutex.lockUncancelable(io_mod.getIo());
        self.saved_token_digest = tokenDigest(session.access_token);
        self.mutex.unlock(io_mod.getIo());
        return pending.selection.take();
    }

    /// Takes the pending cross-account SSO sign-in awaiting confirmation and
    /// moves its owned token slices into a `DiscardedSignIn` without
    /// allocating, so callers can revoke them off the input loop without losing
    /// tokens on out-of-memory. Frees the remaining metadata and team list with
    /// `alloc`.
    pub fn takePendingAccountMismatch(self: *Self, alloc: Allocator) ?DiscardedSignIn {
        self.mutex.lockUncancelable(io_mod.getIo());
        const pending = self.pending_account_mismatch orelse {
            self.mutex.unlock(io_mod.getIo());
            return null;
        };
        self.pending_account_mismatch = null;
        self.mutex.unlock(io_mod.getIo());
        return takePendingMismatchTokens(alloc, pending);
    }

    /// Declines the pending cross-account SSO sign-in held by `self`, revoking
    /// (or queueing via `pending_revocation`) its uncommitted tokens and
    /// freeing it.
    pub fn declineSsoAccountMismatch(
        self: *Self,
        alloc: Allocator,
        transport: oauth_transport.Provider,
    ) Allocator.Error!void {
        self.mutex.lockUncancelable(io_mod.getIo());
        var pending = self.pending_account_mismatch orelse {
            self.mutex.unlock(io_mod.getIo());
            return;
        };
        self.pending_account_mismatch = null;
        self.mutex.unlock(io_mod.getIo());
        defer pending.deinit(alloc);

        if (pending.selection.session != null) {
            try dropUnsavedLogin(alloc, transport, &pending.selection, save_gate.open.cancel_flag, .team_sso);
        }
    }

    /// Whether `token` is the access token the newest sign-in saved before its
    /// team choice finished.
    pub fn savedToken(self: *Self, token: []const u8) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const saved = self.saved_token_digest orelse return false;
        const digest = tokenDigest(token);
        return std.mem.eql(u8, &saved, &digest);
    }

    /// Forgets the saved access token once the sign-in finishes choosing a
    /// team, so a request that enters sign-in wait afterward may take the
    /// stored login instead of skipping it forever as `saved_by_this_session`.
    pub fn clearSavedToken(self: *Self) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.saved_token_digest = null;
    }

    /// Returns true once after the worker publishes a device code.
    pub fn takeBrowserPending(self: *Self) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const pending = self.browser_pending;
        self.browser_pending = false;
        return pending;
    }

    pub fn startPrepared(
        self: *Self,
        alloc: Allocator,
        prepared: PreparedLogin,
        deps: SignInRuntimeDeps,
    ) !bool {
        return self.startPreparedWithMode(alloc, prepared, deps, host_target.is_wasm);
    }

    fn startPreparedCooperative(
        self: *Self,
        alloc: Allocator,
        prepared: PreparedLogin,
        deps: SignInRuntimeDeps,
    ) !bool {
        return self.startPreparedWithMode(alloc, prepared, deps, true);
    }

    /// Without `prepared`, the worker requests the device code before it
    /// polls; cooperative hosts have no worker and must pass one.
    fn startPreparedWithMode(
        self: *Self,
        alloc: Allocator,
        prepared: ?PreparedLogin,
        deps: SignInRuntimeDeps,
        comptime cooperative: bool,
    ) !bool {
        self.reapRetired();
        const poll_state = if (cooperative) poll: {
            const device = if (prepared) |value| value.device else return error.LoginFlowMissing;
            break :poll LoginPollState.init(deps.poll, device) catch |err| {
                releasePrepared(alloc, prepared);
                if (deps.deinit_ctx) |deinit_ctx| deinit_ctx(deps.ctx, alloc);
                return err;
            };
        } else null;
        const attempt = Attempt.create(alloc, prepared, deps, poll_state, self.source) catch |err| {
            releasePrepared(alloc, prepared);
            if (deps.deinit_ctx) |deinit_ctx| deinit_ctx(deps.ctx, alloc);
            return err;
        };
        self.mutex.lockUncancelable(io_mod.getIo());
        if (self.attempt != null or self.state == .polling or self.state == .saving or self.completion != null) {
            self.mutex.unlock(io_mod.getIo());
            // It never ran, so it has nothing to tell `deps.finish`.
            attempt.finish_told = true;
            _ = attempt.destroy();
            return false;
        }
        const stale_mismatch = self.pending_account_mismatch;
        self.pending_account_mismatch = null;
        const stale_staged = self.staged_account_mismatch;
        self.staged_account_mismatch = null;
        self.dropDiscarded(alloc);
        self.state = .polling;
        self.failure = null;
        self.attempt = attempt;
        self.browser_pending = false;
        self.saved_token_digest = null;
        self.replaced_shared_credential = false;
        self.mutex.unlock(io_mod.getIo());
        if (stale_mismatch) |pending| discardPendingMismatch(alloc, pending);
        if (stale_staged) |staged| discardPendingMismatch(alloc, staged);

        if (cooperative) return true;
        attempt.future = io_mod.getIo().concurrent(run, .{ self, attempt }) catch |err| {
            self.mutex.lockUncancelable(io_mod.getIo());
            self.attempt = null;
            self.state = .idle;
            self.mutex.unlock(io_mod.getIo());
            attempt.finish_told = true;
            if (attempt.destroy()) |dropped| {
                var tokens = dropped;
                tokens.deinit(alloc);
            }
            return err;
        };
        return true;
    }

    /// Stops the running sign-in and returns at once: its attempt goes on
    /// `retired` and its worker ends on its own (R2.1). Whatever it gets
    /// after this is dropped, and any tokens its provider grants it reach
    /// `takeLate` once it ended, for the caller to revoke. A cancel after the
    /// save passed its gate is too late: it leaves the attempt current, which
    /// publishes what the save did, and returns false without a wait
    /// (`tests/tla/gemini_auth/GoogleSignInCancel.tla` ToldMatchesSaved). A
    /// caller off the input loop that must report that end calls `awaitSave`.
    pub fn cancel(self: *Self, alloc: Allocator) bool {
        return self.cancelOutcome(alloc) == .cancelled;
    }

    /// Atomically cancels a running sign-in or pending/staged account mismatch
    /// under `self.mutex`. Returns `.saving` when the save already passed its
    /// gate and `.pending_settlement` when a non-mismatch `.succeeded` or
    /// `.failed` outcome is waiting for `pollTransition`, leaving the current
    /// attempt intact for `awaitSave` and `pollTransition`.
    pub fn cancelOutcome(self: *Self, alloc: Allocator) CancelOutcome {
        self.mutex.lockUncancelable(io_mod.getIo());
        if (self.state == .saving) {
            self.mutex.unlock(io_mod.getIo());
            self.reapRetired();
            return .saving;
        }
        const mismatch_failed = self.state == .failed and
            ((if (self.failure) |err| err == error.FxLoginAccountChanged else false) or self.staged_account_mismatch != null);
        if (self.state == .succeeded or (self.state == .failed and !mismatch_failed)) {
            self.mutex.unlock(io_mod.getIo());
            self.reapRetired();
            return .pending_settlement;
        }
        const attempt = self.attempt;
        self.attempt = null;
        if (attempt) |running| running.cancel.store(true, .seq_cst);
        const pending_mismatch = self.pending_account_mismatch;
        self.pending_account_mismatch = null;
        const staged_mismatch = self.staged_account_mismatch;
        self.staged_account_mismatch = null;
        const cancelled = self.state == .polling or mismatch_failed;
        if (cancelled) {
            self.failure = null;
            self.state = .cancelled;
            self.state_changed.broadcast(io_mod.getIo());
        }
        self.browser_pending = false;
        self.mutex.unlock(io_mod.getIo());

        if (pending_mismatch) |pending| {
            if (takePendingMismatchTokens(alloc, pending)) |dropped| self.keepDropped(alloc, dropped);
        }
        if (staged_mismatch) |staged| {
            if (takePendingMismatchTokens(alloc, staged)) |dropped| self.keepDropped(alloc, dropped);
        }
        if (attempt) |running| {
            if (running.future == null) {
                // A cooperative attempt runs only on this thread, so it
                // ended; its tokens stay for `takeDiscarded`.
                if (running.destroy()) |dropped| self.keepDropped(alloc, dropped);
            } else {
                running.next = self.retired;
                self.retired = running;
            }
        }
        self.reapRetired();
        return if (cancelled or pending_mismatch != null or staged_mismatch != null) .cancelled else .idle;
    }

    /// For the owner's end, off the input loop: stops the sign-in, awaits
    /// every attempt, and drops the tokens nobody took.
    pub fn deinit(self: *Self, alloc: Allocator) void {
        _ = self.cancel(alloc);
        self.awaitRetired(null);
        // A save that passed its gate kept its attempt current.
        self.awaitSave(null);
        if (self.attempt) |ended| {
            self.attempt = null;
            if (ended.reap()) |dropped| self.keepDropped(alloc, dropped);
        }
        if (self.pending_account_mismatch) |*pending| {
            pending.deinit(alloc);
            self.pending_account_mismatch = null;
        }
        if (self.staged_account_mismatch) |*staged| {
            staged.deinit(alloc);
            self.staged_account_mismatch = null;
        }
        if (self.completion) |*selection| selection.deinit(alloc);
        self.completion = null;
        self.dropDiscarded(alloc);
        for (self.late.items) |*late| {
            debug_trace.logf("auth", "sign-in dropped granted tokens reason=not_taken", .{});
            late.tokens.deinit(alloc);
        }
        self.late.deinit(std.heap.c_allocator);
        self.late = .empty;
        self.failure = null;
        self.state = .idle;
    }

    /// Frees each retired attempt that ended, and keeps its late tokens for
    /// `takeLate`. Its await finds it done.
    fn reapRetired(self: *Self) void {
        var link = &self.retired;
        while (link.*) |attempt| {
            if (!attempt.done.isSet()) {
                link = &attempt.next;
                continue;
            }
            link.* = attempt.next;
            const source = attempt.source;
            const alloc = attempt.alloc;
            const dropped = attempt.reap() orelse continue;
            self.late.append(std.heap.c_allocator, .{ .tokens = dropped, .source = source }) catch {
                debug_trace.logf("auth", "sign-in dropped late granted tokens reason=out_of_memory", .{});
                var tokens = dropped;
                tokens.deinit(alloc);
            };
        }
    }

    /// Waits for every retired attempt to end, until the awake-clock time
    /// `deadline_ms` when one is given, and frees each one that did. Off the
    /// input loop: for the owner's end, the process's exit, and the CLI.
    pub fn awaitRetired(self: *Self, deadline_ms: ?i64) void {
        const io = io_mod.getIo();
        var attempt = self.retired;
        while (attempt) |waiting| : (attempt = waiting.next) {
            if (deadline_ms) |limit| {
                while (!waiting.done.isSet()) {
                    const left_ms = limit - io_mod.awakeMilliTimestamp();
                    if (left_ms <= 0) break;
                    const deadline = std.Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromMilliseconds(left_ms), .clock = .awake });
                    // A spurious wakeup also reports a timeout, so the clock decides.
                    waiting.done.waitTimeout(io, .{ .deadline = deadline }) catch |err| switch (err) {
                        error.Timeout => {},
                        error.Canceled => break,
                    };
                }
                if (!waiting.done.isSet()) debug_trace.logf("auth", "sign-in attempt left running reason=exit_deadline", .{});
            } else {
                waiting.done.waitUncancelable(io);
            }
        }
        self.reapRetired();
    }

    /// Waits for a save that passed its gate, which a cancel leaves running,
    /// or the current attempt that already published its end, until its
    /// worker returns and `pollTransition` can report that end, or the awake-clock
    /// time `deadline_ms` when one is given. The save already holds its
    /// store's lock, so only its write is left. Off the input loop: for the
    /// owner's end, the process's exit, and a CLI that reports the end of a
    /// sign-in its Ctrl+C came too late for.
    pub fn awaitSave(self: *Self, deadline_ms: ?i64) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        // A save may publish its end before this wait begins, while its
        // worker still tells `deps.finish`; `pollTransition` reports that end
        // only once the worker returns, so the wait still covers it.
        const ending = switch (self.state) {
            .saving, .succeeded, .failed => self.attempt,
            .idle, .polling, .cancelled => null,
        };
        self.mutex.unlock(io);
        const attempt = ending orelse return;
        // Only the owner frees the current attempt, so it stays valid here.
        if (deadline_ms) |limit| {
            while (!attempt.done.isSet()) {
                const left_ms = limit - io_mod.awakeMilliTimestamp();
                if (left_ms <= 0) break;
                const deadline = std.Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromMilliseconds(left_ms), .clock = .awake });
                // A spurious wakeup also reports a timeout, so the clock decides.
                attempt.done.waitTimeout(io, .{ .deadline = deadline }) catch |err| switch (err) {
                    error.Timeout => {},
                    error.Canceled => break,
                };
            }
            if (!attempt.done.isSet()) debug_trace.logf("auth", "sign-in save left running reason=exit_deadline", .{});
        } else {
            attempt.done.waitUncancelable(io);
        }
    }

    /// Hands over the tokens of the sign-in that a failed completion dropped,
    /// for the caller to revoke.
    pub fn takeDiscarded(self: *Self) ?DiscardedSignIn {
        const discarded = self.discarded;
        self.discarded = null;
        return discarded;
    }

    /// Hands over the tokens one retired attempt dropped, with the source it
    /// signed in to, once it ended. The caller revokes them.
    pub fn takeLate(self: *Self) ?LateSignIn {
        self.reapRetired();
        return self.late.pop();
    }

    /// Keeps the tokens of every sign-in that a cancel or a failed completion
    /// dropped, without a lease, so the next `fx login`, `fx logout`, or TUI
    /// start revokes them. For a caller that exits next, such as a CLI
    /// sign-in: it waits for every retired attempt first. Call it after
    /// `cancel`.
    pub fn keepDiscarded(self: *Self, alloc: Allocator, source: pending_revocation.Source) void {
        self.awaitRetired(null);
        if (self.takeDiscarded()) |dropped| keepUnleasedTokens(alloc, source, dropped);
        while (self.late.pop()) |late| keepUnleasedTokens(alloc, source, late.tokens);
    }

    fn keepUnleasedTokens(alloc: Allocator, source: pending_revocation.Source, dropped: DiscardedSignIn) void {
        var discarded = dropped;
        defer discarded.deinit(alloc);
        if (comptime host_target.is_wasm) return;
        const tokens = discarded.keptTokens(source) orelse {
            debug_trace.logf("auth", "dropped sign-in tokens not kept source={t} reason=unrevocable", .{source});
            return;
        };
        const kept = pending_revocation.keepUnleased(alloc, source, tokens);
        debug_trace.logf("auth", "dropped sign-in tokens kept to revoke later source={t} kept={}", .{ source, kept });
    }

    fn dropDiscarded(self: *Self, alloc: Allocator) void {
        if (self.discarded) |*discarded| {
            debug_trace.logf("auth", "sign-in dropped granted tokens reason=not_taken", .{});
            discarded.deinit(alloc);
        }
        self.discarded = null;
    }

    /// Keeps `dropped`, the tokens of an attempt that ended while current,
    /// for `takeDiscarded`.
    fn keepDropped(self: *Self, alloc: Allocator, dropped: DiscardedSignIn) void {
        if (self.discarded == null) {
            self.discarded = dropped;
            return;
        }
        var extra = dropped;
        extra.deinit(alloc);
    }

    /// Whether the current sign-in attempt has passed `SaveGate` and is in `.saving`.
    pub fn isSaving(self: *const Self) bool {
        const mutable = @constCast(self);
        mutable.mutex.lockUncancelable(io_mod.getIo());
        defer mutable.mutex.unlock(io_mod.getIo());
        return self.state == .saving;
    }

    pub fn snapshot(self: *const Self) SignInSnapshot {
        const mutable = @constCast(self);
        mutable.mutex.lockUncancelable(io_mod.getIo());
        defer mutable.mutex.unlock(io_mod.getIo());
        const awaiting_mismatch = self.pending_account_mismatch != null;
        const attempt = self.attempt;
        const flow = (if (attempt) |running| running.flow else null) orelse return .{
            .state = self.state,
            .preparing = self.state == .polling,
            .awaiting_account_mismatch_confirmation = awaiting_mismatch,
        };
        return .{
            .state = self.state,
            .verification_uri = flow.device.verification_uri,
            .verification_uri_complete = flow.device.verification_uri_complete,
            .user_code = flow.device.user_code,
            .accepts_manual_code = attempt.?.deps.submit_manual_code != null,
            .awaiting_account_mismatch_confirmation = awaiting_mismatch,
        };
    }

    pub fn submitManualCode(self: *Self, alloc: Allocator, code: []const u8) !bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.state != .polling) return false;
        const attempt = self.attempt orelse return false;
        const submit = attempt.deps.submit_manual_code orelse return false;
        var plain_buffer: [max_manual_code_bytes]u8 = undefined;
        defer std.crypto.secureZero(u8, &plain_buffer);
        try submit(attempt.deps.ctx, alloc, withoutPasteMarkers(&plain_buffer, code));
        return true;
    }

    pub fn browserUrlAlloc(self: *Self, alloc: Allocator) !?[]u8 {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const attempt = self.attempt orelse return null;
        const flow = attempt.flow orelse return null;
        const url = flow.device.verification_uri_complete orelse flow.device.verification_uri;
        return try alloc.dupe(u8, url);
    }

    /// Takes the sign-in's end once its attempt ended, and frees each retired
    /// attempt that ended.
    pub fn pollTransition(self: *Self, alloc: Allocator) SignInTransition {
        self.reapRetired();
        self.mutex.lockUncancelable(io_mod.getIo());
        const terminal = switch (self.state) {
            .succeeded, .failed, .cancelled => true,
            .idle, .polling, .saving => false,
        };
        // The attempt that ended is freed once its worker returned; a
        // cancelled one is already retired.
        const ended = if (terminal) self.attempt else null;
        if (ended) |attempt| {
            if (!attempt.done.isSet()) {
                self.mutex.unlock(io_mod.getIo());
                return .none;
            }
            self.attempt = null;
        }
        self.mutex.unlock(io_mod.getIo());
        if (!terminal) return .none;
        if (ended) |attempt| {
            if (attempt.reap()) |dropped| self.keepDropped(alloc, dropped);
        }

        var stale_pending: ?PendingAccountMismatch = null;
        var stale_staged: ?PendingAccountMismatch = null;
        const transition: SignInTransition = locked: {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            const state = self.state;
            self.state = .idle;
            switch (state) {
                .succeeded => {
                    const completion = self.completion orelse break :locked .{ .failed = error.LoginCompletionMissing };
                    self.completion = null;
                    break :locked .{ .succeeded = completion };
                },
                .failed => {
                    const failure = self.failure orelse error.OAuthRequestFailed;
                    self.failure = null;
                    if (self.staged_account_mismatch) |staged| {
                        stale_pending = self.pending_account_mismatch;
                        self.pending_account_mismatch = staged;
                        self.staged_account_mismatch = null;
                    }
                    break :locked .{ .failed = failure };
                },
                .cancelled => {
                    stale_staged = self.staged_account_mismatch;
                    self.staged_account_mismatch = null;
                    break :locked .cancelled;
                },
                .idle, .polling, .saving => break :locked .none,
            }
        };
        if (stale_pending) |stale| discardPendingMismatch(alloc, stale);
        if (stale_staged) |stale| discardPendingMismatch(alloc, stale);
        return transition;
    }

    /// Tests only: waits up to `timeout_ms` until the sign-in published its
    /// end and its worker returned, and leaves that end for `pollTransition`.
    pub fn awaitEndForTest(self: *Self, timeout_ms: u32) !void {
        comptime std.debug.assert(builtin.is_test);
        const io = io_mod.getIo();
        const deadline = std.Io.Clock.Timestamp.fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(timeout_ms) });
        self.mutex.lockUncancelable(io);
        while (self.state == .polling or self.state == .saving) {
            const remaining = std.Io.Clock.Timestamp.now(io, .awake).durationTo(deadline);
            if (remaining.raw.nanoseconds <= 0) {
                self.mutex.unlock(io);
                return error.TimedOut;
            }
            // A spurious wakeup also reports a timeout, so the deadline above decides.
            self.state_changed.waitTimeout(io, &self.mutex, .{ .duration = remaining }) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => {
                    self.mutex.unlock(io);
                    return error.Canceled;
                },
            };
        }
        const ended = self.attempt;
        self.mutex.unlock(io);
        if (ended) |attempt| attempt.done.waitUncancelable(io);
    }

    /// Waits up to `timeout_ms` for the sign-in's next transition. An idle
    /// runtime has none coming, so it returns `error.TimedOut` at once.
    pub fn waitTransitionForTest(self: *Self, alloc: Allocator, timeout_ms: u32) !SignInTransition {
        const io = io_mod.getIo();
        const deadline = std.Io.Clock.Timestamp.fromNow(io, .{
            .clock = .awake,
            .raw = .fromMilliseconds(timeout_ms),
        });
        while (true) {
            const next = self.pollTransition(alloc);
            if (next != .none) return next;
            self.mutex.lockUncancelable(io);
            if (self.state == .idle) {
                self.mutex.unlock(io);
                return error.TimedOut;
            }
            const ending = if (self.state != .polling and self.state != .saving) self.attempt else null;
            const wait_err: ?anyerror = while (self.state == .polling or self.state == .saving) {
                const now = std.Io.Clock.Timestamp.now(io, .awake);
                const remaining = now.durationTo(deadline);
                if (remaining.raw.nanoseconds <= 0) break error.TimedOut;
                self.state_changed.waitTimeout(io, &self.mutex, .{ .duration = remaining }) catch |err| switch (err) {
                    error.Timeout => break error.TimedOut,
                    error.Canceled => break error.TimedOut,
                };
            } else null;
            self.mutex.unlock(io);
            if (wait_err) |err| return err;
            // An attempt that published its end returns next.
            if (ending) |attempt| attempt.done.waitUncancelable(io);
        }
    }

    /// The attempt is still the one the runtime runs. Under `mutex`.
    fn currentLocked(self: *const Self, attempt: *const Attempt) bool {
        return self.attempt == attempt and saveMayWrite(self.state, attempt.cancelled());
    }

    /// Requests the device code for a flow started without one, through a
    /// transport `cancel` can stop. Returns whether the flow can poll.
    fn prepareFlow(self: *Self, attempt: *Attempt) bool {
        const alloc = attempt.alloc;
        var transport: oauth_transport.Cancellable = .{ .inner = attempt.deps.oauth_transport, .cancel_flag = &attempt.cancel };
        var prepared = prepareLogin(alloc, transport.provider()) catch |err| {
            self.publishFailure(attempt, err);
            return false;
        };
        if (attempt.deps.device_team_id) |team_id| addTeamToDevice(alloc, &prepared.device, team_id) catch |err| {
            prepared.deinit(alloc);
            self.publishFailure(attempt, err);
            return false;
        };
        self.mutex.lockUncancelable(io_mod.getIo());
        if (!self.currentLocked(attempt)) {
            self.mutex.unlock(io_mod.getIo());
            debug_trace.logf("auth", "sign-in dropped prepared device code reason=cancelled", .{});
            var discarded = prepared;
            discarded.deinit(alloc);
            return false;
        }
        attempt.flow = prepared;
        self.browser_pending = true;
        self.mutex.unlock(io_mod.getIo());
        return true;
    }

    fn run(self: *Self, attempt: *Attempt) void {
        defer attempt.done.set(io_mod.getIo());
        defer attempt.tellFinish();
        const alloc = attempt.alloc;
        if (attempt.flow == null and !self.prepareFlow(attempt)) return;
        const flow = if (attempt.flow) |*prepared| prepared else return;
        var prompt = BrowserOpenPrompt{ .url = flow.device.verification_uri };
        var token = pollForTokenWithDeps(
            alloc,
            attempt.deps.oauth_transport,
            flow.metadata,
            flow.client_id,
            flow.device,
            &prompt,
            attempt.deps.poll,
        ) catch |err| {
            attempt.keepGrantedAfterCancel();
            self.publishFailure(attempt, err);
            return;
        };
        defer token.deinit(alloc);

        self.completeToken(attempt, &token);
    }

    pub fn pulse(self: *Self, alloc: Allocator) void {
        if (comptime !host_target.is_wasm) return;
        self.pulseCooperative(alloc);
    }

    fn pulseCooperative(self: *Self, alloc: Allocator) void {
        if (self.state != .polling) return;
        const attempt = self.attempt orelse return;
        defer if (self.state != .polling) {
            attempt.tellFinish();
            attempt.done.set(io_mod.getIo());
        };
        const flow = if (attempt.flow) |*prepared| prepared else return;
        const poll_state = if (attempt.poll_state) |*state| state else {
            self.publishFailure(attempt, error.LoginPollStateMissing);
            return;
        };
        const step = pollTokenStep(
            alloc,
            attempt.deps.oauth_transport,
            flow.metadata,
            flow.client_id,
            flow.device,
            attempt.deps.poll,
            poll_state,
        ) catch |err| {
            attempt.keepGrantedAfterCancel();
            self.publishFailure(attempt, err);
            return;
        };
        switch (step) {
            .waiting => {},
            .succeeded => |token| {
                var owned = token;
                defer owned.deinit(alloc);
                self.completeToken(attempt, &owned);
            },
        }
    }

    fn completeToken(self: *Self, attempt: *Attempt, token: *oauth.TokenSet) void {
        const alloc = attempt.alloc;
        const flow = if (attempt.flow) |*prepared| prepared else {
            self.publishFailure(attempt, error.LoginFlowMissing);
            return;
        };
        if (attempt.cancelled()) {
            debug_trace.logf("auth", "sign-in discarded token after cancel", .{});
            attempt.keepDiscardedToken(token);
            return;
        }
        var transport: oauth_transport.Cancellable = .{ .inner = attempt.deps.oauth_transport, .cancel_flag = &attempt.cancel };
        var completion = attempt.deps.complete(
            attempt.deps.ctx,
            alloc,
            transport.provider(),
            flow.metadata.issuer,
            flow.client_id,
            token,
        ) catch |err| {
            if (attempt.deps.take_mismatch) |take_fn| {
                if (take_fn(attempt.deps.ctx)) |pending| {
                    self.publishAccountMismatch(attempt, pending);
                    return;
                }
            }
            // A completion that fails before it takes the tokens, such as a
            // team list or an account lookup that fails or a cancel stops,
            // leaves the granted tokens in `token`: nothing saves them, so
            // they are kept for the caller to revoke.
            attempt.keepDiscardedToken(token);
            self.publishFailure(attempt, err);
            return;
        };
        defer completion.deinit(alloc);

        self.mutex.lockUncancelable(io_mod.getIo());
        const current = self.currentLocked(attempt);
        const state_before_save = self.state;
        self.mutex.unlock(io_mod.getIo());
        if (!current) {
            debug_trace.logf("auth", "sign-in discarded session after cancel state={t}", .{state_before_save});
            attempt.keepDiscardedCompletion(&completion);
            return;
        }
        // The save waits for its store's lock without the runtime's mutex, so
        // `cancel`, `snapshot`, and `pollTransition` never wait on another fx's
        // hold, and the attempt's cancel ends that wait
        // (`tests/tla/gemini_auth/GoogleSignInCancel.tla` InputNeverWaitsOnStore,
        // CancelStopsLockWait).
        var gate: AttemptSaveGate = .{ .runtime = self, .attempt = attempt };
        attempt.deps.save(attempt.deps.ctx, alloc, completion, gate.saveGate()) catch |err| {
            self.endFailedSave(attempt, &completion, err);
            return;
        };
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        // Every save passes its gate before it writes, which set `.saving`, and
        // a cancel after the gate leaves the attempt current.
        std.debug.assert(self.state == .saving and self.attempt == attempt);
        if (completionAccessToken(&completion)) |access_token| self.saved_token_digest = tokenDigest(access_token);
        attempt.saved = true;
        self.completion = completion.take();
        self.state = .succeeded;
        self.state_changed.broadcast(io_mod.getIo());
    }

    /// The gate an attempt's save passes under its store's lock, right before
    /// it writes. It lives on the worker's stack for the length of the save.
    const AttemptSaveGate = struct {
        runtime: *Self,
        attempt: *Attempt,

        fn saveGate(self: *AttemptSaveGate) save_gate.SaveGate {
            return .{ .context = self, .enter_fn = enter, .cancel_flag = &self.attempt.cancel };
        }

        /// Under the runtime's mutex, it lets the save write while its
        /// attempt is still the current one and no cancel came, and sets
        /// `.saving`: from then on `cancel` is too late and leaves the
        /// attempt to publish what the save did
        /// (`tests/tla/gemini_auth/GoogleSignInCancel.tla` Gate, ToldMatchesSaved).
        fn enter(raw: ?*anyopaque) bool {
            const self: *AttemptSaveGate = @ptrCast(@alignCast(raw.?));
            const runtime = self.runtime;
            runtime.mutex.lockUncancelable(io_mod.getIo());
            defer runtime.mutex.unlock(io_mod.getIo());
            if (!runtime.currentLocked(self.attempt)) return false;
            runtime.state = .saving;
            return true;
        }
    };

    /// Ends an attempt whose save wrote nothing. A save that passed its gate
    /// failed. Any other save stopped for a cancel, which retired its
    /// attempt, so it keeps the granted tokens for the caller to revoke.
    fn endFailedSave(self: *Self, attempt: *Attempt, completion: *const SignInCompletion, err: anyerror) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        // A retired attempt no longer owns the runtime's state, which may be
        // a newer attempt's.
        const state: SignInState = if (self.attempt == attempt) self.state else .cancelled;
        switch (failedSaveEnd(state, attempt.cancelled())) {
            .cancelled => {
                debug_trace.logf("auth", "sign-in discarded session after cancel err={s}", .{@errorName(err)});
                attempt.keepDiscardedCompletion(completion);
            },
            .failed => {
                debug_trace.logf("auth", "sign-in session save failed err={s}", .{@errorName(err)});
                // Keep the uncommitted completion's tokens so the caller can revoke or queue them.
                attempt.keepDiscardedCompletion(completion);
                self.failure = signInPersistenceError(err);
                self.state = .failed;
                self.state_changed.broadcast(io_mod.getIo());
            },
        }
    }

    fn publishAccountMismatch(self: *Self, attempt: *Attempt, pending: PendingAccountMismatch) void {
        const alloc = attempt.alloc;
        self.mutex.lockUncancelable(io_mod.getIo());
        if (!self.currentLocked(attempt)) {
            self.mutex.unlock(io_mod.getIo());
            var owned = pending;
            defer owned.deinit(alloc);
            if (owned.selection.session) |session| {
                const completion: SignInCompletion = .{ .vercel = .{ .session = session } };
                attempt.keepDiscardedCompletion(&completion);
            }
            debug_trace.logf("auth", "sign-in discarded mismatched account session after cancel", .{});
            return;
        }
        const previous = self.staged_account_mismatch;
        self.staged_account_mismatch = pending;
        self.failure = LoginError.FxLoginAccountChanged;
        self.state = .failed;
        self.state_changed.broadcast(io_mod.getIo());
        self.mutex.unlock(io_mod.getIo());
        if (previous) |stale| discardPendingMismatch(alloc, stale);
    }

    fn publishFailure(self: *Self, attempt: *Attempt, err: anyerror) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (!self.currentLocked(attempt)) {
            debug_trace.logf(
                "auth",
                "sign-in suppressed post-cancel failure err={s} state={t}",
                .{ @errorName(err), self.state },
            );
            return;
        }
        if (err == error.Cancelled) {
            self.state = .cancelled;
            self.state_changed.broadcast(io_mod.getIo());
            return;
        }
        self.failure = err;
        self.state = .failed;
        self.state_changed.broadcast(io_mod.getIo());
    }
};

/// Whether the current attempt may still publish, and its save write: the
/// sign-in still polls and no cancel came
/// (`tests/tla/gemini_auth/GoogleSignInCancel.tla` Gate).
fn saveMayWrite(state: SignInState, cancel_requested: bool) bool {
    return state == .polling and !cancel_requested;
}

const FailedSaveEnd = enum { cancelled, failed };

/// How a sign-in ends when its save wrote nothing. A save that passed its gate
/// failed; any other save stopped for a cancel, which `cancel` records, and
/// retires the attempt for, once it gets the mutex
/// (`tests/tla/gemini_auth/GoogleSignInCancel.tla` SaveFailed).
fn failedSaveEnd(state: SignInState, cancel_requested: bool) FailedSaveEnd {
    if (state == .saving) return .failed;
    if (cancel_requested or state != .polling) return .cancelled;
    return .failed;
}

fn releasePrepared(alloc: Allocator, prepared: ?PreparedLogin) void {
    var owned = prepared orelse return;
    owned.deinit(alloc);
}

fn prepareLogin(
    alloc: Allocator,
    transport: oauth_transport.Provider,
) !PreparedLogin {
    try credentials.requireSignInStorage(.fx_login);
    var client_id = oauth_session.configuredClientId() orelse return LoginError.ClientIdMissing;
    const issuer_url = try oauth_session.configuredIssuerUrl();

    var metadata = try oauth.discover(alloc, transport, issuer_url);
    errdefer metadata.deinit(alloc);
    try oauth_session.validateE2EEndpoint(issuer_url, metadata.device_authorization_endpoint);
    try oauth_session.validateE2EEndpoint(issuer_url, metadata.token_endpoint);

    var device = oauth.requestDeviceAuthorization(alloc, transport, metadata, client_id) catch |err| fallback: {
        if (err != oauth.OAuthError.InvalidClient or std.mem.eql(u8, client_id, oauth_session.default_client_id)) return err;
        client_id = oauth_session.default_client_id;
        break :fallback try oauth.requestDeviceAuthorization(alloc, transport, metadata, client_id);
    };
    errdefer device.deinit(alloc);
    const owned_client_id = try alloc.dupe(u8, client_id);
    return .{
        .metadata = metadata,
        .device = device,
        .client_id = owned_client_id,
    };
}

fn accountMismatches(expected_account_id: ?[]const u8, actual_account_id: ?[]const u8) bool {
    const expected = expected_account_id orelse return false;
    const actual = actual_account_id orelse return true;
    return !std.mem.eql(u8, expected, actual);
}

fn buildPendingAccountMismatch(
    alloc: Allocator,
    selection: *TeamSelection,
    expected_account_id: []const u8,
) Allocator.Error!PendingAccountMismatch {
    const expected = try alloc.dupe(u8, expected_account_id);
    errdefer alloc.free(expected);
    const actual = if (selection.session) |s|
        if (s.account_id) |id| try alloc.dupe(u8, id) else null
    else
        null;
    return .{
        .selection = selection.take(),
        .expected_account_id = expected,
        .actual_account_id = actual,
    };
}

fn takePendingMismatchTokens(alloc: Allocator, pending: PendingAccountMismatch) ?DiscardedSignIn {
    var owned = pending;
    defer owned.deinit(alloc);
    if (owned.selection.session) |*session| {
        const access_token = session.access_token;
        session.access_token = &.{};
        const refresh_token: ?[]u8 = if (session.refresh_token.len > 0) blk: {
            const value = session.refresh_token;
            session.refresh_token = &.{};
            break :blk value;
        } else null;
        const issuer = session.issuer;
        session.issuer = &.{};
        const client_id = session.client_id;
        session.client_id = &.{};
        return .{
            .access_token = access_token,
            .refresh_token = refresh_token,
            .issuer = issuer,
            .client_id = client_id,
        };
    }
    return null;
}

fn discardPendingMismatch(alloc: Allocator, pending: PendingAccountMismatch) void {
    var owned = pending;
    defer owned.deinit(alloc);
    if (comptime host_target.is_wasm) return;
    if (owned.selection.session) |session| {
        keepUnsavedSession(alloc, session, LoginError.AccountMismatchDeclined);
    }
}

const FxSignInContext = struct {
    runtime: *SignInRuntime,
    checker: ?TeamChecker,
    cancel_flag: *std.atomic.Value(bool),

    fn of(raw: ?*anyopaque) *FxSignInContext {
        return @ptrCast(@alignCast(raw.?));
    }

    fn deinit(raw: ?*anyopaque, alloc: Allocator) void {
        alloc.destroy(of(raw));
    }
};

fn completeSignIn(
    _: ?*anyopaque,
    alloc: Allocator,
    transport: oauth_transport.Provider,
    issuer_url: []const u8,
    client_id: []const u8,
    token: *oauth.TokenSet,
) !SignInCompletion {
    var never_cancelled = std.atomic.Value(bool).init(false);
    return completeSignInWithBinding(alloc, transport, issuer_url, client_id, token, null, null, &never_cancelled);
}

fn completeFxSignIn(
    raw_context: ?*anyopaque,
    alloc: Allocator,
    transport: oauth_transport.Provider,
    issuer_url: []const u8,
    client_id: []const u8,
    token: *oauth.TokenSet,
) !SignInCompletion {
    const context = FxSignInContext.of(raw_context);
    const runtime = context.runtime;
    runtime.mutex.lockUncancelable(io_mod.getIo());
    const binding = runtime.route_binding;
    runtime.mutex.unlock(io_mod.getIo());
    return completeSignInWithBinding(alloc, transport, issuer_url, client_id, token, binding, context.checker, context.cancel_flag);
}

fn completeSignInWithBinding(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    issuer_url: []const u8,
    client_id: []const u8,
    token: *oauth.TokenSet,
    binding: ?*oauth_session.RouteBinding,
    checker: ?TeamChecker,
    cancel_flag: *std.atomic.Value(bool),
) !SignInCompletion {
    var fetched = try fetchTeamsForSignIn(alloc, transport, token.access_token, issuer_url);
    var selection: TeamSelection = .{
        .teams = fetched.teams,
        .truncated = fetched.truncated,
        .truncation = fetched.truncation,
    };
    fetched.teams = .empty;
    errdefer selection.deinit(alloc);

    const now_ms = io_mod.milliTimestamp();
    const saved = savedLoginWith(alloc, selection.teams.items, binding);
    const saved_index: ?usize = if (saved.team) |team| teamIndexById(selection.teams.items, team.id) else null;
    // The new login starts on the person's team, so the team picker selects
    // it and closing the picker keeps it.
    selection.session = try take_login_session(alloc, issuer_url, client_id, token, saved.team, now_ms);
    selection.refreshed_at_ms = now_ms;
    errdefer if (comptime !host_target.is_wasm) if (selection.session) |unsaved| keepUnsavedSession(alloc, unsaved, error.TeamRequestFailed);

    var saves_new_login = true;
    if (selection.teams.items.len > 0) {
        if (checker) |team_checker| {
            if (saved_index) |index| try checkOneTeam(alloc, &selection, index, team_checker, cancel_flag);
            try checkTeams(alloc, &selection, team_checker, cancel_flag);
            if (cancel_flag.load(.seq_cst)) return error.Cancelled;
            const target_index = saved_index orelse team_readiness.defaultIndex(selection.teams.items, null);
            const target_state: ?team_readiness.State = if (target_index < selection.teams.items.len) selection.teams.items[target_index].state else null;
            const plan = team_readiness.afterSignIn(saved.present, target_state);
            saves_new_login = team_readiness.savesNewLogin(plan);
            sign_in_trace.record(.team_check, !saves_new_login, "outcome=sign_in plan={t}", .{plan});
        }
    }

    if (selection.teams.items.len == 0 or !saves_new_login) {
        try dropUnsavedLogin(alloc, transport, &selection, cancel_flag, .sign_in);
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;
    }
    return .{ .vercel = selection };
}

fn saveSignInWithBinding(
    alloc: Allocator,
    completion: SignInCompletion,
    gate: save_gate.SaveGate,
    binding: ?*oauth_session.RouteBinding,
) !oauth_session.SaveOutcome {
    const session = switch (completion) {
        .vercel => |selection| selection.session orelse return LoginError.NoSession,
        .chatgpt, .grok, .google => return error.InvalidSignInCompletion,
    };
    const outcome = try oauth_session.saveNewSessionGatedDetailedWith(alloc, session, gate, binding);
    auth_runtime.resetRequestPathCredentialVerification();
    if (outcome.replaced_shared_credential) {
        debug_trace.logf("auth", "sign-in replaced shared credential for account", .{});
    }
    return outcome;
}

fn saveSignIn(_: ?*anyopaque, alloc: Allocator, completion: SignInCompletion, gate: save_gate.SaveGate) !void {
    switch (completion) {
        .vercel => |selection| if (selection.session == null) {
            if (!gate.enter()) return error.Cancelled;
            return;
        },
        .chatgpt, .grok, .google => return error.InvalidSignInCompletion,
    }
    _ = try saveSignInWithBinding(alloc, completion, gate, null);
}

fn saveFxSignIn(raw_context: ?*anyopaque, alloc: Allocator, completion: SignInCompletion, gate: save_gate.SaveGate) !void {
    switch (completion) {
        .vercel => |selection| if (selection.session == null) {
            // An empty or unusable new login was already dropped without saving,
            // so never write `acct._` or overwrite the existing credential.
            if (!gate.enter()) return error.Cancelled;
            return;
        },
        .chatgpt, .grok, .google => return error.InvalidSignInCompletion,
    }
    const runtime = FxSignInContext.of(raw_context).runtime;
    runtime.mutex.lockUncancelable(io_mod.getIo());
    const binding = runtime.route_binding;
    runtime.mutex.unlock(io_mod.getIo());
    const outcome = try saveSignInWithBinding(alloc, completion, gate, binding);
    if (outcome.replaced_shared_credential) {
        runtime.mutex.lockUncancelable(io_mod.getIo());
        runtime.replaced_shared_credential = true;
        runtime.mutex.unlock(io_mod.getIo());
    }
}

/// Lists and checks the teams with a team sign-in's new login, on the
/// sign-in worker. A login that cannot use the team is revoked and left out
/// of the completion, so nothing saves it.
fn completeTeamSignIn(
    raw_context: ?*anyopaque,
    alloc: Allocator,
    transport: oauth_transport.Provider,
    issuer_url: []const u8,
    client_id: []const u8,
    token: *oauth.TokenSet,
) !SignInCompletion {
    const context = TeamSignInContext.of(raw_context);
    var fetched = try fetchTeamsForSignIn(alloc, transport, token.access_token, issuer_url);
    var selection: TeamSelection = .{ .teams = fetched.teams, .truncated = fetched.truncated, .truncation = fetched.truncation };
    fetched.teams = .empty;
    errdefer selection.deinit(alloc);
    const target_index = teamIndexById(selection.teams.items, context.team_id);
    if (target_index == null and selection.truncation != .none) return error.TeamRequestFailed;
    const target: ?*const Team = if (target_index) |index| &selection.teams.items[index] else null;
    const now_ms = io_mod.milliTimestamp();
    selection.session = try take_login_session(alloc, issuer_url, client_id, token, target, now_ms);
    selection.refreshed_at_ms = now_ms;
    errdefer if (comptime !host_target.is_wasm) if (selection.session) |unsaved| if (context.account_mismatch == null) keepUnsavedSession(alloc, unsaved, error.TeamRequestFailed);
    if (context.checker) |checker| {
        // The save rests on the team itself, so fx asks about it first, by
        // itself, with every try and no list time limit: a team past the
        // list's checks is never saved unchecked.
        if (target_index) |index| try checkOneTeam(alloc, &selection, index, checker, context.cancel_flag);
        // A login that cannot use its own team is revoked, so its other
        // teams need no requests.
        const target_state: ?team_readiness.State = if (target_index) |index| selection.teams.items[index].state else null;
        if (team_readiness.savesNewLogin(team_readiness.afterTeamSignIn(target_state))) {
            try checkTeams(alloc, &selection, checker, context.cancel_flag);
        }
    }

    const plan = team_readiness.afterTeamSignIn(if (target_index) |index| selection.teams.items[index].state else null);
    const saves = selection.teams.items.len > 0 and team_readiness.savesNewLogin(plan);
    sign_in_trace.record(.team_sso, !saves, "outcome=signed_in plan={t}", .{plan});
    if (!saves) {
        try dropUnsavedLogin(alloc, transport, &selection, context.cancel_flag, .team_sso);
        return .{ .vercel = selection };
    }

    if (accountMismatches(context.expected_account_id, selection.session.?.account_id)) {
        context.account_mismatch = try buildPendingAccountMismatch(
            alloc,
            &selection,
            context.expected_account_id.?,
        );
        sign_in_trace.record(.team_sso, true, "outcome=account_mismatch", .{});
        return LoginError.FxLoginAccountChanged;
    }

    return .{ .vercel = selection };
}

/// Signs out the new login of `selection`, which fx does not save, and takes
/// it out of `selection`. A cancel stops the revocation too, so the session
/// then stays in `selection`, for the caller to keep and revoke later. A
/// revocation that could work later is kept for the next fx login, fx
/// logout, or start.
fn dropUnsavedLogin(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    selection: *TeamSelection,
    cancel_flag: *const std.atomic.Value(bool),
    comptime kind: sign_in_trace.Kind,
) Allocator.Error!void {
    revokeLoggedOutSession(alloc, transport, selection.session.?) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (cancel_flag.load(.seq_cst)) return;
        const kept = if (comptime host_target.is_wasm)
            false
        else
            pending_revocation.retryable(err) and pending_revocation.keepUnleased(alloc, .fx_login, keptTokens(selection.session.?));
        debug_trace.logf("auth", "unsaved new login not revoked err={s} kept={}", .{ @errorName(err), kept });
        sign_in_trace.record(kind, true, "outcome=revoke_failed", .{});
    };
    var session = selection.session.?;
    selection.session = null;
    session.deinit(alloc);
}

/// Saves a team sign-in's new login as an isolated per-team SSO grant, when
/// `completeTeamSignIn` kept it, leaving sibling team credentials untouched.
fn saveTeamSignIn(raw_context: ?*anyopaque, alloc: Allocator, completion: SignInCompletion, gate: save_gate.SaveGate) !void {
    const binding: ?*oauth_session.RouteBinding = if (raw_context) |raw| TeamSignInContext.of(raw).route_binding else null;
    switch (completion) {
        .vercel => |selection| if (selection.session) |session| {
            const grant_id = try oauth_session.saveSsoGrantWith(alloc, session, gate, binding);
            auth_runtime.resetRequestPathCredentialVerification();
            if (raw_context) |raw| TeamSignInContext.of(raw).grant_id = grant_id;
        } else {
            // A login the team checks refused writes nothing, but its end is
            // ordered with a cancel all the same.
            if (!gate.enter()) return error.Cancelled;
        },
        .chatgpt, .grok, .google => return error.InvalidSignInCompletion,
    }
}

fn teamIndexById(teams: []const Team, team_id: []const u8) ?usize {
    for (teams, 0..) |team, index| {
        if (std.mem.eql(u8, team.id, team_id)) return index;
    }
    return null;
}

fn tokenDigest(token: []const u8) [std.crypto.hash.sha2.Sha256.digest_length]u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(token, &digest, .{});
    return digest;
}

/// The access token `completion` saves, or null when it holds no session.
fn completionAccessToken(completion: *const SignInCompletion) ?[]const u8 {
    return switch (completion.*) {
        .vercel => |*selection| if (selection.session) |*session| session.access_token else null,
        .chatgpt => |*session| session.access_token,
        .grok => |*session| session.access_token,
        .google => |*account| account.access_token,
    };
}

fn signInPersistenceError(err: anyerror) (Allocator.Error || error{CredentialPersistenceFailed}) {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.CredentialPersistenceFailed;
}

const supports_cli_interrupt = !builtin.is_test and switch (builtin.target.os.tag) {
    .windows, .wasi, .freestanding => false,
    else => true,
};

/// Which signal a `CliInterrupt` scope took. A hang-up wins over a Ctrl+C:
/// once the terminal is gone, fx ends quietly.
const CaughtSignal = enum(u8) {
    none,
    interrupt,
    hang_up,

    /// The error a CLI sign-in that the signal stopped ends with: 130 for
    /// Ctrl+C, 129 for a hang-up. Null when no signal came.
    pub fn stopError(self: CaughtSignal) ?error{ Interrupted, TerminalHungUp } {
        return switch (self) {
            .none => null,
            .interrupt => error.Interrupted,
            .hang_up => error.TerminalHungUp,
        };
    }
};

const CliInterruptOptions = struct {
    /// Also take SIGHUP, the terminal's hang-up.
    hang_up: bool = false,
    /// Set when a signal comes, so the request in flight stops. Borrowed: it
    /// outlives the scope.
    cancel: ?*std.atomic.Value(bool) = null,
};

/// Takes Ctrl+C (SIGINT), and with `hang_up` SIGHUP, while a CLI sign-in
/// runs, so the sign-in ends on its own terms instead of fx dying with a
/// granted login that nothing saved or revoked. A signal that starts
/// ignored, as `nohup` leaves SIGHUP, stays ignored. One scope is installed
/// at a time.
pub const CliInterrupt = if (supports_cli_interrupt) struct {
    var caught_signal = std.atomic.Value(CaughtSignal).init(.none);
    var cancel_target = std.atomic.Value(?*std.atomic.Value(bool)).init(null);
    var active_scope = std.atomic.Value(bool).init(false);

    fn handle(sig: std.posix.SIG) callconv(.c) void {
        if (sig == .HUP) {
            caught_signal.store(.hang_up, .seq_cst);
        } else {
            _ = caught_signal.cmpxchgStrong(.none, .interrupt, .seq_cst, .seq_cst);
        }
        if (cancel_target.load(.seq_cst)) |flag| flag.store(true, .seq_cst);
    }

    /// Returns the pending stop error recorded by an active `CliInterrupt.Scope`,
    /// or null when no scope is installed or no signal was caught.
    pub fn pendingStopError() ?error{ Interrupted, TerminalHungUp } {
        if (!active_scope.load(.acquire)) return null;
        return caught_signal.load(.seq_cst).stopError();
    }

    pub const Scope = struct {
        old_sigint: ?std.posix.Sigaction = null,
        old_sighup: ?std.posix.Sigaction = null,

        pub fn install(options: CliInterruptOptions) Scope {
            caught_signal.store(.none, .seq_cst);
            cancel_target.store(options.cancel, .seq_cst);
            const scope: Scope = .{
                .old_sigint = take(std.posix.SIG.INT),
                .old_sighup = if (options.hang_up) take(std.posix.SIG.HUP) else null,
            };
            if (scope.old_sigint != null or scope.old_sighup != null) {
                active_scope.store(true, .release);
            }
            return scope;
        }

        fn take(sig: std.posix.SIG) ?std.posix.Sigaction {
            const action: std.posix.Sigaction = .{
                .handler = .{ .handler = handle },
                .mask = std.posix.sigemptyset(),
                .flags = 0,
            };
            return signal_disposition.installUnlessIgnored(sig, &action);
        }

        pub fn deinit(self: *Scope) void {
            const had_handler = self.old_sigint != null or self.old_sighup != null;
            if (self.old_sigint) |*old| std.posix.sigaction(std.posix.SIG.INT, old, null);
            if (self.old_sighup) |*old| std.posix.sigaction(std.posix.SIG.HUP, old, null);
            self.* = .{};
            if (had_handler) active_scope.store(false, .release);
            cancel_target.store(null, .seq_cst);
        }

        pub fn caught(self: *const Scope) CaughtSignal {
            if (self.old_sigint == null and self.old_sighup == null) return .none;
            return caught_signal.load(.seq_cst);
        }
    };
} else struct {
    pub fn pendingStopError() ?error{ Interrupted, TerminalHungUp } {
        return null;
    }

    pub const Scope = struct {
        pub fn install(_: CliInterruptOptions) Scope {
            return .{};
        }
        pub fn deinit(_: *Scope) void {}
        pub fn caught(_: *const Scope) CaughtSignal {
            return .none;
        }
    };
};

/// What `runLogin` checks before it saves the new login.
pub const LoginCheck = struct {
    /// Checks the new login's team when a saved login would be replaced.
    /// Null saves without the check.
    checker: ?TeamChecker = null,
    /// Stops the check, such as when the terminal hangs up. Borrowed.
    cancel_flag: ?*std.atomic.Value(bool) = null,
    /// Gets why fx kept the saved login when `runLogin` returns
    /// `error.NewLoginKept`. The caller owns the text.
    kept_text: ?*?[]u8 = null,
};

/// Formats the CLI device-authorization prompt with terminal-safe escaping on
/// issuer-supplied URLs and user codes (`RULES.md` R4.6). Caller owns the
/// returned bytes and frees them with `alloc`.
fn formatDevicePrompt(alloc: Allocator, device: oauth.DeviceAuthorization) Allocator.Error![]u8 {
    const display_url = device.verification_uri_complete orelse device.verification_uri;
    return alloc.print("Open {f}\nCode: {f}\n\n", .{
        text_utils.terminalSafe(display_url),
        text_utils.terminalSafe(device.user_code),
    });
}

pub fn runLogin(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    url_opener: host.UrlOpener,
    check: LoginCheck,
) !void {
    // A hung-up terminal ends the sign-in before any request or address (`tests/tla/drivers/cli_hangup/cli_hangup.test.ts` "fx login vercel with stdin hung up and stdout captured prints no address and makes no request").
    try failIfTerminalHungUp(std.posix.STDIN_FILENO, std.posix.STDOUT_FILENO);
    var prepared = try prepareLogin(alloc, transport);
    defer prepared.deinit(alloc);

    const display_url = prepared.device.verification_uri_complete orelse prepared.device.verification_uri;
    const prompt_text = try formatDevicePrompt(alloc, prepared.device);
    defer alloc.free(prompt_text);
    try writeStdout(prompt_text);

    var browser_prompt = try BrowserOpenPrompt.init(display_url);
    try browser_prompt.writeWaitingMessage();

    const raw_token = try pollForTokenWithPrompt(
        alloc,
        transport,
        prepared.metadata,
        prepared.client_id,
        prepared.device,
        &browser_prompt,
        url_opener,
    );
    try finishCliLogin(alloc, transport, prepared.metadata, prepared.client_id, raw_token, check);
}

fn finishCliLogin(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    metadata: oauth.Metadata,
    client_id: []const u8,
    raw_token: oauth.TokenSet,
    check: LoginCheck,
) !void {
    // Install interrupt/hang-up handling immediately after token issuance and
    // wrap the raw token in `UncommittedGrant` so any failure before
    // `take_login_session` eagerly attempts `POST /oauth/revoke` (when not
    // interrupted/hung up) and falls back to `pending_revocation` if revocation
    // fails or is skipped (`S-11`, `CliHangup.tla` `GoneIsQuiet`).
    var never_cancelled = std.atomic.Value(bool).init(false);
    const cancel_flag = check.cancel_flag orelse &never_cancelled;
    var signals: CliInterrupt.Scope = .install(.{ .hang_up = true, .cancel = cancel_flag });
    defer signals.deinit();
    var cancellable_transport: oauth_transport.Cancellable = .{
        .inner = transport,
        .cancel_flag = cancel_flag,
    };
    const grant_transport = cancellable_transport.provider();
    var grant = uncommitted_grant.UncommittedGrant.initVercel(
        alloc,
        raw_token,
        grant_transport,
        metadata.revocation_endpoint,
        metadata.issuer,
        client_id,
    );
    grant.cancel_flag = cancel_flag;
    defer grant.deinit();
    const token = grant.tokenSet();

    var fetched = fetchTeamsForSignIn(alloc, grant_transport, token.access_token, metadata.issuer) catch |err| {
        if (signals.caught().stopError()) |stop_err| {
            cancel_flag.store(true, .seq_cst);
            return stop_err;
        }
        if (comptime !host_target.is_wasm) {
            if (terminal_hangup.terminalHungUp(std.posix.STDOUT_FILENO) or terminal_hangup.terminalHungUp(std.posix.STDIN_FILENO)) {
                cancel_flag.store(true, .seq_cst);
                return error.TerminalHungUp;
            }
        }
        return err;
    };
    var selection: TeamSelection = .{
        .teams = fetched.teams,
        .truncated = fetched.truncated,
        .truncation = fetched.truncation,
    };
    fetched.teams = .empty;
    defer selection.deinit(alloc);
    if (signals.caught().stopError()) |stop_err| return stop_err;

    const saved = savedLogin(alloc, selection.teams.items);
    const checker = if (saved.present) check.checker else null;
    if (selection.teams.items.len == 0 and checker == null) {
        // Return before `take_login_session` so `grant.deinit` revokes the new
        // tokens (or queues them) without persisting a login under `_`.
        return LoginError.NoTeams;
    }
    const preserve_for_replacement_check = saved.present and
        check.checker != null and
        selection.teams.items.len == 1 and
        !canAutoSelectSingleTeam(selection.teams.items[0]);
    const selected_team_index = if (preserve_for_replacement_check)
        @as(?usize, 0)
    else
        selectTeam(alloc, selection.teams.items, if (saved.team) |team| team.id else null) catch |err| {
            if (signals.caught().stopError()) |stop_err| {
                cancel_flag.store(true, .seq_cst);
                return stop_err;
            }
            if (err == error.TerminalHungUp or err == error.OutputReaderGone or err == error.Cancelled) {
                cancel_flag.store(true, .seq_cst);
            }
            return err;
        };
    if (signals.caught().stopError()) |stop_err| return stop_err;
    const selected_team = if (selected_team_index) |index| &selection.teams.items[index] else null;

    const now_ms = io_mod.milliTimestamp();
    // A grant that cannot become a session, such as one with an `expires_in`
    // of 0, fails here before the session takes the tokens; `grant.deinit` queues it.
    selection.session = try take_login_session(
        alloc,
        metadata.issuer,
        client_id,
        token,
        selected_team,
        now_ms,
    );
    var session_committed = false;
    defer if (!session_committed) {
        if (selection.session) |unsaved| {
            if (comptime !host_target.is_wasm) keepUnsavedSession(alloc, unsaved, error.CredentialPersistenceFailed);
        }
    };
    const session = selection.session.?;

    // The new login replaces a saved one only after AI Gateway serves the
    // team it is saved with (`tests/tla/team_readiness/TeamPick.tla`
    // RefusedTeamNeverReplacesLogin). Until the save, a Ctrl+C or a hang-up
    // would end fx with the new login live, so `signals` takes them: fx keeps
    // the saved login, keeps the new one to revoke, and exits 130 or 129
    // (`tests/e2e/cli.test.ts` "Ctrl+C during the new login's team check keeps
    // the earlier login, keeps the new one to revoke, and exits 130").
    if (checker) |team_checker| {
        checkBeforeReplacing(alloc, grant_transport, &selection, selected_team_index, team_checker, cancel_flag, check.kept_text, &signals) catch |err| {
            // `checkBeforeReplacing` already queued or dropped the unsaved session.
            session_committed = true;
            return err;
        };
    }
    if (signals.caught().stopError()) |err| {
        if (comptime !host_target.is_wasm) keepUnsavedSession(alloc, session, err);
        session_committed = true;
        return err;
    }

    const outcome = oauth_session.saveNewSessionGatedDetailedWith(alloc, session, save_gate.open, null) catch |err| {
        debug_trace.logf("auth", "sign-in session save failed err={s}", .{@errorName(err)});
        return signInPersistenceError(err);
    };
    session_committed = true;
    auth_runtime.resetRequestPathCredentialVerification();
    grant.markCommitted();
    if (outcome.replaced_shared_credential) {
        writeStdout(shared_credential_updated_notice ++ "\n") catch |err| {
            // The new login is already durably saved; do not report a save failure
            // if the informational stdout line cannot be written (R3.1).
            debug_trace.logf("auth", "shared credential notice write failed err={s}", .{@errorName(err)});
        };
    }
}

/// Checks the team at `target_index`, the person's pick, with the new login
/// of `selection` before it replaces the saved login. Returns when the new
/// login may be saved. Otherwise the new login is signed out, or kept to
/// revoke later, and the error says why: `error.NewLoginKept` with
/// `kept_text` set, owned by the caller, or the stop of a cancel or signal.
fn checkBeforeReplacing(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    selection: *TeamSelection,
    target_index: ?usize,
    checker: TeamChecker,
    cancel_flag: *std.atomic.Value(bool),
    kept_text: ?*?[]u8,
    signals: *const CliInterrupt.Scope,
) !void {
    const session = selection.session.?;
    if (target_index) |index| checkOneTeam(alloc, selection, index, checker, cancel_flag) catch |err| {
        keepUnsavedSession(alloc, session, err);
        return err;
    };
    if (cancel_flag.load(.acquire)) {
        const err = signals.caught().stopError() orelse error.Cancelled;
        keepUnsavedSession(alloc, session, err);
        return err;
    }
    const target: ?Team = if (target_index) |index| selection.teams.items[index] else null;
    const plan = team_readiness.afterSignIn(true, if (target) |team| team.state else null);
    sign_in_trace.record(.team_check, !team_readiness.savesNewLogin(plan), "outcome=new_login plan={t}", .{plan});
    if (team_readiness.savesNewLogin(plan)) return;

    if (kept_text) |out| out.* = newLoginKeptText(alloc, target) catch |err| {
        keepUnsavedSession(alloc, session, err);
        return err;
    };
    dropUnsavedLogin(alloc, transport, selection, cancel_flag, .team_check) catch |err| {
        keepUnsavedSession(alloc, selection.session.?, err);
        return err;
    };
    // A hang-up or a Ctrl+C stopped the sign-out: keep it for later.
    if (selection.session) |left| keepUnsavedSession(alloc, left, error.Cancelled);
    return signals.caught().stopError() orelse error.NewLoginKept;
}

/// Keeps a granted fx login that `runLogin` stops before it saves, unleased,
/// so the next fx login, fx logout, or TUI start revokes it at once
/// (`pending_revocation.keepUnleased`).
fn keepUnsavedLogin(alloc: Allocator, token: *const oauth.TokenSet, issuer: []const u8, client_id: []const u8, err: anyerror) void {
    const refresh = token.refresh_token orelse {
        debug_trace.logf("auth", "sign-in stopped before save err={s} kept=false reason=no_refresh_token", .{@errorName(err)});
        return;
    };
    const kept = pending_revocation.keepUnleased(alloc, .fx_login, .{
        .refresh_token = refresh,
        .access_token = token.access_token,
        .issuer = issuer,
        .client_id = client_id,
    });
    debug_trace.logf("auth", "sign-in stopped before save err={s} kept={}", .{ @errorName(err), kept });
}

/// `keepUnsavedLogin` for a login that is already a session.
fn keepUnsavedSession(alloc: Allocator, session: oauth_session.Session, err: anyerror) void {
    const kept = pending_revocation.keepUnleased(alloc, .fx_login, keptTokens(session));
    debug_trace.logf("auth", "sign-in stopped before save err={s} kept={}", .{ @errorName(err), kept });
}

/// Why fx kept the saved fx login and did not save a new one, with the team
/// the new login would have been saved with, or null when it had none. The
/// team's name and slug come from Vercel, so they are written terminal-safe.
/// The caller owns the returned text.
fn newLoginKeptText(alloc: Allocator, target: ?Team) Allocator.Error![]u8 {
    const kept = "fx kept your earlier login.";
    const team = target orelse return alloc.dupe(u8, "Vercel lists no team for the new login, so " ++ kept);
    const name = text_utils.terminalSafe(team.name);
    const slug = text_utils.terminalSafe(team.slug);
    const prefix = "{f} ({f}) cannot use AI Gateway: ";
    const not_checked = "fx could not check {f} ({f}) for the new login: ";
    const not_answered = "AI Gateway did not answer, or fx could not read its answer, so ";
    const try_again = " Try fx login again later.";
    return switch (team.state) {
        .refused => |refused| switch (refused.reason) {
            .no_access => alloc.print(prefix ++ "the new login has no access to the team (HTTP {d}). " ++ kept, .{ name, slug, refused.http_status }),
            .login_not_accepted_here => alloc.print(prefix ++ "AI Gateway did not accept the new login for the team (HTTP {d}). " ++ kept, .{ name, slug, refused.http_status }),
            .no_models => alloc.print(prefix ++ "AI Gateway lists no models for the team. " ++ kept, .{ name, slug }),
            .refused => alloc.print(prefix ++ "AI Gateway refused the team (HTTP {d}). " ++ kept, .{ name, slug, refused.http_status }),
        },
        .needs_team_sign_in => |needs| alloc.print("{f} ({f}) needs its own {s}sign-in for the new login, so " ++ kept ++ " Choose the team in the /login team list of fx to sign in to it.", .{ name, slug, if (needs.saml) "SAML " else "" }),
        .busy => |busy| if (busy.http_status != 0)
            alloc.print(not_checked ++ "AI Gateway answered HTTP {d} on every try, so " ++ kept ++ try_again, .{ name, slug, busy.http_status })
        else
            alloc.print(not_checked ++ not_answered ++ kept ++ try_again, .{ name, slug }),
        .unchecked => alloc.print(not_checked ++ not_answered ++ kept ++ try_again, .{ name, slug }),
        .usable => alloc.print("The new login was not saved for {f} ({f}), so " ++ kept, .{ name, slug }),
    };
}

/// The saved fx login as a sign-in sees it before it saves a new one.
const SavedLogin = struct {
    /// An fx login is saved, also one fx cannot read: a new login replaces
    /// it only after the new login's checks pass (`team_readiness.afterSignIn`).
    present: bool,
    /// The team the new login starts on, or null for the first team.
    team: ?*const Team,
};

/// Reads the saved fx login once for a sign-in. The team a new login starts
/// on keeps the person's team instead of the first team of the list: the
/// saved login's team, else the team fx kept when it retired the last login
/// (`oauth_session.loadKeptTeam`), when the new account's list has it. The
/// trace says why a login starts on the first team, without naming the team.
fn savedLogin(alloc: Allocator, teams: []const Team) SavedLogin {
    return savedLoginWith(alloc, teams, null);
}

fn savedLoginWith(alloc: Allocator, teams: []const Team, binding: ?*oauth_session.RouteBinding) SavedLogin {
    var saved = oauth_session.loadWith(alloc, binding) catch |err| {
        debug_trace.logf("auth", "saved login not read for the team choice err={s}", .{@errorName(err)});
        return .{ .present = true, .team = keptTeamStart(alloc, teams) };
    };
    defer if (saved) |*session| session.deinit(alloc);
    const session = saved orelse return .{ .present = false, .team = keptTeamStart(alloc, teams) };
    if (teams.len != 0 and (session.team_id != null or session.team_slug != null)) {
        return .{ .present = true, .team = startingTeam(teams, session.team_id, session.team_slug, "saved_login") };
    }
    return .{ .present = true, .team = keptTeamStart(alloc, teams) };
}

fn keptTeamStart(alloc: Allocator, teams: []const Team) ?*const Team {
    if (teams.len == 0) return null;
    var kept = oauth_session.loadKeptTeam(alloc) orelse {
        debug_trace.logf("auth", "sign-in starts on the first team reason=no_known_team", .{});
        return null;
    };
    defer kept.deinit(alloc);
    return startingTeam(teams, kept.id, kept.slug, "kept_team");
}

fn startingTeam(teams: []const Team, id: ?[]const u8, slug: ?[]const u8, comptime source: []const u8) ?*const Team {
    const team = teamIn(teams, id, slug) orelse {
        debug_trace.logf("auth", "sign-in starts on the first team reason=" ++ source ++ "_not_in_list", .{});
        return null;
    };
    debug_trace.logf("auth", "sign-in starts on a known team source=" ++ source, .{});
    return team;
}

/// The team in `teams` with the id `id`, else with the slug `slug`.
fn teamIn(teams: []const Team, id: ?[]const u8, slug: ?[]const u8) ?*const Team {
    if (id) |value| for (teams) |*team| {
        if (std.mem.eql(u8, team.id, value)) return team;
    };
    if (slug) |value| for (teams) |*team| {
        if (std.mem.eql(u8, team.slug, value)) return team;
    };
    return null;
}

fn take_login_session(
    alloc: Allocator,
    issuer_url: []const u8,
    client_id: []const u8,
    token: *oauth.TokenSet,
    selected_team: ?*const Team,
    now_ms: i64,
) !oauth_session.Session {
    const refresh_token = token.refresh_token orelse return LoginError.NoRefreshToken;
    const expires_at_ms = try oauth.expiryTimestampMs(now_ms, token.expires_in);
    const owned_issuer = try alloc.dupe(u8, issuer_url);
    errdefer alloc.free(owned_issuer);
    const owned_client_id = try alloc.dupe(u8, client_id);
    errdefer alloc.free(owned_client_id);
    const team_slug = if (selected_team) |team| try alloc.dupe(u8, team.slug) else null;
    errdefer if (team_slug) |value| alloc.free(value);
    const team_id = if (selected_team) |team| try alloc.dupe(u8, team.id) else null;
    errdefer if (team_id) |value| alloc.free(value);
    const scope = if (token.scope.len > 0) token.scope else try alloc.dupe(u8, oauth.default_scope);
    errdefer if (token.scope.len == 0) alloc.free(scope);

    const session = oauth_session.Session{
        .issuer = owned_issuer,
        .client_id = owned_client_id,
        .access_token = token.access_token,
        .refresh_token = refresh_token,
        .expires_at_ms = expires_at_ms,
        .scope = scope,
        .token_type = token.token_type,
        .team_slug = team_slug,
        .team_id = team_id,
        .account_id = token.account_id,
    };
    token.access_token = &.{};
    token.refresh_token = null;
    token.account_id = null;
    token.scope = &.{};
    token.token_type = &.{};
    if (oauth.missingGrantedScope(oauth.default_scope, session.scope)) |missing| {
        debug_trace.logf(
            "auth",
            "issuer reduced the grant missing_scope={s} granted={s}",
            .{ missing, session.scope },
        );
    }
    return session;
}

pub fn loadTeamSelection(
    alloc: Allocator,
    transport: oauth_transport.Provider,
) !TeamSelection {
    return loadTeamSelectionWith(alloc, transport, null);
}

pub fn loadTeamSelectionWith(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    binding: ?*oauth_session.RouteBinding,
) !TeamSelection {
    var refreshed_at_ms: ?i64 = null;
    var session = blk: {
        // Check read-only first so listing teams while signed out or holding a
        // fresh login does not open FX_HOME for write or create auth.lock.
        switch (try oauth_session.loadCheckedWith(alloc, binding)) {
            .none => return LoginError.NoSession,
            .use => |loaded| {
                if (!loaded.expired(io_mod.milliTimestamp())) break :blk loaded;
                var expired = loaded;
                expired.deinit(alloc);
            },
            .learn => |loaded| {
                var pending = loaded;
                pending.deinit(alloc);
            },
            .verify, .changed => {},
        }

        var mutation = (try oauth_session.beginExistingMutationWith(alloc, binding)) orelse return LoginError.NoSession;
        defer mutation.deinit();

        var loaded = (try mutation.load(alloc)) orelse return LoginError.NoSession;
        errdefer loaded.deinit(alloc);
        try credentials.readyOldLoginForPick(alloc, transport, &mutation, &loaded);
        if (loaded.expired(io_mod.milliTimestamp())) {
            try credentials.refreshFxSession(alloc, transport, &mutation, &loaded);
            refreshed_at_ms = io_mod.milliTimestamp();
        }
        break :blk loaded;
    };
    errdefer session.deinit(alloc);

    const fetched = try fetchTeamsWithMeta(alloc, transport, session.access_token, session.issuer);
    return .{
        .session = session,
        .refreshed_at_ms = refreshed_at_ms,
        .teams = fetched.teams,
        .truncated = fetched.truncated,
        .truncation = fetched.truncation,
    };
}

fn sameCredentialState(left: oauth_session.Session, right: oauth_session.Session) bool {
    return left.expires_at_ms == right.expires_at_ms and
        std.mem.eql(u8, left.issuer, right.issuer) and
        std.mem.eql(u8, left.client_id, right.client_id) and
        std.mem.eql(u8, left.access_token, right.access_token) and
        std.mem.eql(u8, left.refresh_token, right.refresh_token) and
        std.mem.eql(u8, left.scope, right.scope) and
        std.mem.eql(u8, left.token_type, right.token_type);
}

pub fn logout(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    before_revocation: ?oauth.BeforeRevocation,
) !LogoutResult {
    return logoutWith(alloc, transport, before_revocation, null);
}

fn logoutWith(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    before_revocation: ?oauth.BeforeRevocation,
    binding: ?*oauth_session.RouteBinding,
) !LogoutResult {
    var local = try logoutLocallyWith(alloc, binding);
    defer if (local.session) |*session| session.deinit(alloc);
    var result = local.result;
    if (local.session) |session| {
        if (before_revocation) |notice| notice.run(notice.context);
        revokeLoggedOutSession(alloc, transport, session) catch |err| {
            result.remote_revocation_failed = true;
            if (local.kept) |lease| {
                if (pending_revocation.retryable(err)) {
                    pending_revocation.release(alloc, .fx_login, session.refresh_token, lease);
                    result.retry_kept = true;
                } else {
                    pending_revocation.forget(alloc, .fx_login, session.refresh_token);
                }
            }
            return result;
        };
        if (local.kept != null) pending_revocation.forget(alloc, .fx_login, session.refresh_token);
    }
    return result;
}

/// The outcome of deleting the saved fx login session, with the deleted
/// session kept so its tokens can still be revoked.
pub const LocalLogout = struct {
    result: LogoutResult = .{},
    /// Owned by the caller when set; release it with `Session.deinit` using
    /// the allocator passed to `logoutLocally`.
    session: ?oauth_session.Session = null,
    /// The lease this fx holds on `session`'s tokens, kept to revoke later
    /// (`pending_revocation`), while it sends the revocation; null when they
    /// were not kept. Forget them once the revocation is confirmed.
    kept: ?pending_revocation.Lease = null,
};

fn logoutLocallyWith(
    alloc: Allocator,
    binding: ?*oauth_session.RouteBinding,
) LogoutError!LocalLogout {
    return logoutLocallyImpl(alloc, binding, true);
}

/// Like `logoutLocally`, leaving the Token Pass answer cleanup to the caller
/// so the interactive TUI can route the forget through its ordered Token Pass
/// background queue after any queued or in-flight save.
pub fn logoutLocallyDeferringTokenPassForgetWith(
    alloc: Allocator,
    binding: ?*oauth_session.RouteBinding,
) LogoutError!LocalLogout {
    return logoutLocallyImpl(alloc, binding, false);
}

fn logoutLocallyImpl(
    alloc: Allocator,
    binding: ?*oauth_session.RouteBinding,
    forget_token_pass: bool,
) LogoutError!LocalLogout {
    var session: ?oauth_session.Session = null;
    var session_load_failed = false;
    var kept: ?pending_revocation.Lease = null;
    const delete_result = blk: {
        var mutation = (oauth_session.beginLogoutMutationWith(alloc, binding) catch {
            return LogoutError.SessionDeleteFailed;
        }) orelse {
            oauth_session.clearEndedMarker();
            auth_runtime.resetRequestPathCredentialVerification();
            return .{};
        };
        defer mutation.deinit();
        session = mutation.load(alloc) catch |err| switch (err) {
            error.InvalidAuthSession => null,
            else => load: {
                session_load_failed = true;
                break :load null;
            },
        };
        // Kept before the login is deleted, so a revocation that never
        // completes still leaves the tokens for a later retry.
        if (session) |loaded| kept = pending_revocation.keep(alloc, .fx_login, keptTokens(loaded));
        const deleted = mutation.delete(alloc) catch oauth_session.DeleteResult{
            .local_cleanup_failed = true,
        };
        // Signing out forgets the team fx kept for the next sign-in.
        if (deleted.session_deleted) {
            if (mutation.forgetTeam()) |forgotten| {
                if (forgotten) debug_trace.logf("auth", "kept team forgotten reason=logout", .{});
            } else |err| {
                debug_trace.logf("auth", "kept team not forgotten err={s}", .{@errorName(err)});
            }
        }
        break :blk deleted;
    };
    // The Token Pass answer is saved under the login's account and its
    // gateway team, the team id or else the slug.
    if (forget_token_pass and delete_result.session_deleted) if (session) |gone| if (io_mod.homeDir()) |home| {
        token_pass_check.forgetSignedOut(alloc, home, .fx_login, null, gone.account_id, gone.team_id orelse gone.team_slug);
    };
    if (!delete_result.session_deleted) {
        if (kept != null) {
            // The login is still saved, so its tokens must not be revoked later.
            pending_revocation.forget(alloc, .fx_login, session.?.refresh_token);
            kept = null;
        }
        // The login is still saved, so callers must not revoke its remote tokens.
        if (session) |*s| s.deinit(alloc);
        session = null;
    }
    if (!delete_result.local_cleanup_failed) oauth_session.clearEndedMarker();
    auth_runtime.resetRequestPathCredentialVerification();
    return .{
        .result = .{
            .session_deleted = delete_result.session_deleted,
            .local_durability_failed = delete_result.local_cleanup_failed,
            .remote_revocation_failed = session_load_failed,
        },
        .session = session,
        .kept = kept,
    };
}

fn keptTokens(session: oauth_session.Session) pending_revocation.Tokens {
    return .{
        .refresh_token = session.refresh_token,
        .access_token = session.access_token,
        .issuer = session.issuer,
        .client_id = session.client_id,
    };
}

/// Revokes the fx login sign-outs that earlier logouts kept because the
/// issuer did not confirm them (`pending_revocation.retry`).
pub fn retryKeptSignOuts(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    before_revocation: ?oauth.BeforeRevocation,
) pending_revocation.RetryOutcome {
    return pending_revocation.retry(alloc, .fx_login, .{ .context = &transport, .run = revokeKept }, before_revocation);
}

fn revokeKept(context: *const anyopaque, alloc: Allocator, tokens: pending_revocation.Tokens) anyerror!void {
    const transport: *const oauth_transport.Provider = @ptrCast(@alignCast(context));
    if (tokens.access_token.len == 0 or tokens.issuer.len == 0 or tokens.client_id.len == 0) return error.KeptSignOutUnusable;
    return revokeTokens(alloc, transport.*, tokens.issuer, tokens.client_id, tokens.refresh_token, tokens.access_token);
}

/// Revokes a signed-out session's refresh and access tokens at its issuer.
pub fn revokeLoggedOutSession(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    session: oauth_session.Session,
) !void {
    return revokeTokens(alloc, transport, session.issuer, session.client_id, session.refresh_token, session.access_token);
}

fn revokeTokens(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    issuer: []const u8,
    client_id: []const u8,
    refresh_token: []const u8,
    access_token: []const u8,
) !void {
    var metadata = try oauth.discover(alloc, transport, issuer);
    defer metadata.deinit(alloc);
    const endpoint = metadata.revocation_endpoint orelse return error.RevocationEndpointMissing;
    try oauth_session.validateE2EEndpoint(issuer, endpoint);
    const refresh_result = oauth.revokeToken(
        alloc,
        transport,
        endpoint,
        client_id,
        refresh_token,
        .refresh_token,
    );
    const access_result = oauth.revokeToken(
        alloc,
        transport,
        endpoint,
        client_id,
        access_token,
        .access_token,
    );
    try refresh_result;
    try access_result;
}

fn pollForTokenWithPrompt(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    metadata: oauth.Metadata,
    client_id: []const u8,
    device: oauth.DeviceAuthorization,
    prompt: *BrowserOpenPrompt,
    url_opener: host.UrlOpener,
) !oauth.TokenSet {
    // The CLI owns this process's stdin and stdout, so only this wait checks
    // them for a hang-up and reads Enter from stdin; a `SignInRuntime` worker
    // keeps the defaults, which never read process stdio.
    return pollForTokenWithDeps(alloc, transport, metadata, client_id, device, prompt, .{
        .url_opener = url_opener,
        .terminal_hung_up = if (host_target.is_wasm) unavailableTerminalHungUp else realTerminalHungUp,
        .wait_for_enter = if (host_target.is_wasm) unavailableWaitForEnter else realWaitForEnter,
    });
}

const LoginPollDeps = struct {
    ctx: ?*anyopaque = null,
    now_ms: *const fn (?*anyopaque) i64 = realNowMs,
    poll_device_token: *const fn (
        ?*anyopaque,
        Allocator,
        oauth_transport.Provider,
        oauth.Metadata,
        []const u8,
        []const u8,
        *std.atomic.Value(bool),
        std.Io.Clock.Timestamp,
    ) anyerror!oauth.PollResult = realPollDeviceToken,
    sleep_ms: *const fn (?*anyopaque, u64) void = realSleepMs,
    terminal_hung_up: *const fn (?*anyopaque) error{TerminalHungUp}!void = unavailableTerminalHungUp,
    wait_for_enter: *const fn (?*anyopaque, u64) error{TerminalHungUp}!bool = unavailableWaitForEnter,
    url_opener: host.UrlOpener = host.unavailable_url_opener,
    is_cancelled: *const fn (?*anyopaque) bool = neverCancelled,
    cancel_flag: ?*std.atomic.Value(bool) = null,
    request_timeout_ms: i64 = poll_request_timeout_ms,
    /// Where a token the provider granted after a cancel goes, so its owner
    /// can revoke it. Null drops it.
    granted_after_cancel: ?*?oauth.TokenSet = null,
};

const LoginPollState = struct {
    expires_at_ms: i64,
    interval_ms: u64,
    next_poll_at_ms: i64,
    transient_failures: u32 = 0,

    fn init(deps: LoginPollDeps, device: oauth.DeviceAuthorization) !LoginPollState {
        const now_ms = deps.now_ms(deps.ctx);
        return .{
            .expires_at_ms = try oauth.expiryTimestampMs(now_ms, device.expires_in),
            .interval_ms = try poll_interval_ms(device.interval),
            .next_poll_at_ms = now_ms,
        };
    }

    fn scheduleNext(self: *LoginPollState, now_ms: i64) !void {
        return self.scheduleNextAfter(now_ms, self.interval_ms);
    }

    fn scheduleNextAfter(self: *LoginPollState, now_ms: i64, delay_ms: u64) !void {
        const signed_delay_ms = std.math.cast(i64, delay_ms) orelse
            return oauth.OAuthError.InvalidOAuthResponse;
        self.next_poll_at_ms = std.math.add(i64, now_ms, signed_delay_ms) catch
            return oauth.OAuthError.InvalidOAuthResponse;
    }

    fn waitMs(self: LoginPollState, now_ms: i64) u64 {
        if (now_ms >= self.next_poll_at_ms) return 0;
        return @intCast(self.next_poll_at_ms - now_ms);
    }
};

const LoginPollStep = union(enum) {
    waiting,
    succeeded: oauth.TokenSet,
};

fn pollForTokenWithDeps(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    metadata: oauth.Metadata,
    client_id: []const u8,
    device: oauth.DeviceAuthorization,
    prompt: *BrowserOpenPrompt,
    deps: LoginPollDeps,
) !oauth.TokenSet {
    var state = try LoginPollState.init(deps, device);
    while (true) {
        switch (try pollTokenStep(alloc, transport, metadata, client_id, device, deps, &state)) {
            .succeeded => |token| return token,
            .waiting => {
                const wait_ms = state.waitMs(deps.now_ms(deps.ctx));
                if (wait_ms > 0) try waitBetweenPolls(alloc, prompt, deps, wait_ms);
            },
        }
    }
}

fn pollTokenStep(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    metadata: oauth.Metadata,
    client_id: []const u8,
    device: oauth.DeviceAuthorization,
    deps: LoginPollDeps,
    state: *LoginPollState,
) !LoginPollStep {
    const now_ms = deps.now_ms(deps.ctx);
    if (now_ms >= state.expires_at_ms) return LoginError.LoginTimedOut;
    if (pollCancelled(deps)) return error.Cancelled;
    if (now_ms < state.next_poll_at_ms) return .waiting;

    var local_cancel_flag = std.atomic.Value(bool).init(false);
    const cancel_flag = deps.cancel_flag orelse &local_cancel_flag;
    const timeout_ms = @min(deps.request_timeout_ms, state.expires_at_ms - now_ms);
    const deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = .awake,
        .raw = .fromMilliseconds(timeout_ms),
    });
    const poll_result = deps.poll_device_token(
        deps.ctx,
        alloc,
        transport,
        metadata,
        client_id,
        device.device_code,
        cancel_flag,
        deadline,
    ) catch |err| {
        if (err != oauth.OAuthError.OAuthTemporarilyUnavailable) return err;
        if (pollCancelled(deps)) return error.Cancelled;
        const after_ms = deps.now_ms(deps.ctx);
        if (after_ms >= state.expires_at_ms) return LoginError.LoginTimedOut;
        const shift: u6 = @intCast(@min(state.transient_failures, 4));
        state.transient_failures +|= 1;
        const cap_ms = @max(state.interval_ms, max_transient_poll_backoff_ms);
        const backoff_ms = @min(state.interval_ms *| (@as(u64, 1) << shift), cap_ms);
        const remaining_ms: u64 = @intCast(state.expires_at_ms - after_ms);
        const delay_ms = @min(backoff_ms, remaining_ms);
        try state.scheduleNextAfter(after_ms, delay_ms);
        debug_trace.logf("auth", "sign-in poll transient failure attempt={d} retry_ms={d}", .{ state.transient_failures, delay_ms });
        return .waiting;
    };
    state.transient_failures = 0;
    switch (poll_result) {
        .success => |token| {
            if (pollCancelled(deps)) {
                var owned = token;
                if (deps.granted_after_cancel) |slot| {
                    if (slot.* == null) {
                        slot.* = owned;
                        debug_trace.logf("auth", "sign-in poll kept granted token after cancel to revoke it", .{});
                        return error.Cancelled;
                    }
                }
                owned.deinit(alloc);
                debug_trace.logf("auth", "sign-in poll discarded granted token after cancel", .{});
                return error.Cancelled;
            }
            return .{ .succeeded = token };
        },
        .pending => {},
        .slow_down => {
            state.interval_ms = std.math.add(u64, state.interval_ms, 5 * std.time.ms_per_s) catch
                return oauth.OAuthError.InvalidOAuthResponse;
            if (state.interval_ms > max_poll_interval_ms) return oauth.OAuthError.InvalidOAuthResponse;
        },
    }
    try state.scheduleNext(deps.now_ms(deps.ctx));
    return .waiting;
}

fn poll_interval_ms(interval_seconds: i64) oauth.OAuthError!u64 {
    const seconds = @max(interval_seconds, 1);
    const signed_interval_ms = std.math.mul(i64, seconds, std.time.ms_per_s) catch
        return oauth.OAuthError.InvalidOAuthResponse;
    const interval_ms = std.math.cast(u64, signed_interval_ms) orelse
        return oauth.OAuthError.InvalidOAuthResponse;
    if (interval_ms > max_poll_interval_ms) return oauth.OAuthError.InvalidOAuthResponse;
    return interval_ms;
}

fn waitBetweenPolls(
    alloc: Allocator,
    prompt: *BrowserOpenPrompt,
    deps: LoginPollDeps,
    interval_ms: u64,
) error{ Cancelled, TerminalHungUp }!void {
    var remaining_ms = interval_ms;
    while (remaining_ms > 0) {
        if (pollCancelled(deps)) return error.Cancelled;
        try deps.terminal_hung_up(deps.ctx);
        const slice_ms = @min(remaining_ms, poll_wait_slice_ms);
        if (prompt.enabled and !prompt.opened) {
            if (try deps.wait_for_enter(deps.ctx, slice_ms)) {
                prompt.opened = true;
                _ = deps.url_opener.open(alloc, prompt.url) catch false;
            }
        } else {
            deps.sleep_ms(deps.ctx, slice_ms);
        }
        remaining_ms -= slice_ms;
    }
    if (pollCancelled(deps)) return error.Cancelled;
}

/// Ends a login wait when the terminal hung up, so fx exits 129 quietly
/// (`tests/tla/cli_hangup/CliHangup.tla` `GoneIsQuiet`). A login passes `null`
/// for stdin while its own stdin reader still reads it, since that reader sees
/// the hang-up itself, and passes stdin once that reader has closed.
pub fn failIfTerminalHungUp(stdin: ?std.posix.fd_t, stdout: std.posix.fd_t) error{TerminalHungUp}!void {
    if (stdin) |fd| {
        if (terminal_hangup.terminalHungUp(fd)) return error.TerminalHungUp;
    }
    if (terminal_hangup.terminalHungUp(stdout)) return error.TerminalHungUp;
}

fn realTerminalHungUp(_: ?*anyopaque) error{TerminalHungUp}!void {
    return failIfTerminalHungUp(std.posix.STDIN_FILENO, std.posix.STDOUT_FILENO);
}

fn unavailableTerminalHungUp(_: ?*anyopaque) error{TerminalHungUp}!void {}

fn pollCancelled(deps: LoginPollDeps) bool {
    if (deps.is_cancelled(deps.ctx)) return true;
    const flag = deps.cancel_flag orelse return false;
    return flag.load(.seq_cst);
}

const BrowserOpenPrompt = struct {
    url: []const u8,
    enabled: bool = false,
    opened: bool = false,

    fn init(url: []const u8) !BrowserOpenPrompt {
        return initFromStdin(url, std.Io.File.stdin());
    }

    /// A stdin that hung up ends the sign-in before a browser can open (`tests/tla/drivers/cli_hangup/cli_hangup.test.ts`
    /// "fx login vercel with stdin hung up and stdout captured prints no address and makes no request", which asserts that no browser opens).
    fn initFromStdin(url: []const u8, stdin: std.Io.File) !BrowserOpenPrompt {
        if (terminal_hangup.terminalHungUp(stdin.handle)) return error.TerminalHungUp;
        const stdin_is_tty = try stdin.isTty(io_mod.getIo());
        return .{
            .url = url,
            .enabled = browserOpenEnabled(io_mod.getenv("FX_NO_OPEN_BROWSER") != null, stdin_is_tty, host.current()),
        };
    }

    fn writeWaitingMessage(self: BrowserOpenPrompt) !void {
        if (self.enabled) {
            try writeStdout("Waiting for authentication. press enter to open this in your browser, or use the URL manually.\n");
        } else {
            try writeStdout("Waiting for authentication...\n");
        }
    }
};

fn browserOpenEnabled(no_open_browser: bool, stdin_is_tty: bool, host_capabilities: host.Capabilities) bool {
    return !no_open_browser and stdin_is_tty and host_capabilities.native_url_open;
}

fn realNowMs(_: ?*anyopaque) i64 {
    return io_mod.milliTimestamp();
}

fn realPollDeviceToken(
    _: ?*anyopaque,
    alloc: Allocator,
    transport: oauth_transport.Provider,
    metadata: oauth.Metadata,
    client_id: []const u8,
    device_code: []const u8,
    cancel_flag: *std.atomic.Value(bool),
    deadline: std.Io.Clock.Timestamp,
) !oauth.PollResult {
    return oauth.pollDeviceTokenBounded(
        alloc,
        transport,
        metadata,
        client_id,
        device_code,
        cancel_flag,
        deadline,
    );
}

fn neverCancelled(_: ?*anyopaque) bool {
    return false;
}

fn realSleepMs(_: ?*anyopaque, ms: u64) void {
    io_mod.sleep(ms *| std.time.ns_per_ms);
}

/// Reads no input, so it sleeps out the wait and reports no Enter. Returning at
/// once would spin `waitBetweenPolls` when a caller enables the prompt without
/// a reader (RULES R3.9).
fn unavailableWaitForEnter(_: ?*anyopaque, timeout_ms: u64) error{TerminalHungUp}!bool {
    realSleepMs(null, timeout_ms);
    return false;
}

fn realWaitForEnter(_: ?*anyopaque, timeout_ms: u64) error{TerminalHungUp}!bool {
    return waitForEnterFrom(
        std.posix.STDIN_FILENO,
        timeout_ms,
        std.posix.poll,
        std.posix.read,
        terminal_hangup.terminalGone,
        terminal_hangup.terminalInputGone,
        io_mod.sleep,
    );
}

/// Waits up to `timeout_ms` for Enter on `fd`. The poll, read, hang-up checks,
/// and sleep are parameters, so a test can script them and count the calls.
fn waitForEnterFrom(
    fd: std.posix.fd_t,
    timeout_ms: u64,
    comptime pollFn: anytype,
    comptime readFn: anytype,
    comptime goneFn: anytype,
    comptime inputGoneFn: anytype,
    comptime sleepFn: anytype,
) error{TerminalHungUp}!bool {
    var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    const timeout: i32 = @intCast(@min(timeout_ms, @as(u64, @intCast(std.math.maxInt(i32)))));
    const slice_ns = timeout_ms *| std.time.ns_per_ms;
    const ready = pollFn(&fds, timeout) catch {
        sleepFn(slice_ns);
        return false;
    };
    if (ready == 0) return false;
    if ((fds[0].revents & std.posix.POLL.IN) == 0) {
        // A hang-up with no input: a live terminal waits out its slice, so the wait cannot spin.
        if (inputGoneFn(fd)) return error.TerminalHungUp;
        sleepFn(slice_ns);
        return false;
    }
    var chunk: [512]u8 = undefined;
    var saw_bytes = false;
    while (true) {
        const n = readFn(fd, &chunk) catch |err| {
            if (goneFn(fd, err)) return error.TerminalHungUp;
            sleepFn(slice_ns);
            return false;
        };
        if (n == 0) {
            if (inputGoneFn(fd)) return error.TerminalHungUp;
            // Partial non-newline bytes followed by EOF (e.g. `a\x04`) are not Enter;
            // an immediate EOF with zero bytes read preserves the existing contract.
            return !saw_bytes;
        }
        saw_bytes = true;
        if (std.mem.findScalar(u8, chunk[0..n], '\n') != null) return true;
        // On a POSIX canonical PTY, `a` followed by Ctrl+D flushes `"a"` without
        // a newline; re-poll non-blockingly so we do not block on a second readFn
        // until another newline or Ctrl+D arrives (`T03-08`).
        fds[0].revents = 0;
        const more = pollFn(&fds, 0) catch return false;
        if (more == 0 or (fds[0].revents & std.posix.POLL.IN) == 0) return false;
    }
}

const FetchedTeams = struct {
    teams: std.ArrayList(Team) = .empty,
    truncated: bool = false,
    truncation: TruncationReason = .none,
};

/// The team list a sign-in needs. When page 1 cannot load, the sign-in fails
/// and saves nothing, so no login is saved without its team. Out of memory and
/// a cancel keep their own errors.
fn fetchTeamsForSignIn(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    access_token: []const u8,
    issuer_url: []const u8,
) !FetchedTeams {
    return fetchTeamsWithMeta(alloc, transport, access_token, issuer_url) catch |err| {
        // The wasm host's error set has no `Cancelled`, so compare as `anyerror`.
        const any_err: anyerror = err;
        if (any_err == error.OutOfMemory or any_err == error.Cancelled) return err;
        debug_trace.logf("auth", "sign-in team list not loaded err={s}", .{@errorName(err)});
        return error.TeamRequestFailed;
    };
}

/// Lists the account's teams through `transport`, returning the teams without
/// the truncation flag for callers that only need the list.
fn fetchTeams(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    access_token: []const u8,
    issuer_url: []const u8,
) !std.ArrayList(Team) {
    const fetched = try fetchTeamsWithMeta(alloc, transport, access_token, issuer_url);
    return fetched.teams;
}

/// Lists the account's teams through `transport`, which bounds each request
/// with a deadline and the caller's cancel flag. `/v2/teams` returns up to
/// `teams_page_limit` teams at a time; fx follows `pagination.next` (exact
/// 64-bit integer digit strings or opaque string cursors) up to
/// `max_team_pages` pages, deduplicating by `team.id` (first occurrence wins).
/// On page-cap exhaustion, cursor loop, or a page 2+ fetch/parse failure
/// (other than `OutOfMemory` / `Cancelled`), already-fetched teams are
/// preserved with `truncated = true`.
fn fetchTeamsWithMeta(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    access_token: []const u8,
    issuer_url: []const u8,
) !FetchedTeams {
    const e2e_endpoint = if (oauth_session.isLoopbackE2EIssuer(issuer_url))
        try alloc.print("{s}/v2/teams", .{issuer_url})
    else
        null;
    defer if (e2e_endpoint) |endpoint| alloc.free(endpoint);
    const endpoint = e2e_endpoint orelse teams_endpoint;

    var teams: std.ArrayList(Team) = .empty;
    errdefer freeTeams(alloc, &teams);
    // Keys borrow from heap-allocated `teams.items[i].id` slices.
    var seen_ids: std.StringHashMapUnmanaged(void) = .empty;
    defer seen_ids.deinit(alloc);
    var seen_cursors: std.ArrayList([]u8) = .empty;
    defer {
        for (seen_cursors.items) |cursor| secret.zeroAndFree(alloc, cursor);
        seen_cursors.deinit(alloc);
    }

    var until: ?[]const u8 = null;
    var pages: usize = 0;
    var truncation: TruncationReason = .none;
    for (0..max_team_pages) |page| {
        const url = try buildTeamsPageUrl(alloc, endpoint, until);
        defer alloc.free(url);
        const body = fetchTeamsPage(alloc, transport, access_token, url) catch |err| {
            const any_err: anyerror = err;
            if (page == 0 or any_err == error.OutOfMemory or any_err == error.Cancelled) return err;
            debug_trace.logf("auth", "team list page {d} failed err={s}; keeping {d} teams", .{ page + 1, @errorName(err), teams.items.len });
            truncation = .incomplete;
            break;
        };
        // The page can quote the access token (R4.8).
        defer secret.zeroAndFree(alloc, body);
        var hit_cap = false;
        const next = parseTeamsPageWithSeen(alloc, body, &teams, &seen_ids, &hit_cap) catch |err| {
            const any_err: anyerror = err;
            if (page == 0 or any_err == error.OutOfMemory) return err;
            debug_trace.logf("auth", "team list page {d} parse failed err={s}; keeping {d} teams", .{ page + 1, @errorName(err), teams.items.len });
            truncation = .incomplete;
            break;
        };
        pages = page + 1;
        if (hit_cap) {
            next.deinit(alloc);
            debug_trace.logf("auth", "team list cut at {d} teams page={d}", .{ max_total_teams, pages });
            truncation = .limit_reached;
            break;
        }
        const cursor = switch (next) {
            .cursor => |value| value,
            .none => break,
            .invalid => {
                debug_trace.logf("auth", "team list cursor invalid page={d} teams={d}", .{ pages, teams.items.len });
                truncation = .incomplete;
                break;
            },
        };
        if (teams.items.len >= max_total_teams) {
            secret.zeroAndFree(alloc, cursor);
            debug_trace.logf("auth", "team list cut at {d} teams page={d}", .{ max_total_teams, pages });
            truncation = .limit_reached;
            break;
        }
        if (containsCursor(seen_cursors.items, cursor)) {
            secret.zeroAndFree(alloc, cursor);
            debug_trace.logf("auth", "team list cursor loop detected page={d} teams={d}", .{ pages, teams.items.len });
            truncation = .incomplete;
            break;
        }
        if (page + 1 == max_team_pages) {
            secret.zeroAndFree(alloc, cursor);
            debug_trace.logf("auth", "team list cut at {d} pages teams={d}", .{ max_team_pages, teams.items.len });
            truncation = .limit_reached;
            break;
        }
        seen_cursors.append(alloc, cursor) catch |err| {
            secret.zeroAndFree(alloc, cursor);
            return err;
        };
        until = seen_cursors.items[seen_cursors.items.len - 1];
    }
    var limited: usize = 0;
    for (teams.items) |team| {
        if (team.listed.limited) limited += 1;
    }
    const truncated = truncation != .none;
    sign_in_trace.record(.team_list, truncated, "outcome={s} teams={d} pages={d} limited={d}", .{
        if (truncated) "truncated" else "loaded",
        teams.items.len,
        pages,
        limited,
    });
    return .{ .teams = teams, .truncated = truncated, .truncation = truncation };
}

fn buildTeamsPageUrl(alloc: Allocator, endpoint: []const u8, until: ?[]const u8) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    out.writer.print("{s}?limit={d}", .{ endpoint, teams_page_limit }) catch return error.OutOfMemory;
    if (until) |cursor| {
        var form: oauth.FormBody = .{ .first = false };
        form.append(&out.writer, "until", cursor) catch return error.OutOfMemory;
    }
    return out.toOwnedSlice();
}

fn containsCursor(cursors: []const []u8, needle: []const u8) bool {
    for (cursors) |cursor| {
        if (std.mem.eql(u8, cursor, needle)) return true;
    }
    return false;
}

/// One page of `/v2/teams`. The caller owns the returned body and frees it
/// with `secret.zeroAndFree`.
fn fetchTeamsPage(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    access_token: []const u8,
    url: []const u8,
) ![]u8 {
    const auth_header = try secret.allocPrint(alloc, "Bearer {s}", .{access_token});
    defer secret.zeroAndFree(alloc, auth_header);

    const request: oauth_transport.Request = .{
        .method = .get,
        .url = url,
        .authorization = auth_header,
        .max_response_bytes = teams_page_first_max_bytes,
    };
    var response = transport.execute(alloc, request) catch |err| retry: {
        if (err != error.OAuthResponseTooLarge) return err;
        debug_trace.logf("auth", "team page asked again reason=reply_over_cap cap_bytes={d}", .{teams_page_first_max_bytes});
        var larger = request;
        larger.max_response_bytes = teams_response_max_bytes;
        break :retry try transport.execute(alloc, larger);
    };
    defer response.deinit(alloc);
    if (response.disposition != .accepted) return error.TeamRequestFailed;
    return response.takeBody();
}

const NextCursor = union(enum) {
    none,
    cursor: []u8,
    invalid,

    fn deinit(self: NextCursor, alloc: Allocator) void {
        switch (self) {
            .cursor => |value| secret.zeroAndFree(alloc, value),
            .none, .invalid => {},
        }
    }
};

/// Adds the teams of one `/v2/teams` page to `teams` and returns its parsed
/// `pagination.next` cursor status. Caller owns `.cursor` bytes and frees them
/// via `NextCursor.deinit` (or `alloc.free` / `secret.zeroAndFree`).
fn parseTeamsPage(alloc: Allocator, bytes: []const u8, teams: *std.ArrayList(Team)) !NextCursor {
    return parseTeamsPageWithSeen(alloc, bytes, teams, null, null);
}

fn parseTeamsPageWithSeen(
    alloc: Allocator,
    bytes: []const u8,
    teams: *std.ArrayList(Team),
    seen_ids: ?*std.StringHashMapUnmanaged(void),
    hit_cap: ?*bool,
) !NextCursor {
    // The page can quote the access token, and a JSON escape decodes it
    // only in the parse, so the parse lives on a scratch arena that is wiped
    // before it gives its blocks back (R4.8). `dupeTeam` copies every field
    // a team keeps onto `alloc`, so no team points into the scratch arena.
    // `.parse_numbers = false` keeps `pagination.next` as exact raw digits
    // with no `f64` precision loss.
    var wiping: secret.Wiping = .init(alloc);
    var scratch: std.heap.ArenaAllocator = .init(wiping.allocator());
    defer scratch.deinit();
    const root = try std.json.parseFromSliceLeaky(std.json.Value, scratch.allocator(), bytes, .{ .parse_numbers = false });

    if (root != .object) return error.InvalidTeamsResponse;
    const teams_value = root.object.get("teams") orelse return error.InvalidTeamsResponse;
    if (teams_value != .array) return error.InvalidTeamsResponse;

    for (teams_value.array.items) |entry| {
        if (entry != .object) continue;
        const id = entry.object.get("id") orelse continue;
        const slug = entry.object.get("slug") orelse continue;
        if (id != .string or slug != .string) continue;
        // fx sends the id or the slug as the team and saves the slug, so a
        // team whose id or slug it could not send is left out.
        if (!types.validGatewayTeam(id.string) or !types.validGatewayTeam(slug.string)) {
            debug_trace.logf("auth", "team list entry skipped reason=invalid_team_id_or_slug", .{});
            continue;
        }
        if (seen_ids) |seen| {
            if (seen.contains(id.string)) continue;
        }
        if (teams.items.len >= max_total_teams) {
            if (hit_cap) |flag| flag.* = true;
            break;
        }
        // The picker and the team notices show the name, so a name that
        // exceeds the cap or would not draw as it is shows as the slug.
        const name_value = entry.object.get("name");
        const name = if (name_value != null and name_value.? == .string and name_value.?.string.len > 0 and
            name_value.?.string.len <= max_team_name_bytes and
            text_utils.isTerminalSafe(name_value.?.string))
            name_value.?.string
        else
            slug.string;
        var team = try dupeTeam(alloc, id.string, slug.string, name, listedOf(entry.object));
        errdefer team.deinit(alloc);
        try teams.append(alloc, team);
        errdefer _ = teams.pop();
        if (seen_ids) |seen| {
            try seen.put(alloc, team.id, {});
        }
    }
    return try nextPageCursor(alloc, root.object);
}

/// The teams of one page, as a list the caller owns.
fn parseTeams(alloc: Allocator, bytes: []const u8) !std.ArrayList(Team) {
    var teams: std.ArrayList(Team) = .empty;
    errdefer freeTeams(alloc, &teams);
    (try parseTeamsPage(alloc, bytes, &teams)).deinit(alloc);
    return teams;
}

/// What the team list says about the login's access: `limited` with its
/// `limitedBy` reasons, and whether the team enforces SAML.
fn listedOf(entry: std.json.ObjectMap) team_readiness.Listed {
    var listed: team_readiness.Listed = .{};
    if (entry.get("limited")) |limited| listed.limited = limited == .bool and limited.bool;
    if (entry.get("limitedBy")) |reasons| if (reasons == .array) for (reasons.array.items) |reason| {
        if (reason != .string) continue;
        if (std.mem.eql(u8, reason.string, "scope")) listed.limited_by.scope = true;
        if (std.mem.eql(u8, reason.string, "mfa")) listed.limited_by.mfa = true;
        if (std.mem.eql(u8, reason.string, "invalidated")) listed.limited_by.invalidated = true;
    };
    if (entry.get("saml")) |saml| if (saml == .object) if (saml.object.get("enforced")) |enforced| {
        listed.saml_enforced = enforced == .bool and enforced.bool;
    };
    return listed;
}

fn nextPageCursor(alloc: Allocator, page: std.json.ObjectMap) Allocator.Error!NextCursor {
    const pagination = page.get("pagination") orelse return .none;
    if (pagination != .object) return .none;
    const next = pagination.object.get("next") orelse return .none;
    return switch (next) {
        .null => .none,
        .string => |value| blk: {
            if (value.len == 0) break :blk .none;
            if (value.len > max_team_cursor_bytes) break :blk .invalid;
            for (value) |byte| {
                if (byte <= 0x20 or byte == 0x7f) break :blk .invalid;
            }
            break :blk .{ .cursor = try alloc.dupe(u8, value) };
        },
        .number_string => |raw| blk: {
            // Preserve exact raw decimal digits for strictly positive u64 values
            // (no float parsing or precision loss; 0 ends pagination, while
            // negatives, fractions, and overflowing digits mark the list incomplete).
            if (raw.len == 0 or raw.len > 20) break :blk .invalid;
            for (raw) |byte| {
                if (!std.ascii.isDigit(byte)) break :blk .invalid;
            }
            const parsed = std.fmt.parseUnsigned(u64, raw, 10) catch break :blk .invalid;
            if (parsed == 0) break :blk .none;
            break :blk .{ .cursor = try alloc.dupe(u8, raw) };
        },
        else => .invalid,
    };
}

fn canAutoSelectSingleTeam(team: Team) bool {
    if (team.listed.limited) return false;
    return switch (team.state) {
        .refused, .needs_team_sign_in => false,
        .unchecked, .usable, .busy => true,
    };
}

fn autoSelectSingleTeam(teams: []const Team) ?usize {
    if (teams.len != 1) return null;
    return if (canAutoSelectSingleTeam(teams[0])) 0 else null;
}

fn selectTeam(alloc: Allocator, teams: []const Team, current: ?[]const u8) !?usize {
    if (teams.len == 0) return null;
    if (autoSelectSingleTeam(teams)) |index| return index;
    if (comptime !host_target.is_wasm) {
        // A hung-up terminal ends the choice before the picker writes its list (`tests/tla/cli_hangup/CliHangup.tla` `GoneIsQuiet`).
        try failIfTerminalHungUp(std.posix.STDIN_FILENO, std.posix.STDOUT_FILENO);
    }

    const current_index = currentTeamIndex(teams, current);
    const default_index = team_readiness.defaultIndex(teams, current_index);
    const interactive = canUseInteractiveTeamPicker();
    if (!interactive and teams.len == 1 and !canAutoSelectSingleTeam(teams[0])) {
        const only = teams[0];
        if (only.listed.limited or only.state == .needs_team_sign_in) return error.TeamNeedsSignIn;
        if (only.state == .refused) return error.TeamValidationFailed;
        return error.NotATerminal;
    }
    const index = if (interactive)
        selectTeamInteractive(alloc, teams, default_index, current_index) catch |err| switch (err) {
            error.NotATerminal => try selectTeamByLine(alloc, teams, default_index),
            else => return err,
        }
    else
        try selectTeamByLine(alloc, teams, default_index);
    return index;
}

fn currentTeamIndex(teams: []const Team, current: ?[]const u8) ?usize {
    const needle = current orelse return null;
    for (teams, 0..) |team, i| {
        if (std.mem.eql(u8, team.id, needle) or std.mem.eql(u8, team.slug, needle)) return i;
    }
    return null;
}

fn selectTeamByLine(alloc: Allocator, teams: []const Team, default_index: usize) !usize {
    return pickTeamFromLines(alloc, teams, default_index, std.Io.File.stdin(), .{ .ctx = null, .write = writeStdoutSink });
}

const TeamSink = struct {
    ctx: ?*anyopaque,
    write: *const fn (?*anyopaque, []const u8) anyerror!void,
};

fn writeStdoutSink(_: ?*anyopaque, text: []const u8) anyerror!void {
    try writeStdout(text);
}

fn pickTeamFromLines(alloc: Allocator, teams: []const Team, default_index: usize, file: std.Io.File, sink: TeamSink) !usize {
    try sink.write(sink.ctx, "\nSelect a Vercel team for AI Gateway:\n");
    try sink.write(sink.ctx, "Model requests will use the selected team; Gateway access may still require billing or API setup.\n\n");
    const default_team_usable = default_index < teams.len and
        !teams[default_index].listed.limited and
        teams[default_index].state != .needs_team_sign_in and
        teams[default_index].state != .refused;
    for (teams, 0..) |team, i| {
        const marker = if (i == default_index and default_team_usable) " (default)" else "";
        const mark = team_readiness.rowMark(team.state);
        const name = text_utils.terminalSafe(team.name);
        const slug = text_utils.terminalSafe(team.slug);
        const text = if (mark.len > 0)
            try alloc.print("  {d}. {f} ({f}) ({s}){s}\n", .{ i + 1, name, slug, mark, marker })
        else
            try alloc.print("  {d}. {f} ({f}){s}\n", .{ i + 1, name, slug, marker });
        defer alloc.free(text);
        try sink.write(sink.ctx, text);
    }

    var read_buf: [1024]u8 = undefined;
    var reader = file.readerStreaming(io_mod.getIo(), &read_buf);
    while (true) {
        // Checked before each prompt, so a terminal that hung up after an invalid answer gets no new prompt (`tests/tla/cli_hangup/CliHangup.tla` `GoneIsQuiet`).
        if (terminal_hangup.terminalHungUp(file.handle)) return error.TerminalHungUp;
        const prompt = if (default_team_usable)
            try alloc.print("Team [{d}]: ", .{default_index + 1})
        else
            try alloc.dupe(u8, "Team: ");
        defer alloc.free(prompt);
        try sink.write(sink.ctx, prompt);
        const maybe_input = try readTeamLineOrEof(alloc, file, &reader);
        if (maybe_input == null) {
            if (!canUseInteractiveTeamPicker()) return error.NotATerminal;
            if (default_team_usable) return default_index;
            return error.InvalidTeamSelection;
        }
        const input = maybe_input.?;
        defer alloc.free(input);
        const trimmed = std.mem.trim(u8, input, " \t\r\n");
        if (trimmed.len == 0) {
            if (default_team_usable) return default_index;
            try sink.write(sink.ctx, "Enter a team number from the list.\n");
            continue;
        }
        const parsed_index = std.fmt.parseUnsigned(usize, trimmed, 10) catch {
            try sink.write(sink.ctx, "Enter a team number from the list.\n");
            continue;
        };
        if (parsed_index >= 1 and parsed_index <= teams.len) return parsed_index - 1;
        try sink.write(sink.ctx, "Enter a team number from the list.\n");
    }
}

/// One team's row in the interactive team picker: its name and slug, which
/// come from Vercel, then why it cannot be used, or "(current)" for the
/// team the login already uses. The caller owns the returned text.
fn teamPickerRow(alloc: Allocator, team: Team, current: bool) Allocator.Error![]u8 {
    const mark = team_readiness.rowMark(team.state);
    const name = text_utils.terminalSafe(team.name);
    const slug = text_utils.terminalSafe(team.slug);
    if (mark.len > 0) return alloc.print("{f} ({f}) ({s})", .{ name, slug, mark });
    return alloc.print("{f} ({f}){s}", .{ name, slug, if (current) " (current)" else "" });
}

/// `current_index` is the team the login already uses, labeled "(current)";
/// null when it has none in `teams`.
fn selectTeamInteractive(alloc: Allocator, teams: []const Team, default_index: usize, current_index: ?usize) !usize {
    const rows = try alloc.alloc([]const u8, teams.len);
    var filled: usize = 0;
    defer {
        for (rows[0..filled]) |row| alloc.free(row);
        alloc.free(rows);
    }
    for (teams, 0..) |team, i| {
        rows[i] = try teamPickerRow(alloc, team, current_index == i);
        filled += 1;
    }
    const heading = "\nSelect a Vercel team for AI Gateway:\n" ++
        "Model requests will use the selected team; Gateway access may still require billing or API setup.\n\n";
    return try pickRow(alloc, heading, rows, default_index) orelse LoginError.InvalidTeamSelection;
}

fn canUseInteractiveTeamPicker() bool {
    const stdin_tty = std.Io.File.stdin().isTty(io_mod.getIo()) catch false;
    return stdin_tty and std.c.isatty(std.posix.STDOUT_FILENO) != 0;
}

/// Writes `heading`, then `rows` as a numbered list, and returns the row the
/// person picks with the arrow keys and Enter, or by its number. Returns null
/// on Ctrl+C, Ctrl+D, or Esc, and `error.NotATerminal` when stdin or stdout is
/// not a terminal. The team and provider pickers of `fx login` share it.
pub fn pickRow(alloc: Allocator, heading: []const u8, rows: []const []const u8, default_index: usize) !?usize {
    if (rows.len == 0) return null;
    var raw = try TeamPickerRawMode.enable();
    defer raw.disable();

    try writeStdout(heading);

    var selected = @min(default_index, rows.len - 1);
    // The terminal's width when the rows were last drawn, if they were.
    var drawn_cols: ?usize = null;
    try renderPickerRows(alloc, rows, selected, &drawn_cols);

    var key_decoder = TeamPickerKeyDecoder{};
    while (true) {
        switch (try readTeamPickerKey(&key_decoder)) {
            .up => {
                selected = if (selected == 0) rows.len - 1 else selected - 1;
                try renderPickerRows(alloc, rows, selected, &drawn_cols);
            },
            .down => {
                selected = if (selected + 1 == rows.len) 0 else selected + 1;
                try renderPickerRows(alloc, rows, selected, &drawn_cols);
            },
            .enter => return selected,
            .cancel => return null,
            .number => |number| {
                if (number >= 1 and number <= rows.len) return number - 1;
            },
            .ignored => {},
        }
    }
}

fn renderPickerRows(
    alloc: Allocator,
    rows: []const []const u8,
    selected: usize,
    drawn_cols: *?usize,
) !void {
    const cols = terminal_env.stdoutColumns() orelse 80;
    const frame = try pickerFrame(alloc, rows, selected, drawn_cols.*, cols);
    defer alloc.free(frame);
    try writeStdout(frame);
    drawn_cols.* = cols;
}

/// The picker's numbered rows, with `selected` marked, each on one line of
/// `cols` columns (`pickerLine`). After the first frame, whose width
/// `drawn_cols` names, it starts by moving the cursor up over the rows drawn
/// and clearing them. The terminal counts that move in lines: rows drawn
/// wider than `cols` now take more lines each, because a terminal made
/// narrower wraps its lines again, as tmux, iTerm2, Ghostty, and
/// Terminal.app do. The caller owns the returned text.
fn pickerFrame(alloc: Allocator, rows: []const []const u8, selected: usize, drawn_cols: ?usize, cols: usize) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    if (drawn_cols) |old_cols| {
        var lines: usize = 0;
        for (rows, 0..) |row, i| {
            var head_buf: [32]u8 = undefined;
            lines += pickerLine(&head_buf, row, i, false, old_cols).wrappedLines(cols);
        }
        out.writer.print("\x1b[{d}A\r\x1b[J", .{lines}) catch return error.OutOfMemory;
    }
    for (rows, 0..) |row, i| {
        var head_buf: [32]u8 = undefined;
        const line = pickerLine(&head_buf, row, i, i == selected, cols);
        out.writer.print("\x1b[2K{s}{s}{s}\n", .{ line.head, line.row, if (line.cut) "…" else "" }) catch return error.OutOfMemory;
    }
    return out.toOwnedSlice();
}

/// One picker row as drawn on a line: its number, with "›" on the row
/// picked, then the row's text.
const PickerLine = struct {
    head: []const u8,
    row: []const u8,
    /// Whether the line is cut, and "…" follows it.
    cut: bool,

    /// The lines the row takes on a terminal `cols` columns wide that wraps
    /// it. A character that does not fit in what is left of a line starts
    /// the next one, so a wide one, such as 漢 or an emoji, can leave the
    /// last column of a line empty. A mark that takes no column, such as a
    /// combining accent, stays with the character before it.
    fn wrappedLines(self: PickerLine, cols: usize) usize {
        if (cols == 0) return 1;
        var lines: usize = 1;
        var col: usize = 0;
        for ([_][]const u8{ self.head, self.row, if (self.cut) "…" else "" }) |part| {
            var index: usize = 0;
            while (index < part.len) {
                const unit = display_width.displayUnitAt(part, index);
                index += @max(unit.byte_len, 1);
                if (unit.cell_width == 0) continue;
                if (col > 0 and col + unit.cell_width > cols) {
                    lines += 1;
                    col = 0;
                }
                col += unit.cell_width;
            }
        }
        return lines;
    }
};

/// Row `index` of the picker on a line of `cols` columns, with its number
/// written to `head_buf`. A line too wide is cut, the number too on a
/// terminal only a few columns wide, and "…" ends it. The last column stays
/// empty: a line that fills it leaves the cursor waiting to wrap on some
/// terminals.
fn pickerLine(head_buf: *[32]u8, row: []const u8, index: usize, selected: bool, cols: usize) PickerLine {
    var head: std.Io.Writer = .fixed(head_buf);
    head.print("{s}{d}. ", .{ if (selected) "  › " else "    ", index + 1 }) catch unreachable;
    const full = head.buffered();
    const line_width = cols -| 1;
    if (display_width.visibleWidth(full) + display_width.visibleWidth(row) <= line_width) return .{ .head = full, .row = row, .cut = false };
    if (line_width == 0) return .{ .head = "", .row = "", .cut = false };
    // "…" takes the line's last column.
    const room = line_width - 1;
    const shown_head = display_width.prefixByWidth(full, room);
    return .{
        .head = shown_head,
        .row = display_width.prefixByWidth(row, room - display_width.visibleWidth(shown_head)),
        .cut = true,
    };
}

/// Feeds `frame` to `grid` as a terminal gets it: the tty turns each "\n"
/// into "\r\n".
fn feedPickerFrameForTest(alloc: Allocator, grid: *test_vt.Grid, frame: []const u8) !void {
    const bytes = try std.mem.replaceOwned(u8, alloc, frame, "\n", "\r\n");
    defer alloc.free(bytes);
    try grid.feed(bytes);
}

test "the row picker keeps each row on one line, so Down and Up draw it again in place" {
    const alloc = std.testing.allocator;
    const long = "Labs " ++ text_utils.repeat("x", 600) ++ " (labs)";
    // 315 bytes and 210 columns wide.
    const wide = text_utils.repeat("漢", 105);
    const rows = [_][]const u8{ long, "Beta (beta)", wide };
    var grid = try test_vt.Grid.init(alloc, 80, 10);
    defer grid.deinit();

    // The first frame, then Down, Up, and Up again to the last row.
    for ([_]struct { selected: usize, first: bool }{
        .{ .selected = 0, .first = true },
        .{ .selected = 1, .first = false },
        .{ .selected = 0, .first = false },
        .{ .selected = 2, .first = false },
    }) |step| {
        const frame = try pickerFrame(alloc, &rows, step.selected, if (step.first) null else 80, 80);
        defer alloc.free(frame);
        try feedPickerFrameForTest(alloc, &grid, frame);

        var lines: [4]std.ArrayList(u8) = @splat(.empty);
        defer {
            for (&lines) |*line| line.deinit(alloc);
        }
        for (&lines, 1..) |*line, row| try grid.rowTextTrimmed(@intCast(row), line);
        // One line for each row, with one marker, on the row picked.
        for (lines[0..3], 0..) |line, i| {
            const marker = if (i == step.selected) "  › " else "    ";
            try std.testing.expect(std.mem.startsWith(u8, line.items, marker));
            try std.testing.expect(display_width.visibleWidth(line.items) <= 79);
        }
        try std.testing.expect(std.mem.endsWith(u8, lines[0].items, " 1. Labs " ++ text_utils.repeat("x", 66) ++ "…"));
        try std.testing.expect(std.mem.endsWith(u8, lines[1].items, " 2. Beta (beta)"));
        try std.testing.expect(std.mem.endsWith(u8, lines[2].items, " 3. " ++ text_utils.repeat("漢", 35) ++ "…"));
        try std.testing.expectEqualStrings("", lines[3].items);
    }

    // A terminal wide enough shows the whole row, past 512 bytes.
    const whole = try pickerFrame(alloc, &rows, 0, null, 1000);
    defer alloc.free(whole);
    try std.testing.expect(std.mem.startsWith(u8, whole, "\x1b[2K  › 1. " ++ long ++ "\n"));
}

test "the row picker counts no line for a mark that takes no column, also on a 1-column terminal" {
    // A 2-column character overfills a 1-column line, and the accent after
    // it still belongs to that line.
    const accented: PickerLine = .{ .head = "", .row = "漢\u{0301}", .cut = false };
    try std.testing.expectEqual(@as(usize, 1), accented.wrappedLines(1));
    try std.testing.expectEqual(@as(usize, 1), accented.wrappedLines(2));
    // Each 2-column character takes its own line, with the accent after the
    // first one on the first line.
    const two: PickerLine = .{ .head = "", .row = "漢\u{0301}漢", .cut = false };
    try std.testing.expectEqual(@as(usize, 2), two.wrappedLines(1));
    try std.testing.expectEqual(@as(usize, 2), two.wrappedLines(2));
    // An accent on an ASCII letter at the end of a full line starts no line.
    const ascii: PickerLine = .{ .head = "1. ", .row = "ab\u{0301}", .cut = false };
    try std.testing.expectEqual(@as(usize, 1), ascii.wrappedLines(5));
    try std.testing.expectEqual(@as(usize, 5), ascii.wrappedLines(1));
}

test "the row picker shows a row that fits whole and cuts a row one column longer" {
    const alloc = std.testing.allocator;
    // 20 columns leave 19 for a line, and 12 for a row after "    2. ".
    const rows = [_][]const u8{ "first", "abcdefghijkl", "abcdefghijklm" };
    const frame = try pickerFrame(alloc, &rows, 0, null, 20);
    defer alloc.free(frame);
    try std.testing.expectEqualStrings("\x1b[2K  › 1. first\n\x1b[2K    2. abcdefghijkl\n\x1b[2K    3. abcdefghijk…\n", frame);

    // A terminal that says it has no columns gets empty lines, one a row.
    const none = try pickerFrame(alloc, rows[0..2], 1, 0, 0);
    defer alloc.free(none);
    try std.testing.expectEqualStrings("\x1b[2A\r\x1b[J\x1b[2K\n\x1b[2K\n", none);
}

test "the row picker keeps each row on one line on a terminal of 1 to 12 columns" {
    const alloc = std.testing.allocator;
    // Twelve rows, so the numbers reach two digits. At 1 column each line
    // is empty.
    const rows: [12][]const u8 = @splat("Team (team)");
    var cols: u16 = 1;
    while (cols <= 12) : (cols += 1) {
        var grid = try test_vt.Grid.init(alloc, cols, 20);
        defer grid.deinit();
        // The first frame, then Down.
        for ([_]?usize{ null, cols }, 0..) |drawn, selected| {
            const frame = try pickerFrame(alloc, &rows, selected, drawn, cols);
            defer alloc.free(frame);
            try feedPickerFrameForTest(alloc, &grid, frame);
            try std.testing.expectEqual(@as(u16, rows.len + 1), grid.cursor_row);
            for (1..rows.len + 1) |row| {
                var line: std.ArrayList(u8) = .empty;
                defer line.deinit(alloc);
                try grid.rowTextTrimmed(@intCast(row), &line);
                try std.testing.expect(display_width.visibleWidth(line.items) <= cols - 1);
            }
        }
    }
}

test "the row picker draws again in place after the terminal gets narrower and wraps its rows again" {
    const alloc = std.testing.allocator;
    const rows = [_][]const u8{ text_utils.repeat("A", 120), "Beta (beta)", "Other (other-team)" };
    var wide = try test_vt.Grid.init(alloc, 120, 10);
    defer wide.deinit();
    try wide.feed("Heading\r\n");
    const first = try pickerFrame(alloc, &rows, 0, null, 120);
    defer alloc.free(first);
    try feedPickerFrameForTest(alloc, &wide, first);

    // At 50 columns the terminal wraps the 119-column first row onto three
    // lines; the cursor stays after the rows.
    var narrow = try test_vt.Grid.init(alloc, 50, 10);
    defer narrow.deinit();
    for (1..rows.len + 2) |row| {
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(alloc);
        try wide.rowTextTrimmed(@intCast(row), &line);
        try narrow.feed(line.items);
        try narrow.feed("\r\n");
    }
    try std.testing.expectEqual(@as(u16, 7), narrow.cursor_row);

    // Down draws the rows again where they were, at 50 columns.
    const down = try pickerFrame(alloc, &rows, 1, 120, 50);
    defer alloc.free(down);
    try feedPickerFrameForTest(alloc, &narrow, down);
    var lines: [5]std.ArrayList(u8) = @splat(.empty);
    defer {
        for (&lines) |*line| line.deinit(alloc);
    }
    for (&lines, 1..) |*line, row| try narrow.rowTextTrimmed(@intCast(row), line);
    try std.testing.expectEqualStrings("Heading", lines[0].items);
    try std.testing.expectEqualStrings("    1. " ++ text_utils.repeat("A", 41) ++ "…", lines[1].items);
    try std.testing.expectEqualStrings("  › 2. Beta (beta)", lines[2].items);
    try std.testing.expectEqualStrings("    3. Other (other-team)", lines[3].items);
    try std.testing.expectEqualStrings("", lines[4].items);
    try std.testing.expectEqual(@as(u16, 5), narrow.cursor_row);
}

test "the row picker draws again in place after a resize when wide characters wrap a line early" {
    const alloc = std.testing.allocator;
    // A 2-column character with 1 column left on a line starts the next,
    // so these rows take a line more than their width divided by the new
    // width, and the last one gets wider.
    const kanji = text_utils.repeat("漢", 100);
    for ([_]struct { row: []const u8, old: u16, new: u16 }{
        .{ .row = kanji, .old = 102, .new = 50 },
        .{ .row = kanji, .old = 80, .new = 26 },
        .{ .row = "A" ++ kanji, .old = 100, .new = 33 },
        .{ .row = text_utils.repeat("🚀", 100), .old = 80, .new = 26 },
        .{ .row = kanji, .old = 50, .new = 100 },
    }) |case| {
        const rows = [_][]const u8{ case.row, "Other Team (other-team)" };
        var before = try test_vt.Grid.init(alloc, case.old, 12);
        defer before.deinit();
        try before.feed("Heading\r\n");
        const first = try pickerFrame(alloc, &rows, 0, null, case.old);
        defer alloc.free(first);
        try feedPickerFrameForTest(alloc, &before, first);

        // The resized terminal wraps the lines drawn before again.
        var after = try test_vt.Grid.init(alloc, case.new, 20);
        defer after.deinit();
        for (1..rows.len + 2) |row| {
            var line: std.ArrayList(u8) = .empty;
            defer line.deinit(alloc);
            try before.rowTextTrimmed(@intCast(row), &line);
            try after.feed(line.items);
            try after.feed("\r\n");
        }

        // Down draws the rows again where they were.
        const down = try pickerFrame(alloc, &rows, 1, case.old, case.new);
        defer alloc.free(down);
        try feedPickerFrameForTest(alloc, &after, down);
        var lines: [4]std.ArrayList(u8) = @splat(.empty);
        defer {
            for (&lines) |*line| line.deinit(alloc);
        }
        for (&lines, 1..) |*line, row| try after.rowTextTrimmed(@intCast(row), line);
        try std.testing.expectEqualStrings("Heading", lines[0].items);
        try std.testing.expect(std.mem.startsWith(u8, lines[1].items, "    1. "));
        try std.testing.expect(std.mem.startsWith(u8, lines[2].items, "  › 2. "));
        try std.testing.expectEqualStrings("", lines[3].items);
        try std.testing.expectEqual(@as(u16, 4), after.cursor_row);
    }
}

const TeamPickerKey = union(enum) {
    up,
    down,
    enter,
    cancel,
    number: usize,
    ignored,
};

const TeamPickerKeyDecoder = struct {
    const paste_end = "\x1b[201~";

    state: enum { idle, esc, ss3, csi, in_paste } = .idle,
    csi_buf: [16]u8 = undefined,
    csi_len: usize = 0,
    csi_overflow: bool = false,
    paste_end_match: usize = 0,
    paste_dropped_bytes: usize = 0,

    fn needsEscapeTimeout(self: *const TeamPickerKeyDecoder) bool {
        return self.state == .esc;
    }

    fn flushEscapeTimeout(self: *TeamPickerKeyDecoder) ?TeamPickerKey {
        if (self.state != .esc) return null;
        self.state = .idle;
        return .cancel;
    }

    fn feed(self: *TeamPickerKeyDecoder, byte: u8) ?TeamPickerKey {
        switch (self.state) {
            .idle => return switch (byte) {
                0x1b => {
                    self.state = .esc;
                    return null;
                },
                '\r', '\n' => .enter,
                3, 4 => .cancel,
                '1'...'9' => .{ .number = @intCast(byte - '0') },
                else => .ignored,
            },
            .esc => switch (byte) {
                '[' => {
                    self.state = .csi;
                    self.csi_len = 0;
                    self.csi_overflow = false;
                    return null;
                },
                'O' => {
                    self.state = .ss3;
                    return null;
                },
                0x1b, 3, 4 => {
                    self.state = .idle;
                    return .cancel;
                },
                else => {
                    self.state = .idle;
                    return .ignored;
                },
            },
            .ss3 => {
                self.state = .idle;
                return switch (byte) {
                    'A' => .up,
                    'B' => .down,
                    3, 4 => .cancel,
                    0x1b => {
                        self.state = .esc;
                        return null;
                    },
                    else => .ignored,
                };
            },
            .csi => switch (byte) {
                3, 4 => {
                    debug_trace.logf(
                        "auth",
                        "login picker discarded pending csi bytes={d} reason=ctrl_c",
                        .{self.csi_len},
                    );
                    self.state = .idle;
                    self.csi_len = 0;
                    self.csi_overflow = false;
                    return .cancel;
                },
                0x1b => {
                    debug_trace.logf(
                        "auth",
                        "login picker discarded pending csi bytes={d} reason=escape",
                        .{self.csi_len},
                    );
                    self.state = .esc;
                    self.csi_len = 0;
                    self.csi_overflow = false;
                    return null;
                },
                0x20...0x3f => {
                    if (self.csi_len < self.csi_buf.len) {
                        self.csi_buf[self.csi_len] = byte;
                        self.csi_len += 1;
                    } else {
                        self.csi_overflow = true;
                    }
                    return null;
                },
                0x40...0x7e => {
                    const len = self.csi_len;
                    const overflow = self.csi_overflow;
                    self.csi_len = 0;
                    self.csi_overflow = false;
                    self.state = .idle;
                    if (!overflow and len == 0) {
                        if (byte == 'A') return .up;
                        if (byte == 'B') return .down;
                    }
                    if (!overflow and byte == '~' and std.mem.eql(u8, self.csi_buf[0..len], "200")) {
                        self.state = .in_paste;
                        self.paste_end_match = 0;
                        self.paste_dropped_bytes = 0;
                        return null;
                    }
                    return .ignored;
                },
                else => {
                    self.state = .idle;
                    self.csi_len = 0;
                    self.csi_overflow = false;
                    return .ignored;
                },
            },
            .in_paste => {
                if (byte == 3 or byte == 4) {
                    debug_trace.logf(
                        "auth",
                        "login picker dropped pasted bytes={d} reason=ctrl_c",
                        .{self.paste_dropped_bytes + self.paste_end_match},
                    );
                    self.state = .idle;
                    self.paste_end_match = 0;
                    self.paste_dropped_bytes = 0;
                    return .cancel;
                }
                if (byte == paste_end[self.paste_end_match]) {
                    self.paste_end_match += 1;
                    if (self.paste_end_match == paste_end.len) {
                        debug_trace.logf(
                            "auth",
                            "login picker dropped pasted bytes={d} reason=bracketed_paste",
                            .{self.paste_dropped_bytes},
                        );
                        self.state = .idle;
                        self.paste_end_match = 0;
                        self.paste_dropped_bytes = 0;
                        return .ignored;
                    }
                    return null;
                }
                self.paste_dropped_bytes += self.paste_end_match;
                if (byte == paste_end[0]) {
                    self.paste_end_match = 1;
                } else {
                    self.paste_end_match = 0;
                    self.paste_dropped_bytes += 1;
                }
                return null;
            },
        }
    }
};

fn readTeamPickerKey(decoder: *TeamPickerKeyDecoder) !TeamPickerKey {
    return readTeamPickerKeyFromFdWithDecoder(std.posix.STDIN_FILENO, decoder);
}

fn readTeamPickerKeyFromFd(fd: std.posix.fd_t) !TeamPickerKey {
    var decoder = TeamPickerKeyDecoder{};
    return readTeamPickerKeyFromFdWithDecoder(fd, &decoder);
}

fn readTeamPickerKeyFromFdWithDecoder(fd: std.posix.fd_t, decoder: *TeamPickerKeyDecoder) !TeamPickerKey {
    return readTeamPickerKeyFromFdWithDecoderAndStop(fd, decoder, CliInterrupt.pendingStopError);
}

fn readTeamPickerKeyFromFdWithDecoderAndStop(
    fd: std.posix.fd_t,
    decoder: *TeamPickerKeyDecoder,
    pending_stop: *const fn () ?error{ Interrupted, TerminalHungUp },
) !TeamPickerKey {
    while (true) {
        if (pending_stop()) |stop_err| return stop_err;
        const needs_escape = decoder.needsEscapeTimeout();
        var fds = [_]std.posix.pollfd{.{
            .fd = fd,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const outcome = poll_once.pollOnce(&fds, 25) catch |err| {
            if (pending_stop()) |stop_err| return stop_err;
            if (terminal_hangup.terminalGone(fd, err)) return error.TerminalHungUp;
            return err;
        };
        if (pending_stop()) |stop_err| return stop_err;
        switch (outcome) {
            .interrupted => continue,
            .timed_out => {
                if (needs_escape) {
                    if (decoder.flushEscapeTimeout()) |key| return key;
                }
                continue;
            },
            .ready => {},
        }
        if ((fds[0].revents & (std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0 and
            terminal_hangup.terminalInputGone(fd))
        {
            return error.TerminalHungUp;
        }
        if ((fds[0].revents & std.posix.POLL.IN) == 0) {
            if (terminal_hangup.terminalInputGone(fd)) return error.TerminalHungUp;
            if (needs_escape) {
                if (decoder.flushEscapeTimeout()) |key| return key;
            }
            continue;
        }

        var byte_buf: [1]u8 = undefined;
        const n = std.posix.read(fd, byte_buf[0..1]) catch |err| {
            if (pending_stop()) |stop_err| return stop_err;
            if (terminal_hangup.terminalGone(fd, err)) return error.TerminalHungUp;
            return err;
        };
        if (n == 0) {
            if (terminal_hangup.terminalInputGone(fd)) return error.TerminalHungUp;
            return .ignored;
        }
        if (decoder.feed(byte_buf[0])) |key| return key;
    }
}

const paste_mode_on = "\x1b[?2004h";
const paste_mode_off = "\x1b[?2004l";

const picker_close_signal_list = [_]std.posix.SIG{ .TERM, .HUP, .INT };

fn pickerCloseSignalMask() std.posix.sigset_t {
    var mask = std.posix.sigemptyset();
    for (picker_close_signal_list) |sig| std.posix.sigaddset(&mask, sig);
    return mask;
}

/// Returns true when `prev` is an active `CliInterrupt.handle` disposition for
/// `SIGINT` or `SIGHUP` (without `SA_SIGINFO`), so `picker_close_signals` leaves
/// `CliInterrupt` in charge of clean teardown while keeping `SIGTERM` installed.
fn isCliInterruptAction(
    sig: std.posix.SIG,
    prev: std.posix.Sigaction,
    cli_handler: std.posix.Sigaction.handler_fn,
) bool {
    if (sig != .INT and sig != .HUP) return false;
    if ((prev.flags & std.posix.SA.SIGINFO) != 0) return false;
    return prev.handler.handler == cli_handler;
}

/// Restores bracketed paste mode and the original terminal attributes when
/// SIGTERM, SIGHUP, or an outside SIGINT terminates the process while
/// `TeamPickerRawMode` is active, leaving ignored signals ignored
/// (`signal_disposition.zig`).
const picker_close_signals = if (supports_cli_interrupt) struct {
    const signals = picker_close_signal_list;
    var saved_termios: std.posix.termios = undefined;
    var active: std.atomic.Value(bool) = .init(false);
    var old: [signals.len]?std.posix.Sigaction = @splat(null);

    fn install(original: std.posix.termios) void {
        saved_termios = original;
        active.store(true, .release);
        const action: std.posix.Sigaction = .{
            .handler = .{ .handler = handle },
            .mask = pickerCloseSignalMask(),
            .flags = 0,
        };
        for (signals, &old) |sig, *slot| {
            var prev: std.posix.Sigaction = undefined;
            std.posix.sigaction(sig, null, &prev);
            if (isCliInterruptAction(sig, prev, CliInterrupt.handle)) {
                slot.* = null;
                continue;
            }
            slot.* = signal_disposition.installUnlessIgnored(sig, &action);
        }
    }

    fn uninstall() void {
        for (signals, &old) |sig, *slot| {
            const previous = slot.* orelse continue;
            std.posix.sigaction(sig, &previous, null);
            slot.* = null;
        }
        active.store(false, .release);
    }

    /// Async-signal-safe: atomic swap, write(2), tcsetattr(3), sigaction(2),
    /// sigprocmask(2), and raise(3).
    fn handle(sig: std.posix.SIG) callconv(.c) void {
        if (active.swap(false, .acq_rel)) {
            // Signal context cannot recover from a failed write or tcsetattr.
            _ = std.c.write(std.posix.STDOUT_FILENO, paste_mode_off.ptr, paste_mode_off.len);
            _ = std.c.tcsetattr(std.posix.STDIN_FILENO, .NOW, &saved_termios);
        }
        const default_action: std.posix.Sigaction = .{
            .handler = .{ .handler = std.posix.SIG.DFL },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(sig, &default_action, null);
        var unblock = std.posix.sigemptyset();
        std.posix.sigaddset(&unblock, sig);
        std.posix.sigprocmask(std.posix.SIG.UNBLOCK, &unblock, null);
        _ = std.c.raise(sig);
    }
} else struct {
    fn install(_: std.posix.termios) void {}
    fn uninstall() void {}
};

const TeamPickerRawMode = struct {
    original: std.posix.termios = undefined,
    active: bool = false,

    fn enable() !TeamPickerRawMode {
        try terminal_hangup.requireTerminals(std.posix.STDIN_FILENO, std.posix.STDOUT_FILENO);

        var self = TeamPickerRawMode{};
        self.original = io_mod.tcgetattr(std.posix.STDIN_FILENO) catch |err| {
            if (terminal_hangup.terminalInputGone(std.posix.STDIN_FILENO)) return error.TerminalHungUp;
            return err;
        };
        var raw = self.original;

        raw.iflag.BRKINT = false;
        raw.iflag.ICRNL = false;
        raw.iflag.INPCK = false;
        raw.iflag.ISTRIP = false;
        raw.iflag.IXON = false;
        raw.iflag.IXOFF = false;

        raw.cflag.CSIZE = .CS8;

        raw.lflag.ECHO = false;
        raw.lflag.ICANON = false;
        raw.lflag.IEXTEN = false;
        raw.lflag.ISIG = false;

        const vmin_idx = vminIndex();
        const vtime_idx = vtimeIndex();
        if (vmin_idx < raw.cc.len and vtime_idx < raw.cc.len) {
            raw.cc[vmin_idx] = 1;
            raw.cc[vtime_idx] = 0;
        }

        picker_close_signals.install(self.original);
        errdefer picker_close_signals.uninstall();
        try terminal_hangup.tcsetattrOrHangUp(std.posix.STDIN_FILENO, raw);
        // Best-effort bracketed-paste enable: if stdout hangs up, the next frame write surfaces the error.
        writeStdout(paste_mode_on) catch {};
        self.active = true;
        return self;
    }

    fn disable(self: *TeamPickerRawMode) void {
        if (!self.active) return;
        // Best-effort cleanup on exit: terminal may already be gone during hangup/cancel.
        writeStdout(paste_mode_off) catch {};
        io_mod.setTerminalMode(std.posix.STDIN_FILENO, self.original) catch {};
        picker_close_signals.uninstall();
        self.active = false;
    }
};

fn vminIndex() usize {
    return switch (builtin.target.os.tag) {
        .linux => 6,
        .macos, .ios, .tvos, .watchos, .visionos => 16,
        .freebsd, .netbsd, .dragonfly, .openbsd => 16,
        else => 16,
    };
}

fn vtimeIndex() usize {
    return switch (builtin.target.os.tag) {
        .linux => 5,
        .macos, .ios, .tvos, .watchos, .visionos => 17,
        .freebsd, .netbsd, .dragonfly, .openbsd => 17,
        else => 17,
    };
}

fn dupeTeam(alloc: Allocator, source_id: []const u8, source_slug: []const u8, source_name: []const u8, listed: team_readiness.Listed) !Team {
    const id = try alloc.dupe(u8, source_id);
    errdefer alloc.free(id);
    const slug = try alloc.dupe(u8, source_slug);
    errdefer alloc.free(slug);
    const name = try alloc.dupe(u8, source_name);
    errdefer alloc.free(name);
    return .{
        .id = id,
        .slug = slug,
        .name = name,
        .listed = listed,
        .state = team_readiness.fromList(listed),
    };
}

test "parseTeams keeps only teams fx can use, under a name that is safe for the terminal" {
    const alloc = std.testing.allocator;
    var teams = try parseTeams(alloc,
        \\{"teams":[
        \\{"id":"team_1","slug":"one","name":"One"},
        \\{"id":"team_2","slug":"\u001b[2Jtwo","name":"Two"},
        \\{"id":"team 3","slug":"three","name":"Three"},
        \\{"id":"team_4","slug":"four","name":"\u001b]2;title\u0007Four"},
        \\{"id":"team_5","slug":"five","name":"\u202eFive"},
        \\{"id":"team_6","slug":"six","name":"Équipe Café"},
        \\{"id":"team_7","slug":"seven","name":""}
        \\]}
    );
    defer freeTeams(alloc, &teams);
    const expected = [_][3][]const u8{
        .{ "team_1", "one", "One" },
        .{ "team_4", "four", "four" },
        .{ "team_5", "five", "five" },
        .{ "team_6", "six", "Équipe Café" },
        .{ "team_7", "seven", "seven" },
    };
    try std.testing.expectEqual(expected.len, teams.items.len);
    for (expected, teams.items) |want, team| {
        try std.testing.expectEqualStrings(want[0], team.id);
        try std.testing.expectEqualStrings(want[1], team.slug);
        try std.testing.expectEqualStrings(want[2], team.name);
    }

    // A list with no usable team is an empty list, as for an account with
    // no teams.
    var none = try parseTeams(alloc,
        \\{"teams":[{"id":"team x","slug":"x","name":"X"},{"id":"team_y","slug":"y\u0007","name":"Y"}]}
    );
    defer freeTeams(alloc, &none);
    try std.testing.expectEqual(@as(usize, 0), none.items.len);
}

test "a teams page keeps what the list says about access to each team, and its next cursor" {
    const alloc = std.testing.allocator;
    var teams: std.ArrayList(Team) = .empty;
    defer freeTeams(alloc, &teams);
    const next = (try parseTeamsPage(alloc,
        \\{"teams":[
        \\{"id":"team_saml","slug":"internal-playground","name":"Internal Playground","limited":true,"limitedBy":["scope"],"saml":{"enforced":true}},
        \\{"id":"team_mfa","slug":"mfa-team","name":"MFA","limited":true,"limitedBy":["mfa","invalidated","unknown",7]},
        \\{"id":"team_labs","slug":"labs","name":"Labs","limited":false,"saml":{"enforced":true}},
        \\{"id":"team_odd","slug":"odd","name":"Odd","limited":"yes","limitedBy":"scope","saml":true}
        \\],"pagination":{"count":4,"next":1612,"prev":null}}
    , &teams)).cursor;
    defer alloc.free(next);
    try std.testing.expectEqualStrings("1612", next);
    try std.testing.expectEqual(@as(usize, 4), teams.items.len);
    try std.testing.expectEqualDeep(team_readiness.Listed{ .limited = true, .limited_by = .{ .scope = true }, .saml_enforced = true }, teams.items[0].listed);
    try std.testing.expectEqualDeep(team_readiness.Listed{ .limited = true, .limited_by = .{ .mfa = true, .invalidated = true } }, teams.items[1].listed);
    try std.testing.expectEqualDeep(team_readiness.Listed{ .saml_enforced = true }, teams.items[2].listed);
    try std.testing.expectEqualDeep(team_readiness.Listed{}, teams.items[3].listed);

    const str_cursor = (try parseTeamsPage(alloc, "{\"teams\":[],\"pagination\":{\"next\":\"1612\"}}", &teams)).cursor;
    defer alloc.free(str_cursor);
    try std.testing.expectEqualStrings("1612", str_cursor);

    const big_int_cursor = (try parseTeamsPage(alloc, "{\"teams\":[],\"pagination\":{\"next\":9007199254740993}}", &teams)).cursor;
    defer alloc.free(big_int_cursor);
    try std.testing.expectEqualStrings("9007199254740993", big_int_cursor);

    const max_u64_cursor = (try parseTeamsPage(alloc, "{\"teams\":[],\"pagination\":{\"next\":18446744073709551615}}", &teams)).cursor;
    defer alloc.free(max_u64_cursor);
    try std.testing.expectEqualStrings("18446744073709551615", max_u64_cursor);

    for ([_][]const u8{
        \\{"teams":[],"pagination":{"next":null}}
        ,
        \\{"teams":[]}
        ,
        \\{"teams":[],"pagination":{}}
        ,
        \\{"teams":[],"pagination":{"next":0}}
        ,
        \\{"teams":[],"pagination":{"next":""}}
        ,
        \\{"teams":[],"pagination":[]}
    }) |last_page| {
        const parsed = try parseTeamsPage(alloc, last_page, &teams);
        defer parsed.deinit(alloc);
        try std.testing.expect(parsed == .none);
    }

    for ([_][]const u8{
        \\{"teams":[],"pagination":{"next":"bad\ncursor"}}
        ,
        // Fractional, negative, overflowing numeric, and non-scalar cursors are invalid.
        \\{"teams":[],"pagination":{"next":0.5}}
        ,
        \\{"teams":[],"pagination":{"next":1.5}}
        ,
        \\{"teams":[],"pagination":{"next":-3}}
        ,
        \\{"teams":[],"pagination":{"next":18446744073709551616}}
        ,
        \\{"teams":[],"pagination":{"next":true}}
        ,
        \\{"teams":[],"pagination":{"next":{}}}
        ,
        \\{"teams":[],"pagination":{"next":[]}}
    }) |bad_page| {
        const parsed = try parseTeamsPage(alloc, bad_page, &teams);
        defer parsed.deinit(alloc);
        try std.testing.expect(parsed == .invalid);
    }
}

/// The most bytes of an input that `fuzzParseTeamsPage` reads. A saved input past it
/// reads as empty.
const teams_page_buffer_bytes = 2048;

fn fuzzParseTeamsPage(_: void, smith: *std.testing.Smith) anyerror!void {
    const alloc = std.testing.allocator;
    var buffer: [teams_page_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    var teams: std.ArrayList(Team) = .empty;
    defer freeTeams(alloc, &teams);
    const next = parseTeamsPage(alloc, buffer[0..len], &teams) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return,
    };
    switch (next) {
        .cursor => |cursor| {
            defer alloc.free(cursor);
            try std.testing.expect(cursor.len > 0 and cursor.len <= max_team_cursor_bytes);
            for (cursor) |byte| try std.testing.expect(byte > 0x20 and byte != 0x7f);
        },
        .none, .invalid => {},
    }
    for (teams.items) |team| {
        try std.testing.expect(types.validGatewayTeam(team.id));
        try std.testing.expect(types.validGatewayTeam(team.slug));
        try std.testing.expect(text_utils.isTerminalSafe(team.name));
    }
}

test "a teams page gives teams with valid names and a positive cursor, or an error, on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzParseTeamsPage, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{\"teams\":[{\"id\":\"team_1\",\"slug\":\"one\",\"name\":\"One\",\"limited\":true,\"limitedBy\":[\"scope\"],\"saml\":{\"enforced\":true}}],\"pagination\":{\"next\":1612}}",
            "{\"teams\":[],\"pagination\":{\"next\":-5}}",
            "{\"teams\":[{\"id\":\"team 2\",\"slug\":\"two\"}],\"pagination\":{\"next\":1e300}}",
            "{\"teams\":{}}",
            "[]",
        }) ++ @import("fuzz_corpus").teams_page.*),
    });
}

test "every saved input of the teams_page fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").teams_page, teams_page_buffer_bytes);
}

const login_picker_keys_buffer_bytes = 512;

fn fuzzTeamPickerKeyDecoder(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [login_picker_keys_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    const input = buffer[0..len];

    // 1. Arbitrary byte stream + escape-timeout firing stays bounded and valid.
    var raw_dec: TeamPickerKeyDecoder = .{};
    for (input, 0..) |b, idx| {
        if (raw_dec.feed(b)) |key| {
            switch (key) {
                .number => |n| try std.testing.expect(n >= 1 and n <= 9),
                else => {},
            }
        }
        try std.testing.expect(raw_dec.csi_len <= raw_dec.csi_buf.len);
        try std.testing.expect(raw_dec.paste_end_match <= TeamPickerKeyDecoder.paste_end.len);
        if (raw_dec.needsEscapeTimeout() and (idx & 3) == 0) {
            try std.testing.expectEqual(@as(?TeamPickerKey, .cancel), raw_dec.flushEscapeTimeout());
            try std.testing.expectEqual(@as(usize, 0), raw_dec.csi_len);
        }
    }
    if (raw_dec.needsEscapeTimeout()) {
        try std.testing.expectEqual(@as(?TeamPickerKey, .cancel), raw_dec.flushEscapeTimeout());
    }

    // 2. Bracketed-paste isolation: no fuzzed bytes inside `\x1b[200~ ... \x1b[201~`
    // (scrubbing embedded end-marker bytes and Ctrl+C/D) can ever emit a selection or
    // navigation key, and partial paste start markers never arm the 25 ms Esc timeout.
    var paste_dec: TeamPickerKeyDecoder = .{};
    const paste_start = "\x1b[200~";
    for (paste_start, 0..) |b, idx| {
        try std.testing.expectEqual(@as(?TeamPickerKey, null), paste_dec.feed(b));
        if (idx >= 1) try std.testing.expect(!paste_dec.needsEscapeTimeout());
    }
    for (input) |raw_b| {
        // Keep payload inside the paste by scrubbing `~` (cannot form `\x1b[201~`)
        // and Ctrl+C/D (which intentionally cancel out of an open paste).
        const b: u8 = if (raw_b == '~' or raw_b == 0x03 or raw_b == 0x04) '1' else raw_b;
        try std.testing.expectEqual(@as(?TeamPickerKey, null), paste_dec.feed(b));
        try std.testing.expect(!paste_dec.needsEscapeTimeout());
    }
    for (TeamPickerKeyDecoder.paste_end, 0..) |b, idx| {
        const expected: ?TeamPickerKey = if (idx + 1 == TeamPickerKeyDecoder.paste_end.len) .ignored else null;
        try std.testing.expectEqual(expected, paste_dec.feed(b));
    }
    // After the paste ends cleanly, navigation keys work immediately.
    try std.testing.expectEqual(@as(?TeamPickerKey, null), paste_dec.feed(0x1b));
    try std.testing.expectEqual(@as(?TeamPickerKey, null), paste_dec.feed('['));
    try std.testing.expectEqual(@as(?TeamPickerKey, .down), paste_dec.feed('B'));
}

test "TeamPickerKeyDecoder keeps bracketed paste isolated and CSI state bounded on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzTeamPickerKeyDecoder, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "\x1b[200~1\r\x1b[201~",
            "\x1b[200~123\n\x1b[A\x1b[201~\x1b[B",
            "\x1b[200",
            "\x1b[",
            "\x1b[?2004h\x1b[1;5A\x1bOA\x03",
        }) ++ @import("fuzz_corpus").login_picker_keys.*),
    });
}

test "every saved input of the login_picker_keys fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").login_picker_keys, login_picker_keys_buffer_bytes);
}

fn check_parse_teams_allocation_failures(alloc: Allocator) !void {
    var teams = try parseTeams(
        alloc,
        "{\"teams\":[{\"id\":\"team-1\",\"slug\":\"one\",\"name\":\"One\"},{\"id\":\"team-2\",\"slug\":\"two\",\"name\":\"Two\"}]}",
    );
    defer freeTeams(alloc, &teams);
}

fn check_take_login_session_allocation_failures(alloc: Allocator) !void {
    var token = oauth.TokenSet{
        .access_token = &.{},
        .expires_in = 3600,
        .scope = &.{},
        .token_type = &.{},
    };
    defer token.deinit(alloc);
    token.access_token = try alloc.dupe(u8, "access");
    token.refresh_token = try alloc.dupe(u8, "refresh");
    token.scope = try alloc.dupe(u8, oauth.default_scope);
    token.token_type = try alloc.dupe(u8, "Bearer");

    var team_id = [_]u8{'i'};
    var team_slug = [_]u8{'s'};
    var team_name = [_]u8{'n'};
    const team = Team{
        .id = &team_id,
        .slug = &team_slug,
        .name = &team_name,
    };
    var session = try take_login_session(
        alloc,
        "https://vercel.com",
        "client",
        &token,
        &team,
        1_000,
    );
    defer session.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 0), token.access_token.len);
    try std.testing.expect(token.refresh_token == null);
}

fn freeTeams(alloc: Allocator, teams: *std.ArrayList(Team)) void {
    for (teams.items) |*team| team.deinit(alloc);
    teams.deinit(alloc);
}

fn checkBrowserPreparedAllocationFailures(alloc: Allocator) !void {
    const token_endpoint = try alloc.dupe(u8, "https://issuer.test/token");
    var token_endpoint_owned = true;
    errdefer if (token_endpoint_owned) alloc.free(token_endpoint);
    const verification_uri = try alloc.dupe(u8, "https://issuer.test/authorize?state=state");
    var verification_uri_owned = true;
    errdefer if (verification_uri_owned) alloc.free(verification_uri);

    var prepared = try prepareBrowserLogin(alloc, .{
        .issuer = "https://issuer.test",
        .authorization_endpoint_suffix = "/authorize",
        .token_endpoint = token_endpoint,
        .verification_uri = verification_uri,
        .client_id = "client",
        .expires_in = 300,
    });
    token_endpoint_owned = false;
    verification_uri_owned = false;
    defer prepared.deinit(alloc);

    try std.testing.expectEqualStrings(
        "https://issuer.test/authorize",
        prepared.metadata.device_authorization_endpoint,
    );
    try std.testing.expectEqualStrings(
        "https://issuer.test/authorize?state=state",
        prepared.device.verification_uri,
    );
    try std.testing.expectEqualStrings("client", prepared.client_id);
}

test "browser login preparation cleans up allocation failures" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkBrowserPreparedAllocationFailures,
        .{},
    );
}

test "team parsing cleans up allocation failures" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, check_parse_teams_allocation_failures, .{});
}

test "single team selection does not allocate" {
    var id = [_]u8{'i'};
    var slug = [_]u8{'s'};
    var name = [_]u8{'n'};
    const teams = [_]Team{.{
        .id = &id,
        .slug = &slug,
        .name = &name,
    }};
    var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = 0 });

    try std.testing.expect((try selectTeam(failing.allocator(), &teams, null)) != null);
}

test "team selection stages an owned validation credential before commit" {
    const alloc = std.testing.allocator;
    var selection = TeamSelection{ .session = .{
        .issuer = try alloc.dupe(u8, "https://vercel.com"),
        .client_id = try alloc.dupe(u8, "client"),
        .access_token = try alloc.dupe(u8, "access-token"),
        .refresh_token = try alloc.dupe(u8, "refresh-token"),
        .expires_at_ms = 100_000,
        .scope = try alloc.dupe(u8, "openid offline_access"),
        .token_type = try alloc.dupe(u8, "Bearer"),
        .team_id = try alloc.dupe(u8, "team_old"),
        .team_slug = try alloc.dupe(u8, "old-team"),
    } };
    defer selection.deinit(alloc);
    try selection.teams.append(alloc, .{
        .id = try alloc.dupe(u8, "team_new"),
        .slug = try alloc.dupe(u8, "new-team"),
        .name = try alloc.dupe(u8, "New Team"),
    });

    var candidate = try selection.validationCredential(alloc, 0);
    defer candidate.deinit(alloc);

    try std.testing.expectEqual(credentials.Source.fx_login, candidate.source);
    try std.testing.expectEqualStrings("access-token", candidate.token);
    try std.testing.expectEqualStrings("team_new", candidate.team_id.?);
    try std.testing.expectEqualStrings("new-team", candidate.team_slug.?);
    try std.testing.expectEqualStrings("team_old", selection.currentTeam().?);
}

test "login session transfer cleans up allocation failures" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, check_take_login_session_allocation_failures, .{});
}

fn readLineFromFile(alloc: Allocator, file: std.Io.File) ![]u8 {
    var read_buf: [1024]u8 = undefined;
    var reader = file.readerStreaming(io_mod.getIo(), &read_buf);
    return readTeamLine(alloc, file, &reader);
}

fn readTeamLineOrEof(alloc: Allocator, file: std.Io.File, reader: *std.Io.File.Reader) !?[]u8 {
    const line = reader.interface.takeDelimiter('\n') catch |err| {
        if (terminal_hangup.lineReadGone(file.handle, err, reader.err) or
            terminal_hangup.terminalInputGone(file.handle))
        {
            return error.TerminalHungUp;
        }
        return null;
    };
    if (line == null) {
        if (terminal_hangup.terminalInputGone(file.handle)) return error.TerminalHungUp;
        return null;
    }
    return try alloc.dupe(u8, line.?);
}

fn readTeamLine(alloc: Allocator, file: std.Io.File, reader: *std.Io.File.Reader) ![]u8 {
    return (try readTeamLineOrEof(alloc, file, reader)) orelse try alloc.dupe(u8, "");
}

fn writeStdout(text: []const u8) !void {
    std.Io.File.stdout().writeStreamingAll(io_mod.getIo(), text) catch |err| {
        if (err == error.BrokenPipe) return error.OutputReaderGone;
        if (terminal_hangup.terminalGone(std.posix.STDOUT_FILENO, err)) return error.TerminalHungUp;
        return err;
    };
}

test "login flow parses teams" {
    var teams = try parseTeams(
        std.testing.allocator,
        "{\"teams\":[{\"id\":\"team_1\",\"slug\":\"vercel-labs\",\"name\":\"Vercel Labs\"},{\"id\":\"team_2\",\"slug\":\"personal\"}]}",
    );
    defer freeTeams(std.testing.allocator, &teams);
    try std.testing.expectEqual(@as(usize, 2), teams.items.len);
    try std.testing.expectEqualStrings("team_1", teams.items[0].id);
    try std.testing.expectEqualStrings("Vercel Labs", teams.items[0].name);
    try std.testing.expectEqualStrings("personal", teams.items[1].name);
}

const ScriptedPollResult = enum {
    pending,
    slow_down,
    success,
};

const LoginPollTestState = struct {
    alloc: Allocator,
    results: []const ScriptedPollResult,
    poll_index: usize = 0,
    sleep_calls: std.ArrayList(u64) = .empty,
    wait_calls: std.ArrayList(u64) = .empty,
    enter_on_wait: ?usize = null,
    open_count: usize = 0,
    opened_url: ?[]const u8 = null,
    open_available: bool = true,
    open_error: bool = false,
    now_ms: i64 = 0,
    /// A sleep or wait that could not be recorded; the next poll reports it.
    record_error: ?Allocator.Error = null,
    /// The terminal check (1-based call count) that reports a hang-up, if any.
    hang_up_at: ?usize = null,
    check_calls: usize = 0,

    fn init(alloc: Allocator, results: []const ScriptedPollResult) LoginPollTestState {
        return .{ .alloc = alloc, .results = results };
    }

    fn deinit(self: *LoginPollTestState) void {
        self.sleep_calls.deinit(self.alloc);
        self.wait_calls.deinit(self.alloc);
    }

    fn deps(self: *LoginPollTestState) LoginPollDeps {
        return .{
            .ctx = self,
            .now_ms = testNowMs,
            .poll_device_token = testPollDeviceToken,
            .sleep_ms = testSleepMs,
            .terminal_hung_up = testTerminalHungUp,
            .wait_for_enter = testWaitForEnter,
            .url_opener = .{
                .context = self,
                .open_fn = testOpenBrowser,
            },
        };
    }

    fn testNowMs(raw: ?*anyopaque) i64 {
        const self = testState(raw);
        return self.now_ms;
    }

    fn testPollDeviceToken(
        raw: ?*anyopaque,
        alloc: Allocator,
        _: oauth_transport.Provider,
        _: oauth.Metadata,
        _: []const u8,
        _: []const u8,
        _: *std.atomic.Value(bool),
        _: std.Io.Clock.Timestamp,
    ) !oauth.PollResult {
        const self = testState(raw);
        if (self.record_error) |err| return err;
        if (self.poll_index >= self.results.len) return error.TestUnexpectedDevicePoll;
        const result = self.results[self.poll_index];
        self.poll_index += 1;
        return switch (result) {
            .pending => .pending,
            .slow_down => .slow_down,
            .success => .{ .success = try testTokenSet(alloc) },
        };
    }

    fn testSleepMs(raw: ?*anyopaque, ms: u64) void {
        const self = testState(raw);
        self.sleep_calls.append(self.alloc, ms) catch |err| {
            self.record_error = err;
        };
        self.now_ms += @intCast(ms);
    }

    fn testWaitForEnter(raw: ?*anyopaque, timeout_ms: u64) error{TerminalHungUp}!bool {
        const self = testState(raw);
        self.wait_calls.append(self.alloc, timeout_ms) catch |err| {
            self.record_error = err;
        };
        self.now_ms += @intCast(timeout_ms);
        return if (self.enter_on_wait) |index| self.wait_calls.items.len == index else false;
    }

    fn testTerminalHungUp(raw: ?*anyopaque) error{TerminalHungUp}!void {
        const self = testState(raw);
        self.check_calls += 1;
        if (self.hang_up_at == self.check_calls) return error.TerminalHungUp;
    }

    fn testOpenBrowser(
        raw: ?*anyopaque,
        _: Allocator,
        url: []const u8,
    ) host.UrlOpenError!bool {
        const self = testState(raw);
        self.open_count += 1;
        self.opened_url = url;
        if (self.open_error) return error.OutOfMemory;
        return self.open_available;
    }

    fn testState(raw: ?*anyopaque) *LoginPollTestState {
        return @ptrCast(@alignCast(raw.?));
    }
};

fn testMetadata() oauth.Metadata {
    return .{
        .issuer = @constCast("https://vercel.test"),
        .device_authorization_endpoint = @constCast("https://vercel.test/device"),
        .token_endpoint = @constCast("https://vercel.test/token"),
    };
}

fn testDevice() oauth.DeviceAuthorization {
    return .{
        .device_code = @constCast("device"),
        .user_code = @constCast("USER-CODE"),
        .verification_uri = @constCast("https://vercel.test/oauth/device"),
        .expires_in = 60,
        .interval = 1,
    };
}

fn testTokenSet(alloc: Allocator) !oauth.TokenSet {
    return .{
        .access_token = try alloc.dupe(u8, "access"),
        .refresh_token = try alloc.dupe(u8, "refresh"),
        .expires_in = 3600,
        .scope = try alloc.dupe(u8, oauth.default_scope),
        .token_type = try alloc.dupe(u8, "Bearer"),
    };
}

const SignInTestPollMode = enum {
    pending_then_wait,
    in_flight,
    success,
};

const SignInTestState = struct {
    mode: SignInTestPollMode,
    poll_started: std.atomic.Value(bool) = .init(false),
    poll_count: std.atomic.Value(usize) = .init(0),
    complete_count: std.atomic.Value(usize) = .init(0),
    save_count: std.atomic.Value(usize) = .init(0),

    fn deps(self: *@This()) SignInRuntimeDeps {
        return .{
            .ctx = self,
            .poll = .{
                .ctx = self,
                .poll_device_token = poll,
            },
            .complete = complete,
            .save = save,
        };
    }

    fn poll(
        raw: ?*anyopaque,
        alloc: Allocator,
        _: oauth_transport.Provider,
        _: oauth.Metadata,
        _: []const u8,
        _: []const u8,
        cancel_flag: *std.atomic.Value(bool),
        _: std.Io.Clock.Timestamp,
    ) !oauth.PollResult {
        const self = state(raw);
        _ = self.poll_count.fetchAdd(1, .seq_cst);
        self.poll_started.store(true, .seq_cst);
        return switch (self.mode) {
            .pending_then_wait => .pending,
            .in_flight => {
                while (!cancel_flag.load(.seq_cst)) blockingSleep(1);
                return error.Cancelled;
            },
            .success => .{ .success = try testTokenSet(alloc) },
        };
    }

    fn complete(
        raw: ?*anyopaque,
        alloc: Allocator,
        _: oauth_transport.Provider,
        issuer_url: []const u8,
        client_id: []const u8,
        token: *oauth.TokenSet,
    ) !SignInCompletion {
        const self = state(raw);
        _ = self.complete_count.fetchAdd(1, .seq_cst);
        return .{ .vercel = .{
            .session = try take_login_session(
                alloc,
                issuer_url,
                client_id,
                token,
                null,
                0,
            ),
        } };
    }

    fn save(raw: ?*anyopaque, _: Allocator, _: SignInCompletion, gate: save_gate.SaveGate) !void {
        if (!gate.enter()) return error.Cancelled;
        const self = state(raw);
        _ = self.save_count.fetchAdd(1, .seq_cst);
    }

    fn state(raw: ?*anyopaque) *@This() {
        return @ptrCast(@alignCast(raw.?));
    }
};

const CooperativeSignInTestState = struct {
    poll: LoginPollTestState,
    complete_count: usize = 0,
    save_count: usize = 0,
    fail_save: bool = false,
    finish_count: usize = 0,
    finished_saved: bool = false,
    saves_at_finish: usize = 0,

    fn init(alloc: Allocator, results: []const ScriptedPollResult) @This() {
        return .{ .poll = LoginPollTestState.init(alloc, results) };
    }

    fn deinit(self: *@This()) void {
        self.poll.deinit();
    }

    fn deps(self: *@This()) SignInRuntimeDeps {
        return .{
            .ctx = self,
            .poll = self.poll.deps(),
            .complete = complete,
            .save = save,
            .finish = finish,
        };
    }

    fn complete(
        raw: ?*anyopaque,
        alloc: Allocator,
        _: oauth_transport.Provider,
        issuer_url: []const u8,
        client_id: []const u8,
        token: *oauth.TokenSet,
    ) !SignInCompletion {
        const self = state(raw);
        self.complete_count += 1;
        return .{ .vercel = .{ .session = try take_login_session(
            alloc,
            issuer_url,
            client_id,
            token,
            null,
            0,
        ) } };
    }

    fn save(raw: ?*anyopaque, _: Allocator, _: SignInCompletion, gate: save_gate.SaveGate) !void {
        if (!gate.enter()) return error.Cancelled;
        const self = state(raw);
        self.save_count += 1;
        if (self.fail_save) return error.TestStoreCommitFailed;
    }

    fn finish(raw: ?*anyopaque, _: Allocator, saved: bool) void {
        const self = state(raw);
        self.finish_count += 1;
        self.finished_saved = saved;
        self.saves_at_finish = self.save_count;
    }

    fn state(raw: ?*anyopaque) *@This() {
        return @ptrCast(@alignCast(raw.?));
    }
};

test "sign-in notifies once after persistence succeeds or fails" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |fail_save| {
        var runtime: SignInRuntime = .{};
        defer runtime.deinit(alloc);
        var state = CooperativeSignInTestState.init(alloc, &.{.success});
        defer state.deinit();
        state.fail_save = fail_save;
        try std.testing.expect(try runtime.startPreparedCooperative(alloc, try makeTestPreparedLogin(alloc), state.deps()));
        try std.testing.expectEqual(@as(usize, 0), state.finish_count);
        runtime.pulseCooperative(alloc);
        try std.testing.expectEqual(@as(usize, 1), state.finish_count);
        try std.testing.expectEqual(@as(usize, 1), state.saves_at_finish);
        try std.testing.expectEqual(!fail_save, state.finished_saved);
        var transition = runtime.pollTransition(alloc);
        switch (transition) {
            .succeeded => |*completion| completion.deinit(alloc),
            .failed => try std.testing.expect(fail_save),
            else => return error.TestExpectedTerminalSignIn,
        }
        _ = runtime.cancel(alloc);
        try std.testing.expectEqual(@as(usize, 1), state.finish_count);
    }
}

test "a sign-in remembers the access token it saved, and only once it is saved" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |fail_save| {
        var runtime: SignInRuntime = .{};
        defer runtime.deinit(alloc);
        var state = CooperativeSignInTestState.init(alloc, &.{.success});
        defer state.deinit();
        state.fail_save = fail_save;
        try std.testing.expect(try runtime.startPreparedCooperative(alloc, try makeTestPreparedLogin(alloc), state.deps()));
        try std.testing.expect(!runtime.savedToken("access"));
        runtime.pulseCooperative(alloc);
        try std.testing.expectEqual(!fail_save, runtime.savedToken("access"));
        try std.testing.expect(!runtime.savedToken("another-fx-token"));
        var transition = runtime.pollTransition(alloc);
        switch (transition) {
            .succeeded => |*completion| completion.deinit(alloc),
            .failed => try std.testing.expect(fail_save),
            else => return error.TestExpectedTerminalSignIn,
        }
        // Taking the result keeps it: the team choice comes after.
        try std.testing.expectEqual(!fail_save, runtime.savedToken("access"));
        // Finishing the sign-in clears it so later waiters can read the login.
        runtime.clearSavedToken();
        try std.testing.expect(!runtime.savedToken("access"));
    }
}

test "waitTransitionForTest times out on an idle or still polling runtime instead of spinning" {
    const alloc = std.testing.allocator;
    var runtime: SignInRuntime = .{};
    defer runtime.deinit(alloc);
    for ([_]SignInState{ .idle, .polling }) |state| {
        runtime.state = state;
        const started = io_mod.awakeMilliTimestamp();
        try std.testing.expectError(error.TimedOut, runtime.waitTransitionForTest(alloc, 50));
        try std.testing.expect(io_mod.awakeMilliTimestamp() - started < 2_000);
    }
    runtime.state = .idle;
}

test "sign-in cancellation notifies failure without saving" {
    const alloc = std.testing.allocator;
    var runtime: SignInRuntime = .{};
    defer runtime.deinit(alloc);
    var state = CooperativeSignInTestState.init(alloc, &.{.success});
    defer state.deinit();
    try std.testing.expect(try runtime.startPreparedCooperative(alloc, try makeTestPreparedLogin(alloc), state.deps()));
    try std.testing.expect(runtime.cancel(alloc));
    try std.testing.expectEqual(@as(usize, 1), state.finish_count);
    try std.testing.expectEqual(@as(usize, 0), state.saves_at_finish);
    try std.testing.expect(!state.finished_saved);
    _ = runtime.pollTransition(alloc);
    try std.testing.expectEqual(@as(usize, 1), state.finish_count);
}

/// Answers the team list as a server error, or as a 200 with `accepted_body`,
/// or fails the request with `err`.
const FailingTeamsTransport = struct {
    err: ?anyerror = null,
    accepted_body: ?[]const u8 = null,

    fn provider(self: *FailingTeamsTransport) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(raw: ?*anyopaque, alloc: Allocator, _: oauth_transport.Request) !oauth_transport.Response {
        const self: *FailingTeamsTransport = @ptrCast(@alignCast(raw.?));
        if (self.err) |err| return err;
        if (self.accepted_body) |body| return .{ .disposition = .accepted, .body = try alloc.dupe(u8, body) };
        return .{ .disposition = .rejected, .body = try alloc.dupe(u8, "") };
    }
};

test "a sign-in whose team list fails does not complete" {
    const alloc = std.testing.allocator;
    var token = try testTokenSet(alloc);
    defer token.deinit(alloc);
    var refused: FailingTeamsTransport = .{};
    try std.testing.expectError(error.TeamRequestFailed, completeSignIn(null, alloc, refused.provider(), "https://vercel.test", "client", &token));
    var cancelled: FailingTeamsTransport = .{ .err = error.Cancelled };
    try std.testing.expectError(error.Cancelled, completeSignIn(null, alloc, cancelled.provider(), "https://vercel.test", "client", &token));
    var out_of_memory: FailingTeamsTransport = .{ .err = error.OutOfMemory };
    try std.testing.expectError(error.OutOfMemory, completeSignIn(null, alloc, out_of_memory.provider(), "https://vercel.test", "client", &token));
}

test "a sign-in whose team request fails in the transport fails as a team request failure" {
    const alloc = std.testing.allocator;
    var token = try testTokenSet(alloc);
    defer token.deinit(alloc);
    var failed_request: FailingTeamsTransport = .{ .err = error.OAuthRequestFailed };
    try std.testing.expectError(error.TeamRequestFailed, completeSignIn(null, alloc, failed_request.provider(), "https://vercel.test", "client", &token));
}

test "a sign-in whose team list is not valid JSON fails as a team request failure" {
    const alloc = std.testing.allocator;
    var token = try testTokenSet(alloc);
    defer token.deinit(alloc);
    var malformed: FailingTeamsTransport = .{ .accepted_body = "{\"teams\":[" };
    try std.testing.expectError(error.TeamRequestFailed, completeSignIn(null, alloc, malformed.provider(), "https://vercel.test", "client", &token));
}

fn countSave(raw: ?*anyopaque, _: Allocator, _: SignInCompletion, gate: save_gate.SaveGate) !void {
    if (!gate.enter()) return error.Cancelled;
    const saves: *usize = @ptrCast(@alignCast(raw.?));
    saves.* += 1;
}

test "a sign-in whose team list fails fails without saving" {
    const alloc = std.testing.allocator;
    var poll = LoginPollTestState.init(alloc, &.{.success});
    defer poll.deinit();
    var refused: FailingTeamsTransport = .{};
    var saves: usize = 0;
    var runtime: SignInRuntime = .{};
    defer runtime.deinit(alloc);
    try std.testing.expect(try runtime.startPreparedCooperative(alloc, try makeTestPreparedLogin(alloc), .{
        .ctx = &saves,
        .oauth_transport = refused.provider(),
        .poll = poll.deps(),
        .save = countSave,
    }));
    runtime.pulseCooperative(alloc);
    switch (runtime.pollTransition(alloc)) {
        .failed => |err| try std.testing.expectEqual(@as(anyerror, error.TeamRequestFailed), err),
        else => return error.TestExpectedFailedSignIn,
    }
    try std.testing.expectEqual(@as(usize, 0), saves);
}

test "a team sign-in's device page asks for the team, and a team id that is not plain is refused" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { url: []const u8, want: []const u8 }{
        .{ .url = "https://vercel.com/oauth/device?user_code=ABCD", .want = "https://vercel.com/oauth/device?user_code=ABCD&team_id=team_Tt9" },
        .{ .url = "https://vercel.com/oauth/device", .want = "https://vercel.com/oauth/device?team_id=team_Tt9" },
        .{ .url = "https://vercel.com/oauth/device?", .want = "https://vercel.com/oauth/device?team_id=team_Tt9" },
        .{ .url = "https://vercel.com/device?a=1#code", .want = "https://vercel.com/device?a=1&team_id=team_Tt9#code" },
    };
    for (cases) |case| {
        const url = try withTeamQuery(alloc, case.url, "team_Tt9");
        defer alloc.free(url);
        try std.testing.expectEqualStrings(case.want, url);
    }
    for ([_][]const u8{ "", "team&x=1", "team 1", "team#1", "team/1" }) |bad| {
        try std.testing.expectError(error.InvalidTeamId, withTeamQuery(alloc, "https://vercel.com/oauth/device", bad));
    }

    var device = try oauth.parseDeviceAuthorization(alloc, "{\"device_code\":\"d\",\"user_code\":\"U\",\"verification_uri\":\"https://vercel.com/oauth/device\",\"expires_in\":60,\"interval\":1}");
    defer device.deinit(alloc);
    try addTeamToDevice(alloc, &device, "team_Tt9");
    try std.testing.expectEqualStrings("https://vercel.com/oauth/device?team_id=team_Tt9", device.verification_uri_complete.?);
    try std.testing.expectEqualStrings("https://vercel.com/oauth/device?team_id=team_Tt9", device.verification_uri);

    // The link on the sign-in screen carries the code and the team, so a
    // page opened by hand asks for the team's sign-in too.
    var complete = try oauth.parseDeviceAuthorization(alloc, "{\"device_code\":\"d\",\"user_code\":\"U\",\"verification_uri\":\"https://vercel.com/oauth/device\",\"verification_uri_complete\":\"https://vercel.com/oauth/device?user_code=U\",\"expires_in\":60,\"interval\":1}");
    defer complete.deinit(alloc);
    try addTeamToDevice(alloc, &complete, "team_Tt9");
    try std.testing.expectEqualStrings("https://vercel.com/oauth/device?user_code=U&team_id=team_Tt9", complete.verification_uri);
    try std.testing.expectEqualStrings("https://vercel.com/oauth/device?user_code=U&team_id=team_Tt9", complete.verification_uri_complete.?);
}

/// Serves one team page of `page_bytes` bytes, and refuses it, as the
/// OAuth transport does, when the request's cap is smaller.
const LargeTeamPageTransport = struct {
    page_bytes: usize,
    caps: std.ArrayList(usize) = .empty,

    fn provider(self: *LargeTeamPageTransport) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(raw: ?*anyopaque, alloc: Allocator, request: oauth_transport.Request) !oauth_transport.Response {
        const self: *LargeTeamPageTransport = @ptrCast(@alignCast(raw.?));
        const cap = request.max_response_bytes.?;
        try self.caps.append(std.testing.allocator, cap);
        if (self.page_bytes > cap) return error.OAuthResponseTooLarge;
        const head = "{\"teams\":[{\"id\":\"team_big\",\"slug\":\"big\",\"name\":\"Big\",\"padding\":\"";
        const tail = "\"}]}";
        const body = try alloc.alloc(u8, self.page_bytes);
        @memcpy(body[0..head.len], head);
        @memset(body[head.len .. body.len - tail.len], 'x');
        @memcpy(body[body.len - tail.len ..], tail);
        return .{ .disposition = .accepted, .body = body };
    }
};

test "a team page over the first cap is asked for again with the full cap, and one over the full cap still fails" {
    const alloc = std.testing.allocator;
    var large: LargeTeamPageTransport = .{ .page_bytes = teams_page_first_max_bytes + teams_page_first_max_bytes / 2 };
    defer large.caps.deinit(alloc);
    var teams = try fetchTeams(alloc, large.provider(), "token", "https://vercel.test");
    defer freeTeams(alloc, &teams);
    try std.testing.expectEqual(@as(usize, 1), teams.items.len);
    try std.testing.expectEqualSlices(usize, &.{ teams_page_first_max_bytes, teams_response_max_bytes }, large.caps.items);

    var small: LargeTeamPageTransport = .{ .page_bytes = 4096 };
    defer small.caps.deinit(alloc);
    var one = try fetchTeams(alloc, small.provider(), "token", "https://vercel.test");
    defer freeTeams(alloc, &one);
    try std.testing.expectEqualSlices(usize, &.{teams_page_first_max_bytes}, small.caps.items);

    var huge: LargeTeamPageTransport = .{ .page_bytes = teams_response_max_bytes + 1 };
    defer huge.caps.deinit(alloc);
    try std.testing.expectError(error.OAuthResponseTooLarge, fetchTeams(alloc, huge.provider(), "token", "https://vercel.test"));
    try std.testing.expectEqual(@as(usize, 2), huge.caps.items.len);
}

const quoted_team_token = "vca_TEAM_PAGE_TOKEN_MARK";

/// Serves one team page, `body`, to a request that sends `quoted_team_token`.
const QuotingTeamPageTransport = struct {
    body: []const u8,
    served: usize = 0,

    fn provider(self: *QuotingTeamPageTransport) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(raw: ?*anyopaque, alloc: Allocator, request: oauth_transport.Request) !oauth_transport.Response {
        const self: *QuotingTeamPageTransport = @ptrCast(@alignCast(raw.?));
        try std.testing.expectEqualStrings("Bearer " ++ quoted_team_token, request.authorization.?);
        self.served += 1;
        return .{ .disposition = .accepted, .body = try alloc.dupe(u8, self.body) };
    }
};

test "a team page that quotes the access token plain gives back no block that still holds it" {
    var scan: testing_allocator.ReleaseScan = .{ .needle = quoted_team_token };
    const alloc = scan.allocator();
    var transport: QuotingTeamPageTransport = .{ .body = "{\"teams\":[{\"id\":\"team_1\",\"slug\":\"one\",\"name\":\"One\",\"echo\":\"" ++ quoted_team_token ++ "\"}],\"pagination\":{\"next\":null,\"token\":\"" ++ quoted_team_token ++ "\"}}" };
    var teams = try fetchTeams(alloc, transport.provider(), quoted_team_token, "https://vercel.test");
    try std.testing.expectEqual(@as(usize, 1), teams.items.len);
    freeTeams(alloc, &teams);
    try std.testing.expectEqual(@as(usize, 1), transport.served);
    try scan.expectWiped();
}

test "a team page that quotes the access token as a JSON escape gives back no block that still holds it" {
    var scan: testing_allocator.ReleaseScan = .{ .needle = quoted_team_token };
    const alloc = scan.allocator();
    const escaped = "\\u0076" ++ quoted_team_token[1..];
    var transport: QuotingTeamPageTransport = .{ .body = "{\"teams\":[{\"id\":\"team_1\",\"slug\":\"one\",\"name\":\"One\",\"echo\":\"" ++ escaped ++ "\"},{\"id\":\"" ++ escaped ++ "!\",\"slug\":\"two\"}],\"pagination\":{\"next\":null,\"token\":\"" ++ escaped ++ "\"}}" };
    var teams = try fetchTeams(alloc, transport.provider(), quoted_team_token, "https://vercel.test");
    try std.testing.expectEqual(@as(usize, 1), teams.items.len);
    freeTeams(alloc, &teams);
    try scan.expectWiped();
}

test "a team page that fails its parse gives back no block that still holds the access token" {
    var scan: testing_allocator.ReleaseScan = .{ .needle = quoted_team_token };
    const alloc = scan.allocator();
    const escaped = "\\u0076" ++ quoted_team_token[1..];
    var transport: QuotingTeamPageTransport = .{ .body = "{\"error\":\"" ++ escaped ++ "\",\"teams\":[{\"id\":\"team_1\"," };
    try std.testing.expectError(error.UnexpectedEndOfInput, fetchTeams(alloc, transport.provider(), quoted_team_token, "https://vercel.test"));
    try scan.expectWiped();
}

test "a team page's kept fields stay readable after the page and its parse are wiped, escaped or plain" {
    const alloc = std.testing.allocator;
    var transport: QuotingTeamPageTransport = .{ .body =
        \\{"teams":[
        \\{"id":"team_plain","slug":"plain","name":"Plain Team","limited":true,"limitedBy":["scope"]},
        \\{"id":"team_\u0045sc","slug":"\u0065sc-slug","name":"Caf\u00e9 \u0054eam","saml":{"enforced":true}}
        \\],"pagination":{"next":null}}
    };
    var teams = try fetchTeams(alloc, transport.provider(), quoted_team_token, "https://vercel.test");
    defer freeTeams(alloc, &teams);
    try std.testing.expectEqual(@as(usize, 2), teams.items.len);
    try std.testing.expectEqualStrings("team_plain", teams.items[0].id);
    try std.testing.expectEqualStrings("plain", teams.items[0].slug);
    try std.testing.expectEqualStrings("Plain Team", teams.items[0].name);
    try std.testing.expectEqualDeep(team_readiness.Listed{ .limited = true, .limited_by = .{ .scope = true } }, teams.items[0].listed);
    try std.testing.expectEqualStrings("team_Esc", teams.items[1].id);
    try std.testing.expectEqualStrings("esc-slug", teams.items[1].slug);
    try std.testing.expectEqualStrings("Café Team", teams.items[1].name);
    try std.testing.expectEqualDeep(team_readiness.Listed{ .saml_enforced = true }, teams.items[1].listed);
}

/// Serves a team sign-in's requests: the team list, the issuer metadata,
/// and token revocation, which it counts.
const TeamSignInTransport = struct {
    teams_body: []const u8,
    revocations: usize = 0,
    /// When set, a revocation sets this flag and fails, as Esc during it does.
    cancel_on_revoke: ?*std.atomic.Value(bool) = null,
    /// When set, a revocation fails with it, as a lost connection does.
    revoke_error: ?anyerror = null,

    fn provider(self: *TeamSignInTransport) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(raw: ?*anyopaque, alloc: Allocator, request: oauth_transport.Request) !oauth_transport.Response {
        const self: *TeamSignInTransport = @ptrCast(@alignCast(raw.?));
        const body: []const u8 = if (std.mem.find(u8, request.url, "/v2/teams") != null)
            self.teams_body
        else if (std.mem.find(u8, request.url, "/.well-known/") != null)
            "{\"issuer\":\"https://vercel.test\",\"device_authorization_endpoint\":\"https://vercel.test/device\",\"token_endpoint\":\"https://vercel.test/token\",\"revocation_endpoint\":\"https://vercel.test/revoke\"}"
        else if (std.mem.endsWith(u8, request.url, "/revoke")) body: {
            self.revocations += 1;
            if (self.cancel_on_revoke) |flag| {
                flag.store(true, .seq_cst);
                return error.Cancelled;
            }
            if (self.revoke_error) |err| return err;
            break :body "{}";
        } else return error.UnexpectedTestRequest;
        return .{ .disposition = .accepted, .body = try alloc.dupe(u8, body) };
    }
};

/// Answers each team's model list request by team id.
const TeamAnswers = struct {
    answers: []const struct { team_id: []const u8, answer: team_readiness.Answer },
    /// Counts the model list requests the checks send, when set.
    calls: ?*std.atomic.Value(usize) = null,

    fn checker(self: *const TeamAnswers) TeamChecker {
        return .{ .context = @constCast(self), .check_fn = check };
    }

    fn check(raw: ?*anyopaque, _: Allocator, credential: credentials.Credential, _: *std.atomic.Value(bool)) Allocator.Error!team_readiness.Answer {
        const self: *const TeamAnswers = @ptrCast(@alignCast(raw.?));
        if (self.calls) |calls| _ = calls.fetchAdd(1, .seq_cst);
        for (self.answers) |entry| {
            if (std.mem.eql(u8, entry.team_id, credential.team_id.?)) return entry.answer;
        }
        return .{ .models = 1 };
    }
};

fn testTeamSignInContext(alloc: Allocator, team_id: []const u8, answers: *const TeamAnswers, cancel_flag: *std.atomic.Value(bool)) !*TeamSignInContext {
    const context = try alloc.create(TeamSignInContext);
    context.* = .{
        .team_id = try alloc.dupe(u8, team_id),
        .checker = answers.checker(),
        .checker_deinit = null,
        .cancel_flag = cancel_flag,
    };
    return context;
}

test "a team sign-in checks its own team first, so a team past the list's checks is never saved unchecked" {
    const alloc = std.testing.allocator;
    // 17 usable teams come before the target, so the list's 16 checks never
    // reach it; AI Gateway refuses the target for the new login.
    var body: std.Io.Writer.Allocating = .init(alloc);
    defer body.deinit();
    try body.writer.writeAll("{\"teams\":[");
    for (0..17) |n| try body.writer.print("{{\"id\":\"team_u{d}\",\"slug\":\"u-{d}\",\"name\":\"U {d}\"}},", .{ n, n, n });
    try body.writer.writeAll("{\"id\":\"team_saml\",\"slug\":\"playground\",\"name\":\"Playground\",\"saml\":{\"enforced\":true}}]}");
    var transport: TeamSignInTransport = .{ .teams_body = body.written() };
    var calls = std.atomic.Value(usize).init(0);
    const answers: TeamAnswers = .{ .answers = &.{.{ .team_id = "team_saml", .answer = .{ .http_status = 403 } }}, .calls = &calls };
    var cancel_flag = std.atomic.Value(bool).init(false);
    const context = try testTeamSignInContext(alloc, "team_saml", &answers, &cancel_flag);
    sign_in_trace.reset();
    defer sign_in_trace.reset();
    defer TeamSignInContext.deinit(context, alloc);
    var token = try testTokenSet(alloc);
    defer token.deinit(alloc);

    var completion = try completeTeamSignIn(context, alloc, transport.provider(), "https://vercel.test", "client", &token);
    defer completion.deinit(alloc);

    // The old login stays: nothing to save, and the new login is revoked.
    try std.testing.expect(completion.vercel.session == null);
    try std.testing.expectEqual(@as(usize, 2), transport.revocations);
    try std.testing.expectEqualDeep(
        team_readiness.State{ .refused = .{ .reason = .no_access, .http_status = 403 } },
        completion.vercel.teams.items[17].state,
    );
    // The revoked login sends no request for the other teams, and /trace
    // names the target once, with its real tries.
    try std.testing.expectEqual(@as(usize, 1), calls.load(.seq_cst));
    var events: [64]sign_in_trace.Event = undefined;
    const count = sign_in_trace.snapshot(&events);
    var target_rows: usize = 0;
    for (events[0..count]) |*event| {
        if (event.kind == .team_check and std.mem.startsWith(u8, event.detail(), "team=18 ")) {
            target_rows += 1;
            try std.testing.expectEqualStrings("team=18 outcome=refused reason=no_access http_status=403 tries=1", event.detail());
        }
    }
    try std.testing.expectEqual(@as(usize, 1), target_rows);
}

test "a team sign-in cancelled during its revocation leaves its login to the caller to revoke" {
    const alloc = std.testing.allocator;
    var cancel_flag = std.atomic.Value(bool).init(false);
    var transport: TeamSignInTransport = .{
        .teams_body =
        \\{"teams":[{"id":"team_saml","slug":"playground","name":"Playground","saml":{"enforced":true}}]}
        ,
        .cancel_on_revoke = &cancel_flag,
    };
    // AI Gateway refuses the team for the new login, so fx revokes it.
    const answers: TeamAnswers = .{ .answers = &.{.{ .team_id = "team_saml", .answer = .{ .http_status = 403 } }} };
    const context = try testTeamSignInContext(alloc, "team_saml", &answers, &cancel_flag);
    defer TeamSignInContext.deinit(context, alloc);
    var token = try testTokenSet(alloc);
    defer token.deinit(alloc);

    var completion = try completeTeamSignIn(context, alloc, transport.provider(), "https://vercel.test", "client", &token);
    defer completion.deinit(alloc);

    try std.testing.expect(transport.revocations > 0);
    const session = completion.vercel.session orelse return error.TestExpectedSessionForCaller;
    try std.testing.expectEqualStrings("access", session.access_token);
}

test "a team sign-in whose revocation fails keeps the login for the next start to revoke" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(home);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("FX_DISABLE_KEYCHAIN", "1");
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    var cancel_flag = std.atomic.Value(bool).init(false);
    var transport: TeamSignInTransport = .{
        .teams_body =
        \\{"teams":[{"id":"team_saml","slug":"playground","name":"Playground","saml":{"enforced":true}}]}
        ,
        .revoke_error = error.ConnectionRefused,
    };
    const answers: TeamAnswers = .{ .answers = &.{.{ .team_id = "team_saml", .answer = .{ .http_status = 403 } }} };
    const context = try testTeamSignInContext(alloc, "team_saml", &answers, &cancel_flag);
    defer TeamSignInContext.deinit(context, alloc);
    var token = try testTokenSet(alloc);
    defer token.deinit(alloc);

    var completion = try completeTeamSignIn(context, alloc, transport.provider(), "https://vercel.test", "client", &token);
    defer completion.deinit(alloc);

    try std.testing.expect(completion.vercel.session == null);
    try pending_revocation.expectKept(pending_revocation.Place.of(.fx_login), &.{"refresh"});
}

test "a CLI sign-in keeps the tokens a cancel dropped, unleased, for the next start to revoke" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(home);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("FX_DISABLE_KEYCHAIN", "1");
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    var runtime: SignInRuntime = .{};
    defer runtime.deinit(alloc);
    runtime.discarded = try DiscardedSignIn.copy(alloc, "granted-access", "granted-refresh", "", "");
    runtime.keepDiscarded(alloc, .codex);
    try std.testing.expect(runtime.takeDiscarded() == null);
    try pending_revocation.expectKept(pending_revocation.Place.of(.codex), &.{"granted-refresh"});

    // No lease holds it back, so a retry in this very process sends it.
    const Revoker = struct {
        sent: usize = 0,
        fn run(raw: *const anyopaque, _: Allocator, tokens: pending_revocation.Tokens) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(@constCast(raw)));
            try std.testing.expectEqualStrings("granted-refresh", tokens.refresh_token);
            self.sent += 1;
        }
    };
    var revoker: Revoker = .{};
    const outcome = pending_revocation.retry(alloc, .codex, .{ .context = &revoker, .run = Revoker.run }, null);
    try std.testing.expectEqual(@as(usize, 1), outcome.revoked);
    try std.testing.expectEqual(@as(usize, 1), revoker.sent);
    try pending_revocation.expectKept(pending_revocation.Place.of(.codex), &.{});
}

test "dropped sign-in tokens without a refresh token cannot be kept to revoke" {
    const alloc = std.testing.allocator;
    var without_refresh = try DiscardedSignIn.copy(alloc, "access", null, "https://vercel.test", "client");
    defer without_refresh.deinit(alloc);
    try std.testing.expect(without_refresh.keptTokens(.fx_login) == null);
    var with_refresh = try DiscardedSignIn.copy(alloc, "access", "refresh", "https://vercel.test", "client");
    defer with_refresh.deinit(alloc);
    const fx_login = with_refresh.keptTokens(.fx_login).?;
    try std.testing.expectEqualStrings("access", fx_login.access_token);
    try std.testing.expectEqualStrings("https://vercel.test", fx_login.issuer);
    try std.testing.expectEqualStrings("", with_refresh.keptTokens(.grok).?.access_token);
    try std.testing.expect(with_refresh.keptTokens(.mcp) == null);
}

test "a team check that fails waits for every other check of its batch before it returns" {
    const alloc = std.testing.allocator;
    const Checks = struct {
        var finished = std.atomic.Value(usize).init(0);
        fn check(_: ?*anyopaque, _: Allocator, credential: credentials.Credential, _: *std.atomic.Value(bool)) Allocator.Error!team_readiness.Answer {
            if (std.mem.eql(u8, credential.team_id.?, "team_0")) return error.OutOfMemory;
            io_mod.sleep(100 * std.time.ns_per_ms);
            _ = finished.fetchAdd(1, .seq_cst);
            return .{ .models = 1 };
        }
    };
    Checks.finished.store(0, .seq_cst);
    var transport: TeamSignInTransport = .{ .teams_body =
        \\{"teams":[{"id":"team_0","slug":"t-0","name":"T 0"},{"id":"team_1","slug":"t-1","name":"T 1"},{"id":"team_2","slug":"t-2","name":"T 2"},{"id":"team_3","slug":"t-3","name":"T 3"}]}
    };
    var selection: TeamSelection = .{ .teams = try fetchTeams(alloc, transport.provider(), "token", "https://vercel.test") };
    defer selection.deinit(alloc);
    var token = try testTokenSet(alloc);
    defer token.deinit(alloc);
    selection.session = try take_login_session(alloc, "https://vercel.test", "client", &token, null, 0);
    var cancel_flag = std.atomic.Value(bool).init(false);

    try std.testing.expectError(error.OutOfMemory, checkTeams(alloc, &selection, .{ .check_fn = Checks.check }, &cancel_flag));
    // No check still runs on the returned batch's memory.
    try std.testing.expectEqual(@as(usize, 3), Checks.finished.load(.seq_cst));
}

test "a team sign-in keeps the new login only when AI Gateway serves the team with it, and revokes it otherwise" {
    const alloc = std.testing.allocator;
    // With fx's own client, after SSO the target team is no longer limited,
    // and Vercel Labs becomes limited instead.
    const signed_in_teams =
        \\{"teams":[
        \\{"id":"team_saml","slug":"internal-playground","name":"Internal Playground","limited":false,"saml":{"enforced":true}},
        \\{"id":"team_labs","slug":"vercel-labs","name":"Vercel Labs","limited":true,"limitedBy":["scope"],"saml":{"enforced":true}}
        \\]}
    ;
    const still_limited_teams =
        \\{"teams":[
        \\{"id":"team_saml","slug":"internal-playground","name":"Internal Playground","limited":true,"limitedBy":["scope"],"saml":{"enforced":true}},
        \\{"id":"team_ok","slug":"ok","name":"Ok","limited":false}
        \\]}
    ;
    const other_account_teams =
        \\{"teams":[{"id":"team_other","slug":"other","name":"Other","limited":false}]}
    ;
    const Case = struct {
        teams_body: []const u8,
        answers: @FieldType(TeamAnswers, "answers"),
        saved: bool,
        target_state: ?team_readiness.State,
        /// Model list requests the new login sends: only a kept login
        /// checks the other teams.
        requests: usize,
        /// Every `team_check` row `/trace` gets, in order: each team once.
        trace: []const []const u8,
    };
    const needs_sso_labs = "team=2 outcome=needs_sso reason=limited_scope http_status=0 tries=0";
    const cases = [_]Case{
        .{ .teams_body = signed_in_teams, .answers = &.{.{ .team_id = "team_saml", .answer = .{ .models = 176 } }}, .saved = true, .target_state = .usable, .requests = 1, .trace = &.{needs_sso_labs} },
        .{ .teams_body = signed_in_teams, .answers = &.{.{ .team_id = "team_saml", .answer = .{ .http_status = 503 } }}, .saved = true, .target_state = .{ .busy = .{ .http_status = 503 } }, .requests = 2, .trace = &.{ "team=1 outcome=busy reason=passing http_status=503 tries=2", needs_sso_labs } },
        .{ .teams_body = still_limited_teams, .answers = &.{}, .saved = false, .target_state = .{ .needs_team_sign_in = .{ .saml = true } }, .requests = 0, .trace = &.{} },
        .{ .teams_body = signed_in_teams, .answers = &.{.{ .team_id = "team_saml", .answer = .{ .http_status = 403 } }}, .saved = false, .target_state = .{ .refused = .{ .reason = .no_access, .http_status = 403 } }, .requests = 1, .trace = &.{"team=1 outcome=refused reason=no_access http_status=403 tries=1"} },
        .{ .teams_body = other_account_teams, .answers = &.{}, .saved = false, .target_state = null, .requests = 0, .trace = &.{} },
    };
    sign_in_trace.reset();
    defer sign_in_trace.reset();
    for (cases) |case| {
        sign_in_trace.reset();
        var calls = std.atomic.Value(usize).init(0);
        const answers: TeamAnswers = .{ .answers = case.answers, .calls = &calls };
        var transport: TeamSignInTransport = .{ .teams_body = case.teams_body };
        var cancel_flag = std.atomic.Value(bool).init(false);
        const context = try testTeamSignInContext(alloc, "team_saml", &answers, &cancel_flag);
        defer TeamSignInContext.deinit(context, alloc);
        var token = try testTokenSet(alloc);
        defer token.deinit(alloc);

        var completion = try completeTeamSignIn(context, alloc, transport.provider(), "https://vercel.test", "client", &token);
        defer completion.deinit(alloc);
        const selection = &completion.vercel;
        try std.testing.expectEqual(case.saved, selection.session != null);
        // A kept-out login is revoked: its refresh token and its access token.
        try std.testing.expectEqual(@as(usize, if (case.saved) 0 else 2), transport.revocations);
        if (selection.session) |session| try std.testing.expectEqualStrings("team_saml", session.team_id.?);
        const target = teamIndexById(selection.teams.items, "team_saml");
        if (case.target_state) |want| {
            try std.testing.expectEqualDeep(want, selection.teams.items[target.?].state);
        } else try std.testing.expectEqual(@as(?usize, null), target);
        try std.testing.expectEqual(case.requests, calls.load(.seq_cst));
        var events: [64]sign_in_trace.Event = undefined;
        const count = sign_in_trace.snapshot(&events);
        var rows: usize = 0;
        for (events[0..count]) |*event| {
            if (event.kind != .team_check) continue;
            try std.testing.expect(rows < case.trace.len);
            try std.testing.expectEqualStrings(case.trace[rows], event.detail());
            rows += 1;
        }
        try std.testing.expectEqual(case.trace.len, rows);
    }
}

test "the team checks stop at their time limit, and a team still unanswered stays unchecked" {
    const alloc = std.testing.allocator;
    const Blocking = struct {
        fn check(_: ?*anyopaque, _: Allocator, credential: credentials.Credential, cancel_flag: *std.atomic.Value(bool)) Allocator.Error!team_readiness.Answer {
            if (std.mem.eql(u8, credential.team_id.?, "team_fast")) return .{ .models = 3 };
            // A request that never answers ends only when fx stops it.
            while (!cancel_flag.load(.acquire)) io_mod.sleep(5 * std.time.ns_per_ms);
            return .no_answer;
        }
    };
    var transport: TeamSignInTransport = .{ .teams_body =
        \\{"teams":[{"id":"team_fast","slug":"fast","name":"Fast"},{"id":"team_hung","slug":"hung","name":"Hung"}]}
    };
    var selection: TeamSelection = .{ .teams = try fetchTeams(alloc, transport.provider(), "token", "https://vercel.test") };
    defer selection.deinit(alloc);
    var token = try testTokenSet(alloc);
    defer token.deinit(alloc);
    selection.session = try take_login_session(alloc, "https://vercel.test", "client", &token, null, 0);
    var cancel_flag = std.atomic.Value(bool).init(false);

    const started = io_mod.milliTimestamp();
    try checkTeamsWithin(alloc, &selection, .{ .check_fn = Blocking.check }, &cancel_flag, 100);
    const took = io_mod.milliTimestamp() - started;

    try std.testing.expectEqual(team_readiness.State.usable, selection.teams.items[0].state);
    try std.testing.expectEqual(team_readiness.State.unchecked, selection.teams.items[1].state);
    // The caller's cancel flag stays its own.
    try std.testing.expect(!cancel_flag.load(.acquire));
    try std.testing.expect(took < 2_000);
}

test "a team sign-in saves nothing when its completion has no login" {
    // No session means `completeTeamSignIn` revoked it; the default save
    // would fail the sign-in instead.
    try saveTeamSignIn(null, std.testing.allocator, .{ .vercel = .{} }, save_gate.open);
    // Its end is still ordered with a cancel.
    const Refusing = struct {
        fn enter(_: ?*anyopaque) bool {
            return false;
        }
    };
    const refusing: SaveGate = .{ .context = null, .enter_fn = Refusing.enter, .cancel_flag = save_gate.open.cancel_flag };
    try std.testing.expectError(error.Cancelled, saveTeamSignIn(null, std.testing.allocator, .{ .vercel = .{} }, refusing));
}

test "a team sign-in that cannot start frees its checker once" {
    const alloc = std.testing.allocator;
    const Release = struct {
        var count: usize = 0;
        fn release(_: ?*anyopaque, _: Allocator) void {
            count += 1;
        }
    };
    Release.count = 0;
    var runtime: SignInRuntime = .{};
    defer runtime.deinit(alloc);
    var poll = LoginPollTestState.init(alloc, &.{.pending});
    defer poll.deinit();
    try std.testing.expect(try runtime.startPreparedCooperative(alloc, try makeTestPreparedLogin(alloc), .{ .poll = poll.deps() }));
    const answers: TeamAnswers = .{ .answers = &.{} };
    try std.testing.expect(!try runtime.startTeamSignIn(alloc, oauth_transport.unavailable_provider, .{
        .team_id = "team_saml",
        .checker = answers.checker(),
        .checker_deinit = Release.release,
    }));
    try std.testing.expectEqual(@as(usize, 1), Release.count);
}

fn makeTestPreparedLogin(alloc: Allocator) !PreparedLogin {
    var metadata = try oauth.parseMetadata(
        alloc,
        "{\"issuer\":\"https://vercel.test\",\"device_authorization_endpoint\":\"https://vercel.test/device\",\"token_endpoint\":\"https://vercel.test/token\"}",
    );
    errdefer metadata.deinit(alloc);
    var device = try oauth.parseDeviceAuthorization(
        alloc,
        "{\"device_code\":\"device\",\"user_code\":\"USER-CODE\",\"verification_uri\":\"https://vercel.test/oauth/device\",\"verification_uri_complete\":\"https://vercel.test/oauth/device?code=USER-CODE\",\"expires_in\":60,\"interval\":1}",
    );
    errdefer device.deinit(alloc);
    return .{
        .metadata = metadata,
        .device = device,
        .client_id = try alloc.dupe(u8, "client"),
    };
}

fn blockingSleep(milliseconds: u64) void {
    var threaded: std.Io.Threaded = .init_single_threaded;
    threaded.io().sleep(.fromMilliseconds(@intCast(milliseconds)), .real) catch {};
}

fn waitForAtomic(flag: *std.atomic.Value(bool), timeout_ms: u64) bool {
    var remaining_ms = timeout_ms;
    while (remaining_ms > 0) : (remaining_ms -= 1) {
        if (flag.load(.seq_cst)) return true;
        blockingSleep(1);
    }
    return flag.load(.seq_cst);
}

fn waitForSignInTransition(
    runtime: *SignInRuntime,
    alloc: Allocator,
    timeout_ms: u64,
) SignInTransition {
    var remaining_ms = timeout_ms;
    while (remaining_ms > 0) : (remaining_ms -= 1) {
        const transition = runtime.pollTransition(alloc);
        if (transition != .none) return transition;
        blockingSleep(1);
    }
    return runtime.pollTransition(alloc);
}

test "sign-in runtime releases an owned provider context exactly once" {
    const Cleanup = struct {
        fn run(raw: ?*anyopaque, _: Allocator) void {
            const count: *usize = @ptrCast(@alignCast(raw.?));
            count.* += 1;
        }
    };

    const alloc = std.testing.allocator;
    var cleanup_count: usize = 0;
    var runtime: SignInRuntime = .{};
    try std.testing.expect(try runtime.startPreparedCooperative(
        alloc,
        try makeTestPreparedLogin(alloc),
        .{
            .ctx = &cleanup_count,
            .deinit_ctx = Cleanup.run,
        },
    ));
    try std.testing.expect(runtime.cancel(alloc));
    runtime.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), cleanup_count);
}

test "sign-in snapshot reports preparing only until the device code exists" {
    const alloc = std.testing.allocator;
    var runtime: SignInRuntime = .{};
    try std.testing.expect(!runtime.snapshot().preparing);

    // `start` on a native host polls before its worker has the device code.
    runtime.state = .polling;
    try std.testing.expect(runtime.snapshot().preparing);
    try std.testing.expect(!runtime.takeBrowserPending());
    runtime.state = .idle;

    try std.testing.expect(try runtime.startPreparedCooperative(alloc, try makeTestPreparedLogin(alloc), .{}));
    const prepared = runtime.snapshot();
    try std.testing.expectEqual(SignInState.polling, prepared.state);
    try std.testing.expect(!prepared.preparing);
    try std.testing.expect(prepared.verification_uri.len > 0);
    try std.testing.expect(runtime.cancel(alloc));
    runtime.deinit(alloc);
}

const WithholdingTokenFixture = struct {
    io_backend: std.Io.Threaded = .init_single_threaded,
    server: std.Io.net.Server,
    thread: ?std.Thread = null,
    server_open: bool = true,
    stopping: std.atomic.Value(bool) = .init(false),
    accepted: std.atomic.Value(bool) = .init(false),
    failure: ?anyerror = null,

    fn init() !@This() {
        var fixture: @This() = .{ .server = undefined };
        var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        fixture.server = try address.listen(fixture.io(), .{ .reuse_address = true });
        return fixture;
    }

    fn start(self: *@This()) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn deinit(self: *@This()) void {
        if (!self.server_open) return;
        self.stopping.store(true, .seq_cst);
        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
        }
        self.server.deinit(self.io());
        self.server_open = false;
    }

    fn tokenEndpoint(self: *@This(), alloc: Allocator) ![]u8 {
        return alloc.print("http://127.0.0.1:{d}/oauth/token", .{
            self.server.socket.address.getPort(),
        });
    }

    fn io(self: *@This()) std.Io {
        return self.io_backend.io();
    }

    fn run(self: *@This()) void {
        self.runFallible() catch |err| {
            self.failure = err;
        };
    }

    fn runFallible(self: *@This()) !void {
        const zio = self.io();
        var stream = (try testing_listener.acceptUnlessStopping(&self.server, zio, &self.stopping)) orelse return;
        defer stream.close(zio);
        if (self.stopping.load(.seq_cst)) return;
        self.accepted.store(true, .seq_cst);
        while (!self.stopping.load(.seq_cst)) blockingSleep(10);
    }
};

fn makeLoopbackPreparedLogin(alloc: Allocator, token_endpoint: []const u8) !PreparedLogin {
    const issuer = try alloc.dupe(u8, token_endpoint[0..std.mem.findScalarLast(u8, token_endpoint, '/').?]);
    errdefer alloc.free(issuer);
    const device_endpoint = try alloc.print("{s}/device", .{issuer});
    errdefer alloc.free(device_endpoint);
    const owned_token_endpoint = try alloc.dupe(u8, token_endpoint);
    errdefer alloc.free(owned_token_endpoint);
    var device = try oauth.parseDeviceAuthorization(
        alloc,
        "{\"device_code\":\"device\",\"user_code\":\"USER-CODE\",\"verification_uri\":\"https://vercel.test/oauth/device\",\"expires_in\":60,\"interval\":1}",
    );
    errdefer device.deinit(alloc);
    return .{
        .metadata = .{
            .issuer = issuer,
            .device_authorization_endpoint = device_endpoint,
            .token_endpoint = owned_token_endpoint,
        },
        .device = device,
        .client_id = try alloc.dupe(u8, "client"),
    };
}

fn elapsedAwakeMs(started: std.Io.Clock.Timestamp) i64 {
    return started.durationTo(std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake)).raw.toMilliseconds();
}

test "cooperative sign-in polls once per pulse and shares pending and slow_down timing" {
    const alloc = std.testing.allocator;
    var runtime: SignInRuntime = .{};
    defer runtime.deinit(alloc);
    var state = CooperativeSignInTestState.init(alloc, &.{ .pending, .slow_down, .success });
    defer state.deinit();
    try std.testing.expect(try runtime.startPreparedCooperative(
        alloc,
        try makeTestPreparedLogin(alloc),
        state.deps(),
    ));

    runtime.pulseCooperative(alloc);
    try std.testing.expectEqual(@as(usize, 1), state.poll.poll_index);
    try std.testing.expectEqual(@as(i64, 1000), runtime.attempt.?.poll_state.?.next_poll_at_ms);
    runtime.pulseCooperative(alloc);
    try std.testing.expectEqual(@as(usize, 1), state.poll.poll_index);

    state.poll.now_ms = 1000;
    runtime.pulseCooperative(alloc);
    try std.testing.expectEqual(@as(usize, 2), state.poll.poll_index);
    try std.testing.expectEqual(@as(u64, 6000), runtime.attempt.?.poll_state.?.interval_ms);
    try std.testing.expectEqual(@as(i64, 7000), runtime.attempt.?.poll_state.?.next_poll_at_ms);
    state.poll.now_ms = 6999;
    runtime.pulseCooperative(alloc);
    try std.testing.expectEqual(@as(usize, 2), state.poll.poll_index);

    state.poll.now_ms = 7000;
    runtime.pulseCooperative(alloc);
    var transition = runtime.pollTransition(alloc);
    switch (transition) {
        .succeeded => |*selection| selection.deinit(alloc),
        else => return error.TestExpectedSuccessfulSignIn,
    }
    try std.testing.expectEqual(@as(usize, 1), state.complete_count);
    try std.testing.expectEqual(@as(usize, 1), state.save_count);
}

test "cooperative sign-in cancellation publishes no session" {
    const alloc = std.testing.allocator;
    var runtime: SignInRuntime = .{};
    defer runtime.deinit(alloc);
    var state = CooperativeSignInTestState.init(alloc, &.{.pending});
    defer state.deinit();
    try std.testing.expect(try runtime.startPreparedCooperative(
        alloc,
        try makeTestPreparedLogin(alloc),
        state.deps(),
    ));
    runtime.pulseCooperative(alloc);

    try std.testing.expect(runtime.cancel(alloc));
    try std.testing.expectEqual(SignInTransition.cancelled, runtime.pollTransition(alloc));
    try std.testing.expectEqual(@as(usize, 0), state.complete_count);
    try std.testing.expectEqual(@as(usize, 0), state.save_count);
}

test "cooperative sign-in reports device-code expiry without another poll" {
    const alloc = std.testing.allocator;
    var runtime: SignInRuntime = .{};
    defer runtime.deinit(alloc);
    var state = CooperativeSignInTestState.init(alloc, &.{.success});
    defer state.deinit();
    var prepared = try makeTestPreparedLogin(alloc);
    prepared.device.expires_in = 1;
    try std.testing.expect(try runtime.startPreparedCooperative(alloc, prepared, state.deps()));
    state.poll.now_ms = 1000;
    runtime.pulseCooperative(alloc);

    switch (runtime.pollTransition(alloc)) {
        .failed => |err| try std.testing.expectEqual(LoginError.LoginTimedOut, err),
        else => return error.TestExpectedExpiredSignIn,
    }
    try std.testing.expectEqual(@as(usize, 0), state.poll.poll_index);
    try std.testing.expectEqual(@as(usize, 0), state.save_count);
}

test "cooperative sign-in store failure is traced and becomes a recoverable transition" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "sign-in-store-failure.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "auth");

    var runtime: SignInRuntime = .{};
    defer runtime.deinit(alloc);
    var state = CooperativeSignInTestState.init(alloc, &.{.success});
    defer state.deinit();
    state.fail_save = true;
    try std.testing.expect(try runtime.startPreparedCooperative(
        alloc,
        try makeTestPreparedLogin(alloc),
        state.deps(),
    ));
    runtime.pulseCooperative(alloc);

    switch (runtime.pollTransition(alloc)) {
        .failed => |err| try std.testing.expectEqual(error.CredentialPersistenceFailed, err),
        else => return error.TestExpectedStoreFailure,
    }
    debug_trace.shutdown();
    var trace_file = try std.Io.Dir.openFileAbsolute(std.testing.io, trace_path, .{});
    defer trace_file.close(std.testing.io);
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 4096);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "sign-in session save failed err=TestStoreCommitFailed") != null);
    try std.testing.expect(std.mem.find(u8, trace, "access") == null);
    try std.testing.expect(std.mem.find(u8, trace, "refresh") == null);
}

/// A provider that grants `access` only once released, however the poll is
/// cancelled, as a token request already on the wire does.
const HeldGrant = struct {
    access: []const u8,
    started: std.atomic.Value(bool) = .init(false),
    released: std.atomic.Value(bool) = .init(false),
    save_count: std.atomic.Value(usize) = .init(0),

    fn of(raw: ?*anyopaque) *HeldGrant {
        return @ptrCast(@alignCast(raw.?));
    }

    fn deps(self: *HeldGrant) SignInRuntimeDeps {
        return .{
            .ctx = self,
            .poll = .{ .ctx = self, .poll_device_token = poll },
            .complete = complete,
            .save = save,
        };
    }

    fn poll(raw: ?*anyopaque, poll_alloc: Allocator, _: oauth_transport.Provider, _: oauth.Metadata, _: []const u8, _: []const u8, _: *std.atomic.Value(bool), _: std.Io.Clock.Timestamp) !oauth.PollResult {
        const self = of(raw);
        self.started.store(true, .seq_cst);
        // A failed yield only spins once more.
        while (!self.released.load(.seq_cst)) std.Thread.yield() catch {};
        var token = try testTokenSet(poll_alloc);
        poll_alloc.free(token.access_token);
        token.access_token = try poll_alloc.dupe(u8, self.access);
        return .{ .success = token };
    }

    fn complete(_: ?*anyopaque, complete_alloc: Allocator, _: oauth_transport.Provider, issuer_url: []const u8, client_id: []const u8, token: *oauth.TokenSet) !SignInCompletion {
        return .{ .vercel = .{ .session = try take_login_session(complete_alloc, issuer_url, client_id, token, null, 0) } };
    }

    fn save(raw: ?*anyopaque, _: Allocator, _: SignInCompletion, gate: save_gate.SaveGate) !void {
        if (!gate.enter()) return error.Cancelled;
        _ = of(raw).save_count.fetchAdd(1, .seq_cst);
    }

    /// Releases the grant after `give_up_ms`, or once `stop` is set, so a
    /// build whose cancel waits for the poll returns, late. For a thread of
    /// its own.
    fn releaseLater(self: *HeldGrant, stop: *const std.atomic.Value(bool), give_up_ms: i64) void {
        const deadline_ms = io_mod.awakeMilliTimestamp() + give_up_ms;
        // A failed yield only spins once more.
        while (!stop.load(.seq_cst) and io_mod.awakeMilliTimestamp() < deadline_ms) std.Thread.yield() catch {};
        self.released.store(true, .seq_cst);
    }
};

test "a sign-in cancelled on the input loop returns while its poll is held" {
    if (builtin.single_threaded or host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var held: HeldGrant = .{ .access = "late-access" };
    var runtime: SignInRuntime = .{};
    defer runtime.deinit(alloc);
    var stop = std.atomic.Value(bool).init(false);
    const releaser = try std.Thread.spawn(.{}, HeldGrant.releaseLater, .{ &held, &stop, 2_000 });
    defer releaser.join();
    defer stop.store(true, .seq_cst);

    try std.testing.expect(try runtime.startPrepared(alloc, try makeTestPreparedLogin(alloc), held.deps()));
    try std.testing.expect(waitForAtomic(&held.started, 2_000));
    const reports = input_loop_guard.reportCountForTest();
    input_loop_guard.enter();
    const cancelled = runtime.cancel(alloc);
    input_loop_guard.leave();
    try std.testing.expect(cancelled);
    try std.testing.expect(!held.released.load(.seq_cst));
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
    try std.testing.expectEqual(SignInTransition.cancelled, runtime.pollTransition(alloc));
}

test "a grant that arrives after a cancel is handed over once, as its own source, and never reaches the newer sign-in" {
    if (builtin.single_threaded or host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var late_grant: HeldGrant = .{ .access = "late-access" };
    var newer: HeldGrant = .{ .access = "new-access" };
    var runtime: SignInRuntime = .{};
    defer runtime.deinit(alloc);
    defer newer.released.store(true, .seq_cst);
    var stop = std.atomic.Value(bool).init(false);
    const releaser = try std.Thread.spawn(.{}, HeldGrant.releaseLater, .{ &late_grant, &stop, 2_000 });
    defer releaser.join();
    defer stop.store(true, .seq_cst);

    // A Codex sign-in, cancelled on the input loop while its token request
    // is on the wire.
    runtime.source = .chatgpt_subscription;
    try std.testing.expect(try runtime.startPrepared(alloc, try makeTestPreparedLogin(alloc), late_grant.deps()));
    try std.testing.expect(waitForAtomic(&late_grant.started, 2_000));
    input_loop_guard.enter();
    _ = runtime.cancel(alloc);
    input_loop_guard.leave();
    try std.testing.expect(!late_grant.released.load(.seq_cst));
    try std.testing.expectEqual(SignInTransition.cancelled, runtime.pollTransition(alloc));

    // A newer fx login sign-in polls while the old poll still waits.
    runtime.source = .fx_login;
    try std.testing.expect(try runtime.startPrepared(alloc, try makeTestPreparedLogin(alloc), newer.deps()));
    try std.testing.expect(waitForAtomic(&newer.started, 2_000));

    // The old provider grants after the cancel, and the old attempt ends
    // while the newer one polls: nothing of it reaches the newer sign-in.
    stop.store(true, .seq_cst);
    runtime.awaitRetired(null);
    newer.released.store(true, .seq_cst);
    switch (waitForSignInTransition(&runtime, alloc, 2_000)) {
        .succeeded => |completed| {
            var selection = completed;
            defer selection.deinit(alloc);
            try std.testing.expectEqualStrings("new-access", selection.vercel.session.?.access_token);
        },
        else => return error.TestExpectedNewerSignIn,
    }

    // The old tokens come back once, as the Codex sign-in's, and nothing
    // saves them.
    var late = runtime.takeLate() orelse return error.TestExpectedLateTokens;
    defer late.tokens.deinit(alloc);
    try std.testing.expectEqual(credentials.Source.chatgpt_subscription, late.source);
    try std.testing.expectEqualStrings("late-access", late.tokens.access_token);
    try std.testing.expect(runtime.takeLate() == null);
    try std.testing.expect(runtime.takeDiscarded() == null);
    try std.testing.expectEqual(@as(usize, 0), late_grant.save_count.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), newer.save_count.load(.seq_cst));
}

test "VT-8(b) cancelling sign-in during the inter-poll wait publishes and saves nothing" {
    const alloc = std.testing.allocator;
    var runtime: SignInRuntime = .{};
    defer runtime.deinit(alloc);
    var state = SignInTestState{ .mode = .pending_then_wait };

    try std.testing.expect(try runtime.startPrepared(
        alloc,
        try makeTestPreparedLogin(alloc),
        state.deps(),
    ));
    try std.testing.expect(waitForAtomic(&state.poll_started, 500));
    try std.testing.expect(runtime.cancel(alloc));

    try std.testing.expectEqual(SignInTransition.cancelled, runtime.pollTransition(alloc));
    try std.testing.expect(runtime.attempt == null);
    // The retired worker ends on its own and still publishes nothing.
    runtime.awaitRetired(null);
    try std.testing.expect(runtime.retired == null);
    try std.testing.expectEqual(@as(usize, 0), state.complete_count.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), state.save_count.load(.seq_cst));
}

test "VT-8(b) cancelling sign-in during an in-flight poll publishes and saves nothing" {
    const alloc = std.testing.allocator;
    var runtime: SignInRuntime = .{};
    defer runtime.deinit(alloc);
    var state = SignInTestState{ .mode = .in_flight };

    try std.testing.expect(try runtime.startPrepared(
        alloc,
        try makeTestPreparedLogin(alloc),
        state.deps(),
    ));
    try std.testing.expect(waitForAtomic(&state.poll_started, 500));
    try std.testing.expect(runtime.cancel(alloc));

    try std.testing.expectEqual(SignInTransition.cancelled, runtime.pollTransition(alloc));
    try std.testing.expect(runtime.attempt == null);
    // The retired worker ends on its own and still publishes nothing.
    runtime.awaitRetired(null);
    try std.testing.expect(runtime.retired == null);
    try std.testing.expectEqual(@as(usize, 0), state.complete_count.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), state.save_count.load(.seq_cst));
}

test "a sign-in cancelled after the provider granted its tokens hands them over to revoke" {
    const alloc = std.testing.allocator;
    const Where = enum { poll, completion_stopped, after_completion };
    const Cancels = struct {
        where: Where,
        /// The attempt's own flag, through `cancel_slot`.
        cancel: *std.atomic.Value(bool) = undefined,
        done: std.atomic.Value(bool) = .init(false),
        save_count: std.atomic.Value(usize) = .init(0),

        fn of(raw: ?*anyopaque) *@This() {
            return @ptrCast(@alignCast(raw.?));
        }

        fn poll(raw: ?*anyopaque, poll_alloc: Allocator, _: oauth_transport.Provider, _: oauth.Metadata, _: []const u8, _: []const u8, _: *std.atomic.Value(bool), _: std.Io.Clock.Timestamp) !oauth.PollResult {
            const self = of(raw);
            // The person presses Esc while the provider grants the tokens.
            if (self.where == .poll) {
                self.cancel.store(true, .seq_cst);
                self.done.store(true, .seq_cst);
            }
            return .{ .success = try testTokenSet(poll_alloc) };
        }

        fn complete(raw: ?*anyopaque, complete_alloc: Allocator, _: oauth_transport.Provider, issuer_url: []const u8, client_id: []const u8, token: *oauth.TokenSet) !SignInCompletion {
            const self = of(raw);
            defer self.done.store(true, .seq_cst);
            self.cancel.store(true, .seq_cst);
            if (self.where == .completion_stopped) return error.Cancelled;
            return .{ .vercel = .{ .session = try take_login_session(complete_alloc, issuer_url, client_id, token, null, 0) } };
        }

        fn save(raw: ?*anyopaque, _: Allocator, _: SignInCompletion, gate: save_gate.SaveGate) !void {
            if (!gate.enter()) return error.Cancelled;
            _ = of(raw).save_count.fetchAdd(1, .seq_cst);
        }
    };
    for ([_]Where{ .poll, .completion_stopped, .after_completion }) |where| {
        var runtime: SignInRuntime = .{};
        defer runtime.deinit(alloc);
        var cancels: Cancels = .{ .where = where };
        try std.testing.expect(try runtime.startPrepared(alloc, try makeTestPreparedLogin(alloc), .{
            .ctx = &cancels,
            .cancel_slot = &cancels.cancel,
            .poll = .{ .ctx = &cancels, .poll_device_token = Cancels.poll },
            .complete = Cancels.complete,
            .save = Cancels.save,
        }));
        try std.testing.expect(waitForAtomic(&cancels.done, 2000));
        _ = runtime.cancel(alloc);
        // The cancelled attempt hands its tokens over once its worker ended.
        runtime.awaitRetired(null);

        const late = runtime.takeLate() orelse return error.TestExpectedDiscardedTokens;
        try std.testing.expectEqual(credentials.Source.fx_login, late.source);
        var discarded = late.tokens;
        defer discarded.deinit(alloc);
        try std.testing.expectEqualStrings("access", discarded.access_token);
        try std.testing.expectEqualStrings("refresh", discarded.refresh_token.?);
        try std.testing.expectEqualStrings("https://vercel.test", discarded.issuer);
        try std.testing.expectEqualStrings("client", discarded.client_id);
        try std.testing.expect(runtime.takeLate() == null);
        try std.testing.expect(runtime.takeDiscarded() == null);
        try std.testing.expectEqual(@as(usize, 0), cancels.save_count.load(.seq_cst));
    }
}

test "a save that ends after a cancel ends the sign-in cancelled and hands its tokens over to revoke" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const CancelledSave = struct {
        save_err: anyerror,
        saving: std.Io.Event = .unset,
        proceed: std.Io.Event = .unset,
        /// What the save saw once the person cancelled.
        lock_wait_stopped: bool = false,
        gate_let_in: bool = false,

        fn of(raw: ?*anyopaque) *@This() {
            return @ptrCast(@alignCast(raw.?));
        }

        fn poll(_: ?*anyopaque, poll_alloc: Allocator, _: oauth_transport.Provider, _: oauth.Metadata, _: []const u8, _: []const u8, _: *std.atomic.Value(bool), _: std.Io.Clock.Timestamp) !oauth.PollResult {
            return .{ .success = try testTokenSet(poll_alloc) };
        }

        fn complete(_: ?*anyopaque, complete_alloc: Allocator, _: oauth_transport.Provider, issuer_url: []const u8, client_id: []const u8, token: *oauth.TokenSet) !SignInCompletion {
            return .{ .vercel = .{ .session = try take_login_session(complete_alloc, issuer_url, client_id, token, null, 0) } };
        }

        // The person cancels while the save waits for its store's lock. The
        // gate then refuses the write, or the lock wait gives up first, at
        // the attempt's cancel.
        fn save(raw: ?*anyopaque, _: Allocator, _: SignInCompletion, gate: save_gate.SaveGate) !void {
            const self = of(raw);
            self.saving.set(io_mod.getIo());
            if (!testing_event.setInTime(&self.proceed)) return error.TimedOut;
            self.lock_wait_stopped = gate.cancel_flag.load(.seq_cst);
            if (self.save_err == error.Cancelled) {
                self.gate_let_in = gate.enter();
                if (self.gate_let_in) return;
            }
            return self.save_err;
        }
    };
    for ([_]anyerror{ error.Cancelled, error.LockBusy }) |save_err| {
        var runtime: SignInRuntime = .{};
        defer runtime.deinit(alloc);
        var cancelled_save: CancelledSave = .{ .save_err = save_err };
        // Lets the save go on every way out, before `runtime.deinit` awaits it.
        defer cancelled_save.proceed.set(io_mod.getIo());
        try std.testing.expect(try runtime.startPrepared(alloc, try makeTestPreparedLogin(alloc), .{
            .ctx = &cancelled_save,
            .poll = .{ .ctx = &cancelled_save, .poll_device_token = CancelledSave.poll },
            .complete = CancelledSave.complete,
            .save = CancelledSave.save,
        }));
        try std.testing.expect(testing_event.setInTime(&cancelled_save.saving));

        // The cancel retires the attempt at once, while its save still waits.
        try std.testing.expect(runtime.cancel(alloc));
        try std.testing.expectEqual(std.meta.Tag(SignInTransition).cancelled, std.meta.activeTag(runtime.pollTransition(alloc)));
        cancelled_save.proceed.set(io_mod.getIo());
        runtime.awaitRetired(null);
        try std.testing.expect(cancelled_save.lock_wait_stopped);
        try std.testing.expect(!cancelled_save.gate_let_in);
        // The retired attempt's granted tokens reach `takeLate` to revoke.
        var late = runtime.takeLate() orelse return error.TestExpectedLateTokens;
        defer late.tokens.deinit(alloc);
        try std.testing.expectEqualStrings("access", late.tokens.access_token);
        try std.testing.expectEqualStrings("refresh", late.tokens.refresh_token.?);
        try std.testing.expect(runtime.takeDiscarded() == null);
    }
}

/// A save that waits for its store's lock until `release`, then passes its
/// gate as a real store does.
const LockWaitSave = struct {
    waiting: std.Io.Event = .unset,
    release: std.Io.Event = .unset,
    entered: std.Io.Event = .unset,
    wait_after_gate: bool = false,
    gate_let_in: ?bool = null,
    /// Holds the worker in `deps.finish`, after it published its end and
    /// before it returns, until `finish_release`.
    hold_finish: bool = false,
    finish_entered: std.Io.Event = .unset,
    finish_release: std.Io.Event = .unset,

    fn of(raw: ?*anyopaque) *LockWaitSave {
        return @ptrCast(@alignCast(raw.?));
    }

    fn poll(_: ?*anyopaque, poll_alloc: Allocator, _: oauth_transport.Provider, _: oauth.Metadata, _: []const u8, _: []const u8, _: *std.atomic.Value(bool), _: std.Io.Clock.Timestamp) !oauth.PollResult {
        return .{ .success = try testTokenSet(poll_alloc) };
    }

    fn complete(_: ?*anyopaque, complete_alloc: Allocator, _: oauth_transport.Provider, issuer_url: []const u8, client_id: []const u8, token: *oauth.TokenSet) !SignInCompletion {
        return .{ .vercel = .{ .session = try take_login_session(complete_alloc, issuer_url, client_id, token, null, 0) } };
    }

    fn save(raw: ?*anyopaque, _: Allocator, _: SignInCompletion, gate: save_gate.SaveGate) !void {
        const self = of(raw);
        if (!self.wait_after_gate) {
            self.waiting.set(io_mod.getIo());
            if (!testing_event.setInTime(&self.release)) return error.TimedOut;
        }
        self.gate_let_in = gate.enter();
        if (!self.gate_let_in.?) return error.Cancelled;
        self.entered.set(io_mod.getIo());
        if (self.wait_after_gate and !testing_event.setInTime(&self.release)) return error.TimedOut;
    }

    fn finish(raw: ?*anyopaque, _: Allocator, _: bool) void {
        const self = of(raw);
        if (!self.hold_finish) return;
        self.finish_entered.set(io_mod.getIo());
        _ = testing_event.setInTime(&self.finish_release);
    }

    fn start(self: *LockWaitSave, runtime: *SignInRuntime, alloc: Allocator) !void {
        try std.testing.expect(try runtime.startPrepared(alloc, try makeTestPreparedLogin(alloc), .{
            .ctx = self,
            .poll = .{ .ctx = self, .poll_device_token = poll },
            .complete = complete,
            .save = save,
            .finish = finish,
        }));
    }
};

test "a save that waits for its store's lock holds no runtime lock, so a cancel ends the sign-in at once" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var lock_wait: LockWaitSave = .{};
    var runtime: SignInRuntime = .{};
    defer runtime.deinit(alloc);
    // Lets the save go on every way out, before `runtime.deinit` awaits it.
    defer lock_wait.release.set(io_mod.getIo());
    try lock_wait.start(&runtime, alloc);
    try std.testing.expect(testing_event.setInTime(&lock_wait.waiting));

    // The screen and the CLI read the sign-in while the save waits.
    const free = runtime.mutex.tryLock();
    if (free) runtime.mutex.unlock(io_mod.getIo());
    try std.testing.expect(free);
    try std.testing.expectEqual(SignInState.polling, runtime.snapshot().state);

    // `cancel` returns while the save still waits, and the gate then refuses.
    try std.testing.expect(runtime.cancel(alloc));
    try std.testing.expectEqual(std.meta.Tag(SignInTransition).cancelled, std.meta.activeTag(runtime.pollTransition(alloc)));
    lock_wait.release.set(io_mod.getIo());
    runtime.awaitRetired(null);
    try std.testing.expectEqual(@as(?bool, false), lock_wait.gate_let_in);
    var late = runtime.takeLate() orelse return error.TestExpectedLateTokens;
    defer late.tokens.deinit(alloc);
    try std.testing.expectEqualStrings("refresh", late.tokens.refresh_token.?);
}

test "a cancel after the save passed its gate is too late, leaves the attempt to publish, and the saved login stands" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var lock_wait: LockWaitSave = .{ .wait_after_gate = true };
    var runtime: SignInRuntime = .{};
    defer runtime.deinit(alloc);
    defer lock_wait.release.set(io_mod.getIo());
    try lock_wait.start(&runtime, alloc);
    try std.testing.expect(testing_event.setInTime(&lock_wait.entered));
    try std.testing.expectEqual(SignInState.saving, runtime.snapshot().state);

    // The save still writes: the cancel returns false at once, retires
    // nothing, and the sign-in shows its save.
    try std.testing.expect(!runtime.cancel(alloc));
    try std.testing.expectEqual(SignInState.saving, runtime.snapshot().state);
    try std.testing.expectEqual(std.meta.Tag(SignInTransition).none, std.meta.activeTag(runtime.pollTransition(alloc)));
    lock_wait.release.set(io_mod.getIo());
    runtime.awaitSave(null);
    switch (runtime.pollTransition(alloc)) {
        .succeeded => |completion| {
            var owned = completion;
            owned.deinit(alloc);
        },
        else => return error.TestExpectedSucceededSignIn,
    }
    try std.testing.expect(runtime.takeDiscarded() == null);
    try std.testing.expect(runtime.takeLate() == null);
}

test "a cancel that came too late reports the saved login even when the save published its end before the wait began" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var lock_wait: LockWaitSave = .{ .wait_after_gate = true, .hold_finish = true };
    var runtime: SignInRuntime = .{};
    defer runtime.deinit(alloc);
    // Lets the worker go on every way out, before `runtime.deinit` awaits it.
    defer lock_wait.finish_release.set(io);
    defer lock_wait.release.set(io);
    try lock_wait.start(&runtime, alloc);
    try std.testing.expect(testing_event.setInTime(&lock_wait.entered));
    try std.testing.expect(!runtime.cancel(alloc));

    // The save lands and publishes its end; the worker then stops in
    // `deps.finish`, before it returns.
    lock_wait.release.set(io);
    try std.testing.expect(testing_event.setInTime(&lock_wait.finish_entered));
    try std.testing.expectEqual(SignInState.succeeded, runtime.snapshot().state);

    // Only now does the CLI's wait begin, as `endOnInterrupt` runs it.
    const Reporter = struct {
        runtime: *SignInRuntime,
        alloc: Allocator,
        returned: std.Io.Event = .unset,
        end: ?std.meta.Tag(SignInTransition) = null,

        fn run(self: *@This()) void {
            self.runtime.awaitSave(null);
            var transition = self.runtime.pollTransition(self.alloc);
            self.end = std.meta.activeTag(transition);
            switch (transition) {
                .succeeded => |*completion| completion.deinit(self.alloc),
                .none, .failed, .cancelled => {},
            }
            self.returned.set(io_mod.getIo());
        }
    };
    var reporter: Reporter = .{ .runtime = &runtime, .alloc = alloc };
    const thread = try std.Thread.spawn(.{}, Reporter.run, .{&reporter});
    // A wait that ends before the worker returns reports while the worker
    // is still held here; a correct one is still waiting when this gives up.
    _ = testing_event.setWithin(&reporter.returned, 200);
    lock_wait.finish_release.set(io);
    thread.join();
    try std.testing.expectEqual(@as(?std.meta.Tag(SignInTransition), .succeeded), reporter.end);
}

test "a save writes only while the sign-in runs, and a failed save after a cancel ends as the cancel" {
    try std.testing.expect(saveMayWrite(.polling, false));
    for ([_]SignInState{ .idle, .saving, .succeeded, .failed, .cancelled }) |state| {
        try std.testing.expect(!saveMayWrite(state, false));
    }
    for (std.enums.values(SignInState)) |state| try std.testing.expect(!saveMayWrite(state, true));

    try std.testing.expectEqual(FailedSaveEnd.failed, failedSaveEnd(.saving, false));
    try std.testing.expectEqual(FailedSaveEnd.failed, failedSaveEnd(.saving, true));
    try std.testing.expectEqual(FailedSaveEnd.failed, failedSaveEnd(.polling, false));
    try std.testing.expectEqual(FailedSaveEnd.cancelled, failedSaveEnd(.polling, true));
    try std.testing.expectEqual(FailedSaveEnd.cancelled, failedSaveEnd(.cancelled, true));
    try std.testing.expectEqual(FailedSaveEnd.cancelled, failedSaveEnd(.cancelled, false));
}

/// A gate that records whether the store held its lock when it was called.
const LockProbeGate = struct {
    lock_path: []const u8,
    allow: bool,
    called: bool = false,
    lock_was_held: bool = false,

    fn enter(raw: ?*anyopaque) bool {
        const self: *LockProbeGate = @ptrCast(@alignCast(raw.?));
        self.called = true;
        const io = io_mod.getIo();
        var file = std.Io.Dir.openFileAbsolute(io, self.lock_path, .{ .mode = .read_write }) catch return false;
        // Closing the file lets go of a lock this probe took.
        defer file.close(io);
        self.lock_was_held = !(file.tryLock(io, .exclusive) catch false);
        return self.allow;
    }

    fn gate(self: *LockProbeGate) SaveGate {
        return .{ .context = self, .enter_fn = enter, .cancel_flag = save_gate.open.cancel_flag };
    }
};

test "the Vercel, Codex, and Grok stores pass the sign-in's gate under their lock and write only when it lets them" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(home);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("FX_DISABLE_KEYCHAIN", "1");
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    const Store = enum { vercel, codex, grok };
    for ([_]Store{ .vercel, .codex, .grok }) |store| {
        // The Vercel store writes the sign-in's account credential under
        // that credential's own lock (`oauth_session.fileNewLogin`).
        const files: [2][]const u8 = switch (store) {
            .vercel => .{ "credentials/acct_store_gate.json", "credentials/acct_store_gate.lock" },
            .codex => .{ "chatgpt-auth.json", "chatgpt-auth.lock" },
            .grok => .{ "grok-auth.json", "grok-auth.lock" },
        };
        const auth_path = try std.Io.Dir.path.join(alloc, &.{ home, ".fx", files[0] });
        defer alloc.free(auth_path);
        const lock_path = try std.Io.Dir.path.join(alloc, &.{ home, ".fx", files[1] });
        defer alloc.free(lock_path);
        for ([_]bool{ false, true }) |allow| {
            var probe: LockProbeGate = .{ .lock_path = lock_path, .allow = allow };
            const saved = switch (store) {
                .vercel => blk: {
                    var token = try testTokenSet(alloc);
                    defer token.deinit(alloc);
                    token.account_id = try alloc.dupe(u8, "acct_store_gate");
                    // The store reads a saved credential back, which takes
                    // only the Vercel issuer.
                    var session = try take_login_session(alloc, oauth_session.issuer, "client", &token, null, 0);
                    defer session.deinit(alloc);
                    break :blk oauth_session.saveNewSessionGated(alloc, session, probe.gate());
                },
                .codex => chatgpt_session.saveNewSessionGated(alloc, testSubscriptionSession(chatgpt_session.Session), probe.gate()),
                .grok => grok_session.saveNewSessionGated(alloc, testSubscriptionSession(grok_session.Session), probe.gate()),
            };
            if (allow) try saved else try std.testing.expectError(error.Cancelled, saved);
            try std.testing.expect(probe.called);
            try std.testing.expect(probe.lock_was_held);
            const exists = if (std.Io.Dir.accessAbsolute(io_mod.getIo(), auth_path, .{})) true else |_| false;
            try std.testing.expectEqual(allow, exists);
        }
    }
}

fn testSubscriptionSession(comptime Session: type) Session {
    return .{
        .access_token = @constCast("store-gate-access"),
        .refresh_token = @constCast("store-gate-refresh"),
        .expires_at_ms = 1_000,
        .account_id = @constCast("acct_store_gate"),
    };
}

test "a sign-in whose completion fails after the provider granted its tokens hands them over to revoke" {
    const alloc = std.testing.allocator;
    const Failure = enum { team_list, session };
    const Failing = struct {
        failure: Failure,
        save_count: std.atomic.Value(usize) = .init(0),

        fn of(raw: ?*anyopaque) *@This() {
            return @ptrCast(@alignCast(raw.?));
        }

        fn poll(_: ?*anyopaque, poll_alloc: Allocator, _: oauth_transport.Provider, _: oauth.Metadata, _: []const u8, _: []const u8, _: *std.atomic.Value(bool), _: std.Io.Clock.Timestamp) !oauth.PollResult {
            return .{ .success = try testTokenSet(poll_alloc) };
        }

        fn complete(raw: ?*anyopaque, complete_alloc: Allocator, _: oauth_transport.Provider, issuer_url: []const u8, client_id: []const u8, token: *oauth.TokenSet) !SignInCompletion {
            switch (of(raw).failure) {
                // The team list, or Grok's account lookup, fails after the grant.
                .team_list => return error.TestTeamListFailed,
                // A grant with an `expires_in` of 0 cannot become a session.
                .session => {
                    token.expires_in = 0;
                    return .{ .vercel = .{ .session = try take_login_session(complete_alloc, issuer_url, client_id, token, null, 0) } };
                },
            }
        }

        fn save(raw: ?*anyopaque, _: Allocator, _: SignInCompletion, gate: save_gate.SaveGate) !void {
            if (!gate.enter()) return error.Cancelled;
            _ = of(raw).save_count.fetchAdd(1, .seq_cst);
        }
    };
    for ([_]Failure{ .team_list, .session }) |failure| {
        var runtime: SignInRuntime = .{};
        defer runtime.deinit(alloc);
        var failing: Failing = .{ .failure = failure };
        try std.testing.expect(try runtime.startPrepared(alloc, try makeTestPreparedLogin(alloc), .{
            .ctx = &failing,
            .poll = .{ .ctx = &failing, .poll_device_token = Failing.poll },
            .complete = Failing.complete,
            .save = Failing.save,
        }));
        switch (waitForSignInTransition(&runtime, alloc, 2000)) {
            .failed => {},
            else => return error.TestExpectedFailedSignIn,
        }

        var discarded = runtime.takeDiscarded() orelse return error.TestExpectedDiscardedTokens;
        defer discarded.deinit(alloc);
        try std.testing.expectEqualStrings("access", discarded.access_token);
        try std.testing.expectEqualStrings("refresh", discarded.refresh_token.?);
        try std.testing.expectEqualStrings("https://vercel.test", discarded.issuer);
        try std.testing.expectEqualStrings("client", discarded.client_id);
        try std.testing.expectEqual(@as(usize, 0), failing.save_count.load(.seq_cst));
    }
}

test "a CLI login stopped before save traces a grant it cannot keep without a refresh token" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "unsaved-login.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "auth");

    var token = try testTokenSet(alloc);
    defer token.deinit(alloc);
    secret.zeroAndFree(alloc, token.refresh_token.?);
    token.refresh_token = null;
    keepUnsavedLogin(alloc, &token, "https://vercel.test", "client", error.InvalidTeamSelection);

    debug_trace.shutdown();
    var trace_file = std.Io.Dir.openFileAbsolute(std.testing.io, trace_path, .{}) catch |err| switch (err) {
        // Nothing was traced, so the log was never created.
        error.FileNotFound => return error.TestExpectedTraceLine,
        else => return err,
    };
    defer trace_file.close(std.testing.io);
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 4096);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "sign-in stopped before save err=InvalidTeamSelection kept=false reason=no_refresh_token") != null);
    try std.testing.expect(std.mem.find(u8, trace, "access") == null);
}

test "VT-8(c) cancelled sign-in is reaped before a second flow completes" {
    const alloc = std.testing.allocator;
    var runtime: SignInRuntime = .{};
    defer runtime.deinit(alloc);
    var state = SignInTestState{ .mode = .in_flight };

    try std.testing.expect(try runtime.startPrepared(
        alloc,
        try makeTestPreparedLogin(alloc),
        state.deps(),
    ));
    try std.testing.expect(waitForAtomic(&state.poll_started, 500));
    try std.testing.expect(runtime.cancel(alloc));
    try std.testing.expectEqual(SignInTransition.cancelled, runtime.pollTransition(alloc));
    try std.testing.expect(runtime.attempt == null);

    // The cancelled worker may still read `state.mode`: await it first.
    runtime.awaitRetired(null);
    state.mode = .success;
    state.poll_started.store(false, .seq_cst);
    try std.testing.expect(try runtime.startPrepared(
        alloc,
        try makeTestPreparedLogin(alloc),
        state.deps(),
    ));
    const transition = waitForSignInTransition(&runtime, alloc, 500);
    switch (transition) {
        .succeeded => |completed| {
            var selection = completed;
            defer selection.deinit(alloc);
        },
        else => try std.testing.expect(false),
    }
    try std.testing.expectEqual(@as(usize, 1), state.complete_count.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), state.save_count.load(.seq_cst));
    try std.testing.expect(runtime.attempt == null);
}

test "VT-8(d) sign-in deinit cancels and joins a live worker" {
    const alloc = std.testing.allocator;
    var runtime: SignInRuntime = .{};
    var state = SignInTestState{ .mode = .in_flight };

    try std.testing.expect(try runtime.startPrepared(
        alloc,
        try makeTestPreparedLogin(alloc),
        state.deps(),
    ));
    try std.testing.expect(waitForAtomic(&state.poll_started, 500));
    runtime.deinit(alloc);

    try std.testing.expect(runtime.attempt == null);
    try std.testing.expect(runtime.retired == null);
    try std.testing.expectEqual(SignInState.idle, runtime.state);
    try std.testing.expectEqual(@as(usize, 0), state.complete_count.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), state.save_count.load(.seq_cst));
}

test "VT-8(e) withheld token HTTP poll has bounded timeout cancel restart and deinit" {
    const alloc = std.testing.allocator;

    var timeout_fixture = try WithholdingTokenFixture.init();
    defer timeout_fixture.deinit();
    try timeout_fixture.start();
    const timeout_endpoint = try timeout_fixture.tokenEndpoint(alloc);
    defer alloc.free(timeout_endpoint);
    var timeout_runtime: SignInRuntime = .{};
    defer timeout_runtime.deinit(alloc);
    const timeout_started = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    try std.testing.expect(try timeout_runtime.startPrepared(
        alloc,
        try makeLoopbackPreparedLogin(alloc, timeout_endpoint),
        .{
            .oauth_transport = test_builtin_gateway.oauth_transport_provider,
            .poll = .{ .request_timeout_ms = 40 },
        },
    ));
    const timeout_transition = waitForSignInTransition(&timeout_runtime, alloc, 1000);
    switch (timeout_transition) {
        .failed => |err| try std.testing.expect(err == error.Timeout),
        else => try std.testing.expect(false),
    }
    try std.testing.expect(waitForAtomic(&timeout_fixture.accepted, 500));
    try std.testing.expect(elapsedAwakeMs(timeout_started) < 500);
    timeout_fixture.deinit();
    if (timeout_fixture.failure) |err| return err;

    var cancel_fixture = try WithholdingTokenFixture.init();
    defer cancel_fixture.deinit();
    try cancel_fixture.start();
    const cancel_endpoint = try cancel_fixture.tokenEndpoint(alloc);
    defer alloc.free(cancel_endpoint);
    var cancel_runtime: SignInRuntime = .{};
    defer cancel_runtime.deinit(alloc);
    try std.testing.expect(try cancel_runtime.startPrepared(
        alloc,
        try makeLoopbackPreparedLogin(alloc, cancel_endpoint),
        .{
            .oauth_transport = test_builtin_gateway.oauth_transport_provider,
            .poll = .{ .request_timeout_ms = 1000 },
        },
    ));
    try std.testing.expect(waitForAtomic(&cancel_fixture.accepted, 500));
    const cancel_started = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    try std.testing.expect(cancel_runtime.cancel(alloc));
    try std.testing.expect(elapsedAwakeMs(cancel_started) < 500);
    try std.testing.expectEqual(SignInTransition.cancelled, cancel_runtime.pollTransition(alloc));

    var restart_state = SignInTestState{ .mode = .success };
    try std.testing.expect(try cancel_runtime.startPrepared(
        alloc,
        try makeTestPreparedLogin(alloc),
        restart_state.deps(),
    ));
    const restart_transition = waitForSignInTransition(&cancel_runtime, alloc, 500);
    switch (restart_transition) {
        .succeeded => |completed| {
            var selection = completed;
            defer selection.deinit(alloc);
        },
        else => try std.testing.expect(false),
    }
    cancel_fixture.deinit();
    if (cancel_fixture.failure) |err| return err;

    var deinit_fixture = try WithholdingTokenFixture.init();
    defer deinit_fixture.deinit();
    try deinit_fixture.start();
    const deinit_endpoint = try deinit_fixture.tokenEndpoint(alloc);
    defer alloc.free(deinit_endpoint);
    var deinit_runtime: SignInRuntime = .{};
    try std.testing.expect(try deinit_runtime.startPrepared(
        alloc,
        try makeLoopbackPreparedLogin(alloc, deinit_endpoint),
        .{
            .oauth_transport = test_builtin_gateway.oauth_transport_provider,
            .poll = .{ .request_timeout_ms = 1000 },
        },
    ));
    try std.testing.expect(waitForAtomic(&deinit_fixture.accepted, 500));
    const deinit_started = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    deinit_runtime.deinit(alloc);
    try std.testing.expect(elapsedAwakeMs(deinit_started) < 500);
    try std.testing.expect(deinit_runtime.attempt == null);
    try std.testing.expect(deinit_runtime.retired == null);
    deinit_fixture.deinit();
    if (deinit_fixture.failure) |err| return err;
}

test "a login wait checks the terminal before each slice while the browser prompt is off" {
    const alloc = std.testing.allocator;
    var state = LoginPollTestState.init(alloc, &.{});
    state.hang_up_at = 2;
    defer state.deinit();
    var prompt = BrowserOpenPrompt{ .url = "https://vercel.test/oauth/device", .enabled = false };

    try std.testing.expectError(error.TerminalHungUp, waitBetweenPolls(alloc, &prompt, state.deps(), 1000));
    try std.testing.expectEqual(@as(usize, 2), state.check_calls);
    try std.testing.expectEqual(@as(usize, 1), state.sleep_calls.items.len);
    try std.testing.expectEqual(@as(usize, 0), state.wait_calls.items.len);
}

test "a login wait checks the terminal before each slice after the browser prompt opened" {
    const alloc = std.testing.allocator;
    var state = LoginPollTestState.init(alloc, &.{});
    state.hang_up_at = 2;
    defer state.deinit();
    var prompt = BrowserOpenPrompt{ .url = "https://vercel.test/oauth/device", .enabled = true, .opened = true };

    try std.testing.expectError(error.TerminalHungUp, waitBetweenPolls(alloc, &prompt, state.deps(), 1000));
    try std.testing.expectEqual(@as(usize, 2), state.check_calls);
    try std.testing.expectEqual(@as(usize, 1), state.sleep_calls.items.len);
    try std.testing.expectEqual(@as(usize, 0), state.wait_calls.items.len);
}

test "a login wait checks the terminal before each slice while it waits for Enter" {
    const alloc = std.testing.allocator;
    var state = LoginPollTestState.init(alloc, &.{});
    state.hang_up_at = 2;
    defer state.deinit();
    var prompt = BrowserOpenPrompt{ .url = "https://vercel.test/oauth/device", .enabled = true };

    try std.testing.expectError(error.TerminalHungUp, waitBetweenPolls(alloc, &prompt, state.deps(), 1000));
    try std.testing.expectEqual(@as(usize, 2), state.check_calls);
    try std.testing.expectEqual(@as(usize, 1), state.wait_calls.items.len);
    try std.testing.expectEqual(@as(usize, 0), state.sleep_calls.items.len);
    try std.testing.expectEqual(@as(usize, 0), state.open_count);
}

test "a login poll checks process stdio for a hang-up only when the CLI asks for it" {
    const defaults: LoginPollDeps = .{};
    try std.testing.expect(defaults.terminal_hung_up == &unavailableTerminalHungUp);
}

test "a login poll reads process stdin for Enter only when the CLI asks for it" {
    const defaults: LoginPollDeps = .{};
    try std.testing.expect(defaults.wait_for_enter == &unavailableWaitForEnter);
}

test "an unavailable Enter wait sleeps its timeout before it reports no Enter" {
    const started = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    try std.testing.expect(!(try unavailableWaitForEnter(null, 25)));
    // The sleep runs on the real clock and this reads the awake clock in whole
    // milliseconds, so the check leaves a margin. An instant return gives 0.
    try std.testing.expect(elapsedAwakeMs(started) >= 15);
}

test "failIfTerminalHungUp reports a hang-up only on a checked descriptor that hung up" {
    const test_pty = @import("../shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;

    const pty = try test_pty.TestPty.open();
    defer _ = std.c.close(pty.slave);
    var master_open = true;
    defer if (master_open) {
        _ = std.c.close(pty.master);
    };
    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer _ = std.c.close(pipe[0]);
    defer _ = std.c.close(pipe[1]);
    const null_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .read_write });
    defer null_file.close(io_mod.getIo());

    try failIfTerminalHungUp(pipe[0], pipe[1]);
    try failIfTerminalHungUp(null_file.handle, pipe[1]);
    try failIfTerminalHungUp(null, pty.slave);
    _ = std.c.close(pty.master);
    master_open = false;
    try std.testing.expectError(error.TerminalHungUp, failIfTerminalHungUp(null, pty.slave));
    try std.testing.expectError(error.TerminalHungUp, failIfTerminalHungUp(pipe[0], pty.slave));
    try std.testing.expectError(error.TerminalHungUp, failIfTerminalHungUp(pty.slave, pipe[1]));
    try failIfTerminalHungUp(null_file.handle, pipe[1]);
}

test "login polling starts before waiting for browser input" {
    const alloc = std.testing.allocator;
    var state = LoginPollTestState.init(alloc, &.{.success});
    defer state.deinit();
    var prompt = BrowserOpenPrompt{ .url = "https://vercel.test/oauth/device", .enabled = true };

    var token = try pollForTokenWithDeps(alloc, oauth_transport.unavailable_provider, testMetadata(), "client", testDevice(), &prompt, state.deps());
    defer token.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), state.poll_index);
    try std.testing.expectEqual(@as(usize, 0), state.wait_calls.items.len);
    try std.testing.expectEqual(@as(usize, 0), state.sleep_calls.items.len);
    try std.testing.expectEqual(@as(usize, 0), state.open_count);
}

test "login polling opens browser once when enter arrives while waiting" {
    const alloc = std.testing.allocator;
    var state = LoginPollTestState.init(alloc, &.{ .pending, .pending, .success });
    state.enter_on_wait = 1;
    defer state.deinit();
    var prompt = BrowserOpenPrompt{ .url = "https://vercel.test/oauth/device", .enabled = true };

    var token = try pollForTokenWithDeps(alloc, oauth_transport.unavailable_provider, testMetadata(), "client", testDevice(), &prompt, state.deps());
    defer token.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 3), state.poll_index);
    try std.testing.expectEqual(@as(usize, 1), state.open_count);
    try std.testing.expectEqualStrings("https://vercel.test/oauth/device", state.opened_url.?);
    try std.testing.expectEqual(@as(usize, 1), state.wait_calls.items.len);
    try std.testing.expectEqual(@as(usize, 19), state.sleep_calls.items.len);
    for (state.sleep_calls.items) |sleep_ms| {
        try std.testing.expectEqual(@as(u64, 100), sleep_ms);
    }
}

test "login polling continues when the URL opener is unavailable" {
    const alloc = std.testing.allocator;
    var state = LoginPollTestState.init(alloc, &.{ .pending, .pending, .success });
    state.enter_on_wait = 1;
    state.open_available = false;
    defer state.deinit();
    var prompt = BrowserOpenPrompt{ .url = "https://vercel.test/oauth/device", .enabled = true };

    var token = try pollForTokenWithDeps(alloc, oauth_transport.unavailable_provider, testMetadata(), "client", testDevice(), &prompt, state.deps());
    defer token.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 3), state.poll_index);
    try std.testing.expectEqual(@as(usize, 1), state.open_count);
    try std.testing.expect(prompt.opened);
}

test "login polling continues when the URL opener fails" {
    const alloc = std.testing.allocator;
    var state = LoginPollTestState.init(alloc, &.{ .pending, .pending, .success });
    state.enter_on_wait = 1;
    state.open_error = true;
    defer state.deinit();
    var prompt = BrowserOpenPrompt{ .url = "https://vercel.test/oauth/device", .enabled = true };

    var token = try pollForTokenWithDeps(alloc, oauth_transport.unavailable_provider, testMetadata(), "client", testDevice(), &prompt, state.deps());
    defer token.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 3), state.poll_index);
    try std.testing.expectEqual(@as(usize, 1), state.open_count);
    try std.testing.expect(prompt.opened);
}

test "login polling slow_down increases the next interval" {
    const alloc = std.testing.allocator;
    var state = LoginPollTestState.init(alloc, &.{ .slow_down, .success });
    defer state.deinit();
    var prompt = BrowserOpenPrompt{ .url = "https://vercel.test/oauth/device" };

    var token = try pollForTokenWithDeps(alloc, oauth_transport.unavailable_provider, testMetadata(), "client", testDevice(), &prompt, state.deps());
    defer token.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 2), state.poll_index);
    try std.testing.expectEqual(@as(usize, 60), state.sleep_calls.items.len);
    for (state.sleep_calls.items) |sleep_ms| {
        try std.testing.expectEqual(@as(u64, 100), sleep_ms);
    }
}

test "login polling disabled browser prompt still polls immediately" {
    const alloc = std.testing.allocator;
    var state = LoginPollTestState.init(alloc, &.{ .pending, .success });
    state.enter_on_wait = 1;
    defer state.deinit();
    var prompt = BrowserOpenPrompt{ .url = "https://vercel.test/oauth/device", .enabled = false };

    var token = try pollForTokenWithDeps(alloc, oauth_transport.unavailable_provider, testMetadata(), "client", testDevice(), &prompt, state.deps());
    defer token.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 2), state.poll_index);
    try std.testing.expectEqual(@as(usize, 0), state.wait_calls.items.len);
    try std.testing.expectEqual(@as(usize, 0), state.open_count);
    try std.testing.expectEqual(@as(usize, 10), state.sleep_calls.items.len);
    for (state.sleep_calls.items) |sleep_ms| {
        try std.testing.expectEqual(@as(u64, 100), sleep_ms);
    }
}

test "login polling rejects invalid provider timing values" {
    const alloc = std.testing.allocator;
    var state = LoginPollTestState.init(alloc, &.{});
    defer state.deinit();
    var prompt = BrowserOpenPrompt{ .url = "https://vercel.test/oauth/device" };

    var device = testDevice();
    device.expires_in = -1;
    try std.testing.expectError(
        oauth.OAuthError.InvalidOAuthResponse,
        pollForTokenWithDeps(alloc, oauth_transport.unavailable_provider, testMetadata(), "client", device, &prompt, state.deps()),
    );

    device = testDevice();
    device.interval = @intCast(max_poll_interval_ms / std.time.ms_per_s + 1);
    try std.testing.expectError(
        oauth.OAuthError.InvalidOAuthResponse,
        pollForTokenWithDeps(alloc, oauth_transport.unavailable_provider, testMetadata(), "client", device, &prompt, state.deps()),
    );
    try std.testing.expectEqual(@as(usize, 0), state.poll_index);
}

test "login browser opener respects environment tty and platform gates" {
    try std.testing.expect(!browserOpenEnabled(true, true, host.nativeForOs(.macos)));
    try std.testing.expect(!browserOpenEnabled(false, false, host.nativeForOs(.macos)));
    try std.testing.expect(!browserOpenEnabled(false, true, host.nativeForOs(.linux)));
    try std.testing.expect(browserOpenEnabled(false, true, host.nativeForOs(.macos)));
}

/// Scripted stdin for `waitForEnterFrom`: each call counts, and a test sets what it answers.
const FakeEnterInput = struct {
    var ready: usize = 0;
    var revents: i16 = 0;
    var read_error = false;
    var read_bytes: []const u8 = "";
    var gone = false;
    var reads: usize = 0;
    var sleeps: usize = 0;

    fn reset() void {
        ready = 0;
        revents = 0;
        read_error = false;
        read_bytes = "";
        gone = false;
        reads = 0;
        sleeps = 0;
    }

    fn poll(fds: []std.posix.pollfd, _: i32) std.posix.PollError!usize {
        fds[0].revents = revents;
        return ready;
    }

    fn read(_: std.posix.fd_t, buffer: []u8) std.posix.ReadError!usize {
        reads += 1;
        if (read_error) return error.InputOutput;
        const n = @min(read_bytes.len, buffer.len);
        @memcpy(buffer[0..n], read_bytes[0..n]);
        return n;
    }

    fn isGone(_: std.posix.fd_t, _: anyerror) bool {
        return gone;
    }

    fn inputGone(_: std.posix.fd_t) bool {
        return gone;
    }

    fn sleep(_: u64) void {
        sleeps += 1;
    }

    fn waitForEnter(timeout_ms: u64) error{TerminalHungUp}!bool {
        return waitForEnterFrom(std.posix.STDIN_FILENO, timeout_ms, poll, read, isGone, inputGone, sleep);
    }
};

test "waiting for Enter with a huge timeout does not overflow its slice" {
    FakeEnterInput.reset();
    try std.testing.expectEqual(false, try FakeEnterInput.waitForEnter(std.math.maxInt(u64)));
    try std.testing.expectEqual(@as(usize, 0), FakeEnterInput.reads);
}

test "a gone terminal that reads EIO ends the wait for Enter with TerminalHungUp, without a browser" {
    FakeEnterInput.reset();
    FakeEnterInput.ready = 1;
    FakeEnterInput.revents = std.posix.POLL.IN;
    FakeEnterInput.read_error = true;
    FakeEnterInput.gone = true;
    try std.testing.expectError(error.TerminalHungUp, FakeEnterInput.waitForEnter(100));
    try std.testing.expectEqual(@as(usize, 0), FakeEnterInput.sleeps);
}

test "a live terminal that reads EIO waits out its slice and reports no Enter" {
    FakeEnterInput.reset();
    FakeEnterInput.ready = 1;
    FakeEnterInput.revents = std.posix.POLL.IN;
    FakeEnterInput.read_error = true;
    try std.testing.expectEqual(false, try FakeEnterInput.waitForEnter(100));
    try std.testing.expectEqual(@as(usize, 1), FakeEnterInput.sleeps);
}

test "a hang-up on a gone terminal with no input ends the wait with TerminalHungUp, without reading" {
    FakeEnterInput.reset();
    FakeEnterInput.ready = 1;
    FakeEnterInput.revents = std.posix.POLL.HUP;
    FakeEnterInput.gone = true;
    try std.testing.expectError(error.TerminalHungUp, FakeEnterInput.waitForEnter(100));
    try std.testing.expectEqual(@as(usize, 0), FakeEnterInput.reads);
    try std.testing.expectEqual(@as(usize, 0), FakeEnterInput.sleeps);
}

test "a hang-up on a live terminal with no input waits out its slice instead of spinning" {
    FakeEnterInput.reset();
    FakeEnterInput.ready = 1;
    FakeEnterInput.revents = std.posix.POLL.HUP;
    try std.testing.expectEqual(false, try FakeEnterInput.waitForEnter(100));
    try std.testing.expectEqual(@as(usize, 0), FakeEnterInput.reads);
    try std.testing.expectEqual(@as(usize, 1), FakeEnterInput.sleeps);
}

test "a typed line is Enter" {
    FakeEnterInput.reset();
    FakeEnterInput.ready = 1;
    FakeEnterInput.revents = std.posix.POLL.IN;
    FakeEnterInput.read_bytes = "ok\n";
    try std.testing.expectEqual(true, try FakeEnterInput.waitForEnter(100));
    try std.testing.expectEqual(@as(usize, 0), FakeEnterInput.sleeps);
}

test "a wait that times out reads nothing and sleeps nothing more" {
    FakeEnterInput.reset();
    FakeEnterInput.ready = 0;
    try std.testing.expectEqual(false, try FakeEnterInput.waitForEnter(100));
    try std.testing.expectEqual(@as(usize, 0), FakeEnterInput.reads);
    try std.testing.expectEqual(@as(usize, 0), FakeEnterInput.sleeps);
}

test "end of input on a gone terminal ends the wait with TerminalHungUp" {
    FakeEnterInput.reset();
    FakeEnterInput.ready = 1;
    FakeEnterInput.revents = std.posix.POLL.IN;
    FakeEnterInput.gone = true;
    try std.testing.expectError(error.TerminalHungUp, FakeEnterInput.waitForEnter(100));
}

test "end of input on a live terminal still counts as Enter, as before" {
    FakeEnterInput.reset();
    FakeEnterInput.ready = 1;
    FakeEnterInput.revents = std.posix.POLL.IN;
    try std.testing.expectEqual(true, try FakeEnterInput.waitForEnter(100));
}

fn writeTeamOutputForTest(ctx: ?*anyopaque, text: []const u8) anyerror!void {
    const out: *std.Io.Writer = @ptrCast(@alignCast(ctx.?));
    try out.writeAll(text);
}

fn testTeams() [2]Team {
    return .{
        .{ .id = @constCast("team_a"), .slug = @constCast("alpha"), .name = @constCast("Alpha") },
        .{ .id = @constCast("team_b"), .slug = @constCast("beta"), .name = @constCast("Beta") },
    };
}

test "team picker reads a seekable choices file as one stream, so an invalid line advances to the next" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "choices.txt", .data = "99\n2\n" });
    const choices = try tmp.dir.openFile(std.testing.io, "choices.txt", .{});
    defer choices.close(std.testing.io);

    var out_buf: [4096]u8 = undefined;
    var out = std.Io.Writer.fixed(&out_buf);
    var teams = testTeams();
    const index = try pickTeamFromLines(alloc, &teams, 0, choices, .{ .ctx = &out, .write = writeTeamOutputForTest });
    try std.testing.expectEqual(@as(usize, 1), index);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.buffered(), "Enter a team number"));
}

test "team picker on a file with an invalid line then end of input refuses to pick on non-TTY EOF" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "choices.txt", .data = "99\n" });
    const choices = try tmp.dir.openFile(std.testing.io, "choices.txt", .{});
    defer choices.close(std.testing.io);

    var out_buf: [4096]u8 = undefined;
    var out = std.Io.Writer.fixed(&out_buf);
    var teams = testTeams();
    const res = pickTeamFromLines(alloc, &teams, 0, choices, .{ .ctx = &out, .write = writeTeamOutputForTest });
    if (canUseInteractiveTeamPicker()) {
        try std.testing.expectEqual(@as(usize, 0), try res);
    } else {
        try std.testing.expectError(error.NotATerminal, res);
    }
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.buffered(), "Enter a team number"));
}

test "team picker on a file whose last choice has no newline reads that choice" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "choices.txt", .data = "99\n2" });
    const choices = try tmp.dir.openFile(std.testing.io, "choices.txt", .{});
    defer choices.close(std.testing.io);

    var out_buf: [4096]u8 = undefined;
    var out = std.Io.Writer.fixed(&out_buf);
    var teams = testTeams();
    const index = try pickTeamFromLines(alloc, &teams, 0, choices, .{ .ctx = &out, .write = writeTeamOutputForTest });
    try std.testing.expectEqual(@as(usize, 1), index);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.buffered(), "Enter a team number"));
}

test "team picker reads a pipe as one stream, so a line buffered past the first is not lost" {
    const alloc = std.testing.allocator;
    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    const reader_end: std.Io.File = .{ .handle = pipe[0], .flags = .{ .nonblocking = false } };
    defer reader_end.close(std.testing.io);
    const writer_end: std.Io.File = .{ .handle = pipe[1], .flags = .{ .nonblocking = false } };
    try writer_end.writeStreamingAll(std.testing.io, "99\n2\n");
    writer_end.close(std.testing.io);

    var out_buf: [4096]u8 = undefined;
    var out = std.Io.Writer.fixed(&out_buf);
    var teams = testTeams();
    const index = try pickTeamFromLines(alloc, &teams, 0, reader_end, .{ .ctx = &out, .write = writeTeamOutputForTest });
    try std.testing.expectEqual(@as(usize, 1), index);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.buffered(), "Enter a team number"));
}

test "team picker on a pipe with an invalid line then end of input refuses to pick on non-TTY EOF" {
    const alloc = std.testing.allocator;
    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    const reader_end: std.Io.File = .{ .handle = pipe[0], .flags = .{ .nonblocking = false } };
    defer reader_end.close(std.testing.io);
    const writer_end: std.Io.File = .{ .handle = pipe[1], .flags = .{ .nonblocking = false } };
    try writer_end.writeStreamingAll(std.testing.io, "99\n");
    writer_end.close(std.testing.io);

    var out_buf: [4096]u8 = undefined;
    var out = std.Io.Writer.fixed(&out_buf);
    var teams = testTeams();
    const res = pickTeamFromLines(alloc, &teams, 0, reader_end, .{ .ctx = &out, .write = writeTeamOutputForTest });
    if (canUseInteractiveTeamPicker()) {
        try std.testing.expectEqual(@as(usize, 0), try res);
    } else {
        try std.testing.expectError(error.NotATerminal, res);
    }
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.buffered(), "Enter a team number"));
}

test "team picker on a pipe whose last choice has no newline reads that choice" {
    const alloc = std.testing.allocator;
    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    const reader_end: std.Io.File = .{ .handle = pipe[0], .flags = .{ .nonblocking = false } };
    defer reader_end.close(std.testing.io);
    const writer_end: std.Io.File = .{ .handle = pipe[1], .flags = .{ .nonblocking = false } };
    try writer_end.writeStreamingAll(std.testing.io, "99\n2");
    writer_end.close(std.testing.io);

    var out_buf: [4096]u8 = undefined;
    var out = std.Io.Writer.fixed(&out_buf);
    var teams = testTeams();
    const index = try pickTeamFromLines(alloc, &teams, 0, reader_end, .{ .ctx = &out, .write = writeTeamOutputForTest });
    try std.testing.expectEqual(@as(usize, 1), index);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.buffered(), "Enter a team number"));
}

test "the browser open prompt ends with TerminalHungUp when stdin hung up, and not before" {
    const test_pty = @import("../shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;

    const pty = try test_pty.TestPty.open();
    defer _ = std.c.close(pty.slave);
    const stdin_file = std.Io.File{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
    _ = try BrowserOpenPrompt.initFromStdin("https://vercel.test/oauth/device", stdin_file);
    _ = std.c.close(pty.master);
    try std.testing.expectError(error.TerminalHungUp, BrowserOpenPrompt.initFromStdin("https://vercel.test/oauth/device", stdin_file));
}

/// A team sink that hangs up the terminal when the picker refuses an answer,
/// which is after the read and before the next prompt.
const HangUpOnRefusedTeam = struct {
    out: *std.Io.Writer,
    master: ?std.Io.File,

    fn write(ctx: ?*anyopaque, text: []const u8) anyerror!void {
        const self: *HangUpOnRefusedTeam = @ptrCast(@alignCast(ctx.?));
        try self.out.writeAll(text);
        if (std.mem.find(u8, text, "Enter a team number") == null) return;
        if (self.master) |master| master.close(io_mod.getIo());
        self.master = null;
    }
};

test "team picker on a terminal that hangs up after an invalid answer writes no new prompt" {
    const test_pty = @import("../shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;
    const alloc = std.testing.allocator;

    const pty = try test_pty.TestPty.open();
    const slave: std.Io.File = .{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
    defer slave.close(io_mod.getIo());
    var out_buf: [4096]u8 = undefined;
    var out = std.Io.Writer.fixed(&out_buf);
    var sink: HangUpOnRefusedTeam = .{ .out = &out, .master = .{ .handle = pty.master, .flags = .{ .nonblocking = false } } };
    defer if (sink.master) |master| master.close(io_mod.getIo());
    try sink.master.?.writeStreamingAll(io_mod.getIo(), "9\n");

    var teams = testTeams();
    try std.testing.expectError(error.TerminalHungUp, pickTeamFromLines(alloc, &teams, 0, slave, .{ .ctx = &sink, .write = HangUpOnRefusedTeam.write }));
    try std.testing.expect(sink.master == null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.buffered(), "Enter a team number"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.buffered(), "Team [1]: "));
}

test "login team picker readLineFromFile and readTeamPickerKeyFromFd return TerminalHungUp on a closed TestPty" {
    const test_pty = @import("../shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;

    const pty = try test_pty.TestPty.open();
    var master: ?std.Io.File = .{ .handle = pty.master, .flags = .{ .nonblocking = false } };
    defer if (master) |f| f.close(io_mod.getIo());
    const slave: std.Io.File = .{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
    defer slave.close(io_mod.getIo());
    master.?.close(io_mod.getIo());
    master = null;

    try std.testing.expectError(error.TerminalHungUp, readLineFromFile(std.testing.allocator, slave));
    try std.testing.expectError(error.TerminalHungUp, readTeamPickerKeyFromFd(slave.handle));
}

test "login picker ignores bracketed paste and split paste start markers instead of selecting row 1" {
    const test_pty = @import("../shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;

    const pty = try test_pty.TestPty.open();
    const master: std.Io.File = .{ .handle = pty.master, .flags = .{ .nonblocking = false } };
    defer master.close(io_mod.getIo());
    const slave: std.Io.File = .{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
    defer slave.close(io_mod.getIo());
    var raw = try io_mod.tcgetattr(slave.handle);
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    raw.lflag.ISIG = false;
    try terminal_hangup.tcsetattrOrHangUp(slave.handle, raw);

    // 1. Complete bracketed paste "\x1b[200~1\r\x1b[201~" followed by Down arrow "\x1b[B":
    //    must ignore the pasted '1' and '\r' and return .down.
    try master.writeStreamingAll(io_mod.getIo(), "\x1b[200~1\r\x1b[201~\x1b[B");
    var decoder = TeamPickerKeyDecoder{};
    var got: TeamPickerKey = .ignored;
    for (0..16) |_| {
        got = try readTeamPickerKeyFromFdWithDecoder(slave.handle, &decoder);
        if (got != .ignored) break;
    }
    try std.testing.expectEqual(TeamPickerKey.down, got);
}

test "TeamPickerKeyDecoder handles split paste start markers, stalled CSI replies, traces drops, and preserves keys" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "login-picker-paste.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "auth");

    // 1. Split paste start marker at every split point 1..5 with quiet pauses.
    const marker = "\x1b[200~";
    for (1..marker.len) |split| {
        var decoder = TeamPickerKeyDecoder{};
        for (marker[0..split]) |byte| {
            try std.testing.expectEqual(@as(?TeamPickerKey, null), decoder.feed(byte));
        }
        if (split == 1) {
            // Bare Esc times out safely as .cancel (never selects a row).
            try std.testing.expect(decoder.needsEscapeTimeout());
            try std.testing.expectEqual(@as(?TeamPickerKey, .cancel), decoder.flushEscapeTimeout());
        } else {
            // Partial CSI paste start markers (ESC[, ESC[2, ESC[20, ESC[200) never quiet-expire.
            try std.testing.expect(!decoder.needsEscapeTimeout());
            try std.testing.expectEqual(@as(?TeamPickerKey, null), decoder.flushEscapeTimeout());
            for (marker[split..]) |byte| {
                try std.testing.expectEqual(@as(?TeamPickerKey, null), decoder.feed(byte));
            }
            for ("1\r\x1b[201") |byte| {
                try std.testing.expectEqual(@as(?TeamPickerKey, null), decoder.feed(byte));
            }
            try std.testing.expectEqual(@as(?TeamPickerKey, .ignored), decoder.feed('~'));
            // Following Down arrow works normally.
            try std.testing.expectEqual(@as(?TeamPickerKey, null), decoder.feed(0x1b));
            try std.testing.expectEqual(@as(?TeamPickerKey, null), decoder.feed('['));
            try std.testing.expectEqual(@as(?TeamPickerKey, .down), decoder.feed('B'));
        }
    }

    // 2. Stalled DECRPM / DA1 CSI replies split after "\x1b[?" never select row 1 or 2.
    for ([_][]const u8{ "5522;2$y", "62;22c" }) |tail| {
        var decoder = TeamPickerKeyDecoder{};
        for ("\x1b[?") |byte| try std.testing.expectEqual(@as(?TeamPickerKey, null), decoder.feed(byte));
        try std.testing.expect(!decoder.needsEscapeTimeout());
        for (tail[0 .. tail.len - 1]) |byte| try std.testing.expectEqual(@as(?TeamPickerKey, null), decoder.feed(byte));
        try std.testing.expectEqual(@as(?TeamPickerKey, .ignored), decoder.feed(tail[tail.len - 1]));
    }

    // 3. Ctrl+C cancels cleanly inside pending CSI and inside bracketed paste.
    {
        var decoder = TeamPickerKeyDecoder{};
        for ("\x1b[2") |byte| try std.testing.expectEqual(@as(?TeamPickerKey, null), decoder.feed(byte));
        try std.testing.expectEqual(@as(?TeamPickerKey, .cancel), decoder.feed(0x03));
    }
    {
        var decoder = TeamPickerKeyDecoder{};
        for ("\x1b[200~12") |byte| try std.testing.expectEqual(@as(?TeamPickerKey, null), decoder.feed(byte));
        try std.testing.expectEqual(@as(?TeamPickerKey, .cancel), decoder.feed(0x03));
    }

    // 4. Normal picker keys remain unchanged.
    {
        var decoder = TeamPickerKeyDecoder{};
        try std.testing.expectEqual(@as(?TeamPickerKey, .enter), decoder.feed('\r'));
        try std.testing.expectEqual(@as(?TeamPickerKey, .{ .number = 2 }), decoder.feed('2'));
        try std.testing.expectEqual(@as(?TeamPickerKey, null), decoder.feed(0x1b));
        try std.testing.expectEqual(@as(?TeamPickerKey, null), decoder.feed('O'));
        try std.testing.expectEqual(@as(?TeamPickerKey, .up), decoder.feed('A'));
    }

    debug_trace.shutdown();
    var file = try std.Io.Dir.openFileAbsolute(std.testing.io, trace_path, .{});
    defer file.close(std.testing.io);
    const trace = try io_mod.readFileToEnd(alloc, &file, 64 * 1024);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "login picker dropped pasted bytes=2 reason=bracketed_paste") != null);
    try std.testing.expect(std.mem.find(u8, trace, "login picker discarded pending csi bytes=1 reason=ctrl_c") != null);
    try std.testing.expect(std.mem.find(u8, trace, "login picker dropped pasted bytes=2 reason=ctrl_c") != null);
}

test "the words for a kept login name the team, why AI Gateway will not serve it, and that the earlier login stays" {
    const alloc = std.testing.allocator;
    const Case = struct { state: team_readiness.State, want: []const u8 };
    for ([_]Case{
        .{ .state = .{ .refused = .{ .reason = .no_access, .http_status = 403 } }, .want = "Labs (labs) cannot use AI Gateway: the new login has no access to the team (HTTP 403). fx kept your earlier login." },
        .{ .state = .{ .refused = .{ .reason = .login_not_accepted_here, .http_status = 401 } }, .want = "Labs (labs) cannot use AI Gateway: AI Gateway did not accept the new login for the team (HTTP 401). fx kept your earlier login." },
        .{ .state = .{ .refused = .{ .reason = .no_models, .http_status = 200 } }, .want = "Labs (labs) cannot use AI Gateway: AI Gateway lists no models for the team. fx kept your earlier login." },
        .{ .state = .{ .refused = .{ .reason = .refused, .http_status = 402 } }, .want = "Labs (labs) cannot use AI Gateway: AI Gateway refused the team (HTTP 402). fx kept your earlier login." },
        .{ .state = .{ .needs_team_sign_in = .{ .saml = true } }, .want = "Labs (labs) needs its own SAML sign-in for the new login, so fx kept your earlier login. Choose the team in the /login team list of fx to sign in to it." },
        .{ .state = .{ .needs_team_sign_in = .{ .saml = false } }, .want = "Labs (labs) needs its own sign-in for the new login, so fx kept your earlier login. Choose the team in the /login team list of fx to sign in to it." },
        .{ .state = .{ .busy = .{ .http_status = 503 } }, .want = "fx could not check Labs (labs) for the new login: AI Gateway answered HTTP 503 on every try, so fx kept your earlier login. Try fx login again later." },
        .{ .state = .{ .busy = .{ .http_status = 0 } }, .want = "fx could not check Labs (labs) for the new login: AI Gateway did not answer, or fx could not read its answer, so fx kept your earlier login. Try fx login again later." },
        .{ .state = .unchecked, .want = "fx could not check Labs (labs) for the new login: AI Gateway did not answer, or fx could not read its answer, so fx kept your earlier login. Try fx login again later." },
    }) |case| {
        var team: Team = .{ .id = @constCast("team_labs"), .slug = @constCast("labs"), .name = @constCast("Labs") };
        team.state = case.state;
        const text = try newLoginKeptText(alloc, team);
        defer alloc.free(text);
        try std.testing.expectEqualStrings(case.want, text);
    }
    const none = try newLoginKeptText(alloc, null);
    defer alloc.free(none);
    try std.testing.expectEqualStrings("Vercel lists no team for the new login, so fx kept your earlier login.", none);

    var unsafe: Team = .{ .id = @constCast("team_h"), .slug = @constCast("labs\u{009b}"), .name = @constCast("Labs\x1b]0;t\x07\u{202e}") };
    unsafe.state = .{ .refused = .{ .reason = .no_access, .http_status = 403 } };
    const drawn = try newLoginKeptText(alloc, unsafe);
    defer alloc.free(drawn);
    try expectNoRawEscapes(drawn);
}

test "a sign-in counts a saved fx login, also one it cannot read, and starts on its team" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(home);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("FX_DISABLE_KEYCHAIN", "1");
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    var teams = testTeams();

    const none = savedLogin(alloc, &teams);
    try std.testing.expect(!none.present);
    try std.testing.expect(none.team == null);

    var saved = try oauth_session.parse(alloc, "{\"version\":1,\"issuer\":\"https://vercel.com\",\"client_id\":\"client\"," ++
        "\"access_token\":\"access\",\"refresh_token\":\"refresh\",\"expires_at_ms\":4102444800000," ++
        "\"scope\":\"openid offline_access\",\"token_type\":\"Bearer\",\"team_id\":\"team_b\"}");
    defer saved.deinit(alloc);
    try oauth_session.saveNewSession(alloc, saved);
    const found = savedLogin(alloc, &teams);
    try std.testing.expect(found.present);
    try std.testing.expectEqual(@as(?*const Team, &teams[1]), found.team);
    // With no teams, a saved login still counts.
    try std.testing.expect(savedLogin(alloc, &.{}).present);

    // A login in the store whose credential fx cannot read still counts,
    // and starts on no team.
    const entry_bytes = try tmp.dir.readFileAlloc(std.testing.io, ".fx/logins/team_b.json", alloc, .limited(4096));
    defer alloc.free(entry_bytes);
    const entry = try std.json.parseFromSlice(std.json.Value, alloc, entry_bytes, .{});
    defer entry.deinit();
    const credential_path = try alloc.print(".fx/credentials/{s}.json", .{entry.value.object.get("credential").?.string});
    defer alloc.free(credential_path);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = credential_path, .data = "not json", .flags = .{ .permissions = .fromMode(0o600) } });
    const unreadable = savedLogin(alloc, &teams);
    try std.testing.expect(unreadable.present);
    try std.testing.expect(unreadable.team == null);

    // So does a profile whose only login is an old one-login record fx
    // cannot read, which stays in place.
    var old_tmp = std.testing.tmpDir(.{});
    defer old_tmp.cleanup();
    const old_home = try io_mod.dirRealpathAlloc(alloc, old_tmp.dir, "");
    defer alloc.free(old_home);
    try env.put("HOME", old_home);
    try old_tmp.dir.createDirPath(std.testing.io, ".fx");
    var old_fx = try old_tmp.dir.openDir(std.testing.io, ".fx", .{ .iterate = true });
    defer old_fx.close(std.testing.io);
    try old_fx.setPermissions(std.testing.io, .fromMode(0o700));
    try old_fx.writeFile(std.testing.io, .{ .sub_path = "auth.json", .data = "not json", .flags = .{ .permissions = .fromMode(0o600) } });
    const unreadable_old = savedLogin(alloc, &teams);
    try std.testing.expect(unreadable_old.present);
    try std.testing.expect(unreadable_old.team == null);
    // The same profile with a record fx can read starts on its team.
    try old_fx.writeFile(std.testing.io, .{ .sub_path = "auth.json", .data = "{\"version\":1,\"issuer\":\"https://vercel.com\",\"client_id\":\"client\"," ++
        "\"access_token\":\"access\",\"refresh_token\":\"refresh\",\"expires_at_ms\":4102444800000," ++
        "\"scope\":\"openid offline_access\",\"token_type\":\"Bearer\",\"team_id\":\"team_b\"}", .flags = .{ .permissions = .fromMode(0o600) } });
    try std.testing.expectEqual(@as(?*const Team, &teams[1]), savedLogin(alloc, &teams).team);
}

test "a pasted code loses its bracketed paste markers, and other bytes stay" {
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("4/abc", withoutPasteMarkers(&buffer, "\x1b[200~4/abc\x1b[201~"));
    try std.testing.expectEqualStrings("http://127.0.0.1:1/cb?code=x", withoutPasteMarkers(&buffer, "\x1b[200~http://127.0.0.1:1/cb?code=x"));
    try std.testing.expectEqualStrings("plain\x1b[2Jcode", withoutPasteMarkers(&buffer, "plain\x1b[2Jcode"));
    const long: [65]u8 = @splat('a');
    try std.testing.expectEqual(@as(usize, 65), withoutPasteMarkers(&buffer, &long).len);
}

fn checkEmptyScopeDefaultsToDefaultScope(alloc: Allocator) !void {
    var token = oauth.TokenSet{
        .access_token = &.{},
        .expires_in = 3600,
        .scope = &.{},
        .token_type = &.{},
    };
    defer token.deinit(alloc);
    token.access_token = try alloc.dupe(u8, "access-1");
    token.refresh_token = try alloc.dupe(u8, "refresh-1");
    token.token_type = try alloc.dupe(u8, "Bearer");
    token.account_id = try alloc.dupe(u8, "acct_test_1");

    var session = try take_login_session(alloc, "https://vercel.com", "client", &token, null, 1_000);
    defer session.deinit(alloc);
    try std.testing.expectEqualStrings(oauth.default_scope, session.scope);
    try std.testing.expectEqualStrings("acct_test_1", session.account_id.?);
    try std.testing.expectEqual(@as(usize, 0), token.scope.len);
}

test "take_login_session defaults empty scope to oauth.default_scope and cleans up on OOM" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, checkEmptyScopeDefaultsToDefaultScope, .{});
}

test "formatDevicePrompt escapes terminal control sequences in verification URLs and user codes" {
    const alloc = std.testing.allocator;
    const base_device: oauth.DeviceAuthorization = .{
        .device_code = @constCast("dev"),
        .user_code = @constCast("AB\x1b[31mCD"),
        .verification_uri = @constCast("https://vercel.test/verify\x1b[2J"),
        .verification_uri_complete = null,
        .expires_in = 60,
        .interval = 1,
    };
    const plain = try formatDevicePrompt(alloc, base_device);
    defer alloc.free(plain);
    try std.testing.expect(std.mem.findScalar(u8, plain, '\x1b') == null);
    try std.testing.expect(std.mem.find(u8, plain, "https://vercel.test/verify") != null);

    var with_complete = base_device;
    with_complete.verification_uri_complete = @constCast("https://vercel.test/verify?c=\x1b]0;pwn\x07");
    const complete = try formatDevicePrompt(alloc, with_complete);
    defer alloc.free(complete);
    try std.testing.expect(std.mem.findScalar(u8, complete, '\x1b') == null);
    try std.testing.expect(std.mem.findScalar(u8, complete, '\x07') == null);
}

test "CLI logout releases its pending revocation lease on retryable failure" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(home);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("FX_DISABLE_KEYCHAIN", "1");
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    const saved: oauth_session.Session = .{
        .issuer = @constCast("https://vercel.com"),
        .client_id = @constCast("client"),
        .access_token = @constCast("access-1"),
        .refresh_token = @constCast("refresh-1"),
        .expires_at_ms = 4102444800000,
        .scope = @constCast(oauth.default_scope),
        .token_type = @constCast("Bearer"),
        .team_id = @constCast("team_a"),
        .account_id = @constCast("acct_test_1"),
    };
    try oauth_session.saveNewSession(alloc, saved);

    const Issuer = struct {
        fail: bool = true,
        revocations: usize = 0,
        fn execute(raw: ?*anyopaque, a: Allocator, request: oauth_transport.Request) !oauth_transport.Response {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (self.fail) return error.ConnectionRefused;
            if (std.mem.find(u8, request.url, "/.well-known/") != null) return .{
                .disposition = .accepted,
                .status = 200,
                .body = try a.dupe(u8, "{\"issuer\":\"https://vercel.com\",\"device_authorization_endpoint\":\"https://vercel.com/device\",\"token_endpoint\":\"https://vercel.com/token\",\"revocation_endpoint\":\"https://vercel.com/revoke\"}"),
            };
            self.revocations += 1;
            return .{ .disposition = .accepted, .status = 200, .body = try a.dupe(u8, "{}") };
        }
    };
    var issuer: Issuer = .{};
    const provider: oauth_transport.Provider = .{ .context = &issuer, .execute_fn = Issuer.execute };
    const result = try logout(alloc, provider, null);
    try std.testing.expect(result.remote_revocation_failed);
    try std.testing.expect(result.retry_kept);
    try pending_revocation.expectKept(pending_revocation.Place.of(.fx_login), &.{"refresh-1"});

    // Because the lease was released immediately, an immediate retry in the
    // same process revokes both tokens without waiting out the lease window.
    issuer.fail = false;
    const retried = retryKeptSignOuts(alloc, provider, null);
    try std.testing.expectEqual(@as(usize, 1), retried.revoked);
    try std.testing.expectEqual(@as(usize, 2), issuer.revocations);
    try pending_revocation.expectKept(pending_revocation.Place.of(.fx_login), &.{});
}

test "device polling retries transient 429 and 5xx with bounded backoff and respects deadline and cancel" {
    const alloc = std.testing.allocator;
    const Step = struct { status: u16, body: []const u8 };
    const Clock = struct {
        now_ms: i64 = 0,
        slept_ms: u64 = 0,
        fn now(raw: ?*anyopaque) i64 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            return self.now_ms;
        }
        fn sleep(raw: ?*anyopaque, ms: u64) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.now_ms += @intCast(ms);
            self.slept_ms += ms;
        }
    };
    const Transport = struct {
        steps: []const Step,
        index: usize = 0,
        cancel_on_call: ?usize = null,
        cancel_flag: ?*std.atomic.Value(bool) = null,
        fn execute(raw: ?*anyopaque, a: Allocator, _: oauth_transport.Request) !oauth_transport.Response {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const step = self.steps[@min(self.index, self.steps.len - 1)];
            self.index += 1;
            if (self.cancel_on_call) |target| if (self.index == target) {
                self.cancel_flag.?.store(true, .seq_cst);
            };
            return .{
                .disposition = if (step.status == 200) .accepted else .rejected,
                .status = step.status,
                .body = try a.dupe(u8, step.body),
            };
        }
    };

    var claims_buf: [64]u8 = undefined;
    const encoded_claims = std.base64.url_safe_no_pad.Encoder.encode(&claims_buf, "{\"sub\":\"acct_test_1\"}");
    const ok_body = try alloc.print(
        "{{\"access_token\":\"a\",\"refresh_token\":\"r\",\"expires_in\":3600,\"token_type\":\"Bearer\",\"scope\":\"openid offline_access\",\"id_token\":\"eyJhbGciOiJSUzI1NiJ9.{s}.sig\"}}",
        .{encoded_claims},
    );
    defer alloc.free(ok_body);

    // 429 -> 502 -> 400 pending (resets backoff) -> 503 -> 200 succeeds.
    {
        const steps = [_]Step{
            .{ .status = 429, .body = "rate limited" },
            .{ .status = 502, .body = "bad gateway" },
            .{ .status = 400, .body = "{\"error\":\"authorization_pending\"}" },
            .{ .status = 503, .body = "unavailable" },
            .{ .status = 200, .body = ok_body },
        };
        var transport: Transport = .{ .steps = &steps };
        var clock: Clock = .{};
        var prompt = BrowserOpenPrompt{ .url = "https://vercel.test/oauth/device" };
        var token = try pollForTokenWithDeps(alloc, .{ .context = &transport, .execute_fn = Transport.execute }, testMetadata(), "client", testDevice(), &prompt, .{
            .ctx = &clock,
            .now_ms = Clock.now,
            .sleep_ms = Clock.sleep,
        });
        defer token.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 5), transport.index);
        try std.testing.expectEqualStrings("acct_test_1", token.account_id.?);
        // Backoffs: 1s (429) + 2s (502) + 1s (pending) + 1s (reset after pending, 503) = 5s.
        try std.testing.expectEqual(@as(u64, 5_000), clock.slept_ms);
    }

    // Repeated 503 stops cleanly at the device-code deadline with LoginTimedOut.
    {
        const steps = [_]Step{.{ .status = 503, .body = "down" }};
        var transport: Transport = .{ .steps = &steps };
        var clock: Clock = .{};
        var device = testDevice();
        device.expires_in = 3;
        var prompt = BrowserOpenPrompt{ .url = "https://vercel.test/oauth/device" };
        try std.testing.expectError(LoginError.LoginTimedOut, pollForTokenWithDeps(alloc, .{ .context = &transport, .execute_fn = Transport.execute }, testMetadata(), "client", device, &prompt, .{
            .ctx = &clock,
            .now_ms = Clock.now,
            .sleep_ms = Clock.sleep,
        }));
        try std.testing.expectEqual(@as(u64, 3_000), clock.slept_ms);
    }

    // Cancel during a transient failure stops immediately without sleeping.
    {
        const steps = [_]Step{.{ .status = 503, .body = "down" }};
        var cancel_flag = std.atomic.Value(bool).init(false);
        var transport: Transport = .{ .steps = &steps, .cancel_on_call = 1, .cancel_flag = &cancel_flag };
        var clock: Clock = .{};
        var prompt = BrowserOpenPrompt{ .url = "https://vercel.test/oauth/device" };
        try std.testing.expectError(error.Cancelled, pollForTokenWithDeps(alloc, .{ .context = &transport, .execute_fn = Transport.execute }, testMetadata(), "client", testDevice(), &prompt, .{
            .ctx = &clock,
            .now_ms = Clock.now,
            .sleep_ms = Clock.sleep,
            .cancel_flag = &cancel_flag,
        }));
        try std.testing.expectEqual(@as(u64, 0), clock.slept_ms);
    }

    // HTTP 401 is not retried.
    {
        const steps = [_]Step{.{ .status = 401, .body = "{\"error\":\"authorization_pending\"}" }};
        var transport: Transport = .{ .steps = &steps };
        var clock: Clock = .{};
        var prompt = BrowserOpenPrompt{ .url = "https://vercel.test/oauth/device" };
        try std.testing.expectError(oauth.OAuthError.OAuthRequestFailed, pollForTokenWithDeps(alloc, .{ .context = &transport, .execute_fn = Transport.execute }, testMetadata(), "client", testDevice(), &prompt, .{
            .ctx = &clock,
            .now_ms = Clock.now,
            .sleep_ms = Clock.sleep,
        }));
        try std.testing.expectEqual(@as(usize, 1), transport.index);
    }
}

test "TeamSelection.validationCredential propagates account_id and refresh_after_ms" {
    const alloc = std.testing.allocator;
    const expires_at_ms: i64 = 1_700_000_000_000;
    var token = try testTokenSet(alloc);
    defer token.deinit(alloc);
    token.account_id = try alloc.dupe(u8, "acct_test_1");
    token.expires_in = 3600;
    var selection: TeamSelection = .{
        .session = try take_login_session(alloc, "https://vercel.com", "client", &token, null, expires_at_ms - 3_600_000),
    };
    defer selection.deinit(alloc);
    try selection.teams.append(alloc, try dupeTeam(alloc, "team_1", "team-one", "Team One", .{}));

    var candidate = try selection.validationCredential(alloc, 0);
    defer candidate.deinit(alloc);
    try std.testing.expectEqualStrings("acct_test_1", candidate.account_id.?);
    try std.testing.expectEqual(oauth_session.refresh_deadline_ms(expires_at_ms), candidate.refresh_after_ms.?);
    try std.testing.expectEqualStrings("team_1", candidate.team_id.?);
    try std.testing.expectEqualStrings("team-one", candidate.team_slug.?);
}

test "formatSsoAccountMismatch names both accounts and escapes control characters" {
    const alloc = std.testing.allocator;
    const plain = try formatSsoAccountMismatch(alloc, "acct_test_1", "acct_test_2");
    defer alloc.free(plain);
    try std.testing.expectEqualStrings(
        "SSO sign-in returned account \"acct_test_2\", which does not match your current account \"acct_test_1\".",
        plain,
    );

    const escaped = try formatSsoAccountMismatch(alloc, "acct_\x1b[31m1\x07", "acct_\x1b]0;bad\x072");
    defer alloc.free(escaped);
    try expectNoRawEscapes(escaped);
    try std.testing.expect(std.mem.find(u8, escaped, "acct_") != null);
}

test "SSO step-up mismatch holds token uncommitted and revokes on decline" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(home);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("FX_DISABLE_KEYCHAIN", "1");
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    const PollMismatch = struct {
        fn poll(
            _: ?*anyopaque,
            poll_alloc: Allocator,
            _: oauth_transport.Provider,
            _: oauth.Metadata,
            _: []const u8,
            _: []const u8,
            _: *std.atomic.Value(bool),
            _: std.Io.Clock.Timestamp,
        ) !oauth.PollResult {
            var granted = try testTokenSet(poll_alloc);
            errdefer granted.deinit(poll_alloc);
            granted.account_id = try poll_alloc.dupe(u8, "acct_test_2");
            return .{ .success = granted };
        }
    };

    var transport: TeamSignInTransport = .{
        .teams_body = "{\"teams\":[{\"id\":\"team_saml\",\"slug\":\"saml\",\"name\":\"SAML\",\"limited\":false}]}",
    };
    var binding: oauth_session.RouteBinding = .init();
    var runtime: SignInRuntime = .{ .route_binding = &binding };
    defer runtime.deinit(alloc);

    const answers: TeamAnswers = .{ .answers = &.{.{ .team_id = "team_saml", .answer = .{ .models = 5 } }} };
    var unused_cancel = std.atomic.Value(bool).init(false);
    const context = try testTeamSignInContext(alloc, "team_saml", &answers, &unused_cancel);
    context.expected_account_id = alloc.dupe(u8, "acct_test_1") catch |err| {
        TeamSignInContext.deinit(context, alloc);
        return err;
    };
    context.route_binding = &binding;

    try std.testing.expect(try runtime.startPreparedCooperative(alloc, try makeTestPreparedLogin(alloc), .{
        .ctx = context,
        .deinit_ctx = TeamSignInContext.deinit,
        .oauth_transport = transport.provider(),
        .poll = .{ .poll_device_token = PollMismatch.poll },
        .complete = completeTeamSignIn,
        .save = saveTeamSignIn,
        .cancel_slot = &context.cancel_flag,
        .take_mismatch = TeamSignInContext.takeMismatch,
    }));
    runtime.pulseCooperative(alloc);

    switch (runtime.pollTransition(alloc)) {
        .failed => |err| try std.testing.expectEqual(@as(anyerror, error.FxLoginAccountChanged), err),
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expect(runtime.snapshot().awaiting_account_mismatch_confirmation);
    const pending = runtime.pendingAccountMismatch() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("acct_test_1", pending.expected_account_id);
    try std.testing.expectEqualStrings("acct_test_2", pending.actual_account_id.?);
    // Nothing was written to disk before confirmation.
    try std.testing.expect((try oauth_session.loadWith(alloc, &binding)) == null);
    try std.testing.expectEqual(@as(usize, 0), transport.revocations);

    try runtime.declineSsoAccountMismatch(alloc, transport.provider());
    try std.testing.expect(runtime.pendingAccountMismatch() == null);
    try std.testing.expectEqual(@as(usize, 2), transport.revocations);
    try std.testing.expect((try oauth_session.loadWith(alloc, &binding)) == null);
}

test "SSO step-up save writes an isolated grant and preserves sibling team credential" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(home);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("FX_DISABLE_KEYCHAIN", "1");
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    var binding_1: oauth_session.RouteBinding = .init();
    var binding_2: oauth_session.RouteBinding = .init();
    const sibling: oauth_session.Session = .{
        .issuer = @constCast("https://vercel.com"),
        .client_id = @constCast("client"),
        .access_token = @constCast("sibling-access"),
        .refresh_token = @constCast("sibling-refresh"),
        .expires_at_ms = 4_102_444_800_000,
        .scope = @constCast(oauth.default_scope),
        .token_type = @constCast("Bearer"),
        .team_id = @constCast("team_1"),
        .team_slug = @constCast("team-one"),
        .account_id = @constCast("acct_test_1"),
    };
    try oauth_session.saveNewSessionWith(alloc, sibling, &binding_1);

    const sso_session: oauth_session.Session = .{
        .issuer = @constCast("https://vercel.com"),
        .client_id = @constCast("client"),
        .access_token = @constCast("sso-access"),
        .refresh_token = @constCast("sso-refresh"),
        .expires_at_ms = 4_102_444_800_000,
        .scope = @constCast(oauth.default_scope),
        .token_type = @constCast("Bearer"),
        .team_id = @constCast("team_2"),
        .team_slug = @constCast("team-two"),
        .account_id = @constCast("acct_test_1"),
    };
    const answers: TeamAnswers = .{ .answers = &.{} };
    var cancel_flag = std.atomic.Value(bool).init(false);
    const context = try testTeamSignInContext(alloc, "team_2", &answers, &cancel_flag);
    defer TeamSignInContext.deinit(context, alloc);
    context.route_binding = &binding_2;

    try saveTeamSignIn(context, alloc, .{ .vercel = .{ .session = sso_session } }, save_gate.open);
    const grant_id = context.grant_id orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.startsWith(u8, grant_id.slice(), "g"));

    var loaded_sibling = (try oauth_session.loadWith(alloc, &binding_1)) orelse return error.TestUnexpectedResult;
    defer loaded_sibling.deinit(alloc);
    try std.testing.expectEqualStrings("sibling-access", loaded_sibling.access_token);

    var loaded_sso = (try oauth_session.loadWith(alloc, &binding_2)) orelse return error.TestUnexpectedResult;
    defer loaded_sso.deinit(alloc);
    try std.testing.expectEqualStrings("sso-access", loaded_sso.access_token);
}

test "fetchTeamsWithMeta paginates 2000 teams and caps at 50 pages with truncated flag" {
    const alloc = std.testing.allocator;
    const PagedTransport = struct {
        total_pages: usize,
        per_page: usize,
        seen_pages: usize = 0,
        saw_limit_100: bool = true,
        never_end: bool = false,

        fn provider(self: *@This()) oauth_transport.Provider {
            return .{ .context = self, .execute_fn = execute };
        }

        fn execute(raw: ?*anyopaque, a: Allocator, request: oauth_transport.Request) !oauth_transport.Response {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (std.mem.find(u8, request.url, "limit=100") == null) self.saw_limit_100 = false;
            const page = self.seen_pages;
            self.seen_pages += 1;
            var out: std.Io.Writer.Allocating = .init(a);
            errdefer out.deinit();
            try out.writer.writeAll("{\"teams\":[");
            for (0..self.per_page) |i| {
                const idx = page * self.per_page + i;
                if (i > 0) try out.writer.writeByte(',');
                try out.writer.print("{{\"id\":\"team_{d}\",\"slug\":\"slug-{d}\",\"name\":\"Team {d}\"}}", .{ idx, idx, idx });
            }
            if (self.never_end or page + 1 < self.total_pages) {
                // Exact 64-bit integer above 2^53.
                const cursor: u64 = 9_007_199_254_740_993 + @as(u64, @intCast(page));
                try out.writer.print("],\"pagination\":{{\"next\":{d}}}}}", .{cursor});
            } else {
                try out.writer.writeAll("],\"pagination\":{\"next\":null}}");
            }
            return .{ .disposition = .accepted, .status = 200, .body = try out.toOwnedSlice() };
        }
    };

    var twenty: PagedTransport = .{ .total_pages = 20, .per_page = 100 };
    var fetched_20 = try fetchTeamsWithMeta(alloc, twenty.provider(), "tok", "https://vercel.test");
    defer freeTeams(alloc, &fetched_20.teams);
    try std.testing.expect(twenty.saw_limit_100);
    try std.testing.expectEqual(@as(usize, 20), twenty.seen_pages);
    try std.testing.expectEqual(@as(usize, 2000), fetched_20.teams.items.len);
    try std.testing.expect(!fetched_20.truncated);
    try std.testing.expectEqual(TruncationReason.none, fetched_20.truncation);

    var endless: PagedTransport = .{ .total_pages = 100, .per_page = 1, .never_end = true };
    var fetched_cap = try fetchTeamsWithMeta(alloc, endless.provider(), "tok", "https://vercel.test");
    defer freeTeams(alloc, &fetched_cap.teams);
    try std.testing.expectEqual(max_team_pages, endless.seen_pages);
    try std.testing.expectEqual(max_team_pages, fetched_cap.teams.items.len);
    try std.testing.expect(fetched_cap.truncated);
    try std.testing.expectEqual(TruncationReason.limit_reached, fetched_cap.truncation);
}

test "fetchTeamsWithMeta handles string cursor, 64-bit int cursor, loop detection, dedup, and page-2 failure" {
    const alloc = std.testing.allocator;
    const Mode = enum { cursors_and_dedup, loop, page2_fail };
    const Scripted = struct {
        mode: Mode,
        step: usize = 0,
        second_url: ?[]u8 = null,

        fn provider(self: *@This()) oauth_transport.Provider {
            return .{ .context = self, .execute_fn = execute };
        }

        fn execute(raw: ?*anyopaque, a: Allocator, request: oauth_transport.Request) !oauth_transport.Response {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const s = self.step;
            self.step += 1;
            if (s == 1 and self.second_url == null) self.second_url = try std.testing.allocator.dupe(u8, request.url);
            const body: []const u8 = switch (self.mode) {
                .cursors_and_dedup => switch (s) {
                    0 => "{\"teams\":[{\"id\":\"team_1\",\"slug\":\"first\",\"name\":\"First\"},{\"id\":\"team_1\",\"slug\":\"dup-in-page\",\"name\":\"Dup\"}],\"pagination\":{\"next\":\"cur+1/a\"}}",
                    1 => "{\"teams\":[{\"id\":\"team_1\",\"slug\":\"dup-cross\",\"name\":\"Dup2\"},{\"id\":\"team_2\",\"slug\":\"second\",\"name\":\"Second\"}],\"pagination\":{\"next\":9007199254740993}}",
                    else => "{\"teams\":[{\"id\":\"team_3\",\"slug\":\"third\",\"name\":\"Third\"}],\"pagination\":{\"next\":null}}",
                },
                .loop => switch (s) {
                    0 => "{\"teams\":[{\"id\":\"team_1\",\"slug\":\"one\"}],\"pagination\":{\"next\":\"c1\"}}",
                    1 => "{\"teams\":[{\"id\":\"team_2\",\"slug\":\"two\"}],\"pagination\":{\"next\":\"c2\"}}",
                    else => "{\"teams\":[{\"id\":\"team_3\",\"slug\":\"three\"}],\"pagination\":{\"next\":\"c1\"}}",
                },
                .page2_fail => switch (s) {
                    0 => "{\"teams\":[{\"id\":\"team_1\",\"slug\":\"one\"}],\"pagination\":{\"next\":\"c1\"}}",
                    else => return .{ .disposition = .rejected, .status = 502, .body = try a.dupe(u8, "bad gateway") },
                },
            };
            return .{ .disposition = .accepted, .status = 200, .body = try a.dupe(u8, body) };
        }
    };

    var s_dedup: Scripted = .{ .mode = .cursors_and_dedup };
    defer if (s_dedup.second_url) |u| alloc.free(u);
    var res_dedup = try fetchTeamsWithMeta(alloc, s_dedup.provider(), "tok", "https://vercel.test");
    defer freeTeams(alloc, &res_dedup.teams);
    try std.testing.expect(!res_dedup.truncated);
    try std.testing.expectEqual(TruncationReason.none, res_dedup.truncation);
    try std.testing.expectEqual(@as(usize, 3), res_dedup.teams.items.len);
    try std.testing.expectEqualStrings("first", res_dedup.teams.items[0].slug);
    try std.testing.expectEqualStrings("second", res_dedup.teams.items[1].slug);
    try std.testing.expectEqualStrings("third", res_dedup.teams.items[2].slug);
    try std.testing.expect(std.mem.endsWith(u8, s_dedup.second_url.?, "limit=100&until=cur%2B1%2Fa"));

    var s_loop: Scripted = .{ .mode = .loop };
    defer if (s_loop.second_url) |u| alloc.free(u);
    var res_loop = try fetchTeamsWithMeta(alloc, s_loop.provider(), "tok", "https://vercel.test");
    defer freeTeams(alloc, &res_loop.teams);
    try std.testing.expect(res_loop.truncated);
    try std.testing.expectEqual(TruncationReason.incomplete, res_loop.truncation);
    try std.testing.expectEqual(@as(usize, 3), s_loop.step);
    try std.testing.expectEqual(@as(usize, 3), res_loop.teams.items.len);

    var s_fail: Scripted = .{ .mode = .page2_fail };
    defer if (s_fail.second_url) |u| alloc.free(u);
    var res_fail = try fetchTeamsWithMeta(alloc, s_fail.provider(), "tok", "https://vercel.test");
    defer freeTeams(alloc, &res_fail.teams);
    try std.testing.expect(res_fail.truncated);
    try std.testing.expectEqual(TruncationReason.incomplete, res_fail.truncation);
    try std.testing.expectEqual(@as(usize, 1), res_fail.teams.items.len);
    try std.testing.expectEqualStrings("team_1", res_fail.teams.items[0].id);
}

test "waitForEnterFrom returns false immediately on partial bytes followed by EOF" {
    const PartialEof = struct {
        var step: usize = 0;
        var sleeps: usize = 0;
        fn poll(fds: []std.posix.pollfd, _: i32) std.posix.PollError!usize {
            fds[0].revents = std.posix.POLL.IN;
            return 1;
        }
        fn read(_: std.posix.fd_t, buffer: []u8) std.posix.ReadError!usize {
            step += 1;
            if (step == 1) {
                buffer[0] = 'a';
                return 1;
            }
            return 0;
        }
        fn gone(_: std.posix.fd_t, _: anyerror) bool {
            return false;
        }
        fn inputGone(_: std.posix.fd_t) bool {
            return false;
        }
        fn sleep(_: u64) void {
            sleeps += 1;
        }
    };
    PartialEof.step = 0;
    PartialEof.sleeps = 0;
    try std.testing.expectEqual(false, try waitForEnterFrom(
        std.posix.STDIN_FILENO,
        100,
        PartialEof.poll,
        PartialEof.read,
        PartialEof.gone,
        PartialEof.inputGone,
        PartialEof.sleep,
    ));
    try std.testing.expectEqual(@as(usize, 2), PartialEof.step);
    try std.testing.expectEqual(@as(usize, 0), PartialEof.sleeps);
}

test "autoSelectSingleTeam skips limited, needs_team_sign_in, and refused teams" {
    const ok: Team = .{ .id = @constCast("t1"), .slug = @constCast("ok"), .name = @constCast("Ok") };
    const limited: Team = .{ .id = @constCast("t2"), .slug = @constCast("lim"), .name = @constCast("Lim"), .listed = .{ .limited = true } };
    const sso: Team = .{ .id = @constCast("t3"), .slug = @constCast("sso"), .name = @constCast("Sso"), .state = .{ .needs_team_sign_in = .{ .saml = true } } };
    const refused: Team = .{ .id = @constCast("t4"), .slug = @constCast("ref"), .name = @constCast("Ref"), .state = .{ .refused = .{ .reason = .no_access, .http_status = 403 } } };
    try std.testing.expectEqual(@as(?usize, 0), autoSelectSingleTeam(&.{ok}));
    try std.testing.expectEqual(@as(?usize, null), autoSelectSingleTeam(&.{limited}));
    try std.testing.expectEqual(@as(?usize, null), autoSelectSingleTeam(&.{sso}));
    try std.testing.expectEqual(@as(?usize, null), autoSelectSingleTeam(&.{refused}));
    try std.testing.expectEqual(@as(?usize, null), autoSelectSingleTeam(&.{ ok, ok }));
}

test "withTeamQuery does not duplicate an existing team_id query parameter" {
    const alloc = std.testing.allocator;
    const already = try withTeamQuery(alloc, "https://vercel.com/oauth/device?user_code=U&team_id=team_1#frag", "team_2");
    defer alloc.free(already);
    try std.testing.expectEqualStrings("https://vercel.com/oauth/device?user_code=U&team_id=team_1#frag", already);

    const similar = try withTeamQuery(alloc, "https://vercel.com/oauth/device?other_team_id=team_1", "team_2");
    defer alloc.free(similar);
    try std.testing.expectEqualStrings("https://vercel.com/oauth/device?other_team_id=team_1&team_id=team_2", similar);

    const in_fragment = try withTeamQuery(alloc, "https://vercel.com/oauth/device#team_id=team_1", "team_2");
    defer alloc.free(in_fragment);
    try std.testing.expectEqualStrings("https://vercel.com/oauth/device?team_id=team_2#team_id=team_1", in_fragment);
}

test "completeSignInWithBinding drops empty team list and unusable replacement without saving" {
    if (comptime builtin.target.os.tag == .wasi or builtin.target.os.tag == .windows) return error.SkipZigTest;
    const stored_login_testing = @import("stored_login_testing.zig");
    const alloc = std.testing.allocator;
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();

    // Empty team list drops the session and triggers revocation.
    {
        var transport: TeamSignInTransport = .{ .teams_body = "{\"teams\":[]}" };
        var token = try testTokenSet(alloc);
        defer token.deinit(alloc);
        var cancel = std.atomic.Value(bool).init(false);
        var completion = try completeSignInWithBinding(alloc, transport.provider(), "https://vercel.test", "client", &token, null, null, &cancel);
        defer completion.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), completion.vercel.teams.items.len);
        try std.testing.expect(completion.vercel.session == null);
        try std.testing.expectEqual(@as(usize, 2), transport.revocations);
    }

    // With an existing saved login, a refused replacement team is dropped and the saved login stays intact.
    try home.store("existing-access", "team_1", stored_login_testing.far_future_ms);
    {
        var transport: TeamSignInTransport = .{
            .teams_body = "{\"teams\":[{\"id\":\"team_1\",\"slug\":\"one\",\"name\":\"One\"}]}",
        };
        const answers: TeamAnswers = .{ .answers = &.{.{ .team_id = "team_1", .answer = .{ .http_status = 403 } }} };
        var token = try testTokenSet(alloc);
        defer token.deinit(alloc);
        var cancel = std.atomic.Value(bool).init(false);
        var completion = try completeSignInWithBinding(alloc, transport.provider(), "https://vercel.test", "client", &token, null, answers.checker(), &cancel);
        defer completion.deinit(alloc);
        try std.testing.expect(completion.vercel.session == null);
        try std.testing.expectEqual(@as(usize, 2), transport.revocations);
    }
}

test "SignInRuntime.endFailedSave preserves discarded tokens on .failed so caller can revoke them" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const FailingSave = struct {
        fn poll(_: ?*anyopaque, a: Allocator, _: oauth_transport.Provider, _: oauth.Metadata, _: []const u8, _: []const u8, _: *std.atomic.Value(bool), _: std.Io.Clock.Timestamp) anyerror!oauth.PollResult {
            return .{ .success = try testTokenSet(a) };
        }
        fn complete(_: ?*anyopaque, a: Allocator, _: oauth_transport.Provider, issuer: []const u8, client_id: []const u8, tok: *oauth.TokenSet) anyerror!SignInCompletion {
            return .{ .vercel = .{ .session = try take_login_session(a, issuer, client_id, tok, null, 0) } };
        }
        fn save(_: ?*anyopaque, _: Allocator, _: SignInCompletion, gate: SaveGate) anyerror!void {
            if (!gate.enter()) return error.Cancelled;
            return error.DiskFull;
        }
    };
    var runtime: SignInRuntime = .{};
    defer runtime.deinit(alloc);
    try std.testing.expect(try runtime.startPrepared(alloc, try makeTestPreparedLogin(alloc), .{
        .poll = .{ .poll_device_token = FailingSave.poll },
        .complete = FailingSave.complete,
        .save = FailingSave.save,
    }));
    switch (waitForSignInTransition(&runtime, alloc, 2000)) {
        .failed => {},
        else => return error.TestExpectedFailedSignIn,
    }
    var discarded = runtime.takeDiscarded() orelse return error.TestExpectedDiscardedTokens;
    defer discarded.deinit(alloc);
    try std.testing.expectEqualStrings("access", discarded.access_token);
    try std.testing.expectEqualStrings("refresh", discarded.refresh_token.?);
}

test "fetchTeamsWithMeta does not warn truncated at exact max_total_teams without next cursor" {
    const alloc = std.testing.allocator;
    const PagedTransport = struct {
        total_pages: usize,
        per_page: usize,
        seen_pages: usize = 0,
        never_end: bool = false,

        fn provider(self: *@This()) oauth_transport.Provider {
            return .{ .context = self, .execute_fn = execute };
        }

        fn execute(raw: ?*anyopaque, a: Allocator, _: oauth_transport.Request) !oauth_transport.Response {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const page = self.seen_pages;
            self.seen_pages += 1;
            var out: std.Io.Writer.Allocating = .init(a);
            errdefer out.deinit();
            try out.writer.writeAll("{\"teams\":[");
            for (0..self.per_page) |i| {
                const idx = page * self.per_page + i;
                if (i > 0) try out.writer.writeByte(',');
                try out.writer.print("{{\"id\":\"team_{d}\",\"slug\":\"slug-{d}\",\"name\":\"Team {d}\"}}", .{ idx, idx, idx });
            }
            if (self.never_end or page + 1 < self.total_pages) {
                try out.writer.print("],\"pagination\":{{\"next\":{d}}}}}", .{page + 1});
            } else {
                try out.writer.writeAll("],\"pagination\":{\"next\":null}}");
            }
            return .{ .disposition = .accepted, .status = 200, .body = try out.toOwnedSlice() };
        }
    };

    var exact: PagedTransport = .{ .total_pages = max_team_pages, .per_page = teams_page_limit };
    var fetched_exact = try fetchTeamsWithMeta(alloc, exact.provider(), "tok", "https://vercel.test");
    defer freeTeams(alloc, &fetched_exact.teams);
    try std.testing.expectEqual(max_total_teams, fetched_exact.teams.items.len);
    try std.testing.expect(!fetched_exact.truncated);
    try std.testing.expectEqual(TruncationReason.none, fetched_exact.truncation);

    // At exactly max_total_teams, a duplicate entry does not set hit_cap,
    // while a valid non-duplicate entry (5,001st team) does.
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(alloc);
    for (fetched_exact.teams.items) |team| try seen.put(alloc, team.id, {});

    var hit_cap = false;
    const dup_next = try parseTeamsPageWithSeen(
        alloc,
        "{\"teams\":[{\"id\":\"team_0\",\"slug\":\"slug-0\",\"name\":\"Dup\"}]}",
        &fetched_exact.teams,
        &seen,
        &hit_cap,
    );
    defer dup_next.deinit(alloc);
    try std.testing.expect(dup_next == .none);
    try std.testing.expect(!hit_cap);
    try std.testing.expectEqual(max_total_teams, fetched_exact.teams.items.len);

    const extra_next = try parseTeamsPageWithSeen(
        alloc,
        "{\"teams\":[{\"id\":\"team_5000\",\"slug\":\"slug-5000\",\"name\":\"Extra\"}]}",
        &fetched_exact.teams,
        &seen,
        &hit_cap,
    );
    defer extra_next.deinit(alloc);
    try std.testing.expect(extra_next == .none);
    try std.testing.expect(hit_cap);
    try std.testing.expectEqual(max_total_teams, fetched_exact.teams.items.len);

    var more: PagedTransport = .{ .total_pages = max_team_pages, .per_page = teams_page_limit, .never_end = true };
    var fetched_more = try fetchTeamsWithMeta(alloc, more.provider(), "tok", "https://vercel.test");
    defer freeTeams(alloc, &fetched_more.teams);
    try std.testing.expectEqual(max_total_teams, fetched_more.teams.items.len);
    try std.testing.expect(fetched_more.truncated);
    try std.testing.expectEqual(TruncationReason.limit_reached, fetched_more.truncation);
    try std.testing.expectEqualStrings(truncated_teams_warning, truncationWarning(fetched_more.truncation).?);
}

test "fetchTeamsWithMeta distinguishes incomplete cursors and failures from the team cap" {
    const alloc = std.testing.allocator;
    const Mode = enum { oversized_cursor, page2_http_500, single_page_overflow };
    const Transport = struct {
        mode: Mode,
        step: usize = 0,

        fn provider(self: *@This()) oauth_transport.Provider {
            return .{ .context = self, .execute_fn = execute };
        }

        fn execute(raw: ?*anyopaque, a: Allocator, _: oauth_transport.Request) !oauth_transport.Response {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const s = self.step;
            self.step += 1;
            switch (self.mode) {
                .oversized_cursor => {
                    const cursor: [max_team_cursor_bytes + 1]u8 = @splat('x');
                    const body = try a.print(
                        "{{\"teams\":[{{\"id\":\"team_1\",\"slug\":\"slug-1\",\"name\":\"Team 1\"}}],\"pagination\":{{\"next\":\"{s}\"}}}}",
                        .{cursor[0..]},
                    );
                    return .{ .disposition = .accepted, .status = 200, .body = body };
                },
                .page2_http_500 => {
                    if (s == 0) {
                        return .{
                            .disposition = .accepted,
                            .status = 200,
                            .body = try a.dupe(u8, "{\"teams\":[{\"id\":\"team_1\",\"slug\":\"slug-1\",\"name\":\"Team 1\"}],\"pagination\":{\"next\":\"c1\"}}"),
                        };
                    }
                    return .{ .disposition = .rejected, .status = 500, .body = try a.dupe(u8, "server error") };
                },
                .single_page_overflow => {
                    var out: std.Io.Writer.Allocating = .init(a);
                    errdefer out.deinit();
                    try out.writer.writeAll("{\"teams\":[");
                    for (0..max_total_teams + 1) |i| {
                        if (i > 0) try out.writer.writeByte(',');
                        try out.writer.print("{{\"id\":\"team_{d}\",\"slug\":\"slug-{d}\",\"name\":\"T\"}}", .{ i, i });
                    }
                    try out.writer.writeAll("],\"pagination\":{\"next\":null}}");
                    return .{ .disposition = .accepted, .status = 200, .body = try out.toOwnedSlice() };
                },
            }
        }
    };

    var oversized: Transport = .{ .mode = .oversized_cursor };
    var res_oversized = try fetchTeamsWithMeta(alloc, oversized.provider(), "tok", "https://vercel.test");
    defer freeTeams(alloc, &res_oversized.teams);
    try std.testing.expectEqual(@as(usize, 1), oversized.step);
    try std.testing.expectEqual(@as(usize, 1), res_oversized.teams.items.len);
    try std.testing.expect(res_oversized.truncated);
    try std.testing.expectEqual(TruncationReason.incomplete, res_oversized.truncation);
    const oversized_selection: TeamSelection = .{ .truncated = res_oversized.truncated, .truncation = res_oversized.truncation };
    try std.testing.expectEqualStrings(incomplete_teams_warning, oversized_selection.truncationWarning().?);
    try std.testing.expect(!std.mem.eql(u8, truncated_teams_warning, oversized_selection.truncationWarning().?));

    var http_500: Transport = .{ .mode = .page2_http_500 };
    var res_500 = try fetchTeamsWithMeta(alloc, http_500.provider(), "tok", "https://vercel.test");
    defer freeTeams(alloc, &res_500.teams);
    try std.testing.expect(res_500.truncated);
    try std.testing.expectEqual(TruncationReason.incomplete, res_500.truncation);
    try std.testing.expectEqualStrings(incomplete_teams_warning, truncationWarning(res_500.truncation).?);

    var overflow: Transport = .{ .mode = .single_page_overflow };
    var res_overflow = try fetchTeamsWithMeta(alloc, overflow.provider(), "tok", "https://vercel.test");
    defer freeTeams(alloc, &res_overflow.teams);
    try std.testing.expectEqual(max_total_teams, res_overflow.teams.items.len);
    try std.testing.expect(res_overflow.truncated);
    try std.testing.expectEqual(TruncationReason.limit_reached, res_overflow.truncation);
    const overflow_selection: TeamSelection = .{ .truncated = res_overflow.truncated, .truncation = res_overflow.truncation };
    try std.testing.expectEqualStrings(truncated_teams_warning, overflow_selection.truncationWarning().?);

    try std.testing.expect((TeamSelection{}).truncationWarning() == null);
    try std.testing.expectEqualStrings(truncated_teams_warning, (TeamSelection{ .truncated = true }).truncationWarning().?);
    try std.testing.expect(truncationWarning(.none) == null);
}

test "parseTeams caps team name at max_team_name_bytes and falls back to slug" {
    const alloc = std.testing.allocator;
    const ok_name: [max_team_name_bytes]u8 = @splat('a');
    const long_name: [max_team_name_bytes + 1]u8 = @splat('b');
    const body = try alloc.print(
        "{{\"teams\":[{{\"id\":\"team_1\",\"slug\":\"slug-ok\",\"name\":\"{s}\"}},{{\"id\":\"team_2\",\"slug\":\"slug-long\",\"name\":\"{s}\"}}]}}",
        .{ ok_name[0..], long_name[0..] },
    );
    defer alloc.free(body);
    var teams = try parseTeams(alloc, body);
    defer freeTeams(alloc, &teams);
    try std.testing.expectEqual(@as(usize, 2), teams.items.len);
    try std.testing.expectEqualStrings(ok_name[0..], teams.items[0].name);
    try std.testing.expectEqualStrings("slug-long", teams.items[1].name);
}

test "logoutLocallyImpl returns session null when session_deleted is false" {
    if (comptime builtin.target.os.tag == .wasi or builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(home);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    var keychain: oauth_session.FakeOAuthKeychain = .{
        .alloc = alloc,
        .value = try alloc.dupe(u8, oauth_session.test_keychain_login_json),
        .fail_delete = true,
    };
    defer keychain.deinit();
    keychain.install();
    defer oauth_session.FakeOAuthKeychain.uninstall();

    var local = try logoutLocallyImpl(alloc, null, true);
    defer if (local.session) |*s| s.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), keychain.delete_calls);
    try std.testing.expect(!local.result.session_deleted);
    try std.testing.expect(local.result.local_durability_failed);
    try std.testing.expect(local.session == null);
    try std.testing.expect(local.kept == null);
}

test "completeTeamSignIn rejects unusable SSO mismatch without stashing pending mismatch or overwriting saved login" {
    if (comptime builtin.target.os.tag == .wasi or builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(home);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("FX_DISABLE_KEYCHAIN", "1");
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    const saved: oauth_session.Session = .{
        .issuer = @constCast("https://vercel.com"),
        .client_id = @constCast("client"),
        .access_token = @constCast("existing-access"),
        .refresh_token = @constCast("existing-refresh"),
        .expires_at_ms = 4_102_444_800_000,
        .scope = @constCast(oauth.default_scope),
        .token_type = @constCast("Bearer"),
        .team_id = @constCast("team_1"),
        .account_id = @constCast("acct_test_1"),
    };
    try oauth_session.saveNewSession(alloc, saved);

    const cases = [_]struct {
        teams_body: []const u8,
        refused: bool = false,
    }{
        .{ .teams_body = "{\"teams\":[]}" },
        .{ .teams_body = "{\"teams\":[{\"id\":\"team_other\",\"slug\":\"other\",\"name\":\"Other\"}]}" },
        .{ .teams_body = "{\"teams\":[{\"id\":\"team_saml\",\"slug\":\"saml\",\"name\":\"SAML\",\"limited\":true,\"saml\":{\"enforced\":true}}]}" },
        .{ .teams_body = "{\"teams\":[{\"id\":\"team_saml\",\"slug\":\"saml\",\"name\":\"SAML\"}]}", .refused = true },
    };
    for (cases) |case| {
        const answers: TeamAnswers = if (case.refused)
            .{ .answers = &.{.{ .team_id = "team_saml", .answer = .{ .http_status = 403 } }} }
        else
            .{ .answers = &.{} };
        var transport: TeamSignInTransport = .{ .teams_body = case.teams_body };
        var cancel_flag = std.atomic.Value(bool).init(false);
        const context = try testTeamSignInContext(alloc, "team_saml", &answers, &cancel_flag);
        defer TeamSignInContext.deinit(context, alloc);
        context.expected_account_id = try alloc.dupe(u8, "acct_test_1");

        var token = try testTokenSet(alloc);
        defer token.deinit(alloc);
        token.account_id = try alloc.dupe(u8, "acct_test_2");

        var completion = try completeTeamSignIn(context, alloc, transport.provider(), "https://vercel.test", "client", &token);
        defer completion.deinit(alloc);
        try std.testing.expect(context.account_mismatch == null);
        try std.testing.expect(completion.vercel.session == null);
        try std.testing.expectEqual(@as(usize, 2), transport.revocations);
    }

    var current = (try oauth_session.load(alloc)) orelse return error.TestExpectedSavedLogin;
    defer current.deinit(alloc);
    try std.testing.expectEqualStrings("acct_test_1", current.account_id.?);
    try std.testing.expectEqualStrings("existing-access", current.access_token);
}

test "finishCliLogin revokes tokens and returns NoTeams when team list is empty without checker" {
    if (comptime builtin.target.os.tag == .wasi or builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(home);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("FX_DISABLE_KEYCHAIN", "1");
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    var metadata = try oauth.parseMetadata(
        alloc,
        "{\"issuer\":\"https://vercel.test\",\"device_authorization_endpoint\":\"https://vercel.test/device\",\"token_endpoint\":\"https://vercel.test/token\",\"revocation_endpoint\":\"https://vercel.test/revoke\"}",
    );
    defer metadata.deinit(alloc);

    var transport: TeamSignInTransport = .{ .teams_body = "{\"teams\":[]}" };
    const token = try testTokenSet(alloc);
    try std.testing.expectError(
        LoginError.NoTeams,
        finishCliLogin(alloc, transport.provider(), metadata, "client", token, .{}),
    );
    try std.testing.expectEqual(@as(usize, 2), transport.revocations);
    var saved = try oauth_session.load(alloc);
    defer if (saved) |*s| s.deinit(alloc);
    try std.testing.expect(saved == null);
}

test "picker_close_signals action mask blocks SIGTERM, SIGHUP, and SIGINT" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const mask = pickerCloseSignalMask();
    try std.testing.expect(std.posix.sigismember(&mask, std.posix.SIG.TERM));
    try std.testing.expect(std.posix.sigismember(&mask, std.posix.SIG.HUP));
    try std.testing.expect(std.posix.sigismember(&mask, std.posix.SIG.INT));
}

test "isCliInterruptAction skips INT and HUP only for plain CliInterrupt handler and keeps TERM" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const Handlers = struct {
        var cli_hit: u8 = 0;
        var other_hit: u8 = 0;

        fn cli(_: std.posix.SIG) callconv(.c) void {
            @as(*volatile u8, &cli_hit).* = 1;
        }

        fn other(_: std.posix.SIG) callconv(.c) void {
            @as(*volatile u8, &other_hit).* = 2;
        }
    };
    const empty = std.posix.sigemptyset();
    const cli_plain: std.posix.Sigaction = .{ .handler = .{ .handler = Handlers.cli }, .mask = empty, .flags = 0 };
    const cli_siginfo: std.posix.Sigaction = .{ .handler = .{ .handler = Handlers.cli }, .mask = empty, .flags = std.posix.SA.SIGINFO };
    const other_plain: std.posix.Sigaction = .{ .handler = .{ .handler = Handlers.other }, .mask = empty, .flags = 0 };
    const default_act: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = empty, .flags = 0 };
    const ignored_act: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = empty, .flags = 0 };

    try std.testing.expect(&Handlers.cli != &Handlers.other);

    try std.testing.expect(isCliInterruptAction(.INT, cli_plain, Handlers.cli));
    try std.testing.expect(isCliInterruptAction(.HUP, cli_plain, Handlers.cli));
    try std.testing.expect(!isCliInterruptAction(.TERM, cli_plain, Handlers.cli));
    try std.testing.expect(!isCliInterruptAction(.INT, cli_siginfo, Handlers.cli));
    try std.testing.expect(!isCliInterruptAction(.HUP, cli_siginfo, Handlers.cli));
    try std.testing.expect(!isCliInterruptAction(.INT, other_plain, Handlers.cli));
    try std.testing.expect(!isCliInterruptAction(.INT, default_act, Handlers.cli));
    try std.testing.expect(!isCliInterruptAction(.HUP, ignored_act, Handlers.cli));
}

test "readTeamPickerKeyFromFdWithDecoderAndStop checks pending stop before and after pollOnce" {
    const test_pty = @import("../shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;

    const StopStub = struct {
        var calls: usize = 0;
        var trigger_on_call: usize = 0;
        var err_to_return: error{ Interrupted, TerminalHungUp } = error.Interrupted;

        fn check() ?error{ Interrupted, TerminalHungUp } {
            const current = calls;
            calls += 1;
            if (current >= trigger_on_call) return err_to_return;
            return null;
        }
    };

    const pty = try test_pty.TestPty.open();
    const master: std.Io.File = .{ .handle = pty.master, .flags = .{ .nonblocking = false } };
    defer master.close(io_mod.getIo());
    const slave: std.Io.File = .{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
    defer slave.close(io_mod.getIo());

    // Stop already pending before pollOnce returns immediately.
    StopStub.calls = 0;
    StopStub.trigger_on_call = 0;
    StopStub.err_to_return = error.Interrupted;
    var decoder = TeamPickerKeyDecoder{};
    try std.testing.expectError(error.Interrupted, readTeamPickerKeyFromFdWithDecoderAndStop(slave.handle, &decoder, StopStub.check));
    try std.testing.expectEqual(@as(usize, 1), StopStub.calls);

    // Stop arriving after pollOnce starts is observed on the post-poll check.
    StopStub.calls = 0;
    StopStub.trigger_on_call = 1;
    StopStub.err_to_return = error.TerminalHungUp;
    decoder = .{};
    try std.testing.expectError(error.TerminalHungUp, readTeamPickerKeyFromFdWithDecoderAndStop(slave.handle, &decoder, StopStub.check));
    try std.testing.expectEqual(@as(usize, 2), StopStub.calls);
}

test "SignInRuntime.cancelOutcome distinguishes saving, pending_settlement, cancelled, and idle" {
    const alloc = std.testing.allocator;
    var runtime: SignInRuntime = .{};
    defer runtime.deinit(alloc);

    try std.testing.expectEqual(CancelOutcome.idle, runtime.cancelOutcome(alloc));
    try std.testing.expect(!runtime.cancel(alloc));

    runtime.state = .saving;
    try std.testing.expectEqual(CancelOutcome.saving, runtime.cancelOutcome(alloc));
    try std.testing.expectEqual(SignInState.saving, runtime.state);

    runtime.state = .succeeded;
    try std.testing.expectEqual(CancelOutcome.pending_settlement, runtime.cancelOutcome(alloc));
    try std.testing.expectEqual(SignInState.succeeded, runtime.state);

    runtime.state = .failed;
    runtime.failure = error.OAuthRequestFailed;
    try std.testing.expectEqual(CancelOutcome.pending_settlement, runtime.cancelOutcome(alloc));
    try std.testing.expectEqual(SignInState.failed, runtime.state);
    try std.testing.expectEqual(@as(?anyerror, error.OAuthRequestFailed), runtime.failure);

    runtime.state = .idle;
    runtime.failure = null;
}

test "publishAccountMismatch stages until attempt done and cancel clears staged mismatch" {
    const alloc = std.testing.allocator;

    // 1. Staged mismatch stays hidden until attempt.done is set and pollTransition promotes it.
    {
        var runtime: SignInRuntime = .{};
        defer runtime.deinit(alloc);
        try std.testing.expect(try runtime.startPreparedCooperative(alloc, try makeTestPreparedLogin(alloc), .{}));
        const attempt = runtime.attempt.?;

        var token = try testTokenSet(alloc);
        defer token.deinit(alloc);
        token.account_id = try alloc.dupe(u8, "acct_other");
        var selection: TeamSelection = .{
            .session = try take_login_session(alloc, "https://vercel.com", "client", &token, null, 1_700_000_000_000),
        };
        defer selection.deinit(alloc);
        const pending = try buildPendingAccountMismatch(alloc, &selection, "acct_expected");

        runtime.publishAccountMismatch(attempt, pending);
        try std.testing.expect(runtime.staged_account_mismatch != null);
        try std.testing.expect(runtime.pendingAccountMismatch() == null);
        try std.testing.expect(!runtime.snapshot().awaiting_account_mismatch_confirmation);
        try std.testing.expectEqual(std.meta.Tag(SignInTransition).none, std.meta.activeTag(runtime.pollTransition(alloc)));

        attempt.done.set(io_mod.getIo());
        switch (runtime.pollTransition(alloc)) {
            .failed => |err| try std.testing.expectEqual(@as(anyerror, LoginError.FxLoginAccountChanged), err),
            else => return error.TestUnexpectedResult,
        }
        try std.testing.expectEqual(SignInState.idle, runtime.state);
        try std.testing.expectEqual(@as(?anyerror, null), runtime.failure);
        try std.testing.expect(runtime.staged_account_mismatch == null);
        try std.testing.expect(runtime.pendingAccountMismatch() != null);
        try std.testing.expect(runtime.snapshot().awaiting_account_mismatch_confirmation);
    }

    // 2. Cancel before pollTransition takes staged mismatch into keepDropped and clears to .cancelled.
    {
        var runtime: SignInRuntime = .{};
        defer runtime.deinit(alloc);
        try std.testing.expect(try runtime.startPreparedCooperative(alloc, try makeTestPreparedLogin(alloc), .{}));
        const attempt = runtime.attempt.?;

        var token = try testTokenSet(alloc);
        defer token.deinit(alloc);
        token.account_id = try alloc.dupe(u8, "acct_other");
        var selection: TeamSelection = .{
            .session = try take_login_session(alloc, "https://vercel.com", "client", &token, null, 1_700_000_000_000),
        };
        defer selection.deinit(alloc);
        const pending = try buildPendingAccountMismatch(alloc, &selection, "acct_expected");

        runtime.publishAccountMismatch(attempt, pending);
        try std.testing.expectEqual(CancelOutcome.cancelled, runtime.cancelOutcome(alloc));
        try std.testing.expectEqual(SignInState.cancelled, runtime.state);
        try std.testing.expectEqual(@as(?anyerror, null), runtime.failure);
        try std.testing.expect(runtime.staged_account_mismatch == null);
        try std.testing.expect(runtime.pendingAccountMismatch() == null);
        try std.testing.expectEqual(SignInTransition.cancelled, runtime.pollTransition(alloc));

        var dropped = runtime.takeDiscarded() orelse return error.TestUnexpectedResult;
        defer dropped.deinit(alloc);
        try std.testing.expect(dropped.access_token.len > 0);
        try std.testing.expect(dropped.refresh_token != null);
    }
}

test "takePendingAccountMismatch moves owned slices without allocating" {
    var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{});
    const alloc = failing.allocator();

    var runtime: SignInRuntime = .{};
    defer runtime.deinit(alloc);

    var token = try testTokenSet(alloc);
    defer token.deinit(alloc);
    token.account_id = try alloc.dupe(u8, "acct_other");
    var selection: TeamSelection = .{
        .session = try take_login_session(alloc, "https://vercel.com", "client", &token, null, 1_700_000_000_000),
    };
    defer selection.deinit(alloc);
    try selection.teams.append(alloc, try dupeTeam(alloc, "team_1", "team-one", "Team One", .{}));
    runtime.pending_account_mismatch = try buildPendingAccountMismatch(alloc, &selection, "acct_expected");

    const allocs_before = failing.alloc_index;
    failing.fail_index = allocs_before;

    var dropped = runtime.takePendingAccountMismatch(alloc) orelse return error.TestUnexpectedResult;
    defer dropped.deinit(alloc);
    try std.testing.expectEqual(allocs_before, failing.alloc_index);
    try std.testing.expect(!failing.has_induced_failure);
    try std.testing.expect(runtime.pendingAccountMismatch() == null);
    try std.testing.expectEqualStrings("https://vercel.com", dropped.issuer);
    try std.testing.expectEqualStrings("client", dropped.client_id);
    try std.testing.expect(dropped.access_token.len > 0);
    try std.testing.expect(dropped.refresh_token != null);
    try std.testing.expect(runtime.takePendingAccountMismatch(alloc) == null);
}

test "completeTeamSignIn fails before consuming token when target is absent from truncated list" {
    const alloc = std.testing.allocator;
    const TruncatedTransport = struct {
        fn provider() oauth_transport.Provider {
            return .{ .context = null, .execute_fn = execute };
        }

        fn execute(_: ?*anyopaque, req_alloc: Allocator, request: oauth_transport.Request) !oauth_transport.Response {
            if (std.mem.find(u8, request.url, "until=1612") != null) return error.OAuthRequestFailed;
            return .{
                .disposition = .accepted,
                .body = try req_alloc.dupe(
                    u8,
                    "{\"teams\":[{\"id\":\"team_other\",\"slug\":\"other\",\"name\":\"Other\"}],\"pagination\":{\"next\":1612}}",
                ),
            };
        }
    };

    const answers: TeamAnswers = .{ .answers = &.{} };
    var cancel_flag = std.atomic.Value(bool).init(false);
    const context = try testTeamSignInContext(alloc, "team_missing_target", &answers, &cancel_flag);
    defer TeamSignInContext.deinit(context, alloc);

    var token = try testTokenSet(alloc);
    defer token.deinit(alloc);

    try std.testing.expectError(
        error.TeamRequestFailed,
        completeTeamSignIn(context, alloc, TruncatedTransport.provider(), "https://vercel.test", "client", &token),
    );
    // Token remains intact so the caller keeps/revokes it instead of seeing an empty slice.
    try std.testing.expect(token.access_token.len > 0);
}

test "TeamSelection.validationCredential respects refreshed_at_ms and refreshIfNeededWith skips fresh sessions" {
    const alloc = std.testing.allocator;
    var token = try testTokenSet(alloc);
    defer token.deinit(alloc);
    token.expires_in = 30;
    const issued_at_ms: i64 = 100_000;
    const expires_at_ms: i64 = 130_000;
    var selection: TeamSelection = .{
        .session = try take_login_session(alloc, "https://vercel.com", "client", &token, null, issued_at_ms),
        .refreshed_at_ms = issued_at_ms,
    };
    defer selection.deinit(alloc);
    try selection.teams.append(alloc, try dupeTeam(alloc, "team_1", "team-one", "Team One", .{}));

    var candidate = try selection.validationCredential(alloc, 0);
    defer candidate.deinit(alloc);
    try std.testing.expectEqual(@as(?i64, expires_at_ms), candidate.refresh_after_ms);

    // Without refreshed_at_ms, refresh_after_ms uses the 60-second skew deadline.
    selection.refreshed_at_ms = null;
    var skewed = try selection.validationCredential(alloc, 0);
    defer skewed.deinit(alloc);
    try std.testing.expectEqual(@as(?i64, 70_000), skewed.refresh_after_ms);

    // A far-future session returns false without touching transport or store.
    const far_future = io_mod.milliTimestamp() + 3_600_000;
    selection.session.?.expires_at_ms = far_future;
    try std.testing.expect(!try selection.refreshIfNeededWith(alloc, oauth_transport.unavailable_provider, null));
}

test "TeamSelection switches cleanly from isolated SSO grant to stored team and returns TeamNeedsSignIn when absent" {
    if (comptime builtin.target.os.tag == .wasi or builtin.target.os.tag == .windows) return error.SkipZigTest;
    if (comptime @typeInfo(oauth_session.Mutation) != .@"union") return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(home);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("FX_DISABLE_KEYCHAIN", "1");
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    var binding: oauth_session.RouteBinding = .init();
    const shared_session: oauth_session.Session = .{
        .issuer = @constCast("https://vercel.com"),
        .client_id = @constCast("client"),
        .access_token = @constCast("tok-shared"),
        .refresh_token = @constCast("ref-shared"),
        .expires_at_ms = 4_102_444_800_000,
        .scope = @constCast(oauth.default_scope),
        .token_type = @constCast("Bearer"),
        .team_id = @constCast("team_1"),
        .team_slug = @constCast("one"),
        .account_id = @constCast("acct_1"),
    };
    try oauth_session.saveNewSessionWith(alloc, shared_session, &binding);

    const sso_session: oauth_session.Session = .{
        .issuer = @constCast("https://vercel.com"),
        .client_id = @constCast("client"),
        .access_token = @constCast("tok-sso"),
        .refresh_token = @constCast("ref-sso"),
        .expires_at_ms = 4_102_444_800_000,
        .scope = @constCast(oauth.default_scope),
        .token_type = @constCast("Bearer"),
        .team_id = @constCast("team_2"),
        .team_slug = @constCast("two"),
        .account_id = @constCast("acct_1"),
    };
    _ = try oauth_session.saveSsoGrantWith(alloc, sso_session, save_gate.open, &binding);

    const loaded_grant = (try oauth_session.loadWith(alloc, &binding)) orelse return error.TestUnexpectedResult;
    var selection: TeamSelection = .{ .session = loaded_grant };
    defer selection.deinit(alloc);
    try selection.teams.append(alloc, try dupeTeam(alloc, "team_1", "one", "One", .{}));
    try selection.teams.append(alloc, try dupeTeam(alloc, "team_2", "two", "Two", .{}));
    try selection.teams.append(alloc, try dupeTeam(alloc, "team_3", "three", "Three", .{}));

    // validationCredential for stored team_1 uses team_1's stored token, not the isolated SSO grant.
    var cand = try selection.validationCredential(alloc, 0);
    defer cand.deinit(alloc);
    try std.testing.expectEqualStrings("tok-shared", cand.token);

    // Switching from isolated grant to team_3 (no stored entry) returns TeamNeedsSignIn.
    try std.testing.expectError(LoginError.TeamNeedsSignIn, selection.selectWith(alloc, 2, &binding));

    // Switching from isolated grant back to stored team_1 succeeds and keeps team_2's grant untouched.
    var switched = try selection.selectWith(alloc, 0, &binding);
    defer switched.deinit(alloc);
    try std.testing.expectEqualStrings("team_1", switched.id);

    var active = (try oauth_session.loadWith(alloc, &binding)) orelse return error.TestUnexpectedResult;
    defer active.deinit(alloc);
    try std.testing.expectEqualStrings("tok-shared", active.access_token);

    var grant_still_present = (try oauth_session.loadStoredTeam(alloc, "acct_1", "team_2", "two")) orelse return error.TestUnexpectedResult;
    defer grant_still_present.deinit(alloc);
    try std.testing.expectEqualStrings("tok-sso", grant_still_present.access_token);
}
