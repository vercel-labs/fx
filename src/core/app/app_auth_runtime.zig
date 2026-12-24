const std = @import("std");
const app_host_calls = @import("app_host_calls.zig");
const agents = @import("../agents/agents.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const config_runtime = @import("../config/config_runtime.zig");
const configured_provider = @import("../config/configured_provider.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const host = @import("../hosts/host.zig");
const runtime_profile = @import("../hosts/runtime_profile.zig");
const host_target = @import("../hosts/target.zig");
const io_mod = @import("../shared/io.zig");
const credentials = @import("../auth/credentials.zig");
const gateway_endpoint = @import("../gateway_endpoint/gateway_endpoint.zig");
const submission_state = @import("../session/submission_state.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const sign_in_trace = @import("../auth/sign_in_trace.zig");
const login_flow = @import("../auth/login_flow.zig");
const oauth_session = @import("../auth/oauth_session.zig");
const team_readiness = @import("../team_readiness/team_readiness.zig");
const pending_revocation = @import("../auth/pending_revocation.zig");
const builtin_commands = @import("../../builtins/commands.zig");
const cli_flags = @import("../cli/cli_flags.zig");
const chatgpt_oauth = @import("../auth/chatgpt_oauth.zig");
const gemini_api_key = @import("../auth/gemini_api_key.zig");
const google_oauth = @import("../auth/google_oauth.zig");
const grok_oauth = @import("../auth/grok_oauth.zig");
const text_utils = @import("../shared/text_utils.zig");
const provider_catalog = @import("../auth/provider_catalog.zig");
const auth_transition = @import("../auth/auth_transition.zig");
const model_provider = @import("../config/model_provider.zig");
const model_catalog = @import("../gateway/model_catalog.zig");
const catalog_failure_text = @import("../gateway/catalog_failure_text.zig");
const token_pass = @import("../gateway/token_pass.zig");
const token_pass_check = @import("../gateway/token_pass_check.zig");
const token_pass_runtime = @import("token_pass_runtime.zig");
const provider_runtime = @import("provider_runtime.zig");
const app_agents_runtime = @import("app_agents_runtime.zig");
const picker_state = @import("../input/picker_state.zig");
const provider_picker_runtime = @import("provider_picker_runtime.zig");
const types = @import("../shared/types.zig");
const wait = @import("../wait/wait.zig");
const status_note = @import("../output/status_note.zig");

fn oauthAuthEnabled(comptime App: type) bool {
    return runtime_profile.allows(App, .native_auth) or
        runtime_profile.allows(App, .js_host_auth);
}

const ProviderSwitchDecision = auth_transition.ProviderSwitchDecision;
const ProviderSwitchIntent = auth_transition.ProviderSwitchIntent;
const decideProviderSwitch = auth_transition.decideProviderSwitch;
const provider_busy_message = "Provider switching is unavailable until active and queued work finishes.";
const credential_busy_message = "Credential switching is unavailable until active and queued work finishes.";
const sign_out_busy_message = "Sign out is unavailable until active and queued work finishes.";

fn providerFailureMessage(
    intent: ProviderSwitchIntent,
    ordinary: []const u8,
    after_oauth: []const u8,
) []const u8 {
    return if (intent == .post_oauth) after_oauth else ordinary;
}

/// What a provider switch refused as busy names. After a subscription
/// sign-in the switch failed, so its notice names the provider that stays;
/// any other is the busy refusal fx gives before any preparation
/// (`rejectBusyProviderWork`), which names nothing.
fn busySwitchKept(intent: ProviderSwitchIntent) ?SwitchKept {
    return if (intent == .post_oauth) .provider else null;
}

fn selectCatalogModel(
    entries: []const model_catalog.ModelCatalogEntry,
    primary: ?[]const u8,
    secondary: ?[]const u8,
) ?[]const u8 {
    for ([_]?[]const u8{ primary, secondary }) |maybe_candidate| {
        const candidate = maybe_candidate orelse continue;
        if (model_catalog.findEntry(entries, candidate) != null) return candidate;
    }
    return if (entries.len > 0) entries[0].id else null;
}

/// What `entries`, the AI Gateway catalog of the team a change of provider
/// or team goes to, says about `model`, the model the change would use, for
/// `token_pass.teamChangeModel`.
fn tokenPassTeamChange(
    entries: []const model_catalog.ModelCatalogEntry,
    model: []const u8,
    builtin_default: []const u8,
    fx_chose_default: bool,
    env_chose_model: bool,
) token_pass.TeamChange {
    var has_pass = false;
    for (entries) |entry| {
        if (entry.token_pass) has_pass = true;
    }
    return .{
        .has_pass = has_pass,
        .pays_for_model = marksTokenPass(entries, model),
        .pays_for_default = marksTokenPass(entries, token_pass.default_model),
        .lists_builtin_default = builtin_default.len != 0 and model_catalog.findEntry(entries, builtin_default) != null,
        .model_is_default = std.mem.eql(u8, model, token_pass.default_model),
        .fx_chose_default = fx_chose_default,
        .env_chose_model = env_chose_model,
    };
}

fn marksTokenPass(entries: []const model_catalog.ModelCatalogEntry, model: []const u8) bool {
    const entry = model_catalog.findEntry(entries, model) orelse return false;
    return entry.token_pass;
}

fn hostManagesAuth(app: anytype) bool {
    if (comptime @hasDecl(@TypeOf(app.auth), "isHostManaged")) {
        return app.auth.isHostManaged();
    }
    return false;
}

/// What the model list request at a team pick says.
const TeamCatalogValidation = union(enum) {
    /// AI Gateway will not serve the team, for a lasting reason
    /// (`team_readiness.State.refused`).
    rejected: team_readiness.State,
    accepted: struct {
        model: ?[]u8 = null,
        has_token_pass_marks: bool = false,
        /// What the team's catalog says about the model the change keeps or
        /// takes, for `token_pass.teamChangeModel`. Null without a catalog.
        token_pass_facts: ?token_pass.TeamChange = null,
        /// AI Gateway did not answer: fx switches and warns. The HTTP
        /// status, or 0 when there was no connection
        /// (`tests/tla/team_readiness/TeamPick.tla` PassingNeverRefused).
        unanswered_status: ?u16 = null,
    },

    fn deinit(self: *TeamCatalogValidation, alloc: std.mem.Allocator) void {
        switch (self.*) {
            .accepted => |accepted| if (accepted.model) |owned| alloc.free(owned),
            .rejected => {},
        }
        self.* = undefined;
    }
};

/// Why the person cannot use `team`, and what to do next.
/// The caller owns the returned text.
fn teamRefusalText(alloc: std.mem.Allocator, team: login_flow.Team) std.mem.Allocator.Error![]u8 {
    // The team's name and slug come from Vercel.
    const prefix = "{f} ({f}) cannot use AI Gateway: ";
    const name = text_utils.terminalSafe(team.name);
    const slug = text_utils.terminalSafe(team.slug);
    return switch (team.state) {
        .refused => |refused| switch (refused.reason) {
            .no_access => alloc.print(prefix ++ "this login has no access to the team (HTTP {d}). Choose another team, or ask a team owner for access.", .{ name, slug, refused.http_status }),
            .login_not_accepted_here => alloc.print(prefix ++ "AI Gateway did not accept this login for the team (HTTP {d}). Choose another team, or ask a team owner for access.", .{ name, slug, refused.http_status }),
            .no_models => alloc.print(prefix ++ "AI Gateway lists no models for the team. Choose another team.", .{ name, slug }),
            .refused => if (refused.http_status == 0)
                alloc.print(prefix ++ "this login cannot authorize the team. Choose another team.", .{ name, slug })
            else
                alloc.print(prefix ++ "AI Gateway refused the team (HTTP {d}). Choose another team.", .{ name, slug, refused.http_status }),
        },
        .usable, .unchecked, .busy, .needs_team_sign_in => alloc.print(prefix ++ "AI Gateway did not accept the team.", .{ name, slug }),
    };
}

/// The sentences a switch notice ends with when the provider, the team, or
/// both stay as they were. `failedSwitchText` names what stays.
const provider_unchanged_sentence = "The current provider is unchanged.";
const team_unchanged_sentence = "The current team is unchanged.";
const team_and_provider_unchanged_sentence = "The current team and provider are unchanged.";

/// What a provider or team switch that failed or was refused leaves in use,
/// which its notice names.
const SwitchKept = enum {
    /// A provider switch failed: the provider stays.
    provider,
    /// A team change failed: the team stays.
    team,
    /// A team choice that would also have switched the provider failed:
    /// both stay, and the notice names the provider.
    team_and_provider,
};

/// The notice `body` of a failed switch, naming what fx still uses there:
/// `kept_name`, the provider or the team as `kept` says. The closing
/// sentence that calls it unchanged gives way to "Still using <name>.", and
/// a notice without that sentence gets "Still using <name>." added. For
/// `team_and_provider` the team keeps its own sentence. Null, so the notice
/// keeps its words, when fx knows no name. The name is written
/// terminal-safe. The caller owns the result.
fn failedSwitchText(
    alloc: std.mem.Allocator,
    body: []const u8,
    kept: SwitchKept,
    kept_name: ?[]const u8,
) std.mem.Allocator.Error!?[]u8 {
    const name = kept_name orelse return null;
    if (name.len == 0) return null;
    const safe_name = text_utils.terminalSafe(name);
    const unchanged: []const u8 = switch (kept) {
        .provider => provider_unchanged_sentence,
        .team => team_unchanged_sentence,
        .team_and_provider => team_and_provider_unchanged_sentence,
    };
    if (!std.mem.endsWith(u8, body, unchanged)) return try alloc.print("{s} Still using {f}.", .{ body, safe_name });
    const stays: []const u8 = if (kept == .team_and_provider) team_unchanged_sentence ++ " " else "";
    return try alloc.print("{s}{s}Still using {f}.", .{ body[0 .. body.len - unchanged.len], stays, safe_name });
}

test "a failed switch's notice names what fx still uses, and keeps its own words when it knows no name" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { body: []const u8, kept: SwitchKept, name: ?[]const u8, want: []const u8 }{
        .{ .body = "Provider preparation cancelled. The current provider is unchanged.", .kept = .provider, .name = "Vercel AI Gateway", .want = "Provider preparation cancelled. Still using Vercel AI Gateway." },
        .{ .body = "Team change cancelled. The current team is unchanged.", .kept = .team, .name = "Acme Inc", .want = "Team change cancelled. Still using Acme Inc." },
        .{ .body = "AI Gateway did not answer for Labs (HTTP 503), so fx did not switch to AI Gateway. Try again in a moment. The current team and provider are unchanged.", .kept = .team_and_provider, .name = "Codex subscription", .want = "AI Gateway did not answer for Labs (HTTP 503), so fx did not switch to AI Gateway. Try again in a moment. The current team is unchanged. Still using Codex subscription." },
        // A notice with no closing sentence gets the name added.
        .{ .body = "Codex subscription: Credential refresh is temporarily unavailable. Retry shortly.", .kept = .provider, .name = "Vercel AI Gateway", .want = "Codex subscription: Credential refresh is temporarily unavailable. Retry shortly. Still using Vercel AI Gateway." },
        .{ .body = "Labs (labs) cannot use AI Gateway: AI Gateway lists no models for the team. Choose another team.", .kept = .team, .name = "acme", .want = "Labs (labs) cannot use AI Gateway: AI Gateway lists no models for the team. Choose another team. Still using acme." },
        // With no name the notice keeps its words.
        .{ .body = "Team change cancelled. The current team is unchanged.", .kept = .team, .name = null, .want = "Team change cancelled. The current team is unchanged." },
        .{ .body = "Team change cancelled. The current team is unchanged.", .kept = .team, .name = "", .want = "Team change cancelled. The current team is unchanged." },
        .{ .body = "AI Gateway did not answer for Labs (HTTP 503), so fx did not switch to AI Gateway. Try again in a moment. The current team and provider are unchanged.", .kept = .team_and_provider, .name = null, .want = "AI Gateway did not answer for Labs (HTTP 503), so fx did not switch to AI Gateway. Try again in a moment. The current team and provider are unchanged." },
        .{ .body = "Codex subscription: Credential refresh is temporarily unavailable. Retry shortly.", .kept = .provider, .name = null, .want = "Codex subscription: Credential refresh is temporarily unavailable. Retry shortly." },
        // A name from outside fx never brings an escape sequence to the screen.
        .{ .body = "Could not change the Vercel team. The current team is unchanged.", .kept = .team, .name = "evil\x1b[31mred", .want = "Could not change the Vercel team. Still using evil\\x1b[31mred." },
    };
    for (cases) |case| {
        const named = try failedSwitchText(alloc, case.body, case.kept, case.name);
        defer if (named) |text| alloc.free(text);
        try std.testing.expectEqualStrings(case.want, named orelse case.body);
        // A notice that keeps its words is never copied.
        try std.testing.expectEqual(std.mem.eql(u8, case.want, case.body), named == null);
    }
}

/// Why a provider switch stopped at the target's model list, and what to do
/// next. `post_oauth` says a subscription sign-in just finished. The caller
/// owns the returned text.
fn providerCatalogFailureText(
    alloc: std.mem.Allocator,
    target: model_provider.ProviderId,
    post_oauth: bool,
    failure: model_catalog.Failure,
    source: ?credentials.Source,
) std.mem.Allocator.Error![]u8 {
    const reason = try catalog_failure_text.reason(alloc, target, failure, .{ .surface = .tui, .source = source });
    defer alloc.free(reason);
    const lead = if (post_oauth and failure.category != .cancellation) "Subscription sign-in completed, but " else "";
    return alloc.print("{s}{s} The current provider is unchanged.", .{ lead, reason });
}

test "a provider switch that stops at the model list says why, with the HTTP status" {
    const alloc = std.testing.allocator;
    const Case = struct { target: model_provider.ProviderId, post_oauth: bool, failure: model_catalog.Failure, source: ?credentials.Source = null, want: []const u8 };
    const cases = [_]Case{
        .{ .target = .codex, .post_oauth = false, .failure = .{ .category = .gateway_unavailable, .http_status = @fromBackingInt(@intCast(503)) }, .want = "Codex subscription did not answer (HTTP 503), so fx could not load its model list. Try again in a moment. The current provider is unchanged." },
        .{ .target = .grok, .post_oauth = false, .failure = .{ .category = .rate_limited, .http_status = @fromBackingInt(@intCast(429)) }, .want = "Grok subscription is busy (HTTP 429), so fx could not load its model list. Try again in a moment. The current provider is unchanged." },
        .{ .target = .gateway, .post_oauth = false, .failure = .{ .category = .authentication, .http_status = @fromBackingInt(@intCast(401)) }, .want = "Vercel AI Gateway did not accept the sign-in for its model list (HTTP 401). Sign in again with /login, then switch again. The current provider is unchanged." },
        .{ .target = .codex, .post_oauth = true, .failure = .{ .category = .malformed_response, .http_status = @fromBackingInt(@intCast(200)) }, .want = "Subscription sign-in completed, but Codex subscription sent a model list fx could not read (HTTP 200). Try again in a moment. The current provider is unchanged." },
        .{ .target = .gateway, .post_oauth = false, .failure = .{ .category = .http_status, .http_status = @fromBackingInt(@intCast(404)) }, .want = "Vercel AI Gateway refused the model list request (HTTP 404). The current provider is unchanged." },
        .{ .target = .gateway, .post_oauth = false, .failure = .{ .category = .gateway_unavailable }, .want = "Vercel AI Gateway did not answer, so fx could not load its model list. Try again in a moment. The current provider is unchanged." },
        // These two keep the texts fx already shows.
        .{ .target = .gateway, .post_oauth = false, .failure = .{ .category = .transport }, .want = "fx couldn't connect to AI Gateway to load the target provider catalog. Check your network connection or firewall. The current provider is unchanged." },
        .{ .target = .codex, .post_oauth = false, .failure = .{ .category = .cancellation }, .want = "Provider switching was cancelled. The current provider is unchanged." },
        .{ .target = .grok, .post_oauth = false, .failure = .{ .category = .resource_exhausted }, .want = "fx ran out of memory while it loaded the Grok subscription model list. The current provider is unchanged." },
        .{ .target = .google, .post_oauth = false, .failure = .{ .category = .runtime }, .want = "fx could not load the Google model list because of an internal error. The current provider is unchanged." },
        // An API key is not fixed by /login, and a 403 is not fixed by a new sign-in.
        .{ .target = .gateway, .post_oauth = false, .failure = .{ .category = .authentication, .http_status = @fromBackingInt(@intCast(401)) }, .source = .ai_gateway_api_key, .want = "Vercel AI Gateway did not accept the API key for its model list (HTTP 401). Check the API key, then switch again. The current provider is unchanged." },
        .{ .target = .gateway, .post_oauth = false, .failure = .{ .category = .authentication, .http_status = @fromBackingInt(@intCast(403)) }, .source = .fx_login, .want = "Vercel AI Gateway refused access to its model list (HTTP 403). Check that this account or team can use Vercel AI Gateway, then switch again. The current provider is unchanged." },
        .{ .target = .codex, .post_oauth = true, .failure = .{ .category = .cancellation }, .want = "Provider switching was cancelled. The current provider is unchanged." },
    };
    for (cases) |case| {
        const body = try providerCatalogFailureText(alloc, case.target, case.post_oauth, case.failure, case.source);
        defer alloc.free(body);
        try std.testing.expectEqualStrings(case.want, body);
    }
}

/// The notice for a team picked from the list: kept when the login already
/// uses it, else changed to. The caller owns the returned text.
fn teamChoiceText(alloc: std.mem.Allocator, team: login_flow.Team, in_use: bool) std.mem.Allocator.Error![]u8 {
    const name = text_utils.terminalSafe(team.name);
    const slug = text_utils.terminalSafe(team.slug);
    if (in_use) return alloc.print("Using Vercel team {f} ({f}).", .{ name, slug });
    return alloc.print("Changed Vercel team to {f} ({f}).", .{ name, slug });
}

/// What the person does while a team sign-in waits for the browser.
/// The caller owns the returned text.
fn teamSignInStartText(alloc: std.mem.Allocator, team: login_flow.Team) std.mem.Allocator.Error![]u8 {
    const saml = switch (team.state) {
        .needs_team_sign_in => |needs| needs.saml,
        .usable, .unchecked, .refused, .busy => false,
    };
    const name = text_utils.terminalSafe(team.name);
    const slug = text_utils.terminalSafe(team.slug);
    if (saml) {
        return alloc.print("{f} ({f}) uses SAML single sign-on. Sign in with SSO on the Vercel page, then approve fx. The current team stays until then; Esc cancels.", .{ name, slug });
    }
    return alloc.print("{f} ({f}) needs you to sign in to it again. Sign in on the Vercel page, then approve fx. The current team stays until then; Esc cancels.", .{ name, slug });
}

/// Why a finished team sign-in kept the old login. `with_new_login` is the
/// team as the new login sees it, or null when its list does not have the
/// team. The caller owns the returned text.
fn teamSignInKeptText(
    alloc: std.mem.Allocator,
    target: login_flow.Team,
    with_new_login: ?login_flow.Team,
) std.mem.Allocator.Error![]u8 {
    const team = with_new_login orelse return alloc.print(
        "The sign-in finished, but that Vercel account has no team {f} ({f}). Sign in with the account that belongs to the team. The current team is unchanged.",
        .{ text_utils.terminalSafe(target.name), text_utils.terminalSafe(target.slug) },
    );
    switch (team.state) {
        .needs_team_sign_in => |needs| return alloc.print(
            "The sign-in finished, but Vercel still limits {f} ({f}) for this login. Ask a team owner to check your {s}access. The current team is unchanged.",
            .{ text_utils.terminalSafe(team.name), text_utils.terminalSafe(team.slug), if (needs.saml) "SAML " else "" },
        ),
        .refused => {
            const refusal = try teamRefusalText(alloc, team);
            defer alloc.free(refusal);
            return alloc.print("{s} The current team is unchanged.", .{refusal});
        },
        .usable, .unchecked, .busy => return alloc.print("The sign-in finished, but fx kept the current team.", .{}),
    }
}

/// The teams the old login could use and the new one cannot, or null when
/// there are none (`team_readiness.lostWithNewLoginTruncated`). When
/// `skip_missing` is true (truncated new team list), teams absent from
/// `new_teams` are not reported as lost. The caller owns the returned text.
fn teamsLostText(
    alloc: std.mem.Allocator,
    old_teams: []const login_flow.Team,
    new_teams: []const login_flow.Team,
    skip_missing: bool,
) std.mem.Allocator.Error!?[]u8 {
    var text: std.Io.Writer.Allocating = .init(alloc);
    defer text.deinit();
    var lost: usize = 0;
    for (old_teams) |old| {
        const now = teamWithId(new_teams, old.id);
        if (!team_readiness.lostWithNewLoginTruncated(old.state, if (now) |team| team.state else null, skip_missing)) continue;
        const mark = if (now) |team| team_readiness.rowMark(team.state) else "not in the team list";
        // The team's name and slug come from Vercel.
        text.writer.print("{s}{f} ({f}): {s}", .{ if (lost == 0) "" else "; ", text_utils.terminalSafe(old.name), text_utils.terminalSafe(old.slug), mark }) catch return error.OutOfMemory;
        lost += 1;
    }
    if (lost == 0) return null;
    return try alloc.print("With the new login, fx cannot use {s} as before: {s}.", .{ if (lost == 1) "this team" else "these teams", text.written() });
}

fn teamWithId(teams: []const login_flow.Team, id: []const u8) ?login_flow.Team {
    for (teams) |team| {
        if (std.mem.eql(u8, team.id, id)) return team;
    }
    return null;
}

const login_refused_everywhere_text = "AI Gateway did not accept this fx login for any team (HTTP 401). Run /login to sign in again.";

/// The notice for a team list where no team can serve and no sign-in can
/// help, with one line for each team, or null when a team can serve or
/// needs a sign-in. The caller owns the returned text.
fn noUsableTeamText(alloc: std.mem.Allocator, teams: []const login_flow.Team) std.mem.Allocator.Error!?[]u8 {
    // Every asked team refused the login itself: a new sign-in is the fix,
    // also for the teams that need their own sign-in.
    if (team_readiness.loginRefusedEverywhere(teams)) return try alloc.dupe(u8, login_refused_everywhere_text);
    if (teams.len == 0) return null;
    for (teams) |team| switch (team.state) {
        .refused => {},
        .usable, .unchecked, .busy, .needs_team_sign_in => return null,
    };
    var text: std.Io.Writer.Allocating = .init(alloc);
    defer text.deinit();
    text.writer.writeAll("None of your Vercel teams can use AI Gateway with this login.") catch return error.OutOfMemory;
    for (teams) |team| {
        const refused = team.state.refused;
        text.writer.print("\n{f}: {s}", .{ text_utils.terminalSafe(team.name), team_readiness.rowMark(team.state) }) catch return error.OutOfMemory;
        switch (refused.reason) {
            .no_access, .refused => if (refused.http_status != 0) text.writer.print(" (HTTP {d})", .{refused.http_status}) catch return error.OutOfMemory,
            // The mark already names the status, or there is none to name.
            .login_not_accepted_here, .no_models => {},
        }
    }
    return try text.toOwnedSlice();
}

fn testTeam(id: []const u8, slug: []const u8, name: []const u8, state: team_readiness.State) login_flow.Team {
    return .{ .id = @constCast(id), .slug = @constCast(slug), .name = @constCast(name), .state = state };
}

const test_sso: team_readiness.State = .{ .needs_team_sign_in = .{ .saml = true } };

test "a team sign-in says what to do in the browser, and that the current team stays until then" {
    const alloc = std.testing.allocator;
    const saml = try teamSignInStartText(alloc, testTeam("team_p", "internal-playground", "Internal Playground", test_sso));
    defer alloc.free(saml);
    try std.testing.expectEqualStrings("Internal Playground (internal-playground) uses SAML single sign-on. Sign in with SSO on the Vercel page, then approve fx. The current team stays until then; Esc cancels.", saml);
    const other = try teamSignInStartText(alloc, testTeam("team_m", "mfa", "MFA", .{ .needs_team_sign_in = .{ .saml = false } }));
    defer alloc.free(other);
    try std.testing.expectEqualStrings("MFA (mfa) needs you to sign in to it again. Sign in on the Vercel page, then approve fx. The current team stays until then; Esc cancels.", other);
}

test "team notices draw escapes in a team's name and slug as text" {
    const alloc = std.testing.allocator;
    // Vercel sends both; each has ESC, BEL, a C1 CSI, or a BiDi override.
    const name = "Labs\x1b]0;t\x07\u{009b}31m";
    const slug = "labs\u{202e}x";
    const shown_name = "Labs\\x1b]0;t\\x07\\u{009b}31m";
    const shown_slug = "labs\\u{202e}x";
    const refusals = [_]team_readiness.State{
        .{ .refused = .{ .reason = .no_access, .http_status = 403 } },
        .{ .refused = .{ .reason = .login_not_accepted_here, .http_status = 401 } },
        .{ .refused = .{ .reason = .no_models, .http_status = 0 } },
        .{ .refused = .{ .reason = .refused, .http_status = 500 } },
        .usable,
    };
    var texts: std.ArrayList([]u8) = .empty;
    defer {
        for (texts.items) |text| alloc.free(text);
        texts.deinit(alloc);
    }
    for (refusals) |state| try texts.append(alloc, try teamRefusalText(alloc, testTeam("team_l", slug, name, state)));
    try texts.append(alloc, try teamSignInStartText(alloc, testTeam("team_l", slug, name, test_sso)));
    try texts.append(alloc, try teamSignInStartText(alloc, testTeam("team_l", slug, name, .{ .needs_team_sign_in = .{ .saml = false } })));
    const target = testTeam("team_l", slug, name, test_sso);
    try texts.append(alloc, try teamSignInKeptText(alloc, target, null));
    try texts.append(alloc, try teamSignInKeptText(alloc, target, target));
    try texts.append(alloc, try teamChoiceText(alloc, target, true));
    try texts.append(alloc, try teamChoiceText(alloc, target, false));
    // A team the old login could use and the new one cannot find.
    try texts.append(alloc, (try teamsLostText(alloc, &.{testTeam("team_l", slug, name, .usable)}, &.{}, false)).?);
    for (texts.items) |text| {
        try std.testing.expect(std.mem.find(u8, text, shown_name ++ " (" ++ shown_slug ++ ")") != null);
        try std.testing.expect(std.mem.findScalar(u8, text, 0x1b) == null);
        try std.testing.expect(std.mem.findScalar(u8, text, 0x07) == null);
        try std.testing.expect(std.mem.find(u8, text, "\u{009b}") == null);
        try std.testing.expect(std.mem.find(u8, text, "\u{202e}") == null);
    }
    // The list of teams that cannot use AI Gateway names each by its name.
    const none = (try noUsableTeamText(alloc, &.{testTeam("team_l", slug, name, refusals[0])})).?;
    defer alloc.free(none);
    try std.testing.expect(std.mem.find(u8, none, "\n" ++ shown_name ++ ": no access (HTTP 403)") != null);
    try std.testing.expect(std.mem.findScalar(u8, none, 0x1b) == null);
}

test "a team sign-in that kept the old login says why, and that the team is unchanged" {
    const alloc = std.testing.allocator;
    const target = testTeam("team_p", "internal-playground", "Internal Playground", test_sso);
    const cases = [_]struct { now: ?login_flow.Team, want: []const u8 }{
        .{ .now = target, .want = "The sign-in finished, but Vercel still limits Internal Playground (internal-playground) for this login. Ask a team owner to check your SAML access. The current team is unchanged." },
        .{ .now = testTeam("team_p", "internal-playground", "Internal Playground", .{ .refused = .{ .reason = .no_access, .http_status = 403 } }), .want = "Internal Playground (internal-playground) cannot use AI Gateway: this login has no access to the team (HTTP 403). Choose another team, or ask a team owner for access. The current team is unchanged." },
        .{ .now = null, .want = "The sign-in finished, but that Vercel account has no team Internal Playground (internal-playground). Sign in with the account that belongs to the team. The current team is unchanged." },
    };
    for (cases) |case| {
        const body = try teamSignInKeptText(alloc, target, case.now);
        defer alloc.free(body);
        try std.testing.expectEqualStrings(case.want, body);
    }
}

test "a team sign-in names each team the old login could use and the new one cannot" {
    const alloc = std.testing.allocator;
    const old = [_]login_flow.Team{
        testTeam("team_labs", "vercel-labs", "Vercel Labs", .usable),
        testTeam("team_fe", "field-team", "Field Team", .usable),
        testTeam("team_me", "personal-team", "Personal Team", .usable),
        testTeam("team_p", "internal-playground", "Internal Playground", test_sso),
    };
    // Dec 3: Vercel Labs became limited and Field Eng left the list.
    const new = [_]login_flow.Team{
        testTeam("team_labs", "vercel-labs", "Vercel Labs", test_sso),
        testTeam("team_me", "personal-team", "Personal Team", .usable),
        testTeam("team_p", "internal-playground", "Internal Playground", .usable),
    };
    const lost = (try teamsLostText(alloc, &old, &new, false)).?;
    defer alloc.free(lost);
    try std.testing.expectEqualStrings("With the new login, fx cannot use these teams as before: Vercel Labs (vercel-labs): needs SSO sign-in; Field Team (field-team): not in the team list.", lost);
    const lost_truncated = (try teamsLostText(alloc, &old, &new, true)).?;
    defer alloc.free(lost_truncated);
    try std.testing.expectEqualStrings("With the new login, fx cannot use this team as before: Vercel Labs (vercel-labs): needs SSO sign-in.", lost_truncated);
    try std.testing.expectEqual(@as(?[]u8, null), try teamsLostText(alloc, new[1..], new[1..], false));
}

test "a loaded team list says when no team can serve and no sign-in can help" {
    const alloc = std.testing.allocator;
    const refused_401: team_readiness.State = .{ .refused = .{ .reason = .login_not_accepted_here, .http_status = 401 } };
    const login_refused = (try noUsableTeamText(alloc, &.{ testTeam("a", "a", "A", refused_401), testTeam("p", "p", "P", test_sso) })).?;
    defer alloc.free(login_refused);
    try std.testing.expectEqualStrings(login_refused_everywhere_text, login_refused);

    const none = (try noUsableTeamText(alloc, &.{
        testTeam("s", "saved", "Saved Team", .{ .refused = .{ .reason = .no_access, .http_status = 403 } }),
        testTeam("n", "next", "Next Team", .{ .refused = .{ .reason = .no_models, .http_status = 200 } }),
    })).?;
    defer alloc.free(none);
    try std.testing.expectEqualStrings("None of your Vercel teams can use AI Gateway with this login.\nSaved Team: no access (HTTP 403)\nNext Team: no models", none);

    // A team that serves, may serve, or needs a sign-in means no notice.
    for ([_]team_readiness.State{ .usable, .unchecked, .{ .busy = .{ .http_status = 503 } }, test_sso }) |state| {
        try std.testing.expectEqual(@as(?[]u8, null), try noUsableTeamText(alloc, &.{ testTeam("s", "s", "S", .{ .refused = .{ .reason = .no_access, .http_status = 403 } }), testTeam("o", "o", "O", state) }));
    }
    try std.testing.expectEqual(@as(?[]u8, null), try noUsableTeamText(alloc, &.{}));
}

pub const PendingPromptCredentialReadiness = union(enum) {
    /// Not ready yet: the prompt waits, and the activity row says for what.
    pending: wait.Name,
    current,
    rejected,
};

const min_refresh_backoff_ms: i64 = 5_000;
const max_prompt_refreshes: u8 = 3;

/// Pure backoff and attempt-cap decision for background prompt credential
/// refreshes so rotating short-TTL tokens cannot spin-loop forever (`F-021`,
/// `J-23`, `RULES.md` R1.5, R2.3, R3.3).
const PromptRefreshThrottle = struct {
    attempts: u8 = 0,
    last_attempt_ms: ?i64 = null,

    pub const Decision = enum {
        allow,
        backoff,
        exhausted,
    };

    pub fn check(self: PromptRefreshThrottle, now_ms: i64) Decision {
        if (self.attempts >= max_prompt_refreshes) return .exhausted;
        if (self.last_attempt_ms) |last_ms| {
            if (now_ms >= last_ms and now_ms - last_ms < min_refresh_backoff_ms) return .backoff;
        }
        return .allow;
    }

    pub fn recordAttempt(self: *PromptRefreshThrottle, now_ms: i64) void {
        self.attempts +|= 1;
        self.last_attempt_ms = now_ms;
    }

    pub fn reset(self: *PromptRefreshThrottle) void {
        self.attempts = 0;
        self.last_attempt_ms = null;
    }
};

const PromptRefreshThrottleTable = struct {
    const max_slots: usize = 32;
    const Slot = struct {
        key: usize = 0,
        turn_id: u64 = 0,
        throttle: PromptRefreshThrottle = .{},
        used: bool = false,
    };

    mutex: std.Io.Mutex = .init,
    slots: [max_slots]Slot = @splat(.{}),
    next_evict: usize = 0,

    fn check(self: *PromptRefreshThrottleTable, key: usize, turn_id: u64, now_ms: i64) PromptRefreshThrottle.Decision {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (&self.slots) |*slot| {
            if (!slot.used or slot.key != key) continue;
            if (slot.turn_id != turn_id) {
                slot.turn_id = turn_id;
                slot.throttle.reset();
                return .allow;
            }
            return slot.throttle.check(now_ms);
        }
        return .allow;
    }

    fn recordAttempt(self: *PromptRefreshThrottleTable, key: usize, turn_id: u64, now_ms: i64) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var free_index: ?usize = null;
        for (&self.slots, 0..) |*slot, idx| {
            if (slot.used and slot.key == key) {
                if (slot.turn_id != turn_id) {
                    slot.turn_id = turn_id;
                    slot.throttle.reset();
                }
                slot.throttle.recordAttempt(now_ms);
                return;
            }
            if (!slot.used and free_index == null) free_index = idx;
        }
        const target = free_index orelse blk: {
            const evicted = self.next_evict;
            self.next_evict = (self.next_evict + 1) % max_slots;
            break :blk evicted;
        };
        self.slots[target] = .{
            .key = key,
            .turn_id = turn_id,
            .used = true,
        };
        self.slots[target].throttle.recordAttempt(now_ms);
    }

    fn reset(self: *PromptRefreshThrottleTable, key: usize) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (&self.slots) |*slot| {
            if (slot.used and slot.key == key) {
                slot.* = .{};
            }
        }
    }
};

var prompt_refresh_throttles: PromptRefreshThrottleTable = .{};

/// Final persisted/live outcome of a team selection commit so every UI notice
/// reflects the actual post-commit state (`F-013`, `J-13`).
const TeamCommitOutcome = enum {
    kept_previous,
    committed_and_activated,
    committed_model_save_failed,
    committed_reload_failed,
};

fn stripTeamUnchangedSentence(body: []const u8) []const u8 {
    if (std.mem.endsWith(u8, body, " " ++ team_unchanged_sentence)) {
        return body[0 .. body.len - team_unchanged_sentence.len - 1];
    }
    if (std.mem.endsWith(u8, body, team_unchanged_sentence)) {
        return body[0 .. body.len - team_unchanged_sentence.len];
    }
    return body;
}

/// The credential `app.auth` holds now, as a waiting prompt's check reads it.
const HeldCredential = struct {
    source: ?credentials.Source,
    /// The configured connection it was resolved for (`AuthRuntime.configuredCredentialFor`), or null.
    configured_for: ?model_provider.ProviderId = null,
    account_id: ?[]const u8 = null,
    team_id: ?[]const u8 = null,
    expected_source_name: ?[]const u8 = null,
    expected_account_id: ?[]const u8 = null,
    expected_team_id: ?[]const u8 = null,
};

/// Whether a waiting prompt's passed credential check still holds while `app.auth` holds `held`. The worker gets
/// that credential when the prompt is queued, and since the check another agent's check can have chosen one for
/// another provider, or a source choice or a credential adoption on screen can have replaced it, so it must still
/// serve the prompt's own `provider` (R4.8). Every configured connection's credential has the source
/// `.configured`, so a configured check also needs the credential to be the one resolved for this connection, and
/// it holds only on screen: a tick off screen clears it, and the check runs again when the agent shows. When the
/// waiting prompt records an admitted source, account, or team, any drift or disappearance also fails the check.
fn credentialCheckHolds(provider: model_provider.ProviderId, held: HeldCredential, view: submission_state.PromptView) bool {
    if (!model_provider.authorizesCredential(provider, held.source)) return false;
    if (held.expected_source_name) |expected_name| {
        const actual = held.source orelse return false;
        if (!std.mem.eql(u8, expected_name, @tagName(actual))) return false;
    }
    if (held.expected_account_id) |expected| {
        const actual = held.account_id orelse return false;
        if (!std.mem.eql(u8, expected, actual)) return false;
    }
    if (held.expected_team_id) |expected| {
        const actual = held.team_id orelse return false;
        if (!std.mem.eql(u8, expected, actual)) return false;
    }
    if (provider != .configured) return true;
    if (view == .off_screen) return false;
    if (held.source == .host_managed) return true;
    const resolved_for = held.configured_for orelse return false;
    return resolved_for.eql(provider);
}

test "a configured prompt's credential check on screen holds only while the credential is its own connection's" {
    const connection: model_provider.ProviderId = .{ .configured = .{ .len = 0 } };
    var other: model_provider.ProviderId = .{ .configured = .{ .len = 1 } };
    other.configured.bytes[0] = 'b';
    // A source choice or `/auth` Automatic on the same screen replaced the credential under the waiting prompt.
    try std.testing.expect(!credentialCheckHolds(connection, .{ .source = null }, .on_screen));
    try std.testing.expect(!credentialCheckHolds(connection, .{ .source = .ai_gateway_api_key }, .on_screen));
    // Another configured connection's credential has the same source.
    try std.testing.expect(!credentialCheckHolds(connection, .{ .source = .configured, .configured_for = other }, .on_screen));
    try std.testing.expect(!credentialCheckHolds(connection, .{ .source = .configured }, .on_screen));
    try std.testing.expect(credentialCheckHolds(connection, .{ .source = .configured, .configured_for = connection }, .on_screen));
    try std.testing.expect(credentialCheckHolds(connection, .{ .source = .host_managed }, .on_screen));
    try std.testing.expect(!credentialCheckHolds(connection, .{ .source = .host_managed }, .off_screen));
}

test "a waiting prompt's credential check holds only while the credential serves its provider" {
    try std.testing.expect(credentialCheckHolds(.gateway, .{ .source = .fx_login }, .on_screen));
    try std.testing.expect(credentialCheckHolds(.gateway, .{ .source = .ai_gateway_api_key }, .off_screen));
    try std.testing.expect(!credentialCheckHolds(.gateway, .{ .source = .chatgpt_subscription }, .off_screen));
    try std.testing.expect(!credentialCheckHolds(.gateway, .{ .source = null }, .on_screen));
    try std.testing.expect(credentialCheckHolds(.codex, .{ .source = .chatgpt_subscription }, .off_screen));
    try std.testing.expect(!credentialCheckHolds(.codex, .{ .source = .ai_gateway_api_key }, .on_screen));
    const connection: model_provider.ProviderId = .{ .configured = .{ .len = 0 } };
    const own: HeldCredential = .{ .source = .configured, .configured_for = connection };
    try std.testing.expect(credentialCheckHolds(connection, own, .on_screen));
    try std.testing.expect(!credentialCheckHolds(connection, own, .off_screen));
    try std.testing.expect(!credentialCheckHolds(connection, .{ .source = .host_managed }, .off_screen));
}

pub fn Runtime(comptime App: type) type {
    return struct {
        const AppAgent = if (@hasField(App, "main_agent")) @FieldType(App, "main_agent") else struct {};
        fn compactionOwnsCredentialFeedback(_: *const App, agent: *const AppAgent) bool {
            return if (comptime agents.hasAgentField(App, "submission")) agent.submission.compaction_pending else false;
        }

        /// `credentialCheckHolds` for `agent`'s waiting prompt and the credential `app.auth` holds now.
        pub fn waitingPromptCredentialHolds(app: *App, agent: *AppAgent, view: submission_state.PromptView) bool {
            const expected_source_name: ?[]const u8 = if (comptime agents.hasAgentField(App, "submission")) blk: {
                const Pending = @typeInfo(@FieldType(@FieldType(AppAgent, "submission"), "pending")).optional.child;
                if (comptime !@hasField(Pending, "admitted_source_name")) break :blk null;
                break :blk if (agent.submission.pending) |pending| pending.admitted_source_name else null;
            } else null;
            const expected_account_id: ?[]const u8 = if (comptime agents.hasAgentField(App, "submission")) blk: {
                const Pending = @typeInfo(@FieldType(@FieldType(AppAgent, "submission"), "pending")).optional.child;
                if (comptime !@hasField(Pending, "admitted_account_id")) break :blk null;
                break :blk if (agent.submission.pending) |pending| pending.admitted_account_id else null;
            } else null;
            const expected_team_id: ?[]const u8 = if (comptime agents.hasAgentField(App, "submission")) blk: {
                const Pending = @typeInfo(@FieldType(@FieldType(AppAgent, "submission"), "pending")).optional.child;
                if (comptime !@hasField(Pending, "admitted_team_id")) break :blk null;
                break :blk if (agent.submission.pending) |pending| pending.admitted_team_id else null;
            } else null;
            const held: HeldCredential = .{
                .source = app.auth.credentialSource(),
                .configured_for = if (comptime @hasDecl(@TypeOf(app.auth), "configuredCredentialFor")) app.auth.configuredCredentialFor() else null,
                .account_id = if (comptime @hasDecl(@TypeOf(app.auth), "accountId")) app.auth.accountId() else null,
                .team_id = if (comptime @hasDecl(@TypeOf(app.auth), "gatewayTeam")) app.auth.gatewayTeam() else null,
                .expected_source_name = expected_source_name,
                .expected_account_id = expected_account_id,
                .expected_team_id = expected_team_id,
            };
            return credentialCheckHolds(provider_runtime.providerOf(app, agent), held, view);
        }

        fn ensurePromptCredential(app: *App, agent: *AppAgent) !bool {
            if (comptime @hasField(App, "provider_selection")) {
                if (app.provider_selection.model_requests_blocked) {
                    try writeAuthNotice(app, .{
                        .topic = "auth",
                        .tone = .@"error",
                        .body = "Repair profile settings and restart fx before sending a message.",
                    });
                    return false;
                }
            }
            if (try rejectPendingPreparation(app)) return false;
            if (comptime provider_runtime.supported(App) and
                @hasDecl(@TypeOf(app.auth), "selectForProvider"))
            {
                const provider = provider_runtime.providerOf(app, agent);
                if (provider == .configured or !model_provider.authorizesCredential(provider, app.auth.credentialSource())) {
                    const selection = selectProviderCredential(app, provider) catch |err| {
                        if (err == error.OutOfMemory) return err;
                        debug_trace.logf("auth", "prompt credential preference load failed err={s}", .{@errorName(err)});
                        if (compactionOwnsCredentialFeedback(app, agent)) return false;
                        try writeAuthNotice(app, .{
                            .topic = "auth",
                            .tone = .@"error",
                            .body = "Could not load authentication settings. Check user settings, then press enter to retry.",
                        });
                        return false;
                    };
                    switch (selection) {
                        .selected => {
                            invalidateVault(app, app.auth.credentialSource(), .switched);
                            applyCredentialChange(app, true);
                        },
                        .unchanged => {},
                        .failed => |failure| return recoverCredentialFailure(app, agent, failure.source, failure.err),
                        .missing => return missingPromptCredential(app, agent, provider),
                    }
                }
            }
            if (app.auth.credentialSource() != null) return true;
            return missingPromptCredential(app, agent, .gateway);
        }

        fn authRouteBinding(app: *App) ?*oauth_session.RouteBinding {
            if (comptime @hasDecl(@TypeOf(app.auth), "routeBinding")) return app.auth.routeBinding();
            return null;
        }

        fn selectProviderCredential(app: *App, provider: model_provider.ProviderId) !auth_runtime.ProviderCredentialSelection {
            if (hostManagesAuth(app)) return .unchanged;
            var preferred: ?credentials.Source = null;
            if ((provider == .gateway or provider == .google) and !host_target.is_wasm) {
                var settings = try config_runtime.loadMergedSettings(app.alloc, app.workspace_root);
                defer settings.deinit(app.alloc);
                preferred = config_runtime.credentialSourceForProvider(settings, provider);
            }
            const current = app.auth.credentialSource();
            const effective_preferred = credentials.effectivePreferred(provider, preferred);
            const endpoint_override = provider == .gateway and gateway_endpoint.isSet();
            if (provider != .configured and !endpoint_override and
                model_provider.authorizesCredential(provider, current) and
                (effective_preferred == null or current == effective_preferred))
            {
                return .unchanged;
            }
            return app.auth.selectForProvider(app.alloc, provider, preferred);
        }

        pub fn restoreSessionCredential(app: *App, previous_provider: model_provider.ProviderId) !void {
            // Hydration can run before App.init returns, so it must not start background tasks.
            const provider = provider_runtime.provider(app);
            const provider_changed = !previous_provider.same_authority(provider);
            if (provider_changed) {
                app.auth.cancelPromptCredentialRefresh();
                app.model_cache.resetForProviderChange();
                app_agents_runtime.Runtime(App).cancelAllCacheWarmers(app, "provider");
            }
            if (comptime host_target.is_wasm) return;
            if (hostManagesAuth(app)) return;
            const selection = selectProviderCredential(app, provider) catch |err| {
                if (err == error.OutOfMemory) return err;
                debug_trace.logf("auth", "resumed credential preference load failed err={s}", .{@errorName(err)});
                try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .@"error",
                    .body = "Could not load authentication settings for the resumed session. Check user settings and retry.",
                }, true);
                app.shell.render_requests.request(.footer);
                return;
            };
            switch (selection) {
                .selected => {
                    app.model_cache.reset();
                    app_agents_runtime.Runtime(App).cancelAllCacheWarmers(app, "credential_selected");
                },
                .unchanged => {},
                .missing => try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .warning,
                    .body = switch (provider) {
                        .gateway => credentials.missing_interactive_credential_message,
                        .codex => credentials.missing_chatgpt_interactive_credential_message,
                        .grok => credentials.missing_grok_interactive_credential_message,
                        .google => credentials.missingGoogleInteractiveMessage(app.alloc),
                        .configured => profile_paths.displayText("Configured provider authentication is unavailable. Check the connection's auth in ~/.fx/settings.json."),
                    },
                }, true),
                .failed => |failure| {
                    debug_trace.logf("auth", "resumed credential unavailable source={t} err={s}", .{ failure.source, @errorName(failure.err) });
                    const body = try credentialFailureText(app.alloc, failure);
                    defer app.alloc.free(body);
                    try app.writeDomainNotice(.{ .topic = "auth", .tone = .@"error", .body = body }, true);
                },
            }
            app.shell.render_requests.request(.footer);
        }

        fn missingPromptCredential(app: *App, agent: *AppAgent, provider: model_provider.ProviderId) !bool {
            if (provider != .gateway) {
                if (compactionOwnsCredentialFeedback(app, agent)) return false;
                try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .warning,
                    .body = if (provider == .configured)
                        profile_paths.displayText("Configured provider authentication is unavailable. Check the connection's auth in ~/.fx/settings.json.")
                    else if (provider == .google)
                        credentials.missingGoogleInteractiveMessage(app.alloc)
                    else if (provider == .grok)
                        credentials.missing_grok_interactive_credential_message
                    else
                        credentials.missing_chatgpt_interactive_credential_message,
                }, true);
                app.shell.render_requests.request(.footer);
                return false;
            }

            const auth_view = app.auth.view();
            if (auth_view.onboarding_skipped) {
                if (compactionOwnsCredentialFeedback(app, agent)) return false;
                try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .@"error",
                    .body = credentials.missing_interactive_credential_message,
                }, true);
            } else if (!app.auth.pickerView().active) {
                try app.auth.refreshSourceInventory(app.alloc);
                app.auth.openOnboardingPicker(app.alloc);
            }
            app.shell.render_requests.request(.footer);
            return false;
        }

        pub fn runLoginCommand(app: *App, agent: *AppAgent) !void {
            if (hostManagesAuth(app)) {
                try writeAuthNotice(app, .{ .topic = "auth", .tone = .neutral, .body = credentials.host_managed_auth_message });
                return;
            }
            if (comptime !oauthAuthEnabled(App)) {
                try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .warning,
                    .body = "Authentication is supplied by the embedding SDK for this WASM session. Configure an API key or auth provider through createFxTerminal().",
                }, true);
                return;
            }
            if (comptime host_target.is_wasm) {
                _ = try beginSignIn(app, agent, false);
                return;
            }
            try writeGatewayEndpointNote(app, gateway_endpoint.inUseNote());
            try beginProviderPickerInventoryRefresh(app, agent, .provider_picker_login);
        }

        pub fn runLogoutCommand(app: *App, agent: *AppAgent, target: []const u8) !void {
            // A sign-out counts even when it leaves the credential in use as
            // it was, such as one of fx on a local connection.
            noteProviderChoice(app);
            if (try rejectPendingPreparation(app)) return;
            if (try rejectFinishingSignInRefresh(app)) return;
            if (hostManagesAuth(app)) {
                try writeAuthNotice(app, .{ .topic = "auth", .tone = .neutral, .body = credentials.host_managed_auth_message });
                return;
            }
            if (comptime !oauthAuthEnabled(App)) {
                try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .warning,
                    .body = "Authentication is owned by the embedding SDK for this WASM session.",
                }, true);
                return;
            }
            const logout_args = parseLogoutCommandArgs(app.alloc, target) catch |err| {
                try writeAuthNotice(app, .{
                    .topic = "",
                    .tone = .warning,
                    .body = switch (err) {
                        error.DisconnectNeedsGoogle => "/logout: --disconnect works only with google",
                        else => "usage: /" ++ builtin_commands.logout_usage,
                    },
                });
                return;
            };
            const requested_provider = logout_args.provider;
            try app.flushBeforeBlockingExternalWork();
            const selected_provider: model_provider.ProviderId = if (comptime provider_runtime.supported(App))
                provider_runtime.providerOf(app, agent)
            else
                .gateway;
            const active_provider: model_provider.ProviderId = if (comptime provider_runtime.supported(App))
                provider_runtime.activeProviderOf(app, agent)
            else
                .gateway;
            const provider_inventory = if (comptime @hasDecl(@TypeOf(app.auth), "pickerView")) inventory: {
                try app.auth.refreshSourceInventory(app.alloc);
                break :inventory app.auth.pickerView().available_sources;
            } else @as(auth_runtime.SourceSet, .empty);
            const logout_provider = auth_transition.decideLogoutProvider(.{
                .requested = requested_provider,
                .selected = selected_provider,
                .active_source = app.auth.credentialSource(),
                .available_sources = provider_inventory,
            });
            if (logout_provider == .gateway) try writeGatewayEndpointNote(app, gateway_endpoint.logoutNote());
            if (logout_args.disconnect and logout_provider != .google) {
                try writeAuthNotice(app, .{
                    .topic = "",
                    .tone = .warning,
                    .body = "/logout: --disconnect works only with google",
                });
                return;
            }
            // A sign-out of the selected provider changes the credential a waiting prompt would use.
            if (logout_provider.eql(selected_provider) and try refuseCredentialChange(app, agent, .sign_out)) return;
            const guard_active_work = logout_provider != .gateway;
            // A non-gateway sign-out must wait while another agent's turn on that
            // provider is active. Check before cancelling a parked `.awaiting_auth`
            // prompt so a refused sign-out never discards it. Gateway sign-out stays
            // allowed during active turns so mid-turn `/logout` proceeds and stops
            // cache warming (`tests/e2e/tui-cache-warming-stop.test.ts`).
            if (guard_active_work and otherAgentActiveOnProvider(app, agent, logout_provider)) {
                try writeAuthNotice(app, .{ .topic = "auth", .tone = .warning, .body = sign_out_busy_message });
                return;
            }
            const hold_turn_start = guard_active_work and (logout_provider.eql(selected_provider) or logout_provider.eql(active_provider));
            // A parked `.awaiting_auth` prompt holds the turn-start gate itself; release
            // it once the worker is otherwise idle so `/logout` can proceed.
            if (logout_provider.eql(selected_provider) and promptAwaitsSignIn(agent) and !agent.stream.active and agent.worker.queuedPromptCount() == 0) {
                cancelPromptRetryAfterAuth(app, agent);
            }
            if (hold_turn_start and (agent.stream.active or !agent.worker.tryHoldTurnStart())) {
                try writeAuthNotice(app, .{ .topic = "auth", .tone = .warning, .body = sign_out_busy_message });
                return;
            }
            defer if (hold_turn_start) agent.worker.releaseTurnStartHold();
            // Re-check after acquiring the turn-start hold in case another agent
            // started a turn on the same provider concurrently.
            if (guard_active_work and otherAgentActiveOnProvider(app, agent, logout_provider)) {
                try writeAuthNotice(app, .{ .topic = "auth", .tone = .warning, .body = sign_out_busy_message });
                return;
            }
            if (logout_provider == .google) return logoutGoogleWithOptions(app, agent, logout_args.disconnect);
            if (logout_provider == .grok) return logoutGrok(app, agent);
            if (logout_provider == .codex) return logoutCodex(app, agent);
            return logoutFxLogin(app);
        }

        fn logoutGoogle(app: *App, agent: *AppAgent) !void {
            return logoutGoogleWithOptions(app, agent, false);
        }

        fn logoutGoogleWithOptions(app: *App, agent: *AppAgent, disconnect: bool) !void {
            if (disconnect) {
                const local = google_oauth.disconnectLocally(std.heap.c_allocator, null) catch {
                    try writeAuthNotice(app, .{
                        .topic = "auth",
                        .tone = .@"error",
                        .body = "Could not durably remove saved Google session. The current source is unchanged.",
                    });
                    return;
                };
                var revocation: ?auth_runtime.RemoteRevocation = if (local.refresh_token) |token| .{ .google = token } else null;
                defer if (revocation) |pending| releaseRemoteRevocation(pending, local.kept);
                var key_delete_failed = false;
                const key_deleted = gemini_api_key.delete(app.alloc) catch blk: {
                    key_delete_failed = true;
                    break :blk false;
                };
                const changed = if (comptime @hasDecl(@TypeOf(app.auth), "reconcileAfterGoogleLogout"))
                    try app.auth.reconcileAfterGoogleLogout(app.alloc)
                else
                    false;
                applyLogoutChange(app, local.local_deleted or key_deleted, changed, if (local.local_deleted) .google_subscription else .gemini_api_key);
                if (key_deleted) {
                    try writeAuthNotice(app, .{ .topic = "auth", .tone = .neutral, .body = "Signed out of Google." });
                }
                const others_saved = google_oauth.savedWithoutActive(app.alloc);
                if (local.local_deleted) {
                    try writeAuthNotice(app, .{
                        .topic = "auth",
                        .tone = .neutral,
                        .body = "Signed out on this device. Disconnecting your Google Account...",
                    });
                }
                if (others_saved) {
                    try writeAuthNotice(app, .{ .topic = "auth", .tone = .neutral, .body = credentials.google_others_saved_interactive_message });
                } else if (!local.local_deleted and !key_deleted and !key_delete_failed) {
                    try writeAuthNotice(app, .{
                        .topic = "auth",
                        .tone = .neutral,
                        .body = "No Google Account session found.",
                    });
                }
                try reconcileSubscriptionLogout(app, agent, .google);
                try startRemoteRevocation(app, &revocation, local.kept);
                if (key_delete_failed) {
                    try writeAuthNotice(app, .{
                        .topic = "auth",
                        .tone = .@"error",
                        .body = if (local.local_deleted or changed)
                            "Could not durably remove saved Gemini API key."
                        else
                            "Could not durably remove saved Gemini API key. The current source is unchanged.",
                    });
                }
                return;
            }

            const plan_deleted = google_oauth.signOutOnDevice(app.alloc, null) catch {
                try writeAuthNotice(app, .{
                    .topic = "auth",
                    .tone = .@"error",
                    .body = "Could not durably remove saved Google session. The current source is unchanged.",
                });
                return;
            };
            var key_delete_failed = false;
            const key_deleted = gemini_api_key.delete(app.alloc) catch blk: {
                key_delete_failed = true;
                break :blk false;
            };
            const changed = if (comptime @hasDecl(@TypeOf(app.auth), "reconcileAfterGoogleLogout"))
                try app.auth.reconcileAfterGoogleLogout(app.alloc)
            else
                false;
            applyLogoutChange(app, plan_deleted or key_deleted, changed, if (plan_deleted) .google_subscription else .gemini_api_key);
            if (plan_deleted) {
                try writeAuthNotice(app, .{
                    .topic = "auth",
                    .tone = .neutral,
                    .body = "Signed out of Google AI Ultra plan on this device.",
                });
            }
            if (key_deleted) {
                try writeAuthNotice(app, .{
                    .topic = "auth",
                    .tone = .neutral,
                    .body = "Signed out of Google.",
                });
            }
            // No account becomes active after a sign-out; the person picks one.
            const others_saved = google_oauth.savedWithoutActive(app.alloc);
            if (others_saved) {
                try writeAuthNotice(app, .{ .topic = "auth", .tone = .neutral, .body = credentials.google_others_saved_interactive_message });
            }
            if (!plan_deleted and !key_deleted and !key_delete_failed and !others_saved) {
                try writeAuthNotice(app, .{
                    .topic = "auth",
                    .tone = .neutral,
                    .body = "No Google API key found.",
                });
            }
            try reconcileSubscriptionLogout(app, agent, .google);
            if (key_delete_failed) {
                try writeAuthNotice(app, .{
                    .topic = "auth",
                    .tone = .@"error",
                    .body = if (plan_deleted or changed)
                        "Could not durably remove saved Gemini API key."
                    else
                        "Could not durably remove saved Gemini API key. The current source is unchanged.",
                });
            }
        }

        /// Signs out of Codex locally, then revokes its refresh token at
        /// OpenAI in the background.
        fn logoutCodex(app: *App, agent: *AppAgent) !void {
            const local = chatgpt_oauth.logoutLocally(std.heap.c_allocator) catch {
                try writeAuthNotice(app, .{
                    .topic = "auth",
                    .tone = .@"error",
                    .body = "Could not durably sign out of Codex. The current source is unchanged.",
                });
                return;
            };
            var revocation: ?auth_runtime.RemoteRevocation = if (local.refresh_token) |token| .{ .codex = token } else null;
            defer if (revocation) |pending| releaseRemoteRevocation(pending, local.kept);
            const outcome = local.result;
            const changed = if (comptime @hasDecl(@TypeOf(app.auth), "reconcileAfterChatGptLogout"))
                try app.auth.reconcileAfterChatGptLogout(app.alloc)
            else
                false;
            applyLogoutChange(app, outcome.deletion != .missing, changed, .chatgpt_subscription);
            try writeAuthNotice(app, switch (outcome.deletion) {
                .deleted => .{ .topic = "auth", .tone = .neutral, .body = "Signed out of Codex." },
                .missing => .{ .topic = "auth", .tone = .neutral, .body = "No Codex login session found." },
                .deleted_not_durable => .{ .topic = "auth", .tone = .warning, .body = "Signed out of Codex, but could not confirm the profile directory update." },
            });
            if (outcome.revocation_failed) {
                try writeRemoteRevocationWarning(app, .chatgpt_subscription, false);
            }
            try reconcileSubscriptionLogout(app, agent, .codex);
            try startRemoteRevocation(app, &revocation, local.kept);
        }

        /// Signs out of Grok locally, then revokes its refresh token at the
        /// issuer in the background.
        fn logoutGrok(app: *App, agent: *AppAgent) !void {
            const local = grok_oauth.logoutLocally(std.heap.c_allocator) catch {
                try writeAuthNotice(app, .{
                    .topic = "auth",
                    .tone = .@"error",
                    .body = "Could not durably sign out of Grok. The current source is unchanged.",
                });
                return;
            };
            var revocation: ?auth_runtime.RemoteRevocation = if (local.refresh_token) |token| .{ .grok = token } else null;
            defer if (revocation) |pending| releaseRemoteRevocation(pending, local.kept);
            const outcome = local.result;
            const changed = if (comptime @hasDecl(@TypeOf(app.auth), "reconcileAfterGrokLogout"))
                try app.auth.reconcileAfterGrokLogout(app.alloc)
            else
                false;
            applyLogoutChange(app, outcome.deletion != .missing, changed, .grok_subscription);
            try writeAuthNotice(app, switch (outcome.deletion) {
                .deleted => .{ .topic = "auth", .tone = .neutral, .body = "Signed out of Grok." },
                .missing => .{ .topic = "auth", .tone = .neutral, .body = "No Grok login session found." },
                .deleted_not_durable => .{ .topic = "auth", .tone = .warning, .body = "Signed out of Grok, but could not confirm the profile directory update." },
            });
            if (outcome.revocation_failed) {
                try writeRemoteRevocationWarning(app, .grok_subscription, false);
            }
            try reconcileSubscriptionLogout(app, agent, .grok);
            try startRemoteRevocation(app, &revocation, local.kept);
        }

        /// Signs out of fx login locally, then revokes the session at the
        /// issuer in the background.
        fn logoutFxLogin(app: *App) !void {
            const local = login_flow.logoutLocallyDeferringTokenPassForgetWith(std.heap.c_allocator, authRouteBinding(app)) catch |err| switch (err) {
                error.SessionDeleteFailed => {
                    try writeAuthNotice(app, .{
                        .topic = "auth",
                        .tone = .@"error",
                        .body = "Could not complete fx logout. The current source is unchanged.",
                    });
                    return;
                },
            };
            if (local.result.session_deleted) if (local.session) |gone| {
                token_pass_runtime.Runtime(App).forgetSignedOut(app, gone.account_id, gone.team_id orelse gone.team_slug);
            };
            var revocation: ?auth_runtime.RemoteRevocation = if (local.session) |session| .{ .fx_login = session } else null;
            defer if (revocation) |pending| releaseRemoteRevocation(pending, local.kept);
            try applyLogoutResult(app, local.result);
            try startRemoteRevocation(app, &revocation, local.kept);
        }

        /// The local sign-out is already done. Revoking the session at its
        /// issuer can take seconds, so it runs off the input loop, and a
        /// failure is reported when `collectRemoteRevocationFacts` sees it.
        /// Takes `pending`, leaving null so the caller's release skips it.
        /// `kept` is this fx's lease on its tokens, kept to revoke later, or
        /// null when they are not kept.
        fn startRemoteRevocation(app: *App, pending: *?auth_runtime.RemoteRevocation, kept: ?pending_revocation.Lease) !void {
            var revocation = pending.* orelse return;
            pending.* = null;
            if (comptime !@hasDecl(@TypeOf(app.auth), "beginRemoteRevocation")) {
                revocation.abandon(kept);
                return;
            }
            const source = revocation.source();
            if (!app.auth.beginRemoteRevocation(revocation, kept)) {
                try writeRemoteRevocationWarning(app, source, kept != null);
            }
        }

        /// Frees a revocation that /logout prepared but could not start
        /// because a later step failed, and gives back `kept`, this fx's
        /// lease on its kept tokens, so a retry sends them while the TUI
        /// stays open.
        fn releaseRemoteRevocation(revocation: auth_runtime.RemoteRevocation, kept: ?pending_revocation.Lease) void {
            debug_trace.logf("auth", "remote revocation dropped reason=logout_error source={t}", .{revocation.source()});
            var owned = revocation;
            owned.abandon(kept);
        }

        /// Reports a remote revocation that finished with a failure, or confirms
        /// Google Account disconnection. Also warns once about kept sign-outs
        /// that the start retry found dropped before fx could revoke them.
        pub fn collectRemoteRevocationFacts(app: *App) !void {
            while (app.auth.takeRemoteRevocation()) |outcome| {
                // A cancelled sign-in's revocation; the trace has it.
                if (outcome.quiet) continue;
                if (outcome.failed) {
                    try writeRemoteRevocationWarning(app, outcome.source, outcome.retry_kept);
                } else if (outcome.source == .google_subscription) {
                    try writeAuthNotice(app, .{
                        .topic = "auth",
                        .tone = .neutral,
                        .body = "Disconnected your Google Account.",
                    });
                }
            }
            const dropped = app.auth.takeKeptSignOutsDropped();
            if (dropped != 0) try writeDroppedKeptSignOutsWarning(app, dropped);
        }

        fn writeDroppedKeptSignOutsWarning(app: *App, dropped: u32) !void {
            const notice: pending_revocation.DroppedNotice = .{ .count = dropped };
            const body = try app.alloc.print("{f}", .{notice});
            defer app.alloc.free(body);
            try writeAuthNotice(app, .{ .topic = "auth", .tone = .warning, .body = body });
        }

        /// `retry_kept` says whether the tokens are kept, so fx revokes them
        /// later (`pending_revocation`).
        fn writeRemoteRevocationWarning(app: *App, source: credentials.Source, retry_kept: bool) !void {
            const grok = "The local Grok session was removed, but remote revocation could not be confirmed.";
            const codex = "The local Codex session was removed, but remote revocation could not be confirmed.";
            const google_base = "The local Google session was removed, but remote revocation could not be confirmed.";
            const google_connections = " You can also remove fx at " ++ google_oauth.connections_url ++ ".";
            const retry_later = " " ++ pending_revocation.retry_later ++ ".";
            try writeAuthNotice(app, .{
                .topic = "auth",
                .tone = .warning,
                .body = switch (source) {
                    .grok_subscription => if (retry_kept) grok ++ retry_later else grok,
                    .chatgpt_subscription => if (retry_kept) codex ++ retry_later else codex,
                    .google_subscription => if (retry_kept)
                        google_base ++ retry_later ++ google_connections
                    else
                        google_base ++ google_connections,
                    else => if (retry_kept) login_flow.remote_revocation_retry_warning else login_flow.remote_revocation_warning,
                },
            });
        }

        fn reconcileSubscriptionLogout(app: *App, agent: *AppAgent, removed: model_provider.ProviderId) !void {
            const selected = provider_runtime.providerOf(app, agent);
            if (!selected.eql(removed)) return;
            const candidates = auth_transition.logoutFallbackProviders(.{
                .requested = removed,
                .selected = selected,
                .active_source = app.auth.credentialSource(),
                .available_sources = app.auth.pickerView().available_sources,
            });
            if (candidates[0]) |target| {
                try startProviderSwitch(app, agent, target, false, .manual, candidates[1], null);
                return;
            }
            try app.writeDomainNotice(.{
                .topic = "provider",
                .tone = .warning,
                .body = "No connected provider is available. Use /provider to sign in.",
            }, true);
        }

        pub fn runProviderCommand(app: *App, agent: *AppAgent) !void {
            if (comptime !runtime_profile.allows(App, .native_auth)) {
                try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .warning,
                    .body = "API key setup is unavailable in this WASM session.",
                }, true);
                return;
            }
            try writeGatewayEndpointNote(app, gateway_endpoint.inUseNote());
            try beginProviderPickerInventoryRefresh(app, agent, .provider_picker_command);
        }

        /// The gateway endpoint's note, as an auth notice, when there is one.
        fn writeGatewayEndpointNote(app: *App, note: ?[]const u8) !void {
            const text = note orelse return;
            try writeAuthNotice(app, .{ .topic = "auth", .tone = .neutral, .body = text });
        }

        pub fn openSetupHub(app: *App) !void {
            if (hostManagesAuth(app)) {
                try writeAuthNotice(app, .{ .topic = "auth", .tone = .neutral, .body = credentials.host_managed_auth_message });
                return;
            }
            if (comptime !runtime_profile.allows(App, .native_auth)) {
                try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .warning,
                    .body = "API key setup is unavailable in this WASM session.",
                }, true);
                return;
            }
            switch (app.auth.beginSourceInventoryRefresh(app.alloc, .{
                .provider = provider_runtime.provider(app),
            })) {
                .started => {},
                .busy => try writeAuthNotice(app, .{
                    .topic = "auth",
                    .tone = .warning,
                    .body = "Authentication inventory refresh is already in progress.",
                }),
                .failed => try writeAuthNotice(app, .{
                    .topic = "auth",
                    .tone = .@"error",
                    .body = "Authentication sources could not be checked. The picker remains closed.",
                }),
            }
        }

        /// Reports blocked provider interaction without changing the composer.
        pub fn reject_provider_picker_if_busy(app: *App, agent: *AppAgent) !bool {
            return rejectBusyProviderWork(app, providerWorkBusy(app, agent));
        }

        /// Says that work holds the provider when `busy`, without changing
        /// the composer. Returns `busy`.
        fn rejectBusyProviderWork(app: *App, busy: bool) !bool {
            if (!busy) return false;
            try status_note.showOn(app, .{
                .topic = "provider",
                .tone = .neutral,
                .body = provider_busy_message,
            });
            app.shell.render_requests.request(.footer);
            return true;
        }

        /// Whether `agent`'s active or queued work holds its provider and
        /// credential, so the person's `/provider` choices wait for it. A
        /// request that waits for the person's answer, or for the sign-in fx
        /// opened, has nothing in flight; it reads the new choice when it
        /// continues.
        fn providerWorkBusy(app: *App, agent: *AppAgent) bool {
            const turn_busy = turnBlocksProviderSwitch(app, agent) and !requestWaitsForSignIn(app, agent);
            return auth_transition.provider_work_busy(turn_busy, agent.worker.queuedPromptCount());
        }

        /// Whether `agent`'s work holds the AI Gateway team, so a team choice
        /// waits for it. A request that waits for the person's answer on AI
        /// Gateway, a subagent's too, renews its login with the team, as the
        /// sign-in before the choice did (`renewsOwnAnswerWait`), so only
        /// queued prompts hold it then.
        fn teamChoiceBusy(app: *App, agent: *AppAgent) bool {
            if (!renewsOwnAnswerWait(app, agent, .gateway)) return providerWorkBusy(app, agent);
            return auth_transition.provider_work_busy(false, agent.worker.queuedPromptCount());
        }

        fn beginProviderPickerInventoryRefresh(
            app: *App,
            agent: *AppAgent,
            destination: auth_runtime.InventoryRefreshDestination,
        ) !void {
            if (try reject_provider_picker_if_busy(app, agent)) return;
            const prefix = switch (destination) {
                .provider_picker_login => picker_state.login_prefix,
                .provider_picker_command => picker_state.provider_prefix,
                .auth_picker => unreachable,
            };
            var prepared = try app.input_runtime.textReplacementState().prepare(app.alloc, prefix);
            defer prepared.deinit(app.alloc);
            switch (app.auth.beginSourceInventoryRefresh(app.alloc, .{
                .provider = provider_runtime.providerOf(app, agent),
                .destination = destination,
            })) {
                .started => {
                    app.input_runtime.textReplacementState().commit(app.alloc, &prepared);
                    app.shell.render_requests.request(.footer);
                },
                .busy => try writeAuthNotice(app, .{
                    .topic = "auth",
                    .tone = .warning,
                    .body = "Authentication inventory refresh is already in progress.",
                }),
                .failed => try writeAuthNotice(app, .{
                    .topic = "auth",
                    .tone = .@"error",
                    .body = "Authentication sources could not be checked. The picker remains closed.",
                }),
            }
        }

        /// Explains a launch credential that could not be loaded, once the
        /// launch lookup has settled without an active source.
        pub fn writeStartupCredentialFailure(
            app: *App,
            provider: model_provider.ProviderId,
            load_failure: ?credentials.LoadFailure,
        ) !void {
            const auth_view = app.auth.view();
            const load_error: anyerror = if (load_failure) |failure|
                failure.err
            else if (auth_view.stored_key_status == .unavailable or auth_view.fx_login_status == .unavailable)
                error.CredentialStorageUnavailable
            else
                return;
            if (auth_view.active_source != null) return;
            const body = try auth_runtime.preparationFailureText(app.alloc, provider, load_error);
            defer app.alloc.free(body);
            try app.writeDomainNotice(.{
                .topic = "auth",
                .tone = .warning,
                .body = body,
            }, true);
        }

        /// Emits the ambient environment-variable preemption notice when an
        /// unpinned env var preempted another available Gateway credential (`PCQ-2`).
        pub fn writeEnvPreemptedNotice(app: *App, notice: ?[]const u8) !void {
            const body = notice orelse return;
            try app.writeDomainNotice(.{
                .topic = "auth",
                .tone = .warning,
                .body = body,
            }, true);
        }

        pub fn startupCredentialPending(app: *const App) bool {
            if (comptime !@hasDecl(@TypeOf(app.auth), "startupCredentialPending")) return false;
            return app.auth.startupCredentialPending();
        }

        /// Probes the launch source inventory once the first frame is on screen.
        pub fn collectDeferredStartupInventory(app: *App) void {
            if (comptime !@hasDecl(@TypeOf(app.auth), "takeDeferredStartupSourceInventory")) return;
            if (app.shell.render_requests.hasReason(.first_frame)) return;
            if (!app.auth.takeDeferredStartupSourceInventory()) return;
            app.auth.refreshSourceInventory(app.alloc) catch |err| {
                debug_trace.logf("auth", "startup source inventory refresh failed err={s}", .{@errorName(err)});
            };
            app.shell.render_requests.request(.footer);
        }

        /// Settles the launch credential that was resolved after the first
        /// frame, in the order the blocking launch path settles it before
        /// its first frame: adoption, status, inventory, onboarding, notice.
        pub fn collectStartupCredentialFacts(app: *App) !void {
            if (comptime !@hasDecl(@TypeOf(app.auth), "takeStartupCredentialLoad")) return;
            var outcome = app.auth.takeStartupCredentialLoad() orelse return;
            defer outcome.deinit();
            // A sign-out or switch during the deferred launch lookup advances the
            // vault epoch, so the stale load must not resurrect a signed-out login.
            if (startupVaultEpochChanged(app)) {
                debug_trace.logf("auth", "startup credential dropped reason=vault_epoch_changed", .{});
                app.shell.render_requests.request(.footer);
                return;
            }
            // The blocking path aborts launch on these errors; only allocation
            // failure can reach here for a Keychain-backed Gateway lookup.
            const resolution = switch (outcome) {
                .failed => |err| return err,
                .resolved => |*resolution| resolution,
            };

            var adopted = false;
            if (resolution.credential) |*credential| {
                if (app.auth.credentialSource()) |selected| {
                    debug_trace.logf("auth", "startup credential dropped source={t} reason=selected_during_load selected={t}", .{ credential.source, selected });
                } else {
                    var owned = try credential.clone(app.alloc);
                    defer owned.deinit(app.alloc);
                    adopted = app.auth.adoptCredential(app.alloc, &owned);
                }
            }
            app.auth.recordStartupStatus(
                resolution.stored_key_status,
                resolution.fx_login_status,
                resolution.failure,
                app.auth.view().onboarding_skipped,
            );
            app.auth.refreshSourceInventory(app.alloc) catch |err| {
                debug_trace.logf("auth", "startup source inventory refresh failed err={s}", .{@errorName(err)});
            };
            const auth_view = app.auth.view();
            if (auth_view.active_source == null and !auth_view.onboarding_skipped and !app.auth.pickerView().active) {
                app.auth.openOnboardingPicker(app.alloc);
            }
            const provider = if (comptime provider_runtime.supported(App)) provider_runtime.provider(app) else .gateway;
            try writeStartupCredentialFailure(app, provider, resolution.failure);
            if (adopted) {
                try writeEnvPreemptedNotice(app, resolution.env_preempted_notice);
            }

            // Model cache warmup waited for this credential (see startModelCacheWarmup).
            if (adopted) {
                applyCredentialChange(app, true);
            } else if (comptime @hasDecl(App, "startModelCacheWarmup")) {
                app.startModelCacheWarmup();
            }
            // Before the first frame commits, its own hook starts the prewarm.
            if (adopted and !app.shell.render_requests.hasReason(.first_frame)) {
                startPromptCredentialPrewarm(app);
            }
            debug_trace.logf("auth", "startup credential settled adopted={} source={?t}", .{ adopted, auth_view.active_source });
            app.shell.render_requests.request(.footer);
        }

        pub fn collectSourceInventoryFacts(app: *App, agent: *AppAgent) !void {
            const result = app.auth.takeSourceInventoryRefresh() orelse return;
            switch (result) {
                .ready => |action| {
                    if (action.destination != .auth_picker and try reject_provider_picker_if_busy(app, agent)) {
                        debug_trace.logf("auth", "provider picker publication dropped destination={t} reason=work_in_progress", .{action.destination});
                        if (comptime @hasField(App, "input_runtime")) {
                            if (app.input_runtime.picker.activeProviderCommand(&app.input_runtime.edit_state) != null) {
                                app.input_runtime.picker.dismissInlinePicker(&app.input_runtime.edit_state, .provider);
                            }
                        }
                        return;
                    }
                    var unavailable = app.auth.pickerView().unavailable_sources.iterator();
                    while (unavailable.next()) |source| {
                        const body = try app.alloc.print(
                            "{s} is unavailable. Check the saved credential or choose another option.",
                            .{credentials.sourceLabel(source)},
                        );
                        defer app.alloc.free(body);
                        try writeAuthNotice(app, .{ .topic = "auth", .tone = .warning, .body = body });
                    }
                    switch (action.destination) {
                        .auth_picker => app.auth.openPickerForProvider(app.alloc, action.provider),
                        .provider_picker_login, .provider_picker_command => {},
                    }
                    app.shell.render_requests.request(.footer);
                },
                .failed => |action| {
                    if (comptime @hasField(App, "input_runtime")) {
                        if (action.destination != .auth_picker and
                            app.input_runtime.picker.activeProviderCommand(&app.input_runtime.edit_state) != null)
                        {
                            app.input_runtime.picker.dismissInlinePicker(&app.input_runtime.edit_state, .provider);
                        }
                    }
                    try writeAuthNotice(app, .{
                        .topic = "auth",
                        .tone = .@"error",
                        .body = "Authentication sources could not be checked. The picker was not opened with stale data.",
                    });
                },
            }
        }

        fn applyLogoutResult(app: *App, result: login_flow.LogoutResult) !void {
            // Logging out is an explicit rejection of that credential, so a
            // remembered pointer to it would silently reactivate on next login.
            // Clear only when the session was actually deleted, and never wipe a
            // non-fx-login source; this also clears `credential_source` (including
            // the current workspace override) when `/logout vercel` runs while
            // another provider is active (`F-018a`, `F-018b`).
            if (comptime !host_target.is_wasm) {
                if (result.session_deleted) {
                    const workspace_root: ?[]const u8 = if (comptime @hasField(App, "workspace_root")) app.workspace_root else null;
                    if (workspace_root != null or config_runtime.savedGatewayCredentialSource(app.alloc) == .fx_login) {
                        const cleared = config_runtime.clearSavedGatewayFxLoginSourceForWorkspace(app.alloc, workspace_root) catch |err| blk: {
                            debug_trace.logf("auth", "gateway fx_login credential source not cleared err={s}", .{@errorName(err)});
                            break :blk false;
                        };
                        if (cleared) debug_trace.logf("auth", "credential choice cleared", .{});
                    }
                }
            }
            const was_fx_login = app.auth.credentialSource() == .fx_login;
            errdefer if (result.session_deleted) app_agents_runtime.Runtime(App).cancelAllCacheWarmers(app, "logout");
            const reconciled = try app.auth.reconcileAfterFxLoginLogout(app.alloc);
            // PCQ-6: stay signed out after `/logout`; never auto-activate a
            // fallback credential such as `stored_key`.
            var stayed_signed_out = false;
            if (was_fx_login and app.auth.credentialSource() != null) {
                if (comptime @hasDecl(@TypeOf(app.auth), "clearCredential")) {
                    app.auth.clearCredential(app.alloc);
                    stayed_signed_out = true;
                }
            }
            const changed = reconciled or stayed_signed_out;
            if (!changed and result.session_deleted) {
                app_agents_runtime.Runtime(App).cancelAllCacheWarmers(app, "logout");
            }
            applyLogoutChange(app, result.session_deleted, changed, .fx_login);
            try writeAuthNotice(app, if (result.local_durability_failed)
                .{
                    .topic = "auth",
                    .tone = .warning,
                    .body = "Could not confirm durable fx logout. The active source was recalculated.",
                }
            else if (result.session_deleted)
                .{
                    .topic = "auth",
                    .tone = .neutral,
                    .body = "Signed out of fx.",
                }
            else
                .{
                    .topic = "auth",
                    .tone = .neutral,
                    .body = "No fx login session found.",
                });
            if (result.remote_revocation_failed) {
                try writeAuthNotice(app, .{
                    .topic = "auth",
                    .tone = .warning,
                    .body = login_flow.remote_revocation_warning,
                });
            }
            if (credentials.remainingGatewayEnvWarning()) |warning| {
                try writeAuthNotice(app, .{
                    .topic = "auth",
                    .tone = .warning,
                    .body = warning,
                });
            }
        }

        pub fn applyPickerChoice(app: *App, agent: *AppAgent, choice: auth_runtime.Choice) !void {
            noteProviderChoice(app);
            if (try rejectPendingPreparation(app)) return;
            if (comptime !oauthAuthEnabled(App)) {
                try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .warning,
                    .body = "Browser authentication is supplied by the embedding SDK.",
                }, true);
                return;
            }
            switch (choice) {
                .provider => |provider| try switchProvider(app, agent, provider, true, .manual),
                .source => |source| _ = try applySourceChoice(app, agent, source),
                .action => |action| switch (action) {
                    .connections => unreachable,
                    .login => _ = try beginSignIn(app, agent, true),
                    .chatgpt_login => _ = try beginChatGptSignIn(app, agent),
                    .grok_login => _ = try beginGrokSignIn(app, agent),
                    .google_login => _ = try beginGoogleSignIn(app, agent),
                    .gemini_api_key => {
                        if (comptime !runtime_profile.allows(App, .native_auth)) {
                            try app.writeDomainNotice(.{
                                .topic = "auth",
                                .tone = .warning,
                                .body = "API key setup is unavailable in this WASM session.",
                            }, true);
                            return;
                        }
                        prepareApiKeyInputBoundary(app);
                        app.auth.openGoogleApiKeyPickerFromRoot(app.alloc);
                    },
                    .setup => {
                        if (comptime !runtime_profile.allows(App, .native_auth)) {
                            try app.writeDomainNotice(.{
                                .topic = "auth",
                                .tone = .warning,
                                .body = "API key setup is unavailable in this WASM session.",
                            }, true);
                            return;
                        }
                        prepareApiKeyInputBoundary(app);
                        app.auth.openApiKeyPickerFromRoot(app.alloc);
                    },
                    .change_team => try beginTeamPicker(app),
                    .switch_credential => app.auth.openSwitchCredentialPicker(app.alloc),
                    .switch_provider => app.auth.openProviderPicker(app.alloc, provider_runtime.providerOf(app, agent)),
                    .automatic => try applyAutomaticCredential(app, agent),
                },
                .team => |index| _ = try chooseTeam(app, agent, index),
            }
        }

        pub fn routeAuthPickerByte(app: *App, agent: *AppAgent, byte: u8) !bool {
            if (app.auth.signInEntryActive()) {
                if (pendingSsoAccountMismatch(app) != null) {
                    switch (byte) {
                        'y', 'Y' => try confirmPendingSsoAccountMismatch(app, agent),
                        'n', 'N', 3, 4 => try declinePendingSsoAccountMismatch(app, agent),
                        else => {},
                    }
                    app.shell.render_requests.request(.footer);
                    return true;
                }
                if (byte == '\t') {
                    _ = app.auth.toggleSignInCodeEntry();
                } else if (app.auth.signInCodeEntryActive()) {
                    switch (byte) {
                        3, 4 => try cancelAndPopPickerStage(app, agent),
                        // Only Enter (0x0d) submits; Ctrl+J (0x0a) is
                        // a control byte the entry drops.
                        '\r' => {
                            _ = app.auth.submitSignInCode(app.alloc) catch |err| switch (err) {
                                error.OutOfMemory => return error.OutOfMemory,
                                error.InvalidGoogleCallbackUrl => {
                                    try writeAuthNotice(app, .{
                                        .topic = "auth",
                                        .tone = .warning,
                                        .body = "Paste the full callback URL from your browser (http://127.0.0.1:.../oauth2callback?...).",
                                    });
                                    app.shell.render_requests.request(.footer);
                                    return true;
                                },
                                error.GoogleOAuthStateMismatch => {
                                    try writeAuthNotice(app, .{
                                        .topic = "auth",
                                        .tone = .warning,
                                        .body = "That callback URL is for a different sign-in attempt. Paste the current callback URL or finish in the browser.",
                                    });
                                    app.shell.render_requests.request(.footer);
                                    return true;
                                },
                                else => {
                                    try writeAuthNotice(app, .{
                                        .topic = "auth",
                                        .tone = .warning,
                                        .body = "That sign-in code could not be used. Try pasting it again.",
                                    });
                                    app.shell.render_requests.request(.footer);
                                    return true;
                                },
                            };
                        },
                        8, 127 => _ = app.auth.deleteSignInCodeByte(),
                        else => _ = try app.auth.appendSignInCodeByte(app.alloc, byte),
                    }
                } else {
                    switch (byte) {
                        3, 4 => try cancelAndPopPickerStage(app, agent),
                        '\r' => try openSignInBrowser(app),
                        else => {},
                    }
                }
                app.shell.render_requests.request(.footer);
                return true;
            }
            if (app.auth.teamPickerActive()) {
                const consumed = switch (byte) {
                    8, 127 => app.auth.deleteTeamQueryByte(),
                    else => try app.auth.appendTeamQueryByte(app.alloc, byte),
                };
                if (consumed) {
                    app.shell.render_requests.request(.footer);
                    return true;
                }
            }
            if (!app.auth.apiKeyEntryActive()) return false;
            switch (byte) {
                3, 4 => try cancelAndPopPickerStage(app, agent),
                '\r' => try submitApiKeyEntry(app, agent),
                8, 127 => _ = app.auth.deleteApiKeyByte(),
                else => _ = try app.auth.appendApiKeyByte(app.alloc, byte),
            }
            app.shell.render_requests.request(.footer);
            return true;
        }

        const cancel_while_saving_notice = "Sign-in is already saving; cancel recorded while waiting for save to finish.";

        /// Whether the sign-in or key picker takes `action` as its key. A
        /// paste marker is never its key: the paste is captured whole for the
        /// picker's entry (`pasteCaptureTarget`), so no pasted byte acts as a
        /// key, and a lone end marker is no key at all.
        pub fn routeAuthPickerEscapeAction(app: *App, action: anytype) bool {
            if (!app.auth.signInEntryActive() and !app.auth.apiKeyEntryActive()) return false;
            return switch (action) {
                .escape, .remapped_byte, .paste_start, .paste_end => false,
                else => true,
            };
        }

        /// Handles `Esc` while the sign-in picker is showing: declines a
        /// pending SSO account mismatch, or atomically cancels and records a
        /// deferred cancel with a status note when the sign-in is already
        /// saving or pending settlement. Returns `false` so normal escape
        /// handling closes or steps back the picker otherwise.
        pub fn handleSignInEscape(app: *App, agent: *AppAgent) !bool {
            if (!app.auth.signInEntryActive()) return false;
            if (pendingSsoAccountMismatch(app) != null) {
                try declinePendingSsoAccountMismatch(app, agent);
                return true;
            }
            const outcome = cancelActiveSignIn(app);
            switch (outcome) {
                .saving, .pending_settlement => {
                    try deferCancelWhileSettling(app, outcome);
                    return true;
                },
                .cancelled => {
                    markTeamSignInCancelRequested(app);
                    return false;
                },
                .idle => return false,
            }
        }

        /// Opens the code entry of a sign-in that takes a code, so a paste
        /// that starts now fills it.
        pub fn openCodeEntryForPaste(app: *App) void {
            if (!app.auth.signInEntryActive() or app.auth.signInCodeEntryActive()) return;
            if (app.auth.toggleSignInCodeEntry()) app.shell.render_requests.request(.footer);
        }

        fn cancelActiveSignIn(app: *App) login_flow.CancelOutcome {
            const Auth = @TypeOf(app.auth);
            if (comptime @hasDecl(Auth, "cancelSignInOutcome")) {
                return app.auth.cancelSignInOutcome(app.alloc);
            }
            if (comptime @hasField(Auth, "sign_in_flow")) {
                const Flow = @TypeOf(app.auth.sign_in_flow);
                if (comptime @hasDecl(Flow, "cancelOutcome")) {
                    return app.auth.sign_in_flow.cancelOutcome(app.alloc);
                }
            }
            return if (signInIsSaving(app)) .saving else .idle;
        }

        fn signInIsSaving(app: *App) bool {
            const Auth = @TypeOf(app.auth);
            if (comptime @hasField(Auth, "sign_in_flow")) {
                const Flow = @TypeOf(app.auth.sign_in_flow);
                if (comptime @hasDecl(Flow, "isSaving")) {
                    if (app.auth.sign_in_flow.isSaving()) return true;
                }
            }
            if (comptime @hasDecl(Auth, "pickerView")) {
                return app.auth.pickerView().sign_in.state == .saving;
            }
            return false;
        }

        fn markTeamSignInCancelRequested(app: *App) void {
            const Auth = @TypeOf(app.auth);
            if (comptime @hasField(Auth, "team_sign_in")) {
                if (app.auth.team_sign_in) |*request| {
                    if (comptime @hasField(@TypeOf(request.*), "cancel_requested")) {
                        request.cancel_requested = true;
                    }
                }
            }
        }

        fn deferCancelWhileSettling(app: *App, outcome: login_flow.CancelOutcome) !void {
            markTeamSignInCancelRequested(app);
            debug_trace.logf("auth", "sign-in cancel deferred reason={t}", .{outcome});
            sign_in_trace.record(.team_sso, false, "outcome=cancel_deferred_saving", .{});
            app.shell.render_requests.request(.footer);
            try status_note.showOn(app, .{
                .topic = "auth",
                .tone = .neutral,
                .body = cancel_while_saving_notice,
            });
        }

        fn cancelAndPopPickerStage(app: *App, agent: *AppAgent) !void {
            if (app.auth.signInEntryActive()) {
                const outcome = cancelActiveSignIn(app);
                switch (outcome) {
                    .saving, .pending_settlement => {
                        try deferCancelWhileSettling(app, outcome);
                        return;
                    },
                    .cancelled => markTeamSignInCancelRequested(app),
                    .idle => {},
                }
            }
            const Auth = @TypeOf(app.auth);
            const from_provider_picker = if (comptime @hasDecl(Auth, "pickerView") and @hasDecl(Auth, "signInFromProviderPicker"))
                app.auth.pickerView().stage == .sign_in and app.auth.signInFromProviderPicker()
            else
                false;
            const popped = app.auth.popPickerStage(app.alloc);
            const still_open = if (comptime @hasDecl(Auth, "pickerView"))
                app.auth.pickerView().active
            else
                false;
            if (popped and !from_provider_picker and !still_open) cancelPromptRetryAfterAuth(app, agent);
        }

        pub fn collectSignInFacts(app: *App, agent: *AppAgent) !void {
            if (comptime !oauthAuthEnabled(App)) return;
            const sign_in_source: credentials.Source = if (comptime @hasDecl(@TypeOf(app.auth), "pickerView"))
                app.auth.pickerView().sign_in_source
            else
                .fx_login;
            app.auth.pulseSignIn(app.alloc);
            try openPreparedSignInBrowser(app);
            switch (app.auth.pollSignInTransition(app.alloc)) {
                .none => {},
                .cancelled => {
                    if (takeTeamSignIn(app)) |taken| {
                        var request = taken;
                        defer request.deinit(app.alloc);
                        sign_in_trace.record(.team_sso, false, "outcome=cancelled", .{});
                    }
                    const was_entry_active = app.auth.signInEntryActive();
                    if (was_entry_active) {
                        _ = app.auth.popPickerStage(app.alloc);
                        if (sign_in_source == .google_subscription) {
                            try writeAuthNotice(app, .{
                                .topic = "auth",
                                .tone = .neutral,
                                .body = "Sign-in was canceled.",
                            });
                        }
                    }
                    const still_open = if (comptime @hasDecl(@TypeOf(app.auth), "pickerView"))
                        app.auth.pickerView().active
                    else
                        false;
                    if (was_entry_active and !still_open) cancelPromptRetryAfterAuth(app, agent);
                    app.shell.render_requests.request(.footer);
                },
                .failed => |err| {
                    if (err == error.FxLoginAccountChanged) {
                        if (pendingSsoAccountMismatch(app)) |mismatch| {
                            const msg = try login_flow.formatSsoAccountMismatch(
                                app.alloc,
                                mismatch.expected_account_id,
                                mismatch.actualDisplay(),
                            );
                            defer app.alloc.free(msg);
                            try writeAuthNotice(app, .{
                                .topic = "auth",
                                .tone = .warning,
                                .body = msg,
                                .detail = "Press y to confirm and save, or n / esc to decline.",
                            });
                            app.shell.render_requests.request(.footer);
                            return;
                        }
                    }
                    cancelPromptRetryAfterAuth(app, agent);
                    debug_trace.logf("auth", "login failed source={t} err={s}", .{ sign_in_source, @errorName(err) });
                    if (takeTeamSignIn(app)) |taken| {
                        var request = taken;
                        defer request.deinit(app.alloc);
                        sign_in_trace.record(.team_sso, true, "outcome=failed err={s}", .{@errorName(err)});
                    } else {
                        sign_in_trace.record(.sign_in, true, "outcome=failed source={t} err={s}", .{ sign_in_source, @errorName(err) });
                    }
                    _ = app.auth.popPickerStage(app.alloc);
                    // Requests wait for this sign-in, on screen or hidden, and
                    // their saved login may still work: each tries that login
                    // once now, and one notice says how to try again.
                    if (expiredWhileWaitingNotice(sign_in_source, err)) |body| {
                        if (closeRecoverySignIns(app, agent, sign_in_source)) {
                            try writeAuthNotice(app, .{ .topic = "auth", .tone = .warning, .body = body });
                            return;
                        }
                    }
                    // Release waiting recovery workers on access_denied / authorization
                    // failure so they never stay stuck waiting for a dead sign-in (`F-052`).
                    if (signInDeniedError(sign_in_source, err)) {
                        _ = closeRecoverySignIns(app, agent, sign_in_source);
                    }
                    try writeLoginError(app, sign_in_source, err);
                },
                .succeeded => |completed| {
                    resetPromptRefreshThrottle(app);
                    var owned = completed;
                    defer owned.deinit(app.alloc);
                    switch (owned) {
                        .vercel => |*selection| {
                            if (takeTeamSignIn(app)) |taken| {
                                var request = taken;
                                defer request.deinit(app.alloc);
                                try finishTeamSignIn(app, agent, &request, selection);
                                try emitReplacedSharedCredentialNotice(app);
                                return;
                            }
                            if (selection.teams.items.len == 0 or selection.session == null) {
                                _ = app.auth.popPickerStage(app.alloc);
                                try writeAuthNotice(app, .{
                                    .topic = "auth",
                                    .tone = .@"error",
                                    .body = "Signed in to Vercel, but no Vercel teams could be loaded. The current credential is unchanged.",
                                });
                                cancelPromptRetryAfterAuth(app, agent);
                                return;
                            }
                            try app.auth.refreshSourceInventory(app.alloc);
                            const truncation_warning = selectionTruncationWarning(selection);
                            try writeNoUsableTeamNotice(app, selection.teams.items);
                            app.auth.openSignedInTeamPicker(app.alloc, selection);
                            try emitReplacedSharedCredentialNotice(app);
                            try writeTruncatedTeamsWarning(app, truncation_warning);
                            try writeAuthNotice(app, .{
                                .topic = "auth",
                                .tone = .neutral,
                                .body = "Signed in to Vercel. Choose a team to finish setup.",
                            });
                        },
                        .chatgpt => {
                            try finishSubscriptionSignIn(app, agent, .codex);
                            return;
                        },
                        .grok => {
                            try finishSubscriptionSignIn(app, agent, .grok);
                            return;
                        },
                        .google => |account| {
                            var safe_email = try text_utils.encodeTerminalSafe(app.alloc, account.email, 256);
                            defer safe_email.deinit(app.alloc);
                            try finishGoogleSignIn(app, agent, safe_email.bytes);
                            return;
                        },
                    }
                },
            }
        }

        fn takeTeamSignIn(app: *App) ?auth_runtime.TeamSignInRequest {
            if (comptime !@hasDecl(@TypeOf(app.auth), "takeTeamSignIn")) return null;
            return app.auth.takeTeamSignIn();
        }

        fn pendingSsoAccountMismatch(app: *const App) ?*const login_flow.PendingAccountMismatch {
            if (comptime !@hasDecl(@TypeOf(app.auth), "pendingSsoAccountMismatch")) return null;
            return app.auth.pendingSsoAccountMismatch();
        }

        fn emitReplacedSharedCredentialNotice(app: *App) !void {
            if (comptime !@hasDecl(@TypeOf(app.auth), "takeReplacedSharedCredentialNotice")) return;
            const notice = app.auth.takeReplacedSharedCredentialNotice() orelse return;
            try writeAuthNotice(app, .{
                .topic = "auth",
                .tone = .neutral,
                .body = notice,
            });
        }

        fn selectionTruncationWarning(selection: anytype) ?[]const u8 {
            const Selection = @TypeOf(selection);
            const Value = if (@typeInfo(Selection) == .pointer) @typeInfo(Selection).pointer.child else Selection;
            if (comptime @hasDecl(Value, "truncationWarning")) {
                return selection.truncationWarning();
            }
            if (comptime @hasField(Value, "truncation")) {
                return login_flow.truncationWarning(selection.truncation);
            }
            return if (selection.truncated) login_flow.truncated_teams_warning else null;
        }

        fn writeTruncatedTeamsWarning(app: *App, warning: ?[]const u8) !void {
            const body = warning orelse return;
            try app.writeDomainNotice(.{
                .topic = "auth",
                .tone = .warning,
                .body = body,
            }, true);
        }

        fn confirmPendingSsoAccountMismatch(app: *App, agent: *AppAgent) !void {
            if (comptime !@hasDecl(@TypeOf(app.auth), "confirmSsoAccountMismatch")) return;
            var selection = app.auth.confirmSsoAccountMismatch(app.alloc) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                if (takeTeamSignIn(app)) |taken| {
                    var request = taken;
                    defer request.deinit(app.alloc);
                    sign_in_trace.record(.team_sso, true, "outcome=failed err={s}", .{@errorName(err)});
                }
                _ = app.auth.popPickerStage(app.alloc);
                cancelPromptRetryAfterAuth(app, agent);
                try writeLoginError(app, .fx_login, err);
                return;
            };
            defer selection.deinit(app.alloc);
            resetPromptRefreshThrottle(app);
            if (takeTeamSignIn(app)) |taken| {
                var request = taken;
                defer request.deinit(app.alloc);
                try finishTeamSignIn(app, agent, &request, &selection);
                try emitReplacedSharedCredentialNotice(app);
                return;
            }
            if (selection.teams.items.len == 0 or selection.session == null) {
                _ = app.auth.popPickerStage(app.alloc);
                try writeAuthNotice(app, .{
                    .topic = "auth",
                    .tone = .@"error",
                    .body = "Signed in to Vercel, but no Vercel teams could be loaded. The current credential is unchanged.",
                });
                cancelPromptRetryAfterAuth(app, agent);
                return;
            }
            try app.auth.refreshSourceInventory(app.alloc);
            const truncation_warning = selectionTruncationWarning(selection);
            try writeNoUsableTeamNotice(app, selection.teams.items);
            app.auth.openSignedInTeamPicker(app.alloc, &selection);
            try emitReplacedSharedCredentialNotice(app);
            try writeTruncatedTeamsWarning(app, truncation_warning);
            try writeAuthNotice(app, .{
                .topic = "auth",
                .tone = .neutral,
                .body = "Signed in to Vercel. Choose a team to finish setup.",
            });
        }

        fn declinePendingSsoAccountMismatch(app: *App, agent: *AppAgent) !void {
            if (comptime @hasDecl(@TypeOf(app.auth), "declineSsoAccountMismatch")) {
                try app.auth.declineSsoAccountMismatch(app.alloc);
            }
            if (takeTeamSignIn(app)) |taken| {
                var request = taken;
                defer request.deinit(app.alloc);
                sign_in_trace.record(.team_sso, false, "outcome=cancelled", .{});
            }
            _ = app.auth.popPickerStage(app.alloc);
            cancelPromptRetryAfterAuth(app, agent);
            try writeAuthNotice(app, .{
                .topic = "auth",
                .tone = .neutral,
                .body = "Declined sign-in from the different Vercel account. The current credential is unchanged.",
            });
        }

        fn signInDeniedError(source: credentials.Source, err: anyerror) bool {
            return switch (source) {
                .chatgpt_subscription => err == error.ChatGptAuthorizationFailed,
                .grok_subscription => err == error.GrokAuthorizationFailed,
                .google_subscription => err == error.GoogleAuthorizationFailed,
                else => err == error.AccessDenied,
            };
        }

        fn finishGoogleSignIn(
            app: *App,
            agent: *AppAgent,
            safe_email: []const u8,
        ) !void {
            try app.auth.refreshSourceInventory(app.alloc);
            const connected_body = if (safe_email.len > 0)
                try app.alloc.print("Google AI Ultra plan connected ({s}).", .{safe_email})
            else
                try app.alloc.dupe(u8, "Google AI Ultra plan connected.");
            defer app.alloc.free(connected_body);

            switch (auth_transition.signInCompletion(
                .google,
                (comptime provider_runtime.supported(App)) and !renewsWaitingRequest(app, agent, .google),
            )) {
                .vercel => unreachable,
                .switch_provider => |target| {
                    app.auth.closePicker(app.alloc);
                    clearStickyGeminiApiKeyPreference(app);
                    try writeAuthNotice(app, .{
                        .topic = "auth",
                        .tone = .neutral,
                        .body = connected_body,
                        .detail = "Requests follow the Gemini API Unpaid Services Terms: https://ai.google.dev/gemini-api/terms#unpaid-services",
                    });
                    continueSignInWaiters(app, agent, target);
                    try switchProvider(app, agent, target, false, .post_oauth);
                },
                .activate_source => |source| {
                    if (!try selectCredentialSource(app, source)) {
                        cancelPromptRetryAfterAuth(app, agent);
                        _ = app.auth.popPickerStage(app.alloc);
                        try writeAuthNotice(app, .{
                            .topic = "auth",
                            .tone = .@"error",
                            .body = "Signed in, but the Google AI Ultra plan credential could not be loaded.",
                        });
                        return;
                    }
                    clearStickyGeminiApiKeyPreference(app);
                    app.auth.closePicker(app.alloc);
                    try writeAuthNotice(app, .{
                        .topic = "auth",
                        .tone = .neutral,
                        .body = connected_body,
                    });
                    try resumePromptAfterAuth(app, agent);
                },
            }
        }

        fn clearStickyGeminiApiKeyPreference(app: *App) void {
            if (comptime !@hasField(App, "workspace_root")) return;
            var settings = config_runtime.loadMergedSettings(app.alloc, app.workspace_root) catch return;
            defer settings.deinit(app.alloc);
            if (settings.credential_source == .gemini_api_key or settings.credential_source == .google_subscription) {
                forgetCredentialSource(app);
            }
        }

        fn finishSubscriptionSignIn(
            app: *App,
            agent: *AppAgent,
            provider: model_provider.ProviderId,
        ) !void {
            try app.auth.refreshSourceInventory(app.alloc);
            // Renewing the waiting request's own provider switches nothing,
            // so the new credential is taken up at once.
            switch (auth_transition.signInCompletion(
                provider,
                (comptime provider_runtime.supported(App)) and !renewsWaitingRequest(app, agent, provider),
            )) {
                .vercel => unreachable,
                .switch_provider => |target| {
                    app.auth.closePicker(app.alloc);
                    continueSignInWaiters(app, agent, target);
                    try switchProvider(app, agent, target, false, .post_oauth);
                },
                .activate_source => |source| {
                    if (!try selectCredentialSource(app, source)) {
                        cancelPromptRetryAfterAuth(app, agent);
                        _ = app.auth.popPickerStage(app.alloc);
                        try writeAuthNotice(app, .{
                            .topic = "auth",
                            .tone = .@"error",
                            .body = if (provider == .codex)
                                "Signed in, but the Codex subscription credential could not be loaded."
                            else
                                "Signed in, but the Grok subscription credential could not be loaded.",
                        });
                        return;
                    }
                    app.auth.closePicker(app.alloc);
                    try writeAuthNotice(app, .{
                        .topic = "auth",
                        .tone = .neutral,
                        .body = if (provider == .codex)
                            "Signed in with Codex."
                        else
                            "Signed in with Grok.",
                    });
                    try resumePromptAfterAuth(app, agent);
                },
            }
        }

        fn prepareApiKeyInputBoundary(app: *App) void {
            if (comptime @hasDecl(App, "prepareApiKeyInputBoundary")) {
                app.prepareApiKeyInputBoundary();
            }
        }

        fn submitApiKeyEntry(app: *App, agent: *AppAgent) !void {
            const view = app.auth.pickerView();
            if (view.api_key_mask_count == 0) return;
            // A saved key becomes the active credential.
            if (try refuseCredentialChange(app, agent, .api_key_save)) return;
            switch (app.auth.beginApiKeySave(app.alloc, keySaveTicket(app, agent, view.api_key_target))) {
                .started => app.shell.render_requests.request(.footer),
                .empty => {},
                .busy => try status_note.showOn(app, .{
                    .topic = "auth",
                    .tone = .warning,
                    .body = "Still saving the previous API key. Nothing was stored for this one; try again in a moment.",
                }),
            }
        }

        /// The context when the person pressed Enter on a key, so the save
        /// makes the key live and switches only while it still holds
        /// (`keySaveContext`). A Gemini key always switches to Google. A
        /// Gateway key switches only from the inline `/provider vercel
        /// api-key` field: the person named the provider on the way in, and
        /// adding a key in the staged hub is not a request to switch.
        fn keySaveTicket(app: *App, agent: *AppAgent, target: auth_runtime.ApiKeyTarget) ?auth_runtime.ApiKeySaveTicket {
            const asked = keySaveContext(app, agent) orelse return null;
            const switch_provider = switch (target) {
                .google => true,
                .gateway => if (comptime provider_picker_runtime.supported(App)) app.input_runtime.picker.key_field_open else false,
            };
            return .{ .asked = asked, .switch_provider = switch_provider };
        }

        /// The person's provider choices so far and what `agent` runs on: its
        /// identity, its provider, the auth runtime's `routingStamp`, and the
        /// stamp of the credential that provider uses (`credentialStampFor`). A background model change, such as Token Pass's
        /// start model, keeps it.
        fn keySaveContext(app: *App, agent: *AppAgent) ?auth_runtime.KeySaveContext {
            if (comptime !@hasField(App, "provider_selection")) return null;
            var hasher = std.hash.Wyhash.init(app.auth.routingStamp());
            hasher.update(std.mem.asBytes(&@intFromPtr(agent)));
            const provider = provider_runtime.providerOf(app, agent);
            hasher.update(@tagName(provider));
            hasher.update(provider.label());
            return .{
                .choice_generation = app.provider_selection.choice_generation,
                .credential_stamp = app.auth.credentialStampFor(provider),
                .routing_stamp = hasher.final(),
            };
        }

        /// Every choice of a provider, a credential, a team, or a sign-in
        /// advances the generation, even one fx refuses or one that leaves
        /// the routing as it was: a key save started before it only stores
        /// its key (`keySaveTicket`).
        fn noteProviderChoice(app: *App) void {
            if (comptime @hasField(App, "provider_selection")) app.provider_selection.noteChoice();
        }

        fn keySaveSwitchesTo(app: *App, agent: *AppAgent, saved: auth_runtime.SavedApiKey, target: model_provider.ProviderId) bool {
            if (comptime !provider_runtime.supported(App)) return false;
            return saved.switch_provider and !provider_runtime.providerOf(app, agent).eql(target);
        }

        /// A key save that a newer choice or a change of routing replaced: the
        /// key is stored, and the agent keeps its provider and credential.
        fn writeKeyStoredOnlyNotice(app: *App, comptime saved_where: []const u8, backend: []const u8) !void {
            const body = try app.alloc.print(saved_where ++ " Your later choice stays in use.", .{backend});
            defer app.alloc.free(body);
            try app.writeDomainNotice(.{ .topic = "auth", .tone = .neutral, .body = body }, true);
        }

        /// Polled from the event loop so a save that blocks on a locked key store
        /// or a slow gateway never stalls rendering.
        pub fn collectApiKeySaveFacts(app: *App, agent: *AppAgent) !void {
            // Runs every tick: the key column has to retire whenever its entry
            // ended, whether it was saved, cancelled, or replaced.
            defer provider_picker_runtime.Runtime(App).settleKeyColumn(app);
            // The context reads the sign-in's state under its lock, so it is
            // built only when a save finished, not on every tick.
            if (!app.auth.apiKeySaveFinished()) return;
            const result = app.auth.takeApiKeySaveResult(app.alloc, keySaveContext(app, agent)) orelse return;
            try applyApiKeySaveResult(app, agent, result);
        }

        fn applyApiKeySaveResult(app: *App, agent: *AppAgent, result: auth_runtime.ApiKeySaveResult) !void {
            switch (result) {
                .empty => return,
                .saved => |saved| {
                    if (!saved.adopted) return writeKeyStoredOnlyNotice(app, "Saved the API key to {s}.", credentials.storedKeyBackendLabel());
                    if (saved.changed) invalidateVault(app, .stored_key, .switched);
                    applyCredentialChange(app, saved.changed);
                    rememberCredentialSource(app, .stored_key);
                    const body = try app.alloc.print(
                        "Saved the API key to {s} and made it active.",
                        .{credentials.storedKeyBackendLabel()},
                    );
                    defer app.alloc.free(body);
                    try app.writeDomainNotice(.{
                        .topic = "auth",
                        .tone = .neutral,
                        .body = body,
                    }, true);
                    if (keySaveSwitchesTo(app, agent, saved, .gateway)) {
                        try switchProvider(app, agent, .gateway, false, .manual);
                    }
                },
                .gateway_refused => try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .@"error",
                    .body = "The AI Gateway refused that API key. Nothing was stored.",
                }, true),
                .gateway_unavailable => |cause| {
                    const reason = if (cause) |err| auth_runtime.signInFailureReason(.stored_key, err) else null;
                    const body = if (reason) |text|
                        try app.alloc.print("Could not verify that API key with AI Gateway: {s}. Nothing was stored.", .{text})
                    else
                        try app.alloc.dupe(u8, "Could not verify that API key with AI Gateway. Nothing was stored.");
                    defer app.alloc.free(body);
                    try app.writeDomainNotice(.{
                        .topic = "auth",
                        .tone = .@"error",
                        .body = body,
                    }, true);
                },
                .store_unsupported_for_keychain => try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .@"error",
                    .body = credentials.keychain_gateway_key_unsupported_message,
                }, true),
                .store_failed => {
                    const body = try app.alloc.print(
                        "Could not save the API key to {s}. Nothing was stored.",
                        .{credentials.storedKeyBackendLabel()},
                    );
                    defer app.alloc.free(body);
                    try app.writeDomainNotice(.{
                        .topic = "auth",
                        .tone = .@"error",
                        .body = body,
                    }, true);
                },
                .reload_failed => {
                    const body = try app.alloc.print(
                        "Saved the API key to {s}, but could not make it active.",
                        .{credentials.storedKeyBackendLabel()},
                    );
                    defer app.alloc.free(body);
                    try app.writeDomainNotice(.{
                        .topic = "auth",
                        .tone = .warning,
                        .body = body,
                    }, true);
                },
                .saved_while_endpoint_set => {
                    rememberCredentialSource(app, .stored_key);
                    const body = try app.alloc.print("Saved the API key to {s}.", .{credentials.storedKeyBackendLabel()});
                    defer app.alloc.free(body);
                    try app.writeDomainNotice(.{ .topic = "auth", .tone = .neutral, .body = body }, true);
                    try writeGatewayEndpointNote(app, gateway_endpoint.inUseNote());
                },
                .gemini_saved => |saved| {
                    if (!saved.adopted) return writeKeyStoredOnlyNotice(app, "Saved the Gemini API key to {s}.", gemini_api_key.backendLabel());
                    try app.writeDomainNotice(.{
                        .topic = "auth",
                        .tone = .neutral,
                        .body = "Gemini API key saved.",
                    }, true);
                    rememberCredentialSource(app, .gemini_api_key);
                    if (keySaveSwitchesTo(app, agent, saved, .google)) {
                        if (saved.changed) app_agents_runtime.Runtime(App).cancelAllCacheWarmers(app, "credential_changed");
                        try switchProviderWithPreferredSource(app, agent, .google, false, .manual, .gemini_api_key);
                    } else {
                        if (saved.changed) invalidateVault(app, .gemini_api_key, .switched);
                        applyCredentialChange(app, saved.changed);
                    }
                },
                .gemini_store_unsupported_for_keychain => try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .@"error",
                    .body = credentials.keychain_gemini_key_unsupported_message,
                }, true),
                .gemini_store_failed => {
                    const body = try app.alloc.print(
                        "Could not save the Gemini API key to {s}. Nothing was stored.",
                        .{gemini_api_key.backendLabel()},
                    );
                    defer app.alloc.free(body);
                    try app.writeDomainNotice(.{
                        .topic = "auth",
                        .tone = .@"error",
                        .body = body,
                    }, true);
                },
                .gemini_reload_failed => {
                    const body = try app.alloc.print(
                        "Saved the Gemini API key to {s}, but could not make it active.",
                        .{gemini_api_key.backendLabel()},
                    );
                    defer app.alloc.free(body);
                    try app.writeDomainNotice(.{
                        .topic = "auth",
                        .tone = .warning,
                        .body = body,
                    }, true);
                },
            }
        }

        /// Clearing the remembered choice must also re-resolve, otherwise the
        /// session would keep running on a source precedence no longer selects.
        fn applyAutomaticCredential(app: *App, agent: *AppAgent) !void {
            if (try refuseCredentialChange(app, agent, .source_choice)) return;
            forgetCredentialSource(app);
            app.auth.closePicker(app.alloc);
            const changed = try app.auth.reselectByPrecedence(app.alloc);
            if (changed) invalidateVault(app, app.auth.credentialSource(), .switched);
            applyCredentialChange(app, changed);
            if (!changed) app_agents_runtime.Runtime(App).cancelAllCacheWarmers(app, "credential_changed");
            try app.writeDomainNotice(.{
                .topic = "auth",
                .tone = .neutral,
                .body = "Using automatic credential precedence again.",
            }, true);
            try resumePromptAfterAuth(app, agent);
        }

        fn forgetCredentialSource(app: *App) void {
            var attempt = config_runtime.attemptUserPreferences(
                app.alloc,
                .{ .clear_credential_source = true },
            );
            defer attempt.deinit(app.alloc);
            switch (attempt) {
                .outcome => debug_trace.logf("auth", "credential choice cleared", .{}),
                .failure => |failure| debug_trace.logf(
                    "auth",
                    "credential choice not cleared err={s}",
                    .{@errorName(failure.err)},
                ),
            }
        }

        /// How a source choice ended, so callers that chain further work (the
        /// inline picker's provider switch, or its sign-in for a Google plan)
        /// go on only when that work fits. Each outcome but `switched` is
        /// already explained to the user.
        pub const SourceChoice = enum {
            switched,
            /// Waiting work refused it: a prompt that passed its credential
            /// check, or a provider's preparation. Nothing else may change the
            /// credential now either, a sign-in included (R4.8).
            busy,
            /// The credential is gone; the current one stays.
            unavailable,
        };

        pub fn applySourceChoice(app: *App, agent: *AppAgent, source: credentials.Source) !SourceChoice {
            noteProviderChoice(app);
            if (try refuseCredentialChange(app, agent, .source_choice)) return .busy;
            const body = try app.alloc.print(
                "Switched credential to {s}.",
                .{credentials.sourceLabel(source)},
            );
            defer app.alloc.free(body);

            if (!try selectCredentialSource(app, source)) {
                const endpoint_note = if (credentials.isGatewaySource(source)) gateway_endpoint.inUseNote() else null;
                // The choice applies once the gateway endpoint setting is removed.
                if (endpoint_note != null) rememberCredentialSource(app, source);
                try app.writeDomainNotice(if (endpoint_note) |note| .{
                    .topic = "auth",
                    .tone = .neutral,
                    .body = note,
                } else .{
                    .topic = "auth",
                    .tone = .warning,
                    .body = "That credential is no longer available. The current source is unchanged.",
                }, true);
                return .unavailable;
            }

            rememberCredentialSource(app, source);
            if (source == .google_subscription) clearStickyGeminiApiKeyPreference(app);
            try app.writeDomainNotice(.{
                .topic = "auth",
                .tone = .neutral,
                .body = body,
            }, true);
            try resumePromptAfterAuth(app, agent);
            return .switched;
        }

        /// An explicit source choice outlives the session. Failing to persist
        /// leaves the source active for this run rather than refusing a working
        /// credential the user already selected.
        fn rememberCredentialSource(app: *App, source: credentials.Source) void {
            // Subscriptions are selected by model route, not as a global Gateway
            // credential preference. Their saved sessions coexist independently.
            if (source == .chatgpt_subscription or source == .grok_subscription or source == .google_subscription) return;
            if (comptime @hasDecl(App, "persistCredentialSourcePreference")) {
                app.persistCredentialSourcePreference(source);
                return;
            }

            var attempt = config_runtime.attemptUserPreferences(
                app.alloc,
                .{ .credential_source = source },
            );
            defer attempt.deinit(app.alloc);
            switch (attempt) {
                .outcome => debug_trace.logf("auth", "credential choice persisted source={t}", .{source}),
                .failure => |failure| debug_trace.logf(
                    "auth",
                    "credential choice not persisted source={t} err={s}",
                    .{ source, @errorName(failure.err) },
                ),
            }
        }

        /// Returns whether the sign-in opened.
        fn beginChatGptSignIn(app: *App, agent: *AppAgent) !bool {
            noteProviderChoice(app);
            if (try refuseCredentialChange(app, agent, .{ .sign_in = .codex })) return false;
            try app.flushBeforeBlockingExternalWork();
            const started = app.auth.openChatGptSignInPickerFromRoot(app.alloc) catch |err| {
                cancelPromptRetryAfterAuth(app, agent);
                debug_trace.logf("auth", "ChatGPT login failed err={s}", .{@errorName(err)});
                try writeLoginError(app, .chatgpt_subscription, err);
                return false;
            };
            if (!started) return false;
            app.shell.render_requests.request(.footer);
            if (io_mod.getenv("FX_NO_OPEN_BROWSER") == null) try openSignInBrowser(app);
            return true;
        }

        /// Returns whether the sign-in opened.
        fn beginGrokSignIn(app: *App, agent: *AppAgent) !bool {
            noteProviderChoice(app);
            if (try refuseCredentialChange(app, agent, .{ .sign_in = .grok })) return false;
            try app.flushBeforeBlockingExternalWork();
            const started = app.auth.openGrokSignInPickerFromRoot(app.alloc) catch |err| {
                cancelPromptRetryAfterAuth(app, agent);
                debug_trace.logf("auth", "Grok login failed err={s}", .{@errorName(err)});
                try writeLoginError(app, .grok_subscription, err);
                return false;
            };
            if (!started) return false;
            app.shell.render_requests.request(.footer);
            if (io_mod.getenv("FX_NO_OPEN_BROWSER") == null) try openSignInBrowser(app);
            return true;
        }

        fn beginCodexSignInForProviderSwitch(app: *App, agent: *AppAgent) !void {
            try app.flushBeforeBlockingExternalWork();
            const started = app.auth.openChatGptSignInPickerForProviderSwitch(app.alloc);
            if (started catch |err| {
                cancelPromptRetryAfterAuth(app, agent);
                debug_trace.logf("auth", "Codex login failed err={s}", .{@errorName(err)});
                try writeLoginError(app, .chatgpt_subscription, err);
                return;
            }) {
                app.shell.render_requests.request(.footer);
                if (io_mod.getenv("FX_NO_OPEN_BROWSER") == null) try openSignInBrowser(app);
            }
        }

        fn beginGrokSignInForProviderSwitch(app: *App, agent: *AppAgent) !void {
            try app.flushBeforeBlockingExternalWork();
            const started = app.auth.openGrokSignInPickerForProviderSwitch(app.alloc);
            if (started catch |err| {
                cancelPromptRetryAfterAuth(app, agent);
                debug_trace.logf("auth", "Grok login failed err={s}", .{@errorName(err)});
                try writeLoginError(app, .grok_subscription, err);
                return;
            }) {
                app.shell.render_requests.request(.footer);
                if (io_mod.getenv("FX_NO_OPEN_BROWSER") == null) try openSignInBrowser(app);
            }
        }

        /// Returns whether the sign-in opened.
        fn beginGoogleSignIn(app: *App, agent: *AppAgent) !bool {
            noteProviderChoice(app);
            if (try refuseCredentialChange(app, agent, .{ .sign_in = .google })) return false;
            try app.flushBeforeBlockingExternalWork();
            const started = app.auth.openGoogleSignInPickerFromRoot(app.alloc) catch |err| {
                cancelPromptRetryAfterAuth(app, agent);
                debug_trace.logf("auth", "Google login failed err={s}", .{@errorName(err)});
                try writeLoginError(app, .google_subscription, err);
                return false;
            };
            if (!started) return false;
            app.shell.render_requests.request(.footer);
            if (io_mod.getenv("FX_NO_OPEN_BROWSER") == null) try openSignInBrowser(app);
            return true;
        }

        pub fn beginGoogleSignInForProviderPicker(app: *App, agent: *AppAgent) !void {
            noteProviderChoice(app);
            if (try refuseCredentialChange(app, agent, .{ .sign_in = .google })) return;
            try app.flushBeforeBlockingExternalWork();
            const started = app.auth.openGoogleSignInPickerForProviderSwitch(app.alloc);
            if (started catch |err| {
                cancelPromptRetryAfterAuth(app, agent);
                debug_trace.logf("auth", "Google login failed err={s}", .{@errorName(err)});
                try writeLoginError(app, .google_subscription, err);
                return;
            }) {
                app.shell.render_requests.request(.footer);
                if (io_mod.getenv("FX_NO_OPEN_BROWSER") == null) try openSignInBrowser(app);
            }
        }

        fn switchProvider(
            app: *App,
            agent: *AppAgent,
            target: model_provider.ProviderId,
            allow_login: bool,
            intent: ProviderSwitchIntent,
        ) !void {
            try startProviderSwitch(app, agent, target, allow_login, intent, null, null);
        }

        fn switchProviderWithPreferredSource(
            app: *App,
            agent: *AppAgent,
            target: model_provider.ProviderId,
            allow_login: bool,
            intent: ProviderSwitchIntent,
            preferred_source: credentials.Source,
        ) !void {
            try startProviderSwitch(app, agent, target, allow_login, intent, null, preferred_source);
        }

        fn startProviderSwitch(
            app: *App,
            agent: *AppAgent,
            target: model_provider.ProviderId,
            allow_login: bool,
            intent: ProviderSwitchIntent,
            fallback: ?model_provider.ProviderId,
            explicit_preferred_source: ?credentials.Source,
        ) !void {
            noteProviderChoice(app);
            if (comptime !provider_runtime.supported(App) or
                !@hasDecl(App, "providerCatalog") or
                !@hasDecl(@TypeOf(app.auth), "beginProviderPreparation") or host_target.is_wasm)
            {
                try app.writeDomainNotice(.{
                    .topic = "provider",
                    .tone = .warning,
                    .body = "Provider switching is unavailable in this host.",
                }, true);
                return;
            }
            if (try rejectPendingPreparation(app)) return;
            switch (decideProviderSwitch(.{
                .current = provider_runtime.providerOf(app, agent),
                .target = target,
                .target_credential_ready = model_provider.authorizesCredential(target, app.auth.credentialSource()),
                .intent = intent,
                .stream_active = turnBlocksProviderSwitch(app, agent) or pendingPromptBlocksPreparation(app, agent),
                .queued_prompts = agent.worker.queuedPromptCount(),
            })) {
                .prepare => {},
                .no_change => {
                    const label = if (target == .configured) target.label() else provider_catalog.label(target);
                    const body = try app.alloc.print("Already using {s}.", .{label});
                    defer app.alloc.free(body);
                    try app.writeDomainNotice(.{
                        .topic = "provider",
                        .tone = .neutral,
                        .body = body,
                    }, true);
                    return;
                },
                .busy => {
                    try writeSwitchFailure(app, agent, .{
                        .topic = "provider",
                        .tone = .warning,
                        .body = providerFailureMessage(intent, provider_busy_message, "Subscription sign-in completed, but provider activation is unavailable until active and queued work finishes. The current provider is unchanged."),
                    }, true, busySwitchKept(intent));
                    return;
                },
            }
            var settings = config_runtime.loadMergedSettings(app.alloc, app.workspace_root) catch |err| {
                debug_trace.logf("provider", "settings load failed err={s}", .{@errorName(err)});
                try writeSwitchFailure(app, agent, .{
                    .topic = "provider",
                    .tone = .@"error",
                    .body = "Could not load the saved provider selection. The current provider is unchanged.",
                }, true, .provider);
                return;
            };
            defer settings.deinit(app.alloc);
            if (comptime @hasField(App, "provider_selection")) {
                if (target == .configured) {
                    try switchToConfiguredProvider(app, agent, target, &settings);
                    return;
                }
            }
            const catalog_provider = app.providerCatalog(target) orelse {
                try writeSwitchFailure(app, agent, .{
                    .topic = "provider",
                    .tone = .@"error",
                    .body = "The target provider catalog is unavailable. The current provider is unchanged.",
                }, true, .provider);
                return;
            };
            try beginPreparation(app, .{
                .intent = .{ .provider = .{ .target = target, .allow_login = allow_login, .origin = intent, .fallback = fallback } },
                .catalog_provider = catalog_provider,
                .models_path = app.model_cache.models_path,
                .preferred_source = if (explicit_preferred_source) |source|
                    source
                else if (target == .google and intent == .post_oauth)
                    .google_subscription
                else if ((target == .gateway or target == .google) and model_provider.authorizesCredential(target, settings.credential_source))
                    settings.credential_source
                else
                    null,
                .primary_model = if (intent == .post_oauth and provider_runtime.providerOf(app, agent).eql(target)) provider_runtime.modelOf(app, agent) else null,
                .preferred_model = if (intent == .post_oauth) settings.models.get(target) else config_runtime.modelEnvOverride() orelse settings.models.get(target),
            });
        }

        /// Saves a finished switch and says what happened: the switch itself, or
        /// that it holds for this run only because the selection was not saved.
        fn persistAndAnnounceSwitch(app: *App, agent: *AppAgent, target: model_provider.ProviderId, body: []const u8) !void {
            if (comptime @hasDecl(App, "persistRuntimePreferences")) {
                var persistence = app.persistRuntimePreferences(agent, .{
                    .provider = target,
                    .model = provider_runtime.modelOf(app, agent),
                });
                defer persistence.deinit(app.alloc);
                if (persistence.settings_error != null or persistence.session_error != null) {
                    debug_trace.logf(
                        "provider",
                        "runtime switch persistence failed settings={s} session={s}",
                        .{
                            if (persistence.settings_error) |err| @errorName(err) else "none",
                            if (persistence.session_error) |err| @errorName(err) else "none",
                        },
                    );
                    try app.writeDomainNotice(.{
                        .topic = "provider",
                        .tone = .warning,
                        .body = "Provider switched for this run, but the selection could not be saved.",
                    }, true);
                } else {
                    try app.writeDomainNotice(.{
                        .topic = "provider",
                        .tone = .neutral,
                        .body = body,
                    }, true);
                }
            } else {
                var persistence = config_runtime.attemptUserPreferences(app.alloc, .{
                    .provider = target,
                    .model_preference = .{
                        .provider = target,
                        .model = provider_runtime.modelOf(app, agent),
                    },
                });
                defer persistence.deinit(app.alloc);
                switch (persistence) {
                    .outcome => try app.writeDomainNotice(.{ .topic = "provider", .tone = .neutral, .body = body }, true),
                    .failure => |failure| {
                        debug_trace.logf("provider", "runtime switch persistence failed err={s}", .{@errorName(failure.err)});
                        try app.writeDomainNotice(.{
                            .topic = "provider",
                            .tone = .warning,
                            .body = "Provider switched for this run, but the selection could not be saved.",
                        }, true);
                    },
                }
            }
        }

        /// A configured connection switches on the input path, as a resumed
        /// session restores its credential: the credential is an environment read
        /// or an empty token, and a command helper runs only at request time.
        fn switchToConfiguredProvider(
            app: *App,
            agent: *AppAgent,
            target: model_provider.ProviderId,
            settings: *config_runtime.Settings,
        ) !void {
            const definition = app.provider_selection.definitions.get(target.label()) orelse {
                const body = try app.alloc.print(
                    "Configured provider {s} is no longer defined. The current provider is unchanged.",
                    .{target.label()},
                );
                defer app.alloc.free(body);
                try writeSwitchFailure(app, agent, .{ .topic = "provider", .tone = .@"error", .body = body }, true, .provider);
                return;
            };
            const model = settings.models.get(target) orelse configured_provider.firstDeclaredModel(definition) orelse {
                const body = try app.alloc.print(
                    "{s} declares no models; save one under \"models\" in {s}, or add models to the connection.",
                    .{ definition.id, profile_paths.displayText("~/.fx/settings.json") },
                );
                defer app.alloc.free(body);
                try writeSwitchFailure(app, agent, .{ .topic = "provider", .tone = .warning, .body = body }, true, .provider);
                return;
            };

            const previous = provider_runtime.providerOf(app, agent);
            const selection = selectProviderCredential(app, target) catch |err| {
                if (err == error.OutOfMemory) return err;
                debug_trace.logf("auth", "configured switch credential load failed err={s}", .{@errorName(err)});
                try writeSwitchFailure(app, agent, .{
                    .topic = "auth",
                    .tone = .@"error",
                    .body = "Could not load authentication settings. The current provider is unchanged.",
                }, true, .provider);
                return;
            };
            switch (selection) {
                .selected, .unchanged => {},
                .missing => {
                    try writeSwitchFailure(app, agent, .{
                        .topic = "auth",
                        .tone = .warning,
                        .body = profile_paths.displayText("Configured provider authentication is unavailable. Check the connection's auth in ~/.fx/settings.json. The current provider is unchanged."),
                    }, true, .provider);
                    return;
                },
                .failed => |failure| {
                    debug_trace.logf("auth", "configured switch credential unavailable source={t} err={s}", .{ failure.source, @errorName(failure.err) });
                    // A connection edited or removed after fx loaded the settings is named as such,
                    // in this switch's words, not a resumed session's.
                    const reason = if (config_runtime.switchConnectionNotice(failure.err)) |notice|
                        try app.alloc.print("{s}: {s}", .{ target.label(), notice })
                    else
                        try credentialFailureText(app.alloc, failure);
                    defer app.alloc.free(reason);
                    const body = try app.alloc.print("{s} The current provider is unchanged.", .{reason});
                    defer app.alloc.free(body);
                    try writeSwitchFailure(app, agent, .{ .topic = "auth", .tone = .@"error", .body = body }, true, .provider);
                    return;
                },
            }

            if (!previous.same_authority(target)) app.auth.cancelPromptCredentialRefresh();
            try adoptProviderSwitch(app, agent, target, model);
            app.model_cache.resetForProviderChange();
            if (!previous.same_authority(target)) {
                fanOutAuthInvalidation(app);
                invalidateVault(app, app.auth.credentialSource(), .switched);
            }

            const body = try app.alloc.print(
                "Switched to {f} with {f}.",
                .{ text_utils.terminalSafe(target.label()), text_utils.terminalSafe(provider_runtime.modelOf(app, agent)) },
            );
            defer app.alloc.free(body);
            try persistAndAnnounceSwitch(app, agent, target, body);
            try resumePromptAfterPreparation(app, agent);
        }

        /// Applies a finished preparation, and when it applied, continues the
        /// prompt and the waits it was for, once: neither the switch nor the
        /// team choice continues them itself (`finishTeamChoice`'s
        /// `from_preparation`). Returns whether it applied.
        fn applyPreparation(app: *App, agent: *AppAgent, task: *auth_runtime.ProviderPreparation) !bool {
            const applied = switch (task.input.intent) {
                .provider => try finishProviderSwitch(app, agent, task),
                .team => try finishTeamPreparation(app, agent, task),
            };
            if (!applied) return false;
            try resumeAfterPreparation(app, agent, task);
            return true;
        }

        /// Continues, once, what an applied preparation was for.
        fn resumeAfterPreparation(app: *App, agent: *AppAgent, task: *const auth_runtime.ProviderPreparation) !void {
            if (startedBySignIn(task)) try resumeOwnPromptAfterPreparation(app, agent) else try resumePromptAfterPreparation(app, agent);
        }

        /// A prompt held for sign-in continues once a switch or sign-in applied.
        fn resumePromptAfterPreparation(app: *App, agent: *AppAgent) !void {
            retryPromptHeldForSignIn(app, agent);
            try resumePromptAfterAuth(app, agent);
        }

        /// A switch that a completed sign-in started applied. The sign-in
        /// already continued every request that waited for it
        /// (`continueSignInWaiters` in `finishSubscriptionSignIn` and
        /// `finishGoogleSignIn`), so only `agent`'s own prompt and wait go on
        /// here, and no request is continued twice.
        fn resumeOwnPromptAfterPreparation(app: *App, agent: *AppAgent) !void {
            retryPromptHeldForSignIn(app, agent);
            continueSignInWaiters(app, agent, null);
            if (comptime @hasDecl(App, "resumePromptAfterAuth")) {
                try app.resumePromptAfterAuth(agent);
            }
        }

        fn retryPromptHeldForSignIn(app: *App, agent: *AppAgent) void {
            if (comptime agents.hasAgentField(App, "submission")) {
                if (agent.submission.pending) |pending| {
                    if (pending.phase == .awaiting_auth) requestPromptRetryAfterAuth(app, agent);
                }
            }
        }

        /// Whether a completed sign-in started the switch `task` prepared.
        fn startedBySignIn(task: *const auth_runtime.ProviderPreparation) bool {
            return switch (task.input.intent) {
                .provider => |request| request.origin == .post_oauth,
                .team => false,
            };
        }

        /// The notice for a credential that did not load, shared by a resumed
        /// session and a configured switch. The caller frees the text.
        fn credentialFailureText(alloc: std.mem.Allocator, failure: credentials.LoadFailure) ![]u8 {
            const classified = auth_runtime.classifyCredentialFailure(failure.source, failure.err);
            if (classified.source == .google_subscription and classified.damaged_google_session) {
                return alloc.dupe(u8, credentials.google_session_damaged_message);
            }
            const message = if (failure.err == error.ConfiguredProviderChanged or failure.err == error.ConfiguredProviderRemoved)
                auth_runtime.preparationFailureNotice(failure.err).?
            else if (auth_runtime.preparationError(classified)) |err|
                auth_runtime.preparationFailureNotice(err).?
            else
                "Authentication is unavailable. Run /provider to repair this source.";
            return alloc.print("{s}: {s}", .{ credentials.sourceLabel(failure.source), message });
        }

        /// What a person asks for that opens a sign-in or changes the selected credential, for the one admission
        /// they all take (`refuseCredentialChange`).
        const CredentialChange = union(enum) {
            /// A sign-in to the account of a provider: `.gateway` for Vercel, `.codex`, `.grok`, `.google`.
            sign_in: model_provider.ProviderId,
            /// A choice of a saved or detected source, or `/auth` Automatic.
            source_choice,
            /// A pick of a Vercel team, or the sign-in that team needs.
            team_choice,
            /// The save of an API key, which makes it the active credential.
            api_key_save,
            /// A sign-out of the selected provider's account, which changes the credential a waiting prompt
            /// would use.
            sign_out,
        };

        /// The one admission for every sign-in and every change of the selected credential (R4.8). While a prompt
        /// that passed its credential check waits to start, or a provider's preparation runs, none opens and none
        /// changes the credential: the prompt keeps the credential its check chose, as a provider switch waits for
        /// it (`startProviderSwitch`). A sign-in also waits for active and queued work, as it would switch the
        /// provider under it, and so do a source choice, a team choice, and a key save (`providerWorkBusy`), but for a key that a
        /// prompt in `awaiting_auth` or a worker's key prompt waits for. Two sign-ins are let through: the one that
        /// renews `agent`'s own request that waits for it, on that request's provider (`renewsOwnWaitingRequest`),
        /// and, past a preparation, the one a prompt in `awaiting_auth` waits for, which has not passed its check
        /// (such a prompt does not block it either).
        /// Returns true when it refused and said why.
        fn refuseCredentialChange(app: *App, agent: *AppAgent, change: CredentialChange) !bool {
            switch (change) {
                .sign_in => |provider| {
                    if (renewsOwnWaitingRequest(app, agent, provider)) return false;
                    const busy: ?SignInRefusal = if (pendingPromptBlocksPreparation(app, agent))
                        .prompt_waits
                    else if (signInWorkBusy(app, agent, provider))
                        .work_active
                    else
                        null;
                    if (busy) |reason| {
                        const body = try app.alloc.print("{s} sign-in is unavailable until active and queued work finishes.", .{signInLabel(provider)});
                        defer app.alloc.free(body);
                        try app.writeDomainNotice(.{ .topic = "auth", .tone = .warning, .body = body }, true);
                        noteSignInRefused(app, agent, provider, reason);
                        return true;
                    }
                    // The prompt waits for this sign-in, after its check found no usable credential.
                    if (promptAwaitsSignIn(agent)) return false;
                    if (!try rejectPendingPreparation(app)) return false;
                    noteSignInRefused(app, agent, provider, .preparation);
                    return true;
                },
                .sign_out => if (pendingPromptBlocksPreparation(app, agent)) {
                    try writeAuthNotice(app, .{ .topic = "auth", .tone = .warning, .body = sign_out_busy_message });
                    return true;
                },
                .source_choice => if (pendingPromptBlocksPreparation(app, agent) or
                    (!promptAwaitsSignIn(agent) and providerWorkBusy(app, agent)))
                {
                    try status_note.showOn(app, .{ .topic = "auth", .tone = .neutral, .body = credential_busy_message });
                    return true;
                },
                .api_key_save => {
                    // The prompt may wait for this key, as for a sign-in.
                    const key_awaited = promptAwaitsSignIn(agent);
                    if (pendingPromptBlocksPreparation(app, agent) or
                        (!key_awaited and !keyAskedByWorker(app) and providerWorkBusy(app, agent)))
                    {
                        try status_note.showOn(app, .{ .topic = "auth", .tone = .neutral, .body = credential_busy_message });
                        return true;
                    }
                    if (key_awaited) return false;
                },
                .team_choice => if (pendingPromptBlocksPreparation(app, agent) or teamChoiceBusy(app, agent)) {
                    try status_note.showOn(app, .{ .topic = "provider", .tone = .neutral, .body = provider_busy_message });
                    return true;
                },
            }
            return rejectPendingPreparation(app);
        }

        /// Why the admission refused a sign-in, as `/trace` names it.
        const SignInRefusal = enum { prompt_waits, work_active, preparation };

        /// A refused sign-in never opens, so it ends as a sign-in that failed to start does: `/trace` says why, and
        /// a retry that waited for it goes (`cancelPromptRetryAfterAuth`), such as the one a credential repair set
        /// for a prompt typed behind running work. A prompt that already waits for a sign-in keeps its own retry
        /// and stays: the person can sign in once the work ends.
        fn noteSignInRefused(app: *App, agent: *AppAgent, provider: model_provider.ProviderId, reason: SignInRefusal) void {
            sign_in_trace.record(.sign_in_start, false, "outcome=refused provider={t} reason={t}", .{ provider, reason });
            if (!promptAwaitsSignIn(agent)) cancelPromptRetryAfterAuth(app, agent);
        }

        /// Whether the key field is the Gemini key prompt a worker opened
        /// (`provider_picker_runtime.openGoogleApiKeyPrompt`). That worker's
        /// turn waits for the key, so its save does not wait for the turn.
        fn keyAskedByWorker(app: *const App) bool {
            if (comptime !@hasField(App, "input_runtime")) return false;
            return app.input_runtime.modelPickerHoldingDraft() == .google_api_key;
        }

        /// Whether the screen agent's prompt waits for a sign-in, after its credential check found none usable.
        fn promptAwaitsSignIn(agent: *const AppAgent) bool {
            if (comptime !agents.hasAgentField(App, "submission")) return false;
            const pending = agent.submission.pending orelse return false;
            return pending.phase == .awaiting_auth;
        }

        /// A sign-in for `provider` would switch to it once it lands (`auth_transition.signInCompletion`), so it
        /// waits for active and queued work, as a provider switch after a sign-in does.
        fn signInWorkBusy(app: *App, agent: *AppAgent, provider: model_provider.ProviderId) bool {
            if (comptime !provider_runtime.supported(App)) return false;
            return decideProviderSwitch(.{
                .current = provider_runtime.providerOf(app, agent),
                .target = provider,
                .target_credential_ready = false,
                .intent = .post_oauth,
                // A request that waits for the person's answer sends nothing
                // until they answer, and the switch ends that wait.
                .stream_active = turnBlocksProviderSwitch(app, agent) and !renewsOwnAnswerWait(app, agent, provider),
                .queued_prompts = agent.worker.queuedPromptCount(),
            }) == .busy;
        }

        /// `agent`'s request, a subagent's too, waits for the person's answer
        /// on `provider`, as after a refusal whose card offers Sign in. A
        /// sign-in to that provider switches nothing: it renews the login the
        /// request reads again when the person retries. A subagent's wait
        /// does not end on a provider switch, so a sign-in to another
        /// provider still waits for it (`tests/e2e/tui-host-switch.test.ts`
        /// "S3b: Sign in on a refused request's card opens the sign-in for
        /// that subagent").
        fn renewsOwnAnswerWait(app: *App, agent: *AppAgent, provider: model_provider.ProviderId) bool {
            if (comptime !provider_runtime.supported(App)) return false;
            return provider_runtime.providerOf(app, agent).eql(provider) and waitsForPersonAnswer(app, agent);
        }

        /// `agent` is a subagent whose request waits for the person's answer
        /// on `provider`. A provider switch would not end that wait
        /// (`requestWaitsForAnswer`), so a sign-in to `provider` that
        /// completes takes up its credential and switches nothing; the
        /// request reads it when the person retries. Main's own wait ends on
        /// the switch instead.
        fn renewsSubagentAnswerWait(app: *App, agent: *AppAgent, provider: model_provider.ProviderId) bool {
            return renewsOwnAnswerWait(app, agent, provider) and !requestWaitsForAnswer(app, agent);
        }

        fn signInLabel(provider: model_provider.ProviderId) []const u8 {
            return switch (provider) {
                .codex => "Codex",
                .grok => "Grok",
                .google => "Google",
                else => "Vercel",
            };
        }

        fn pendingPromptBlocksPreparation(_: *const App, agent: *const AppAgent) bool {
            if (comptime !agents.hasAgentField(App, "submission")) return false;
            const pending = agent.submission.pending orelse return false;
            return pending.credential_admitted or pending.phase == .queued;
        }

        fn pendingPromptNeedsAdoption(_: *const App, agent: *const AppAgent) bool {
            if (comptime !agents.hasAgentField(App, "submission")) return false;
            const pending = agent.submission.pending orelse return false;
            return pending.phase == .awaiting_frame or pending.phase == .awaiting_adoption;
        }

        fn rejectPendingPreparation(app: *App) !bool {
            if (comptime !@hasDecl(@TypeOf(app.auth), "providerPreparationPending")) return false;
            if (!app.auth.providerPreparationPending()) return false;
            const switches_provider = app.auth.providerPreparationSwitchesProvider();
            try status_note.showOn(app, .{
                .topic = if (switches_provider) "provider" else "auth",
                .tone = .neutral,
                .body = if (switches_provider)
                    "Provider preparation is still in progress. ctrl+c cancels."
                else
                    "A team change is still in progress. ctrl+c cancels.",
            });
            return true;
        }

        /// Refuses an action that takes a sign-in's lock on the input loop,
        /// such as a logout or a team change, while a refresh nothing waits
        /// for may hold it (`auth_runtime.Runtime.signInRefreshFinishing`).
        fn rejectFinishingSignInRefresh(app: *App) !bool {
            if (comptime !@hasDecl(@TypeOf(app.auth), "signInRefreshFinishing")) return false;
            if (!app.auth.signInRefreshFinishing()) return false;
            try status_note.showOn(app, .{
                .topic = "auth",
                .tone = .neutral,
                .body = "A sign-in refresh is still finishing. Try again in a moment.",
            });
            return true;
        }

        fn beginPreparation(app: *App, input: auth_runtime.ProviderPreparationInput) !void {
            app.auth.beginProviderPreparation(app.alloc, input) catch |err| {
                debug_trace.logf("provider", "preparation start failed err={s}", .{@errorName(err)});
                const switches_provider = input.intent.switchesProvider();
                try writeSwitchFailure(app, null, .{
                    .topic = if (switches_provider) "provider" else "auth",
                    .tone = .@"error",
                    .body = if (switches_provider)
                        "Could not start provider preparation. The current provider is unchanged."
                    else
                        "Could not start the team change. The current team is unchanged.",
                }, true, if (switches_provider) .provider else .team);
                return;
            };
        }

        pub fn collectProviderPreparationFacts(app: *App, agent: *AppAgent) !void {
            if (comptime !@hasDecl(@TypeOf(app.auth), "takeProviderPreparation") or host_target.is_wasm) return;
            if (pendingPromptNeedsAdoption(app, agent)) return;
            // A cancelled preparation ends at once, even one in the middle of
            // a sign-in refresh, which keeps running until it saves the login.
            // Its notice names what the person started: a provider switch, a
            // team pick that turns AI Gateway on included, or a team change.
            const switches_provider = app.auth.providerPreparationSwitchesProvider();
            if (app.auth.takeCancelledProviderPreparation()) {
                holdPromptAfterPreparationFailure(app, agent);
                try writeSwitchFailure(app, agent, .{
                    .topic = if (switches_provider) "provider" else "auth",
                    .tone = .neutral,
                    .body = if (switches_provider)
                        "Provider preparation cancelled. The current provider is unchanged."
                    else
                        "Team change cancelled. The current team is unchanged.",
                }, true, if (switches_provider) .provider else .team);
                return;
            }
            const task = app.auth.takeProviderPreparation() orelse return;
            defer task.deinit();
            if (try applyPreparation(app, agent, task)) return;
            if (task.input.intent == .provider) {
                if (task.input.intent.provider.fallback) |target| {
                    try startProviderSwitch(app, agent, target, false, .manual, null, null);
                    if (app.auth.providerPreparationPending()) return;
                }
            }
            holdPromptAfterPreparationFailure(app, agent);
        }

        /// Ends a preparation still running when the screen moves to another
        /// agent: it was for `agent`, the one leaving, and its result would
        /// land on the agent shown next. A switch of `agent`'s provider, a
        /// team pick that turns AI Gateway on too, is cancelled here. A team
        /// change goes on, unless closing the sign-in picker for the screen
        /// change cancelled it (`closeAuthForScreenChange`), since the picker
        /// held its team list. The notice goes on `agent`'s screen, still
        /// shown, and a wait for the person's answer stays open for another
        /// try. Runs before the screen changes. Never fails.
        pub fn dropPreparationForScreenChange(app: *App, agent: *AppAgent) void {
            if (comptime !@hasDecl(@TypeOf(app.auth), "providerPreparationSwitchesProvider") or host_target.is_wasm) return;
            const switches_provider = app.auth.providerPreparationSwitchesProvider();
            if (switches_provider) _ = app.auth.cancelProviderPreparation();
            if (!app.auth.takeCancelledProviderPreparation()) return;
            holdPromptAfterPreparationFailure(app, agent);
            debug_trace.logf("provider", "preparation dropped reason=screen_changed switches_provider={}", .{switches_provider});
            app.writeDomainNotice(.{
                .topic = if (switches_provider) "provider" else "auth",
                .tone = .warning,
                .body = if (switches_provider)
                    "Provider not changed: you left this chat before the switch finished. Run /provider again."
                else
                    "Team not changed: you left this chat before the change finished. Open the team list again and choose a team.",
            }, true) catch |err| {
                debug_trace.logf("provider", "preparation drop notice dropped err={s}", .{@errorName(err)});
            };
        }

        /// When the provider or team switch the person started began to
        /// prepare, while it still does. With no prompt waiting, the activity
        /// row shows Working from then. Null with none.
        pub fn switchPreparationStartedMs(app: *App) ?i64 {
            if (comptime !@hasField(App, "auth") or !@hasDecl(@TypeOf(app.auth), "providerPreparationStartedMs")) return null;
            return app.auth.providerPreparationStartedMs();
        }

        /// Writes the notice of a provider or team switch that failed or was
        /// refused, naming what `kept` says stays when fx knows its name
        /// (`failedSwitchText`). A null `kept` writes the notice as it is,
        /// for a variant that tells of no failed switch. `agent` is the one
        /// the switch was for, or null for the agent on screen.
        fn writeSwitchFailure(app: *App, agent: ?*AppAgent, notice: types.SemanticNotice, record: bool, kept: ?SwitchKept) !void {
            const named = (try failedSwitchBody(app, agent, notice.body, kept)) orelse return app.writeDomainNotice(notice, record);
            defer app.alloc.free(named);
            var with_name = notice;
            with_name.body = named;
            try app.writeDomainNotice(with_name, record);
        }

        /// `writeSwitchFailure` for a notice that `writeAuthNotice` writes.
        fn writeSwitchAuthFailure(app: *App, agent: ?*AppAgent, notice: types.SemanticNotice, kept: ?SwitchKept) !void {
            const named = (try failedSwitchBody(app, agent, notice.body, kept)) orelse return writeAuthNotice(app, notice);
            defer app.alloc.free(named);
            var with_name = notice;
            with_name.body = named;
            try writeAuthNotice(app, with_name);
        }

        /// `body` naming what stays after a failed switch, or null when it
        /// keeps its own words. The provider is `agent`'s; the team is the
        /// one of the credential fx uses now (`activeTeamName`). The caller
        /// owns the returned text.
        fn failedSwitchBody(app: *App, agent: ?*AppAgent, body: []const u8, kept: ?SwitchKept) std.mem.Allocator.Error!?[]u8 {
            switch (kept orelse return null) {
                .provider, .team_and_provider => |provider_kept| {
                    const active = activeProviderOf(app, agent) orelse return null;
                    // A configured provider's name borrows `active`, which lives to the end of this block.
                    const name = if (active == .configured) active.label() else provider_catalog.label(active);
                    return failedSwitchText(app.alloc, body, provider_kept, name);
                },
                .team => return failedSwitchText(app.alloc, body, .team, activeTeamName(app)),
            }
        }

        fn activeProviderOf(app: *App, agent: ?*AppAgent) ?model_provider.ProviderId {
            if (comptime !provider_runtime.supported(App)) return null;
            return if (agent) |owner| provider_runtime.providerOf(app, owner) else provider_runtime.provider(app);
        }

        /// Returns whether the runtime's persisted route binding has already
        /// moved to a different Vercel team than the currently active credential
        /// (for example after an SSO grant saved `team_sso` while the live
        /// credential is still `team-one`), so failure notices never falsely say
        /// `"Still using team-one."` (`F-013`, `J-13`).
        fn savedRouteMovedFromActive(app: *App) bool {
            const binding = authRouteBinding(app) orelse return false;
            if (comptime !@hasDecl(@TypeOf(app.auth), "gatewayCredential")) return false;
            const credential = app.auth.gatewayCredential() orelse return false;
            if (comptime @hasField(@TypeOf(credential), "source")) {
                if (credential.source != .fx_login) return false;
            }
            const key = (binding.keyAlloc(app.alloc) catch return false) orelse return false;
            defer app.alloc.free(key);
            const bound_team = if (std.mem.findScalar(u8, key, '.')) |dot| key[dot + 1 ..] else key;
            if (bound_team.len == 0 or std.mem.eql(u8, bound_team, "_")) return false;
            if (comptime @hasField(@TypeOf(credential), "gateway_team")) {
                if (credential.gateway_team) |active_id| {
                    if (std.mem.eql(u8, bound_team, active_id)) return false;
                }
            }
            if (comptime @hasField(@TypeOf(credential), "team_slug")) {
                if (credential.team_slug) |active_slug| {
                    if (std.mem.eql(u8, bound_team, active_slug)) return false;
                }
            }
            return true;
        }

        fn teamFailureKept(app: *App) ?SwitchKept {
            return if (savedRouteMovedFromActive(app)) null else .team;
        }

        fn teamFailureBody(app: *App, body: []const u8) []const u8 {
            return if (savedRouteMovedFromActive(app)) stripTeamUnchangedSentence(body) else body;
        }

        /// The Vercel team of the credential fx uses now, never of a saved
        /// login fx does not use, by the name the status view shows
        /// (`types.displayGatewayTeam`), or null when that credential has no
        /// team or no valid name for it.
        fn activeTeamName(app: *App) ?[]const u8 {
            if (comptime !@hasField(App, "auth") or !@hasDecl(@TypeOf(app.auth), "gatewayCredential")) return null;
            const credential = app.auth.gatewayCredential() orelse return null;
            if (comptime !@hasField(@TypeOf(credential), "team_slug")) return null;
            return types.displayGatewayTeam(credential.team_slug, credential.gateway_team);
        }

        fn holdPromptAfterPreparationFailure(app: *App, agent: *AppAgent) void {
            if (comptime !agents.hasAgentField(App, "submission")) return;
            if (agent.submission.pending) |*pending| {
                if (pending.phase == .adopted) {
                    pending.phase = .awaiting_auth;
                    // The prompt now waits on the person's sign-in, which holds its clock still.
                    pending.syncClock(io_mod.milliTimestamp());
                    agent.submission.retry_after_auth = app.auth.signInEntryActive();
                    debug_trace.logf("provider", "pending prompt retained after preparation failure", .{});
                    sign_in_trace.recordPromptWaitsForSignIn(agent, pending.draft.turn_id);
                }
            }
        }

        /// Where a finished provider switch lands: `agent`'s own selection.
        /// The first instance's is the app's; every other agent, a subagent
        /// or a fork's instance, keeps its own in its session, so a switch
        /// for it never moves the first instance's provider or model
        /// (`src/core/app/provider_runtime.zig` `replaceSelectionFor`).
        fn adoptProviderSwitch(
            app: *App,
            agent: *AppAgent,
            target: model_provider.ProviderId,
            model: []const u8,
        ) !void {
            if (comptime agents.hasAgentField(App, "session_persistence")) agent.session_persistence.personChose(app.alloc, .pair);
            if (comptime provider_runtime.supported(App) and @hasField(App, "screen_owner")) {
                if (agent != &app.main_agent) {
                    try provider_runtime.replaceSelectionFor(app, agent, target, model);
                    app_agents_runtime.Runtime(App).cancelAllCacheWarmers(app, "provider");
                    endWaitForSwitch(app, agent, target);
                    return;
                }
            }
            var owned = try app.alloc.dupe(u8, model);
            app.provider_selection.adoptOwned(target, &owned);
            app_agents_runtime.Runtime(App).cancelAllCacheWarmers(app, "provider");
            endWaitForSwitch(app, agent, target);
        }

        /// Ends `agent`'s request that waits for the person's answer, once the
        /// switch stored its new provider, so the prompt goes back to the
        /// composer. Every conversation that `requestWaitsForAnswer` lets
        /// switch ends its wait the same way, a second instance's or a fork's
        /// too.
        fn endWaitForSwitch(app: *App, agent: *AppAgent, target: model_provider.ProviderId) void {
            if (comptime !@hasDecl(@TypeOf(agent.worker), "requestRecoveryEnd")) return;
            if (!requestWaitsForAnswer(app, agent)) return;
            debug_trace.logf("provider", "switched while a request waits; the request ends and its prompt goes back to the composer target={t}", .{target});
            agent.worker.requestRecoveryEnd();
        }

        fn finishProviderSwitch(app: *App, agent: *AppAgent, task: *auth_runtime.ProviderPreparation) !bool {
            const request = task.input.intent.provider;
            const target = request.target;
            const intent = request.origin;
            if (task.failure) |err| {
                debug_trace.logf("provider", "preparation failed target={t} err={s}", .{ target, @errorName(err) });
                if (task.credential == null and !hostManagesAuth(app)) {
                    const body = try auth_runtime.preparationFailureText(app.alloc, target, err);
                    defer app.alloc.free(body);
                    try writeSwitchFailure(app, agent, .{
                        .topic = "auth",
                        .tone = .@"error",
                        .body = body,
                    }, true, .provider);
                } else {
                    const failure: model_catalog.Failure = .{ .category = if (err == error.OutOfMemory) .resource_exhausted else .runtime };
                    const body = try providerCatalogFailureText(app.alloc, target, intent == .post_oauth, failure, null);
                    defer app.alloc.free(body);
                    try writeSwitchFailure(app, agent, .{ .topic = "provider", .tone = .@"error", .body = body }, true, .provider);
                }
                return false;
            }
            if (task.credential == null and !hostManagesAuth(app)) {
                if (request.allow_login) {
                    switch (target) {
                        .codex => try beginCodexSignInForProviderSwitch(app, agent),
                        .grok => try beginGrokSignInForProviderSwitch(app, agent),
                        .google => {
                            prepareApiKeyInputBoundary(app);
                            app.auth.openGoogleApiKeyPicker(app.alloc);
                        },
                        .gateway, .configured => {},
                    }
                }
                if (target == .gateway or !request.allow_login) {
                    try writeSwitchFailure(app, agent, .{
                        .topic = "provider",
                        .tone = .warning,
                        .body = if (intent == .post_oauth)
                            "Subscription sign-in completed, but its saved credential is unavailable. The current provider is unchanged."
                        else if (target == .codex)
                            "Run fx login codex, then try switching again."
                        else if (target == .grok)
                            "Run fx login grok, then try switching again."
                        else if (target == .google)
                            credentials.missingGoogleInteractiveMessage(app.alloc)
                        else
                            credentials.missing_interactive_credential_message,
                    }, true, .provider);
                }
                return false;
            }
            const fetched = task.catalog orelse return false;
            task.catalog = null;
            var catalog = switch (fetched) {
                .catalog => |catalog| catalog,
                .failure => |failure| {
                    debug_trace.logf("provider", "catalog rejected provider={t} category={t} http_status={d}", .{ target, failure.category, if (failure.http_status) |code| @backingInt(code) else 0 });
                    const source: ?credentials.Source = if (hostManagesAuth(app)) .host_managed else if (task.credential) |credential| credential.source else null;
                    const body = try providerCatalogFailureText(app.alloc, target, intent == .post_oauth, failure, source);
                    defer app.alloc.free(body);
                    try writeSwitchFailure(app, agent, .{ .topic = "provider", .tone = .@"error", .body = body }, true, .provider);
                    return false;
                },
            };
            defer model_catalog.freeModelCatalog(app.alloc, &catalog);
            const catalog_model = selectCatalogModel(catalog.items, task.input.primary_model, task.input.preferred_model) orelse {
                try writeSwitchFailure(app, agent, .{
                    .topic = "provider",
                    .tone = .@"error",
                    .body = providerFailureMessage(intent, "The target provider returned no supported models. The current provider is unchanged.", "Subscription sign-in completed, but its model catalog returned no supported models. The current provider is unchanged."),
                }, true, .provider);
                return false;
            };
            const pass_change: token_pass.TeamChangeModel = if (target == .gateway) tokenPassChangeFor(app, agent, catalog.items, catalog_model) else .keep;
            const selected_model = tokenPassChangeTarget(pass_change, catalog_model);
            var credential = task.credential;
            task.credential = null;
            defer if (credential) |*value| value.deinit(app.alloc);
            const access: credentials.CatalogAccess = if (hostManagesAuth(app)) .host_managed else credentials.catalogAccessForCredentialAndAccount(credential.?.source, credential.?.token, credential.?.gatewayTeam(), credential.?.accountId());
            const owned_model = try app.alloc.dupe(u8, selected_model);
            defer app.alloc.free(owned_model);

            if (providerWorkBusy(app, agent)) {
                try writeSwitchFailure(app, agent, .{
                    .topic = "provider",
                    .tone = .warning,
                    .body = providerFailureMessage(
                        intent,
                        provider_busy_message,
                        "Subscription sign-in completed, but provider activation is unavailable until active and queued work finishes. The current provider is unchanged.",
                    ),
                }, true, busySwitchKept(intent));
                return false;
            }

            app.model_cache.adoptOwnedCatalog(access, &catalog, task.input.catalog_provider.shows_display_names, task.input.catalog_provider.provider_id);
            try adoptProviderSwitch(app, agent, target, owned_model);
            if (credential) |*value| {
                if (app.auth.adoptCredential(app.alloc, value)) {
                    fanOutAuthInvalidation(app);
                    invalidateVault(app, app.auth.credentialSource(), .switched);
                }
            }

            const body = try app.alloc.print(
                "Switched to {s} with {f}.",
                .{ provider_catalog.label(target), text_utils.terminalSafe(provider_runtime.modelOf(app, agent)) },
            );
            defer app.alloc.free(body);
            try persistAndAnnounceSwitch(app, agent, target, body);
            try noteTokenPassChange(app, agent, pass_change, owned_model, token_pass_check.creditOf(task.credits).status());
            app.shell.render_requests.request(.footer);
            return true;
        }

        /// The model a change of provider or team into `entries`' AI Gateway
        /// team runs `agent` on, for `model`, the one the change would use
        /// otherwise (`token_pass.teamChangeModel`). Only the first instance
        /// can run a default fx chose (`token_pass_check.State.fx_moved_to_default`).
        fn tokenPassChangeFor(app: *App, agent: *const AppAgent, entries: []const model_catalog.ModelCatalogEntry, model: []const u8) token_pass.TeamChangeModel {
            return decideTokenPassChange(app, agent, tokenPassFacts(entries, model), model);
        }

        /// The catalog's facts for `model`; whether fx chose the default is
        /// filled in by `decideTokenPassChange`, which knows the agent.
        fn tokenPassFacts(entries: []const model_catalog.ModelCatalogEntry, model: []const u8) token_pass.TeamChange {
            return tokenPassTeamChange(entries, model, gatewayBuiltinDefault(), false, config_runtime.modelEnvOverride() != null);
        }

        fn decideTokenPassChange(app: *App, agent: *const AppAgent, facts: token_pass.TeamChange, model: []const u8) token_pass.TeamChangeModel {
            var with_agent = facts;
            with_agent.fx_chose_default = if (comptime @hasField(App, "token_pass_check") and @hasField(App, "main_agent"))
                agent == &app.main_agent and app.token_pass_check.fx_moved_to_default
            else
                false;
            const change = token_pass.teamChangeModel(with_agent);
            if (change != .keep) debug_trace.logf("token_pass", "team change moves model={t} from={s}", .{ change, model });
            return change;
        }

        fn gatewayBuiltinDefault() []const u8 {
            return if (comptime @hasDecl(App, "default_gateway_model")) App.default_gateway_model else "";
        }

        fn tokenPassChangeTarget(change: token_pass.TeamChangeModel, model: []const u8) []const u8 {
            return switch (change) {
                .keep => model,
                .pass_default => token_pass.default_model,
                .builtin_default => gatewayBuiltinDefault(),
            };
        }

        /// Says that a change into or out of Token Pass moved `agent` to
        /// `model`, and records for the first instance that fx, not the
        /// user, chose it, so a later change out of Token Pass moves it back
        /// and the start-model notice does not say it again.
        fn noteTokenPassChange(app: *App, agent: *AppAgent, change: token_pass.TeamChangeModel, model: []const u8, credit: token_pass.CreditStatus) !void {
            switch (change) {
                .keep => return,
                .pass_default => if (credit.used_up) {
                    const body = try token_pass.usedUpModelNotice(app.alloc, credit.reset_day);
                    defer app.alloc.free(body);
                    try app.writeDomainNotice(.{ .topic = "", .tone = .neutral, .body = body }, true);
                    try token_pass_runtime.Runtime(App).markCreditPaidReplyTold(app, agent);
                } else {
                    try app.writeDomainNotice(.{ .topic = "", .tone = .neutral, .body = token_pass.default_model_notice }, true);
                },
                .builtin_default => {
                    const body = try app.alloc.print(token_pass.not_active_notice_format, .{model});
                    defer app.alloc.free(body);
                    try app.writeDomainNotice(.{ .topic = "", .tone = .neutral, .body = body }, true);
                },
            }
            if (comptime @hasField(App, "token_pass_check") and @hasField(App, "main_agent")) {
                if (agent != &app.main_agent) return;
                app.token_pass_check.fx_moved_to_default = change == .pass_default;
                app.token_pass_check.default_noted = change == .pass_default;
            }
        }

        /// What the inline `/provider` picker should do after the user chooses to
        /// connect with a Vercel account.
        pub const TeamColumn = enum {
            /// Teams are loaded and ready to render as the next column.
            ready,
            /// No session yet, so the account has to be connected first.
            needs_sign_in,
            /// A session exists but its teams could not be listed. The reason
            /// has already been reported.
            unavailable,
            /// Credential preparation failed, and the reason has already
            /// been reported, so no sign-in begins. The picker still switches
            /// to an ambient OIDC token that is not the credential in use.
            blocked,
        };

        /// Decides the team column from local state, or starts listing the
        /// teams on a worker and returns null; `collectProviderPickerTeams`
        /// in the provider picker resumes the choice with the result.
        pub fn beginTeamsForProviderPicker(app: *App) !?TeamColumn {
            const view = app.auth.pickerView();
            if (view.unavailable_sources.contains(.fx_login)) {
                const body = try auth_runtime.preparationFailureText(app.alloc, .gateway, error.CredentialStorageUnavailable);
                defer app.alloc.free(body);
                try writeAuthNotice(app, .{ .topic = "auth", .tone = .warning, .body = body });
                return .blocked;
            }
            if (comptime @hasDecl(@TypeOf(app.auth), "credentialFailure")) {
                if (app.auth.credentialFailure()) |failure| {
                    if (failure.source == .fx_login and failure.requiresSignIn()) {
                        return .needs_sign_in;
                    }
                }
            }
            if (!view.fx_login_session_available) return .needs_sign_in;
            if (comptime @import("builtin").single_threaded or !@hasDecl(@TypeOf(app.auth), "beginTeamList")) {
                return try finishTeamsForProviderPicker(app, login_flow.loadTeamSelectionWith(app.alloc, app.auth.oauthTransport(), authRouteBinding(app)));
            }
            try app.auth.beginTeamList(app.alloc, .provider_picker, teamCheckFor(app));
            return null;
        }

        pub fn finishTeamsForProviderPicker(app: *App, loaded: anyerror!login_flow.TeamSelection) !TeamColumn {
            var selection = loaded catch |err| {
                debug_trace.logf("auth", "provider picker team load failed err={s}", .{@errorName(err)});
                // A session file that exists but can no longer be refreshed is
                // not a listing failure: there is nothing to list until the
                // user signs in again.
                if (err == error.NoSession or auth_runtime.classifyCredentialFailure(.fx_login, err).requiresSignIn()) {
                    return .needs_sign_in;
                }
                if (err != error.NoTeams and err != error.TeamRequestFailed) {
                    if (err == error.OutOfMemory) return err;
                    const body = try auth_runtime.preparationFailureText(app.alloc, .gateway, err);
                    defer app.alloc.free(body);
                    try writeAuthNotice(app, .{ .topic = "auth", .tone = .warning, .body = body });
                    return .blocked;
                }
                try writeSwitchFailure(app, null, .{
                    .topic = "auth",
                    .tone = if (err == error.NoTeams) .neutral else .@"error",
                    .body = switch (err) {
                        error.NoTeams => "No Vercel teams are available for this account.",
                        else => "Could not reach Vercel to list teams. The current team is unchanged.",
                    },
                }, true, if (err == error.NoTeams) null else .team);
                return .unavailable;
            };
            defer selection.deinit(app.alloc);
            if (selection.teams.items.len == 0) {
                try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .neutral,
                    .body = "No Vercel teams are available for this account.",
                }, true);
                return .unavailable;
            }
            try writeNoUsableTeamNotice(app, selection.teams.items);
            const truncation_warning = selectionTruncationWarning(selection);
            app.auth.adoptTeamSelection(app.alloc, &selection);
            try writeTruncatedTeamsWarning(app, truncation_warning);
            return .ready;
        }

        /// Says when no team of a list that just loaded can serve and no
        /// sign-in can help; the list still opens with each row's mark.
        fn writeNoUsableTeamNotice(app: *App, teams: []const login_flow.Team) !void {
            const body = (try noUsableTeamText(app.alloc, teams)) orelse return;
            defer app.alloc.free(body);
            try app.writeDomainNotice(.{ .topic = "auth", .tone = .warning, .body = body }, true);
        }

        /// The AI Gateway request that checks each team when the list loads.
        fn teamCheckFor(app: *App) ?auth_runtime.GatewayTeamCheck {
            if (comptime !@hasDecl(App, "providerCatalog") or !@hasField(App, "model_cache")) return null;
            // While the gateway endpoint is set, the login goes to no Gateway
            // address, so no team is checked.
            if (credentials.gatewayEndpointRefuses(.fx_login)) return null;
            const provider = app.providerCatalog(.gateway) orelse return null;
            return .{ .catalog_provider = provider, .models_path = app.model_cache.models_path };
        }

        fn beginTeamPicker(app: *App) !void {
            if (!app.auth.pickerView().fx_login_session_available) return;
            if (comptime @import("builtin").single_threaded or !@hasDecl(@TypeOf(app.auth), "beginTeamList")) {
                return finishTeamPicker(app, login_flow.loadTeamSelectionWith(app.alloc, app.auth.oauthTransport(), authRouteBinding(app)));
            }
            // Listing teams can renew the session, and both talk to the
            // network; `collectTeamListFacts` opens the picker.
            try app.auth.beginTeamList(app.alloc, .change_team, teamCheckFor(app));
            app.shell.render_requests.request(.footer);
        }

        /// Hands a finished team list to the screen that asked for it: the
        /// team picker, if the auth picker is still open, or the `/provider`
        /// picker.
        pub fn collectTeamListFacts(app: *App) !void {
            if (comptime !@hasDecl(@TypeOf(app.auth), "takeTeamList")) return;
            try provider_picker_runtime.Runtime(App).collectProviderPickerTeams(app);
            const loaded = app.auth.takeTeamList(.change_team) orelse return;
            if (!app.auth.picker_active) {
                debug_trace.logf("auth", "team list dropped reason=picker_closed", .{});
                var dropped = loaded;
                if (dropped) |*selection| selection.deinit(app.alloc) else |_| {}
                // `teamListLoading` is true for any team list, so an open `/provider`
                // may still show its loading line; redraw it now that the list is gone.
                if (provider_picker_runtime.Runtime(App).hasQuery(app)) app.shell.render_requests.request(.footer);
                return;
            }
            try finishTeamPicker(app, loaded);
        }

        fn finishTeamPicker(app: *App, loaded: anyerror!login_flow.TeamSelection) !void {
            var selection = loaded catch |err| {
                debug_trace.logf("auth", "team picker load failed err={s}", .{@errorName(err)});
                try writeSwitchFailure(app, null, .{
                    .topic = "auth",
                    .tone = .@"error",
                    .body = switch (err) {
                        error.NoSession => "The fx login session is no longer available. Sign in to change teams.",
                        error.NoTeams => "No Vercel teams are available for this account.",
                        else => "Could not load Vercel teams. The current team is unchanged.",
                    },
                }, true, if (err == error.NoSession or err == error.NoTeams) null else .team);
                return;
            };
            defer selection.deinit(app.alloc);
            if (selection.teams.items.len == 0) {
                try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .neutral,
                    .body = "No Vercel teams are available for this account.",
                }, true);
                return;
            }
            const truncation_warning = selectionTruncationWarning(selection);
            try writeNoUsableTeamNotice(app, selection.teams.items);
            app.auth.openTeamPicker(app.alloc, &selection);
            try writeTruncatedTeamsWarning(app, truncation_warning);
            app.shell.render_requests.request(.footer);
        }

        /// What picking row `index` of the loaded team list does, or null
        /// when there is no such row (`team_readiness.pickPlan`).
        pub fn teamPickPlan(app: *App, index: usize) ?team_readiness.PickPlan {
            const selection = app.auth.loadedTeamSelection() orelse return null;
            if (index >= selection.teams.items.len) return null;
            return team_readiness.pickPlan(selection.teams.items[index].state);
        }

        pub const TeamPickOutcome = enum {
            /// fx uses the team now.
            switched,
            /// fx did not switch, and said why, or the switch finishes later.
            not_switched,
            /// fx said why it cannot use the team; the list stays open.
            refusal_shown,
            /// fx started the team's own sign-in (`beginTeamSignIn`).
            sign_in_started,
        };

        /// Carries out a pick of row `index` of the loaded team list. A team
        /// fx knows it cannot use is never sent to, and a team that needs
        /// its own sign-in starts it (`tests/tla/team_readiness/TeamPick.tla`
        /// RefusedNeverCommitted, SsoPickStartsSignIn).
        pub fn chooseTeam(app: *App, agent: *AppAgent, index: usize) !TeamPickOutcome {
            noteProviderChoice(app);
            const plan = teamPickPlan(app, index) orelse return .not_switched;
            switch (plan) {
                .switch_now, .switch_with_warning, .check_first => {
                    return if (try applyTeamChoice(app, agent, index)) .switched else .not_switched;
                },
                .show_refusal => {
                    const team = app.auth.loadedTeamSelection().?.teams.items[index];
                    const refusal = try teamRefusalText(app.alloc, team);
                    defer app.alloc.free(refusal);
                    try writeSwitchFailure(app, agent, .{ .topic = "auth", .tone = .@"error", .body = refusal }, true, .team);
                    return .refusal_shown;
                },
                .sign_in_to_team => {
                    try beginTeamSignIn(app, agent, index);
                    return .sign_in_started;
                },
            }
        }

        /// Starts Vercel's sign-in for row `index`, a team the fx login must
        /// sign in to first, such as one with SAML single sign-on. The old
        /// login stays until the new one can use the team.
        fn beginTeamSignIn(app: *App, agent: *AppAgent, index: usize) !void {
            if (comptime !@hasDecl(@TypeOf(app.auth), "openTeamSignIn")) return;
            if (try refuseCredentialChange(app, agent, .team_choice)) return;
            try app.flushBeforeBlockingExternalWork();
            const selection = app.auth.loadedTeamSelection() orelse return;
            if (index >= selection.teams.items.len) return;
            const team = selection.teams.items[index];
            // Built now: starting the sign-in frees the loaded list.
            const notice = try teamSignInStartText(app.alloc, team);
            defer app.alloc.free(notice);
            var request = try auth_runtime.TeamSignInRequest.init(app.alloc, team, selection.teams.items);
            const started = app.auth.openTeamSignIn(app.alloc, &request, teamCheckFor(app)) catch |err| {
                cancelPromptRetryAfterAuth(app, agent);
                debug_trace.logf("auth", "team sign-in failed to start err={s}", .{@errorName(err)});
                try writeLoginError(app, .fx_login, err);
                return;
            };
            if (!started) return;
            app.shell.render_requests.request(.footer);
            try writeAuthNotice(app, .{ .topic = "auth", .tone = .neutral, .body = notice });
            if (io_mod.getenv("FX_NO_OPEN_BROWSER") == null) try openSignInBrowser(app);
        }

        /// Finishes a team sign-in whose new login `selection` holds: selects
        /// the team when the worker saved the new login, else says why the
        /// old login stays (`tests/tla/team_readiness/TeamPick.tla` SsoSuccessSelectsTeam,
        /// OldLoginKeptOnFailedSso, SwapLossTold).
        fn finishTeamSignIn(
            app: *App,
            agent: *AppAgent,
            request: *const auth_runtime.TeamSignInRequest,
            selection: *login_flow.TeamSelection,
        ) !void {
            if (comptime !@hasDecl(@TypeOf(app.auth), "adoptTeamSelection")) return;
            const new_teams = selection.teams.items;
            const target_index: ?usize = for (new_teams, 0..) |team, index| {
                if (std.mem.eql(u8, team.id, request.target.id)) break index;
            } else null;
            const target_now = if (target_index) |index| new_teams[index] else null;
            const plan = team_readiness.afterTeamSignIn(if (target_now) |team| team.state else null);
            const cancel_requested = if (comptime @hasField(@TypeOf(request.*), "cancel_requested")) request.cancel_requested else false;
            _ = app.auth.popPickerStage(app.alloc);
            if (!team_readiness.savesNewLogin(plan) or selection.session == null) {
                cancelPromptRetryAfterAuth(app, agent);
                const persisted_new_login = selection.session != null or savedRouteMovedFromActive(app);
                if (persisted_new_login) {
                    try writeAuthNotice(app, .{
                        .topic = "auth",
                        .tone = .warning,
                        .body = "The sign-in finished and the new login was saved, but the selected team could not be activated.",
                    });
                    return;
                }
                const body = try teamSignInKeptText(app.alloc, request.target, target_now);
                defer app.alloc.free(body);
                try writeSwitchAuthFailure(app, agent, .{ .topic = "auth", .tone = .@"error", .body = body }, .team);
                return;
            }
            if (cancel_requested) {
                try writeAuthNotice(app, .{
                    .topic = "auth",
                    .tone = .warning,
                    .body = "Sign-in had already started saving before it was cancelled.",
                });
            }
            try app.auth.refreshSourceInventory(app.alloc);
            const teams_truncated = selection.truncation != .none;
            const truncation_warning = selectionTruncationWarning(selection);
            if (try teamsLostText(app.alloc, request.old_teams.items, new_teams, teams_truncated)) |lost| {
                defer app.alloc.free(lost);
                try writeAuthNotice(app, .{ .topic = "auth", .tone = .warning, .body = lost });
            }
            // A saved login means `afterTeamSignIn` found the team.
            app.auth.adoptTeamSelection(app.alloc, selection);
            try writeTruncatedTeamsWarning(app, truncation_warning);
            sign_in_trace.record(.team_sso, false, "outcome=selected", .{});
            _ = try applyTeamChoice(app, agent, target_index.?);
        }

        pub fn applyTeamChoice(app: *App, agent: *AppAgent, index: usize) !bool {
            noteProviderChoice(app);
            if (try refuseCredentialChange(app, agent, .team_choice)) return false;
            if (try rejectFinishingSignInRefresh(app)) return false;
            const selection = app.auth.loadedTeamSelection() orelse return false;
            if (index >= selection.teams.items.len) return false;
            var candidate = selection.validationCredential(app.alloc, index) catch |err| {
                if (err == error.OutOfMemory) return err;
                debug_trace.logf("auth", "team validation credential failed err={s}", .{@errorName(err)});
                app.auth.closePicker(app.alloc);
                cancelPromptRetryAfterAuth(app, agent);
                const raw_body = if (err == error.NoSession)
                    "The fx login for this team list is no longer available. Run /login to sign in again. The current team is unchanged."
                else
                    "That Vercel team is no longer in the team list. Open the team list again and choose a team. The current team is unchanged.";
                try writeSwitchFailure(app, agent, .{
                    .topic = "auth",
                    .tone = .@"error",
                    .body = teamFailureBody(app, raw_body),
                }, true, teamFailureKept(app));
                return false;
            };
            defer candidate.deinit(app.alloc);
            if (comptime @hasDecl(@TypeOf(app.auth), "beginProviderPreparation") and @hasDecl(App, "providerCatalog") and !host_target.is_wasm and !@import("builtin").single_threaded) {
                const catalog_provider = app.providerCatalog(.gateway) orelse return false;
                var settings = config_runtime.loadMergedSettings(app.alloc, app.workspace_root) catch |err| {
                    debug_trace.logf("auth", "team preparation settings failed err={s}", .{@errorName(err)});
                    try writeSwitchFailure(app, agent, .{ .topic = "auth", .tone = .@"error", .body = "Could not load provider preferences. The current team is unchanged." }, true, .team);
                    return false;
                };
                defer settings.deinit(app.alloc);
                try beginPreparation(app, .{
                    .intent = .{ .team = .{ .index = index, .activate_gateway = provider_runtime.providerOf(app, agent) != .gateway } },
                    .preferred_model = config_runtime.modelEnvOverride() orelse settings.models.get(.gateway),
                    .catalog_provider = catalog_provider,
                    .credits_provider = if (comptime @hasDecl(App, "providerCredits"))
                        app.providerCredits(.gateway)
                    else if (comptime @hasDecl(App, "creditsProvider"))
                        app.creditsProvider()
                    else
                        null,
                    .models_path = app.model_cache.models_path,
                    .candidate = candidate,
                });
                return false;
            } else {
                if (comptime @hasDecl(@TypeOf(selection.*), "refreshIfNeededWith") and
                    @hasField(@TypeOf(selection.*), "session") and
                    @hasField(@TypeOf(app.auth), "oauth_transport"))
                {
                    if (selection.session) |session| {
                        if (std.mem.eql(u8, session.access_token, candidate.token)) {
                            const refreshed = selection.refreshIfNeededWith(
                                app.alloc,
                                app.auth.oauth_transport,
                                authRouteBinding(app),
                            ) catch |err| switch (err) {
                                error.OutOfMemory => return error.OutOfMemory,
                                else => blk: {
                                    debug_trace.logf("auth", "team validation refresh failed err={s}", .{@errorName(err)});
                                    break :blk false;
                                },
                            };
                            if (refreshed) {
                                if (selection.validationCredential(app.alloc, index)) |updated| {
                                    candidate.deinit(app.alloc);
                                    candidate = updated;
                                } else |err| {
                                    if (err == error.OutOfMemory) return error.OutOfMemory;
                                    debug_trace.logf("auth", "team validation credential reload failed err={s}", .{@errorName(err)});
                                }
                            }
                        }
                    }
                }
                var validation = try validateTeamCredential(app, candidate);
                defer validation.deinit(app.alloc);
                return finishTeamChoice(app, agent, index, validation, null, false, false);
            }
        }

        fn finishTeamPreparation(app: *App, agent: *AppAgent, task: *auth_runtime.ProviderPreparation) !bool {
            const request = task.input.intent.team;
            if (try rejectBusyProviderWork(app, teamChoiceBusy(app, agent))) return false;
            if (task.failure) |err| debug_trace.logf("auth", "team preparation failed err={s}", .{@errorName(err)});
            const selection = app.auth.loadedTeamSelection() orelse {
                debug_trace.logf("auth", "team preparation discarded reason=selection_closed", .{});
                return false;
            };
            const candidate = task.credential orelse return false;
            if (request.index >= selection.teams.items.len or
                !std.mem.eql(u8, selection.teams.items[request.index].id, candidate.team_id orelse ""))
            {
                debug_trace.logf("auth", "team preparation discarded reason=selection_changed", .{});
                return false;
            }
            if (comptime @TypeOf(selection.*) == login_flow.TeamSelection) {
                _ = task.takeRefreshedTeamSession(app.alloc, selection);
            }
            // While the gateway endpoint is set, the login went to no Gateway
            // address, so the team is kept unchecked for when the setting is
            // removed, and the provider stays as it is.
            if (task.failure) |err| if (err == error.GatewayEndpointInUse) {
                return finishTeamChoice(app, agent, request.index, .{ .accepted = .{} }, null, false, true);
            };
            // No catalog means the request never ended with an answer.
            var validation: TeamCatalogValidation = if (task.catalog) |catalog| try validateTeamCatalog(app, catalog) else .{ .accepted = .{ .unanswered_status = 0 } };
            defer validation.deinit(app.alloc);
            return finishTeamChoice(app, agent, request.index, validation, task, request.activate_gateway, true);
        }

        fn finishTeamChoice(
            app: *App,
            agent: *AppAgent,
            index: usize,
            validation: TeamCatalogValidation,
            prepared: ?*auth_runtime.ProviderPreparation,
            activate_gateway: bool,
            /// A preparation finished this choice, and continues the prompt
            /// it applied for itself (`applyPreparation`).
            from_preparation: bool,
        ) !bool {
            const selection = app.auth.loadedTeamSelection() orelse return false;
            if (index >= selection.teams.items.len) return false;
            const team = selection.teams.items[index];
            // Read before the choice reloads the credential.
            const same_team = teamInUse(app, team);
            const body = try teamChoiceText(app.alloc, team, same_team);
            defer app.alloc.free(body);
            // `closePicker` frees the team list, so each text below is built
            // from `team` before the picker closes.
            if (validation == .rejected) {
                // The row now shows why, and is no longer the default.
                selection.teams.items[index].state = validation.rejected;
                login_flow.traceTeamCheck(index, selection.teams.items[index], 1);
                const refusal = try teamRefusalText(app.alloc, selection.teams.items[index]);
                defer app.alloc.free(refusal);
                app.auth.closePicker(app.alloc);
                cancelPromptRetryAfterAuth(app, agent);
                try writeSwitchFailure(app, agent, .{ .topic = "auth", .tone = .@"error", .body = teamFailureBody(app, refusal) }, true, teamFailureKept(app));
                return false;
            }
            // A switch to AI Gateway needs its model list, so without an
            // answer fx keeps the team and the provider. Checked before the
            // team is saved, so the saved team and the notice agree.
            if (activate_gateway) if (validation.accepted.unanswered_status) |status| {
                debug_trace.logf("auth", "team choice kept reason=provider_switch_unanswered http_status={d}", .{status});
                const refusal = try login_flow.teamUnansweredSwitchText(app.alloc, team.name, status);
                defer app.alloc.free(refusal);
                app.auth.closePicker(app.alloc);
                cancelPromptRetryAfterAuth(app, agent);
                const kept: ?SwitchKept = if (savedRouteMovedFromActive(app)) .provider else .team_and_provider;
                try writeSwitchFailure(app, agent, .{ .topic = "auth", .tone = .@"error", .body = refusal }, true, kept);
                return false;
            };
            // Verify provider-switch preconditions before committing `selection`
            // so `last` never moves when the gateway switch itself will reject (`F-013`).
            if (comptime provider_runtime.supported(App) and @hasDecl(App, "providerCatalog") and @hasDecl(@TypeOf(app.auth), "beginProviderPreparation")) {
                if (activate_gateway) {
                    if (prepared) |task| {
                        const ready_to_switch = if (task.catalog) |fetched| switch (fetched) {
                            .catalog => |catalog| selectCatalogModel(catalog.items, task.input.primary_model, task.input.preferred_model) != null and !providerWorkBusy(app, agent),
                            .failure => false,
                        } else false;
                        if (!ready_to_switch) {
                            task.input.intent = .{ .provider = .{ .target = .gateway, .allow_login = false, .origin = .manual } };
                            _ = try finishProviderSwitch(app, agent, task);
                            return false;
                        }
                    }
                }
            }
            const unanswered_warning = if (validation.accepted.unanswered_status) |status|
                try login_flow.teamUnansweredText(app.alloc, team.name, status)
            else
                null;
            defer if (unanswered_warning) |text| app.alloc.free(text);

            var selected_team = (if (comptime @hasDecl(@TypeOf(selection.*), "selectWith"))
                selection.selectWith(app.alloc, index, authRouteBinding(app))
            else
                selection.select(app.alloc, index)) catch |err| {
                debug_trace.logf("auth", "team change failed err={s}", .{@errorName(err)});
                app.auth.closePicker(app.alloc);
                cancelPromptRetryAfterAuth(app, agent);
                const any_err: anyerror = err;
                const raw_body = switch (any_err) {
                    error.SessionChanged, error.NoSession => "The fx login session changed before the team could be saved.",
                    error.TeamNeedsSignIn => "That Vercel team requires its own sign-in; run /login to sign in to it. The current team is unchanged.",
                    else => "Could not change the Vercel team. The current team is unchanged.",
                };
                try writeSwitchFailure(app, agent, .{
                    .topic = "auth",
                    .tone = .@"error",
                    .body = teamFailureBody(app, raw_body),
                }, true, teamFailureKept(app));
                return false;
            };
            defer selected_team.deinit(app.alloc);
            if (!same_team) app_agents_runtime.Runtime(App).cancelAllCacheWarmers(app, "team");

            const catalog_has_marks = validation.accepted.has_token_pass_marks;
            const credits_snapshot = if (prepared) |task| task.credits else null;
            const credits_answer = if (credits_snapshot) |snapshot| token_pass_check.answerOf(snapshot) else null;
            const credit = token_pass_check.creditOf(credits_snapshot);
            const credit_status = credit.status();
            const team_notice = token_pass.resolveTeamNotice(credits_answer, credit, catalog_has_marks);
            const detail = try token_pass.formatTeamNotice(app.alloc, team_notice, .osc8);
            defer if (detail) |line| app.alloc.free(line);

            if (comptime provider_runtime.supported(App) and @hasDecl(App, "providerCatalog") and @hasDecl(@TypeOf(app.auth), "beginProviderPreparation")) {
                if (activate_gateway) {
                    if (prepared) |task| {
                        task.input.intent = .{ .provider = .{ .target = .gateway, .allow_login = false, .origin = .manual } };
                        if (!try finishProviderSwitch(app, agent, task)) return false;
                        rememberCredentialSource(app, .fx_login);
                        app.auth.closePicker(app.alloc);
                        try app.writeDomainNotice(.{ .topic = "", .tone = .neutral, .body = body, .detail = detail orelse "" }, true);
                        if (unanswered_warning) |text| try app.writeDomainNotice(.{ .topic = "auth", .tone = .warning, .body = text }, true);
                        try token_pass_runtime.Runtime(App).adoptPrepared(app, credits_answer, credit_status, catalog_has_marks);
                        return true;
                    }
                }
            }

            var model_persistence_failed = false;
            const pass_change: token_pass.TeamChangeModel = pass: {
                if (comptime !provider_runtime.supported(App)) break :pass .keep;
                const facts = validation.accepted.token_pass_facts orelse break :pass .keep;
                break :pass decideTokenPassChange(app, agent, facts, validation.accepted.model orelse provider_runtime.model(app));
            };
            const team_model: ?[]const u8 = if (pass_change != .keep) tokenPassChangeTarget(pass_change, "") else validation.accepted.model;
            if (comptime provider_runtime.supported(App)) {
                if (team_model) |selected_model| {
                    const model_changed = !std.mem.eql(u8, provider_runtime.model(app), selected_model);
                    try provider_runtime.replaceModel(app, selected_model);
                    if (same_team and model_changed) {
                        if (comptime agents.hasAgentField(App, "session") and @hasDecl(@FieldType(AppAgent, "session"), "invalidateCacheWarming")) {
                            const target = if (comptime @hasField(App, "screen_owner")) app.screen_owner orelse &app.main_agent else agent;
                            if (target != &app.main_agent) {
                                target.session.invalidateCacheWarming("model", false);
                                if (app_agents_runtime.Runtime(App).firstOpen(app)) app.main_agent.session.invalidateCacheWarming("model", false);
                            } else if (app_agents_runtime.Runtime(App).firstOpen(app)) {
                                target.session.invalidateCacheWarming("model", false);
                            }
                        }
                    }
                    if (comptime @hasDecl(App, "persistRuntimePreferences")) {
                        var persistence = app.persistRuntimePreferences(agent, .{
                            .provider = .gateway,
                            .model = provider_runtime.modelOf(app, agent),
                        });
                        defer persistence.deinit(app.alloc);
                        model_persistence_failed = persistence.settings_error != null or
                            persistence.session_error != null;
                    } else {
                        var persistence = config_runtime.attemptUserPreferences(app.alloc, .{
                            .model_preference = .{
                                .provider = .gateway,
                                .model = provider_runtime.modelOf(app, agent),
                            },
                        });
                        defer persistence.deinit(app.alloc);
                        model_persistence_failed = persistence == .failure;
                    }
                }
            }

            const commit_outcome: TeamCommitOutcome = if (!try selectCredentialSource(app, .fx_login))
                .committed_reload_failed
            else if (model_persistence_failed)
                .committed_model_save_failed
            else
                .committed_and_activated;

            switch (commit_outcome) {
                .kept_previous => unreachable,
                .committed_reload_failed => {
                    app.auth.closePicker(app.alloc);
                    cancelPromptRetryAfterAuth(app, agent);
                    // The team's login applies once the gateway endpoint setting is removed.
                    if (gateway_endpoint.isSet()) rememberCredentialSource(app, .fx_login);
                    try app.writeDomainNotice(if (gateway_endpoint.inUseNote()) |note| .{
                        .topic = "auth",
                        .tone = .neutral,
                        .body = note,
                    } else .{
                        .topic = "auth",
                        .tone = .@"error",
                        .body = "Changed the Vercel team, but the fx login credential could not be loaded.",
                    }, true);
                    return false;
                },
                .committed_model_save_failed, .committed_and_activated => {
                    rememberCredentialSource(app, .fx_login);
                    app.auth.closePicker(app.alloc);
                    try app.writeDomainNotice(if (commit_outcome == .committed_model_save_failed) .{
                        .topic = "auth",
                        .tone = .warning,
                        .body = "The Vercel team changed and a valid model was selected for this run, but the model preference could not be saved.",
                    } else .{
                        .topic = "",
                        .tone = .neutral,
                        .body = body,
                        .detail = detail orelse "",
                    }, true);
                },
            }
            if (unanswered_warning) |text| try app.writeDomainNotice(.{ .topic = "auth", .tone = .warning, .body = text }, true);
            try noteTokenPassChange(app, agent, pass_change, team_model orelse "", credit_status);
            try token_pass_runtime.Runtime(App).adoptPrepared(app, credits_answer, credit_status, catalog_has_marks);
            if (!from_preparation) try resumePromptAfterAuth(app, agent);
            return true;
        }

        /// Whether fx already sends with an fx login on this team, so choosing
        /// it again changes nothing the user should hear about.
        fn teamInUse(app: *App, team: anytype) bool {
            if (comptime !@hasField(@TypeOf(app.auth), "selected_credential")) return false;
            const credential = app.auth.selected_credential orelse return false;
            if (credential.source != .fx_login) return false;
            const current = credential.gatewayTeam() orelse return false;
            if (comptime @hasField(@TypeOf(team), "id")) {
                if (std.mem.eql(u8, current, team.id)) return true;
            }
            return std.mem.eql(u8, current, team.slug);
        }

        /// Sign-in launched from the inline `/provider` picker. Esc must close
        /// the sign-in surface entirely; the legacy staged hub is not the
        /// screen the user came from.
        pub fn beginSignInForProviderPicker(app: *App, agent: *AppAgent) !void {
            noteProviderChoice(app);
            if (try beginSignIn(app, agent, false)) {
                if (comptime @hasDecl(@TypeOf(app.auth), "setSignInFromProviderPicker")) {
                    app.auth.setSignInFromProviderPicker(true);
                }
            }
        }

        fn validateTeamCredential(
            app: *App,
            candidate: credentials.Credential,
        ) std.mem.Allocator.Error!TeamCatalogValidation {
            if (comptime !@hasDecl(App, "providerCatalog")) {
                return .{ .accepted = .{} };
            }
            if (!hostManagesAuth(app) and credentials.gatewayEndpointRefuses(candidate.source)) {
                return .{ .accepted = .{} };
            }
            const access = credentials.catalogAccessAt(candidate, io_mod.milliTimestamp());
            switch (access) {
                .authenticated => {},
                .host_managed => return .{ .accepted = .{ .unanswered_status = 0 } },
                .public_only => |reason| switch (reason) {
                    .fx_login_refresh_required, .credential_refresh_required => return .{ .accepted = .{ .unanswered_status = 0 } },
                    else => {
                        debug_trace.logf("auth", "team catalog validation rejected reason={t}", .{reason});
                        return .{ .rejected = .{ .refused = .{ .reason = .refused, .http_status = 0 } } };
                    },
                },
            }
            const provider = app.providerCatalog(.gateway) orelse return .{ .accepted = .{ .unanswered_status = 0 } };
            var cancelled = std.atomic.Value(bool).init(false);
            const fetched = provider.fetch(app.alloc, .{
                .access = access,
                .endpoint = app.model_cache.models_path,
                .cancel_flag = &cancelled,
                .view = .picker,
            }) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                debug_trace.logf("auth", "team catalog validation failed err={s}", .{@errorName(err)});
                return .{ .accepted = .{ .unanswered_status = 0 } };
            };
            defer if (fetched == .catalog) {
                var owned = fetched.catalog;
                model_catalog.freeModelCatalog(app.alloc, &owned);
            };
            return validateTeamCatalog(app, fetched);
        }

        fn validateTeamCatalog(app: *App, fetched: model_catalog.ProviderResult) std.mem.Allocator.Error!TeamCatalogValidation {
            return switch (fetched) {
                .failure => |failure| result: {
                    debug_trace.logf("auth", "team catalog failed category={t} http_status={d}", .{ failure.category, if (failure.http_status) |code| @backingInt(code) else 0 });
                    // The pick's request is the team's last try: a passing
                    // failure switches with a warning, a lasting one refuses.
                    const last_try = team_readiness.max_tries_per_team - 1;
                    break :result switch (team_readiness.afterAnswer(last_try, auth_runtime.answerOfCatalogFailure(failure))) {
                        .settled => |state| switch (state) {
                            .refused => .{ .rejected = state },
                            .busy => |busy| .{ .accepted = .{ .unanswered_status = busy.http_status } },
                            .usable, .unchecked, .needs_team_sign_in => .{ .accepted = .{ .unanswered_status = 0 } },
                        },
                        .retry_after_ms => .{ .accepted = .{ .unanswered_status = 0 } },
                    };
                },
                .catalog => |catalog_value| result: {
                    const catalog = catalog_value;
                    if (catalog.items.len == 0) break :result .{ .rejected = .{ .refused = .{ .reason = .no_models, .http_status = 200 } } };
                    var has_token_pass_marks = false;
                    for (catalog.items) |entry| {
                        if (entry.token_pass) {
                            has_token_pass_marks = true;
                            break;
                        }
                    }
                    if (comptime provider_runtime.supported(App)) {
                        const current_model = provider_runtime.model(app);
                        for (catalog.items) |entry| {
                            if (std.mem.eql(u8, entry.id, current_model)) {
                                break :result .{ .accepted = .{
                                    .has_token_pass_marks = has_token_pass_marks,
                                    .token_pass_facts = tokenPassFacts(catalog.items, current_model),
                                } };
                            }
                        }
                        break :result .{
                            .accepted = .{
                                .model = try app.alloc.dupe(u8, catalog.items[0].id),
                                .has_token_pass_marks = has_token_pass_marks,
                                .token_pass_facts = tokenPassFacts(catalog.items, catalog.items[0].id),
                            },
                        };
                    }
                    break :result .{ .accepted = .{ .has_token_pass_marks = has_token_pass_marks } };
                },
            };
        }

        /// Returns whether the sign-in opened.
        fn beginSignIn(app: *App, agent: *AppAgent, from_root: bool) !bool {
            noteProviderChoice(app);
            if (try refuseCredentialChange(app, agent, .{ .sign_in = .gateway })) return false;
            try app.flushBeforeBlockingExternalWork();

            const opened = if (from_root)
                app.auth.openSignInPickerFromRoot(app.alloc)
            else
                app.auth.openSignInPicker(app.alloc);
            const started = opened catch |err| {
                cancelPromptRetryAfterAuth(app, agent);
                debug_trace.logf("auth", "login failed err={s}", .{@errorName(err)});
                try writeLoginError(app, .fx_login, err);
                return false;
            };
            if (!started) return false;
            app.shell.render_requests.request(.footer);
            // Open the browser as soon as the device code is ready instead of
            // waiting for Enter; Enter stays as a manual re-open, and
            // FX_NO_OPEN_BROWSER opts out for headless/SSH sessions.
            if (io_mod.getenv("FX_NO_OPEN_BROWSER") == null) try openSignInBrowser(app);
            return true;
        }

        /// Shows the device code the sign-in worker just prepared and opens
        /// the browser for it, as beginSignIn does for a code ready at once.
        fn openPreparedSignInBrowser(app: *App) !void {
            if (comptime !@hasDecl(@TypeOf(app.auth), "takeSignInBrowserPending")) return;
            if (!app.auth.takeSignInBrowserPending()) return;
            app.shell.render_requests.request(.footer);
            if (io_mod.getenv("FX_NO_OPEN_BROWSER") == null) try openSignInBrowser(app);
        }

        /// Opens the sign-in page in the browser off the input loop
        /// (`app_host_calls.zig`). The page stays on screen to copy, so an
        /// open that fails leaves the person the URL, and the tick only
        /// traces it (`collectSignInBrowserFacts`). While an open still runs,
        /// another starts nothing. A test app with no jobs opens in place.
        fn openSignInBrowser(app: *App) !void {
            const url = (try app.auth.signInBrowserUrlAlloc(app.alloc)) orelse return;
            defer app.alloc.free(url);
            if (comptime @hasField(App, "host_calls")) {
                var call = try app_host_calls.OpenUrl.init(app.urlOpener(), url);
                app.host_calls.sign_in_open.begin(app.alloc, call) catch |err| {
                    call.deinit();
                    debug_trace.logf("auth", "login browser open not started err={s}", .{@errorName(err)});
                };
                return;
            }
            if (!try app.urlOpener().open(app.alloc, url)) {
                debug_trace.logf("auth", "login browser launcher failed", .{});
            }
        }

        /// The end of a sign-in page open, once it ended: the page shows its
        /// URL either way, so a failed open is only traced.
        pub fn collectSignInBrowserFacts(app: *App) void {
            if (comptime !@hasField(App, "host_calls")) return;
            var call = app.host_calls.sign_in_open.take() orelse return;
            defer call.deinit();
            if (!call.opened) debug_trace.logf("auth", "login browser launcher failed", .{});
        }

        pub fn selectCredentialSource(app: *App, source: credentials.Source) !bool {
            const changed = (try app.auth.selectSource(app.alloc, source)) orelse return false;
            if (changed) invalidateVault(app, source, .switched);
            applyCredentialChange(app, changed);
            return true;
        }

        fn refreshFxLoginCredentialIfNeeded(app: *App) !void {
            const change = try app.auth.refreshSelectedCredentialIfNeeded(app.alloc);
            applyCredentialRefreshChange(app, change);
        }

        /// Adopts a credential a background task renewed off the input loop.
        /// A renewal that switched account authority is dropped; the next
        /// prompt's own check then reports the change.
        pub fn adoptRenewedCredential(app: *App, renewed: *const credentials.Credential) !void {
            if (app.auth.storedCredentialChange(renewed.*) == .authority) {
                debug_trace.logf("auth", "renewed credential dropped reason=authority_changed source={t}", .{renewed.source});
                return;
            }
            var owned = try renewed.clone(app.alloc);
            defer owned.deinit(app.alloc);
            applyCredentialRefreshChange(app, app.auth.adoptPreparedCredential(app.alloc, &owned));
        }

        fn applyCredentialRefreshChange(
            app: *App,
            change: auth_transition.CredentialChange,
        ) void {
            if (change == .none) return;
            if (change == .authority) {
                app_agents_runtime.Runtime(App).cancelAllCacheWarmers(app, "credential_authority");
                fanOutAuthInvalidation(app);
                invalidateVault(app, app.auth.credentialSource(), .switched);
            } else {
                invalidateVault(app, app.auth.credentialSource(), .refreshed);
            }
            if (app.auth.modelCatalogAccess().authorizationCredential() == null) return;
            if (change == .authority) app.model_cache.reset();
            if (comptime @hasDecl(App, "startModelCacheWarmup")) {
                app.startModelCacheWarmup();
            }
        }

        pub fn admitPromptCredential(app: *App, agent: *AppAgent) !bool {
            if (comptime !oauthAuthEnabled(App)) {
                if (app.auth.apiKey() != null) return true;
                if (compactionOwnsCredentialFeedback(app, agent)) return false;
                try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .warning,
                    .body = "Missing authentication credential. Supply an API key or auth provider through createFxTerminal().",
                }, true);
                return false;
            }
            if (!try ensurePromptCredential(app, agent)) return false;
            return preparePromptCredential(app, agent);
        }

        /// Admits a prompt that queues behind active work without waiting on
        /// the network. A credential past its refresh deadline still admits,
        /// because the worker refreshes it before the turn's first request.
        /// Only a failure that needs a new sign-in stops the prompt here.
        pub fn admitQueuedPromptCredential(app: *App, agent: *AppAgent) !bool {
            if (comptime host_target.is_wasm or !oauthAuthEnabled(App)) return admitPromptCredential(app, agent);
            if (!try ensurePromptCredential(app, agent)) return false;
            if (comptime @hasDecl(@TypeOf(app.auth), "credentialFailure")) {
                if (app.auth.credentialFailure()) |failure| {
                    if (failure.requiresSignIn()) {
                        try beginCredentialRepair(app, agent, failure);
                        return false;
                    }
                }
            }
            if (app.auth.queuedPromptCredential() != null) return true;
            return recoverPromptCredentialRefreshFailure(app, agent, error.CredentialRefreshUnavailable);
        }

        pub fn startPromptCredentialPrewarm(app: *App) void {
            if (comptime @hasDecl(@TypeOf(app.auth), "providerPreparationPending")) {
                if (app.auth.providerPreparationPending()) return;
            }
            if (comptime !@hasDecl(@TypeOf(app.auth), "beginPromptCredentialRefresh")) return;
            if (comptime provider_runtime.supported(App)) {
                if (!model_provider.authorizesCredential(provider_runtime.provider(app), app.auth.credentialSource())) return;
            }
            const outcome = app.auth.beginPromptCredentialRefresh();
            debug_trace.logf(
                "auth",
                "prompt credential prewarm start outcome={s}",
                .{@tagName(outcome)},
            );
        }

        /// What a prompt waits for while a switch the person started
        /// prepares its sign-in: a provider switch or a team switch, read
        /// from the preparation's own intent. Null with none.
        fn preparationWait(app: *App) ?wait.Name {
            if (comptime !@hasDecl(@TypeOf(app.auth), "providerPreparationKind")) return null;
            return switch (app.auth.providerPreparationKind() orelse return null) {
                .provider => .switching_provider,
                .team => .switching_team,
            };
        }

        pub fn resetPromptRefreshThrottle(app: *App) void {
            prompt_refresh_throttles.reset(@intFromPtr(&app.auth));
        }

        fn promptThrottleTurnId(agent: *const AppAgent) u64 {
            if (comptime !agents.hasAgentField(App, "submission")) return 0;
            return if (agent.submission.pending) |pending| pending.draft.turn_id else 0;
        }

        fn selectedFxLoginMissingTeam(app: *App) bool {
            if (app.auth.credentialSource() != .fx_login) return false;
            const Auth = @TypeOf(app.auth);
            if (comptime !@hasField(Auth, "selected_credential")) return false;
            const credential = app.auth.selected_credential orelse return false;
            if (credential.source != .fx_login) return false;
            // Let an expired/refresh-due fx login run its refresh and repair
            // path before asking the user to pick a Vercel team.
            if (comptime @hasDecl(@TypeOf(credential), "needsRefreshAt")) {
                if (credential.needsRefreshAt(io_mod.milliTimestamp())) return false;
            }
            const team = credential.gatewayTeam() orelse return true;
            return !types.validGatewayTeam(team);
        }

        fn rejectTeamlessFxLogin(app: *App, agent: *AppAgent) !PendingPromptCredentialReadiness {
            resetPromptRefreshThrottle(app);
            if (comptime @hasDecl(@TypeOf(app.auth), "cancelPromptCredentialRefresh")) {
                app.auth.cancelPromptCredentialRefresh();
            }
            if (!compactionOwnsCredentialFeedback(app, agent)) {
                try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .warning,
                    .body = "Select a Vercel team before sending a prompt. Run /login or choose a team to continue.",
                }, true);
                const Auth = @TypeOf(app.auth);
                if (comptime @hasDecl(Auth, "pickerView") and @hasDecl(Auth, "oauthTransport")) {
                    const picker = app.auth.pickerView();
                    if (picker.fx_login_session_available and !picker.active) {
                        if (comptime @hasDecl(Auth, "openPickerForProvider")) {
                            app.auth.openPickerForProvider(app.alloc, .gateway);
                        }
                        try beginTeamPicker(app);
                    }
                }
                app.shell.render_requests.request(.footer);
            }
            return .rejected;
        }

        pub fn collectPendingPromptCredential(
            app: *App,
            agent: *AppAgent,
        ) !PendingPromptCredentialReadiness {
            return collectPendingPromptCredentialAt(app, agent, io_mod.milliTimestamp());
        }

        fn collectPendingPromptCredentialAt(
            app: *App,
            agent: *AppAgent,
            now_ms: i64,
        ) !PendingPromptCredentialReadiness {
            if (startupCredentialPending(app)) return .{ .pending = .reading_keychain };
            if (preparationWait(app)) |name| return .{ .pending = name };
            if (comptime host_target.is_wasm) {
                return if (try admitPromptCredential(app, agent)) .current else .rejected;
            }
            if (!try ensurePromptCredential(app, agent)) {
                resetPromptRefreshThrottle(app);
                return .rejected;
            }
            const source = app.auth.credentialSource() orelse {
                resetPromptRefreshThrottle(app);
                return .rejected;
            };
            if (!credentials.sourceRefreshable(source)) {
                resetPromptRefreshThrottle(app);
                return if (app.auth.gatewayCredential() != null) .current else .rejected;
            }

            const throttle_key = @intFromPtr(&app.auth);
            const turn_id = promptThrottleTurnId(agent);
            var refresh = app.auth.pollPromptCredentialRefresh();
            defer refresh.deinit();
            switch (refresh) {
                .idle => {
                    switch (prompt_refresh_throttles.check(throttle_key, turn_id, now_ms)) {
                        .allow => {},
                        .backoff => return .{ .pending = .refreshing_sign_in },
                        .exhausted => {
                            prompt_refresh_throttles.reset(throttle_key);
                            _ = try recoverPromptCredentialRefreshFailure(app, agent, error.CredentialRefreshUnavailable);
                            return .rejected;
                        },
                    }
                    switch (app.auth.beginPromptCredentialRefresh()) {
                        .started => {
                            prompt_refresh_throttles.recordAttempt(throttle_key, turn_id, now_ms);
                            return .{ .pending = .refreshing_sign_in };
                        },
                        .pending => return .{ .pending = .refreshing_sign_in },
                        .not_needed => {
                            prompt_refresh_throttles.reset(throttle_key);
                            if (selectedFxLoginMissingTeam(app)) return rejectTeamlessFxLogin(app, agent);
                            return if (app.auth.gatewayCredential() != null) .current else .rejected;
                        },
                        .failed => {
                            prompt_refresh_throttles.reset(throttle_key);
                            return refreshTaskUnavailable(app, agent);
                        },
                    }
                },
                .pending => return .{ .pending = .refreshing_sign_in },
                .failed => |failure| {
                    prompt_refresh_throttles.reset(throttle_key);
                    _ = try recoverCredentialFailure(app, agent, failure.source, failure.err);
                    return .rejected;
                },
                .ready => |*refreshed| {
                    var owned = try refreshed.clone(app.alloc);
                    defer owned.deinit(app.alloc);
                    const refreshed_current = !owned.needsRefreshAt(now_ms);
                    const refreshed_teamless = refreshed_current and owned.source == .fx_login and
                        (owned.gatewayTeam() == null or !types.validGatewayTeam(owned.gatewayTeam().?));
                    const change = app.auth.adoptPreparedCredential(app.alloc, &owned);
                    applyCredentialRefreshChange(app, change);
                    if (refreshed_teamless or selectedFxLoginMissingTeam(app)) {
                        return rejectTeamlessFxLogin(app, agent);
                    }
                    if (app.auth.gatewayCredential() != null) {
                        prompt_refresh_throttles.reset(throttle_key);
                        return .current;
                    }
                    if (prompt_refresh_throttles.check(throttle_key, turn_id, now_ms) == .exhausted) {
                        prompt_refresh_throttles.reset(throttle_key);
                        _ = try recoverPromptCredentialRefreshFailure(app, agent, error.CredentialRefreshUnavailable);
                        return .rejected;
                    }
                    return .{ .pending = .refreshing_sign_in };
                },
            }
        }

        pub fn retryPendingPromptCredential(
            app: *App,
            agent: *AppAgent,
        ) !PendingPromptCredentialReadiness {
            resetPromptRefreshThrottle(app);
            if (startupCredentialPending(app)) return .{ .pending = .reading_keychain };
            if (preparationWait(app)) |name| return .{ .pending = name };
            if (comptime host_target.is_wasm) {
                return if (try admitPromptCredential(app, agent)) .current else .rejected;
            }
            if (!try ensurePromptCredential(app, agent)) return .rejected;
            if (comptime @hasDecl(@TypeOf(app.auth), "credentialFailure")) {
                if (app.auth.credentialFailure()) |failure| {
                    // Neither case reaches the network: a sign-in failure opens
                    // the repair, and a source fx cannot refresh only rereads
                    // what it holds. Every other source refreshes on the
                    // background task below, which reports its own failure.
                    if (!failure.retryable() and
                        (failure.requiresSignIn() or !credentials.sourceRefreshable(failure.source)))
                    {
                        return if (try preparePromptCredential(app, agent)) .current else .rejected;
                    }
                }
            }
            app.auth.cancelPromptCredentialRefresh();
            return switch (app.auth.beginPromptCredentialRefresh()) {
                .started, .pending => .{ .pending = .refreshing_sign_in },
                .not_needed => if (selectedFxLoginMissingTeam(app))
                    rejectTeamlessFxLogin(app, agent)
                else if (app.auth.gatewayCredential() != null)
                    .current
                else
                    .rejected,
                .failed => refreshTaskUnavailable(app, agent),
            };
        }

        /// The refresh thread could not start. Refreshing here instead would
        /// hold the input loop on the network, so the prompt waits for the
        /// user to retry, as after any temporary refresh failure.
        fn refreshTaskUnavailable(app: *App, agent: *AppAgent) !PendingPromptCredentialReadiness {
            _ = try recoverPromptCredentialRefreshFailure(app, agent, error.CredentialRefreshTaskUnavailable);
            return .rejected;
        }

        fn preparePromptCredential(app: *App, agent: *AppAgent) !bool {
            if (comptime @hasDecl(@TypeOf(app.auth), "credentialFailure")) {
                if (app.auth.credentialFailure()) |failure| {
                    if (failure.requiresSignIn()) {
                        try beginCredentialRepair(app, agent, failure);
                        return false;
                    }
                }
            }
            for (0..2) |_| {
                refreshFxLoginCredentialIfNeeded(app) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => return recoverPromptCredentialRefreshFailure(app, agent, err),
                };
                if (app.auth.gatewayCredential() != null) return true;
            }
            return recoverPromptCredentialRefreshFailure(app, agent, error.CredentialRefreshUnavailable);
        }

        fn beginCredentialRepair(
            app: *App,
            agent: *AppAgent,
            failure: auth_runtime.CredentialFailure,
        ) !void {
            requestPromptRetryAfterAuth(app, agent);
            switch (failure.source) {
                .fx_login => _ = try beginSignIn(app, agent, false),
                .chatgpt_subscription => _ = try beginChatGptSignIn(app, agent),
                .grok_subscription => _ = try beginGrokSignIn(app, agent),
                .google_subscription => _ = try beginGoogleSignIn(app, agent),
                .vercel_oidc_token,
                .ai_gateway_api_key,
                .stored_key,
                .gemini_api_key,
                .host_managed,
                .configured,
                => {},
            }
        }

        fn requestPromptRetryAfterAuth(app: *App, agent: *AppAgent) void {
            if (comptime @hasDecl(App, "requestPromptRetryAfterAuth")) {
                app.requestPromptRetryAfterAuth(agent);
            }
        }

        fn cancelPromptRetryAfterAuth(app: *App, agent: *AppAgent) void {
            if (comptime @hasDecl(App, "cancelPromptRetryAfterAuth")) {
                app.cancelPromptRetryAfterAuth(agent);
            }
        }

        fn resumePromptAfterAuth(app: *App, agent: *AppAgent) !void {
            continueRequestsWaitingForSignIn(app, agent);
            if (comptime @hasDecl(App, "resumePromptAfterAuth")) {
                try app.resumePromptAfterAuth(agent);
            }
        }

        /// Whether `agent`'s turn keeps its provider from changing: a request
        /// on the wire, or one that can send again on its own. A request that
        /// waits for the person's answer sends again only when they answer,
        /// so a switch is safe; it ends that wait (`adoptProviderSwitch`).
        fn turnBlocksProviderSwitch(app: *App, agent: *AppAgent) bool {
            return agent.stream.active and !requestWaitsForAnswer(app, agent);
        }

        /// Whether `agent`'s request waits for the person's answer, in any
        /// conversation but a subagent's, after a failure other than an
        /// expired sign-in, such as a
        /// refusal or running out of credits, with no answer given yet. A
        /// subagent's wait continues on its own pick instead
        /// (`tests/tla/subagent/ViewWaits.tla` ModelChosen). The provider
        /// picker shows and takes keys during the turn only then.
        pub fn requestWaitsForAnswer(app: *App, agent: *const AppAgent) bool {
            if (comptime agents.hasAgentField(App, "role")) {
                if (agent.role == .subagent) return false;
            }
            return waitsForPersonAnswer(app, agent);
        }

        /// Whether `agent`'s request, a subagent's too, waits for the
        /// person's answer after a failure other than an expired sign-in,
        /// with no answer given yet. Such a request sends nothing until they
        /// answer.
        fn waitsForPersonAnswer(app: *App, agent: *const AppAgent) bool {
            if (comptime !@hasField(AppAgent, "worker")) return false;
            if (comptime !@hasDecl(@TypeOf(agent.worker), "requestRecoveryEnd")) return false;
            // The status row may still show a wait the person answered.
            if (agent.worker.recoveryAnswerUnread()) return false;
            if (comptime @hasDecl(App, "agentWaitsForAnswer")) return app.agentWaitsForAnswer(agent);
            if (comptime !@hasField(App, "shell")) return false;
            if (comptime !@hasDecl(@TypeOf(app.shell), "worker_status_state")) return false;
            const Returned = @TypeOf(app.shell.worker_status_state());
            const State = switch (@typeInfo(Returned)) {
                .pointer => |pointer| pointer.child,
                else => Returned,
            };
            // Test apps whose status row keeps no state have no wait to read.
            const has_state = switch (@typeInfo(State)) {
                .@"struct", .@"union", .@"enum", .@"opaque" => @hasDecl(State, "waitsForAnswer"),
                else => false,
            };
            if (comptime !has_state) return false;
            return app.shell.worker_status_state().waitsForAnswer();
        }

        /// The sign-in is the profile's, so every request that waits for it
        /// continues with it: `agent`'s, and each other agent's on the same
        /// provider, such as the turn a `/fork` left waiting in its own
        /// session (`forkAtSelection` in `app_session_runtime.zig`).
        /// The sign-in applied the credential of `agent`'s provider,
        /// switching it first when the sign-in was for another, so an agent
        /// on another provider waits for its own sign-in still. Each agent is
        /// asked once.
        fn continueRequestsWaitingForSignIn(app: *App, agent: *AppAgent) void {
            continueSignInWaiters(app, agent, signInProviderOf(app, agent));
        }

        /// Continues each request that waits for the sign-in of `provider`,
        /// each once (`signInWaiters`). A sign-in that must switch `agent` to
        /// `provider` continues them at once, before the switch, since the
        /// login it saved is all they wait for: a switch that fails, such as
        /// on a model list that does not answer, holds back none of them.
        fn continueSignInWaiters(app: *App, agent: *AppAgent, provider: ?model_provider.ProviderId) void {
            // The sign-in and its team choice are done: a request that enters
            // sign-in wait after this point may take the stored login instead
            // of skipping it forever as `saved_by_this_session`.
            if (comptime @hasDecl(@TypeOf(app.auth), "clearSavedSignInToken")) {
                app.auth.clearSavedSignInToken();
            }
            if (comptime !@hasDecl(@TypeOf(agent.worker), "requestRecoveryContinue")) return;
            var waiters = signInWaiters(app, agent, provider);
            while (waiters.next()) |waiter| {
                debug_trace.logf("auth", "signed in; continuing the waiting request", .{});
                waiter.worker.requestRecoveryContinue();
            }
        }

        /// A sign-in of `source` ended without a credential: each request
        /// that waits for it, `agent`'s and each other agent's on its
        /// provider, stops waiting for it and tries its saved login once.
        /// Returns whether any request waited.
        fn closeRecoverySignIns(app: *App, agent: *AppAgent, source: credentials.Source) bool {
            var waiters = signInWaiters(app, agent, signInProviderFor(source));
            var closed: usize = 0;
            while (waiters.next()) |waiter| {
                if (comptime @hasDecl(@TypeOf(waiter.worker), "requestRecoverySignInClosed")) {
                    waiter.worker.requestRecoverySignInClosed();
                }
                closed += 1;
            }
            if (closed > 0) debug_trace.logf("auth", "recovery sign-in closed; the waiting request tries its saved login source={t} waiting={d}", .{ source, closed });
            return closed > 0;
        }

        /// The provider whose account a sign-in of `source` signs in to,
        /// whose requests `beginRecoverySignIn` opens that sign-in for.
        fn signInProviderFor(source: credentials.Source) ?model_provider.ProviderId {
            return switch (source) {
                .fx_login => .gateway,
                .chatgpt_subscription => .codex,
                .grok_subscription => .grok,
                .google_subscription => .google,
                .vercel_oidc_token, .ai_gateway_api_key, .stored_key, .gemini_api_key, .host_managed, .configured => null,
            };
        }

        /// The provider whose sign-in `agent`'s request would wait for: the
        /// one it runs on, or none when the app keeps no provider of its own.
        fn signInProviderOf(app: *App, agent: *AppAgent) ?model_provider.ProviderId {
            if (comptime !provider_runtime.supported(App)) return null;
            return provider_runtime.providerOf(app, agent);
        }

        /// Every agent whose request waits for the sign-in of `provider`,
        /// each once: `agent`, which the sign-in is for, first, then the
        /// first instance and each hosted agent, on screen or hidden. Null
        /// `provider` matches `agent` alone. The one list a sign-in that
        /// completes continues and one whose code expires closes.
        fn signInWaiters(app: *App, agent: *AppAgent, provider: ?model_provider.ProviderId) SignInWaiters {
            return .{ .app = app, .agent = agent, .provider = provider };
        }

        const SignInWaiters = struct {
            app: *App,
            agent: *AppAgent,
            provider: ?model_provider.ProviderId,
            /// 0 is `agent`, 1 the first instance, and each next one a
            /// hosted agent in `child_agents` order.
            position: usize = 0,

            fn next(self: *SignInWaiters) ?*AppAgent {
                while (self.nextCandidate()) |candidate| {
                    if (self.waits(candidate)) return candidate;
                }
                return null;
            }

            fn nextCandidate(self: *SignInWaiters) ?*AppAgent {
                while (true) {
                    const position = self.position;
                    self.position += 1;
                    if (position == 0) return self.agent;
                    if (comptime !@hasField(App, "child_agents")) return null;
                    if (self.provider == null) return null;
                    const found: *AppAgent = if (position == 1)
                        &self.app.main_agent
                    else if (position - 2 < self.app.child_agents.items.len)
                        &self.app.child_agents.items[position - 2].agent
                    else
                        return null;
                    if (found != self.agent) return found;
                }
            }

            fn waits(self: *SignInWaiters, candidate: *AppAgent) bool {
                if (self.provider) |provider| {
                    if (comptime provider_runtime.supported(App)) {
                        if (!provider_runtime.providerOf(self.app, candidate).eql(provider)) return false;
                    }
                }
                return requestWaitsForSignIn(self.app, candidate);
            }
        };

        /// Whether the sign-in picker shows over the screen's running turn
        /// and takes its keys and pastes: the turn waits for the sign-in fx
        /// opened for it, or for the person's answer after another failure,
        /// when `/provider` and `/login` may switch (`requestWaitsForAnswer`).
        /// A sign-in a view opened for a subagent's wait shows over any turn:
        /// it is not that turn's, and the card it stands for is hidden while
        /// it is open. The footer draws by this rule and the input routes by
        /// it, so a picker on screen always takes what the person types or
        /// pastes, a sign-in code too (R1.8, R4.8).
        pub fn signInPickerShowsDuringTurn(app: *App, agent: *const AppAgent) bool {
            if (comptime @hasDecl(App, "signInShowsForSubagent")) {
                if (app.signInShowsForSubagent()) return true;
            }
            if (comptime !@hasField(App, "shell") or !@hasDecl(@TypeOf(app.shell), "worker_status_state")) return false;
            return app.shell.worker_status_state().waitsForSignIn() or requestWaitsForAnswer(app, agent);
        }

        /// Whether `agent`'s own wait is for a sign-in. A view signs in for the
        /// subagent that waits, which may be hidden, so this reads that
        /// agent's row and never the screen's.
        fn requestWaitsForSignIn(app: *App, agent: *AppAgent) bool {
            if (comptime @hasDecl(App, "agentWaitsForSignIn")) return app.agentWaitsForSignIn(agent);
            if (comptime !@hasDecl(@TypeOf(app.shell), "worker_status_state")) return false;
            return app.shell.worker_status_state().waitsForSignIn();
        }

        /// `agent`'s own request waits for the sign-in of `provider`, the one
        /// `agent` runs on: a sign-in renews the credential that request sends
        /// with, so `agent`'s own waiting turn does not hold it back. Another
        /// agent's wait does not lift the admission, which guards `agent`'s own
        /// work, preparation, and admitted prompt (`refuseCredentialChange`,
        /// R4.8); `renewsWaitingRequest` answers for a sign-in that completed.
        fn renewsOwnWaitingRequest(app: *App, agent: *AppAgent, provider: model_provider.ProviderId) bool {
            if (comptime !provider_runtime.supported(App)) return false;
            return provider_runtime.providerOf(app, agent).eql(provider) and requestWaitsForSignIn(app, agent);
        }

        /// `agent` runs on `provider`, and a request waits for `provider`'s
        /// sign-in: `agent`'s, or a hidden agent's, such as the turn a `/fork`
        /// left waiting beside the fork on screen. A sign-in that completed
        /// renews the credential that request sends with and switches
        /// nothing, so no provider switch, with its model list fetch, stands
        /// between the sign-in and that request.
        fn renewsWaitingRequest(app: *App, agent: *AppAgent, provider: model_provider.ProviderId) bool {
            if (comptime !provider_runtime.supported(App)) return false;
            if (renewsSubagentAnswerWait(app, agent, provider)) return true;
            if (!provider_runtime.providerOf(app, agent).eql(provider)) return false;
            var waiters = signInWaiters(app, agent, provider);
            return waiters.next() != null;
        }

        /// What `beginRecoverySignIn` did for the request that waits.
        const RecoverySignIn = enum {
            /// A sign-in opened for the request.
            opened,
            /// A sign-in of the source was already open (`signInOpenFor`),
            /// and the request waits for it: it stays on screen as it was.
            already_open,
            /// None opened: the source takes none, or the start was refused
            /// or failed. The picker on screen stays as it was.
            none,
        };

        /// A request waits for the user to sign in again: opens the sign-in
        /// for the selected source, or lets the request wait for the one
        /// already open. Signing in continues the request
        /// (`resumePromptAfterAuth`), and Esc ends it.
        pub fn beginRecoverySignIn(app: *App, agent: *AppAgent) !RecoverySignIn {
            const source = app.auth.credentialSource() orelse return .none;
            debug_trace.logf("auth", "request waits for sign-in source={t}", .{source});
            if (signInOpenFor(app, source)) {
                debug_trace.logf("auth", "sign-in already open; the request waits for it source={t}", .{source});
                return .already_open;
            }
            const opened = switch (source) {
                .fx_login => try beginSignIn(app, agent, false),
                .chatgpt_subscription => try beginChatGptSignIn(app, agent),
                .grok_subscription => try beginGrokSignIn(app, agent),
                .google_subscription => try beginGoogleSignIn(app, agent),
                .vercel_oidc_token, .ai_gateway_api_key, .stored_key, .gemini_api_key, .host_managed, .configured => false,
            };
            return if (opened) .opened else .none;
        }

        /// Whether a sign-in of `source` is open: on its sign-in screen, or,
        /// for the fx login, on the team list it opened when it completed,
        /// which a team change's list is not. It is the
        /// profile's and continues every request that waits for it
        /// (`continueSignInWaiters`), so a request that starts waiting, such
        /// as a hidden instance's, opens no second one: a new start would
        /// drop the code the person may be entering, or the team list they
        /// are choosing from (`tests/e2e/tui-auth-source-selection.test.ts`
        /// "a hidden instance that starts waiting for the sign-in already
        /// open on screen starts no second one, and that sign-in continues
        /// both").
        fn signInOpenFor(app: *App, source: credentials.Source) bool {
            if (app.auth.signInEntryActive()) {
                if (comptime !@hasDecl(@TypeOf(app.auth), "pickerView")) return true;
                return app.auth.pickerView().sign_in_source == source;
            }
            if (comptime !@hasDecl(@TypeOf(app.auth), "signedInTeamPickerActive")) return false;
            return source == .fx_login and app.auth.signedInTeamPickerActive();
        }

        /// The request that waits for a sign-in took a login another fx
        /// process saved: the sign-in fx opened for it here, still waiting
        /// for its code, is no longer needed.
        pub fn closeRecoverySignInForStoredLogin(app: *App, source: credentials.Source) !void {
            if (!app.auth.signInEntryActive()) return;
            // A sign-in for another provider, which the user opened, stays.
            if (comptime @hasDecl(@TypeOf(app.auth), "pickerView")) {
                if (app.auth.pickerView().sign_in_source != source) return;
            }
            debug_trace.logf("auth", "sign-in closed: the waiting request took the login another fx saved, and this sign-in's device code is dropped", .{});
            _ = app.auth.popPickerStage(app.alloc);
            try writeAuthNotice(app, .{
                .topic = "auth",
                .tone = .neutral,
                .body = "Signed in from another fx session. Continuing with that login.",
            });
            app.shell.render_requests.request(.footer);
        }

        fn recoverPromptCredentialRefreshFailure(app: *App, agent: *AppAgent, err: anyerror) !bool {
            const active_source = app.auth.credentialSource();
            const source = if (active_source) |active|
                if (credentials.sourceRefreshable(active)) active else .fx_login
            else
                .fx_login;
            return recoverCredentialFailure(app, agent, source, err);
        }

        /// The screen `agent`'s notices show on: main's, or another agent's
        /// own view, named by its `screen_id`, which a later agent never
        /// reuses even when it takes a closed agent's memory.
        fn noticeScreen(app: *App, agent: *AppAgent) auth_runtime.NoticeScreen {
            if (comptime !@hasField(App, "main_agent")) return auth_runtime.main_notice_screen;
            if (agent == &app.main_agent) return auth_runtime.main_notice_screen;
            if (comptime !agents.hasAgentField(App, "screen_id")) return @intFromPtr(agent);
            return agent.screen_id;
        }

        fn recoverCredentialFailure(app: *App, agent: *AppAgent, source: credentials.Source, err: anyerror) !bool {
            debug_trace.logf("auth", "prompt credential refresh failed source={t} err={s}", .{ source, @errorName(err) });
            if (config_runtime.sessionConnectionNotice(err)) |notice| {
                // The session's custom connection changed or was removed in
                // settings: a retry meets the same settings, so say what to
                // do instead of recording a credential failure.
                if (compactionOwnsCredentialFeedback(app, agent)) return false;
                try app.writeDomainNotice(.{ .topic = "session", .tone = .@"error", .body = notice }, true);
                app.shell.render_requests.request(.footer);
                return false;
            }
            const failure = auth_runtime.classifyCredentialFailure(source, err);
            debug_trace.logf(
                "auth",
                "credential failure source={t} reason={t} retryable={s}",
                .{ failure.source, failure.reason, if (failure.retryable()) "true" else "false" },
            );
            const notify = !compactionOwnsCredentialFeedback(app, agent);
            const should_notify = if (app.auth.credentialSource() == source and
                comptime @hasDecl(@TypeOf(app.auth), "recordCredentialFailure"))
                app.auth.recordCredentialFailure(failure, .{ .notify = notify, .screen = noticeScreen(app, agent) })
            else
                notify;
            sign_in_trace.record(.prompt, true, "outcome=credential_failed screen={s} source={t} reason={t} retryable={} err={s} notice={s}", .{
                sign_in_trace.screenName(agent),
                failure.source,
                failure.reason,
                failure.retryable(),
                @errorName(err),
                if (should_notify) "shown" else "not_shown",
            });
            if (!should_notify) return false;
            const recovery = try credentialRecoveryText(app.alloc, failure);
            defer app.alloc.free(recovery);
            try app.writeDomainNotice(.{
                .topic = "auth",
                .tone = .@"error",
                .body = recovery,
            }, true);
            app.shell.render_requests.request(.footer);
            return false;
        }

        fn credentialRecoveryText(
            alloc: std.mem.Allocator,
            failure: auth_runtime.CredentialFailure,
        ) ![]u8 {
            if (failure.source == .google_subscription and failure.damaged_google_session) {
                return alloc.dupe(u8, credentials.google_session_damaged_message);
            }
            if (failure.no_active_google_account) {
                return alloc.dupe(u8, credentials.no_active_google_account_interactive_message);
            }
            if (failure.older_fx_changed_login) {
                return alloc.dupe(u8, credentials.older_fx_changed_login_interactive_message);
            }
            if (failure.account_check_unavailable) {
                return alloc.dupe(u8, credentials.account_check_unavailable_interactive_message);
            }
            const source_label = credentials.sourceLabel(failure.source);
            return switch (failure.reason) {
                .invalid_credential => alloc.print(
                    "{s} sign-in expired.\npress enter to sign in again. Your prompt is saved.",
                    .{source_label},
                ),
                .invalid_storage => alloc.print(
                    "{s}: Saved credential storage is unavailable.\nCheck credential storage, then press enter to retry. Your prompt is saved.",
                    .{source_label},
                ),
                .persistence_uncertain => alloc.print(
                    "{s} refresh could not be saved.\npress enter to sign in again. Your prompt is saved.",
                    .{source_label},
                ),
                .authority_changed => alloc.print(
                    "{s} account or team changed during refresh.\nReview authentication before retrying. Your prompt is saved.",
                    .{source_label},
                ),
                .verification_required => alloc.dupe(u8, credentials.fx_login_verification_required_message),
                .temporary_unavailable => alloc.print(
                    "{s} credential refresh failed.\npress enter to retry. Your prompt is saved.",
                    .{source_label},
                ),
            };
        }

        fn applyCredentialChange(app: *App, changed: bool) void {
            if (!changed) return;
            resetPromptRefreshThrottle(app);
            app_agents_runtime.Runtime(App).cancelAllCacheWarmers(app, "credential_changed");
            if (comptime @hasDecl(@TypeOf(app.auth), "cancelPromptCredentialRefresh")) {
                app.auth.cancelPromptCredentialRefresh();
            }
            fanOutAuthInvalidation(app);
            app.model_cache.reset();
            if (comptime @hasDecl(App, "startModelCacheWarmup")) {
                if (app.auth.credentialSource() != null) app.startModelCacheWarmup();
            }
        }

        fn applyLogoutChange(app: *App, removed: bool, changed: bool, source: credentials.Source) void {
            if (removed or changed) {
                resetPromptRefreshThrottle(app);
                invalidateVault(app, source, .signed_out);
            }
            if (changed) {
                applyCredentialChange(app, true);
            } else if (removed) {
                fanOutAuthInvalidation(app);
            }
        }

        fn invalidateVault(app: *App, source: ?credentials.Source, event: auth_runtime.VaultEvent) void {
            if (comptime !@hasDecl(@TypeOf(app.auth), "invalidateVault")) return;
            _ = app.auth.invalidateVault(source, event);
        }

        fn fanOutAuthInvalidation(app: *App) void {
            disarmAllCacheWarmers(app);
            if (comptime @hasField(App, "credits_lookup")) {
                app.credits_lookup.cancel();
            }
            if (comptime @hasField(App, "token_pass_check")) {
                const TokenPass = @FieldType(App, "token_pass_check");
                if (comptime @hasField(TokenPass, "lookup")) {
                    app.token_pass_check.lookup.cancel();
                }
            }
            if (comptime @hasField(App, "usage_dashboard")) {
                app.usage_dashboard.forget();
            }
        }

        fn disarmAllCacheWarmers(app: *App) void {
            if (comptime @hasField(App, "main_agent")) {
                disarmAgentCacheWarmer(&app.main_agent);
            }
            if (comptime @hasField(App, "child_agents")) {
                for (app.child_agents.items) |child| {
                    disarmAgentCacheWarmer(&child.agent);
                }
            }
        }

        fn disarmAgentCacheWarmer(agent: anytype) void {
            const AgentType = @TypeOf(agent.*);
            if (comptime !@hasField(AgentType, "session")) return;
            const Session = @FieldType(AgentType, "session");
            if (comptime @hasDecl(Session, "disarmCacheWarming")) {
                agent.session.disarmCacheWarming("auth_changed");
            }
        }

        fn otherAgentActiveOnProvider(app: *App, current: *const AppAgent, target: model_provider.ProviderId) bool {
            if (comptime !@hasField(App, "child_agents") or !@hasField(App, "main_agent")) return false;
            if (comptime !@hasField(AppAgent, "stream") and !@hasField(AppAgent, "worker")) return false;
            if (&app.main_agent != current and agentActiveOnProvider(app, &app.main_agent, target)) return true;
            for (app.child_agents.items) |child| {
                if (&child.agent != current and agentActiveOnProvider(app, &child.agent, target)) return true;
            }
            return false;
        }

        fn requestPollsForSignIn(agent: *const AppAgent) bool {
            if (comptime !@hasField(AppAgent, "worker")) return false;
            const Worker = @FieldType(AppAgent, "worker");
            if (comptime !@hasDecl(Worker, "recoverySignInPolling")) return false;
            return agent.worker.recoverySignInPolling();
        }

        fn agentActiveOnProvider(app: *App, candidate: *AppAgent, target: model_provider.ProviderId) bool {
            const stream_active = if (comptime @hasField(AppAgent, "stream")) candidate.stream.active else false;
            const worker_busy = if (comptime @hasField(AppAgent, "worker")) blk: {
                const Worker = @FieldType(AppAgent, "worker");
                const processing = if (comptime @hasDecl(Worker, "isProcessing")) candidate.worker.isProcessing() else false;
                const queued = if (comptime @hasDecl(Worker, "queuedPromptCount")) candidate.worker.queuedPromptCount() > 0 else false;
                break :blk processing or queued;
            } else false;
            if (!stream_active and !worker_busy) return false;
            // A hidden turn parked waiting for a sign-in is not actively sending
            // a request unless a sign-in poll resend is currently in flight.
            if (requestWaitsForSignIn(app, candidate) and !requestPollsForSignIn(candidate)) return false;
            if (comptime !provider_runtime.supported(App)) return true;
            return provider_runtime.activeProviderOf(app, candidate).eql(target);
        }

        fn startupVaultEpochChanged(app: *App) bool {
            if (comptime !@hasDecl(@TypeOf(app.auth), "vaultEpoch")) return false;
            if (comptime @hasField(@TypeOf(app.auth), "startup_credential_epoch")) {
                return app.auth.vaultEpoch() != app.auth.startup_credential_epoch;
            }
            return false;
        }

        /// The notice for a sign-in that expired while a request waited for
        /// it, or null for any other failure, which keeps its usual notice.
        fn expiredWhileWaitingNotice(source: credentials.Source, err: anyerror) ?[]const u8 {
            return switch (source) {
                .chatgpt_subscription => switch (err) {
                    error.ChatGptLoginTimedOut, error.LoginTimedOut => "Codex sign-in expired. Your current login is unchanged, and fx keeps trying it every few minutes. Press Enter to retry with your current login, or run /login to sign in again.",
                    else => null,
                },
                .grok_subscription => switch (err) {
                    error.GrokLoginTimedOut, error.LoginTimedOut => "Grok sign-in expired. Your current login is unchanged, and fx keeps trying it every few minutes. Press Enter to retry with your current login, or run /login to sign in again.",
                    else => null,
                },
                .google_subscription => switch (err) {
                    error.LoginTimedOut => "Google sign-in timed out. Your current login is unchanged. Press Enter to retry with your current login, or run /login to sign in again.",
                    else => null,
                },
                else => switch (err) {
                    error.ExpiredToken, error.LoginTimedOut => "The Vercel sign-in code expired. Your current login is unchanged, and fx keeps trying it every few minutes. Press Enter to retry with your current login, or run /login to sign in again.",
                    else => null,
                },
            };
        }

        fn writeLoginError(app: *App, source: credentials.Source, err: anyerror) !void {
            const failure = auth_runtime.classifyCredentialFailure(source, err);
            if (failure.reason == .invalid_storage or failure.reason == .persistence_uncertain) {
                if (source == .google_subscription and err == error.GoogleClientNotConfigured) {
                    try writeAuthNotice(app, .{
                        .topic = "auth",
                        .tone = .@"error",
                        .body = "This build has no Google client secret, so it cannot sign in with Google. Use Gemini API key.",
                    });
                    return;
                }
                if (failure.source == .google_subscription and failure.damaged_google_session) {
                    try writeAuthNotice(app, .{
                        .topic = "auth",
                        .tone = .@"error",
                        .body = credentials.google_session_damaged_message,
                    });
                    return;
                }
                const notice = auth_runtime.preparationFailureNotice(auth_runtime.preparationError(failure).?).?;
                const body = try app.alloc.print("{s}: {s}", .{ credentials.sourceLabel(source), notice });
                defer app.alloc.free(body);
                try writeAuthNotice(app, .{ .topic = "auth", .tone = .@"error", .body = body });
                return;
            }
            const notice: types.SemanticNotice = if (source == .chatgpt_subscription)
                switch (err) {
                    error.ChatGptAuthorizationFailed => .{ .topic = "auth", .tone = .@"error", .body = "Codex sign-in was denied. The current credential is unchanged." },
                    error.ChatGptLoginTimedOut, error.LoginTimedOut => .{ .topic = "auth", .tone = .warning, .body = "Codex sign-in expired. The current credential is unchanged; run /login to try again." },
                    else => return writeSignInFailed(app, "Codex", source, err),
                }
            else if (source == .grok_subscription)
                switch (err) {
                    error.GrokAuthorizationFailed => .{ .topic = "auth", .tone = .@"error", .body = "Grok sign-in was denied. The current credential is unchanged." },
                    error.GrokLoginTimedOut, error.LoginTimedOut => .{ .topic = "auth", .tone = .warning, .body = "Grok sign-in expired. The current credential is unchanged; run /login to try again." },
                    else => return writeSignInFailed(app, "Grok", source, err),
                }
            else if (source == .google_subscription)
                switch (err) {
                    error.GoogleClientNotConfigured => .{ .topic = "auth", .tone = .@"error", .body = "This build has no Google client secret, so it cannot sign in with Google. Use Gemini API key." },
                    error.GoogleScopeMissing => .{ .topic = "auth", .tone = .@"error", .body = "Google did not grant permission to run Gemini models on your Google AI Ultra plan." },
                    error.GoogleOAuthStateMismatch => .{ .topic = "auth", .tone = .@"error", .body = "Google sign-in could not be verified. The current credential is unchanged." },
                    error.GoogleAuthorizationFailed => .{ .topic = "auth", .tone = .@"error", .body = "Google sign-in was denied. The current credential is unchanged." },
                    error.LoginTimedOut => .{ .topic = "auth", .tone = .warning, .body = "Google sign-in timed out. The current credential is unchanged; run /login to try again." },
                    else => return writeSignInFailed(app, "Google", source, err),
                }
            else switch (err) {
                error.ClientIdMissing => .{ .topic = "auth", .tone = .@"error", .body = "fx login is not configured yet. The current credential is unchanged." },
                error.AccessDenied => .{ .topic = "auth", .tone = .@"error", .body = "Vercel sign-in was denied. The current credential is unchanged." },
                error.TeamRequestFailed => .{ .topic = "auth", .tone = .@"error", .body = "Your Vercel teams could not be loaded. The current credential is unchanged." },
                error.ExpiredToken, error.LoginTimedOut => .{ .topic = "auth", .tone = .warning, .body = "The Vercel sign-in code expired. The current credential is unchanged; run /login to try again." },
                else => return writeSignInFailed(app, "Vercel", source, err),
            };
            try writeAuthNotice(app, notice);
        }

        /// "<label> sign-in failed", with the reason when fx has words for it
        /// (`auth_runtime.signInFailureReason`).
        fn writeSignInFailed(app: *App, label: []const u8, source: credentials.Source, err: anyerror) !void {
            const body = if (auth_runtime.signInFailureReason(source, err)) |reason|
                try app.alloc.print("{s} sign-in failed: {s}. The current credential is unchanged.", .{ label, reason })
            else
                try app.alloc.print("{s} sign-in failed. The current credential is unchanged.", .{label});
            defer app.alloc.free(body);
            try writeAuthNotice(app, .{ .topic = "auth", .tone = .@"error", .body = body });
        }

        fn writeAuthNotice(app: *App, notice: types.SemanticNotice) !void {
            try app.writeDomainNotice(notice, true);
            app.shell.render_requests.request(.first_frame);
            try app.flushBeforeBlockingExternalWork();
        }
    };
}

test "provider preparation waits for prompt adoption and protects admitted prompts" {
    const submission = @import("input_submit_runtime.zig");
    const FakeApp = struct {
        main_agent: struct { submission: submission.State = .{} } = .{},

        pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }
    };
    var app: FakeApp = .{};
    try std.testing.expect(!Runtime(FakeApp).pendingPromptBlocksPreparation(&app, (&app).agent()));
    try std.testing.expect(!Runtime(FakeApp).pendingPromptNeedsAdoption(&app, (&app).agent()));
    app.agent().submission.pending = .{ .draft = .{ .turn_id = 1, .prompt = &.{}, .images = &.{}, .skill_display_spans = &.{} } };
    for ([_]submission.PendingPhase{ .awaiting_frame, .awaiting_adoption }) |phase| {
        app.agent().submission.pending.?.phase = phase;
        try std.testing.expect(!Runtime(FakeApp).pendingPromptBlocksPreparation(&app, (&app).agent()));
        try std.testing.expect(Runtime(FakeApp).pendingPromptNeedsAdoption(&app, (&app).agent()));
    }
    app.agent().submission.pending.?.phase = .adopted;
    try std.testing.expect(!Runtime(FakeApp).pendingPromptBlocksPreparation(&app, (&app).agent()));
    app.agent().submission.pending.?.credential_admitted = true;
    try std.testing.expect(Runtime(FakeApp).pendingPromptBlocksPreparation(&app, (&app).agent()));
    app.agent().submission.pending.?.credential_admitted = false;
    for ([_]submission.PendingPhase{.queued}) |phase| {
        app.agent().submission.pending.?.phase = phase;
        try std.testing.expect(Runtime(FakeApp).pendingPromptBlocksPreparation(&app, (&app).agent()));
        try std.testing.expect(!Runtime(FakeApp).pendingPromptNeedsAdoption(&app, (&app).agent()));
    }
    app.agent().submission.pending.?.phase = .awaiting_auth;
    try std.testing.expect(!Runtime(FakeApp).pendingPromptBlocksPreparation(&app, (&app).agent()));
    try std.testing.expect(!Runtime(FakeApp).pendingPromptNeedsAdoption(&app, (&app).agent()));
}

test "a prompt held after a failed preparation says in /trace that it waits for a sign-in" {
    var app: TestApp = .{};
    defer app.deinit();
    sign_in_trace.reset();
    defer sign_in_trace.reset();
    app.agent().submission.pending = .{ .draft = .{ .turn_id = 7, .prompt = &.{}, .images = &.{}, .skill_display_spans = &.{} } };
    app.agent().submission.pending.?.phase = .adopted;

    Runtime(TestApp).holdPromptAfterPreparationFailure(&app, (&app).agent());

    try std.testing.expectEqual(.awaiting_auth, app.agent().submission.pending.?.phase);
    var events: [1]sign_in_trace.Event = undefined;
    try std.testing.expectEqual(@as(usize, 1), sign_in_trace.snapshot(&events));
    try std.testing.expectEqualStrings("prompt", events[0].name());
    try std.testing.expect(events[0].failed);
    try std.testing.expectEqualStrings("outcome=waits_for_sign_in screen=main turn_id=7", events[0].detail());

    // A prompt that is not held, such as one already queued, records nothing.
    sign_in_trace.reset();
    app.agent().submission.pending.?.phase = .queued;
    Runtime(TestApp).holdPromptAfterPreparationFailure(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 0), sign_in_trace.snapshot(&events));
}

test "provider switch state machine no-ops rejects busy work and prepares only idle changes" {
    try std.testing.expectEqual(
        ProviderSwitchDecision.no_change,
        decideProviderSwitch(.{
            .current = .gateway,
            .target = .gateway,
            .target_credential_ready = true,
            .intent = .manual,
            .stream_active = true,
            .queued_prompts = 2,
        }),
    );
    try std.testing.expectEqual(
        ProviderSwitchDecision.prepare,
        decideProviderSwitch(.{
            .current = .codex,
            .target = .codex,
            .target_credential_ready = false,
            .intent = .manual,
            .stream_active = false,
            .queued_prompts = 0,
        }),
    );
    try std.testing.expectEqual(
        ProviderSwitchDecision.busy,
        decideProviderSwitch(.{
            .current = .codex,
            .target = .codex,
            .target_credential_ready = false,
            .intent = .manual,
            .stream_active = true,
            .queued_prompts = 0,
        }),
    );
    try std.testing.expectEqual(
        ProviderSwitchDecision.busy,
        decideProviderSwitch(.{
            .current = .gateway,
            .target = .codex,
            .target_credential_ready = false,
            .intent = .manual,
            .stream_active = false,
            .queued_prompts = 1,
        }),
    );
    try std.testing.expectEqual(
        ProviderSwitchDecision.prepare,
        decideProviderSwitch(.{
            .current = .codex,
            .target = .codex,
            .target_credential_ready = true,
            .intent = .post_oauth,
            .stream_active = false,
            .queued_prompts = 0,
        }),
    );
    try std.testing.expectEqual(
        ProviderSwitchDecision.busy,
        decideProviderSwitch(.{
            .current = .codex,
            .target = .codex,
            .target_credential_ready = true,
            .intent = .post_oauth,
            .stream_active = false,
            .queued_prompts = 1,
        }),
    );
    try std.testing.expectEqual(
        ProviderSwitchDecision.prepare,
        decideProviderSwitch(.{
            .current = .gateway,
            .target = .codex,
            .target_credential_ready = false,
            .intent = .manual,
            .stream_active = false,
            .queued_prompts = 0,
        }),
    );
}

test "post OAuth catalog selection keeps valid current then saved then first" {
    const entries = [_]model_catalog.ModelCatalogEntry{
        .{ .id = @constCast("first"), .model_type = @constCast("language") },
        .{ .id = @constCast("current"), .model_type = @constCast("language") },
        .{ .id = @constCast("saved"), .model_type = @constCast("language") },
    };

    try std.testing.expectEqualStrings("current", selectCatalogModel(&entries, "current", "saved").?);
    try std.testing.expectEqualStrings("saved", selectCatalogModel(&entries, "missing", "saved").?);
    try std.testing.expectEqualStrings("first", selectCatalogModel(&entries, "missing", "also-missing").?);
    try std.testing.expect(selectCatalogModel(&.{}, "current", "saved") == null);
}

test "a team's Token Pass facts come from the catalog's marks" {
    const marked = [_]model_catalog.ModelCatalogEntry{
        .{ .id = @constCast("example/builtin"), .model_type = @constCast("language") },
        .{ .id = @constCast(token_pass.default_model), .model_type = @constCast("language"), .token_pass = true },
        .{ .id = @constCast("example/paid"), .model_type = @constCast("language"), .token_pass = true },
    };
    const paid = tokenPassTeamChange(&marked, "example/paid", "example/builtin", false, false);
    try std.testing.expect(paid.has_pass and paid.pays_for_model and paid.pays_for_default and paid.lists_builtin_default);
    try std.testing.expectEqual(token_pass.TeamChangeModel.keep, token_pass.teamChangeModel(paid));
    const unpaid = tokenPassTeamChange(&marked, "example/builtin", "example/builtin", false, false);
    try std.testing.expect(!unpaid.pays_for_model);
    try std.testing.expectEqual(token_pass.TeamChangeModel.pass_default, token_pass.teamChangeModel(unpaid));

    // The same models without marks: a team without a pass.
    const plain = [_]model_catalog.ModelCatalogEntry{
        .{ .id = @constCast("example/builtin"), .model_type = @constCast("language") },
        .{ .id = @constCast(token_pass.default_model), .model_type = @constCast("language") },
    };
    const leaving = tokenPassTeamChange(&plain, token_pass.default_model, "example/builtin", true, false);
    try std.testing.expect(!leaving.has_pass and leaving.model_is_default);
    try std.testing.expectEqual(token_pass.TeamChangeModel.builtin_default, token_pass.teamChangeModel(leaving));
    // A host without a built-in default never moves back.
    try std.testing.expect(!tokenPassTeamChange(&plain, token_pass.default_model, "", true, false).lists_builtin_default);
}

/// Just what a finished provider switch needs: the app's own selection, the
/// agent on screen, and a subagent that keeps its own preferences.
const ProviderSwitchFakeApp = struct {
    alloc: std.mem.Allocator = std.testing.allocator,
    main_agent: agents.Agent = .{},
    child_agent: agents.Agent = .{},
    screen_owner: ?*agents.Agent = null,
    provider_selection: provider_runtime.Runtime,
    /// Whether every agent's status row waits for the person's answer.
    waits_for_answer: bool = false,

    fn init(alloc: std.mem.Allocator) ProviderSwitchFakeApp {
        return .{ .alloc = alloc, .provider_selection = provider_runtime.Runtime.init(alloc) };
    }

    fn deinit(self: *ProviderSwitchFakeApp) void {
        self.provider_selection.deinit();
        if (self.child_agent.session_persistence.session_preferences) |*preferences| preferences.deinit(self.alloc);
    }

    pub fn agent(self: *ProviderSwitchFakeApp) *agents.Agent {
        return &self.main_agent;
    }

    pub fn agentWaitsForAnswer(self: *ProviderSwitchFakeApp, _: *const agents.Agent) bool {
        return self.waits_for_answer;
    }

    pub fn agentWaitsForSignIn(_: *ProviderSwitchFakeApp, _: *agents.Agent) bool {
        return false;
    }
};

test "a team choice waits for a subagent's request in flight, but not for one that waits for the person's answer on AI Gateway" {
    const alloc = std.testing.allocator;
    var app = ProviderSwitchFakeApp.init(alloc);
    defer app.deinit();
    try app.provider_selection.replaceSelection(.gateway, "openai/gpt-5");
    app.child_agent.role = .subagent;
    app.child_agent.stream.active = true;
    const R = Runtime(ProviderSwitchFakeApp);

    // Its request is on the wire, so the team it sends with must hold.
    try std.testing.expect(R.teamChoiceBusy(&app, &app.child_agent));

    // Refused, it waits for the person: the team its card's Sign in led to
    // renews the login the request reads when they retry.
    app.waits_for_answer = true;
    try std.testing.expect(!R.teamChoiceBusy(&app, &app.child_agent));
    // A provider choice still waits for it: a switch would not end its wait.
    try std.testing.expect(R.providerWorkBusy(&app, &app.child_agent));

    // On another provider, the team choice would switch it to AI Gateway.
    try app.provider_selection.replaceSelection(.codex, "gpt-5.6-sol");
    try std.testing.expect(R.teamChoiceBusy(&app, &app.child_agent));
}

test "a provider switch ends the wait for an answer of every conversation but a subagent" {
    const alloc = std.testing.allocator;
    const Target = enum { main, instance, subagent };
    const Case = struct { waits: bool, continue_given: bool, target: Target, ends: bool };
    const cases = [_]Case{
        .{ .waits = true, .continue_given = false, .target = .main, .ends = true },
        // A second instance or a fork's waits and ends as the first's does.
        .{ .waits = true, .continue_given = false, .target = .instance, .ends = true },
        // Nothing waits, or Enter already sent it again, before the status
        // row shows it: no wait to end.
        .{ .waits = false, .continue_given = false, .target = .main, .ends = false },
        .{ .waits = true, .continue_given = true, .target = .main, .ends = false },
        .{ .waits = false, .continue_given = false, .target = .instance, .ends = false },
        // A subagent's wait continues on its own pick (`ViewWaits.tla` ModelChosen).
        .{ .waits = true, .continue_given = false, .target = .subagent, .ends = false },
    };
    for (cases) |case| {
        var app = ProviderSwitchFakeApp.init(alloc);
        defer app.deinit();
        try app.provider_selection.replaceSelection(.gateway, "openai/gpt-5");
        app.waits_for_answer = case.waits;
        const target = if (case.target == .main) &app.main_agent else &app.child_agent;
        if (case.target != .main) {
            target.role = if (case.target == .subagent) .subagent else .instance;
            target.session_persistence.session_preferences = .{
                .provider = .gateway,
                .model = try alloc.dupe(u8, "openai/gpt-5"),
                .effort = .auto,
                .fast_mode = false,
            };
        }
        if (case.continue_given) {
            target.worker.requestRecoveryContinue();
            // The worker took the answer and its resend is on the wire, but
            // the status row has not shown the resend yet.
            _ = target.worker.recovery_continue_requested.swap(false, .seq_cst);
        }

        try Runtime(ProviderSwitchFakeApp).adoptProviderSwitch(&app, target, .codex, "codex-mini");

        try std.testing.expectEqual(case.ends, target.worker.recovery_end_requested.load(.seq_cst));
    }
}

test "a provider switch that cannot store its provider leaves the wait for an answer" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |second_instance| {
        var app = ProviderSwitchFakeApp.init(alloc);
        defer app.deinit();
        try app.provider_selection.replaceSelection(.gateway, "openai/gpt-5");
        app.waits_for_answer = true;
        const target = if (second_instance) &app.child_agent else &app.main_agent;
        if (second_instance) {
            target.role = .instance;
            target.session_persistence.session_preferences = .{
                .provider = .gateway,
                .model = try alloc.dupe(u8, "openai/gpt-5"),
                .effort = .auto,
                .fast_mode = false,
            };
        }
        // The store runs out of memory: the request keeps waiting on the
        // provider it has, and the person can try again or press Esc.
        var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = 0 });
        app.alloc = failing.allocator();
        try std.testing.expectError(error.OutOfMemory, Runtime(ProviderSwitchFakeApp).adoptProviderSwitch(&app, target, .codex, "codex-mini"));
        app.alloc = alloc;
        try std.testing.expect(!target.worker.recovery_end_requested.load(.seq_cst));
    }
}

test "the provider switch gate lets a wait for the person's answer through, and not a request on the wire" {
    const Case = struct { status: ?types.RouteRecoveryStatus, continue_given: bool, blocked: bool };
    const cases = [_]Case{
        // Generating, or resending on its own after a failure.
        .{ .status = null, .continue_given = false, .blocked = true },
        .{ .status = .{ .kind = .retrying, .attempt = 2 }, .continue_given = false, .blocked = true },
        // Waiting for the person: a refusal or no credits.
        .{ .status = .{ .kind = .need_user, .need = .rejected }, .continue_given = false, .blocked = false },
        .{ .status = .{ .kind = .need_user, .need = .quota }, .continue_given = false, .blocked = false },
        // Enter already answered it, so it is about to send again.
        .{ .status = .{ .kind = .need_user, .need = .quota }, .continue_given = true, .blocked = true },
    };
    for (cases) |case| {
        var app: TestApp = .{};
        defer app.deinit();
        app.agent().stream.active = true;
        if (case.status) |status| app.shell.worker_status.set_route_recovery(status);
        app.agent().worker.continue_requested = case.continue_given;

        try Runtime(TestApp).runProviderCommand(&app, (&app).agent());

        try std.testing.expectEqual(@as(usize, if (case.blocked) 0 else 1), app.auth.source_inventory_refresh_count);
        try std.testing.expectEqual(case.blocked, std.mem.find(u8, app.transcript.items, provider_busy_message) != null);
    }
}

test "wait card: a provider switch for a subagent leaves the agent on screen's provider and model" {
    const alloc = std.testing.allocator;
    var app = ProviderSwitchFakeApp.init(alloc);
    defer app.deinit();
    try app.provider_selection.replaceSelection(.gateway, "openai/gpt-5");
    app.child_agent.role = .subagent;
    app.child_agent.session_persistence.session_preferences = .{
        .provider = .gateway,
        .model = try alloc.dupe(u8, "openai/gpt-5"),
        .effort = .auto,
        .fast_mode = false,
    };

    // The sign-in the card started for the subagent finished on another
    // provider: the switch lands in that subagent's session alone.
    try Runtime(ProviderSwitchFakeApp).adoptProviderSwitch(&app, &app.child_agent, .codex, "codex-mini");
    try std.testing.expectEqual(model_provider.ProviderId.gateway, app.provider_selection.selection().provider);
    try std.testing.expectEqualStrings("openai/gpt-5", app.provider_selection.selection().model);
    try std.testing.expectEqual(model_provider.ProviderId.codex, app.child_agent.session_persistence.session_preferences.?.provider);
    try std.testing.expectEqualStrings("codex-mini", app.child_agent.session_persistence.session_preferences.?.model);

    // For the agent on screen the switch lands on the app's own selection.
    try Runtime(ProviderSwitchFakeApp).adoptProviderSwitch(&app, &app.main_agent, .codex, "codex-mini");
    try std.testing.expectEqual(model_provider.ProviderId.codex, app.provider_selection.selection().provider);
    try std.testing.expectEqualStrings("codex-mini", app.provider_selection.selection().model);
}

test "a provider switch for a fork's instance lands in the fork's own session, not the first instance's selection" {
    const alloc = std.testing.allocator;
    var app = ProviderSwitchFakeApp.init(alloc);
    defer app.deinit();
    try app.provider_selection.replaceSelection(.codex, "gpt-5.6-sol");
    // `/fork` opened the fork in an instance of its own, on Codex, beside the
    // first instance's turn, which waits for its Gateway sign-in.
    app.child_agent.role = .instance;
    app.child_agent.session_persistence.session_preferences = .{
        .provider = .codex,
        .model = try alloc.dupe(u8, "gpt-5.6-sol"),
        .effort = .auto,
        .fast_mode = false,
    };
    app.screen_owner = &app.child_agent;

    try Runtime(ProviderSwitchFakeApp).adoptProviderSwitch(&app, &app.child_agent, .gateway, "openai/gpt-5");

    try std.testing.expectEqual(model_provider.ProviderId.gateway, app.child_agent.session_persistence.session_preferences.?.provider);
    try std.testing.expectEqualStrings("openai/gpt-5", app.child_agent.session_persistence.session_preferences.?.model);
    try std.testing.expectEqual(model_provider.ProviderId.codex, app.provider_selection.selection().provider);
    try std.testing.expectEqualStrings("gpt-5.6-sol", app.provider_selection.selection().model);
    // The pair a finished switch saves is the fork's own, never the new
    // provider with the old provider's model.
    try std.testing.expectEqual(model_provider.ProviderId.gateway, provider_runtime.providerOf(&app, &app.child_agent));
    try std.testing.expectEqualStrings("openai/gpt-5", provider_runtime.modelOf(&app, &app.child_agent));
}

/// A first instance and hosted agents, any of which may wait for a sign-in.
/// The first instance runs on the app's provider, each hosted agent on its
/// own. It records each agent whose wait was read.
const SignInWaitersApp = struct {
    const ChildAgent = @import("app_agents_runtime.zig").ChildAgent;

    alloc: std.mem.Allocator = std.testing.allocator,
    main_agent: agents.Agent = .{},
    child_agents: std.ArrayList(*ChildAgent) = .empty,
    screen_owner: ?*agents.Agent = null,
    provider_selection: provider_runtime.Runtime,
    auth: TestAuth = .{},
    model_cache: TestModelCache = .{},
    shell: struct {
        render_requests: TestRenderRequests = .{},

        pub fn worker_status_state(_: *@This()) void {}
    } = .{},
    transcript: std.ArrayList(u8) = .empty,
    waiting: std.ArrayList(*const agents.Agent) = .empty,
    /// The agents whose request waits for the person's answer, such as
    /// after a refusal.
    answering: std.ArrayList(*const agents.Agent) = .empty,
    read: std.ArrayList(*const agents.Agent) = .empty,

    fn init(alloc: std.mem.Allocator) !SignInWaitersApp {
        var app: SignInWaitersApp = .{ .alloc = alloc, .provider_selection = provider_runtime.Runtime.init(alloc) };
        try app.provider_selection.replaceSelection(.gateway, "openai/gpt-5");
        return app;
    }

    fn deinit(self: *SignInWaitersApp) void {
        for (self.child_agents.items) |child| {
            if (child.agent.session_persistence.session_preferences) |*preferences| preferences.deinit(self.alloc);
        }
        self.child_agents.deinit(self.alloc);
        self.transcript.deinit(self.alloc);
        self.waiting.deinit(self.alloc);
        self.answering.deinit(self.alloc);
        self.read.deinit(self.alloc);
        self.provider_selection.deinit();
    }

    pub fn writeDomainNotice(self: *SignInWaitersApp, notice: types.SemanticNotice, _: bool) !void {
        try self.transcript.appendSlice(self.alloc, notice.body);
        try self.transcript.append(self.alloc, '\n');
    }

    fn flushBeforeBlockingExternalWork(_: *SignInWaitersApp) !void {}

    fn urlOpener(_: *SignInWaitersApp) UrlOpener {
        return @import("../hosts/host.zig").unavailable_url_opener;
    }

    const UrlOpener = @import("../hosts/host.zig").UrlOpener;

    fn signInClosed(agent: *const agents.Agent) bool {
        return agent.worker.recovery_sign_in_closed.load(.seq_cst);
    }

    /// Hosts `child`, which runs on `provider`.
    fn host(self: *SignInWaitersApp, child: *ChildAgent, provider: model_provider.ProviderId) !void {
        child.agent.session_persistence.session_preferences = .{
            .provider = provider,
            .model = try self.alloc.dupe(u8, "model"),
            .effort = .auto,
            .fast_mode = false,
        };
        try self.child_agents.append(self.alloc, child);
    }

    pub fn agentWaitsForSignIn(self: *SignInWaitersApp, agent: *agents.Agent) bool {
        self.read.append(self.alloc, agent) catch @panic("test allocation failed");
        return std.mem.findScalar(*const agents.Agent, self.waiting.items, agent) != null;
    }

    pub fn agentWaitsForAnswer(self: *SignInWaitersApp, agent: *const agents.Agent) bool {
        return std.mem.findScalar(*const agents.Agent, self.answering.items, agent) != null;
    }

    fn readCount(self: *const SignInWaitersApp, agent: *const agents.Agent) usize {
        return std.mem.count(*const agents.Agent, self.read.items, &.{agent});
    }

    fn continued(agent: *const agents.Agent) bool {
        return agent.worker.recovery_continue_requested.load(.seq_cst);
    }
};

test "a completed sign-in continues the request of every agent that waits for it, each once, and no other provider's" {
    const alloc = std.testing.allocator;
    var app = try SignInWaitersApp.init(alloc);
    defer app.deinit();
    var fork_id = "fork".*;
    var same_id = "same".*;
    var other_id = "other".*;
    var idle_id = "idle".*;
    var fork: SignInWaitersApp.ChildAgent = .{ .id = &fork_id, .agent = .{ .role = .instance } };
    var same: SignInWaitersApp.ChildAgent = .{ .id = &same_id, .agent = .{ .role = .instance } };
    var other: SignInWaitersApp.ChildAgent = .{ .id = &other_id, .agent = .{ .role = .instance } };
    var idle: SignInWaitersApp.ChildAgent = .{ .id = &idle_id, .agent = .{ .role = .instance } };
    try app.host(&fork, .gateway);
    try app.host(&same, .gateway);
    try app.host(&other, .codex);
    try app.host(&idle, .gateway);
    app.screen_owner = &fork.agent;
    // `/fork` put the fork on screen and left the first instance's turn
    // waiting for the Gateway sign-in in its own session. Another instance
    // waits for the same sign-in, and one waits for its Codex sign-in.
    try app.waiting.appendSlice(alloc, &.{ &app.main_agent, &same.agent, &other.agent });

    try Runtime(SignInWaitersApp).resumePromptAfterAuth(&app, &fork.agent);

    try std.testing.expect(SignInWaitersApp.continued(&app.main_agent));
    try std.testing.expect(SignInWaitersApp.continued(&same.agent));
    try std.testing.expect(!SignInWaitersApp.continued(&other.agent));
    try std.testing.expect(!SignInWaitersApp.continued(&fork.agent));
    try std.testing.expect(!SignInWaitersApp.continued(&idle.agent));
    for ([_]*const agents.Agent{ &app.main_agent, &fork.agent, &same.agent, &idle.agent }) |agent| {
        try std.testing.expectEqual(@as(usize, 1), app.readCount(agent));
    }

    // With the first instance on screen and waiting, it is still asked once.
    app.screen_owner = null;
    app.main_agent.worker.recovery_continue_requested.store(false, .seq_cst);
    app.read.clearRetainingCapacity();
    try Runtime(SignInWaitersApp).resumePromptAfterAuth(&app, &app.main_agent);
    try std.testing.expect(SignInWaitersApp.continued(&app.main_agent));
    try std.testing.expectEqual(@as(usize, 1), app.readCount(&app.main_agent));
    try std.testing.expect(!SignInWaitersApp.continued(&other.agent));
}

test "a completed sign-in clears the saved sign-in token so late waiters can read the stored login" {
    const alloc = std.testing.allocator;
    var app = try SignInWaitersApp.init(alloc);
    defer app.deinit();
    var second_id = "second".*;
    var second: SignInWaitersApp.ChildAgent = .{ .id = &second_id, .agent = .{ .role = .instance } };
    try app.host(&second, .gateway);
    app.screen_owner = &second.agent;
    // The hidden first instance has not reached its wait state yet when the
    // second instance completes sign-in; clearing the saved token lets its
    // stored-login poll take the completed login once it enters wait.
    try app.waiting.append(alloc, &second.agent);

    try Runtime(SignInWaitersApp).resumePromptAfterAuth(&app, &second.agent);

    try std.testing.expect(SignInWaitersApp.continued(&second.agent));
    try std.testing.expect(!SignInWaitersApp.continued(&app.main_agent));
    try std.testing.expectEqual(@as(usize, 1), app.auth.saved_sign_in_token_cleared_count);
}

test "a sign-in for the provider a subagent's refused request runs on renews its login, and main's own refusal still switches" {
    const alloc = std.testing.allocator;
    var app = try SignInWaitersApp.init(alloc);
    defer app.deinit();
    try app.provider_selection.replaceSelection(.codex, "gpt-5.6-sol");
    var signer_id = "signer".*;
    var signer: SignInWaitersApp.ChildAgent = .{ .id = &signer_id, .agent = .{ .role = .subagent } };
    try app.host(&signer, .codex);
    // The subagent's request on Codex was refused, and its card's Sign in
    // opened the Codex sign-in for it. Nothing waits for a sign-in.
    try app.answering.append(alloc, &signer.agent);

    const R = Runtime(SignInWaitersApp);
    // A switch would not end the subagent's wait, so the sign-in only
    // renews the login its request reads when the person retries.
    try std.testing.expect(R.renewsWaitingRequest(&app, &signer.agent, .codex));
    // A Grok sign-in is for another provider, so it would switch.
    try std.testing.expect(!R.renewsWaitingRequest(&app, &signer.agent, .grok));

    // Main's own refused request ends its wait on the switch, as before.
    app.answering.clearRetainingCapacity();
    try app.answering.append(alloc, &app.main_agent);
    try std.testing.expect(!R.renewsWaitingRequest(&app, &app.main_agent, .codex));
}

test "a sign-in for the provider a hidden agent waits on renews that wait, with the fork on screen" {
    const alloc = std.testing.allocator;
    var app = try SignInWaitersApp.init(alloc);
    defer app.deinit();
    try app.provider_selection.replaceSelection(.codex, "gpt-5.6-sol");
    var fork_id = "fork".*;
    var other_id = "other".*;
    var fork: SignInWaitersApp.ChildAgent = .{ .id = &fork_id, .agent = .{ .role = .instance } };
    var other: SignInWaitersApp.ChildAgent = .{ .id = &other_id, .agent = .{ .role = .instance } };
    try app.host(&fork, .codex);
    try app.host(&other, .grok);
    app.screen_owner = &fork.agent;
    // `/fork` put the idle fork on screen, on Codex, and left the first
    // instance's turn waiting for its Codex sign-in.
    try app.waiting.append(alloc, &app.main_agent);

    const R = Runtime(SignInWaitersApp);
    // A Codex sign-in renews the credential that turn sends with, so it
    // switches nothing: no catalog fetch stands between it and the turn.
    try std.testing.expect(R.renewsWaitingRequest(&app, &fork.agent, .codex));
    // A Grok sign-in would switch the fork, and no one waits for one.
    try std.testing.expect(!R.renewsWaitingRequest(&app, &fork.agent, .grok));

    // A hidden agent that waits on a provider the fork does not run still
    // makes a sign-in for it a switch of the fork's.
    try app.waiting.append(alloc, &other.agent);
    try std.testing.expect(!R.renewsWaitingRequest(&app, &fork.agent, .grok));

    // No agent waits: a sign-in for the fork's own provider renews nothing.
    app.waiting.clearRetainingCapacity();
    try std.testing.expect(!R.renewsWaitingRequest(&app, &fork.agent, .codex));
}

test "a hidden agent's wait for a sign-in does not let the fork on screen sign in past its own preparation, work, or admitted prompt" {
    const alloc = std.testing.allocator;
    const R = Runtime(SignInWaitersApp);
    const Guard = enum { preparation, active_work, queued_prompt, admitted_prompt };
    for (std.enums.values(Guard)) |guard| {
        var app = try SignInWaitersApp.init(alloc);
        defer app.deinit();
        var fork_id = "fork".*;
        var fork: SignInWaitersApp.ChildAgent = .{ .id = &fork_id, .agent = .{ .role = .instance } };
        try app.host(&fork, .gateway);
        app.screen_owner = &fork.agent;
        // `/fork` left the first instance's turn waiting for the Vercel
        // sign-in, hidden. The fork on screen, on the same provider, does not
        // wait, and holds something the admission guards.
        try app.waiting.append(alloc, &app.main_agent);
        switch (guard) {
            .preparation => app.auth.provider_preparation = .provider,
            .active_work => fork.agent.stream.active = true,
            // The prompt borrows every field it names.
            .queued_prompt => try fork.agent.worker.queued_prompts.append(alloc, .{ .author = .user, .prompt = &.{}, .images = &.{}, .model = &.{}, .api_key = &.{}, .permission_mode = .auto, .history = &.{}, .grants = &.{} }),
            .admitted_prompt => {
                fork.agent.submission.pending = .{ .draft = .{ .turn_id = 1, .prompt = &.{}, .images = &.{}, .skill_display_spans = &.{} } };
                fork.agent.submission.pending.?.phase = .adopted;
                fork.agent.submission.pending.?.credential_admitted = true;
            },
        }
        defer fork.agent.submission.pending = null;
        defer fork.agent.worker.queued_prompts.deinit(alloc);

        try std.testing.expect(try R.refuseCredentialChange(&app, &fork.agent, .{ .sign_in = .gateway }));
        const refusal = switch (guard) {
            .preparation => "Provider preparation is still in progress.",
            .active_work, .queued_prompt, .admitted_prompt => "Vercel sign-in is unavailable until active and queued work finishes.",
        };
        try std.testing.expect(std.mem.find(u8, app.transcript.items, refusal) != null);
        try std.testing.expect(!SignInWaitersApp.continued(&app.main_agent));
    }
}

test "the agent that waits for a sign-in may sign in past a preparation" {
    const alloc = std.testing.allocator;
    var app = try SignInWaitersApp.init(alloc);
    defer app.deinit();
    var fork_id = "fork".*;
    var fork: SignInWaitersApp.ChildAgent = .{ .id = &fork_id, .agent = .{ .role = .instance } };
    try app.host(&fork, .gateway);
    app.screen_owner = &fork.agent;
    app.auth.provider_preparation = .provider;
    try app.waiting.append(alloc, &fork.agent);

    const R = Runtime(SignInWaitersApp);
    try std.testing.expect(!try R.refuseCredentialChange(&app, &fork.agent, .{ .sign_in = .gateway }));
    // A sign-in for a provider the waiting agent does not run on is no renewal.
    try std.testing.expect(try R.refuseCredentialChange(&app, &fork.agent, .{ .sign_in = .codex }));
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Provider preparation is still in progress.") != null);
}

/// The first instance, hidden, and a fork on screen, with the real auth
/// runtime and a model catalog, so a sign-in that switches the fork runs the
/// real switch. The first instance runs on the app's provider.
const SignInSwitchApp = struct {
    const ChildAgent = SignInWaitersApp.ChildAgent;

    alloc: std.mem.Allocator = std.testing.allocator,
    workspace_root: []const u8,
    auth: auth_runtime.Runtime = .{},
    provider_selection: provider_runtime.Runtime,
    main_agent: agents.Agent = .{},
    child_agents: std.ArrayList(*ChildAgent) = .empty,
    screen_owner: ?*agents.Agent = null,
    model_cache: struct {
        models_path: []const u8 = "/models",

        fn reset(_: *@This()) void {}

        fn resetForProviderChange(_: *@This()) void {}

        fn adoptOwnedCatalog(
            _: *@This(),
            _: credentials.CatalogAccess,
            catalog: *std.ArrayList(model_catalog.ModelCatalogEntry),
            _: bool,
            _: model_provider.ProviderId,
        ) void {
            model_catalog.freeModelCatalog(std.testing.allocator, catalog);
            catalog.* = .empty;
        }
    } = .{},
    shell: struct { render_requests: TestRenderRequests = .{} } = .{},
    /// The topic of the latest notice, a static string.
    notice_topic: []const u8 = "",
    transcript: std.ArrayList(u8) = .empty,
    waiting: std.ArrayList(*const agents.Agent) = .empty,
    /// The target's model list answers 503.
    catalog_unavailable: bool = false,

    fn deinit(self: *SignInSwitchApp) void {
        for (self.child_agents.items) |child| {
            if (child.agent.session_persistence.session_preferences) |*preferences| preferences.deinit(self.alloc);
        }
        self.child_agents.deinit(self.alloc);
        self.auth.deinit(self.alloc);
        self.provider_selection.deinit();
        self.transcript.deinit(self.alloc);
        self.waiting.deinit(self.alloc);
    }

    pub fn writeDomainNotice(self: *SignInSwitchApp, notice: types.SemanticNotice, _: bool) !void {
        self.notice_topic = notice.topic;
        try self.transcript.appendSlice(self.alloc, notice.body);
        try self.transcript.append(self.alloc, '\n');
    }

    fn flushBeforeBlockingExternalWork(_: *SignInSwitchApp) !void {}

    fn urlOpener(_: *SignInSwitchApp) host.UrlOpener {
        return host.unavailable_url_opener;
    }

    pub fn startModelCacheWarmup(_: *SignInSwitchApp) void {}

    pub fn providerCatalog(self: *SignInSwitchApp, _: model_provider.ProviderId) ?model_catalog.Provider {
        return .{ .context = self, .fetch_fn = fetchCatalog };
    }

    fn fetchCatalog(raw: ?*anyopaque, a: std.mem.Allocator, _: model_catalog.FetchInput) std.mem.Allocator.Error!model_catalog.ProviderResult {
        const self: *SignInSwitchApp = @ptrCast(@alignCast(raw.?));
        if (self.catalog_unavailable) return .{ .failure = .{ .category = .http_status, .http_status = .service_unavailable, .retryable = true } };
        var entries: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
        errdefer model_catalog.freeModelCatalog(a, &entries);
        try entries.append(a, .{ .id = try a.dupe(u8, "gpt-5.6-sol"), .model_type = try a.dupe(u8, "language") });
        return .{ .catalog = entries };
    }

    pub fn agentWaitsForSignIn(self: *SignInSwitchApp, agent: *agents.Agent) bool {
        return std.mem.findScalar(*const agents.Agent, self.waiting.items, agent) != null;
    }

    /// Hosts `child` on `provider` and puts it on screen.
    fn showFork(self: *SignInSwitchApp, child: *ChildAgent, provider: model_provider.ProviderId) !void {
        child.agent.session_persistence.session_preferences = .{
            .provider = provider,
            .model = try self.alloc.dupe(u8, "openai/gpt-5"),
            .effort = .auto,
            .fast_mode = false,
        };
        try self.child_agents.append(self.alloc, child);
        self.screen_owner = &child.agent;
    }

    /// Waits for the switch's preparation and applies what it found.
    fn finishPreparation(self: *SignInSwitchApp, agent: *agents.Agent) !void {
        const task = self.auth.provider_preparation orelse return error.TestExpectedPreparation;
        if (task.thread) |thread| thread.join();
        task.thread = null;
        try Runtime(SignInSwitchApp).collectProviderPreparationFacts(self, agent);
    }

    /// A HOME with a saved Google plan session, as a completed Google
    /// sign-in leaves.
    fn saveGoogleLogin(alloc: std.mem.Allocator) !void {
        const dpop = @import("../auth/dpop.zig");
        const google_session = @import("../auth/google_session.zig");
        const seed: [dpop.seed_bytes]u8 = @splat(0x42);
        const key_pair = try dpop.keyPairFromSeed(seed);
        const encoded_key = try dpop.encodeSecretKeyAlloc(alloc, key_pair);
        defer alloc.free(encoded_key);
        const now_s = @divFloor(io_mod.milliTimestamp(), 1000);
        var mutation = try google_session.beginMutation(alloc);
        defer mutation.deinit(alloc);
        var record = google_session.Record{};
        defer record.deinit(alloc);
        try record.upsertAccount(alloc, .{
            .subject = "sub-plan-1",
            .email = "u@example.com",
            .client_id = "cid",
            .refresh_token = "1//refresh-secret",
            .refresh_token_expires_at_s = now_s + 86_400,
            .access_token = "ya29.plan-access",
            .access_token_expires_at_s = now_s + 3_600,
            .dpop_private_key = encoded_key,
            .dpop_nonce = null,
            .granted_scopes = &.{"openid"},
        }, true);
        try mutation.save(alloc, record);
    }

    /// A HOME with a saved Codex login, as a completed Codex sign-in leaves.
    fn saveCodexLogin(home: *@import("../auth/stored_login_testing.zig").StoredLoginHome) !void {
        try home.tmp.dir.writeFile(io_mod.getIo(), .{
            .sub_path = ".fx/chatgpt-auth.json",
            .data = "{\"version\":1,\"access_token\":\"codex-token\",\"refresh_token\":\"refresh\",\"expires_at_ms\":4102444800000,\"account_id\":\"acct_1\"}",
            .flags = .{ .permissions = std.Io.File.Permissions.fromMode(0o600) },
        });
    }
};

test "a sign-in continues a hidden agent's request on its provider even when the switch of the fork on screen fails" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var home: @import("../auth/stored_login_testing.zig").StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    try SignInSwitchApp.saveCodexLogin(&home);
    const Failure = enum { catalog_unavailable, fork_busy };
    for (std.enums.values(Failure)) |failure| {
        var app: SignInSwitchApp = .{ .workspace_root = home.home, .provider_selection = .init(alloc) };
        defer app.deinit();
        // `/fork` left the first instance's turn waiting for its Codex
        // sign-in, hidden, and put the fork on screen, on the Gateway.
        try app.provider_selection.replaceSelection(.codex, "gpt-5.6-sol");
        var fork_id = "fork".*;
        var fork: SignInSwitchApp.ChildAgent = .{ .id = &fork_id, .agent = .{ .role = .instance } };
        try app.showFork(&fork, .gateway);
        try app.waiting.append(alloc, &app.main_agent);
        switch (failure) {
            .catalog_unavailable => app.catalog_unavailable = true,
            .fork_busy => fork.agent.stream.active = true,
        }

        try Runtime(SignInSwitchApp).finishSubscriptionSignIn(&app, &fork.agent, .codex);
        if (failure == .catalog_unavailable) try app.finishPreparation(&fork.agent);

        // The fork stays on the Gateway, and the turn that waited for the
        // login goes on with it.
        try std.testing.expect(provider_runtime.providerOf(&app, &fork.agent).eql(.gateway));
        try std.testing.expect(app.main_agent.worker.recovery_continue_requested.load(.seq_cst));
        try std.testing.expect(!fork.agent.worker.recovery_continue_requested.load(.seq_cst));
    }
}

test "a sign-in that switches the fork on screen continues each waiting request once" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var home: @import("../auth/stored_login_testing.zig").StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    try SignInSwitchApp.saveCodexLogin(&home);
    var app: SignInSwitchApp = .{ .workspace_root = home.home, .provider_selection = .init(alloc) };
    defer app.deinit();
    // The first instance's turn waits for its Codex sign-in, hidden. The
    // fork on screen, on the Gateway, waits for its own sign-in.
    try app.provider_selection.replaceSelection(.codex, "gpt-5.6-sol");
    var fork_id = "fork".*;
    var fork: SignInSwitchApp.ChildAgent = .{ .id = &fork_id, .agent = .{ .role = .instance } };
    try app.showFork(&fork, .gateway);
    try app.waiting.appendSlice(alloc, &.{ &app.main_agent, &fork.agent });

    try Runtime(SignInSwitchApp).finishSubscriptionSignIn(&app, &fork.agent, .codex);
    // The sign-in continues the hidden turn at once, and its worker takes
    // the answer. The fork's turn waits for the switch.
    try std.testing.expect(app.main_agent.worker.recovery_continue_requested.swap(false, .seq_cst));
    try std.testing.expect(!fork.agent.worker.recovery_continue_requested.load(.seq_cst));

    try app.finishPreparation(&fork.agent);

    try std.testing.expect(provider_runtime.providerOf(&app, &fork.agent).eql(.codex));
    // The applied switch continues the fork's turn, and not the hidden one
    // a second time.
    try std.testing.expect(fork.agent.worker.recovery_continue_requested.load(.seq_cst));
    try std.testing.expect(!app.main_agent.worker.recovery_continue_requested.load(.seq_cst));
}

test "a Google sign-in continues a hidden agent's request once even when the switch of the fork on screen fails" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var home: @import("../auth/stored_login_testing.zig").StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    try SignInSwitchApp.saveGoogleLogin(alloc);
    const Failure = enum { catalog_unavailable, fork_busy };
    for (std.enums.values(Failure)) |failure| {
        var app: SignInSwitchApp = .{ .workspace_root = home.home, .provider_selection = .init(alloc) };
        defer app.deinit();
        // `/fork` left the first instance's turn waiting for its Google
        // sign-in, hidden, and put the fork on screen, on the Gateway.
        try app.provider_selection.replaceSelection(.google, "gemini-4-hydrogen");
        var fork_id = "fork".*;
        var fork: SignInSwitchApp.ChildAgent = .{ .id = &fork_id, .agent = .{ .role = .instance } };
        try app.showFork(&fork, .gateway);
        try app.waiting.append(alloc, &app.main_agent);
        switch (failure) {
            .catalog_unavailable => app.catalog_unavailable = true,
            .fork_busy => fork.agent.stream.active = true,
        }

        try Runtime(SignInSwitchApp).finishGoogleSignIn(&app, &fork.agent, "u@example.com");
        // The sign-in continues the hidden turn at once, and its worker
        // takes the answer.
        try std.testing.expect(app.main_agent.worker.recovery_continue_requested.swap(false, .seq_cst));
        if (failure == .catalog_unavailable) try app.finishPreparation(&fork.agent);

        // The switch that failed continues nothing more, and the fork stays
        // on the Gateway.
        try std.testing.expect(provider_runtime.providerOf(&app, &fork.agent).eql(.gateway));
        try std.testing.expect(!app.main_agent.worker.recovery_continue_requested.load(.seq_cst));
        try std.testing.expect(!fork.agent.worker.recovery_continue_requested.load(.seq_cst));
    }
}

test "a Google sign-in that switches the fork on screen continues each waiting request once" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var home: @import("../auth/stored_login_testing.zig").StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    try SignInSwitchApp.saveGoogleLogin(alloc);
    var app: SignInSwitchApp = .{ .workspace_root = home.home, .provider_selection = .init(alloc) };
    defer app.deinit();
    // The first instance's turn waits for its Google sign-in, hidden. The
    // fork on screen, on the Gateway, waits for its own sign-in.
    try app.provider_selection.replaceSelection(.google, "gemini-4-hydrogen");
    var fork_id = "fork".*;
    var fork: SignInSwitchApp.ChildAgent = .{ .id = &fork_id, .agent = .{ .role = .instance } };
    try app.showFork(&fork, .gateway);
    try app.waiting.appendSlice(alloc, &.{ &app.main_agent, &fork.agent });

    try Runtime(SignInSwitchApp).finishGoogleSignIn(&app, &fork.agent, "u@example.com");
    try std.testing.expect(app.main_agent.worker.recovery_continue_requested.swap(false, .seq_cst));
    try std.testing.expect(!fork.agent.worker.recovery_continue_requested.load(.seq_cst));

    try app.finishPreparation(&fork.agent);

    try std.testing.expect(provider_runtime.providerOf(&app, &fork.agent).eql(.google));
    try std.testing.expect(fork.agent.worker.recovery_continue_requested.load(.seq_cst));
    try std.testing.expect(!app.main_agent.worker.recovery_continue_requested.load(.seq_cst));
}

test "a sign-in code that expires closes the recovery of every agent that waits for it, with one notice" {
    const alloc = std.testing.allocator;
    var app = try SignInWaitersApp.init(alloc);
    defer app.deinit();
    var fork_id = "fork".*;
    var same_id = "same".*;
    var other_id = "other".*;
    var fork: SignInWaitersApp.ChildAgent = .{ .id = &fork_id, .agent = .{ .role = .instance } };
    var same: SignInWaitersApp.ChildAgent = .{ .id = &same_id, .agent = .{ .role = .instance } };
    var other: SignInWaitersApp.ChildAgent = .{ .id = &other_id, .agent = .{ .role = .instance } };
    try app.host(&fork, .codex);
    try app.host(&same, .gateway);
    try app.host(&other, .codex);
    app.screen_owner = &fork.agent;
    // `/fork` put the idle fork on screen and left the first instance's turn
    // waiting for the Vercel sign-in. Another instance waits for the same
    // sign-in, and one waits for its Codex sign-in.
    try app.waiting.appendSlice(alloc, &.{ &app.main_agent, &same.agent, &other.agent });
    app.auth.sign_in_transition = .{ .failed = error.ExpiredToken };

    try Runtime(SignInWaitersApp).collectSignInFacts(&app, &fork.agent);

    try std.testing.expect(SignInWaitersApp.signInClosed(&app.main_agent));
    try std.testing.expect(SignInWaitersApp.signInClosed(&same.agent));
    try std.testing.expect(!SignInWaitersApp.signInClosed(&other.agent));
    try std.testing.expect(!SignInWaitersApp.signInClosed(&fork.agent));
    const notice = "The Vercel sign-in code expired. Your current login is unchanged";
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, app.transcript.items, notice));
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "run /login to try again") == null);
}

const TestModelCache = struct {
    models_path: []const u8 = "/models",
    reset_count: usize = 0,

    fn reset(self: *TestModelCache) void {
        self.reset_count += 1;
    }

    fn resetForProviderChange(self: *TestModelCache) void {
        self.reset_count += 1;
    }
};

const BusySignInAuth = struct {
    start_count: usize = 0,
    /// Each sign-in fails to start, as when its callback port is taken.
    fail_start: bool = false,
    /// A provider's preparation runs.
    preparation_pending: bool = false,

    pub fn providerPreparationPending(self: *const BusySignInAuth) bool {
        return self.preparation_pending;
    }

    pub fn providerPreparationSwitchesProvider(self: *const BusySignInAuth) bool {
        return self.preparation_pending;
    }

    fn start(self: *BusySignInAuth) !bool {
        self.start_count += 1;
        if (self.fail_start) return error.AddressInUse;
        return true;
    }

    fn openChatGptSignInPickerFromRoot(self: *BusySignInAuth, _: std.mem.Allocator) !bool {
        return self.start();
    }

    fn openGrokSignInPickerFromRoot(self: *BusySignInAuth, _: std.mem.Allocator) !bool {
        return self.start();
    }

    fn openGoogleSignInPickerFromRoot(self: *BusySignInAuth, _: std.mem.Allocator) !bool {
        return self.start();
    }

    fn openSignInPickerFromRoot(self: *BusySignInAuth, _: std.mem.Allocator) !bool {
        return self.start();
    }

    fn openSignInPicker(self: *BusySignInAuth, _: std.mem.Allocator) !bool {
        return self.start();
    }

    fn openChatGptSignInPickerForProviderSwitch(self: *BusySignInAuth, _: std.mem.Allocator) !bool {
        return self.start();
    }

    fn openGrokSignInPickerForProviderSwitch(self: *BusySignInAuth, _: std.mem.Allocator) !bool {
        return self.start();
    }

    fn openGoogleSignInPickerForProviderSwitch(self: *BusySignInAuth, _: std.mem.Allocator) !bool {
        return self.start();
    }

    fn signInBrowserUrlAlloc(_: *BusySignInAuth, _: std.mem.Allocator) !?[]u8 {
        return null;
    }
};

const BusySignInApp = struct {
    pub const host_profile = runtime_profile.native;

    alloc: std.mem.Allocator = std.testing.allocator,
    selected_provider: model_provider.ProviderId = .gateway,
    selected_model: std.ArrayList(u8) = .empty,
    auth: BusySignInAuth = .{},
    main_agent: struct {
        submission: @import("input_submit_runtime.zig").State = .{},
        stream: struct { active: bool = false } = .{},
        worker: struct {
            queued_prompts: usize = 0,

            fn queuedPromptCount(self: @This()) usize {
                return self.queued_prompts;
            }
        } = .{},
    } = .{},
    shell: struct { render_requests: TestRenderRequests = .{} } = .{},
    notice_count: usize = 0,
    flush_count: usize = 0,
    retry_cancel_count: usize = 0,
    /// The request in flight waits for the person to sign in again.
    waits_for_sign_in: bool = false,

    pub fn agentWaitsForSignIn(self: *const BusySignInApp, _: anytype) bool {
        return self.waits_for_sign_in;
    }

    fn deinit(self: *BusySignInApp) void {
        self.selected_model.deinit(self.alloc);
    }

    pub fn cancelPromptRetryAfterAuth(self: *BusySignInApp, prompt_agent: anytype) void {
        self.retry_cancel_count += 1;
        prompt_agent.submission.retry_after_auth = false;
    }

    pub fn writeDomainNotice(self: *BusySignInApp, _: types.SemanticNotice, _: bool) !void {
        self.notice_count += 1;
    }

    fn flushBeforeBlockingExternalWork(self: *BusySignInApp) !void {
        self.flush_count += 1;
    }

    fn urlOpener(_: *BusySignInApp) host.UrlOpener {
        return host.unavailable_url_opener;
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

test "interactive subscription sign-in rejects active and queued work before OAuth" {
    const cases = [_]struct {
        stream_active: bool,
        queued_prompts: usize,
    }{
        .{ .stream_active = true, .queued_prompts = 0 },
        .{ .stream_active = false, .queued_prompts = 1 },
    };

    for (cases) |case| {
        inline for ([_]model_provider.ProviderId{ .codex, .grok, .google }) |provider| {
            var app: BusySignInApp = .{};
            defer app.deinit();
            app.agent().stream.active = case.stream_active;
            app.agent().worker.queued_prompts = case.queued_prompts;

            // A refused sign-in says it opened none.
            const opened = switch (provider) {
                .codex => try Runtime(BusySignInApp).beginChatGptSignIn(&app, (&app).agent()),
                .grok => try Runtime(BusySignInApp).beginGrokSignIn(&app, (&app).agent()),
                .google => try Runtime(BusySignInApp).beginGoogleSignIn(&app, (&app).agent()),
                .gateway, .configured => unreachable,
            };
            try std.testing.expect(!opened);

            try std.testing.expectEqual(@as(usize, 0), app.auth.start_count);
            try std.testing.expectEqual(@as(usize, 0), app.flush_count);
            try std.testing.expectEqual(@as(usize, 1), app.notice_count);
        }
    }
}

/// Each way a person opens a sign-in.
const SignInStart = enum { codex, grok, google, google_picker, vercel_picker, vercel_root };

fn startSignIn(app: *BusySignInApp, start: SignInStart) !void {
    switch (start) {
        .codex => _ = try Runtime(BusySignInApp).beginChatGptSignIn(app, app.agent()),
        .grok => _ = try Runtime(BusySignInApp).beginGrokSignIn(app, app.agent()),
        .google => _ = try Runtime(BusySignInApp).beginGoogleSignIn(app, app.agent()),
        .google_picker => try Runtime(BusySignInApp).beginGoogleSignInForProviderPicker(app, app.agent()),
        // `/provider vercel oauth`.
        .vercel_picker => try Runtime(BusySignInApp).beginSignInForProviderPicker(app, app.agent()),
        // The `/auth` hub's Vercel row, and onboarding's.
        .vercel_root => _ = try Runtime(BusySignInApp).beginSignIn(app, app.agent(), true),
    }
}

test "a sign-in waits while a prompt that passed its credential check waits to start, but not for one that waits for the sign-in" {
    const Start = SignInStart;
    const Waiting = enum { admitted, queued, awaiting_auth };
    for (std.enums.values(Waiting)) |waiting| {
        for (std.enums.values(Start)) |start| {
            var app: BusySignInApp = .{};
            defer app.deinit();
            app.agent().submission.pending = .{ .draft = .{ .turn_id = 1, .prompt = &.{}, .images = &.{}, .skill_display_spans = &.{} } };
            defer app.agent().submission.pending = null;
            switch (waiting) {
                .admitted => {
                    app.agent().submission.pending.?.phase = .adopted;
                    app.agent().submission.pending.?.credential_admitted = true;
                },
                .queued => app.agent().submission.pending.?.phase = .queued,
                .awaiting_auth => app.agent().submission.pending.?.phase = .awaiting_auth,
            }

            try startSignIn(&app, start);

            if (waiting == .awaiting_auth) {
                // The prompt waits for this sign-in, so the sign-in starts.
                try std.testing.expectEqual(@as(usize, 1), app.auth.start_count);
                try std.testing.expectEqual(@as(usize, 0), app.notice_count);
            } else {
                // Its credential stays until it starts: one refusal, and no sign-in.
                try std.testing.expectEqual(@as(usize, 0), app.auth.start_count);
                try std.testing.expectEqual(@as(usize, 0), app.flush_count);
                try std.testing.expectEqual(@as(usize, 1), app.notice_count);
            }
        }
    }
}

test "a sign-in waits while a provider's preparation runs, but not the one a prompt in awaiting_auth waits for" {
    for ([_]bool{ false, true }) |awaiting_auth| {
        for (std.enums.values(SignInStart)) |start| {
            var app: BusySignInApp = .{};
            defer app.deinit();
            app.auth.preparation_pending = true;
            if (awaiting_auth) {
                app.agent().submission.pending = .{ .draft = .{ .turn_id = 1, .prompt = &.{}, .images = &.{}, .skill_display_spans = &.{} } };
                app.agent().submission.pending.?.phase = .awaiting_auth;
            }
            defer app.agent().submission.pending = null;

            try startSignIn(&app, start);

            if (awaiting_auth) {
                try std.testing.expectEqual(@as(usize, 1), app.auth.start_count);
                try std.testing.expectEqual(@as(usize, 0), app.notice_count);
            } else {
                // One refusal, and no sign-in.
                try std.testing.expectEqual(@as(usize, 0), app.auth.start_count);
                try std.testing.expectEqual(@as(usize, 0), app.flush_count);
                try std.testing.expectEqual(@as(usize, 1), app.notice_count);
            }
        }
    }
}

test "a sign-in that renews the request waiting for it opens, while a prompt or a preparation waits too" {
    for ([_]struct { start: SignInStart, provider: model_provider.ProviderId }{
        .{ .start = .vercel_picker, .provider = .gateway },
        .{ .start = .vercel_root, .provider = .gateway },
        .{ .start = .codex, .provider = .codex },
        .{ .start = .google, .provider = .google },
    }) |case| {
        var app: BusySignInApp = .{};
        defer app.deinit();
        app.selected_provider = case.provider;
        app.waits_for_sign_in = true;
        app.agent().stream.active = true;
        app.auth.preparation_pending = true;
        app.agent().submission.pending = .{ .draft = .{ .turn_id = 1, .prompt = &.{}, .images = &.{}, .skill_display_spans = &.{} } };
        app.agent().submission.pending.?.phase = .queued;
        defer app.agent().submission.pending = null;

        try startSignIn(&app, case.start);

        try std.testing.expectEqual(@as(usize, 1), app.auth.start_count);
        try std.testing.expectEqual(@as(usize, 0), app.notice_count);
    }
}

test "every sign-in opens exactly when the one rule lets it, for every waiting prompt, preparation, renewal, and stream" {
    const Waiting = enum { none, admitted, queued, awaiting_auth };
    const providers = [_]model_provider.ProviderId{ .gateway, .codex, .google };
    var opened: usize = 0;
    var refused: usize = 0;
    for (std.enums.values(SignInStart)) |start| {
        const target: model_provider.ProviderId = switch (start) {
            .codex => .codex,
            .grok => .grok,
            .google, .google_picker => .google,
            .vercel_picker, .vercel_root => .gateway,
        };
        for (std.enums.values(Waiting)) |waiting| for ([_]bool{ false, true }) |preparation| for ([_]bool{ false, true }) |waits_for_sign_in| for ([_]bool{ false, true }) |stream_active| for (providers) |selected| {
            var app: BusySignInApp = .{};
            defer app.deinit();
            app.selected_provider = selected;
            app.waits_for_sign_in = waits_for_sign_in;
            app.agent().stream.active = stream_active;
            app.auth.preparation_pending = preparation;
            if (waiting != .none) {
                app.agent().submission.pending = .{ .draft = .{ .turn_id = 1, .prompt = &.{}, .images = &.{}, .skill_display_spans = &.{} } };
            }
            defer app.agent().submission.pending = null;
            switch (waiting) {
                .none => {},
                .admitted => {
                    app.agent().submission.pending.?.phase = .adopted;
                    app.agent().submission.pending.?.credential_admitted = true;
                },
                .queued => app.agent().submission.pending.?.phase = .queued,
                .awaiting_auth => app.agent().submission.pending.?.phase = .awaiting_auth,
            }

            try startSignIn(&app, start);

            // The rule, written from its statement: a renewal of the request that waits for this sign-in, on its
            // own provider, always opens. Otherwise a prompt that passed its credential check or is queued, and
            // active work, refuse it; past them, a preparation refuses it unless the prompt waits for the sign-in.
            const renews = waits_for_sign_in and selected.eql(target);
            const prompt_holds = waiting == .admitted or waiting == .queued;
            const opens = renews or (!prompt_holds and !stream_active and (!preparation or waiting == .awaiting_auth));
            try std.testing.expectEqual(@as(usize, if (opens) 1 else 0), app.auth.start_count);
            try std.testing.expectEqual(@as(usize, if (opens) 0 else 1), app.notice_count);
            if (opens) opened += 1 else refused += 1;
        };
    }
    try std.testing.expect(opened > 0 and refused > 0);
}

test "every sign-in that fails to start lets the prompts waiting for it go, a provider switch's too" {
    const Start = enum { codex, grok, google, google_picker, vercel_picker, vercel_root, codex_switch, grok_switch };
    for (std.enums.values(Start)) |start| {
        var app: BusySignInApp = .{};
        defer app.deinit();
        app.auth.fail_start = true;

        switch (start) {
            .codex => try std.testing.expect(!try Runtime(BusySignInApp).beginChatGptSignIn(&app, (&app).agent())),
            .grok => try std.testing.expect(!try Runtime(BusySignInApp).beginGrokSignIn(&app, (&app).agent())),
            .google => try std.testing.expect(!try Runtime(BusySignInApp).beginGoogleSignIn(&app, (&app).agent())),
            .google_picker => try Runtime(BusySignInApp).beginGoogleSignInForProviderPicker(&app, (&app).agent()),
            .vercel_picker => try Runtime(BusySignInApp).beginSignInForProviderPicker(&app, (&app).agent()),
            .vercel_root => try std.testing.expect(!try Runtime(BusySignInApp).beginSignIn(&app, (&app).agent(), true)),
            .codex_switch => try Runtime(BusySignInApp).beginCodexSignInForProviderSwitch(&app, (&app).agent()),
            .grok_switch => try Runtime(BusySignInApp).beginGrokSignInForProviderSwitch(&app, (&app).agent()),
        }

        try std.testing.expectEqual(@as(usize, 1), app.auth.start_count);
        // The waiting prompt and the prompts held behind it leave, with one counted notice.
        try std.testing.expectEqual(@as(usize, 1), app.retry_cancel_count);
        // The sign-in's own error.
        try std.testing.expectEqual(@as(usize, 1), app.notice_count);
    }
}

test "a refused sign-in says in /trace why it was refused" {
    const Reason = enum { prompt_waits, work_active, preparation };
    for (std.enums.values(Reason)) |reason| {
        var app: BusySignInApp = .{};
        defer app.deinit();
        sign_in_trace.reset();
        defer sign_in_trace.reset();
        switch (reason) {
            .prompt_waits => {
                app.agent().submission.pending = .{ .draft = .{ .turn_id = 1, .prompt = &.{}, .images = &.{}, .skill_display_spans = &.{} } };
                app.agent().submission.pending.?.phase = .queued;
            },
            .work_active => app.agent().stream.active = true,
            .preparation => app.auth.preparation_pending = true,
        }
        defer app.agent().submission.pending = null;

        try startSignIn(&app, .codex);

        try std.testing.expectEqual(@as(usize, 0), app.auth.start_count);
        var events: [2]sign_in_trace.Event = undefined;
        try std.testing.expectEqual(@as(usize, 1), sign_in_trace.snapshot(&events));
        try std.testing.expectEqualStrings("sign_in_start", events[0].name());
        try std.testing.expect(!events[0].failed);
        var expected_buf: [96]u8 = undefined;
        const expected = try std.mem.print(&expected_buf, "outcome=refused provider=codex reason={t}", .{reason});
        try std.testing.expectEqualStrings(expected, events[0].detail());
    }
}

test "a credential repair the admission refuses leaves no sign-in retry behind" {
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.active_source = .fx_login;
    app.auth.credential_due = true;
    app.auth.credential_failure = .{ .source = .fx_login, .reason = .invalid_credential };
    // The prompt is typed behind one that waits to start, so the Vercel sign-in its repair needs is refused.
    app.agent().submission.pending = .{ .draft = .{ .turn_id = 1, .prompt = &.{}, .images = &.{}, .skill_display_spans = &.{} } };
    app.agent().submission.pending.?.phase = .queued;
    defer app.agent().submission.pending = null;

    try std.testing.expect(!try Runtime(TestApp).admitQueuedPromptCredential(&app, (&app).agent()));

    try std.testing.expectEqual(@as(usize, 0), app.auth.sign_in_start_count);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Vercel sign-in is unavailable until active and queued work finishes.") != null);
    // No sign-in opened, so none can later send what the composer holds.
    try std.testing.expect(!app.agent().submission.retry_after_auth);
}

test "every refused sign-in clears a retry no waiting prompt owns, and a prompt that waits for a sign-in keeps its own" {
    for (std.enums.values(SignInStart)) |start| for ([_]bool{ false, true }) |prompt_awaits_sign_in| {
        var app: BusySignInApp = .{};
        defer app.deinit();
        app.agent().stream.active = true;
        app.agent().submission.retry_after_auth = true;
        if (prompt_awaits_sign_in) {
            app.agent().submission.pending = .{ .draft = .{ .turn_id = 1, .prompt = &.{}, .images = &.{}, .skill_display_spans = &.{} } };
            app.agent().submission.pending.?.phase = .awaiting_auth;
        }
        defer app.agent().submission.pending = null;

        try startSignIn(&app, start);

        try std.testing.expectEqual(@as(usize, 0), app.auth.start_count);
        try std.testing.expectEqual(@as(usize, 1), app.notice_count);
        // The prompt still waits for its sign-in, which the person can open once the work ends; nothing drops it.
        try std.testing.expectEqual(prompt_awaits_sign_in, app.agent().submission.retry_after_auth);
        try std.testing.expectEqual(@as(usize, if (prompt_awaits_sign_in) 0 else 1), app.retry_cancel_count);
    };
}

test "a sign-out of the selected provider waits while a prompt that passed its credential check waits to start" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    // Every logout here reads and writes this empty home only, never the developer's own login.
    const env = try StartupCredentialTestEnv.install(alloc, &.{.{ "HOME", home }});
    defer env.deinit(alloc);

    const Waiting = enum { admitted, queued, awaiting_auth };
    for (std.enums.values(Waiting)) |waiting| for ([_][]const u8{ "", "vercel", "codex" }) |target| {
        var app: TestApp = .{};
        defer app.deinit();
        app.agent().submission.pending = .{ .draft = .{ .turn_id = 1, .prompt = &.{}, .images = &.{}, .skill_display_spans = &.{} } };
        defer app.agent().submission.pending = null;
        switch (waiting) {
            .admitted => {
                app.agent().submission.pending.?.phase = .adopted;
                app.agent().submission.pending.?.credential_admitted = true;
            },
            .queued => app.agent().submission.pending.?.phase = .queued,
            .awaiting_auth => app.agent().submission.pending.?.phase = .awaiting_auth,
        }

        try Runtime(TestApp).runLogoutCommand(&app, (&app).agent(), target);

        // The Vercel login is the selected provider's credential, which the waiting prompt would use. A Codex
        // sign-out leaves it as it is, and a prompt in awaiting_auth has no credential to keep.
        const refused = std.mem.find(u8, app.transcript.items, "Sign out is unavailable until active and queued work finishes.") != null;
        const selected = !std.mem.eql(u8, target, "codex");
        try std.testing.expectEqual(selected and waiting != .awaiting_auth, refused);
    };
}

const TestSelectedTeam = struct {
    fn deinit(_: *TestSelectedTeam, _: std.mem.Allocator) void {}
};

const TestTeamSelection = struct {
    /// The rows `teams.items` shows; `TestAuth.loadedTeamSelection` points
    /// it here, so a test can change a row's state.
    rows: [1]login_flow.Team = .{testTeam("team_labs", "vercel-labs", "Vercel Labs", .unchecked)},
    teams: struct {
        items: []login_flow.Team = &.{},
    } = .{},
    select_count: usize = 0,
    /// When set, `validationCredential` fails with it, as the real team
    /// list does when its login is gone or the row is stale.
    validation_error: ?error{ NoSession, InvalidTeamSelection } = null,

    fn validationCredential(
        self: *const TestTeamSelection,
        alloc: std.mem.Allocator,
        index: usize,
    ) !credentials.Credential {
        if (self.validation_error) |err| return err;
        if (index >= self.teams.items.len) return error.InvalidTeamSelection;
        return .{
            .token = try alloc.dupe(u8, "candidate-token"),
            .source = .fx_login,
            .team_slug = try alloc.dupe(u8, self.teams.items[index].slug),
        };
    }

    fn select(
        self: *TestTeamSelection,
        _: std.mem.Allocator,
        index: usize,
    ) error{ InvalidTeamSelection, SessionChanged, NoSession }!TestSelectedTeam {
        if (index >= self.teams.items.len) return error.InvalidTeamSelection;
        self.select_count += 1;
        return .{};
    }
};

const TestAuth = struct {
    /// Finished revocations that `takeRemoteRevocation` hands out, in order.
    revocation_outcomes: [4]?auth_runtime.RemoteRevocationOutcome = @splat(null),
    /// What `takeKeptSignOutsDropped` hands out once.
    kept_sign_outs_dropped: u32 = 0,
    startup_pending: bool = false,
    select_result: ?bool = false,
    sign_in_transition: login_flow.SignInTransition = .none,
    logout_changed: bool = false,
    reselect_changed: bool = true,
    selected_credential: ?credentials.Credential = null,
    logout_reconcile_error: ?anyerror = null,
    refresh_change: auth_transition.CredentialChange = .none,
    refresh_error: ?anyerror = null,
    selected_source: ?credentials.Source = null,
    active_source: ?credentials.Source = .ai_gateway_api_key,
    onboarding_skipped: bool = false,
    refresh_count: usize = 0,
    logout_reconcile_count: usize = 0,
    source_inventory_refresh_count: usize = 0,
    credential_failure: ?auth_runtime.CredentialFailure = null,
    credential_notice_screens: auth_runtime.NoticeScreens = .{},
    picker_opened: bool = false,
    picker_provider: model_provider.ProviderId = .gateway,
    picker_closed: bool = false,
    gateway_ready: bool = true,
    /// The team of the credential fx uses now, or null for one with no team,
    /// such as an API key.
    gateway_team_slug: ?[]const u8 = null,
    catalog_ready: bool = true,
    gateway_ready_after_refresh_count: ?usize = null,
    /// A credential is selected but past its refresh deadline.
    credential_due: bool = false,
    team_selection: TestTeamSelection = .{},
    sign_in_url: ?[]const u8 = null,
    picker_pop_count: usize = 0,
    reselect_count: usize = 0,
    sign_in_entry_active: bool = false,
    sign_in_start_count: usize = 0,
    saved_sign_in_token_cleared_count: usize = 0,
    sign_in_code_entry_active: bool = false,
    sign_in_code_toggle_count: usize = 0,
    sign_in_code_toggle_succeeds: bool = true,
    sign_in_code_submit_count: usize = 0,
    sign_in_code_submit_succeeds: bool = true,
    sign_in_code_submit_error: ?anyerror = null,
    api_key_entry_active: bool = false,
    api_key_save_count: usize = 0,
    team_sign_in_open_count: usize = 0,
    google_logout_reconcile_count: usize = 0,
    remote_revocation_count: usize = 0,
    inventory_refresh_action: ?auth_runtime.InventoryRefreshAction = null,
    inventory_refresh_fails: bool = false,
    prompt_refresh_start: auth_runtime.PromptCredentialRefreshStart = .not_needed,
    prompt_refresh_start_count: usize = 0,
    provider_preparation: ?auth_runtime.ProviderPreparationKind = null,
    preparation_activates_gateway: bool = false,
    preparation_cancelled: bool = false,
    vault_epoch: u64 = 0,
    last_invalidated_source: ?credentials.Source = null,
    last_invalidated_event: ?auth_runtime.VaultEvent = null,
    invalidation_count: usize = 0,

    pub fn invalidateVault(self: *TestAuth, source: ?credentials.Source, event: auth_runtime.VaultEvent) u64 {
        self.vault_epoch += 1;
        self.invalidation_count += 1;
        self.last_invalidated_source = source;
        self.last_invalidated_event = event;
        return self.vault_epoch;
    }

    pub fn providerPreparationPending(self: *const TestAuth) bool {
        return self.provider_preparation != null;
    }

    pub fn providerPreparationKind(self: *const TestAuth) ?auth_runtime.ProviderPreparationKind {
        return self.provider_preparation;
    }

    pub fn providerPreparationSwitchesProvider(self: *const TestAuth) bool {
        const kind = self.provider_preparation orelse return false;
        return kind == .provider or self.preparation_activates_gateway;
    }

    fn cancelProviderPreparation(self: *TestAuth) bool {
        if (self.provider_preparation == null) return false;
        self.preparation_cancelled = true;
        return true;
    }

    fn takeCancelledProviderPreparation(self: *TestAuth) bool {
        if (!self.preparation_cancelled) return false;
        self.preparation_cancelled = false;
        self.provider_preparation = null;
        return true;
    }

    fn takeRemoteRevocation(self: *TestAuth) ?auth_runtime.RemoteRevocationOutcome {
        for (&self.revocation_outcomes) |*slot| {
            if (slot.*) |outcome| {
                slot.* = null;
                return outcome;
            }
        }
        return null;
    }

    fn takeKeptSignOutsDropped(self: *TestAuth) u32 {
        defer self.kept_sign_outs_dropped = 0;
        return self.kept_sign_outs_dropped;
    }

    fn credentialSource(self: *const TestAuth) ?credentials.Source {
        return self.active_source;
    }

    fn view(self: *const TestAuth) auth_runtime.View {
        return .{
            .active_source = self.active_source,
            .available_inactive_sources = .empty,
            .selected_team = null,
            .refreshable = if (self.active_source) |source|
                credentials.sourceRefreshable(source)
            else
                false,
            .stored_key_status = .not_attempted,
            .fx_login_status = .not_attempted,
            .onboarding_skipped = self.onboarding_skipped,
        };
    }

    pub fn beginPromptCredentialRefresh(self: *TestAuth) auth_runtime.PromptCredentialRefreshStart {
        self.prompt_refresh_start_count += 1;
        return self.prompt_refresh_start;
    }

    fn pollPromptCredentialRefresh(_: *TestAuth) auth_runtime.PromptCredentialRefreshPoll {
        return .idle;
    }

    pub fn cancelPromptCredentialRefresh(_: *TestAuth) void {}

    fn selectSource(self: *TestAuth, _: std.mem.Allocator, source: credentials.Source) !?bool {
        self.selected_source = source;
        if (self.select_result != null) self.active_source = source;
        return self.select_result;
    }

    fn pollSignInTransition(self: *TestAuth, _: std.mem.Allocator) login_flow.SignInTransition {
        const transition = self.sign_in_transition;
        self.sign_in_transition = .none;
        return transition;
    }

    fn pulseSignIn(_: *TestAuth, _: std.mem.Allocator) void {}

    fn popPickerStage(self: *TestAuth, _: std.mem.Allocator) bool {
        self.picker_pop_count += 1;
        return true;
    }

    fn signInEntryActive(self: *const TestAuth) bool {
        return self.sign_in_entry_active;
    }

    fn openSignInPicker(self: *TestAuth, _: std.mem.Allocator) !bool {
        if (self.sign_in_entry_active) return false;
        self.sign_in_entry_active = true;
        self.sign_in_start_count += 1;
        return true;
    }

    fn openSignInPickerFromRoot(self: *TestAuth, alloc: std.mem.Allocator) !bool {
        return self.openSignInPicker(alloc);
    }

    pub fn startupCredentialPending(self: *const TestAuth) bool {
        return self.startup_pending;
    }

    fn openChatGptSignInPickerFromRoot(self: *TestAuth, alloc: std.mem.Allocator) !bool {
        return self.openSignInPicker(alloc);
    }

    fn openGrokSignInPickerFromRoot(self: *TestAuth, alloc: std.mem.Allocator) !bool {
        return self.openSignInPicker(alloc);
    }

    fn openGoogleSignInPickerFromRoot(self: *TestAuth, alloc: std.mem.Allocator) !bool {
        return self.openSignInPicker(alloc);
    }

    fn openGoogleSignInPickerForProviderSwitch(self: *TestAuth, alloc: std.mem.Allocator) !bool {
        return self.openSignInPicker(alloc);
    }

    fn signInCodeEntryActive(self: *const TestAuth) bool {
        return self.sign_in_code_entry_active;
    }

    fn toggleSignInCodeEntry(self: *TestAuth) bool {
        self.sign_in_code_toggle_count += 1;
        if (!self.sign_in_code_toggle_succeeds) return false;
        self.sign_in_code_entry_active = !self.sign_in_code_entry_active;
        return true;
    }

    fn submitSignInCode(self: *TestAuth, _: std.mem.Allocator) !bool {
        self.sign_in_code_submit_count += 1;
        if (self.sign_in_code_submit_error) |err| return err;
        return self.sign_in_code_submit_succeeds;
    }

    fn deleteSignInCodeByte(_: *TestAuth) bool {
        return true;
    }

    fn appendSignInCodeByte(_: *TestAuth, _: std.mem.Allocator, _: u8) !bool {
        return true;
    }

    fn teamPickerActive(_: *const TestAuth) bool {
        return false;
    }

    pub fn clearSavedSignInToken(self: *TestAuth) void {
        self.saved_sign_in_token_cleared_count += 1;
    }

    fn deleteTeamQueryByte(_: *TestAuth) bool {
        return false;
    }

    fn appendTeamQueryByte(_: *TestAuth, _: std.mem.Allocator, _: u8) !bool {
        return false;
    }

    fn apiKeyEntryActive(self: *const TestAuth) bool {
        return self.api_key_entry_active;
    }

    fn deleteApiKeyByte(_: *TestAuth) bool {
        return false;
    }

    fn appendApiKeyByte(_: *TestAuth, _: std.mem.Allocator, _: u8) !bool {
        return false;
    }

    pub fn pickerView(self: *const TestAuth) auth_runtime.PickerView {
        return .{
            .active = false,
            .available_sources = .empty,
            .selected_choice = null,
            .active_source = null,
            .include_skip = false,
            .api_key_mask_count = if (self.api_key_entry_active) 1 else 0,
        };
    }

    fn beginApiKeySave(self: *TestAuth, _: std.mem.Allocator, _: ?auth_runtime.ApiKeySaveTicket) auth_runtime.ApiKeySaveStart {
        self.api_key_save_count += 1;
        return .empty;
    }

    fn openTeamPicker(_: *TestAuth, _: std.mem.Allocator, _: *login_flow.TeamSelection) void {}

    fn openSignedInTeamPicker(_: *TestAuth, _: std.mem.Allocator, _: *login_flow.TeamSelection) void {}

    fn refreshSelectedCredentialIfNeeded(
        self: *TestAuth,
        _: std.mem.Allocator,
    ) !auth_transition.CredentialChange {
        self.refresh_count += 1;
        if (self.refresh_error) |err| return err;
        if (self.gateway_ready_after_refresh_count == self.refresh_count) self.gateway_ready = true;
        return self.refresh_change;
    }

    pub fn gatewayCredential(self: *const TestAuth) ?TestGatewayCredential {
        return if (self.gateway_ready) .{ .api_key = "refreshed-key", .team_slug = self.gateway_team_slug } else null;
    }

    fn queuedPromptCredential(self: *const TestAuth) ?TestGatewayCredential {
        if (self.gateway_ready) return .{ .api_key = "refreshed-key" };
        return if (self.credential_due) .{ .api_key = "due-key" } else null;
    }

    fn adoptPreparedCredential(
        self: *TestAuth,
        _: std.mem.Allocator,
        _: *credentials.Credential,
    ) auth_transition.CredentialChange {
        return self.refresh_change;
    }

    fn modelCatalogAccess(self: *const TestAuth) credentials.CatalogAccess {
        return if (self.catalog_ready)
            credentials.catalogAccessForCredential(.fx_login, "refreshed-key", "team_123")
        else
            .{ .public_only = .fx_login_team_required };
    }

    fn reconcileAfterFxLoginLogout(self: *TestAuth, _: std.mem.Allocator) !bool {
        self.logout_reconcile_count += 1;
        if (self.logout_reconcile_error) |err| return err;
        return self.logout_changed;
    }

    pub fn reconcileAfterGoogleLogout(self: *TestAuth, _: std.mem.Allocator) !bool {
        self.google_logout_reconcile_count += 1;
        return self.logout_changed;
    }

    pub fn beginRemoteRevocation(self: *TestAuth, target: auth_runtime.RemoteRevocation, _: ?pending_revocation.Lease) bool {
        var owned = target;
        owned.deinit();
        self.remote_revocation_count += 1;
        return true;
    }

    fn refreshSourceInventory(self: *TestAuth, _: std.mem.Allocator) !void {
        self.source_inventory_refresh_count += 1;
    }

    fn openOnboardingPicker(self: *TestAuth, _: std.mem.Allocator) void {
        self.picker_opened = true;
    }

    fn beginSourceInventoryRefresh(
        self: *TestAuth,
        _: std.mem.Allocator,
        action: auth_runtime.InventoryRefreshAction,
    ) auth_runtime.InventoryRefreshStart {
        if (self.inventory_refresh_action != null) return .busy;
        self.source_inventory_refresh_count += 1;
        self.inventory_refresh_action = action;
        return .started;
    }

    fn takeSourceInventoryRefresh(
        self: *TestAuth,
    ) ?auth_runtime.InventoryRefreshResult {
        const action = self.inventory_refresh_action orelse return null;
        self.inventory_refresh_action = null;
        return if (self.inventory_refresh_fails)
            .{ .failed = action }
        else
            .{ .ready = action };
    }

    pub fn recordCredentialFailure(
        self: *TestAuth,
        failure: auth_runtime.CredentialFailure,
        options: struct { notify: bool = true, screen: auth_runtime.NoticeScreen = auth_runtime.main_notice_screen },
    ) bool {
        const same_failure = if (self.credential_failure) |current|
            current.source == failure.source and current.reason == failure.reason
        else
            false;
        if (!same_failure) {
            self.credential_failure = failure;
            self.credential_notice_screens = .{};
        }
        if (!options.notify or self.credential_notice_screens.contains(options.screen)) return false;
        self.credential_notice_screens.add(options.screen);
        return true;
    }

    pub fn credentialFailure(self: *const TestAuth) ?auth_runtime.CredentialFailure {
        return self.credential_failure;
    }

    fn openPickerForProvider(
        self: *TestAuth,
        _: std.mem.Allocator,
        provider: model_provider.ProviderId,
    ) void {
        self.picker_opened = true;
        self.picker_provider = provider;
    }

    fn loadedTeamSelection(self: *TestAuth) ?*TestTeamSelection {
        self.team_selection.teams.items = &self.team_selection.rows;
        return &self.team_selection;
    }

    pub fn openTeamSignIn(
        self: *TestAuth,
        alloc: std.mem.Allocator,
        request: *auth_runtime.TeamSignInRequest,
        _: ?auth_runtime.GatewayTeamCheck,
    ) !bool {
        request.deinit(alloc);
        self.team_sign_in_open_count += 1;
        return true;
    }

    fn reselectByPrecedence(self: *TestAuth, _: std.mem.Allocator) !bool {
        self.reselect_count += 1;
        return self.reselect_changed;
    }

    fn closePicker(self: *TestAuth, _: std.mem.Allocator) void {
        self.picker_closed = true;
    }

    fn signInBrowserUrlAlloc(self: *TestAuth, alloc: std.mem.Allocator) !?[]u8 {
        const url = self.sign_in_url orelse return null;
        return try alloc.dupe(u8, url);
    }
};

const TestGatewayCredential = struct {
    api_key: []const u8,
    team_slug: ?[]const u8 = null,
    gateway_team: ?[]const u8 = null,
};

const TestRenderRequests = struct {
    footer_requested: bool = false,

    fn request(self: *TestRenderRequests, _: anytype) void {
        self.footer_requested = true;
    }
};

const LogoutCommandArgs = struct {
    provider: ?model_provider.ProviderId = null,
    disconnect: bool = false,
};

const LogoutCommandFlag = enum { disconnect };
const logout_command_flag_ids = cli_flags.idTable(LogoutCommandFlag, builtin_commands.google_logout_options);

fn parseLogoutCommandArgs(alloc: std.mem.Allocator, raw: []const u8) !LogoutCommandArgs {
    var tokens: std.ArrayList([:0]const u8) = .empty;
    defer {
        for (tokens.items) |tok| alloc.free(tok);
        tokens.deinit(alloc);
    }
    var it = std.mem.tokenizeAny(u8, raw, " \t\r\n");
    while (it.next()) |word| {
        if (tokens.items.len >= 4) return error.InvalidLogoutArgs;
        try tokens.append(alloc, try alloc.dupeSentinel(u8, word, 0));
    }
    var parsed: LogoutCommandArgs = .{};
    var provider_arg: ?[]const u8 = null;
    var parser: cli_flags.Parser = .init(builtin_commands.google_logout_options, tokens.items);
    while (parser.next() catch return error.InvalidLogoutArgs) |item| switch (item) {
        .positional => |arg| {
            if (provider_arg != null) return error.InvalidLogoutArgs;
            provider_arg = arg;
        },
        .option => |match| switch (logout_command_flag_ids[match.index].?) {
            .disconnect => parsed.disconnect = true,
        },
    };
    if (provider_arg) |name| {
        parsed.provider = provider_catalog.parse(name) orelse return error.InvalidLogoutArgs;
    }
    if (parsed.disconnect and parsed.provider != null and parsed.provider.? != .google) {
        return error.DisconnectNeedsGoogle;
    }
    return parsed;
}

const TestUrlOpener = struct {
    calls: usize = 0,
    succeeds: bool = true,
    error_on_open: bool = false,
    opened_url: [256]u8 = undefined,
    opened_url_len: usize = 0,

    fn opener(self: *TestUrlOpener) host.UrlOpener {
        return .{
            .context = self,
            .open_fn = open,
        };
    }

    fn open(
        raw_context: ?*anyopaque,
        _: std.mem.Allocator,
        url: []const u8,
    ) host.UrlOpenError!bool {
        const self: *TestUrlOpener = @ptrCast(@alignCast(raw_context.?));
        self.calls += 1;
        if (url.len > self.opened_url.len) return error.OutOfMemory;
        @memcpy(self.opened_url[0..url.len], url);
        self.opened_url_len = url.len;
        if (self.error_on_open) return error.OutOfMemory;
        return self.succeeds;
    }

    fn openedUrl(self: *const TestUrlOpener) []const u8 {
        return self.opened_url[0..self.opened_url_len];
    }
};

const FakeWarmingSession = struct {
    invalidations: usize = 0,
    cancels: usize = 0,

    pub fn invalidateCacheWarming(self: *FakeWarmingSession, _: []const u8, cancel_in_flight: bool) void {
        self.invalidations += 1;
        if (cancel_in_flight) self.cancels += 1;
    }
};

const TestApp = struct {
    alloc: std.mem.Allocator = std.testing.allocator,
    main_agent: struct {
        session: FakeWarmingSession = .{},
        submission: @import("input_submit_runtime.zig").State = .{},
        stream: struct { active: bool = false } = .{},
        worker: struct {
            queued_prompts: usize = 0,
            continue_requested: bool = false,
            end_requested: bool = false,
            try_hold_turn_start: bool = true,
            hold_releases: usize = 0,

            fn queuedPromptCount(self: @This()) usize {
                return self.queued_prompts;
            }

            pub fn recoveryAnswerUnread(self: @This()) bool {
                return self.continue_requested;
            }

            pub fn requestRecoveryEnd(self: *@This()) void {
                self.end_requested = true;
            }

            fn tryHoldTurnStart(self: @This()) bool {
                return self.try_hold_turn_start;
            }

            fn releaseTurnStartHold(self: *@This()) void {
                self.hold_releases += 1;
            }
        } = .{},
    } = .{},
    selected_provider: model_provider.ProviderId = .gateway,
    auth: TestAuth = .{},
    input_runtime: @import("../input/runtime.zig").Runtime = .{},
    model_cache: TestModelCache = .{},
    model_cache_warmup_count: usize = 0,
    notice_write_count: usize = 0,
    /// The topic of the latest notice, a static string.
    notice_topic: []const u8 = "",
    transcript: std.ArrayList(u8) = .empty,
    test_url_opener: TestUrlOpener = .{},
    preference_write_count: usize = 0,
    last_preference_source: ?credentials.Source = null,
    preference_write_succeeds: bool = true,
    team_catalog_accepted: bool = true,
    /// Replaces the failure a refused catalog answers with.
    team_catalog_failure: ?model_catalog.Failure = null,
    team_catalog_fetches: usize = 0,
    /// How many times a prompt and the waits for a sign-in were continued.
    prompt_resumes: usize = 0,
    retry_cancel_count: usize = 0,
    release_hold_on_retry_cancel: bool = false,
    shell: struct {
        render_requests: TestRenderRequests = .{},
        worker_status: @import("../output/worker_status.zig").State = .none,

        pub fn worker_status_state(self: *@This()) *@import("../output/worker_status.zig").State {
            return &self.worker_status;
        }
    } = .{},

    fn deinit(self: *TestApp) void {
        self.input_runtime.deinit(self.alloc);
        self.transcript.deinit(self.alloc);
    }

    pub fn startModelCacheWarmup(self: *TestApp) void {
        self.model_cache_warmup_count += 1;
    }

    pub fn requestPromptRetryAfterAuth(_: *TestApp, prompt_agent: anytype) void {
        prompt_agent.submission.retry_after_auth = true;
    }

    pub fn cancelPromptRetryAfterAuth(self: *TestApp, prompt_agent: anytype) void {
        self.retry_cancel_count += 1;
        prompt_agent.submission.retry_after_auth = false;
        if (self.release_hold_on_retry_cancel) {
            prompt_agent.submission.pending = null;
            prompt_agent.worker.try_hold_turn_start = true;
        }
    }

    pub fn resumePromptAfterAuth(self: *TestApp, _: anytype) !void {
        self.prompt_resumes += 1;
    }

    fn writeTranscriptClassified(self: *TestApp, text: []const u8, _: bool, _: anytype) !void {
        try self.transcript.appendSlice(self.alloc, text);
    }

    pub fn writeDomainNotice(self: *TestApp, notice: types.SemanticNotice, _: bool) !void {
        self.notice_write_count += 1;
        self.notice_topic = notice.topic;
        try self.transcript.appendSlice(self.alloc, notice.body);
        try self.transcript.append(self.alloc, '\n');
    }

    fn flushBeforeBlockingExternalWork(_: *TestApp) !void {}

    fn urlOpener(self: *TestApp) host.UrlOpener {
        return self.test_url_opener.opener();
    }

    pub fn persistCredentialSourcePreference(self: *TestApp, source: credentials.Source) void {
        self.preference_write_count += 1;
        if (self.preference_write_succeeds) self.last_preference_source = source;
    }

    pub fn providerCatalog(self: *TestApp, _: model_provider.ProviderId) ?model_catalog.Provider {
        return .{ .context = self, .fetch_fn = fetchTestCatalog };
    }

    fn fetchTestCatalog(raw: ?*anyopaque, _: std.mem.Allocator, _: model_catalog.FetchInput) std.mem.Allocator.Error!model_catalog.ProviderResult {
        const self: *TestApp = @ptrCast(@alignCast(raw.?));
        self.team_catalog_fetches += 1;
        if (!self.team_catalog_accepted) {
            return .{ .failure = self.team_catalog_failure orelse .{ .category = .authentication } };
        }
        var entries: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
        errdefer model_catalog.freeModelCatalog(self.alloc, &entries);
        try entries.append(self.alloc, .{
            .id = try self.alloc.dupe(u8, "test/model"),
            .model_type = try self.alloc.dupe(u8, "language"),
        });
        return .{ .catalog = entries };
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

test "setup hub projects the selected provider into the auth picker" {
    var app: TestApp = .{ .selected_provider = .codex };
    defer app.deinit();

    try Runtime(TestApp).openSetupHub(&app);

    try std.testing.expect(!app.auth.picker_opened);
    try Runtime(TestApp).collectSourceInventoryFacts(&app, (&app).agent());
    try std.testing.expect(app.auth.picker_opened);
    try std.testing.expectEqual(model_provider.ProviderId.codex, app.auth.picker_provider);
}

test "login prepares the inline picker before its asynchronous inventory refresh completes" {
    var app: TestApp = .{ .selected_provider = .grok };
    defer app.deinit();

    try Runtime(TestApp).runLoginCommand(&app, (&app).agent());

    try std.testing.expectEqual(@as(usize, 1), app.auth.source_inventory_refresh_count);
    try std.testing.expect(!app.auth.picker_opened);
    const action = app.auth.inventory_refresh_action orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(model_provider.ProviderId.grok, action.provider);
    try std.testing.expectEqual(auth_runtime.InventoryRefreshDestination.provider_picker_login, action.destination);
    try Runtime(TestApp).collectSourceInventoryFacts(&app, (&app).agent());
    try std.testing.expect(!app.auth.picker_opened);
    try std.testing.expect(app.shell.render_requests.footer_requested);
}

test "provider picker preserves type-ahead cursor undo and dismissal through inventory completion" {
    for ([_]bool{ false, true }) |login| {
        var app: TestApp = .{};
        defer app.deinit();
        if (login) {
            try Runtime(TestApp).runLoginCommand(&app, (&app).agent());
        } else {
            try Runtime(TestApp).runProviderCommand(&app, (&app).agent());
        }
        const prefix = if (login) picker_state.login_prefix else picker_state.provider_prefix;
        try std.testing.expectEqualStrings(prefix, app.input_runtime.edit_state.input.items);
        try app.input_runtime.insertionState().insertSlice(app.alloc, "codex");
        _ = app.input_runtime.edit_state.setCursor(prefix.len + 2);
        app.input_runtime.picker.dismissInlinePicker(&app.input_runtime.edit_state, .provider);

        try Runtime(TestApp).collectSourceInventoryFacts(&app, (&app).agent());

        try std.testing.expectEqualStrings(if (login) "/login codex" else "/provider codex", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(prefix.len + 2, app.input_runtime.edit_state.cursor);
        try std.testing.expect(app.input_runtime.picker.isInlinePickerDismissed(&app.input_runtime.edit_state));
        try std.testing.expect(try app.input_runtime.undoState().undo(app.alloc));
        try std.testing.expectEqualStrings(prefix, app.input_runtime.edit_state.input.items);
    }
}

test "provider inventory completion does not reclaim a changed composer" {
    for ([_]bool{ false, true }) |fails| {
        var app: TestApp = .{};
        defer app.deinit();
        app.auth.inventory_refresh_fails = fails;
        try Runtime(TestApp).runProviderCommand(&app, (&app).agent());
        try app.input_runtime.textReplacementState().replace(app.alloc, "/model other");
        _ = app.input_runtime.edit_state.setCursor(8);

        try Runtime(TestApp).collectSourceInventoryFacts(&app, (&app).agent());

        try std.testing.expectEqualStrings("/model other", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 8), app.input_runtime.edit_state.cursor);
        try std.testing.expect(!app.input_runtime.picker.isInlinePickerHidden(&app.input_runtime.edit_state));
    }
}

test "provider picker preparation failure starts no inventory task" {
    var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = 0 });
    var app: TestApp = .{ .alloc = failing.allocator() };
    defer app.deinit();

    try std.testing.expectError(error.OutOfMemory, Runtime(TestApp).runProviderCommand(&app, (&app).agent()));
    try std.testing.expectEqual(@as(usize, 0), app.auth.source_inventory_refresh_count);
    try std.testing.expect(app.auth.inventory_refresh_action == null);
}

test "provider picker repeated opening preserves input while inventory is pending" {
    var app: TestApp = .{};
    defer app.deinit();
    try Runtime(TestApp).runProviderCommand(&app, (&app).agent());
    try app.input_runtime.insertionState().insertSlice(app.alloc, "codex");

    try Runtime(TestApp).runLoginCommand(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 1), app.auth.source_inventory_refresh_count);
    try std.testing.expectEqualStrings("/provider codex", app.input_runtime.edit_state.input.items);
    try Runtime(TestApp).collectSourceInventoryFacts(&app, (&app).agent());
    try std.testing.expectEqualStrings("/provider codex", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), app.notice_write_count);
}

test "provider picker stays dismissed when work starts during inventory refresh" {
    for ([_]bool{ false, true }) |active| {
        var app: TestApp = .{};
        defer app.deinit();
        try Runtime(TestApp).runProviderCommand(&app, (&app).agent());
        try app.input_runtime.insertionState().insertSlice(app.alloc, "codex");
        app.agent().stream.active = active;
        app.agent().worker.queued_prompts = if (active) 0 else 1;

        try Runtime(TestApp).collectSourceInventoryFacts(&app, (&app).agent());

        try std.testing.expectEqualStrings("/provider codex", app.input_runtime.edit_state.input.items);
        try std.testing.expect(app.input_runtime.picker.isInlinePickerDismissed(&app.input_runtime.edit_state));
        try std.testing.expectEqual(@as(usize, 1), app.notice_write_count);
    }
}

test "provider picker rejects active and queued work before refreshing inventory" {
    const cases = [_]struct { active: bool, queued: usize }{
        .{ .active = true, .queued = 0 },
        .{ .active = false, .queued = 1 },
    };
    for (cases) |case| {
        for ([_]bool{ false, true }) |login| {
            var app: TestApp = .{};
            defer app.deinit();
            app.agent().stream.active = case.active;
            app.agent().worker.queued_prompts = case.queued;
            try app.input_runtime.textReplacementState().replace(app.alloc, "existing draft");

            if (login) {
                try Runtime(TestApp).runLoginCommand(&app, (&app).agent());
            } else {
                try Runtime(TestApp).runProviderCommand(&app, (&app).agent());
            }
            try Runtime(TestApp).collectSourceInventoryFacts(&app, (&app).agent());

            try std.testing.expectEqual(@as(usize, 0), app.auth.source_inventory_refresh_count);
            try std.testing.expect(app.auth.inventory_refresh_action == null);
            try std.testing.expectEqualStrings("existing draft", app.input_runtime.edit_state.input.items);
            try std.testing.expectEqual(@as(usize, 1), app.notice_write_count);
            try std.testing.expectEqualStrings(provider_busy_message ++ "\n", app.transcript.items);
        }
    }
}

test "provider picker rechecks work before publishing a completed refresh" {
    const cases = [_]struct { active: bool, queued: usize }{
        .{ .active = true, .queued = 0 },
        .{ .active = false, .queued = 1 },
    };
    for (cases) |case| {
        for ([_]bool{ false, true }) |login| {
            var app: TestApp = .{};
            defer app.deinit();
            if (login) {
                try Runtime(TestApp).runLoginCommand(&app, (&app).agent());
            } else {
                try Runtime(TestApp).runProviderCommand(&app, (&app).agent());
            }
            try std.testing.expectEqual(@as(usize, 1), app.auth.source_inventory_refresh_count);
            app.agent().stream.active = case.active;
            app.agent().worker.queued_prompts = case.queued;
            try app.input_runtime.textReplacementState().replace(app.alloc, "new draft");

            try Runtime(TestApp).collectSourceInventoryFacts(&app, (&app).agent());

            try std.testing.expect(app.auth.inventory_refresh_action == null);
            try std.testing.expectEqualStrings("new draft", app.input_runtime.edit_state.input.items);
            try std.testing.expectEqual(@as(usize, 1), app.notice_write_count);
            try std.testing.expectEqualStrings(provider_busy_message ++ "\n", app.transcript.items);

            app.agent().stream.active = false;
            app.agent().worker.queued_prompts = 0;
            if (login) {
                try Runtime(TestApp).runLoginCommand(&app, (&app).agent());
            } else {
                try Runtime(TestApp).runProviderCommand(&app, (&app).agent());
            }
            try Runtime(TestApp).collectSourceInventoryFacts(&app, (&app).agent());
            try std.testing.expectEqualStrings(
                if (login) picker_state.login_prefix else picker_state.provider_prefix,
                app.input_runtime.edit_state.input.items,
            );
            try std.testing.expectEqual(@as(usize, 1), app.notice_write_count);
        }
    }
}

test "login inventory failure leaves the picker closed and reports one error" {
    var app: TestApp = .{ .selected_provider = .gateway };
    defer app.deinit();
    app.auth.inventory_refresh_fails = true;

    try Runtime(TestApp).runLoginCommand(&app, (&app).agent());
    try app.input_runtime.insertionState().insertSlice(app.alloc, "codex");
    try Runtime(TestApp).collectSourceInventoryFacts(&app, (&app).agent());
    try Runtime(TestApp).collectSourceInventoryFacts(&app, (&app).agent());

    try std.testing.expect(!app.auth.picker_opened);
    try std.testing.expectEqualStrings("/login codex", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.picker.isInlinePickerDismissed(&app.input_runtime.edit_state));
    try std.testing.expectEqual(@as(usize, 1), app.notice_write_count);
    try std.testing.expect(std.mem.find(
        u8,
        app.transcript.items,
        "picker was not opened with stale data",
    ) != null);
}

test "OAuth app gating accepts native auth or JS-host auth and rejects neither" {
    const NativeApp = struct {
        pub const host_profile = runtime_profile.native;
    };
    const JsHostApp = struct {
        pub const host_profile = runtime_profile.wasm;
    };
    const NeitherApp = struct {
        pub const host_profile = blk: {
            var profile = runtime_profile.wasm;
            profile.js_host_auth = false;
            break :blk profile;
        };
    };

    try std.testing.expect(oauthAuthEnabled(NativeApp));
    try std.testing.expect(oauthAuthEnabled(JsHostApp));
    try std.testing.expect(!oauthAuthEnabled(NeitherApp));
}

test "interactive sign-in opens the owned browser URL through the host" {
    var app: TestApp = .{};
    app.auth.sign_in_url = "https://vercel.test/verify?code=TEST-CODE";

    try Runtime(TestApp).openSignInBrowser(&app);

    try std.testing.expectEqual(@as(usize, 1), app.test_url_opener.calls);
    try std.testing.expectEqualStrings(
        "https://vercel.test/verify?code=TEST-CODE",
        app.test_url_opener.openedUrl(),
    );
}

test "interactive sign-in routes Tab to the auth-owned manual code toggle" {
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.sign_in_entry_active = true;
    app.auth.sign_in_url = "https://issuer.test/authorize";

    try std.testing.expect(try Runtime(TestApp).routeAuthPickerByte(&app, (&app).agent(), '\t'));

    try std.testing.expectEqual(@as(usize, 1), app.auth.sign_in_code_toggle_count);
    try std.testing.expect(app.auth.sign_in_code_entry_active);
    try std.testing.expectEqual(@as(usize, 0), app.test_url_opener.calls);
    try std.testing.expect(app.shell.render_requests.footer_requested);
}

test "interactive hidden manual code paste reveals entry for the paste owner" {
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.sign_in_entry_active = true;

    try std.testing.expect(!Runtime(TestApp).routeAuthPickerEscapeAction(&app, .paste_start));
    try std.testing.expectEqual(@as(usize, 0), app.auth.sign_in_code_toggle_count);
    Runtime(TestApp).openCodeEntryForPaste(&app);

    try std.testing.expectEqual(@as(usize, 1), app.auth.sign_in_code_toggle_count);
    try std.testing.expect(app.auth.sign_in_code_entry_active);
    try std.testing.expect(app.shell.render_requests.footer_requested);
}

test "interactive sign-in without manual fallback takes no paste start as its key" {
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.sign_in_entry_active = true;
    app.auth.sign_in_code_toggle_succeeds = false;

    // The paste is captured whole for the sign-in, which drops its text.
    try std.testing.expect(!Runtime(TestApp).routeAuthPickerEscapeAction(&app, .paste_start));
    Runtime(TestApp).openCodeEntryForPaste(&app);

    try std.testing.expectEqual(@as(usize, 1), app.auth.sign_in_code_toggle_count);
    try std.testing.expect(!app.auth.sign_in_code_entry_active);
    try std.testing.expect(!app.shell.render_requests.footer_requested);
}

test "interactive manual code entry never reopens the browser on empty submit" {
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.sign_in_entry_active = true;
    app.auth.sign_in_code_entry_active = true;
    app.auth.sign_in_code_submit_succeeds = false;
    app.auth.sign_in_url = "https://issuer.test/authorize";

    try std.testing.expect(try Runtime(TestApp).routeAuthPickerByte(&app, (&app).agent(), '\r'));

    try std.testing.expectEqual(@as(usize, 1), app.auth.sign_in_code_submit_count);
    try std.testing.expectEqual(@as(usize, 0), app.test_url_opener.calls);
}

test "sign-in and API key entries submit on Enter only, not on Ctrl+J" {
    const route = Runtime(TestApp).routeAuthPickerByte;

    // The browser prompt opens the browser on Enter.
    var browser: TestApp = .{};
    defer browser.deinit();
    browser.auth.sign_in_entry_active = true;
    browser.auth.sign_in_url = "https://issuer.test/authorize";
    try std.testing.expect(try route(&browser, (&browser).agent(), '\n'));
    try std.testing.expectEqual(@as(usize, 0), browser.test_url_opener.calls);
    try std.testing.expect(try route(&browser, (&browser).agent(), '\r'));
    try std.testing.expectEqual(@as(usize, 1), browser.test_url_opener.calls);

    // The sign-in code entry submits its code on Enter.
    var code: TestApp = .{};
    defer code.deinit();
    code.auth.sign_in_entry_active = true;
    code.auth.sign_in_code_entry_active = true;
    try std.testing.expect(try route(&code, (&code).agent(), '\n'));
    try std.testing.expectEqual(@as(usize, 0), code.auth.sign_in_code_submit_count);
    try std.testing.expect(try route(&code, (&code).agent(), '\r'));
    try std.testing.expectEqual(@as(usize, 1), code.auth.sign_in_code_submit_count);

    // The API key entry saves its key on Enter.
    var key: TestApp = .{};
    defer key.deinit();
    key.auth.api_key_entry_active = true;
    try std.testing.expect(try route(&key, (&key).agent(), '\n'));
    try std.testing.expectEqual(@as(usize, 0), key.auth.api_key_save_count);
    try std.testing.expect(try route(&key, (&key).agent(), '\r'));
    try std.testing.expectEqual(@as(usize, 1), key.auth.api_key_save_count);
}

test "an API key saves only while no prompt that passed its credential check waits and no preparation runs" {
    const route = Runtime(TestApp).routeAuthPickerByte;
    const Waiting = enum { none, admitted, queued, awaiting_auth, preparation, awaiting_auth_preparation };
    for (std.enums.values(Waiting)) |waiting| {
        var app: TestApp = .{};
        defer app.deinit();
        app.auth.api_key_entry_active = true;
        if (waiting != .none and waiting != .preparation) {
            app.agent().submission.pending = .{ .draft = .{ .turn_id = 1, .prompt = &.{}, .images = &.{}, .skill_display_spans = &.{} } };
        }
        defer app.agent().submission.pending = null;
        switch (waiting) {
            .none => {},
            .admitted => {
                app.agent().submission.pending.?.phase = .adopted;
                app.agent().submission.pending.?.credential_admitted = true;
            },
            .queued => app.agent().submission.pending.?.phase = .queued,
            .awaiting_auth => app.agent().submission.pending.?.phase = .awaiting_auth,
            .preparation => app.auth.provider_preparation = .provider,
            .awaiting_auth_preparation => {
                app.agent().submission.pending.?.phase = .awaiting_auth;
                app.auth.provider_preparation = .provider;
            },
        }
        const notices_before = app.notice_write_count;
        try std.testing.expect(try route(&app, (&app).agent(), '\r'));
        const saves: usize = switch (waiting) {
            .none, .awaiting_auth, .awaiting_auth_preparation => 1,
            .admitted, .queued, .preparation => 0,
        };
        try std.testing.expectEqual(saves, app.auth.api_key_save_count);
        try std.testing.expectEqual(1 - saves, app.notice_write_count - notices_before);
    }
}

test "an API key save and a source choice wait for active and queued work, but not for a wait on the person, a prompt that waits for the key, or a worker's key prompt" {
    const R = Runtime(TestApp);
    const Work = enum { none, queued, active_turn, answer_wait, answer_wait_queued, sign_in_wait, awaiting_auth_queued, worker_key_prompt };
    for (std.enums.values(Work)) |work| {
        errdefer std.debug.print("work={t}\n", .{work});
        var app: TestApp = .{};
        defer app.deinit();
        app.auth.select_result = true;
        app.auth.api_key_entry_active = true;
        defer _ = app.shell.worker_status_state().clear();
        switch (work) {
            .none => {},
            .queued => app.agent().worker.queued_prompts = 1,
            .active_turn => app.agent().stream.active = true,
            .answer_wait, .answer_wait_queued => {
                app.agent().stream.active = true;
                app.shell.worker_status_state().set_route_recovery(.{ .kind = .need_user });
                if (work == .answer_wait_queued) app.agent().worker.queued_prompts = 1;
            },
            .sign_in_wait => {
                app.agent().stream.active = true;
                app.shell.worker_status_state().set_route_recovery(.{ .kind = .need_user, .need = .sign_in });
            },
            .awaiting_auth_queued => {
                app.agent().submission.pending = .{ .draft = .{ .turn_id = 1, .prompt = &.{}, .images = &.{}, .skill_display_spans = &.{} } };
                app.agent().submission.pending.?.phase = .awaiting_auth;
                app.agent().worker.queued_prompts = 1;
            },
            // The running turn's worker asked for a Gemini key and waits for it.
            .worker_key_prompt => {
                app.agent().stream.active = true;
                app.input_runtime.setDraftAsideForModelPicker(.google_api_key);
            },
        }
        defer app.agent().submission.pending = null;
        const refused = switch (work) {
            .queued, .active_turn, .answer_wait_queued => true,
            .none, .answer_wait, .sign_in_wait, .awaiting_auth_queued, .worker_key_prompt => false,
        };

        try std.testing.expect(try R.routeAuthPickerByte(&app, (&app).agent(), '\r'));
        try std.testing.expectEqual(@as(usize, if (refused) 0 else 1), app.auth.api_key_save_count);
        if (work == .worker_key_prompt) continue;
        const choice = try R.applySourceChoice(&app, (&app).agent(), .stored_key);
        try std.testing.expectEqual(if (refused) R.SourceChoice.busy else R.SourceChoice.switched, choice);
    }
}

test "interactive sign-in preserves manual fallback when the host launcher fails" {
    var app: TestApp = .{};
    app.auth.sign_in_url = "https://vercel.test/verify";
    app.test_url_opener.succeeds = false;

    try Runtime(TestApp).openSignInBrowser(&app);

    try std.testing.expectEqual(@as(usize, 1), app.test_url_opener.calls);
    try std.testing.expectEqualStrings(
        "https://vercel.test/verify",
        app.test_url_opener.openedUrl(),
    );
    try std.testing.expectEqualStrings("https://vercel.test/verify", app.auth.sign_in_url.?);
}

test "interactive sign-in frees its browser URL when the host opener errors" {
    var app: TestApp = .{};
    app.auth.sign_in_url = "https://vercel.test/verify";
    app.test_url_opener.error_on_open = true;

    try std.testing.expectError(
        error.OutOfMemory,
        Runtime(TestApp).openSignInBrowser(&app),
    );
    try std.testing.expectEqual(@as(usize, 1), app.test_url_opener.calls);
}

test "auth source changes invalidate the catalog and failed selection preserves it" {
    var app: TestApp = .{};
    const runtime = Runtime(TestApp);

    app.auth.select_result = true;
    try std.testing.expect(try runtime.selectCredentialSource(&app, .fx_login));
    try std.testing.expectEqual(credentials.Source.fx_login, app.auth.selected_source.?);
    try std.testing.expectEqual(@as(usize, 1), app.model_cache.reset_count);
    try std.testing.expectEqual(@as(usize, 1), app.model_cache_warmup_count);

    try std.testing.expect(try runtime.selectCredentialSource(&app, .stored_key));
    try std.testing.expectEqual(credentials.Source.stored_key, app.auth.selected_source.?);
    try std.testing.expectEqual(@as(usize, 2), app.model_cache.reset_count);
    try std.testing.expectEqual(@as(usize, 2), app.model_cache_warmup_count);

    app.auth.select_result = null;
    try std.testing.expect(!try runtime.selectCredentialSource(&app, .ai_gateway_api_key));
    try std.testing.expectEqual(credentials.Source.stored_key, app.auth.active_source.?);
    try std.testing.expectEqual(@as(usize, 2), app.model_cache.reset_count);
    try std.testing.expectEqual(@as(usize, 2), app.model_cache_warmup_count);
}

test "VT-4 unavailable picker source preserves active source and reports unavailability" {
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.select_result = null;

    try std.testing.expectEqual(Runtime(TestApp).SourceChoice.unavailable, try Runtime(TestApp).applySourceChoice(&app, (&app).agent(), .stored_key));

    try std.testing.expectEqual(credentials.Source.ai_gateway_api_key, app.auth.active_source.?);
    try std.testing.expectEqual(@as(usize, 1), app.notice_write_count);
    try std.testing.expectEqualStrings(
        "That credential is no longer available. The current source is unchanged.\n",
        app.transcript.items,
    );
}

test "a Gateway sign-in chosen while the gateway endpoint is set is kept for when the setting is removed" {
    defer gateway_endpoint.resetForTest();
    gateway_endpoint.setForTest("http://127.0.0.1:8787", "a.key");
    var app: TestApp = .{};
    defer app.deinit();
    // Every Gateway source loads as the endpoint's key, so the choice cannot become active.
    app.auth.select_result = null;

    try std.testing.expectEqual(Runtime(TestApp).SourceChoice.unavailable, try Runtime(TestApp).applySourceChoice(&app, (&app).agent(), .stored_key));

    try std.testing.expectEqual(credentials.Source.ai_gateway_api_key, app.auth.active_source.?);
    try std.testing.expectEqual(@as(usize, 1), app.preference_write_count);
    try std.testing.expectEqual(credentials.Source.stored_key, app.last_preference_source.?);
    try std.testing.expectEqualStrings(gateway_endpoint.inUseNote().?, std.mem.trimEnd(u8, app.transcript.items, "\n"));
}

test "a source choice and /auth Automatic wait while a prompt that passed its credential check waits to start" {
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.select_result = true;
    app.agent().submission.pending = .{ .draft = .{ .turn_id = 1, .prompt = &.{}, .images = &.{}, .skill_display_spans = &.{} } };
    app.agent().submission.pending.?.phase = .adopted;
    app.agent().submission.pending.?.credential_admitted = true;
    defer app.agent().submission.pending = null;

    try std.testing.expectEqual(Runtime(TestApp).SourceChoice.busy, try Runtime(TestApp).applySourceChoice(&app, (&app).agent(), .stored_key));
    try std.testing.expectEqual(credentials.Source.ai_gateway_api_key, app.auth.active_source.?);
    try std.testing.expectEqual(@as(usize, 0), app.preference_write_count);
    try std.testing.expectEqualStrings(credential_busy_message ++ "\n", app.transcript.items);

    try Runtime(TestApp).applyAutomaticCredential(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 0), app.auth.reselect_count);
    try std.testing.expectEqual(credentials.Source.ai_gateway_api_key, app.auth.active_source.?);
    try std.testing.expectEqualStrings(credential_busy_message ++ "\n" ++ credential_busy_message ++ "\n", app.transcript.items);
}

test "completed credential switch emits exactly one transcript line" {
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.select_result = true;

    try std.testing.expectEqual(Runtime(TestApp).SourceChoice.switched, try Runtime(TestApp).applySourceChoice(&app, (&app).agent(), .stored_key));

    try std.testing.expectEqual(credentials.Source.stored_key, app.auth.active_source.?);
    try std.testing.expectEqual(@as(usize, 1), app.preference_write_count);
    try std.testing.expectEqual(credentials.Source.stored_key, app.last_preference_source.?);
    try std.testing.expectEqual(@as(usize, 1), app.notice_write_count);
    const expected = try app.alloc.print(
        "Switched credential to {s}.\n",
        .{credentials.sourceLabel(.stored_key)},
    );
    defer app.alloc.free(expected);
    try std.testing.expectEqualStrings(expected, app.transcript.items);
}

test "team change from an environment source activates and remembers fx login" {
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.select_result = true;

    try std.testing.expect(try Runtime(TestApp).applyTeamChoice(&app, (&app).agent(), 0));

    try std.testing.expectEqual(@as(usize, 1), app.auth.team_selection.select_count);
    try std.testing.expectEqual(credentials.Source.fx_login, app.auth.active_source.?);
    try std.testing.expectEqual(credentials.Source.fx_login, app.auth.selected_source.?);
    try std.testing.expectEqual(@as(usize, 1), app.preference_write_count);
    try std.testing.expectEqual(credentials.Source.fx_login, app.last_preference_source.?);
    try std.testing.expect(app.auth.picker_closed);
    try std.testing.expectEqual(@as(usize, 1), app.model_cache.reset_count);
    try std.testing.expectEqual(@as(usize, 1), app.model_cache_warmup_count);
    try std.testing.expectEqual(@as(usize, 1), app.notice_write_count);
    try std.testing.expectEqualStrings(
        "Changed Vercel team to Vercel Labs (vercel-labs).\n",
        app.transcript.items,
    );
}

test "a team choice that a preparation finished continues the waiting prompt once" {
    const alloc = std.testing.allocator;
    var app: TestApp = .{};
    defer app.deinit();
    // The agent already runs on the Gateway, so the team's preparation does
    // not switch the provider.
    app.auth.active_source = .fx_login;
    var token = "candidate-token".*;
    var team_id = "team_labs".*;
    var task: auth_runtime.ProviderPreparation = .{
        .alloc = alloc,
        .input = .{
            .intent = .{ .team = .{ .index = 0, .activate_gateway = false } },
            .catalog_provider = app.providerCatalog(.gateway).?,
            .models_path = "/models",
        },
        .transport = @import("../auth/oauth_transport.zig").unavailable_provider,
        .secret_store = host.unavailable_secret_store,
        .host_managed = false,
        .credential = .{ .token = &token, .source = .fx_login, .team_id = &team_id },
    };

    // What `applyPreparation` does for a team preparation.
    const R = Runtime(TestApp);
    try std.testing.expect(try R.finishTeamPreparation(&app, (&app).agent(), &task));
    try R.resumeAfterPreparation(&app, (&app).agent(), &task);

    try std.testing.expectEqual(@as(usize, 1), app.auth.team_selection.select_count);
    try std.testing.expectEqual(@as(usize, 1), app.prompt_resumes);
    // A team choice with no preparation continues the prompt itself, once.
    app.prompt_resumes = 0;
    try std.testing.expect(try Runtime(TestApp).applyTeamChoice(&app, (&app).agent(), 0));
    try std.testing.expectEqual(@as(usize, 1), app.prompt_resumes);
}

test "team change on an active fx login reloads and remembers the selected credential" {
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.active_source = .fx_login;

    try std.testing.expect(try Runtime(TestApp).applyTeamChoice(&app, (&app).agent(), 0));

    try std.testing.expectEqual(credentials.Source.fx_login, app.auth.selected_source.?);
    try std.testing.expectEqual(@as(usize, 1), app.preference_write_count);
    try std.testing.expectEqual(credentials.Source.fx_login, app.last_preference_source.?);
}

test "trace keeps the DNS error for a failed sign-in" {
    sign_in_trace.reset();
    defer sign_in_trace.reset();
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.sign_in_transition = .{ .failed = error.NameServerFailure };

    try Runtime(TestApp).collectSignInFacts(&app, (&app).agent());

    var events: [1]sign_in_trace.Event = undefined;
    try std.testing.expectEqual(@as(usize, 1), sign_in_trace.snapshotFailures(&events));
    try std.testing.expectEqualStrings("sign_in", events[0].name());
    try std.testing.expectEqualStrings("outcome=failed source=fx_login err=NameServerFailure", events[0].detail());
}

test "teamless direct login does not activate or persist an unvalidated authority" {
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.select_result = true;
    app.auth.sign_in_transition = .{ .succeeded = .{ .vercel = .{} } };

    try Runtime(TestApp).collectSignInFacts(&app, (&app).agent());

    try std.testing.expectEqual(credentials.Source.ai_gateway_api_key, app.auth.active_source.?);
    try std.testing.expectEqual(@as(usize, 0), app.preference_write_count);
    try std.testing.expectEqual(@as(?credentials.Source, null), app.last_preference_source);
    try std.testing.expectEqual(@as(usize, 1), app.notice_write_count);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "no Vercel teams") != null);
}

test "failed preference persistence keeps a validated team credential active" {
    var app: TestApp = .{};
    defer app.deinit();
    app.preference_write_succeeds = false;

    _ = try Runtime(TestApp).applyTeamChoice(&app, (&app).agent(), 0);

    try std.testing.expectEqual(credentials.Source.fx_login, app.auth.active_source.?);
    try std.testing.expectEqual(@as(usize, 1), app.preference_write_count);
    try std.testing.expectEqual(@as(?credentials.Source, null), app.last_preference_source);
}

test "successful API key save persists even when the live credential is unchanged" {
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.active_source = .stored_key;

    try Runtime(TestApp).applyApiKeySaveResult(&app, (&app).agent(), .{ .saved = .{ .changed = false } });

    try std.testing.expectEqual(credentials.Source.stored_key, app.auth.active_source.?);
    try std.testing.expectEqual(@as(usize, 1), app.preference_write_count);
    try std.testing.expectEqual(credentials.Source.stored_key, app.last_preference_source.?);
}

test "successful API key save remembers the newly active stored key" {
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.active_source = .stored_key;

    try Runtime(TestApp).applyApiKeySaveResult(&app, (&app).agent(), .{ .saved = .{ .changed = true } });

    try std.testing.expectEqual(credentials.Source.stored_key, app.auth.active_source.?);
    try std.testing.expectEqual(@as(usize, 1), app.preference_write_count);
    try std.testing.expectEqual(credentials.Source.stored_key, app.last_preference_source.?);
    try std.testing.expectEqual(@as(usize, 1), app.model_cache.reset_count);
    try std.testing.expectEqual(@as(usize, 1), app.model_cache_warmup_count);
}

test "cancelled login and rejected API key do not persist a source" {
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.sign_in_transition = .cancelled;

    try Runtime(TestApp).collectSignInFacts(&app, (&app).agent());
    try Runtime(TestApp).applyApiKeySaveResult(&app, (&app).agent(), .gateway_refused);

    try std.testing.expectEqual(@as(usize, 0), app.preference_write_count);
    try std.testing.expectEqual(credentials.Source.ai_gateway_api_key, app.auth.active_source.?);
}

test "a Vercel sign-in that could not look up its server says DNS lookup failed" {
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.sign_in_transition = .{ .failed = error.NameServerFailure };

    try Runtime(TestApp).collectSignInFacts(&app, (&app).agent());

    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Vercel sign-in failed: DNS lookup failed. The current credential is unchanged.") != null);
}

test "an API key check that could not look up AI Gateway says DNS lookup failed and stores nothing" {
    var app: TestApp = .{};
    defer app.deinit();

    try Runtime(TestApp).applyApiKeySaveResult(&app, (&app).agent(), .{ .gateway_unavailable = error.NameServerFailure });
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Could not verify that API key with AI Gateway: DNS lookup failed. Nothing was stored.") != null);

    try Runtime(TestApp).applyApiKeySaveResult(&app, (&app).agent(), .{ .gateway_unavailable = null });
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Could not verify that API key with AI Gateway. Nothing was stored.") != null);
    try std.testing.expectEqual(@as(usize, 0), app.preference_write_count);
}

test "a denied Vercel sign-in and one fx has no words for keep their notices" {
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.sign_in_transition = .{ .failed = error.AccessDenied };
    try Runtime(TestApp).collectSignInFacts(&app, (&app).agent());
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Vercel sign-in was denied. The current credential is unchanged.") != null);

    app.auth.sign_in_transition = .{ .failed = error.OAuthRequestFailed };
    try Runtime(TestApp).collectSignInFacts(&app, (&app).agent());
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Vercel sign-in failed. The current credential is unchanged.") != null);
}

test "gemini API key save writes notice, remembers gemini_api_key preference, and reports store failure" {
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.active_source = .gemini_api_key;

    try Runtime(TestApp).applyApiKeySaveResult(&app, (&app).agent(), .{ .gemini_saved = .{ .changed = true } });
    try std.testing.expectEqual(@as(usize, 1), app.preference_write_count);
    try std.testing.expectEqual(@as(?credentials.Source, .gemini_api_key), app.last_preference_source);
    try std.testing.expectEqual(@as(usize, 1), app.model_cache.reset_count);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Gemini API key saved.") != null);

    try Runtime(TestApp).applyApiKeySaveResult(&app, (&app).agent(), .gemini_store_failed);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Could not save the Gemini API key") != null);

    try Runtime(TestApp).applyApiKeySaveResult(&app, (&app).agent(), .store_unsupported_for_keychain);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, credentials.keychain_gateway_key_unsupported_message) != null);

    try Runtime(TestApp).applyApiKeySaveResult(&app, (&app).agent(), .gemini_store_unsupported_for_keychain);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, credentials.keychain_gemini_key_unsupported_message) != null);
}

test "logout google removes the stored Gemini key and prints a one-line notice" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var env = try StartupCredentialTestEnv.install(alloc, &.{
        .{ "HOME", home },
        .{ "FX_DISABLE_KEYCHAIN", "1" },
    });
    defer env.deinit(alloc);

    try gemini_api_key.save(alloc, "AIza-logout-test-key");
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.active_source = .gemini_api_key;

    try Runtime(TestApp).logoutGoogle(&app, (&app).agent());
    try std.testing.expect((try gemini_api_key.load(alloc)) == null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Signed out of Google.") != null);

    try Runtime(TestApp).logoutGoogle(&app, (&app).agent());
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "No Google API key found.") != null);
}

test "team source load failure preserves the environment source and preference" {
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.select_result = null;

    try std.testing.expect(!try Runtime(TestApp).applyTeamChoice(&app, (&app).agent(), 0));

    try std.testing.expectEqual(credentials.Source.ai_gateway_api_key, app.auth.active_source.?);
    try std.testing.expectEqual(@as(usize, 0), app.preference_write_count);
    try std.testing.expect(app.auth.picker_closed);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "could not be loaded") != null);
}

test "team catalog rejection preserves the previous authority before commit" {
    var app: TestApp = .{ .team_catalog_accepted = false };
    defer app.deinit();

    _ = try Runtime(TestApp).applyTeamChoice(&app, (&app).agent(), 0);

    try std.testing.expectEqual(@as(usize, 0), app.auth.team_selection.select_count);
    try std.testing.expectEqual(credentials.Source.ai_gateway_api_key, app.auth.active_source.?);
    try std.testing.expectEqual(@as(usize, 0), app.preference_write_count);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Vercel Labs (vercel-labs) cannot use AI Gateway: AI Gateway did not accept this login for the team (HTTP 401).") != null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Changed Vercel team") == null);
    // The row now says why, so the list never offers it again as is.
    try std.testing.expectEqualDeep(
        team_readiness.State{ .refused = .{ .reason = .login_not_accepted_here, .http_status = 401 } },
        app.auth.team_selection.rows[0].state,
    );
}

test "a team pick whose login or row is gone says what to do and keeps the team" {
    const Case = struct { err: error{ NoSession, InvalidTeamSelection }, want: []const u8 };
    for ([_]Case{
        .{ .err = error.NoSession, .want = "The fx login for this team list is no longer available. Run /login to sign in again. The current team is unchanged.\n" },
        .{ .err = error.InvalidTeamSelection, .want = "That Vercel team is no longer in the team list. Open the team list again and choose a team. The current team is unchanged.\n" },
    }) |case| {
        var app: TestApp = .{};
        defer app.deinit();
        app.auth.team_selection.validation_error = case.err;

        try std.testing.expect(!try Runtime(TestApp).applyTeamChoice(&app, (&app).agent(), 0));

        try std.testing.expect(app.auth.picker_closed);
        try std.testing.expectEqual(@as(usize, 0), app.team_catalog_fetches);
        try std.testing.expectEqual(@as(usize, 0), app.auth.team_selection.select_count);
        try std.testing.expectEqual(credentials.Source.ai_gateway_api_key, app.auth.active_source.?);
        try std.testing.expectEqualStrings(case.want, app.transcript.items);
    }
}

test "a cancelled sign-in's revocation says nothing, and a logout's failure still warns" {
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.revocation_outcomes = .{
        .{ .source = .google_subscription, .failed = false, .retry_kept = false, .quiet = true },
        .{ .source = .chatgpt_subscription, .failed = true, .retry_kept = true, .quiet = true },
        null,
        null,
    };
    try Runtime(TestApp).collectRemoteRevocationFacts(&app);
    try std.testing.expectEqualStrings("", app.transcript.items);

    app.auth.revocation_outcomes[0] = .{ .source = .chatgpt_subscription, .failed = true, .retry_kept = false };
    try Runtime(TestApp).collectRemoteRevocationFacts(&app);
    try std.testing.expectEqualStrings("The local Codex session was removed, but remote revocation could not be confirmed.\n", app.transcript.items);
}

test "kept sign-outs the start retry dropped are told once" {
    var app: TestApp = .{};
    defer app.deinit();
    try Runtime(TestApp).collectRemoteRevocationFacts(&app);
    try std.testing.expectEqualStrings("", app.transcript.items);

    app.auth.kept_sign_outs_dropped = 2;
    const told = "2 earlier sign-outs were dropped before fx could revoke them; they may stay active until they expire.\n";
    try Runtime(TestApp).collectRemoteRevocationFacts(&app);
    try std.testing.expectEqualStrings(told, app.transcript.items);
    try Runtime(TestApp).collectRemoteRevocationFacts(&app);
    try std.testing.expectEqualStrings(told, app.transcript.items);
}

test "a pick of a team fx knows it cannot use says why and sends no request" {
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.team_selection.rows[0].state = .{ .refused = .{ .reason = .no_access, .http_status = 403 } };

    const outcome = try Runtime(TestApp).chooseTeam(&app, (&app).agent(), 0);

    try std.testing.expectEqual(Runtime(TestApp).TeamPickOutcome.refusal_shown, outcome);
    try std.testing.expectEqual(@as(usize, 0), app.team_catalog_fetches);
    try std.testing.expectEqual(@as(usize, 0), app.auth.team_selection.select_count);
    try std.testing.expect(!app.auth.picker_closed);
    try std.testing.expectEqualStrings(
        "Vercel Labs (vercel-labs) cannot use AI Gateway: this login has no access to the team (HTTP 403). Choose another team, or ask a team owner for access.\n",
        app.transcript.items,
    );
}

test "a refused team pick names the team of the credential fx uses now, and no other" {
    const alloc = std.testing.allocator;
    const checked = "Vercel Labs (vercel-labs) cannot use AI Gateway: AI Gateway did not accept this login for the team (HTTP 401). Choose another team, or ask a team owner for access.";
    const known = "Vercel Labs (vercel-labs) cannot use AI Gateway: this login has no access to the team (HTTP 403). Choose another team, or ask a team owner for access.";
    const Case = struct { team: ?[]const u8, end: []const u8 };
    for ([_]Case{
        .{ .team = "acme-current", .end = " Still using acme-current.\n" },
        // An API key has no team. The list's teams are a saved login's, which
        // fx does not use now, so the notice names none of them.
        .{ .team = null, .end = "\n" },
    }) |case| {
        {
            // The model list request refuses the team.
            var app: TestApp = .{ .team_catalog_accepted = false };
            defer app.deinit();
            app.auth.gateway_team_slug = case.team;

            try std.testing.expect(!try Runtime(TestApp).applyTeamChoice(&app, (&app).agent(), 0));

            const want = try std.mem.concat(alloc, u8, &.{ checked, case.end });
            defer alloc.free(want);
            try std.testing.expectEqualStrings(want, app.transcript.items);
        }
        {
            // The list already knows fx cannot use the team.
            var app: TestApp = .{};
            defer app.deinit();
            app.auth.gateway_team_slug = case.team;
            app.auth.team_selection.rows[0].state = .{ .refused = .{ .reason = .no_access, .http_status = 403 } };

            try std.testing.expectEqual(Runtime(TestApp).TeamPickOutcome.refusal_shown, try Runtime(TestApp).chooseTeam(&app, (&app).agent(), 0));

            const want = try std.mem.concat(alloc, u8, &.{ known, case.end });
            defer alloc.free(want);
            try std.testing.expectEqualStrings(want, app.transcript.items);
        }
    }
}

test "a team pick that succeeds names nothing more" {
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.gateway_team_slug = "acme-current";

    try std.testing.expect(try Runtime(TestApp).applyTeamChoice(&app, (&app).agent(), 0));

    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Changed Vercel team") != null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Still using") == null);
}

test "a pick of a team that needs its own sign-in sends no model request and selects nothing" {
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.team_selection.rows[0].state = .{ .needs_team_sign_in = .{ .saml = true } };

    const outcome = try Runtime(TestApp).chooseTeam(&app, (&app).agent(), 0);

    try std.testing.expectEqual(Runtime(TestApp).TeamPickOutcome.sign_in_started, outcome);
    try std.testing.expectEqual(@as(usize, 1), app.auth.team_sign_in_open_count);
    try std.testing.expectEqual(@as(usize, 0), app.team_catalog_fetches);
    try std.testing.expectEqual(@as(usize, 0), app.auth.team_selection.select_count);
    try std.testing.expectEqual(credentials.Source.ai_gateway_api_key, app.auth.active_source.?);
}

test "a pick of a team that needs its own sign-in waits for active and queued work, as a pick of any other team does" {
    const R = Runtime(TestApp);
    const Work = enum { none, queued, active_turn, answer_wait, answer_wait_queued, sign_in_wait, awaiting_auth_queued };
    const Team = enum { needs_sign_in, usable };
    for (std.enums.values(Work)) |work| {
        for (std.enums.values(Team)) |team| {
            errdefer std.debug.print("work={t} team={t}\n", .{ work, team });
            var app: TestApp = .{};
            defer app.deinit();
            if (team == .needs_sign_in) app.auth.team_selection.rows[0].state = .{ .needs_team_sign_in = .{ .saml = true } };
            defer _ = app.shell.worker_status_state().clear();
            switch (work) {
                .none => {},
                .queued => app.agent().worker.queued_prompts = 1,
                .active_turn => app.agent().stream.active = true,
                .answer_wait, .answer_wait_queued => {
                    app.agent().stream.active = true;
                    app.shell.worker_status_state().set_route_recovery(.{ .kind = .need_user });
                    if (work == .answer_wait_queued) app.agent().worker.queued_prompts = 1;
                },
                .sign_in_wait => {
                    app.agent().stream.active = true;
                    app.shell.worker_status_state().set_route_recovery(.{ .kind = .need_user, .need = .sign_in });
                },
                .awaiting_auth_queued => {
                    app.agent().submission.pending = .{ .draft = .{ .turn_id = 1, .prompt = &.{}, .images = &.{}, .skill_display_spans = &.{} } };
                    app.agent().submission.pending.?.phase = .awaiting_auth;
                    app.agent().worker.queued_prompts = 1;
                },
            }
            defer app.agent().submission.pending = null;
            const refused = switch (work) {
                .queued, .active_turn, .answer_wait_queued, .awaiting_auth_queued => true,
                .none, .answer_wait, .sign_in_wait => false,
            };

            _ = try R.chooseTeam(&app, (&app).agent(), 0);

            const went_on = switch (team) {
                .needs_sign_in => app.auth.team_sign_in_open_count == 1,
                .usable => app.auth.team_selection.select_count == 1,
            };
            try std.testing.expectEqual(!refused, went_on);
            try std.testing.expectEqual(refused, std.mem.find(u8, app.transcript.items, provider_busy_message) != null);
        }
    }
}

test "a team pick that AI Gateway does not answer switches and warns, and keeps the row usable" {
    for ([_]model_catalog.Failure{
        .{ .category = .gateway_unavailable, .http_status = @fromBackingInt(@intCast(503)) },
        .{ .category = .rate_limited, .http_status = @fromBackingInt(@intCast(429)) },
        .{ .category = .transport },
    }) |failure| {
        var app: TestApp = .{ .team_catalog_accepted = false, .team_catalog_failure = failure };
        defer app.deinit();

        try std.testing.expect(try Runtime(TestApp).applyTeamChoice(&app, (&app).agent(), 0));

        try std.testing.expectEqual(@as(usize, 1), app.auth.team_selection.select_count);
        try std.testing.expectEqual(credentials.Source.fx_login, app.auth.active_source.?);
        try std.testing.expect(std.mem.find(u8, app.transcript.items, "Changed Vercel team to Vercel Labs (vercel-labs).") != null);
        const warning = if (failure.http_status) |status|
            try app.alloc.print("AI Gateway did not answer for Vercel Labs (HTTP {d}). fx switched to it and retries on your next prompt.", .{@backingInt(status)})
        else
            try app.alloc.dupe(u8, "fx could not reach AI Gateway to check Vercel Labs.");
        defer app.alloc.free(warning);
        try std.testing.expect(std.mem.find(u8, app.transcript.items, warning) != null);
    }
}

test "prompt credential prewarm ignores the previous provider credential" {
    const ProviderApp = struct {
        selected_model: std.ArrayList(u8) = .empty,
        selected_provider: model_provider.ProviderId,
        auth: TestAuth = .{},
    };
    const cases = .{
        .{ model_provider.ProviderId.gateway, credentials.Source.chatgpt_subscription, credentials.Source.fx_login },
        .{ model_provider.ProviderId.codex, credentials.Source.fx_login, credentials.Source.chatgpt_subscription },
        .{ model_provider.ProviderId.grok, credentials.Source.fx_login, credentials.Source.grok_subscription },
    };
    inline for (cases) |case| {
        var app = ProviderApp{ .selected_provider = case[0] };
        app.auth.active_source = case[1];
        Runtime(ProviderApp).startPromptCredentialPrewarm(&app);
        try std.testing.expectEqual(@as(usize, 0), app.auth.prompt_refresh_start_count);
        app.auth.active_source = case[2];
        Runtime(ProviderApp).startPromptCredentialPrewarm(&app);
        try std.testing.expectEqual(@as(usize, 1), app.auth.prompt_refresh_start_count);
    }
}

test "prompt credential refresh preserves catalog for secret rotation" {
    var app: TestApp = .{};
    defer app.deinit();
    const runtime = Runtime(TestApp);

    try runtime.refreshFxLoginCredentialIfNeeded(&app);
    try std.testing.expectEqual(@as(usize, 1), app.auth.refresh_count);
    try std.testing.expectEqual(@as(usize, 0), app.model_cache.reset_count);

    app.auth.refresh_change = .secret_only;
    try runtime.refreshFxLoginCredentialIfNeeded(&app);
    try std.testing.expectEqual(@as(usize, 2), app.auth.refresh_count);
    try std.testing.expectEqual(@as(usize, 0), app.model_cache.reset_count);
    try std.testing.expectEqual(@as(usize, 1), app.model_cache_warmup_count);

    app.auth.refresh_change = .authority;
    try runtime.refreshFxLoginCredentialIfNeeded(&app);
    try std.testing.expectEqual(@as(usize, 3), app.auth.refresh_count);
    try std.testing.expectEqual(@as(usize, 1), app.model_cache.reset_count);
    try std.testing.expectEqual(@as(usize, 2), app.model_cache_warmup_count);
}

test "logout result reconciles live auth and renders only sanitized notices" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const env = try StartupCredentialTestEnv.install(alloc, &.{.{ "HOME", home }});
    defer env.deinit(alloc);

    var app: TestApp = .{};
    defer app.deinit();
    app.auth.logout_changed = true;

    try Runtime(TestApp).applyLogoutResult(&app, .{
        .session_deleted = true,
        .remote_revocation_failed = true,
    });

    try std.testing.expectEqual(@as(usize, 1), app.auth.logout_reconcile_count);
    try std.testing.expectEqual(@as(usize, 1), app.model_cache.reset_count);
    try std.testing.expectEqual(@as(usize, 1), app.model_cache_warmup_count);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Signed out of fx.") != null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, login_flow.remote_revocation_warning) != null);
    for ([_][]const u8{ "access-secret", "refresh-secret", "RemoteRevokeFailed", "https://issuer.example" }) |detail| {
        try std.testing.expect(std.mem.find(u8, app.transcript.items, detail) == null);
    }
}

test "logout durability failure still reconciles live auth" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const env = try StartupCredentialTestEnv.install(alloc, &.{.{ "HOME", home }});
    defer env.deinit(alloc);

    var app: TestApp = .{};
    defer app.deinit();
    app.auth.logout_changed = true;

    try Runtime(TestApp).applyLogoutResult(&app, .{
        .session_deleted = true,
        .local_durability_failed = true,
        .remote_revocation_failed = true,
    });

    try std.testing.expectEqual(@as(usize, 1), app.auth.logout_reconcile_count);
    try std.testing.expectEqual(@as(usize, 1), app.model_cache.reset_count);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Could not confirm durable fx logout.") != null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, login_flow.remote_revocation_warning) != null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "current source is unchanged") == null);
}

test "a logout that fails before its revocation starts gives the lease back, so a retry while the TUI stays open sends it" {
    const stored_login_testing = @import("../auth/stored_login_testing.zig");
    const oauth_transport = @import("../auth/oauth_transport.zig");
    const alloc = std.testing.allocator;
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    try home.store("access-secret", "team-id", stored_login_testing.far_future_ms);

    // `/logout` keeps the fx login, leased to this fx, then fails before it
    // starts the revocation.
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.logout_reconcile_error = error.TestLogoutStepFailed;
    try std.testing.expectError(error.TestLogoutStepFailed, Runtime(TestApp).logoutFxLogin(&app));
    try std.testing.expectEqual(@as(usize, 0), app.auth.remote_revocation_count);
    try pending_revocation.expectKept(pending_revocation.Place.of(.fx_login), &.{"refresh"});

    // The TUI stays open. A retry, as another fx's `fx login` runs, finds no
    // live lease on it and sends it.
    const Issuer = struct {
        revocations: usize = 0,
        fn execute(raw: ?*anyopaque, a: std.mem.Allocator, request: oauth_transport.Request) !oauth_transport.Response {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (std.mem.find(u8, request.url, "/.well-known/") != null) return .{ .disposition = .accepted, .body = try a.dupe(u8,
                \\{"issuer":"https://vercel.com","device_authorization_endpoint":"https://vercel.com/device","token_endpoint":"https://vercel.com/token","revocation_endpoint":"https://vercel.com/revoke"}
            ) };
            self.revocations += 1;
            return .{ .disposition = .accepted, .body = try a.dupe(u8, "{}") };
        }
    };
    var issuer: Issuer = .{};
    const retried = login_flow.retryKeptSignOuts(alloc, .{ .context = &issuer, .execute_fn = Issuer.execute }, null);
    try std.testing.expectEqual(@as(usize, 1), retried.revoked);
    // The refresh token and the access token.
    try std.testing.expectEqual(@as(usize, 2), issuer.revocations);
    try pending_revocation.expectKept(pending_revocation.Place.of(.fx_login), &.{});
}

test "prompt credential refresh failure is recoverable and detail-free" {
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.refresh_error = error.OAuthRequestFailed;

    try std.testing.expect(!try Runtime(TestApp).preparePromptCredential(&app, (&app).agent()));
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "fx login credential refresh failed.") != null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "press enter to retry.") != null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Your prompt is saved.") != null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Choose another source") == null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "OAuthRequestFailed") == null);
    try std.testing.expect(app.shell.render_requests.footer_requested);
    try std.testing.expectEqual(@as(usize, 0), app.auth.source_inventory_refresh_count);
    try std.testing.expect(app.auth.credential_failure == null);
    try std.testing.expect(!app.auth.picker_opened);
    try std.testing.expectEqual(@as(usize, 0), app.model_cache.reset_count);
}

test "permanent prompt credential failure is one repair episode" {
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.active_source = .fx_login;
    app.auth.refresh_error = error.InvalidGrant;

    try std.testing.expect(!try Runtime(TestApp).preparePromptCredential(&app, (&app).agent()));
    try std.testing.expect(!try Runtime(TestApp).preparePromptCredential(&app, (&app).agent()));

    try std.testing.expectEqual(@as(usize, 1), app.auth.refresh_count);
    try std.testing.expectEqual(@as(usize, 1), app.auth.sign_in_start_count);
    try std.testing.expect(app.auth.sign_in_entry_active);
    try std.testing.expectEqual(
        auth_runtime.CredentialFailureReason.invalid_credential,
        app.auth.credential_failure.?.reason,
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, app.transcript.items, "fx login sign-in expired."),
    );
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Your prompt is saved.") != null);
}

test "prompt credential admission retries a crossed readiness deadline" {
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.gateway_ready = false;
    app.auth.gateway_ready_after_refresh_count = 2;

    try std.testing.expect(try Runtime(TestApp).preparePromptCredential(&app, (&app).agent()));
    try std.testing.expectEqual(@as(usize, 2), app.auth.refresh_count);
    try std.testing.expectEqual(@as(usize, 0), app.transcript.items.len);
    try std.testing.expect(!app.auth.picker_opened);
}

test "prompt credential admission rejects a credential that remains unavailable" {
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.gateway_ready = false;

    try std.testing.expect(!try Runtime(TestApp).preparePromptCredential(&app, (&app).agent()));
    try std.testing.expectEqual(@as(usize, 2), app.auth.refresh_count);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "fx login sign-in expired.") != null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "press enter to sign in again.") != null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Your prompt is saved.") != null);
    try std.testing.expect(!app.auth.picker_opened);
}

test "prompt credential refresh allows only OutOfMemory to escape" {
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.refresh_error = error.OutOfMemory;

    try std.testing.expectError(error.OutOfMemory, Runtime(TestApp).preparePromptCredential(&app, (&app).agent()));
    try std.testing.expectEqual(@as(usize, 0), app.transcript.items.len);
    try std.testing.expect(!app.shell.render_requests.footer_requested);
    try std.testing.expectEqual(@as(usize, 0), app.auth.source_inventory_refresh_count);
    try std.testing.expect(!app.auth.picker_opened);
}

test "queued prompt admission leaves a due credential for the worker to refresh" {
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.active_source = .fx_login;
    app.auth.gateway_ready = false;
    app.auth.credential_due = true;

    try std.testing.expect(try Runtime(TestApp).admitQueuedPromptCredential(&app, (&app).agent()));
    try std.testing.expectEqual(@as(usize, 0), app.auth.refresh_count);
    try std.testing.expectEqual(@as(usize, 0), app.auth.prompt_refresh_start_count);
    try std.testing.expectEqual(@as(usize, 0), app.transcript.items.len);
}

test "queued prompt admission starts repair for a failure that needs a new sign-in" {
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.active_source = .fx_login;
    app.auth.credential_due = true;
    app.auth.credential_failure = .{ .source = .fx_login, .reason = .invalid_credential };

    try std.testing.expect(!try Runtime(TestApp).admitQueuedPromptCredential(&app, (&app).agent()));
    try std.testing.expectEqual(@as(usize, 0), app.auth.refresh_count);
    try std.testing.expectEqual(@as(usize, 1), app.auth.sign_in_start_count);
}

test "queued prompt admission rejects a missing credential without refreshing" {
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.active_source = .fx_login;
    app.auth.gateway_ready = false;

    try std.testing.expect(!try Runtime(TestApp).admitQueuedPromptCredential(&app, (&app).agent()));
    try std.testing.expectEqual(@as(usize, 0), app.auth.refresh_count);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "fx login sign-in expired.") != null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Your prompt is saved.") != null);
}

test "manual compaction missing credentials leave transcript feedback to its owner" {
    for ([_]model_provider.ProviderId{ .gateway, .codex, .grok }) |provider| {
        for ([_]bool{ false, true }) |for_compaction| {
            var app: TestApp = .{};
            defer app.deinit();
            app.auth.active_source = null;
            app.auth.onboarding_skipped = true;
            app.agent().submission.compaction_pending = for_compaction;

            try std.testing.expect(!try Runtime(TestApp).missingPromptCredential(&app, (&app).agent(), provider));
            try std.testing.expectEqual(@as(usize, if (for_compaction) 0 else 1), app.notice_write_count);
            try std.testing.expectEqual(for_compaction, app.transcript.items.len == 0);
            try std.testing.expect(!app.auth.picker_opened);
        }
    }
}

test "manual compaction missing credentials preserves onboarding when it is enabled" {
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.active_source = null;
    app.agent().submission.compaction_pending = true;

    try std.testing.expect(!try Runtime(TestApp).missingPromptCredential(&app, (&app).agent(), .gateway));
    try std.testing.expect(app.auth.picker_opened);
    try std.testing.expectEqual(@as(usize, 1), app.auth.source_inventory_refresh_count);
    try std.testing.expectEqual(@as(usize, 0), app.notice_write_count);
}

test "a session whose custom connection changed says what to do instead of offering a retry" {
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.active_source = .configured;
    try std.testing.expect(!try Runtime(TestApp).recoverCredentialFailure(&app, (&app).agent(), .configured, error.ConfiguredProviderChanged));
    try std.testing.expect(app.auth.credential_failure == null);
    try std.testing.expectEqual(@as(usize, 1), app.notice_write_count);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "custom connection changed") != null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "retry") == null);
}

test "a resumed session whose custom connection changed or was removed names that, not a refresh failure" {
    const alloc = std.testing.allocator;
    const failures = [_]anyerror{ error.ConfiguredProviderChanged, error.ConfiguredProviderRemoved };
    for (failures) |err| {
        const text = try Runtime(TestApp).credentialFailureText(alloc, .{ .source = .configured, .err = err });
        defer alloc.free(text);
        const want = switch (err) {
            error.ConfiguredProviderChanged => "configured provider: This session's custom connection changed in ~/.fx/settings.json after the session was saved: its protocol, base_url, or auth. Change it back, or start a new session.",
            error.ConfiguredProviderRemoved => "configured provider: This session's custom connection is no longer in ~/.fx/settings.json. Add it back, or start a new session.",
            else => unreachable,
        };
        try std.testing.expectEqualStrings(want, text);
    }
}

test "manual compaction credential failure leaves feedback to its lifecycle owner" {
    var app: TestApp = .{};
    defer app.deinit();
    app.agent().submission.compaction_pending = true;
    app.auth.active_source = .fx_login;
    try std.testing.expect(!try Runtime(TestApp).recoverCredentialFailure(&app, (&app).agent(), .fx_login, error.CredentialRefreshUnavailable));
    try std.testing.expect(app.auth.credential_failure != null);
    try std.testing.expectEqual(@as(usize, 0), app.notice_write_count);
    try std.testing.expectEqual(@as(usize, 0), app.transcript.items.len);
}

test "compaction credential failure preserves the first ordinary recovery notice" {
    const AuthApp = struct {
        alloc: std.mem.Allocator = std.testing.allocator,
        auth: auth_runtime.Runtime = .{},
        main_agent: struct {
            submission: @import("input_submit_runtime.zig").State = .{},
        } = .{},
        shell: struct { render_requests: TestRenderRequests = .{} } = .{},
        notice_write_count: usize = 0,
        transcript: std.ArrayList(u8) = .empty,

        pub fn writeDomainNotice(self: *@This(), notice: types.SemanticNotice, _: bool) !void {
            try std.testing.expectEqualStrings("auth", notice.topic);
            try self.transcript.appendSlice(self.alloc, notice.body);
            self.notice_write_count += 1;
        }

        pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }
    };
    var app: AuthApp = .{};
    defer app.auth.deinit(app.alloc);
    defer app.transcript.deinit(app.alloc);
    var credential: credentials.Credential = .{
        .token = try app.alloc.dupe(u8, "login-token"),
        .source = .fx_login,
    };
    defer credential.deinit(app.alloc);
    _ = app.auth.adoptCredential(app.alloc, &credential);
    const runtime = Runtime(AuthApp);
    const failure = auth_runtime.classifyCredentialFailure(.fx_login, error.OAuthRequestFailed);

    app.agent().submission.compaction_pending = true;
    try std.testing.expect(!try runtime.recoverCredentialFailure(&app, (&app).agent(), .fx_login, error.OAuthRequestFailed));
    try std.testing.expectEqual(@as(usize, 0), app.notice_write_count);
    try std.testing.expectEqual(@as(usize, 0), app.transcript.items.len);
    try std.testing.expectEqual(failure, app.auth.credentialFailure().?);
    try std.testing.expectEqual(
        credentials.CatalogPublicOnlyReason.credential_refresh_failed,
        app.auth.modelCatalogAccess().publicOnlyReason().?,
    );

    app.agent().submission.compaction_pending = false;
    app.auth.cancelPromptCredentialRefresh();
    app.agent().submission.pending = .{
        .draft = .{
            .turn_id = 1,
            .prompt = try app.alloc.dupe(u8, "keep this ordinary prompt"),
            .images = &.{},
            .skill_display_spans = &.{},
        },
        .phase = .awaiting_auth,
    };
    defer app.agent().submission.pending.?.deinit(app.alloc);
    try std.testing.expect(!try runtime.recoverCredentialFailure(&app, (&app).agent(), .fx_login, error.OAuthRequestFailed));
    try std.testing.expectEqual(@as(usize, 1), app.notice_write_count);
    try std.testing.expectEqualStrings(
        "fx login credential refresh failed.\npress enter to retry. Your prompt is saved.",
        app.transcript.items,
    );
    try std.testing.expectEqualStrings("keep this ordinary prompt", app.agent().submission.pending.?.draft.prompt);
    try std.testing.expectEqual(@as(u64, 1), app.agent().submission.pending.?.draft.turn_id);
    try std.testing.expectEqual(.awaiting_auth, app.agent().submission.pending.?.phase);
    try std.testing.expectEqual(failure, app.auth.credentialFailure().?);
    try std.testing.expect(app.shell.render_requests.footer_requested);

    try std.testing.expect(!try runtime.recoverCredentialFailure(&app, (&app).agent(), .fx_login, error.OAuthRequestFailed));
    try std.testing.expectEqual(@as(usize, 1), app.notice_write_count);
}

test "prompt credential refresh reports a task that cannot start instead of refreshing inline" {
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.active_source = .fx_login;
    app.auth.prompt_refresh_start = .failed;
    app.auth.gateway_ready = false;

    try std.testing.expectEqual(
        PendingPromptCredentialReadiness.rejected,
        try Runtime(TestApp).collectPendingPromptCredential(&app, (&app).agent()),
    );
    try std.testing.expectEqual(
        PendingPromptCredentialReadiness.rejected,
        try Runtime(TestApp).retryPendingPromptCredential(&app, (&app).agent()),
    );
    try std.testing.expectEqual(@as(usize, 0), app.auth.refresh_count);
    try std.testing.expectEqual(@as(usize, 2), app.auth.prompt_refresh_start_count);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, app.transcript.items, "press enter to retry."));
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Your prompt is saved.") != null);
}

test "retrying a refreshable source after a non-retryable failure refreshes in the background" {
    for ([_]auth_runtime.CredentialFailureReason{ .invalid_storage, .authority_changed }) |reason| {
        var app: TestApp = .{};
        defer app.deinit();
        app.auth.active_source = .fx_login;
        app.auth.credential_failure = .{ .source = .fx_login, .reason = reason };
        app.auth.prompt_refresh_start = .started;

        try std.testing.expectEqual(
            PendingPromptCredentialReadiness{ .pending = .refreshing_sign_in },
            try Runtime(TestApp).retryPendingPromptCredential(&app, (&app).agent()),
        );
        try std.testing.expectEqual(@as(usize, 0), app.auth.refresh_count);
        try std.testing.expectEqual(@as(usize, 1), app.auth.prompt_refresh_start_count);
    }
}

test "retrying after a sign-in failure opens the repair without refreshing" {
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.active_source = .fx_login;
    app.auth.credential_failure = .{ .source = .fx_login, .reason = .invalid_credential };
    app.auth.prompt_refresh_start = .started;

    try std.testing.expectEqual(
        PendingPromptCredentialReadiness.rejected,
        try Runtime(TestApp).retryPendingPromptCredential(&app, (&app).agent()),
    );
    try std.testing.expectEqual(@as(usize, 0), app.auth.refresh_count);
    try std.testing.expectEqual(@as(usize, 0), app.auth.prompt_refresh_start_count);
    try std.testing.expectEqual(@as(usize, 1), app.auth.sign_in_start_count);
}

test "retrying a source fx cannot refresh rereads it in place" {
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.active_source = .stored_key;
    app.auth.credential_failure = .{ .source = .stored_key, .reason = .invalid_storage };
    app.auth.prompt_refresh_start = .started;

    try std.testing.expectEqual(
        PendingPromptCredentialReadiness.current,
        try Runtime(TestApp).retryPendingPromptCredential(&app, (&app).agent()),
    );
    try std.testing.expectEqual(@as(usize, 1), app.auth.refresh_count);
    try std.testing.expectEqual(@as(usize, 0), app.auth.prompt_refresh_start_count);
}

/// Installs exactly `entries` with the Keychain disabled, so the launch lookup
/// reads only what a test provides and never the developer's real Keychain.
const StartupCredentialTestEnv = struct {
    map: std.process.Environ.Map,

    fn install(alloc: std.mem.Allocator, entries: []const [2][]const u8) !*StartupCredentialTestEnv {
        const self = try alloc.create(StartupCredentialTestEnv);
        errdefer alloc.destroy(self);
        self.* = .{ .map = std.process.Environ.Map.init(alloc) };
        errdefer self.map.deinit();
        try self.map.put("FX_DISABLE_KEYCHAIN", "1");
        for (entries) |entry| try self.map.put(entry[0], entry[1]);
        io_mod.setEnvironMap(&self.map);
        return self;
    }

    fn deinit(self: *StartupCredentialTestEnv, alloc: std.mem.Allocator) void {
        io_mod.resetEnvironForTest();
        self.map.deinit();
        alloc.destroy(self);
    }
};

const StartupCredentialApp = struct {
    alloc: std.mem.Allocator = std.testing.allocator,
    auth: auth_runtime.Runtime = .{},
    provider_selection: provider_runtime.Runtime = .{ .alloc = std.testing.allocator, .active_provider = .gateway },
    main_agent: struct {
        submission: @import("input_submit_runtime.zig").State = .{},
    } = .{},
    shell: struct {
        render_requests: struct {
            first_frame_pending: bool = false,
            footer_requested: bool = false,

            fn request(self: *@This(), _: anytype) void {
                self.footer_requested = true;
            }

            fn hasReason(self: @This(), _: anytype) bool {
                return self.first_frame_pending;
            }
        } = .{},
    } = .{},
    model_cache: struct {
        resets: usize = 0,

        fn reset(self: *@This()) void {
            self.resets += 1;
        }
    } = .{},
    warmups: usize = 0,
    notices: usize = 0,
    notice_buf: [512]u8 = undefined,
    notice_len: usize = 0,

    fn lastNotice(self: *const @This()) []const u8 {
        return self.notice_buf[0..self.notice_len];
    }

    pub fn writeDomainNotice(self: *@This(), notice: types.SemanticNotice, _: bool) !void {
        self.notices += 1;
        const n = @min(notice.body.len, self.notice_buf.len);
        @memcpy(self.notice_buf[0..n], notice.body[0..n]);
        self.notice_len = n;
    }

    pub fn startModelCacheWarmup(self: *@This()) void {
        self.warmups += 1;
    }

    fn waitForStartupCredential(self: *@This()) !void {
        const task = self.auth.startup_credential_task orelse return error.TestExpectedStartupCredentialTask;
        var waited_ms: usize = 0;
        while (!task.done.load(.acquire)) : (waited_ms += 1) {
            if (waited_ms >= 5000) return error.TestStartupCredentialTimedOut;
            io_mod.sleep(std.time.ns_per_ms);
        }
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

test "a prompt waits while a provider or team switch the person started prepares its sign-in, and says which" {
    const cases = [_]struct { kind: auth_runtime.ProviderPreparationKind, name: wait.Name }{
        .{ .kind = .provider, .name = .switching_provider },
        .{ .kind = .team, .name = .switching_team },
    };
    for (cases) |case| {
        var app: TestApp = .{};
        defer app.deinit();
        app.auth.active_source = null;
        app.auth.provider_preparation = case.kind;

        const switching: PendingPromptCredentialReadiness = .{ .pending = case.name };
        try std.testing.expectEqual(switching, try Runtime(TestApp).collectPendingPromptCredential(&app, (&app).agent()));
        try std.testing.expectEqual(switching, try Runtime(TestApp).retryPendingPromptCredential(&app, (&app).agent()));
        try std.testing.expect(!app.auth.picker_opened);
        try std.testing.expectEqual(@as(usize, 0), app.notice_write_count);
    }
}

test "a screen change cancels a provider switch still preparing, and ends a team change it cancelled, each with its notice on the screen it leaves" {
    const Ends = enum { left_running, provider_not_changed, team_not_changed };
    const cases = [_]struct {
        kind: ?auth_runtime.ProviderPreparationKind,
        activates_gateway: bool = false,
        /// Closing the sign-in picker for the screen change cancelled it.
        cancelled: bool = false,
        ends: Ends,
    }{
        .{ .kind = .provider, .ends = .provider_not_changed },
        // A team pick that turns AI Gateway on switches the leaving screen's provider.
        .{ .kind = .team, .activates_gateway = true, .ends = .provider_not_changed },
        .{ .kind = .team, .cancelled = true, .ends = .team_not_changed },
        // A team change the screen change kept, with its sign-in, goes on.
        .{ .kind = .team, .ends = .left_running },
        .{ .kind = null, .ends = .left_running },
    };
    for (cases) |case| {
        var app: TestApp = .{};
        defer app.deinit();
        app.auth.provider_preparation = case.kind;
        app.auth.preparation_activates_gateway = case.activates_gateway;
        app.auth.preparation_cancelled = case.cancelled;

        Runtime(TestApp).dropPreparationForScreenChange(&app, (&app).agent());

        const left: ?auth_runtime.ProviderPreparationKind = if (case.ends == .left_running) case.kind else null;
        try std.testing.expectEqual(left, app.auth.provider_preparation);
        try std.testing.expectEqual(@as(usize, if (case.ends == .left_running) 0 else 1), app.notice_write_count);
        try std.testing.expectEqual(case.ends == .provider_not_changed, std.mem.find(u8, app.transcript.items, "Provider not changed: you left this chat before the switch finished. Run /provider again.") != null);
        try std.testing.expectEqual(case.ends == .team_not_changed, std.mem.find(u8, app.transcript.items, "Team not changed: you left this chat before the change finished. Open the team list again and choose a team.") != null);
    }
}

test "a cancelled team change says the team is unchanged, and a team pick that turns AI Gateway on names the provider still in use" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const cases = [_]struct { activates_gateway: bool, notice: []const u8, other: []const u8 }{
        .{
            .activates_gateway = false,
            .notice = "Team change cancelled. The current team is unchanged.",
            .other = "Provider preparation cancelled.",
        },
        .{
            .activates_gateway = true,
            .notice = "Provider preparation cancelled. Still using Vercel AI Gateway.",
            .other = "Team change cancelled.",
        },
    };
    for (cases) |case| {
        const alloc = std.testing.allocator;
        var app: SignInSwitchApp = .{ .workspace_root = "/tmp/workspace", .provider_selection = .init(alloc) };
        defer app.deinit();
        try app.auth.beginProviderPreparation(alloc, .{
            .intent = .{ .team = .{ .index = 0, .activate_gateway = case.activates_gateway } },
            .catalog_provider = app.providerCatalog(.gateway).?,
            .models_path = "/models",
            .candidate = .{ .source = .ai_gateway_api_key, .token = @constCast("key") },
        });
        // Esc, a new session, or a changed sign-in cancels it.
        try std.testing.expect(app.auth.cancelProviderPreparation());

        try Runtime(SignInSwitchApp).collectProviderPreparationFacts(&app, &app.main_agent);

        try std.testing.expect(!app.auth.providerPreparationPending());
        try std.testing.expect(std.mem.find(u8, app.transcript.items, case.notice) != null);
        try std.testing.expect(std.mem.find(u8, app.transcript.items, case.other) == null);
    }
}

test "an action refused for a team change still preparing names the team change, and one for a provider switch names the provider" {
    const cases = [_]struct { kind: auth_runtime.ProviderPreparationKind, activates_gateway: bool = false, topic: []const u8, notice: []const u8 }{
        .{ .kind = .provider, .topic = "provider", .notice = "Provider preparation is still in progress. ctrl+c cancels.\n" },
        // A team pick that turns AI Gateway on switches the provider.
        .{ .kind = .team, .activates_gateway = true, .topic = "provider", .notice = "Provider preparation is still in progress. ctrl+c cancels.\n" },
        .{ .kind = .team, .topic = "auth", .notice = "A team change is still in progress. ctrl+c cancels.\n" },
    };
    for (cases) |case| {
        var app: TestApp = .{};
        defer app.deinit();
        app.auth.provider_preparation = case.kind;
        app.auth.preparation_activates_gateway = case.activates_gateway;

        try std.testing.expect(try Runtime(TestApp).rejectPendingPreparation(&app));

        try std.testing.expectEqualStrings(case.notice, app.transcript.items);
        try std.testing.expectEqualStrings(case.topic, app.notice_topic);
    }
}

test "a team change that cannot start says the team is unchanged, and a team pick that turns AI Gateway on names the provider still in use" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const cases = [_]struct { activates_gateway: bool, topic: []const u8, notice: []const u8 }{
        .{ .activates_gateway = false, .topic = "auth", .notice = "Could not start the team change. The current team is unchanged.\n" },
        .{ .activates_gateway = true, .topic = "provider", .notice = "Could not start provider preparation. Still using Vercel AI Gateway.\n" },
    };
    for (cases) |case| {
        const alloc = std.testing.allocator;
        var app: SignInSwitchApp = .{ .workspace_root = "/tmp/workspace", .provider_selection = .init(alloc) };
        defer app.deinit();
        const input: auth_runtime.ProviderPreparationInput = .{
            .intent = .{ .team = .{ .index = 0, .activate_gateway = case.activates_gateway } },
            .catalog_provider = app.providerCatalog(.gateway).?,
            .models_path = "/models",
            .candidate = .{ .source = .ai_gateway_api_key, .token = @constCast("key") },
        };
        // A preparation that already runs makes the next one fail to start.
        try app.auth.beginProviderPreparation(alloc, input);
        defer {
            _ = app.auth.cancelProviderPreparation();
            app.auth.stopProviderPreparation();
        }

        try Runtime(SignInSwitchApp).beginPreparation(&app, input);

        try std.testing.expectEqualStrings(case.notice, app.transcript.items);
        try std.testing.expectEqualStrings(case.topic, app.notice_topic);
    }
}

test "prompts wait while the launch credential is still loading" {
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.active_source = null;
    app.auth.startup_pending = true;

    const reading: PendingPromptCredentialReadiness = .{ .pending = .reading_keychain };
    try std.testing.expectEqual(reading, try Runtime(TestApp).collectPendingPromptCredential(&app, (&app).agent()));
    try std.testing.expectEqual(reading, try Runtime(TestApp).retryPendingPromptCredential(&app, (&app).agent()));
    try std.testing.expect(!app.auth.picker_opened);
    try std.testing.expectEqual(@as(usize, 0), app.notice_write_count);
}

test "a deferred launch credential settles once, like the blocking launch" {
    const alloc = std.testing.allocator;
    var env = try StartupCredentialTestEnv.install(alloc, &.{.{ "AI_GATEWAY_API_KEY", "launch-key" }});
    defer env.deinit(alloc);
    var app: StartupCredentialApp = .{};
    defer app.auth.deinit(app.alloc);
    const runtime = Runtime(StartupCredentialApp);

    try std.testing.expect(app.auth.beginStartupCredentialLoad(.{ .provider = .gateway, .preferred = .ai_gateway_api_key }));
    try std.testing.expect(runtime.startupCredentialPending(&app));
    try app.waitForStartupCredential();
    try runtime.collectStartupCredentialFacts(&app);
    try std.testing.expect(!runtime.startupCredentialPending(&app));
    try std.testing.expectEqual(@as(?credentials.Source, .ai_gateway_api_key), app.auth.credentialSource());
    try std.testing.expect(!app.auth.pickerView().active);
    try std.testing.expectEqual(@as(usize, 1), app.model_cache.resets);
    try std.testing.expectEqual(@as(usize, 1), app.warmups);
    try std.testing.expectEqual(@as(usize, 0), app.notices);
    try std.testing.expect(app.shell.render_requests.footer_requested);

    try runtime.collectStartupCredentialFacts(&app);
    try std.testing.expectEqual(@as(usize, 1), app.warmups);
}

test "a launch lookup that finds no credential opens onboarding when it settles" {
    const alloc = std.testing.allocator;
    var env = try StartupCredentialTestEnv.install(alloc, &.{});
    defer env.deinit(alloc);
    var app: StartupCredentialApp = .{};
    defer app.auth.deinit(app.alloc);
    const runtime = Runtime(StartupCredentialApp);

    try std.testing.expect(app.auth.beginStartupCredentialLoad(.{ .provider = .gateway, .preferred = .ai_gateway_api_key }));
    try std.testing.expect(!app.auth.pickerView().active);
    try app.waitForStartupCredential();
    try runtime.collectStartupCredentialFacts(&app);

    try std.testing.expect(app.auth.credentialSource() == null);
    try std.testing.expect(app.auth.pickerView().active);
    try std.testing.expectEqual(@as(usize, 0), app.model_cache.resets);
    try std.testing.expectEqual(@as(usize, 1), app.warmups);
}

test "a credential chosen during the launch lookup is kept" {
    const alloc = std.testing.allocator;
    var env = try StartupCredentialTestEnv.install(alloc, &.{.{ "AI_GATEWAY_API_KEY", "launch-key" }});
    defer env.deinit(alloc);
    var app: StartupCredentialApp = .{};
    defer app.auth.deinit(app.alloc);
    const runtime = Runtime(StartupCredentialApp);

    try std.testing.expect(app.auth.beginStartupCredentialLoad(.{ .provider = .gateway, .preferred = .ai_gateway_api_key }));
    var chosen: credentials.Credential = .{ .token = try alloc.dupe(u8, "chosen-token"), .source = .fx_login };
    defer chosen.deinit(alloc);
    _ = app.auth.adoptCredential(alloc, &chosen);
    try app.waitForStartupCredential();
    try runtime.collectStartupCredentialFacts(&app);

    try std.testing.expectEqual(@as(?credentials.Source, .fx_login), app.auth.credentialSource());
    try std.testing.expectEqual(@as(usize, 0), app.model_cache.resets);
}

test "a deferred launch inventory waits for the first frame and runs once" {
    const alloc = std.testing.allocator;
    var env = try StartupCredentialTestEnv.install(alloc, &.{.{ "AI_GATEWAY_API_KEY", "launch-key" }});
    defer env.deinit(alloc);
    var app: StartupCredentialApp = .{};
    defer app.auth.deinit(app.alloc);
    const runtime = Runtime(StartupCredentialApp);

    app.auth.deferStartupSourceInventory();
    app.shell.render_requests.first_frame_pending = true;
    runtime.collectDeferredStartupInventory(&app);
    try std.testing.expect(!app.auth.source_inventory.contains(.ai_gateway_api_key));
    try std.testing.expect(!app.shell.render_requests.footer_requested);

    app.shell.render_requests.first_frame_pending = false;
    runtime.collectDeferredStartupInventory(&app);
    try std.testing.expect(app.auth.source_inventory.contains(.ai_gateway_api_key));
    try std.testing.expect(app.shell.render_requests.footer_requested);
    try std.testing.expect(!app.auth.takeDeferredStartupSourceInventory());
}

test "quitting during the launch lookup waits for its worker" {
    const alloc = std.testing.allocator;
    var env = try StartupCredentialTestEnv.install(alloc, &.{});
    defer env.deinit(alloc);
    var auth: auth_runtime.Runtime = .{};
    try std.testing.expect(auth.beginStartupCredentialLoad(.{ .provider = .gateway, .preferred = .ai_gateway_api_key }));
    auth.deinit(alloc);
    try std.testing.expect(!auth.startupCredentialPending());
}

test "a deferred Google launch resolves plan login, Gemini API key, and surfaces Google failures" {
    const google_session = @import("../auth/google_session.zig");
    const alloc = std.testing.allocator;
    const runtime = Runtime(StartupCredentialApp);

    // 1. Google AI Ultra plan login from injected Keychain is adopted after the first frame.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(home);
        var env = try StartupCredentialTestEnv.install(alloc, &.{
            .{ "HOME", home },
            .{ "GEMINI_API_KEY", "" },
            .{ "FX_DISABLE_KEYCHAIN", "1" },
        });
        defer env.deinit(alloc);

        var fake_google: google_session.FakeGoogleKeychain = .{
            .alloc = alloc,
            .value = try google_session.testKeychainLoginJsonAlloc(alloc, "ya29.fxsentinel-p1-tui-plan"),
        };
        defer fake_google.deinit();
        fake_google.install();
        defer google_session.FakeGoogleKeychain.uninstall();

        var app: StartupCredentialApp = .{ .provider_selection = .{ .alloc = alloc, .active_provider = .google } };
        defer app.auth.deinit(app.alloc);
        try std.testing.expect(app.auth.beginStartupCredentialLoad(.{ .provider = .google, .preferred = null }));
        try app.waitForStartupCredential();
        try runtime.collectStartupCredentialFacts(&app);

        try std.testing.expectEqual(@as(?credentials.Source, .google_subscription), app.auth.credentialSource());
        try std.testing.expectEqualStrings("ya29.fxsentinel-p1-tui-plan", app.auth.selected_credential.?.token);
        try std.testing.expect(!app.auth.pickerView().active);
        try std.testing.expectEqual(@as(usize, 0), app.notices);
        try std.testing.expectEqual(@as(usize, 1), app.model_cache.resets);
        try std.testing.expectEqual(@as(usize, 1), app.warmups);
    }

    // 2. Stored Gemini API key is adopted after the first frame when no Google plan login exists.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(home);
        var env = try StartupCredentialTestEnv.install(alloc, &.{
            .{ "HOME", home },
            .{ "GEMINI_API_KEY", "" },
            .{ "FX_DISABLE_KEYCHAIN", "1" },
        });
        defer env.deinit(alloc);
        try gemini_api_key.save(alloc, "AIza-fxsentinel-p1-tui-stored-key");

        var app: StartupCredentialApp = .{ .provider_selection = .{ .alloc = alloc, .active_provider = .google } };
        defer app.auth.deinit(app.alloc);
        try std.testing.expect(app.auth.beginStartupCredentialLoad(.{ .provider = .google, .preferred = .gemini_api_key }));
        try app.waitForStartupCredential();
        try runtime.collectStartupCredentialFacts(&app);

        try std.testing.expectEqual(@as(?credentials.Source, .gemini_api_key), app.auth.credentialSource());
        try std.testing.expectEqualStrings("AIza-fxsentinel-p1-tui-stored-key", app.auth.selected_credential.?.token);
        try std.testing.expect(!app.auth.pickerView().active);
        try std.testing.expectEqual(@as(usize, 0), app.notices);
        try std.testing.expectEqual(@as(usize, 1), app.model_cache.resets);
    }

    // 3. Damaged Google session surfaces today's Google damaged-session message without leaking secrets.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(home);
        var env = try StartupCredentialTestEnv.install(alloc, &.{
            .{ "HOME", home },
            .{ "GEMINI_API_KEY", "" },
            .{ "FX_DISABLE_KEYCHAIN", "1" },
        });
        defer env.deinit(alloc);

        var fake_google: google_session.FakeGoogleKeychain = .{
            .alloc = alloc,
            .value = try alloc.dupe(u8, "{corrupt-fxsentinel-p1-damaged"),
        };
        defer fake_google.deinit();
        fake_google.install();
        defer google_session.FakeGoogleKeychain.uninstall();

        var app: StartupCredentialApp = .{ .provider_selection = .{ .alloc = alloc, .active_provider = .google } };
        defer app.auth.deinit(app.alloc);
        try std.testing.expect(app.auth.beginStartupCredentialLoad(.{ .provider = .google, .preferred = null }));
        try app.waitForStartupCredential();
        try runtime.collectStartupCredentialFacts(&app);

        try std.testing.expect(app.auth.credentialSource() == null);
        try std.testing.expectEqual(@as(usize, 1), app.notices);
        try std.testing.expectEqualStrings(credentials.google_session_damaged_message, app.lastNotice());
        try std.testing.expect(std.mem.find(u8, app.lastNotice(), "fxsentinel-p1-damaged") == null);
    }

    // 4. Keychain read failure for Google surfaces Google's failure notice.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(home);
        var env = try StartupCredentialTestEnv.install(alloc, &.{
            .{ "HOME", home },
            .{ "GEMINI_API_KEY", "" },
            .{ "FX_DISABLE_KEYCHAIN", "1" },
        });
        defer env.deinit(alloc);

        var fake_google: google_session.FakeGoogleKeychain = .{
            .alloc = alloc,
            .load_err = error.KeychainReadFailed,
        };
        defer fake_google.deinit();
        fake_google.install();
        defer google_session.FakeGoogleKeychain.uninstall();

        var app: StartupCredentialApp = .{ .provider_selection = .{ .alloc = alloc, .active_provider = .google } };
        defer app.auth.deinit(app.alloc);
        try std.testing.expect(app.auth.beginStartupCredentialLoad(.{ .provider = .google, .preferred = .google_subscription }));
        try app.waitForStartupCredential();
        try runtime.collectStartupCredentialFacts(&app);

        try std.testing.expect(app.auth.credentialSource() == null);
        try std.testing.expectEqual(@as(usize, 1), app.notices);
        try std.testing.expect(std.mem.startsWith(u8, app.lastNotice(), "Google: "));
    }
}

test "parseLogoutCommandArgs parses google --disconnect and rejects invalid flags" {
    const alloc = std.testing.allocator;
    const g_disconnect = try parseLogoutCommandArgs(alloc, "google --disconnect");
    try std.testing.expectEqual(@as(?model_provider.ProviderId, .google), g_disconnect.provider);
    try std.testing.expect(g_disconnect.disconnect);

    const g_plain = try parseLogoutCommandArgs(alloc, "google");
    try std.testing.expectEqual(@as(?model_provider.ProviderId, .google), g_plain.provider);
    try std.testing.expect(!g_plain.disconnect);

    const empty = try parseLogoutCommandArgs(alloc, "   ");
    try std.testing.expect(empty.provider == null);
    try std.testing.expect(!empty.disconnect);

    try std.testing.expectError(error.DisconnectNeedsGoogle, parseLogoutCommandArgs(alloc, "codex --disconnect"));
    try std.testing.expectError(error.InvalidLogoutArgs, parseLogoutCommandArgs(alloc, "google --bogus"));
}

test "Google sign-in code entry warns on state mismatch and keeps entry open" {
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.sign_in_entry_active = true;
    app.auth.sign_in_code_entry_active = true;
    app.auth.sign_in_code_submit_error = error.GoogleOAuthStateMismatch;

    try std.testing.expect(try Runtime(TestApp).routeAuthPickerByte(&app, (&app).agent(), '\r'));
    try std.testing.expect(app.auth.sign_in_entry_active);
    try std.testing.expect(app.auth.sign_in_code_entry_active);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "different sign-in attempt") != null);
}

test "/logout google of the active account of two leaves no account active and says how to choose one" {
    const dpop = @import("../auth/dpop.zig");
    const google_session = @import("../auth/google_session.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var env = try StartupCredentialTestEnv.install(alloc, &.{
        .{ "HOME", home },
        .{ "FX_DISABLE_KEYCHAIN", "1" },
    });
    defer env.deinit(alloc);
    const SaveTwo = struct {
        fn run(a: std.mem.Allocator) !void {
            const seed: [dpop.seed_bytes]u8 = @splat(0x42);
            const encoded_key = try dpop.encodeSecretKeyAlloc(a, try dpop.keyPairFromSeed(seed));
            defer a.free(encoded_key);
            var mutation = try google_session.beginMutation(a);
            defer mutation.deinit(a);
            var record = google_session.Record{};
            defer record.deinit(a);
            // A, then B, which the newest sign-in makes active.
            for ([_][]const u8{ "sub-a", "sub-b" }) |sub| try record.upsertAccount(a, .{
                .subject = sub,
                .email = "u@example.com",
                .client_id = "cid",
                .refresh_token = "1//refresh-secret",
                .refresh_token_expires_at_s = 1_900_000_000,
                .access_token = "ya29.access",
                .access_token_expires_at_s = 1_900_000_000,
                .dpop_private_key = encoded_key,
                .dpop_nonce = null,
                .granted_scopes = &.{"openid"},
            }, true);
            try mutation.save(a, record);
        }
    };

    for ([_]bool{ false, true }) |disconnect| {
        try SaveTwo.run(alloc);
        var app: TestApp = .{};
        defer app.deinit();
        app.auth.active_source = .google_subscription;
        try Runtime(TestApp).logoutGoogleWithOptions(&app, (&app).agent(), disconnect);
        try std.testing.expect((try google_session.loadActiveAccount(alloc)) == null);
        var saved = (try google_session.load(alloc)).?;
        defer saved.deinit(alloc);
        try std.testing.expect(saved.findAccount("sub-a") != null);
        try std.testing.expect(saved.findAccount("sub-b") == null);
        try std.testing.expect(std.mem.find(u8, app.transcript.items, credentials.google_others_saved_interactive_message) != null);
        try std.testing.expect(std.mem.find(u8, app.transcript.items, "No Google API key found.") == null);
        try std.testing.expect(std.mem.find(u8, app.transcript.items, "No Google Account session found.") == null);
    }
}

test "logout google reconciles auth and starts remote revocation when Gemini key delete fails" {
    const dpop = @import("../auth/dpop.zig");
    const google_session = @import("../auth/google_session.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var env = try StartupCredentialTestEnv.install(alloc, &.{
        .{ "HOME", home },
        .{ "FX_DISABLE_KEYCHAIN", "1" },
    });
    defer env.deinit(alloc);

    const saveAccount = struct {
        fn run(a: std.mem.Allocator) !void {
            const seed: [dpop.seed_bytes]u8 = @splat(0x42);
            const kp = try dpop.keyPairFromSeed(seed);
            const encoded_key = try dpop.encodeSecretKeyAlloc(a, kp);
            defer a.free(encoded_key);

            var mutation = try google_session.beginMutation(a);
            defer mutation.deinit(a);
            var record = google_session.Record{};
            defer record.deinit(a);
            try record.upsertAccount(a, .{
                .subject = "sub-1",
                .email = "u@example.com",
                .client_id = "cid",
                .refresh_token = "1//refresh-secret",
                .refresh_token_expires_at_s = 1_900_000_000,
                .access_token = "ya29.access",
                .access_token_expires_at_s = 1_900_000_000,
                .dpop_private_key = encoded_key,
                .dpop_nonce = null,
                .granted_scopes = &.{"openid"},
            }, true);
            try mutation.save(a, record);
        }
    }.run;

    // 1. --disconnect: removes Google session, reconciles auth, starts remote revoke, reports failure accurately.
    try saveAccount(alloc);
    // Make deleting gemini-api-key fail even under root by placing a directory at its path
    // after saveAccount creates .fx with private 0o700 permissions.
    try tmp.dir.createDirPath(std.testing.io, ".fx/gemini-api-key");
    var disconnect_app: TestApp = .{};
    defer disconnect_app.deinit();
    disconnect_app.auth.active_source = .google_subscription;
    disconnect_app.auth.logout_changed = true;

    try Runtime(TestApp).logoutGoogleWithOptions(&disconnect_app, (&disconnect_app).agent(), true);
    try std.testing.expect((try google_session.loadActiveAccount(alloc)) == null);
    try std.testing.expectEqual(@as(usize, 1), disconnect_app.auth.google_logout_reconcile_count);
    try std.testing.expectEqual(@as(usize, 1), disconnect_app.auth.remote_revocation_count);
    try std.testing.expect(std.mem.find(u8, disconnect_app.transcript.items, "Could not durably remove saved Gemini API key.") != null);
    try std.testing.expect(std.mem.find(u8, disconnect_app.transcript.items, "The current source is unchanged.") == null);

    // 2. Local /logout google: removes Google session, reconciles auth, reports failure accurately.
    try saveAccount(alloc);
    var local_app: TestApp = .{};
    defer local_app.deinit();
    local_app.auth.active_source = .google_subscription;
    local_app.auth.logout_changed = true;

    try Runtime(TestApp).logoutGoogleWithOptions(&local_app, (&local_app).agent(), false);
    try std.testing.expect((try google_session.loadActiveAccount(alloc)) == null);
    try std.testing.expectEqual(@as(usize, 1), local_app.auth.google_logout_reconcile_count);
    try std.testing.expect(std.mem.find(u8, local_app.transcript.items, "Could not durably remove saved Gemini API key.") != null);
    try std.testing.expect(std.mem.find(u8, local_app.transcript.items, "The current source is unchanged.") == null);
}

test "gemini API key save switches to Google and persists preference despite damaged Google sign-in" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var env = try StartupCredentialTestEnv.install(alloc, &.{
        .{ "HOME", home },
        .{ "FX_DISABLE_KEYCHAIN", "1" },
    });
    defer env.deinit(alloc);

    try gemini_api_key.save(alloc, "AIza-saved-gemini-key");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".fx/google-auth.json",
        .data = "not-valid-google-session",
        .flags = .{ .permissions = .fromMode(0o600) },
    });

    const GeminiSwitchApp = struct {
        alloc: std.mem.Allocator = std.testing.allocator,
        auth: auth_runtime.Runtime = .{},
        provider_selection: provider_runtime.Runtime,
        workspace_root: []const u8,
        main_agent: struct {
            session: struct {
                cancels: usize = 0,

                pub fn invalidateCacheWarming(self: *@This(), _: []const u8, cancel_in_flight: bool) void {
                    if (cancel_in_flight) self.cancels += 1;
                }
            } = .{},
            submission: @import("input_submit_runtime.zig").State = .{},
            stream: struct { active: bool = false } = .{},
            worker: struct {
                fn queuedPromptCount(_: @This()) usize {
                    return 0;
                }
            } = .{},
        } = .{},
        model_cache: struct {
            alloc: std.mem.Allocator,
            models_path: []const u8 = "/models",
            resets: usize = 0,

            fn reset(self: *@This()) void {
                self.resets += 1;
            }

            fn resetForProviderChange(self: *@This()) void {
                self.resets += 1;
            }

            fn adoptOwnedCatalog(
                self: *@This(),
                _: credentials.CatalogAccess,
                catalog: *std.ArrayList(model_catalog.ModelCatalogEntry),
                _: bool,
                _: model_provider.ProviderId,
            ) void {
                model_catalog.freeModelCatalog(self.alloc, catalog);
                catalog.* = .empty;
            }
        },
        shell: struct { render_requests: TestRenderRequests = .{} } = .{},
        transcript: std.ArrayList(u8) = .empty,

        fn deinit(self: *@This()) void {
            self.auth.deinit(self.alloc);
            self.provider_selection.deinit();
            self.transcript.deinit(self.alloc);
        }

        pub fn writeDomainNotice(self: *@This(), notice: types.SemanticNotice, _: bool) !void {
            try self.transcript.appendSlice(self.alloc, notice.body);
            try self.transcript.append(self.alloc, '\n');
        }

        fn flushBeforeBlockingExternalWork(_: *@This()) !void {}

        fn urlOpener(_: *@This()) host.UrlOpener {
            return host.unavailable_url_opener;
        }

        pub fn startModelCacheWarmup(_: *@This()) void {}

        pub fn providerCatalog(self: *@This(), _: model_provider.ProviderId) ?model_catalog.Provider {
            return .{ .context = self, .fetch_fn = fetchCatalog };
        }

        fn fetchCatalog(
            raw: ?*anyopaque,
            a: std.mem.Allocator,
            _: model_catalog.FetchInput,
        ) std.mem.Allocator.Error!model_catalog.ProviderResult {
            _ = raw;
            var entries: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
            errdefer model_catalog.freeModelCatalog(a, &entries);
            try entries.append(a, .{
                .id = try a.dupe(u8, "gemini-4-hydrogen"),
                .model_type = try a.dupe(u8, "language"),
            });
            return .{ .catalog = entries };
        }

        pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }
    };

    var app = GeminiSwitchApp{
        .provider_selection = provider_runtime.Runtime.init(alloc),
        .workspace_root = home,
        .model_cache = .{ .alloc = alloc },
    };
    defer app.deinit();
    try app.provider_selection.replaceSelection(.gateway, "grok-4.7");

    try Runtime(GeminiSwitchApp).applyApiKeySaveResult(&app, app.agent(), .{ .gemini_saved = .{
        .changed = true,
        .switch_provider = true,
    } });
    try std.testing.expectEqual(@as(usize, 1), app.main_agent.session.cancels);
    var waited_ms: usize = 0;
    while (app.auth.provider_preparation) |task| : (waited_ms += 1) {
        if (task.done.load(.acquire)) break;
        if (waited_ms >= 5000) return error.TestProviderPreparationTimedOut;
        io_mod.sleep(std.time.ns_per_ms);
    }
    try Runtime(GeminiSwitchApp).collectProviderPreparationFacts(&app, app.agent());

    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Your saved Google sign-in is damaged.") == null);
    try std.testing.expectEqual(model_provider.ProviderId.google, app.provider_selection.selection().provider);
    try std.testing.expectEqual(@as(?credentials.Source, .gemini_api_key), app.auth.credentialSource());

    var settings = try config_runtime.loadMergedSettings(alloc, home);
    defer settings.deinit(alloc);
    try std.testing.expectEqual(@as(?credentials.Source, .gemini_api_key), settings.credential_source);

    // Even when a valid Google plan session is also present on disk, the next
    // resolve and provider selection keep the remembered `.gemini_api_key` choice.
    const dpop = @import("../auth/dpop.zig");
    const google_session = @import("../auth/google_session.zig");
    const oauth_transport = @import("../auth/oauth_transport.zig");
    const native_secret_store = @import("../hosts/native_secret_store.zig");
    try tmp.dir.deleteFile(std.testing.io, ".fx/google-auth.json");
    {
        const seed: [dpop.seed_bytes]u8 = @splat(0x42);
        const kp = try dpop.keyPairFromSeed(seed);
        const encoded_key = try dpop.encodeSecretKeyAlloc(alloc, kp);
        defer alloc.free(encoded_key);
        const now_s = @divFloor(io_mod.milliTimestamp(), 1000);
        var mutation = try google_session.beginMutation(alloc);
        defer mutation.deinit(alloc);
        var record = google_session.Record{};
        defer record.deinit(alloc);
        try record.upsertAccount(alloc, .{
            .subject = "sub-plan-1",
            .email = "u@example.com",
            .client_id = "cid",
            .refresh_token = "1//refresh-secret",
            .refresh_token_expires_at_s = now_s + 86_400,
            .access_token = "ya29.plan-access",
            .access_token_expires_at_s = now_s + 3_600,
            .dpop_private_key = encoded_key,
            .dpop_nonce = null,
            .granted_scopes = &.{"openid"},
        }, true);
        try mutation.save(alloc, record);
    }

    var resolved = try credentials.resolveForProvider(
        alloc,
        oauth_transport.unavailable_provider,
        native_secret_store.provider,
        .stored,
        .google,
        settings.credential_source,
    );
    defer if (resolved.credential) |*cred| cred.deinit(alloc);
    try std.testing.expect(resolved.credential != null);
    try std.testing.expectEqual(credentials.Source.gemini_api_key, resolved.credential.?.source);
    try std.testing.expectEqualStrings("AIza-saved-gemini-key", resolved.credential.?.token);

    var app2 = GeminiSwitchApp{
        .provider_selection = provider_runtime.Runtime.init(alloc),
        .workspace_root = home,
        .model_cache = .{ .alloc = alloc },
    };
    defer app2.deinit();
    try app2.provider_selection.replaceSelection(.gateway, "grok-4.7");
    try Runtime(GeminiSwitchApp).applyApiKeySaveResult(&app2, app2.agent(), .{ .gemini_saved = .{
        .changed = true,
        .switch_provider = true,
    } });
    var waited2_ms: usize = 0;
    while (app2.auth.provider_preparation) |task| : (waited2_ms += 1) {
        if (task.done.load(.acquire)) break;
        if (waited2_ms >= 5000) return error.TestProviderPreparationTimedOut;
        io_mod.sleep(std.time.ns_per_ms);
    }
    try Runtime(GeminiSwitchApp).collectProviderPreparationFacts(&app2, app2.agent());
    try std.testing.expectEqual(model_provider.ProviderId.google, app2.provider_selection.selection().provider);
    try std.testing.expectEqual(@as(?credentials.Source, .gemini_api_key), app2.auth.credentialSource());
}

const configured_switch_settings =
    "{\"provider\":\"gateway\",\"providers\":{" ++
    "\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://127.0.0.1:1/v1\",\"auth\":{\"type\":\"none\"},\"model_metadata\":{\"local-model\":{}}}," ++
    "\"vault\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://127.0.0.1:1/v1\",\"auth\":{\"type\":\"bearer\",\"env\":\"FX_TEST_VAULT_TOKEN\"},\"model_metadata\":{\"vault-model\":{}}}}," ++
    "\"models\":{\"local\":\"local-model\"}}";

/// Runs the switch path with the real auth runtime, so credentials, settings,
/// and the prompt hold behave as they do in the app.
const ConfiguredSwitchApp = struct {
    alloc: std.mem.Allocator,
    workspace_root: []const u8,
    auth: auth_runtime.Runtime = .{},
    provider_selection: provider_runtime.Runtime,
    main_agent: struct {
        session: FakeWarmingSession = .{},
        submission: @import("input_submit_runtime.zig").State = .{},
        stream: struct { active: bool = false } = .{},
        worker: struct {
            queued: usize = 0,

            fn queuedPromptCount(self: @This()) usize {
                return self.queued;
            }
        } = .{},
    } = .{},
    model_cache: struct {
        models_path: []const u8 = "/models",
        resets: usize = 0,

        fn reset(self: *@This()) void {
            self.resets += 1;
        }

        fn resetForProviderChange(self: *@This()) void {
            self.resets += 1;
        }

        /// Leaves the catalog with its caller, which frees it.
        fn adoptOwnedCatalog(_: *@This(), _: credentials.CatalogAccess, _: *std.ArrayList(model_catalog.ModelCatalogEntry), _: bool, _: anytype) void {}
    } = .{},
    shell: struct { render_requests: TestRenderRequests = .{} } = .{},
    transcript: std.ArrayList(u8) = .empty,
    prompt_retries: usize = 0,
    prompt_resumes: usize = 0,

    fn deinit(self: *ConfiguredSwitchApp) void {
        self.auth.deinit(self.alloc);
        self.provider_selection.deinit();
        self.transcript.deinit(self.alloc);
    }

    pub fn writeDomainNotice(self: *ConfiguredSwitchApp, notice: types.SemanticNotice, _: bool) !void {
        try self.transcript.appendSlice(self.alloc, notice.body);
        try self.transcript.append(self.alloc, '\n');
    }

    fn flushBeforeBlockingExternalWork(_: *ConfiguredSwitchApp) !void {}

    fn urlOpener(_: *ConfiguredSwitchApp) host.UrlOpener {
        return host.unavailable_url_opener;
    }

    pub fn startModelCacheWarmup(_: *ConfiguredSwitchApp) void {}

    pub fn providerCatalog(_: *ConfiguredSwitchApp, _: model_provider.ProviderId) ?model_catalog.Provider {
        return null;
    }

    pub fn requestPromptRetryAfterAuth(self: *ConfiguredSwitchApp, _: anytype) void {
        self.prompt_retries += 1;
    }

    pub fn resumePromptAfterAuth(self: *ConfiguredSwitchApp, _: anytype) !void {
        self.prompt_resumes += 1;
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

/// Writes the shared settings into a fresh home and loads the connections
/// from it. The caller owns `home` and frees it.
fn openConfiguredSwitchApp(
    alloc: std.mem.Allocator,
    tmp: *std.testing.TmpDir,
    home: []const u8,
) !ConfiguredSwitchApp {
    return openConfiguredSwitchAppWith(alloc, tmp, home, configured_switch_settings);
}

/// `openConfiguredSwitchApp` with its own `settings`.
fn openConfiguredSwitchAppWith(
    alloc: std.mem.Allocator,
    tmp: *std.testing.TmpDir,
    home: []const u8,
    settings: []const u8,
) !ConfiguredSwitchApp {
    try tmp.dir.createDirPath(std.testing.io, ".fx");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".fx/settings.json",
        .data = settings,
        .flags = .{ .permissions = .fromMode(0o600) },
    });
    var app = ConfiguredSwitchApp{
        .alloc = alloc,
        .workspace_root = home,
        .provider_selection = .init(alloc),
    };
    errdefer app.deinit();
    app.provider_selection.definitions = try config_runtime.loadConfiguredProviders(alloc);
    try app.provider_selection.replaceSelection(.gateway, "openai/gpt-5");
    return app;
}

fn bindConfiguredTest(app: *ConfiguredSwitchApp, name: []const u8) !model_provider.ProviderId {
    return try model_provider.parse(name).?.bind(app.provider_selection.definitions);
}

test "a configured switch with a gateway credential leaves the configured credential active" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var env = try StartupCredentialTestEnv.install(alloc, &.{
        .{ "HOME", home },
        .{ "AI_GATEWAY_API_KEY", "gateway-test-key" },
    });
    defer env.deinit(alloc);
    var app = try openConfiguredSwitchApp(alloc, &tmp, home);
    defer app.deinit();

    _ = try app.auth.selectForProvider(alloc, .gateway, null);
    try std.testing.expectEqual(@as(?credentials.Source, .ai_gateway_api_key), app.auth.credentialSource());

    const local = try bindConfiguredTest(&app, "local");
    try Runtime(ConfiguredSwitchApp).applyPickerChoice(&app, app.agent(), .{ .provider = local });

    try std.testing.expectEqual(@as(?credentials.Source, .configured), app.auth.credentialSource());
    try std.testing.expect(app.provider_selection.selection().provider.eql(local));
    try std.testing.expectEqualStrings("local-model", app.provider_selection.selection().model);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Switched to local with local-model.") != null);
}

test "every provider, credential, team, and sign-in choice advances the provider choice generation" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var env = try StartupCredentialTestEnv.install(alloc, &.{
        .{ "HOME", home },
        .{ "FX_DISABLE_KEYCHAIN", "1" },
        .{ "AI_GATEWAY_API_KEY", "gateway-test-key" },
        .{ "FX_NO_OPEN_BROWSER", "1" },
    });
    defer env.deinit(alloc);
    var app = try openConfiguredSwitchApp(alloc, &tmp, home);
    defer app.deinit();
    const rt = Runtime(ConfiguredSwitchApp);
    const local = try bindConfiguredTest(&app, "local");

    // A key save started before any of these only stores its key
    // (`auth_runtime.Runtime.takeApiKeySaveResult`).
    const Choice = enum { provider, same_provider, source, team, team_apply, gateway_sign_in, google_sign_in, fx_sign_in, chatgpt_sign_in, grok_sign_in };
    var missed: usize = 0;
    for (std.enums.values(Choice)) |choice| {
        const before = app.provider_selection.choice_generation;
        switch (choice) {
            .provider, .same_provider => try rt.applyPickerChoice(&app, app.agent(), .{ .provider = local }),
            .source => _ = try rt.applySourceChoice(&app, app.agent(), .ai_gateway_api_key),
            .team => _ = try rt.chooseTeam(&app, app.agent(), 0),
            .team_apply => _ = try rt.applyTeamChoice(&app, app.agent(), 0),
            .gateway_sign_in => try rt.beginSignInForProviderPicker(&app, app.agent()),
            .google_sign_in => try rt.beginGoogleSignInForProviderPicker(&app, app.agent()),
            // The sign-ins a failed request opens.
            .fx_sign_in => _ = try rt.beginSignIn(&app, app.agent(), false),
            .chatgpt_sign_in => _ = try rt.beginChatGptSignIn(&app, app.agent()),
            .grok_sign_in => _ = try rt.beginGrokSignIn(&app, app.agent()),
        }
        if (app.provider_selection.choice_generation == before) {
            std.debug.print("choice {t} left the generation at {d}\n", .{ choice, before });
            missed += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), missed);
    // The pick of the provider already in use is refused with a notice, and still counts.
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Already using local.") != null);
}

test "a key save's context follows the routing the agent runs on, not a model fx picks on its own" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var env = try StartupCredentialTestEnv.install(alloc, &.{
        .{ "HOME", home },
        .{ "FX_DISABLE_KEYCHAIN", "1" },
        .{ "AI_GATEWAY_API_KEY", "gateway-test-key" },
    });
    defer env.deinit(alloc);
    var app = try openConfiguredSwitchApp(alloc, &tmp, home);
    defer app.deinit();
    const rt = Runtime(ConfiguredSwitchApp);
    const local = try bindConfiguredTest(&app, "local");
    _ = try app.auth.selectForProvider(alloc, .gateway, null);
    const asked = rt.keySaveContext(&app, app.agent()).?;

    // Token Pass's start model changes no routing.
    try app.provider_selection.replaceModel("deepseek/deepseek-v4.1-flash");
    try std.testing.expectEqual(asked, rt.keySaveContext(&app, app.agent()).?);

    // A resumed session moves the agent to its own provider.
    try app.provider_selection.replaceSelection(local, "local-model");
    try std.testing.expect(!std.meta.eql(asked, rt.keySaveContext(&app, app.agent()).?));
    try app.provider_selection.replaceSelection(.gateway, "openai/gpt-5");
    try std.testing.expectEqual(asked, rt.keySaveContext(&app, app.agent()).?);

    // A sign-out or another credential changes what the gateway gets.
    var other: credentials.Credential = .{ .token = try alloc.dupe(u8, "other-test-key"), .source = .stored_key };
    _ = app.auth.adoptCredential(alloc, &other);
    other.deinit(alloc);
    try std.testing.expect(!std.meta.eql(asked, rt.keySaveContext(&app, app.agent()).?));
}

test "a key save that a newer choice replaced keeps the provider, credential, and preferences, and says so" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var env = try StartupCredentialTestEnv.install(alloc, &.{
        .{ "HOME", home },
        .{ "FX_DISABLE_KEYCHAIN", "1" },
    });
    defer env.deinit(alloc);
    var app = try openConfiguredSwitchApp(alloc, &tmp, home);
    defer app.deinit();
    const rt = Runtime(ConfiguredSwitchApp);
    const local = try bindConfiguredTest(&app, "local");
    try rt.applyPickerChoice(&app, app.agent(), .{ .provider = local });
    const source_before = app.auth.credentialSource();
    const resets_before = app.model_cache.resets;
    // The test app has no Gateway catalog, so a switch to it says so.
    const switch_attempt = "The target provider catalog is unavailable.";

    try rt.applyApiKeySaveResult(&app, app.agent(), .{ .saved = .{ .adopted = false } });
    try rt.applyApiKeySaveResult(&app, app.agent(), .{ .gemini_saved = .{ .adopted = false } });

    try std.testing.expect(app.provider_selection.selection().provider.eql(local));
    try std.testing.expectEqual(source_before, app.auth.credentialSource());
    try std.testing.expectEqual(resets_before, app.model_cache.resets);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, switch_attempt) == null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "made it active") == null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Saved the API key to profile file. Your later choice stays in use.") != null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Saved the Gemini API key to") != null);
    var settings = try config_runtime.loadMergedSettings(alloc, home);
    defer settings.deinit(alloc);
    try std.testing.expectEqual(@as(?credentials.Source, null), settings.credential_source);

    // A save no newer choice replaced still switches.
    try rt.applyApiKeySaveResult(&app, app.agent(), .{ .saved = .{ .changed = true, .switch_provider = true } });
    try std.testing.expect(std.mem.find(u8, app.transcript.items, switch_attempt) != null);
}

test "a configured switch draws escapes in the model id as text" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var env = try StartupCredentialTestEnv.install(alloc, &.{.{ "HOME", home }});
    defer env.deinit(alloc);
    // The connection's model is the person's own text. Settings refuse C0
    // controls in it, but not U+009B, which some terminals read as the
    // start of a color sequence.
    var app = try openConfiguredSwitchAppWith(alloc, &tmp, home, "{\"provider\":\"gateway\",\"providers\":{" ++
        "\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://127.0.0.1:1/v1\",\"auth\":{\"type\":\"none\"},\"model_metadata\":{\"acme\\u009b31mred\":{}}}}," ++
        "\"models\":{\"local\":\"acme\\u009b31mred\"}}");
    defer app.deinit();

    const local = try bindConfiguredTest(&app, "local");
    try Runtime(ConfiguredSwitchApp).applyPickerChoice(&app, app.agent(), .{ .provider = local });

    try std.testing.expectEqualStrings("acme\u{9b}31mred", app.provider_selection.selection().model);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Switched to local with acme\\u{009b}31mred.") != null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "\u{9b}") == null);
}

test "a configured switch while a provider preparation is pending is refused and changes nothing" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var env = try StartupCredentialTestEnv.install(alloc, &.{.{ "HOME", home }});
    defer env.deinit(alloc);
    var app = try openConfiguredSwitchApp(alloc, &tmp, home);
    defer app.deinit();
    const settings_before = try tmp.dir.readFileAlloc(std.testing.io, ".fx/settings.json", alloc, .limited(1 << 16));
    defer alloc.free(settings_before);

    try app.auth.beginProviderPreparation(alloc, .{
        .intent = .{ .provider = .{ .target = .gateway, .allow_login = false, .origin = .manual, .fallback = null } },
        .catalog_provider = .{ .fetch_fn = emptyConfiguredSwitchCatalog },
        .models_path = "/models",
    });
    defer {
        _ = app.auth.cancelProviderPreparation();
        app.auth.stopProviderPreparation();
    }

    const local = try bindConfiguredTest(&app, "local");
    try Runtime(ConfiguredSwitchApp).applyPickerChoice(&app, app.agent(), .{ .provider = local });

    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Provider preparation is still in progress. ctrl+c cancels.") != null);
    try std.testing.expect(app.provider_selection.selection().provider.eql(.gateway));
    const settings_after = try tmp.dir.readFileAlloc(std.testing.io, ".fx/settings.json", alloc, .limited(1 << 16));
    defer alloc.free(settings_after);
    try std.testing.expectEqualStrings(settings_before, settings_after);
}

test "a provider preparation that finishes waits for active and queued work" {
    const alloc = std.testing.allocator;
    const Work = enum { none, queued, active_turn };
    for (std.enums.values(Work)) |work| {
        errdefer std.debug.print("work={t}\n", .{work});
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(home);
        var env = try StartupCredentialTestEnv.install(alloc, &.{ .{ "HOME", home }, .{ "FX_DISABLE_KEYCHAIN", "1" } });
        defer env.deinit(alloc);
        var app = try openConfiguredSwitchApp(alloc, &tmp, home);
        defer app.deinit();
        try app.provider_selection.replaceSelection(.codex, "codex-mini");
        switch (work) {
            .none => {},
            .queued => app.main_agent.worker.queued = 1,
            .active_turn => app.main_agent.stream.active = true,
        }
        const busy = work != .none;

        var catalog: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
        try catalog.append(alloc, .{ .id = try alloc.dupe(u8, "openai/gpt-5"), .model_type = try alloc.dupe(u8, "language") });
        var task: auth_runtime.ProviderPreparation = .{
            .alloc = alloc,
            .input = .{
                .intent = .{ .provider = .{ .target = .gateway, .allow_login = false, .origin = .manual } },
                .catalog_provider = .{ .fetch_fn = emptyConfiguredSwitchCatalog },
                .models_path = "/models",
            },
            .transport = @import("../auth/oauth_transport.zig").unavailable_provider,
            .secret_store = host.unavailable_secret_store,
            .host_managed = false,
            .credential = .{ .token = try alloc.dupe(u8, "gateway-test-key"), .source = .ai_gateway_api_key },
            .catalog = .{ .catalog = catalog },
        };
        defer if (task.credential) |*credential| credential.deinit(alloc);
        defer if (task.catalog) |*result| switch (result.*) {
            .catalog => |*entries| model_catalog.freeModelCatalog(alloc, entries),
            .failure => {},
        };

        const applied = try Runtime(ConfiguredSwitchApp).finishProviderSwitch(&app, app.agent(), &task);

        try std.testing.expectEqual(!busy, applied);
        try std.testing.expectEqual(busy, std.mem.find(u8, app.transcript.items, provider_busy_message) != null);
        try std.testing.expectEqual(busy, app.provider_selection.selection().provider.eql(.codex));
    }
}

test "a provider preparation that fails names the provider fx still uses" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var env = try StartupCredentialTestEnv.install(alloc, &.{ .{ "HOME", home }, .{ "FX_DISABLE_KEYCHAIN", "1" } });
    defer env.deinit(alloc);
    var app = try openConfiguredSwitchApp(alloc, &tmp, home);
    defer app.deinit();
    try app.provider_selection.replaceSelection(.codex, "codex-mini");
    var task: auth_runtime.ProviderPreparation = .{
        .alloc = alloc,
        .input = .{
            .intent = .{ .provider = .{ .target = .gateway, .allow_login = false, .origin = .manual } },
            .catalog_provider = .{ .fetch_fn = emptyConfiguredSwitchCatalog },
            .models_path = "/models",
        },
        .transport = @import("../auth/oauth_transport.zig").unavailable_provider,
        .secret_store = host.unavailable_secret_store,
        .host_managed = false,
        .failure = error.CredentialStorageUnavailable,
    };

    try std.testing.expect(!try Runtime(ConfiguredSwitchApp).finishProviderSwitch(&app, app.agent(), &task));

    const reason = try auth_runtime.preparationFailureText(alloc, .gateway, error.CredentialStorageUnavailable);
    defer alloc.free(reason);
    const want = try alloc.print("{s} Still using Codex subscription.\n", .{reason});
    defer alloc.free(want);
    try std.testing.expectEqualStrings(want, app.transcript.items);
    try std.testing.expect(app.provider_selection.selection().provider.eql(.codex));
}

test "a team choice that would switch the provider but gets no answer keeps the team and names the provider" {
    const alloc = std.testing.allocator;
    const Case = struct { status: u16, want: []const u8 };
    for ([_]Case{
        .{ .status = 503, .want = "AI Gateway did not answer for Vercel Labs (HTTP 503), so fx did not switch to AI Gateway. Try again in a moment. The current team is unchanged. Still using Codex subscription.\n" },
        .{ .status = 0, .want = "fx could not reach AI Gateway to check Vercel Labs, so it did not switch to AI Gateway. Check your network connection or firewall. The current team is unchanged. Still using Codex subscription.\n" },
    }) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(home);
        var env = try StartupCredentialTestEnv.install(alloc, &.{ .{ "HOME", home }, .{ "FX_DISABLE_KEYCHAIN", "1" } });
        defer env.deinit(alloc);
        var app = try openConfiguredSwitchApp(alloc, &tmp, home);
        defer app.deinit();
        try app.provider_selection.replaceSelection(.codex, "codex-mini");
        try adoptLabsTeamList(alloc, &app.auth);

        try std.testing.expect(!try Runtime(ConfiguredSwitchApp).finishTeamChoice(&app, app.agent(), 0, .{ .accepted = .{ .unanswered_status = case.status } }, null, true, false));

        try std.testing.expectEqualStrings(case.want, app.transcript.items);
        try std.testing.expect(app.provider_selection.selection().provider.eql(.codex));
    }
}

/// Loads a team list of one team, Vercel Labs, into `auth`, which then owns it.
fn adoptLabsTeamList(alloc: std.mem.Allocator, auth: *auth_runtime.Runtime) !void {
    const id = try alloc.dupe(u8, "team_labs");
    errdefer alloc.free(id);
    const slug = try alloc.dupe(u8, "vercel-labs");
    errdefer alloc.free(slug);
    const name = try alloc.dupe(u8, "Vercel Labs");
    errdefer alloc.free(name);
    var selection: login_flow.TeamSelection = .{};
    try selection.teams.append(alloc, .{ .id = id, .slug = slug, .name = name });
    auth.adoptTeamSelection(alloc, &selection);
}

fn emptyConfiguredSwitchCatalog(
    _: ?*anyopaque,
    _: std.mem.Allocator,
    _: model_catalog.FetchInput,
) std.mem.Allocator.Error!model_catalog.ProviderResult {
    return .{ .catalog = .empty };
}

test "a configured switch with queued prompts is refused as busy and changes nothing" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var env = try StartupCredentialTestEnv.install(alloc, &.{.{ "HOME", home }});
    defer env.deinit(alloc);
    var app = try openConfiguredSwitchApp(alloc, &tmp, home);
    defer app.deinit();
    app.main_agent.worker.queued = 1;

    const local = try bindConfiguredTest(&app, "local");
    try Runtime(ConfiguredSwitchApp).applyPickerChoice(&app, app.agent(), .{ .provider = local });

    try std.testing.expect(std.mem.find(u8, app.transcript.items, provider_busy_message) != null);
    try std.testing.expect(app.provider_selection.selection().provider.eql(.gateway));
    try std.testing.expectEqual(@as(usize, 0), app.model_cache.resets);
}

test "a prompt held for sign-in is retried and resumed after a configured switch" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var env = try StartupCredentialTestEnv.install(alloc, &.{.{ "HOME", home }});
    defer env.deinit(alloc);
    var app = try openConfiguredSwitchApp(alloc, &tmp, home);
    defer app.deinit();
    app.main_agent.submission.pending = .{ .draft = .{ .turn_id = 9, .prompt = &.{}, .images = &.{}, .skill_display_spans = &.{} } };
    app.main_agent.submission.pending.?.phase = .awaiting_auth;

    const local = try bindConfiguredTest(&app, "local");
    try Runtime(ConfiguredSwitchApp).applyPickerChoice(&app, app.agent(), .{ .provider = local });

    try std.testing.expectEqual(@as(usize, 1), app.prompt_retries);
    try std.testing.expectEqual(@as(usize, 1), app.prompt_resumes);
}

test "a configured connection whose bearer variable is unset is refused and changes nothing" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var env = try StartupCredentialTestEnv.install(alloc, &.{
        .{ "HOME", home },
        .{ "AI_GATEWAY_API_KEY", "gateway-test-key" },
    });
    defer env.deinit(alloc);
    var app = try openConfiguredSwitchApp(alloc, &tmp, home);
    defer app.deinit();
    _ = try app.auth.selectForProvider(alloc, .gateway, null);
    const settings_before = try tmp.dir.readFileAlloc(std.testing.io, ".fx/settings.json", alloc, .limited(1 << 16));
    defer alloc.free(settings_before);

    const vault = try bindConfiguredTest(&app, "vault");
    try Runtime(ConfiguredSwitchApp).applyPickerChoice(&app, app.agent(), .{ .provider = vault });

    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Configured provider authentication is unavailable. Check the connection's auth in ~/.fx/settings.json. Still using Vercel AI Gateway.") != null);
    try std.testing.expect(app.provider_selection.selection().provider.eql(.gateway));
    try std.testing.expectEqual(@as(?credentials.Source, .ai_gateway_api_key), app.auth.credentialSource());
    const settings_after = try tmp.dir.readFileAlloc(std.testing.io, ".fx/settings.json", alloc, .limited(1 << 16));
    defer alloc.free(settings_after);
    try std.testing.expectEqualStrings(settings_before, settings_after);
}

const configured_switch_settings_local_moved =
    "{\"provider\":\"gateway\",\"providers\":{" ++
    "\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://127.0.0.1:2/v1\",\"auth\":{\"type\":\"none\"},\"model_metadata\":{\"local-model\":{}}}," ++
    "\"vault\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://127.0.0.1:1/v1\",\"auth\":{\"type\":\"bearer\",\"env\":\"FX_TEST_VAULT_TOKEN\"},\"model_metadata\":{\"vault-model\":{}}}}," ++
    "\"models\":{\"local\":\"local-model\"}}";

const configured_switch_settings_local_removed = "{\"provider\":\"gateway\",\"providers\":{},\"models\":{}}";

test "a configured switch after the connection's base_url changed on disk names the change and keeps the provider" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var env = try StartupCredentialTestEnv.install(alloc, &.{.{ "HOME", home }});
    defer env.deinit(alloc);
    var app = try openConfiguredSwitchApp(alloc, &tmp, home);
    defer app.deinit();
    const local = try bindConfiguredTest(&app, "local");

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".fx/settings.json",
        .data = configured_switch_settings_local_moved,
        .flags = .{ .permissions = .fromMode(0o600) },
    });
    try Runtime(ConfiguredSwitchApp).applyPickerChoice(&app, app.agent(), .{ .provider = local });

    try std.testing.expect(std.mem.find(u8, app.transcript.items, "local: This custom connection changed in") != null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "after fx started") != null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "session was saved") == null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "temporarily unavailable") == null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Still using Vercel AI Gateway.") != null);
    try std.testing.expect(app.provider_selection.selection().provider.eql(.gateway));
}

test "a configured switch after the connection was removed from settings names the removal and keeps the provider" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var env = try StartupCredentialTestEnv.install(alloc, &.{.{ "HOME", home }});
    defer env.deinit(alloc);
    var app = try openConfiguredSwitchApp(alloc, &tmp, home);
    defer app.deinit();
    const local = try bindConfiguredTest(&app, "local");

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".fx/settings.json",
        .data = configured_switch_settings_local_removed,
        .flags = .{ .permissions = .fromMode(0o600) },
    });
    try Runtime(ConfiguredSwitchApp).applyPickerChoice(&app, app.agent(), .{ .provider = local });

    try std.testing.expect(std.mem.find(u8, app.transcript.items, "local: This custom connection is no longer in") != null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Restart fx") != null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "start a new session") == null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "temporarily unavailable") == null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "Still using Vercel AI Gateway.") != null);
    try std.testing.expect(app.provider_selection.selection().provider.eql(.gateway));
}

test "credentialCheckHolds rejects source, account, and team drift when expected values are set" {
    const base: HeldCredential = .{
        .source = .fx_login,
        .account_id = "acct_alpha",
        .team_id = "team_alpha",
        .expected_source_name = "fx_login",
        .expected_account_id = "acct_alpha",
        .expected_team_id = "team_alpha",
    };
    try std.testing.expect(credentialCheckHolds(.gateway, base, .on_screen));
    try std.testing.expect(credentialCheckHolds(.gateway, base, .off_screen));

    var drifted_source = base;
    drifted_source.source = .ai_gateway_api_key;
    try std.testing.expect(!credentialCheckHolds(.gateway, drifted_source, .on_screen));

    var drifted_account = base;
    drifted_account.account_id = "acct_beta";
    try std.testing.expect(!credentialCheckHolds(.gateway, drifted_account, .on_screen));

    var missing_account = base;
    missing_account.account_id = null;
    try std.testing.expect(!credentialCheckHolds(.gateway, missing_account, .on_screen));

    var drifted_team = base;
    drifted_team.team_id = "team_beta";
    try std.testing.expect(!credentialCheckHolds(.gateway, drifted_team, .on_screen));

    var missing_team = base;
    missing_team.team_id = null;
    try std.testing.expect(!credentialCheckHolds(.gateway, missing_team, .on_screen));
}

test "gateway logout stays allowed while streaming or busy while non-gateway logout refuses" {
    const LogoutAgent = struct {
        session: FakeWarmingSession = .{},
        submission: @import("input_submit_runtime.zig").State = .{},
        stream: struct { active: bool = false } = .{},
        worker: struct {
            queued_prompts: usize = 0,
            try_hold_turn_start: bool = true,
            hold_releases: usize = 0,

            pub fn queuedPromptCount(self: @This()) usize {
                return self.queued_prompts;
            }

            pub fn tryHoldTurnStart(self: @This()) bool {
                return self.try_hold_turn_start;
            }

            pub fn releaseTurnStartHold(self: *@This()) void {
                self.hold_releases += 1;
            }
        } = .{},
    };
    const LogoutChild = struct {
        agent: LogoutAgent = .{},
    };
    const LogoutProviderApp = struct {
        alloc: std.mem.Allocator = std.testing.allocator,
        selected_provider: model_provider.ProviderId = .gateway,
        selected_model: std.ArrayList(u8) = .empty,
        main_agent: LogoutAgent = .{},
        child_agents: std.ArrayList(*LogoutChild) = .empty,
        auth: TestAuth = .{},
        model_cache: TestModelCache = .{},
        transcript: std.ArrayList(u8) = .empty,
        shell: struct { render_requests: TestRenderRequests = .{} } = .{},

        fn deinit(self: *@This()) void {
            self.selected_model.deinit(self.alloc);
            self.child_agents.deinit(self.alloc);
            self.transcript.deinit(self.alloc);
        }

        pub fn writeDomainNotice(self: *@This(), notice: types.SemanticNotice, _: bool) !void {
            try self.transcript.appendSlice(self.alloc, notice.body);
            try self.transcript.append(self.alloc, '\n');
        }

        fn flushBeforeBlockingExternalWork(_: *@This()) !void {}
    };

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const env = try StartupCredentialTestEnv.install(alloc, &.{ .{ "HOME", home }, .{ "FX_DISABLE_KEYCHAIN", "1" } });
    defer env.deinit(alloc);

    const R = Runtime(LogoutProviderApp);
    // Active stream on gateway allows gateway logout and cancels cache warmers without holding turn start.
    {
        var app: LogoutProviderApp = .{};
        defer app.deinit();
        app.main_agent.stream.active = true;
        app.auth.logout_changed = true;
        try R.runLogoutCommand(&app, &app.main_agent, "vercel");
        try std.testing.expect(std.mem.find(u8, app.transcript.items, sign_out_busy_message) == null);
        try std.testing.expectEqual(@as(usize, 1), app.auth.logout_reconcile_count);
        try std.testing.expectEqual(@as(usize, 1), app.main_agent.session.cancels);
        try std.testing.expectEqual(@as(usize, 0), app.main_agent.worker.hold_releases);
    }
    // Failed tryHoldTurnStart does not block gateway logout.
    {
        var app: LogoutProviderApp = .{};
        defer app.deinit();
        app.main_agent.worker.try_hold_turn_start = false;
        try R.runLogoutCommand(&app, &app.main_agent, "vercel");
        try std.testing.expect(std.mem.find(u8, app.transcript.items, sign_out_busy_message) == null);
        try std.testing.expectEqual(@as(usize, 1), app.auth.logout_reconcile_count);
        try std.testing.expectEqual(@as(usize, 0), app.main_agent.worker.hold_releases);
    }
    // Active child agent on gateway does not block gateway logout and still has its cache warmer cancelled.
    {
        var app: LogoutProviderApp = .{};
        defer app.deinit();
        var child: LogoutChild = .{ .agent = .{ .stream = .{ .active = true } } };
        try app.child_agents.append(alloc, &child);
        app.auth.logout_changed = true;
        try R.runLogoutCommand(&app, &app.main_agent, "vercel");
        try std.testing.expect(std.mem.find(u8, app.transcript.items, sign_out_busy_message) == null);
        try std.testing.expectEqual(@as(usize, 1), app.auth.logout_reconcile_count);
        try std.testing.expectEqual(@as(usize, 1), app.main_agent.session.cancels);
        try std.testing.expectEqual(@as(usize, 1), child.agent.session.cancels);
        try std.testing.expectEqual(@as(usize, 0), app.main_agent.worker.hold_releases);
    }
    // Active stream on gateway still allows logging out of a different provider.
    {
        var app: LogoutProviderApp = .{};
        defer app.deinit();
        app.main_agent.stream.active = true;
        try R.runLogoutCommand(&app, &app.main_agent, "codex");
        try std.testing.expect(std.mem.find(u8, app.transcript.items, sign_out_busy_message) == null);
        try std.testing.expectEqual(@as(usize, 0), app.main_agent.worker.hold_releases);
    }
    // Non-gateway providers still refuse when active, unable to hold turn start, or busy on another agent.
    const Case = struct { provider: model_provider.ProviderId, target: []const u8 };
    for ([_]Case{
        .{ .provider = .codex, .target = "codex" },
        .{ .provider = .google, .target = "google" },
        .{ .provider = .grok, .target = "grok" },
    }) |case| {
        {
            var app: LogoutProviderApp = .{ .selected_provider = case.provider };
            defer app.deinit();
            app.main_agent.stream.active = true;
            try R.runLogoutCommand(&app, &app.main_agent, case.target);
            try std.testing.expect(std.mem.find(u8, app.transcript.items, sign_out_busy_message) != null);
            try std.testing.expectEqual(@as(usize, 0), app.main_agent.worker.hold_releases);
        }
        {
            var app: LogoutProviderApp = .{ .selected_provider = case.provider };
            defer app.deinit();
            app.main_agent.worker.try_hold_turn_start = false;
            try R.runLogoutCommand(&app, &app.main_agent, case.target);
            try std.testing.expect(std.mem.find(u8, app.transcript.items, sign_out_busy_message) != null);
            try std.testing.expectEqual(@as(usize, 0), app.main_agent.worker.hold_releases);
        }
        {
            var app: LogoutProviderApp = .{ .selected_provider = case.provider };
            defer app.deinit();
            var child: LogoutChild = .{ .agent = .{ .stream = .{ .active = true } } };
            try app.child_agents.append(alloc, &child);
            try R.runLogoutCommand(&app, &app.main_agent, case.target);
            try std.testing.expect(std.mem.find(u8, app.transcript.items, sign_out_busy_message) != null);
            try std.testing.expectEqual(@as(usize, 0), app.main_agent.worker.hold_releases);
        }
    }
}

test "gateway logout cancels an idle parked awaiting_auth prompt without blocking on turn-start hold" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const env = try StartupCredentialTestEnv.install(alloc, &.{ .{ "HOME", home }, .{ "FX_DISABLE_KEYCHAIN", "1" } });
    defer env.deinit(alloc);

    const R = Runtime(TestApp);
    // Parked awaiting_auth prompt on an idle gateway agent is still cancelled on logout without taking the hold.
    {
        var app: TestApp = .{ .release_hold_on_retry_cancel = true };
        defer app.deinit();
        app.main_agent.worker.try_hold_turn_start = false;
        app.main_agent.submission.pending = .{ .draft = .{ .turn_id = 1, .prompt = &.{}, .images = &.{}, .skill_display_spans = &.{} } };
        defer app.main_agent.submission.pending = null;
        app.main_agent.submission.pending.?.phase = .awaiting_auth;
        app.main_agent.submission.retry_after_auth = true;

        try R.runLogoutCommand(&app, (&app).agent(), "vercel");
        try std.testing.expectEqual(@as(usize, 1), app.retry_cancel_count);
        try std.testing.expect(app.main_agent.submission.pending == null);
        try std.testing.expect(!app.main_agent.submission.retry_after_auth);
        try std.testing.expect(std.mem.find(u8, app.transcript.items, sign_out_busy_message) == null);
        try std.testing.expectEqual(@as(usize, 0), app.main_agent.worker.hold_releases);
    }
    // Active streaming leaves the parked awaiting_auth prompt intact while still allowing gateway logout.
    {
        var app: TestApp = .{ .release_hold_on_retry_cancel = true };
        defer app.deinit();
        app.main_agent.stream.active = true;
        app.main_agent.worker.try_hold_turn_start = false;
        app.main_agent.submission.pending = .{ .draft = .{ .turn_id = 1, .prompt = &.{}, .images = &.{}, .skill_display_spans = &.{} } };
        defer app.main_agent.submission.pending = null;
        app.main_agent.submission.pending.?.phase = .awaiting_auth;

        try R.runLogoutCommand(&app, (&app).agent(), "vercel");
        try std.testing.expectEqual(@as(usize, 0), app.retry_cancel_count);
        try std.testing.expect(app.main_agent.submission.pending != null);
        try std.testing.expect(std.mem.find(u8, app.transcript.items, sign_out_busy_message) == null);
        try std.testing.expectEqual(@as(usize, 0), app.main_agent.worker.hold_releases);
    }
    // Non-awaiting_auth failed turn-start hold leaves retry intact and does not block gateway logout.
    {
        var app: TestApp = .{ .release_hold_on_retry_cancel = true };
        defer app.deinit();
        app.main_agent.worker.try_hold_turn_start = false;
        app.main_agent.submission.pending = .{ .draft = .{ .turn_id = 1, .prompt = &.{}, .images = &.{}, .skill_display_spans = &.{} } };
        defer app.main_agent.submission.pending = null;
        app.main_agent.submission.pending.?.phase = .adopted;

        try R.runLogoutCommand(&app, (&app).agent(), "vercel");
        try std.testing.expectEqual(@as(usize, 0), app.retry_cancel_count);
        try std.testing.expect(app.main_agent.submission.pending != null);
        try std.testing.expect(std.mem.find(u8, app.transcript.items, sign_out_busy_message) == null);
        try std.testing.expectEqual(@as(usize, 0), app.main_agent.worker.hold_releases);
    }
}

test "applyTeamChoice skips catalog validation fetch when gateway_endpoint refuses fx_login" {
    defer gateway_endpoint.resetForTest();
    gateway_endpoint.setForTest("http://127.0.0.1:8787", "a.key");
    var app: TestApp = .{};
    defer app.deinit();
    app.auth.select_result = null;

    try std.testing.expect(!try Runtime(TestApp).applyTeamChoice(&app, (&app).agent(), 0));
    try std.testing.expectEqual(@as(usize, 0), app.team_catalog_fetches);
}

test "credential invalidation fans out to cache warmers, credits lookup, usage dashboard, and vault epoch" {
    const FakeWarmer = struct {
        disarms: usize = 0,
        last_why: []const u8 = "",

        pub fn disarm(self: *@This(), why: []const u8) void {
            self.disarms += 1;
            self.last_why = why;
        }
    };
    const FakeSession = struct {
        cache_warmer: ?*FakeWarmer = null,

        pub fn disarmCacheWarming(self: *@This(), why: []const u8) void {
            if (self.cache_warmer) |warmer| warmer.disarm(why);
        }
    };
    const FakeAgent = struct {
        session: FakeSession = .{},
    };
    const FakeChild = struct {
        agent: FakeAgent = .{},
    };
    const FanOutApp = struct {
        alloc: std.mem.Allocator = std.testing.allocator,
        main_agent: FakeAgent = .{},
        child_agents: std.ArrayList(*FakeChild) = .empty,
        auth: struct {
            active_source: ?credentials.Source = .fx_login,
            refreshes_cancelled: usize = 0,
            invalidations: usize = 0,
            last_source: ?credentials.Source = null,
            last_event: ?auth_runtime.VaultEvent = null,

            pub fn credentialSource(self: *const @This()) ?credentials.Source {
                return self.active_source;
            }

            pub fn cancelPromptCredentialRefresh(self: *@This()) void {
                self.refreshes_cancelled += 1;
            }

            pub fn selectSource(self: *@This(), _: std.mem.Allocator, source: credentials.Source) !?bool {
                self.active_source = source;
                return true;
            }

            pub fn reconcileAfterFxLoginLogout(self: *@This(), _: std.mem.Allocator) !bool {
                self.active_source = null;
                return true;
            }

            pub fn invalidateVault(self: *@This(), source: ?credentials.Source, event: auth_runtime.VaultEvent) u64 {
                self.invalidations += 1;
                self.last_source = source;
                self.last_event = event;
                return self.invalidations;
            }
        } = .{},
        credits_lookup: struct {
            cancels: usize = 0,

            pub fn cancel(self: *@This()) void {
                self.cancels += 1;
            }
        } = .{},
        token_pass_check: struct {
            lookup: struct {
                cancels: usize = 0,

                pub fn cancel(self: *@This()) void {
                    self.cancels += 1;
                }
            } = .{},
        } = .{},
        usage_dashboard: struct {
            forgets: usize = 0,

            pub fn forget(self: *@This()) void {
                self.forgets += 1;
            }
        } = .{},
        model_cache: TestModelCache = .{},
        shell: struct { render_requests: TestRenderRequests = .{} } = .{},
        warmups: usize = 0,

        pub fn startModelCacheWarmup(self: *@This()) void {
            self.warmups += 1;
        }

        pub fn writeDomainNotice(_: *@This(), _: types.SemanticNotice, _: bool) !void {}
        pub fn flushBeforeBlockingExternalWork(_: *@This()) !void {}
    };

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const env = try StartupCredentialTestEnv.install(alloc, &.{.{ "HOME", home }});
    defer env.deinit(alloc);
    var main_warmer: FakeWarmer = .{};
    var child_warmer: FakeWarmer = .{};
    var child: FakeChild = .{ .agent = .{ .session = .{ .cache_warmer = &child_warmer } } };
    var app: FanOutApp = .{ .main_agent = .{ .session = .{ .cache_warmer = &main_warmer } } };
    defer app.child_agents.deinit(alloc);
    try app.child_agents.append(alloc, &child);

    const R = Runtime(FanOutApp);
    try std.testing.expect(try R.selectCredentialSource(&app, .stored_key));
    try std.testing.expectEqual(@as(usize, 1), main_warmer.disarms);
    try std.testing.expectEqualStrings("auth_changed", main_warmer.last_why);
    try std.testing.expectEqual(@as(usize, 1), child_warmer.disarms);
    try std.testing.expectEqual(@as(usize, 1), app.credits_lookup.cancels);
    try std.testing.expectEqual(@as(usize, 1), app.token_pass_check.lookup.cancels);
    try std.testing.expectEqual(@as(usize, 1), app.usage_dashboard.forgets);
    try std.testing.expectEqual(@as(usize, 1), app.model_cache.reset_count);
    try std.testing.expectEqual(@as(usize, 1), app.warmups);
    try std.testing.expectEqual(@as(?auth_runtime.VaultEvent, .switched), app.auth.last_event);
    try std.testing.expectEqual(@as(?credentials.Source, .stored_key), app.auth.last_source);

    // Logout clearing the active credential skips restarting model cache warmup.
    try R.applyLogoutResult(&app, .{ .session_deleted = true, .local_durability_failed = false, .remote_revocation_failed = false });
    try std.testing.expectEqual(@as(usize, 2), main_warmer.disarms);
    try std.testing.expectEqual(@as(usize, 2), child_warmer.disarms);
    try std.testing.expectEqual(@as(usize, 2), app.credits_lookup.cancels);
    try std.testing.expectEqual(@as(usize, 2), app.token_pass_check.lookup.cancels);
    try std.testing.expectEqual(@as(usize, 2), app.usage_dashboard.forgets);
    try std.testing.expectEqual(@as(usize, 2), app.model_cache.reset_count);
    try std.testing.expectEqual(@as(usize, 1), app.warmups);
    try std.testing.expectEqual(@as(?auth_runtime.VaultEvent, .signed_out), app.auth.last_event);
    try std.testing.expectEqual(@as(?credentials.Source, .fx_login), app.auth.last_source);
}

test "collectStartupCredentialFacts drops deferred credential when vault epoch changed during load" {
    const Outcome = union(enum) {
        resolved: credentials.Resolution,
        failed: anyerror,

        fn deinit(self: *@This()) void {
            switch (self.*) {
                .resolved => |*res| if (res.credential) |*cred| cred.deinit(std.testing.allocator),
                .failed => {},
            }
        }
    };
    const EpochStartupApp = struct {
        alloc: std.mem.Allocator = std.testing.allocator,
        auth: struct {
            pending: ?Outcome = null,
            active_source: ?credentials.Source = null,
            adopted_count: usize = 0,
            startup_credential_epoch: u64 = 1,
            current_epoch: u64 = 1,

            pub fn takeStartupCredentialLoad(self: *@This()) ?Outcome {
                const value = self.pending;
                self.pending = null;
                return value;
            }

            pub fn vaultEpoch(self: *const @This()) u64 {
                return self.current_epoch;
            }

            pub fn credentialSource(self: *const @This()) ?credentials.Source {
                return self.active_source;
            }

            pub fn adoptCredential(self: *@This(), _: std.mem.Allocator, cred: *credentials.Credential) bool {
                self.adopted_count += 1;
                self.active_source = cred.source;
                return true;
            }

            pub fn recordStartupStatus(_: *@This(), _: anytype, _: anytype, _: anytype, _: bool) void {}
            pub fn refreshSourceInventory(_: *@This(), _: std.mem.Allocator) !void {}
            pub fn view(self: *const @This()) struct {
                active_source: ?credentials.Source,
                onboarding_skipped: bool,
                stored_key_status: credentials.StoredKeyReadStatus,
                fx_login_status: credentials.FxLoginReadStatus,
            } {
                return .{
                    .active_source = self.active_source,
                    .onboarding_skipped = true,
                    .stored_key_status = .not_attempted,
                    .fx_login_status = .not_attempted,
                };
            }
            pub fn pickerView(_: *const @This()) struct { active: bool } {
                return .{ .active = false };
            }
            pub fn openOnboardingPicker(_: *@This(), _: std.mem.Allocator) void {}
        } = .{},
        shell: struct {
            render_requests: struct {
                footer_requested: bool = false,
                pub fn request(self: *@This(), _: anytype) void {
                    self.footer_requested = true;
                }
                pub fn hasReason(_: @This(), _: anytype) bool {
                    return false;
                }
            } = .{},
        } = .{},
        model_cache: TestModelCache = .{},
        pub fn writeDomainNotice(_: *@This(), _: types.SemanticNotice, _: bool) !void {}
    };

    const alloc = std.testing.allocator;
    const R = Runtime(EpochStartupApp);

    // Epoch changed (e.g. user signed out while load ran): credential is dropped even though active_source is null.
    {
        var app: EpochStartupApp = .{};
        app.auth.startup_credential_epoch = 1;
        app.auth.current_epoch = 2;
        app.auth.pending = .{ .resolved = .{ .credential = blk: {
            const tok = try alloc.dupe(u8, "stale-tok");
            errdefer alloc.free(tok);
            const acct = try alloc.dupe(u8, "acct_fixture");
            errdefer alloc.free(acct);
            const team = try alloc.dupe(u8, "team_fixture");
            break :blk .{
                .token = tok,
                .source = .fx_login,
                .account_id = acct,
                .team_id = team,
            };
        } } };
        defer if (app.auth.pending) |*p| p.deinit();
        try R.collectStartupCredentialFacts(&app);
        try std.testing.expectEqual(@as(usize, 0), app.auth.adopted_count);
        try std.testing.expect(app.auth.active_source == null);
        try std.testing.expect(app.shell.render_requests.footer_requested);
    }

    // Matching epoch adopts the credential.
    {
        var app: EpochStartupApp = .{};
        app.auth.startup_credential_epoch = 3;
        app.auth.current_epoch = 3;
        app.auth.pending = .{ .resolved = .{ .credential = blk: {
            const tok = try alloc.dupe(u8, "fresh-tok");
            errdefer alloc.free(tok);
            const acct = try alloc.dupe(u8, "acct_fixture");
            errdefer alloc.free(acct);
            const team = try alloc.dupe(u8, "team_fixture");
            break :blk .{
                .token = tok,
                .source = .fx_login,
                .account_id = acct,
                .team_id = team,
            };
        } } };
        defer if (app.auth.pending) |*p| p.deinit();
        try R.collectStartupCredentialFacts(&app);
        try std.testing.expectEqual(@as(usize, 1), app.auth.adopted_count);
        try std.testing.expectEqual(@as(?credentials.Source, .fx_login), app.auth.active_source);
    }
}

test "teamless fx_login rejects immediately and prompt refresh backoff caps at max_prompt_refreshes" {
    const TestPoll = union(enum) {
        idle,
        pending,
        ready: credentials.Credential,
        failed: struct { source: credentials.Source, err: anyerror },

        fn deinit(self: *@This()) void {
            switch (self.*) {
                .ready => |*cred| cred.deinit(std.testing.allocator),
                .idle, .pending, .failed => {},
            }
            self.* = .idle;
        }
    };
    const PromptRefreshApp = struct {
        alloc: std.mem.Allocator = std.testing.allocator,
        main_agent: struct {} = .{},
        model_cache: TestModelCache = .{},
        shell: struct { render_requests: TestRenderRequests = .{} } = .{},
        transcript: std.ArrayList(u8) = .empty,
        auth: struct {
            selected_credential: ?credentials.Credential = null,
            next_poll: TestPoll = .idle,
            begin_starts: usize = 0,
            begin_result: auth_runtime.PromptCredentialRefreshStart = .started,
            gateway_ready: bool = false,

            pub fn credentialSource(self: *const @This()) ?credentials.Source {
                return if (self.selected_credential) |cred| cred.source else null;
            }
            pub fn gatewayCredential(self: *const @This()) ?TestGatewayCredential {
                return if (self.gateway_ready) .{ .api_key = "tok" } else null;
            }
            pub fn beginPromptCredentialRefresh(self: *@This()) auth_runtime.PromptCredentialRefreshStart {
                self.begin_starts += 1;
                return self.begin_result;
            }
            pub fn pollPromptCredentialRefresh(self: *@This()) TestPoll {
                const value = self.next_poll;
                self.next_poll = .idle;
                return value;
            }
            pub fn cancelPromptCredentialRefresh(_: *@This()) void {}
            pub fn adoptPreparedCredential(_: *@This(), _: std.mem.Allocator, _: *credentials.Credential) auth_transition.CredentialChange {
                return .secret_only;
            }
            pub fn modelCatalogAccess(_: *const @This()) credentials.CatalogAccess {
                return .{ .public_only = .fx_login_refresh_required };
            }
            pub fn view(self: *const @This()) auth_runtime.View {
                return .{
                    .active_source = self.credentialSource(),
                    .available_inactive_sources = .empty,
                    .selected_team = null,
                    .refreshable = true,
                    .stored_key_status = .not_attempted,
                    .fx_login_status = .not_attempted,
                    .onboarding_skipped = true,
                };
            }
            pub fn pickerView(_: *const @This()) auth_runtime.PickerView {
                return .{
                    .active = false,
                    .available_sources = .empty,
                    .selected_choice = null,
                    .active_source = .fx_login,
                    .include_skip = false,
                };
            }
            pub fn refreshSourceInventory(_: *@This(), _: std.mem.Allocator) !void {}
            pub fn openOnboardingPicker(_: *@This(), _: std.mem.Allocator) void {}
        } = .{},

        pub fn writeDomainNotice(self: *@This(), notice: types.SemanticNotice, _: bool) !void {
            try self.transcript.appendSlice(self.alloc, notice.body);
            try self.transcript.append(self.alloc, '\n');
        }
    };

    const alloc = std.testing.allocator;
    const R = Runtime(PromptRefreshApp);
    const pending_refresh: PendingPromptCredentialReadiness = .{ .pending = .refreshing_sign_in };

    // 1. Teamless fx_login checks disk/refresh once (so an expired-on-disk
    // login still enters repair), then rejects a current teamless credential
    // immediately without spinning; `.not_needed` also rejects immediately.
    {
        var app: PromptRefreshApp = .{};
        defer app.transcript.deinit(alloc);
        defer R.resetPromptRefreshThrottle(&app);
        defer if (app.auth.selected_credential) |*c| c.deinit(alloc);
        app.auth.selected_credential = .{ .token = try alloc.dupe(u8, "tok"), .source = .fx_login };

        app.auth.begin_result = .not_needed;
        try std.testing.expectEqual(PendingPromptCredentialReadiness.rejected, try R.collectPendingPromptCredentialAt(&app, &app.main_agent, 1_000));
        try std.testing.expect(std.mem.find(u8, app.transcript.items, "Select a Vercel team") != null);

        app.transcript.clearRetainingCapacity();
        app.auth.begin_starts = 0;
        app.auth.begin_result = .started;
        try std.testing.expectEqual(pending_refresh, try R.collectPendingPromptCredentialAt(&app, &app.main_agent, 1_000));
        try std.testing.expectEqual(@as(usize, 1), app.auth.begin_starts);
        app.auth.next_poll = .{ .ready = .{ .token = try alloc.dupe(u8, "tok-still-teamless"), .source = .fx_login } };
        try std.testing.expectEqual(PendingPromptCredentialReadiness.rejected, try R.collectPendingPromptCredentialAt(&app, &app.main_agent, 1_050));
        try std.testing.expectEqual(@as(usize, 1), app.auth.begin_starts);
        try std.testing.expect(std.mem.find(u8, app.transcript.items, "Select a Vercel team") != null);
    }

    // 2. Refresh backoff waits `min_refresh_backoff_ms` and caps at `max_prompt_refreshes`.
    {
        var app: PromptRefreshApp = .{};
        defer app.transcript.deinit(alloc);
        defer R.resetPromptRefreshThrottle(&app);
        defer if (app.auth.selected_credential) |*c| c.deinit(alloc);
        const tok = try alloc.dupe(u8, "tok");
        errdefer alloc.free(tok);
        const team = try alloc.dupe(u8, "team_example");
        app.auth.selected_credential = .{ .token = tok, .source = .fx_login, .team_id = team };

        // Attempt 1 at t=10_000.
        try std.testing.expectEqual(pending_refresh, try R.collectPendingPromptCredentialAt(&app, &app.main_agent, 10_000));
        try std.testing.expectEqual(@as(usize, 1), app.auth.begin_starts);

        // Within backoff window (t=12_000): still pending, no second start.
        try std.testing.expectEqual(pending_refresh, try R.collectPendingPromptCredentialAt(&app, &app.main_agent, 12_000));
        try std.testing.expectEqual(@as(usize, 1), app.auth.begin_starts);

        // Attempt 2 at t=10_000 + min_refresh_backoff_ms.
        try std.testing.expectEqual(pending_refresh, try R.collectPendingPromptCredentialAt(&app, &app.main_agent, 10_000 + min_refresh_backoff_ms));
        try std.testing.expectEqual(@as(usize, 2), app.auth.begin_starts);

        // Attempt 3 at t=10_000 + 2 * min_refresh_backoff_ms.
        try std.testing.expectEqual(pending_refresh, try R.collectPendingPromptCredentialAt(&app, &app.main_agent, 10_000 + 2 * min_refresh_backoff_ms));
        try std.testing.expectEqual(@as(usize, 3), app.auth.begin_starts);

        // Refresh returns still-unready token after 3 attempts -> exhausted -> rejected.
        const next_tok = try alloc.dupe(u8, "tok-short");
        errdefer alloc.free(next_tok);
        const next_team = try alloc.dupe(u8, "team_example");
        app.auth.next_poll = .{ .ready = .{ .token = next_tok, .source = .fx_login, .team_id = next_team } };
        try std.testing.expectEqual(PendingPromptCredentialReadiness.rejected, try R.collectPendingPromptCredentialAt(&app, &app.main_agent, 10_000 + 3 * min_refresh_backoff_ms));
        try std.testing.expectEqual(@as(usize, 3), app.auth.begin_starts);
    }
}

test "logout stays signed out, clears only fx_login gateway preference, and emits remaining env warning" {
    const alloc = std.testing.allocator;
    const LogoutApp = struct {
        alloc: std.mem.Allocator = std.testing.allocator,
        model_cache: TestModelCache = .{},
        shell: struct { render_requests: TestRenderRequests = .{} } = .{},
        transcript: std.ArrayList(u8) = .empty,
        auth: struct {
            active_source: ?credentials.Source = .fx_login,
            reconcile_activates: ?credentials.Source = .stored_key,
            cleared_count: usize = 0,

            pub fn credentialSource(self: *const @This()) ?credentials.Source {
                return self.active_source;
            }
            pub fn reconcileAfterFxLoginLogout(self: *@This(), _: std.mem.Allocator) !bool {
                self.active_source = self.reconcile_activates;
                return true;
            }
            pub fn clearCredential(self: *@This(), _: std.mem.Allocator) void {
                self.active_source = null;
                self.cleared_count += 1;
            }
            pub fn cancelPromptCredentialRefresh(_: *@This()) void {}
        } = .{},

        pub fn writeDomainNotice(self: *@This(), notice: types.SemanticNotice, _: bool) !void {
            try self.transcript.appendSlice(self.alloc, notice.body);
            try self.transcript.append(self.alloc, '\n');
        }
        pub fn flushBeforeBlockingExternalWork(_: *@This()) !void {}
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try tmp.dir.createDirPath(io_mod.getIo(), ".fx");

    // Seed credential_source=fx_login; logout deletes session -> clears it,
    // stays signed out (does not keep auto-activated stored_key), and warns about AI_GATEWAY_API_KEY.
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), ".fx/settings.json", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "{\"credential_source\":\"fx_login\"}\n");
    }
    const env = try StartupCredentialTestEnv.install(alloc, &.{
        .{ "HOME", home },
        .{ "AI_GATEWAY_API_KEY", "gw-env-key" },
    });
    defer env.deinit(alloc);

    var app: LogoutApp = .{};
    defer app.transcript.deinit(alloc);
    try Runtime(LogoutApp).applyLogoutResult(&app, .{ .session_deleted = true });
    try std.testing.expectEqual(@as(?credentials.Source, null), app.auth.active_source);
    try std.testing.expectEqual(@as(usize, 1), app.auth.cleared_count);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "AI_GATEWAY_API_KEY") != null);
    try std.testing.expectEqual(@as(?credentials.Source, null), config_runtime.savedGatewayCredentialSource(alloc));

    // When stored_key is saved as credential_source, logout must not wipe it.
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), ".fx/settings.json", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "{\"credential_source\":\"stored_key\"}\n");
    }
    app.auth.active_source = .chatgpt_subscription;
    app.auth.reconcile_activates = .chatgpt_subscription;
    try Runtime(LogoutApp).applyLogoutResult(&app, .{ .session_deleted = true });
    try std.testing.expectEqual(@as(?credentials.Source, .stored_key), config_runtime.savedGatewayCredentialSource(alloc));
    try std.testing.expectEqual(@as(?credentials.Source, .chatgpt_subscription), app.auth.active_source);
}

test "waitingPromptCredentialHolds detects admitted_source_name, account, and team drift" {
    const DriftApp = struct {
        selected_provider: model_provider.ProviderId = .gateway,
        main_agent: struct {
            submission: struct {
                pending: ?struct {
                    admitted_source_name: ?[]const u8 = null,
                    admitted_account_id: ?[]const u8 = null,
                    admitted_team_id: ?[]const u8 = null,
                } = null,
            } = .{},
        } = .{},
        auth: struct {
            source: ?credentials.Source = .fx_login,
            account_id: ?[]const u8 = "acct_alpha",
            team_id: ?[]const u8 = "team_alpha",

            pub fn credentialSource(self: *const @This()) ?credentials.Source {
                return self.source;
            }
            pub fn accountId(self: *const @This()) ?[]const u8 {
                return self.account_id;
            }
            pub fn gatewayTeam(self: *const @This()) ?[]const u8 {
                return self.team_id;
            }
        } = .{},
    };

    const R = Runtime(DriftApp);
    var app: DriftApp = .{};
    app.main_agent.submission.pending = .{
        .admitted_source_name = "fx_login",
        .admitted_account_id = "acct_alpha",
        .admitted_team_id = "team_alpha",
    };
    try std.testing.expect(R.waitingPromptCredentialHolds(&app, &app.main_agent, .on_screen));

    app.auth.source = .stored_key;
    try std.testing.expect(!R.waitingPromptCredentialHolds(&app, &app.main_agent, .on_screen));
    app.auth.source = .fx_login;

    app.auth.account_id = "acct_beta";
    try std.testing.expect(!R.waitingPromptCredentialHolds(&app, &app.main_agent, .on_screen));
    app.auth.account_id = "acct_alpha";

    app.auth.team_id = "team_beta";
    try std.testing.expect(!R.waitingPromptCredentialHolds(&app, &app.main_agent, .on_screen));
    app.auth.team_id = null;
    try std.testing.expect(!R.waitingPromptCredentialHolds(&app, &app.main_agent, .on_screen));
}

test "agentActiveOnProvider checks processing, queued, polling sign-in waits, and active provider" {
    const FakeSelection = struct { provider: model_provider.ProviderId };
    const FakeChildRun = struct { admission: struct { provider: model_provider.ProviderId } };
    const BusyAgent = struct {
        stream: struct { active: bool = false } = .{},
        worker: struct {
            processing: bool = false,
            queued: usize = 0,
            polling: bool = false,
            selection: ?FakeSelection = null,
            pub fn isProcessing(self: *const @This()) bool {
                return self.processing;
            }
            pub fn queuedPromptCount(self: *const @This()) usize {
                return self.queued;
            }
            pub fn recoverySignInPolling(self: *const @This()) bool {
                return self.polling;
            }
            pub fn activeTurnSelection(self: *@This()) ?FakeSelection {
                return self.selection;
            }
        } = .{},
        child_run: ?FakeChildRun = null,
        waits_for_sign_in: bool = false,
    };
    const BusyChild = struct {
        agent: BusyAgent = .{},
    };
    const BusyApp = struct {
        main_agent: BusyAgent = .{},
        child_agents: std.ArrayList(*BusyChild) = .empty,
        selected_provider: model_provider.ProviderId = .gateway,
        selected_model: std.ArrayList(u8) = .empty,
        pub fn agentWaitsForSignIn(_: *@This(), candidate: *BusyAgent) bool {
            return candidate.waits_for_sign_in;
        }
    };
    const R = Runtime(BusyApp);
    var app: BusyApp = .{};
    defer app.child_agents.deinit(std.testing.allocator);
    try std.testing.expect(!R.agentActiveOnProvider(&app, &app.main_agent, .gateway));

    app.main_agent.worker.processing = true;
    try std.testing.expect(R.agentActiveOnProvider(&app, &app.main_agent, .gateway));

    app.main_agent.waits_for_sign_in = true;
    try std.testing.expect(!R.agentActiveOnProvider(&app, &app.main_agent, .gateway));

    app.main_agent.worker.polling = true;
    try std.testing.expect(R.agentActiveOnProvider(&app, &app.main_agent, .gateway));

    app.main_agent.worker.polling = false;
    app.main_agent.waits_for_sign_in = false;
    app.main_agent.worker.processing = false;
    app.main_agent.worker.queued = 1;
    try std.testing.expect(R.agentActiveOnProvider(&app, &app.main_agent, .gateway));

    var child: BusyChild = .{
        .agent = .{
            .stream = .{ .active = true },
            .child_run = .{ .admission = .{ .provider = .codex } },
        },
    };
    try app.child_agents.append(std.testing.allocator, &child);
    try std.testing.expect(R.otherAgentActiveOnProvider(&app, &app.main_agent, .codex));
    try std.testing.expect(!R.otherAgentActiveOnProvider(&app, &app.main_agent, .gateway));

    child.agent.worker.selection = .{ .provider = .grok };
    try std.testing.expect(R.otherAgentActiveOnProvider(&app, &app.main_agent, .grok));
    try std.testing.expect(!R.otherAgentActiveOnProvider(&app, &app.main_agent, .codex));
}

test "validateTeamCredential rejects non-refresh public_only access and defers refresh-required access" {
    const alloc = std.testing.allocator;
    var app: TestApp = .{};
    defer app.deinit();
    const R = Runtime(TestApp);
    var token = "tok".*;
    var team_id = "team_example".*;

    var missing_team = try R.validateTeamCredential(&app, .{ .token = &token, .source = .fx_login });
    defer missing_team.deinit(alloc);
    try std.testing.expect(missing_team == .rejected);
    try std.testing.expectEqual(@as(usize, 0), app.team_catalog_fetches);

    const refusal_text = try teamRefusalText(alloc, testTeam("team_example", "example", "Example", missing_team.rejected));
    defer alloc.free(refusal_text);
    try std.testing.expect(std.mem.find(u8, refusal_text, "HTTP 0") == null);

    var configured = try R.validateTeamCredential(&app, .{ .token = &token, .source = .configured });
    defer configured.deinit(alloc);
    try std.testing.expect(configured == .rejected);
    try std.testing.expectEqual(@as(usize, 0), app.team_catalog_fetches);

    var refresh_due = try R.validateTeamCredential(&app, .{
        .token = &token,
        .source = .fx_login,
        .team_id = &team_id,
        .refresh_after_ms = 1,
    });
    defer refresh_due.deinit(alloc);
    try std.testing.expect(refresh_due == .accepted);
    try std.testing.expectEqual(@as(?u16, 0), refresh_due.accepted.unanswered_status);
    try std.testing.expectEqual(@as(usize, 0), app.team_catalog_fetches);
}

test "handleSignInEscape defers cancel during saving and declines pending SSO mismatch" {
    const mismatch_storage: login_flow.PendingAccountMismatch = undefined;
    const EscapeAgent = struct {
        retry_after_auth: bool = true,
    };
    const EscapeApp = struct {
        alloc: std.mem.Allocator = std.testing.allocator,
        main_agent: EscapeAgent = .{},
        shell: struct { render_requests: TestRenderRequests = .{} } = .{},
        status_notes: std.ArrayList(u8) = .empty,
        notices: std.ArrayList(u8) = .empty,
        auth: struct {
            sign_in_active: bool = true,
            mismatch: ?*const login_flow.PendingAccountMismatch = null,
            declined_count: usize = 0,
            pop_count: usize = 0,
            team_sign_in: ?struct { cancel_requested: bool = false } = .{ .cancel_requested = false },
            sign_in_flow: struct {
                saving: bool = false,
                pub fn isSaving(self: *const @This()) bool {
                    return self.saving;
                }
            } = .{},

            pub fn signInEntryActive(self: *const @This()) bool {
                return self.sign_in_active;
            }
            pub fn pendingSsoAccountMismatch(self: *const @This()) ?*const login_flow.PendingAccountMismatch {
                return self.mismatch;
            }
            pub fn declineSsoAccountMismatch(self: *@This(), _: std.mem.Allocator) !void {
                self.declined_count += 1;
                self.mismatch = null;
            }
            pub fn popPickerStage(self: *@This(), _: std.mem.Allocator) bool {
                self.pop_count += 1;
                self.sign_in_active = false;
                return true;
            }
        } = .{},

        pub fn showStatusNote(self: *@This(), notice: types.SemanticNotice) !void {
            try self.status_notes.appendSlice(self.alloc, notice.body);
        }
        pub fn writeDomainNotice(self: *@This(), notice: types.SemanticNotice, _: bool) !void {
            try self.notices.appendSlice(self.alloc, notice.body);
        }
        pub fn flushBeforeBlockingExternalWork(_: *@This()) !void {}
        pub fn cancelPromptRetryAfterAuth(_: *@This(), agent: *EscapeAgent) void {
            agent.retry_after_auth = false;
        }
    };

    const alloc = std.testing.allocator;
    const R = Runtime(EscapeApp);

    // 1. Esc during `.saving` records deferred cancel, shows status note, and keeps picker open.
    {
        var app: EscapeApp = .{};
        defer app.status_notes.deinit(alloc);
        defer app.notices.deinit(alloc);
        app.auth.sign_in_flow.saving = true;

        try std.testing.expect(try R.handleSignInEscape(&app, &app.main_agent));
        try std.testing.expect(app.auth.sign_in_active);
        try std.testing.expectEqual(@as(usize, 0), app.auth.pop_count);
        try std.testing.expect(app.auth.team_sign_in.?.cancel_requested);
        try std.testing.expect(std.mem.find(u8, app.status_notes.items, "Sign-in is already saving; cancel recorded while waiting for save to finish.") != null);
    }

    // 2. Esc on pending SSO account mismatch declines, revokes via hook, and writes neutral notice.
    {
        var app: EscapeApp = .{};
        defer app.status_notes.deinit(alloc);
        defer app.notices.deinit(alloc);
        app.auth.mismatch = &mismatch_storage;

        try std.testing.expect(try R.handleSignInEscape(&app, &app.main_agent));
        try std.testing.expect(!app.auth.sign_in_active);
        try std.testing.expectEqual(@as(usize, 1), app.auth.declined_count);
        try std.testing.expectEqual(@as(usize, 1), app.auth.pop_count);
        try std.testing.expect(!app.main_agent.retry_after_auth);
        try std.testing.expect(std.mem.find(u8, app.notices.items, "Declined sign-in from the different Vercel account.") != null);
    }

    // 3. Esc during `.pending_settlement` via cancelSignInOutcome defers cancel and keeps picker open.
    {
        const PendingApp = struct {
            alloc: std.mem.Allocator = std.testing.allocator,
            main_agent: EscapeAgent = .{},
            shell: struct { render_requests: TestRenderRequests = .{} } = .{},
            status_notes: std.ArrayList(u8) = .empty,
            auth: struct {
                sign_in_active: bool = true,
                team_sign_in: ?struct { cancel_requested: bool = false } = .{ .cancel_requested = false },
                pub fn signInEntryActive(self: *const @This()) bool {
                    return self.sign_in_active;
                }
                pub fn cancelSignInOutcome(_: *@This(), _: std.mem.Allocator) login_flow.CancelOutcome {
                    return .pending_settlement;
                }
                pub fn popPickerStage(_: *@This(), _: std.mem.Allocator) bool {
                    return false;
                }
            } = .{},
            pub fn showStatusNote(self: *@This(), notice: types.SemanticNotice) !void {
                try self.status_notes.appendSlice(self.alloc, notice.body);
            }
            pub fn writeDomainNotice(_: *@This(), _: types.SemanticNotice, _: bool) !void {}
            pub fn flushBeforeBlockingExternalWork(_: *@This()) !void {}
        };
        var app: PendingApp = .{};
        defer app.status_notes.deinit(alloc);
        try std.testing.expect(try Runtime(PendingApp).handleSignInEscape(&app, &app.main_agent));
        try std.testing.expect(app.auth.sign_in_active);
        try std.testing.expect(app.auth.team_sign_in.?.cancel_requested);
        try std.testing.expect(std.mem.find(u8, app.status_notes.items, "Sign-in is already saving") != null);
    }
}

test "cache warming stop: app auth runtime cancels warming on auth and route changes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);
    const env = try StartupCredentialTestEnv.install(std.testing.allocator, &.{ .{ "HOME", home }, .{ "FX_DISABLE_KEYCHAIN", "1" } });
    defer env.deinit(std.testing.allocator);

    var app: TestApp = .{};
    defer app.deinit();
    const R = Runtime(TestApp);

    // Logout with changed credential cancels warming.
    app.auth.logout_changed = true;
    try R.applyLogoutResult(&app, .{ .session_deleted = true });
    try std.testing.expectEqual(@as(usize, 1), app.main_agent.session.cancels);

    // Logout where session was deleted even though active fallback (e.g. env key) did not change still cancels warming.
    app.auth.logout_changed = false;
    try R.applyLogoutResult(&app, .{ .session_deleted = true });
    try std.testing.expectEqual(@as(usize, 2), app.main_agent.session.cancels);

    // No-op logout without deletion or change does not cancel warming.
    try R.applyLogoutResult(&app, .{ .session_deleted = false });
    try std.testing.expectEqual(@as(usize, 2), app.main_agent.session.cancels);

    // Credential refresh: secret_only keeps warming; authority cancels even when catalog access is null.
    app.auth.catalog_ready = false;
    R.applyCredentialRefreshChange(&app, .none);
    R.applyCredentialRefreshChange(&app, .secret_only);
    try std.testing.expectEqual(@as(usize, 2), app.main_agent.session.cancels);
    R.applyCredentialRefreshChange(&app, .authority);
    try std.testing.expectEqual(@as(usize, 3), app.main_agent.session.cancels);

    // applySourceChoice cancels warming when source changes.
    app.auth.select_result = true;
    try std.testing.expectEqual(R.SourceChoice.switched, try R.applySourceChoice(&app, app.agent(), .stored_key));
    try std.testing.expectEqual(@as(usize, 4), app.main_agent.session.cancels);
    app.auth.select_result = false;
    try std.testing.expectEqual(R.SourceChoice.switched, try R.applySourceChoice(&app, app.agent(), .stored_key));
    try std.testing.expectEqual(@as(usize, 4), app.main_agent.session.cancels);

    // finishTeamChoice cancels right after selection.select even when selectCredentialSource later fails.
    app.auth.gateway_team_slug = "other-team";
    app.auth.gateway_ready = true;
    app.auth.select_result = null;
    try std.testing.expect(!try R.finishTeamChoice(&app, app.agent(), 0, .{ .accepted = .{} }, null, false, false));
    try std.testing.expectEqual(@as(usize, 5), app.main_agent.session.cancels);

    // finishTeamChoice with the same team does not cancel on team identity alone.
    app.auth.gateway_team_slug = "vercel-labs";
    app.auth.selected_credential = .{
        .token = @constCast("tok"),
        .source = .fx_login,
        .team_id = @constCast("team_labs"),
    };
    app.auth.select_result = false;
    try std.testing.expect(try R.finishTeamChoice(&app, app.agent(), 0, .{ .accepted = .{} }, null, false, false));
    try std.testing.expectEqual(@as(usize, 5), app.main_agent.session.cancels);

    // /logout vercel routes to logoutFxLogin and cancels warming when auth changed.
    app.auth.logout_changed = true;
    try R.runLogoutCommand(&app, app.agent(), "vercel");
    try std.testing.expectEqual(@as(usize, 6), app.main_agent.session.cancels);

    // restoreSessionCredential cancels on provider change and on .selected.
    const RestoreApp = struct {
        alloc: std.mem.Allocator = std.testing.allocator,
        workspace_root: []const u8,
        selected_provider: model_provider.ProviderId = .gateway,
        main_agent: struct { session: FakeWarmingSession = .{} } = .{},
        auth: struct {
            result: auth_runtime.ProviderCredentialSelection = .unchanged,
            fn credentialSource(_: *const @This()) ?credentials.Source {
                return null;
            }
            fn cancelPromptCredentialRefresh(_: *@This()) void {}
            fn selectForProvider(self: *@This(), _: std.mem.Allocator, _: model_provider.ProviderId, _: ?credentials.Source) !auth_runtime.ProviderCredentialSelection {
                return self.result;
            }
        } = .{},
        model_cache: TestModelCache = .{},
        shell: struct { render_requests: TestRenderRequests = .{} } = .{},
        pub fn writeDomainNotice(_: *@This(), _: types.SemanticNotice, _: bool) !void {}
    };
    var rapp: RestoreApp = .{ .workspace_root = home };
    try Runtime(RestoreApp).restoreSessionCredential(&rapp, .gateway);
    try std.testing.expectEqual(@as(usize, 0), rapp.main_agent.session.cancels);
    try Runtime(RestoreApp).restoreSessionCredential(&rapp, .codex);
    try std.testing.expectEqual(@as(usize, 1), rapp.main_agent.session.cancels);
    rapp.auth.result = .selected;
    try Runtime(RestoreApp).restoreSessionCredential(&rapp, .gateway);
    try std.testing.expectEqual(@as(usize, 2), rapp.main_agent.session.cancels);
}

test "cache warming stop: adoptProviderSwitch and finishProviderSwitch cancel warming" {
    const alloc = std.testing.allocator;
    var papp = ProviderSwitchFakeApp.init(alloc);
    defer {
        papp.main_agent.session.deinit(alloc);
        papp.child_agent.session.deinit(alloc);
        papp.deinit();
    }
    try papp.provider_selection.replaceSelection(.gateway, "anthropic/claude-opus-5.5");
    try Runtime(ProviderSwitchFakeApp).adoptProviderSwitch(&papp, &papp.child_agent, .codex, "openai/gpt-5");
    try std.testing.expectEqual(@as(u64, 1), papp.main_agent.session.warmingEpoch());
    try Runtime(ProviderSwitchFakeApp).adoptProviderSwitch(&papp, &papp.main_agent, .codex, "openai/gpt-5");
    try std.testing.expectEqual(@as(u64, 2), papp.main_agent.session.warmingEpoch());

    // Async finishProviderSwitch (ConfiguredSwitchApp) cancels warming when applied.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const env = try StartupCredentialTestEnv.install(alloc, &.{ .{ "HOME", home }, .{ "FX_DISABLE_KEYCHAIN", "1" } });
    defer env.deinit(alloc);
    var capp = try openConfiguredSwitchApp(alloc, &tmp, home);
    defer capp.deinit();
    try capp.provider_selection.replaceSelection(.codex, "codex-mini");
    var catalog: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
    try catalog.append(alloc, .{ .id = try alloc.dupe(u8, "anthropic/claude-opus-5.5"), .model_type = try alloc.dupe(u8, "language") });
    var task: auth_runtime.ProviderPreparation = .{
        .alloc = alloc,
        .input = .{
            .intent = .{ .provider = .{ .target = .gateway, .allow_login = false, .origin = .manual } },
            .catalog_provider = .{ .fetch_fn = emptyConfiguredSwitchCatalog },
            .models_path = "/models",
        },
        .transport = @import("../auth/oauth_transport.zig").unavailable_provider,
        .secret_store = host.unavailable_secret_store,
        .host_managed = false,
        .credential = .{ .token = try alloc.dupe(u8, "gateway-test-key"), .source = .ai_gateway_api_key },
        .catalog = .{ .catalog = catalog },
    };
    defer if (task.credential) |*credential| credential.deinit(alloc);
    defer if (task.catalog) |*result| switch (result.*) {
        .catalog => |*entries| model_catalog.freeModelCatalog(alloc, entries),
        .failure => {},
    };
    try std.testing.expect(try Runtime(ConfiguredSwitchApp).finishProviderSwitch(&capp, capp.agent(), &task));
    try std.testing.expectEqual(@as(usize, 1), capp.main_agent.session.cancels);

    // finishTeamChoice with same team and a changed model soft-disarms without canceling.
    const SameTeamApp = struct {
        alloc: std.mem.Allocator = std.testing.allocator,
        selected_model: std.ArrayList(u8) = .empty,
        selected_provider: model_provider.ProviderId = .gateway,
        main_agent: struct {
            session: FakeWarmingSession = .{},
            submission: @import("input_submit_runtime.zig").State = .{},
            worker: struct {} = .{},
        } = .{},
        auth: TestAuth = .{},
        model_cache: TestModelCache = .{},
        shell: struct { render_requests: TestRenderRequests = .{} } = .{},
        transcript: std.ArrayList(u8) = .empty,
        prompt_resumes: usize = 0,

        fn deinit(self: *@This()) void {
            self.selected_model.deinit(self.alloc);
            self.transcript.deinit(self.alloc);
        }
        pub fn writeDomainNotice(_: *@This(), _: types.SemanticNotice, _: bool) !void {}
        pub fn flushBeforeBlockingExternalWork(_: *@This()) !void {}
    };
    var sapp: SameTeamApp = .{};
    defer sapp.deinit();
    try sapp.selected_model.appendSlice(alloc, "anthropic/claude-opus-5.5");
    sapp.auth.gateway_team_slug = "vercel-labs";
    sapp.auth.selected_credential = .{
        .token = @constCast("tok"),
        .source = .fx_login,
        .team_id = @constCast("team_labs"),
    };
    sapp.auth.gateway_ready = true;
    sapp.auth.select_result = false;
    try std.testing.expect(try Runtime(SameTeamApp).finishTeamChoice(
        &sapp,
        &sapp.main_agent,
        0,
        .{ .accepted = .{ .model = @constCast("anthropic/claude-sonnet-5.5") } },
        null,
        false,
        false,
    ));
    try std.testing.expectEqual(@as(usize, 1), sapp.main_agent.session.invalidations);
    try std.testing.expectEqual(@as(usize, 0), sapp.main_agent.session.cancels);

    // Same team with unchanged model does not invalidate.
    try std.testing.expect(try Runtime(SameTeamApp).finishTeamChoice(
        &sapp,
        &sapp.main_agent,
        0,
        .{ .accepted = .{ .model = @constCast("anthropic/claude-sonnet-5.5") } },
        null,
        false,
        false,
    ));
    try std.testing.expectEqual(@as(usize, 1), sapp.main_agent.session.invalidations);

    // Different team with activate_gateway=true cancels immediately after selection.select.
    sapp.auth.gateway_team_slug = "other-team";
    sapp.auth.selected_credential = .{
        .token = @constCast("tok"),
        .source = .fx_login,
        .team_id = @constCast("team_other"),
    };
    sapp.auth.select_result = null;
    try std.testing.expect(!try Runtime(SameTeamApp).finishTeamChoice(
        &sapp,
        &sapp.main_agent,
        0,
        .{ .accepted = .{} },
        null,
        true,
        false,
    ));
    try std.testing.expectEqual(@as(usize, 1), sapp.main_agent.session.cancels);

    // applyAutomaticCredential cancels even when reselectByPrecedence keeps the same source kind.
    var auto_app: TestApp = .{};
    defer auto_app.deinit();
    auto_app.auth.reselect_changed = false;
    try Runtime(TestApp).applyAutomaticCredential(&auto_app, auto_app.agent());
    try std.testing.expectEqual(@as(usize, 1), auto_app.main_agent.session.cancels);

    // applyLogoutResult cancels via errdefer when reconcile fails after deleting the session.
    auto_app.auth.logout_reconcile_error = error.OutOfMemory;
    try std.testing.expectError(error.OutOfMemory, Runtime(TestApp).applyLogoutResult(&auto_app, .{ .session_deleted = true }));
    try std.testing.expectEqual(@as(usize, 2), auto_app.main_agent.session.cancels);
}
