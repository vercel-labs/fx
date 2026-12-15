const std = @import("std");
const credentials = @import("credentials.zig");
const model_provider = @import("../config/model_provider.zig");

pub const ProviderSwitchDecision = enum {
    no_change,
    busy,
    prepare,
};

pub const ProviderSwitchIntent = enum {
    manual,
    post_oauth,
};

pub const ProviderSwitchFacts = struct {
    current: model_provider.ProviderId,
    target: model_provider.ProviderId,
    target_credential_ready: bool,
    intent: ProviderSwitchIntent,
    stream_active: bool,
    queued_prompts: usize,
};

pub fn provider_work_busy(stream_active: bool, queued_prompts: usize) bool {
    return stream_active or queued_prompts > 0;
}

pub fn decideProviderSwitch(facts: ProviderSwitchFacts) ProviderSwitchDecision {
    if (facts.intent == .manual and facts.current.eql(facts.target) and facts.target_credential_ready) {
        return .no_change;
    }
    if (provider_work_busy(facts.stream_active, facts.queued_prompts)) return .busy;
    return .prepare;
}

pub const LogoutFacts = struct {
    requested: ?model_provider.ProviderId,
    selected: model_provider.ProviderId,
    active_source: ?credentials.Source,
    available_sources: std.EnumSet(credentials.Source),
};

pub fn decideLogoutProvider(facts: LogoutFacts) model_provider.ProviderId {
    if (facts.requested) |provider| return provider;
    if (facts.selected == .grok or facts.active_source == .grok_subscription) return .grok;
    if (facts.selected == .codex or facts.active_source == .chatgpt_subscription) return .codex;
    if (facts.selected == .google or facts.active_source == .gemini_api_key or facts.active_source == .google_subscription) return .google;
    if (facts.active_source == .fx_login) return .gateway;

    const has_google = facts.available_sources.contains(.google_subscription) or
        facts.available_sources.contains(.gemini_api_key);
    const only_grok_login = facts.available_sources.contains(.grok_subscription) and
        !facts.available_sources.contains(.fx_login) and
        !facts.available_sources.contains(.chatgpt_subscription) and
        !has_google;
    if (only_grok_login) return .grok;
    const only_codex_login = facts.available_sources.contains(.chatgpt_subscription) and
        !facts.available_sources.contains(.fx_login) and
        !facts.available_sources.contains(.grok_subscription) and
        !has_google;
    if (only_codex_login) return .codex;
    const only_google_login = has_google and
        !facts.available_sources.contains(.fx_login) and
        !facts.available_sources.contains(.chatgpt_subscription) and
        !facts.available_sources.contains(.grok_subscription);
    if (only_google_login) return .google;
    return .gateway;
}

pub fn logoutFallbackProviders(facts: LogoutFacts) [2]?model_provider.ProviderId {
    var candidates: [2]?model_provider.ProviderId = .{ null, null };
    const removed = decideLogoutProvider(facts);
    if (!removed.eql(facts.selected) or removed == .gateway) return candidates;

    var count: usize = 0;
    for ([_]model_provider.ProviderId{ .gateway, .codex, .grok, .google }) |provider| {
        if (count >= candidates.len) break;
        if (provider.eql(removed)) continue;
        const available = switch (provider) {
            .gateway => facts.available_sources.contains(.vercel_oidc_token) or
                facts.available_sources.contains(.ai_gateway_api_key) or
                facts.available_sources.contains(.fx_login) or
                facts.available_sources.contains(.stored_key),
            .codex => facts.available_sources.contains(.chatgpt_subscription),
            .grok => facts.available_sources.contains(.grok_subscription),
            .google => facts.available_sources.contains(.gemini_api_key) or
                facts.available_sources.contains(.google_subscription),
            .configured => false,
        };
        if (!available) continue;
        candidates[count] = provider;
        count += 1;
    }
    return candidates;
}

test "logout fallback prefers Gateway then the remaining subscription" {
    const sources = std.EnumSet(credentials.Source).initMany(&.{
        .ai_gateway_api_key, .chatgpt_subscription, .grok_subscription,
    });
    for ([_]model_provider.ProviderId{ .codex, .grok }) |provider| {
        const candidates = logoutFallbackProviders(.{
            .requested = provider,
            .selected = provider,
            .active_source = null,
            .available_sources = sources,
        });
        try std.testing.expectEqual(model_provider.ProviderId.gateway, candidates[0].?);
        try std.testing.expectEqual(
            @as(model_provider.ProviderId, if (provider == .codex) .grok else .codex),
            candidates[1].?,
        );
    }
}

test "google logout targets google and falls back to gateway when available" {
    const candidates = logoutFallbackProviders(.{
        .requested = .google,
        .selected = .google,
        .active_source = .gemini_api_key,
        .available_sources = .initOne(.ai_gateway_api_key),
    });
    try std.testing.expectEqual(model_provider.ProviderId.gateway, candidates[0].?);
    try std.testing.expectEqual(@as(?model_provider.ProviderId, null), candidates[1]);

    try std.testing.expectEqual(model_provider.ProviderId.google, decideLogoutProvider(.{
        .requested = null,
        .selected = .google,
        .active_source = .gemini_api_key,
        .available_sources = .initOne(.gemini_api_key),
    }));
}

test "default logout honors an active fx login before other subscriptions" {
    for ([_]model_provider.ProviderId{ .codex, .grok }) |other| {
        var facts: LogoutFacts = .{
            .requested = null,
            .selected = .gateway,
            .active_source = .fx_login,
            .available_sources = .initOne(if (other == .codex) .chatgpt_subscription else .grok_subscription),
        };
        try std.testing.expectEqual(model_provider.ProviderId.gateway, decideLogoutProvider(facts));
        facts.requested = other;
        try std.testing.expectEqual(other, decideLogoutProvider(facts));
        facts.requested = null;
        facts.selected = other;
        try std.testing.expectEqual(other, decideLogoutProvider(facts));
        facts.selected = .gateway;
        facts.active_source = .ai_gateway_api_key;
        try std.testing.expectEqual(other, decideLogoutProvider(facts));
    }
}

test "logout fallback excludes inactive removal and disconnected providers" {
    var facts: LogoutFacts = .{
        .requested = .codex,
        .selected = .grok,
        .active_source = .grok_subscription,
        .available_sources = .initMany(&.{ .ai_gateway_api_key, .grok_subscription }),
    };
    try std.testing.expectEqual([2]?model_provider.ProviderId{ null, null }, logoutFallbackProviders(facts));
    facts.selected = .codex;
    facts.available_sources = .initOne(.grok_subscription);
    try std.testing.expectEqual([2]?model_provider.ProviderId{ .grok, null }, logoutFallbackProviders(facts));
    facts.available_sources = .empty;
    try std.testing.expectEqual([2]?model_provider.ProviderId{ null, null }, logoutFallbackProviders(facts));
}

pub const SignInCompletionAction = union(enum) {
    vercel,
    switch_provider: model_provider.ProviderId,
    activate_source: credentials.Source,
};

pub fn signInCompletion(
    provider: model_provider.ProviderId,
    provider_routing_supported: bool,
) SignInCompletionAction {
    return switch (provider) {
        .gateway => .vercel,
        .configured => .{ .switch_provider = provider },
        .codex => if (provider_routing_supported)
            .{ .switch_provider = .codex }
        else
            .{ .activate_source = .chatgpt_subscription },
        .grok => if (provider_routing_supported)
            .{ .switch_provider = .grok }
        else
            .{ .activate_source = .grok_subscription },
        .google => if (provider_routing_supported)
            .{ .switch_provider = .google }
        else
            .{ .activate_source = .google_subscription },
    };
}

pub const CredentialAuthorityFacts = struct {
    provider: model_provider.ProviderId,
    source: credentials.Source,
    account_id: ?[]const u8,
    team: ?[]const u8,
};

pub const CredentialChange = enum {
    none,
    secret_only,
    authority,
};

pub fn decideCredentialChange(
    current: CredentialAuthorityFacts,
    candidate: CredentialAuthorityFacts,
    secret_changed: bool,
) CredentialChange {
    if (!current.provider.same_authority(candidate.provider) or
        current.source != candidate.source or
        !optionalBytesEqual(current.account_id, candidate.account_id) or
        !optionalBytesEqual(current.team, candidate.team))
    {
        return .authority;
    }
    return if (secret_changed) .secret_only else .none;
}

pub const AuthReplayFacts = struct {
    authentication_rejected: bool,
    refreshable: bool,
    delivery_safe: bool,
    already_replayed: bool,
};

pub const AuthReplayDecision = enum {
    fail,
    refresh_and_replay,
};

pub fn decideAuthReplay(facts: AuthReplayFacts) AuthReplayDecision {
    if (!facts.authentication_rejected or
        !facts.refreshable or
        !facts.delivery_safe or
        facts.already_replayed)
    {
        return .fail;
    }
    return .refresh_and_replay;
}

/// What a worker may do with a credential it refreshed for its own request.
pub const WorkerRefresh = enum {
    /// Neither the worker nor the app takes it.
    refuse,
    /// The worker sends it, and the app's selection stays as it is: the
    /// selection belongs to another provider, such as the fork on screen's,
    /// or there is none, such as after a sign-out there. Only a credential
    /// with the request's own account and no team: the request keeps its
    /// own team, which such a credential cannot change.
    worker_only,
    /// The worker sends it, and the app's selection, on the same provider,
    /// takes it too.
    share,
};

/// The sign-in a worker's request sent: its source, and its account when it
/// has one.
pub const WorkerSignIn = struct {
    source: credentials.Source,
    account_id: ?[]const u8,
};

/// Decides a credential a worker refreshed for its own request. It must be
/// the request's own source, which names its provider, and its own account
/// when the request named one, so no worker sends another provider's or
/// account's credential (R4.8).
///
/// When the app's selection is on the same provider, the credential must
/// keep that selection's whole authority (source, account, and team), so a
/// team or account the person chose since then holds, and the request then
/// sends the credential with that team. An fx login must name its team
/// there: one with no team, such as another Vercel account's before its team
/// is chosen, would go out with the request's old team.
///
/// When the selection is on another provider, or there is none, such as
/// after a sign-out on the fork on screen, the worker alone takes it, and
/// only when the request named an account, the credential has that exact
/// account, and it names no team: the request's own provider, source, and
/// account, and its own team, which the credential leaves as it was. A
/// request that named no account, such as an fx login's, which names a team
/// instead, has nothing that ties a credential to it there, so it is
/// refused. A worker never writes the selection.
pub fn decideWorkerRefresh(
    job: WorkerSignIn,
    selected: ?CredentialAuthorityFacts,
    refreshed: CredentialAuthorityFacts,
) WorkerRefresh {
    if (refreshed.source != job.source) return .refuse;
    if (job.account_id) |account| if (!optionalBytesEqual(account, refreshed.account_id)) return .refuse;
    if (selected) |current| if (current.provider.same_authority(refreshed.provider)) {
        if (refreshed.source == .fx_login and refreshed.team == null) return .refuse;
        return if (decideCredentialChange(current, refreshed, false) == .authority) .refuse else .share;
    };
    if (job.account_id == null) return .refuse;
    if (refreshed.team != null) return .refuse;
    return .worker_only;
}

test "a worker takes a refresh of its own sign-in, and the app's selection only on the same provider" {
    const gateway_key: CredentialAuthorityFacts = .{ .provider = .gateway, .source = .ai_gateway_api_key, .account_id = null, .team = null };
    const codex: CredentialAuthorityFacts = .{ .provider = .codex, .source = .chatgpt_subscription, .account_id = "acct_1", .team = null };
    const codex_job: WorkerSignIn = .{ .source = .chatgpt_subscription, .account_id = "acct_1" };
    const google: CredentialAuthorityFacts = .{ .provider = .google, .source = .google_subscription, .account_id = "sub-1", .team = null };
    const google_job: WorkerSignIn = .{ .source = .google_subscription, .account_id = "sub-1" };

    // The selection is the Gateway fork's: a hidden Codex or Google worker
    // sends its own refreshed sign-in, and the selection stays.
    try std.testing.expectEqual(WorkerRefresh.worker_only, decideWorkerRefresh(codex_job, gateway_key, codex));
    try std.testing.expectEqual(WorkerRefresh.worker_only, decideWorkerRefresh(google_job, gateway_key, google));
    // On the same provider, the selection takes it too.
    try std.testing.expectEqual(WorkerRefresh.share, decideWorkerRefresh(codex_job, codex, codex));

    // Another provider's credential, another source, or another account is
    // never taken.
    try std.testing.expectEqual(WorkerRefresh.refuse, decideWorkerRefresh(codex_job, gateway_key, google));
    try std.testing.expectEqual(WorkerRefresh.refuse, decideWorkerRefresh(.{ .source = .gemini_api_key, .account_id = null }, gateway_key, google));
    const other_account: CredentialAuthorityFacts = .{ .provider = .codex, .source = .chatgpt_subscription, .account_id = "acct_2", .team = null };
    try std.testing.expectEqual(WorkerRefresh.refuse, decideWorkerRefresh(codex_job, gateway_key, other_account));
    try std.testing.expectEqual(WorkerRefresh.refuse, decideWorkerRefresh(codex_job, codex, other_account));
    // A request that named no account takes no account's sign-in past
    // another provider's selection.
    try std.testing.expectEqual(WorkerRefresh.refuse, decideWorkerRefresh(.{ .source = .chatgpt_subscription, .account_id = null }, gateway_key, codex));

    // A team is the app's choice: past another provider's selection, a
    // sign-in that names a team is refused; on the same provider, a team other
    // than the selection's is refused.
    const fx_login: CredentialAuthorityFacts = .{ .provider = .gateway, .source = .fx_login, .account_id = null, .team = "team_1" };
    const fx_job: WorkerSignIn = .{ .source = .fx_login, .account_id = null };
    try std.testing.expectEqual(WorkerRefresh.refuse, decideWorkerRefresh(fx_job, codex, fx_login));
    try std.testing.expectEqual(WorkerRefresh.share, decideWorkerRefresh(fx_job, fx_login, fx_login));
    const other_team: CredentialAuthorityFacts = .{ .provider = .gateway, .source = .fx_login, .account_id = null, .team = "team_2" };
    try std.testing.expectEqual(WorkerRefresh.refuse, decideWorkerRefresh(fx_job, fx_login, other_team));
    // On the same provider, another source is refused, as before.
    try std.testing.expectEqual(WorkerRefresh.refuse, decideWorkerRefresh(fx_job, gateway_key, fx_login));

    // With no selection, such as after a sign-out on the fork on screen, the
    // worker alone takes its own sign-in, by the same rule as past another
    // provider's selection.
    try std.testing.expectEqual(WorkerRefresh.worker_only, decideWorkerRefresh(codex_job, null, codex));
    try std.testing.expectEqual(WorkerRefresh.worker_only, decideWorkerRefresh(google_job, null, google));
    try std.testing.expectEqual(WorkerRefresh.refuse, decideWorkerRefresh(codex_job, null, google));
    try std.testing.expectEqual(WorkerRefresh.refuse, decideWorkerRefresh(.{ .source = .gemini_api_key, .account_id = null }, null, google));
    try std.testing.expectEqual(WorkerRefresh.refuse, decideWorkerRefresh(codex_job, null, other_account));
    try std.testing.expectEqual(WorkerRefresh.refuse, decideWorkerRefresh(.{ .source = .chatgpt_subscription, .account_id = null }, null, codex));
    try std.testing.expectEqual(WorkerRefresh.refuse, decideWorkerRefresh(fx_job, null, fx_login));
}

test "a worker refuses a refresh that nothing ties to its request: an fx login with no team, or a request with no account" {
    // The deep review of #6142: another Vercel account's fx login, or one
    // saved before its team is chosen, names no team and no account. Taken
    // with no selection or past another provider's, it went out with the
    // request's old team.
    const teamless_fx_login: CredentialAuthorityFacts = .{ .provider = .gateway, .source = .fx_login, .account_id = null, .team = null };
    const fx_job: WorkerSignIn = .{ .source = .fx_login, .account_id = null };
    const gateway_key: CredentialAuthorityFacts = .{ .provider = .gateway, .source = .ai_gateway_api_key, .account_id = null, .team = null };
    const codex: CredentialAuthorityFacts = .{ .provider = .codex, .source = .chatgpt_subscription, .account_id = "acct_1", .team = null };
    const google: CredentialAuthorityFacts = .{ .provider = .google, .source = .google_subscription, .account_id = "sub-1", .team = null };
    for ([_]?CredentialAuthorityFacts{ null, codex, google }) |selected| {
        try std.testing.expectEqual(WorkerRefresh.refuse, decideWorkerRefresh(fx_job, selected, teamless_fx_login));
    }

    // A request that named no account: with no selection or past another
    // provider's, no credential is its own, also one with no account.
    const codex_without_account: CredentialAuthorityFacts = .{ .provider = .codex, .source = .chatgpt_subscription, .account_id = null, .team = null };
    const codex_job_without_account: WorkerSignIn = .{ .source = .chatgpt_subscription, .account_id = null };
    const endpoint_key_job: WorkerSignIn = .{ .source = .ai_gateway_api_key, .account_id = null };
    for ([_]?CredentialAuthorityFacts{ null, gateway_key, google }) |selected| {
        try std.testing.expectEqual(WorkerRefresh.refuse, decideWorkerRefresh(codex_job_without_account, selected, codex_without_account));
        try std.testing.expectEqual(WorkerRefresh.refuse, decideWorkerRefresh(codex_job_without_account, selected, codex));
    }
    for ([_]?CredentialAuthorityFacts{ null, codex }) |selected| {
        try std.testing.expectEqual(WorkerRefresh.refuse, decideWorkerRefresh(endpoint_key_job, selected, gateway_key));
    }

    // On the same provider, an fx login with no team is refused even when
    // the selection names no team either: the request would keep its old
    // team with that login's token.
    try std.testing.expectEqual(WorkerRefresh.refuse, decideWorkerRefresh(fx_job, teamless_fx_login, teamless_fx_login));

    // Every case that is the request's own stays: its own account past
    // another provider's selection or with none, and on the same provider
    // the selection's exact authority, team included.
    const codex_job: WorkerSignIn = .{ .source = .chatgpt_subscription, .account_id = "acct_1" };
    try std.testing.expectEqual(WorkerRefresh.worker_only, decideWorkerRefresh(codex_job, null, codex));
    try std.testing.expectEqual(WorkerRefresh.worker_only, decideWorkerRefresh(codex_job, gateway_key, codex));
    try std.testing.expectEqual(WorkerRefresh.share, decideWorkerRefresh(codex_job, codex, codex));
    const fx_login: CredentialAuthorityFacts = .{ .provider = .gateway, .source = .fx_login, .account_id = null, .team = "team_1" };
    try std.testing.expectEqual(WorkerRefresh.share, decideWorkerRefresh(fx_job, fx_login, fx_login));
    try std.testing.expectEqual(WorkerRefresh.share, decideWorkerRefresh(endpoint_key_job, gateway_key, gateway_key));
}

fn optionalBytesEqual(left: ?[]const u8, right: ?[]const u8) bool {
    if (left == null or right == null) return left == null and right == null;
    return std.mem.eql(u8, left.?, right.?);
}

test "provider switch and logout decisions are pure and provider keyed" {
    try std.testing.expectEqual(ProviderSwitchDecision.no_change, decideProviderSwitch(.{
        .current = .codex,
        .target = .codex,
        .target_credential_ready = true,
        .intent = .manual,
        .stream_active = false,
        .queued_prompts = 0,
    }));
    try std.testing.expectEqual(ProviderSwitchDecision.busy, decideProviderSwitch(.{
        .current = .gateway,
        .target = .grok,
        .target_credential_ready = true,
        .intent = .manual,
        .stream_active = true,
        .queued_prompts = 0,
    }));

    var inventory: std.EnumSet(credentials.Source) = .empty;
    inventory.insert(.chatgpt_subscription);
    try std.testing.expectEqual(model_provider.ProviderId.codex, decideLogoutProvider(.{
        .requested = null,
        .selected = .gateway,
        .active_source = null,
        .available_sources = inventory,
    }));
    try std.testing.expectEqual(model_provider.ProviderId.grok, decideLogoutProvider(.{
        .requested = .grok,
        .selected = .codex,
        .active_source = .chatgpt_subscription,
        .available_sources = inventory,
    }));
}

test "sign in completion selects routing or credential activation without effects" {
    try std.testing.expectEqual(
        SignInCompletionAction{ .switch_provider = .codex },
        signInCompletion(.codex, true),
    );
    try std.testing.expectEqual(
        SignInCompletionAction{ .activate_source = .grok_subscription },
        signInCompletion(.grok, false),
    );
    try std.testing.expectEqual(SignInCompletionAction.vercel, signInCompletion(.gateway, true));
}

test "credential change distinguishes secret rotation from authority replacement" {
    const stable = CredentialAuthorityFacts{
        .provider = .gateway,
        .source = .fx_login,
        .account_id = null,
        .team = "team_1",
    };
    try std.testing.expectEqual(
        CredentialChange.none,
        decideCredentialChange(stable, stable, false),
    );
    try std.testing.expectEqual(
        CredentialChange.secret_only,
        decideCredentialChange(stable, stable, true),
    );
    try std.testing.expectEqual(
        CredentialChange.authority,
        decideCredentialChange(stable, .{
            .provider = .gateway,
            .source = .fx_login,
            .account_id = null,
            .team = "team_2",
        }, true),
    );
    try std.testing.expectEqual(
        CredentialChange.authority,
        decideCredentialChange(.{
            .provider = .codex,
            .source = .chatgpt_subscription,
            .account_id = "acct_1",
            .team = null,
        }, .{
            .provider = .codex,
            .source = .chatgpt_subscription,
            .account_id = "acct_2",
            .team = null,
        }, true),
    );
}

test "auth replay is one delivery-safe refresh outside semantic policy" {
    const eligible = AuthReplayFacts{
        .authentication_rejected = true,
        .refreshable = true,
        .delivery_safe = true,
        .already_replayed = false,
    };
    try std.testing.expectEqual(AuthReplayDecision.refresh_and_replay, decideAuthReplay(eligible));

    var blocked = eligible;
    blocked.already_replayed = true;
    try std.testing.expectEqual(AuthReplayDecision.fail, decideAuthReplay(blocked));
    blocked = eligible;
    blocked.delivery_safe = false;
    try std.testing.expectEqual(AuthReplayDecision.fail, decideAuthReplay(blocked));
}
