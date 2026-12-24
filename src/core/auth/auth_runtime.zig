const std = @import("std");
const input_loop_guard = @import("../shared/input_loop_guard.zig");
const builtin = @import("builtin");
const api_key_validator = @import("api_key_validator.zig");
const auth_transition = @import("auth_transition.zig");
const credentials = @import("credentials.zig");
const gateway_endpoint = @import("../gateway_endpoint/gateway_endpoint.zig");
const chatgpt_oauth = @import("chatgpt_oauth.zig");
const gemini_api_key = @import("gemini_api_key.zig");
const google_oauth = @import("google_oauth.zig");
const grok_oauth = @import("grok_oauth.zig");
const host = @import("../hosts/host.zig");
const host_target = @import("../hosts/target.zig");
const native_keychain = @import("../hosts/native_keychain.zig");
const login_flow = @import("login_flow.zig");
const sign_in_trace = @import("sign_in_trace.zig");
const team_readiness = @import("../team_readiness/team_readiness.zig");
const pending_revocation = @import("pending_revocation.zig");
const mcp_kept_sign_outs = @import("../mcp_host/kept_sign_outs.zig");
const oauth_session = @import("oauth_session.zig");
const login_store = @import("login_store.zig");
const oauth = @import("oauth.zig");
const model_provider = @import("../config/model_provider.zig");
const gateway_provider = @import("../gateway/gateway_provider.zig");
const model_catalog = @import("../gateway/model_catalog.zig");
const output_contracts = @import("../output/output_contracts.zig");
const provider_catalog = @import("provider_catalog.zig");
const provider_picker_catalog = @import("provider_picker_catalog.zig");
const oauth_transport = @import("oauth_transport.zig");
const stored_login_testing = @import("stored_login_testing.zig");
const secret = @import("secret.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const config_runtime = @import("../config/config_runtime.zig");
const configured_provider = @import("../config/configured_provider.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const fuzzy_match = @import("../shared/fuzzy_match.zig");
const io_mod = @import("../shared/io.zig");
const store_file = @import("store.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

pub const SourceSet = std.EnumSet(credentials.Source);

pub const VaultEvent = enum { switched, refreshed, signed_out, invalidated };

pub const CredentialRefreshMode = enum {
    if_needed,
    force,
    /// Reads the stored credential again, as after the user signs in. Refreshes
    /// only an expired one.
    reload,
    /// Reads the stored credential as saved and never calls the issuer, as a
    /// request that waits for a sign-in does to notice a login another fx
    /// process saved. With `rejected_token`, a stored credential that still
    /// holds that token counts as none.
    stored,
};

const credential_source_order = [_]credentials.Source{
    .vercel_oidc_token,
    .ai_gateway_api_key,
    .fx_login,
    .stored_key,
    .chatgpt_subscription,
    .grok_subscription,
    .google_subscription,
    .gemini_api_key,
};

fn isGatewayCredentialSource(source: credentials.Source) bool {
    return model_provider.authorizesCredential(.gateway, source);
}

const SourceProbeFn = *const fn (?*anyopaque, Allocator, credentials.Source) anyerror!bool;
const CredentialLoaderFn = *const fn (?*anyopaque, Allocator, credentials.Source) anyerror!?credentials.Credential;
const StoredKeyStoreFn = *const fn (?*anyopaque, Allocator, []const u8) anyerror!void;

pub const max_api_key_entry_bytes: usize = 8 * 1024;
const max_api_key_mask_glyphs = provider_picker_catalog.max_key_mask_glyphs;
const max_manual_code_mask_glyphs: usize = 32;
const max_team_query_bytes: usize = 256;

fn sourceLabelOrMissing(source: ?credentials.Source) []const u8 {
    return credentials.sourceLabel(source orelse return "missing");
}

/// Names the screen a credential failure notice went to, so each screen
/// hears of a failure once (`Runtime.recordCredentialFailure`). The app picks
/// the values; `main_notice_screen` is main's.
pub const NoticeScreen = u64;
pub const main_notice_screen: NoticeScreen = 0;

/// The screens that showed one credential failure's notice. It holds no
/// allocation, so it keeps the first `capacity` screens; a screen past them
/// is never noted and hears of the failure again on each prompt, a repeat
/// rather than a lost notice.
pub const NoticeScreens = struct {
    pub const capacity = 16;

    items: [capacity]NoticeScreen = undefined,
    len: u8 = 0,

    pub fn only(screen: NoticeScreen) NoticeScreens {
        var screens: NoticeScreens = .{};
        screens.add(screen);
        return screens;
    }

    pub fn contains(self: *const NoticeScreens, screen: NoticeScreen) bool {
        return std.mem.findScalar(NoticeScreen, self.items[0..self.len], screen) != null;
    }

    /// Notes `screen`, unless the list is full.
    pub fn add(self: *NoticeScreens, screen: NoticeScreen) void {
        if (self.contains(screen) or self.len == capacity) return;
        self.items[self.len] = screen;
        self.len += 1;
    }
};

pub const CredentialFailureReason = enum {
    temporary_unavailable,
    invalid_credential,
    invalid_storage,
    persistence_uncertain,
    authority_changed,
    /// A legacy saved login must have its account verified before fx refreshes
    /// or sends with it (`error.FxLoginVerificationRequired`).
    verification_required,
};

pub fn isGoogleSessionDamagedError(err: anyerror) bool {
    return err == error.GoogleSessionDamaged or
        err == error.InvalidGoogleSession or
        err == error.GoogleSessionTooLarge or
        err == error.GoogleSessionTooManyAccounts;
}

pub const CredentialFailure = struct {
    source: credentials.Source,
    reason: CredentialFailureReason,
    damaged_google_session: bool = false,
    /// The Google account this fx held signed out and no account is active.
    no_active_google_account: bool = false,
    /// An older fx changed the fx login this process shares with it, and fx
    /// could not check it is still the person's account
    /// (`error.OldFxLoginChanged`): the chat waits for them to confirm it.
    older_fx_changed_login: bool = false,
    /// The issuer did not answer fx's check of the fx login's account
    /// (`error.UserInfoUnavailable`): no refresh ran, and a retry checks again.
    account_check_unavailable: bool = false,
    /// Why the gateway endpoint setting or its key file cannot be used,
    /// which names its own fix.
    cause: ?gateway_endpoint.LoadError = null,

    pub fn retryable(self: CredentialFailure) bool {
        return self.reason == .temporary_unavailable;
    }

    pub fn requiresSignIn(self: CredentialFailure) bool {
        return self.reason == .invalid_credential or self.reason == .persistence_uncertain;
    }
};

pub fn classifyCredentialFailure(
    source: credentials.Source,
    err: anyerror,
) CredentialFailure {
    if (gateway_endpoint.asLoadError(err)) |cause| return .{
        .source = source,
        .reason = .invalid_storage,
        .cause = cause,
    };
    return .{
        .source = source,
        .damaged_google_session = source == .google_subscription and isGoogleSessionDamagedError(err),
        .no_active_google_account = source == .google_subscription and err == error.GoogleNoActiveAccount,
        .older_fx_changed_login = source == .fx_login and err == error.OldFxLoginChanged,
        .account_check_unavailable = source == .fx_login and (err == error.UserInfoUnavailable or err == error.FxLoginAccountCheckUnavailable),
        .reason = switch (err) {
            error.InvalidGrant,
            error.AccessDenied,
            error.ExpiredToken,
            error.InvalidClient,
            error.NoRefreshToken,
            error.CredentialRefreshRejected,
            error.CredentialRefreshUnavailable,
            error.GoogleSignInRequired,
            error.GoogleNoActiveAccount,
            error.OldFxLoginChanged,
            => .invalid_credential,
            error.InvalidAuthSession,
            error.InvalidOAuthKeychainSession,
            error.InvalidOAuthStorageState,
            error.KeychainItemNotFound,
            error.CredentialStorageUnavailable,
            error.DurablePathUnsafe,
            error.InsecureAuthFile,
            error.StoredKeyUnreadable,
            error.StoredKeyInsecure,
            error.InvalidChatGptAuthSession,
            error.InvalidGrokAuthSession,
            error.InvalidGoogleSession,
            error.GoogleSessionTooLarge,
            error.GoogleSessionTooManyAccounts,
            error.GoogleSessionDamaged,
            error.GoogleOAuthUnavailable,
            error.GoogleClientNotConfigured,
            error.KeychainReadFailed,
            error.KeychainReadTimedOut,
            error.KeychainReplyTooLarge,
            error.PrivateStatePermissionsUnsupported,
            error.HomeNotSet,
            error.UserNotSet,
            => .invalid_storage,
            error.KeychainWriteFailed,
            error.OAuthSessionKeychainWriteMismatch,
            error.OAuthSessionCleanupUncertain,
            error.CredentialRefreshPersistenceUncertain,
            error.CredentialPersistenceFailed,
            error.DurableReplacePreRenameFailed,
            error.DurableReplacePostRenameFailed,
            => .persistence_uncertain,
            error.CredentialAuthorityChanged,
            error.SessionChanged,
            error.ChatGptAccountChanged,
            error.GrokAccountChanged,
            error.GoogleAccountChanged,
            error.FxLoginAccountChanged,
            error.AccountMismatchDeclined,
            => .authority_changed,
            error.FxLoginVerificationRequired => .verification_required,
            else => .temporary_unavailable,
        },
    };
}

/// Why a sign-in or an API key check could not finish, such as "DNS lookup
/// failed", for a failure that is not the account's, its saved login's, or a
/// changed authority's. Null when fx has no fixed words for `err`, so a name
/// fx cannot explain never reaches the person.
pub fn signInFailureReason(source: credentials.Source, err: anyerror) ?[]const u8 {
    if (classifyCredentialFailure(source, err).reason != .temporary_unavailable) return null;
    return types.knownErrorText(@errorName(err));
}

test "a sign-in failure names a network reason and nothing for a denial or an unknown error" {
    try std.testing.expectEqualStrings("DNS lookup failed", signInFailureReason(.fx_login, error.NameServerFailure).?);
    try std.testing.expectEqualStrings("connection refused", signInFailureReason(.stored_key, error.ConnectionRefused).?);
    // A denied sign-in is the account's answer, not a missing permission.
    try std.testing.expect(signInFailureReason(.fx_login, error.AccessDenied) == null);
    try std.testing.expect(signInFailureReason(.fx_login, error.OAuthRequestFailed) == null);
}

pub const FailureReason = enum {
    credential_refresh_failed,
    http_unauthorized,
};

pub const FailureSnapshot = struct {
    source: credentials.Source,
    reason: FailureReason,
    http_status: ?std.http.Status = null,

    pub fn fromHttp(status: std.http.Status, source: ?credentials.Source) ?FailureSnapshot {
        if (status != .unauthorized) return null;
        return .{
            .source = source orelse return null,
            .reason = .http_unauthorized,
            .http_status = status,
        };
    }

    /// Returns owned, detail-free text. The caller owns the returned slice.
    pub fn renderText(self: FailureSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();

        try out.writer.print("{s} {s}", .{
            credentials.sourceLabel(self.source),
            switch (self.reason) {
                .credential_refresh_failed => "credential refresh failed",
                .http_unauthorized => "authentication failed",
            },
        });
        if (self.http_status) |status| {
            try out.writer.print(" · HTTP {d}", .{@backingInt(status)});
        }
        return try out.toOwnedSlice();
    }

    /// Returns owned JSON containing only the shared auth-failure facts.
    pub fn renderJson(self: FailureSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();

        try self.writeJson(&out.writer);
        return try out.toOwnedSlice();
    }

    pub fn writeJson(self: FailureSnapshot, writer: *std.Io.Writer) !void {
        try writer.writeAll("{\"source\":");
        try text_utils.writeJsonCompact(credentials.sourceLabel(self.source), writer);
        try writer.writeAll(",\"reason\":");
        try text_utils.writeJsonCompact(@tagName(self.reason), writer);
        if (self.http_status) |status| {
            try writer.print(",\"http_status\":{d}", .{@backingInt(status)});
        }
        try writer.writeByte('}');
    }
};

/// Process-local proof that a request-path credential load succeeded recently.
/// The request path's defensive `.if_needed` reload reads the OS secret store
/// (tens of milliseconds on macOS); when admission or an earlier step just
/// proved the credential, repeating that read only adds latency. A stale skip
/// costs one unauthorized response, which the existing force-refresh replay
/// already recovers from.
const request_path_verified_window_ms: u32 = 30_000;

const RequestPathVerification = struct {
    stamp_ms: i64 = 0,
    valid_until_ms: i64 = 0,
    scope_hash: u64 = 0,
    generation: u64 = 0,
};

var request_path_verified_mutex: std.Io.Mutex = .init;
var request_path_verified: RequestPathVerification = .{};

fn updateHashField(hasher: *std.hash.Wyhash, value: []const u8) void {
    const len: u64 = value.len;
    hasher.update(std.mem.asBytes(&len));
    hasher.update(value);
    hasher.update("\x00");
}

fn readBindingKey(binding: ?*oauth_session.RouteBinding, storage: *[login_store.max_key_bytes]u8) ?[]const u8 {
    const route = binding orelse return null;
    var fixed: std.heap.FixedBufferAllocator = .init(storage);
    // `storage` is sized to `login_store.max_key_bytes`; on unexpected failure,
    // returning null conservatively turns the lookup into a cache miss (R3.1).
    const key = route.keyAlloc(fixed.allocator()) catch return null;
    return key;
}

fn requestPathScopeHash(
    source: credentials.Source,
    expected_account_id: ?[]const u8,
    expected_team: ?[]const u8,
    binding_key: ?[]const u8,
) u64 {
    var hasher = std.hash.Wyhash.init(0);
    updateHashField(&hasher, @tagName(source));
    if (profile_paths.fxHomeRaw()) |fx_home| {
        updateHashField(&hasher, "fx");
        updateHashField(&hasher, fx_home);
    } else {
        updateHashField(&hasher, "home");
        updateHashField(&hasher, io_mod.getenv("HOME") orelse "");
    }
    updateHashField(&hasher, expected_account_id orelse "");
    updateHashField(&hasher, expected_team orelse "");
    updateHashField(&hasher, binding_key orelse "");
    return hasher.final();
}

fn currentRequestPathVerificationGeneration() u64 {
    const io = io_mod.getIo();
    request_path_verified_mutex.lockUncancelable(io);
    defer request_path_verified_mutex.unlock(io);
    return request_path_verified.generation;
}

fn noteRequestPathCredentialVerified(
    source: credentials.Source,
    account_id: ?[]const u8,
    team: ?[]const u8,
    binding: ?*oauth_session.RouteBinding,
    refresh_after_ms: ?i64,
) void {
    noteRequestPathCredentialVerifiedAt(null, source, account_id, team, binding, refresh_after_ms);
}

fn noteRequestPathCredentialVerifiedAt(
    expected_generation: ?u64,
    source: credentials.Source,
    account_id: ?[]const u8,
    team: ?[]const u8,
    binding: ?*oauth_session.RouteBinding,
    refresh_after_ms: ?i64,
) void {
    // Read `binding` before locking `request_path_verified_mutex` so we never hold both.
    var key_storage: [login_store.max_key_bytes]u8 = undefined;
    const scope_hash = requestPathScopeHash(source, account_id, team, readBindingKey(binding, &key_storage));
    const now_ms = io_mod.milliTimestamp();
    const window_end_ms = now_ms +| @as(i64, request_path_verified_window_ms);
    const valid_until_ms = if (refresh_after_ms) |deadline| @min(window_end_ms, deadline) else window_end_ms;
    const io = io_mod.getIo();
    request_path_verified_mutex.lockUncancelable(io);
    defer request_path_verified_mutex.unlock(io);
    if (expected_generation) |gen| {
        if (request_path_verified.generation != gen) return;
    }
    request_path_verified.stamp_ms = now_ms;
    request_path_verified.valid_until_ms = valid_until_ms;
    request_path_verified.scope_hash = scope_hash;
}

/// True when one refreshable source's credential was loaded successfully within
/// the skip window for the same source, profile, account, team, and binding.
/// Request-path callers use this to bypass a redundant `.if_needed` reload;
/// admission, `.force`, and `.stored` refreshes must not consult it.
pub fn requestPathCredentialVerifiedRecently(
    source: credentials.Source,
    expected_account_id: ?[]const u8,
    expected_team: ?[]const u8,
    binding: ?*oauth_session.RouteBinding,
) bool {
    var key_storage: [login_store.max_key_bytes]u8 = undefined;
    const scope_hash = requestPathScopeHash(source, expected_account_id, expected_team, readBindingKey(binding, &key_storage));
    const now_ms = io_mod.milliTimestamp();
    const io = io_mod.getIo();
    request_path_verified_mutex.lockUncancelable(io);
    defer request_path_verified_mutex.unlock(io);
    const entry = request_path_verified;
    return entry.stamp_ms != 0 and
        now_ms >= entry.stamp_ms and
        now_ms < entry.valid_until_ms and
        entry.scope_hash == scope_hash;
}

pub fn resetRequestPathCredentialVerification() void {
    const io = io_mod.getIo();
    request_path_verified_mutex.lockUncancelable(io);
    defer request_path_verified_mutex.unlock(io);
    request_path_verified.stamp_ms = 0;
    request_path_verified.valid_until_ms = 0;
    request_path_verified.scope_hash = 0;
    request_path_verified.generation +%= 1;
}

/// Returns one complete owned credential after a provider-specific refresh.
/// The caller owns every field and must call `Credential.deinit`.
/// `rejected_token` is the access token the provider just answered 401 for.
/// With `.force` the saved fx, Codex, or Grok login then rotates only while
/// it still holds that token, so a login another fx already refreshed is used
/// as it is (`oauth.rejectedLoginRotates`). With `.stored` a saved login that
/// still holds it is returned as none.
pub fn refreshCredentialForAccount(
    transport: oauth_transport.Provider,
    alloc: Allocator,
    source: credentials.Source,
    mode: CredentialRefreshMode,
    expected_account_id: ?[]const u8,
    rejected_token: ?[]const u8,
) !?credentials.Credential {
    return refreshCredentialForRoute(transport, alloc, source, mode, expected_account_id, null, rejected_token, null);
}

/// `refreshCredentialForAccount` scoped to an explicit `binding` and optional
/// `expected_team`. When `source == .fx_login` and `expected_team` is non-null,
/// a refreshed credential whose `team_id` and `team_slug` are missing or match
/// neither fails with `error.CredentialAuthorityChanged`.
pub fn refreshCredentialForRoute(
    transport: oauth_transport.Provider,
    alloc: Allocator,
    source: credentials.Source,
    mode: CredentialRefreshMode,
    expected_account_id: ?[]const u8,
    expected_team: ?[]const u8,
    rejected_token: ?[]const u8,
    binding: ?*oauth_session.RouteBinding,
) !?credentials.Credential {
    if (!credentials.sourceRenewsAfterRejection(source)) return null;

    const start_generation = currentRequestPathVerificationGeneration();
    // A Google or fx login checks `expected_account_id` (and `expected_team`
    // for `.fx_login`) on the record it reads inside its lock, before any token
    // request, never only on a read taken before the lock
    // (`tests/tla/gemini_auth/GoogleAccountRefresh.tla` NoForeignRedeem).
    var credential = (loadCredentialForRefresh(alloc, transport, source, mode, rejected_token, expected_account_id, expected_team, binding) catch |err| {
        // A cancel ends the refresh quietly: it is not a failure (see prepareCredential).
        if (err == error.Cancelled) return error.Cancelled;
        debug_trace.logf(
            "auth",
            "credential refresh provider failed source={t} mode={t} err={s}",
            .{ source, mode, @errorName(err) },
        );
        return err;
    }) orelse return null;
    errdefer credential.deinit(alloc);
    if (mode == .stored) if (rejected_token) |rejected| if (std.mem.eql(u8, credential.token, rejected)) {
        credential.deinit(alloc);
        return null;
    };
    if (expected_account_id) |expected| {
        const actual = credential.accountId() orelse {
            debug_trace.logf("auth", "credential refresh rejected stage=account_missing source={t}", .{source});
            return accountChangedError(source);
        };
        if (!std.mem.eql(u8, expected, actual)) {
            debug_trace.logf("auth", "credential refresh rejected stage=account_changed source={t}", .{source});
            return accountChangedError(source);
        }
    }
    if (source == .fx_login) {
        if (expected_team) |team| {
            if (credential.gatewayTeam() == null) {
                debug_trace.logf("auth", "credential refresh rejected stage=team_missing source={t}", .{source});
                return error.CredentialAuthorityChanged;
            }
            if (!credentialMatchesExpectedTeam(credential, team)) {
                debug_trace.logf("auth", "credential refresh rejected stage=team_changed source={t}", .{source});
                return error.CredentialAuthorityChanged;
            }
        }
    }
    if (mode != .stored) {
        noteRequestPathCredentialVerifiedAt(
            start_generation,
            source,
            credential.accountId(),
            credential.gatewayTeam(),
            binding,
            credential.refresh_after_ms,
        );
    }
    return credential;
}

fn credentialMatchesExpectedTeam(credential: credentials.Credential, expected_team: []const u8) bool {
    return credentials.teamMatchesExpected(credential.team_id, credential.team_slug, expected_team);
}

fn accountChangedError(source: credentials.Source) error{ GoogleAccountChanged, GrokAccountChanged, FxLoginAccountChanged, ChatGptAccountChanged } {
    return switch (source) {
        .google_subscription => error.GoogleAccountChanged,
        .grok_subscription => error.GrokAccountChanged,
        .fx_login => error.FxLoginAccountChanged,
        .chatgpt_subscription => error.ChatGptAccountChanged,
        else => error.ChatGptAccountChanged,
    };
}

/// The sign-in a background request, such as a session title or the model
/// list, sends with: a source fx can refresh, with its account and team. Every
/// fx process shares one stored copy of it.
pub const SharedSignIn = struct {
    source: credentials.Source,
    account_id: ?[]const u8 = null,
    team: ?[]const u8 = null,

    /// The shared sign-in for `source`, or null when fx stores none for it.
    pub fn forSource(source: ?credentials.Source, account_id: ?[]const u8, team: ?[]const u8) ?SharedSignIn {
        const active = source orelse return null;
        if (!credentials.sourceRefreshable(active)) return null;
        return .{ .source = active, .account_id = account_id, .team = team };
    }

    /// Whether `stored` signs in as this sign-in: the same source, account,
    /// and team. Another fx process can sign in to another team, and its token
    /// must not carry this request.
    fn accepts(self: SharedSignIn, stored: credentials.Credential) bool {
        return stored.source == self.source and
            optionalBytesEqual(stored.accountId(), self.account_id) and
            optionalBytesEqual(stored.gatewayTeam(), self.team);
    }
};

fn optionalBytesEqual(left: ?[]const u8, right: ?[]const u8) bool {
    const left_bytes = left orelse return right == null;
    const right_bytes = right orelse return false;
    return std.mem.eql(u8, left_bytes, right_bytes);
}

/// Reads the stored credential for a background request before it sends.
/// Another fx process may have refreshed the shared sign-in after this one
/// read it, so the copy in memory can be rejected while the store already
/// holds a newer token (tests/tla/session_title/SessionTitle.tla
/// TitleFirstSendUsesStore). It never calls the issuer: only the main turn
/// refreshes the sign-in all fx processes share
/// (tests/tla/session_title/SessionTitle.tla BackgroundNeverRefreshes). Null
/// when nothing usable is stored, or when the stored sign-in belongs to
/// another account or team, and the caller keeps the token it has. The caller
/// owns the result. The read never waits for the store's lock: writers replace
/// the login in one step, so it gets the login from before or after a write.
pub fn readStoredCredential(alloc: Allocator, sign_in: SharedSignIn) Allocator.Error!?credentials.Credential {
    const loaded = if (sign_in.source == .fx_login) blk: {
        var binding: oauth_session.RouteBinding = .init();
        var use_binding = false;
        var key_buf: login_store.KeyBuffer = .{};
        if (login_store.keyFor(&key_buf, sign_in.account_id, sign_in.team, null)) |_| {
            if (binding.bind(key_buf.slice())) |_| {
                use_binding = true;
            } else |_| {}
        } else |_| {}
        break :blk credentials.loadStoredSourceWith(alloc, .fx_login, if (use_binding) &binding else null);
    } else credentials.loadStoredSourceWith(alloc, sign_in.source, null);
    var stored = (loaded catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        debug_trace.logf("auth", "stored credential read failed source={t} err={s}", .{ sign_in.source, @errorName(err) });
        return null;
    }) orelse return null;
    if (!sign_in.accepts(stored)) {
        debug_trace.logf("auth", "stored credential skipped source={t} reason=other_authority", .{sign_in.source});
        stored.deinit(alloc);
        return null;
    }
    return stored;
}

/// The stored credential to send once more after the gateway rejected
/// `rejected` with 401: only when another fx process has already replaced it
/// (tests/tla/session_title/SessionTitle.tla TitleGivesUpOnlyWhenUnrecoverable).
/// Null when the store still holds `rejected`, as `readStoredCredential`
/// returns null otherwise. The caller owns the result.
pub fn storedReplacement(alloc: Allocator, sign_in: SharedSignIn, rejected: []const u8) Allocator.Error!?credentials.Credential {
    var stored = (try readStoredCredential(alloc, sign_in)) orelse return null;
    if (std.mem.eql(u8, stored.token, rejected)) {
        stored.deinit(alloc);
        return null;
    }
    debug_trace.logf("auth", "stored credential replaces a rejected one source={t}", .{sign_in.source});
    return stored;
}

fn loadCredentialForRefresh(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    source: credentials.Source,
    mode: CredentialRefreshMode,
    rejected_token: ?[]const u8,
    expected_account_id: ?[]const u8,
    expected_team: ?[]const u8,
    binding: ?*oauth_session.RouteBinding,
) !?credentials.Credential {
    // The key file is all there is: a reload or a stored read reads it
    // again, and nothing can make a new key or needs one before a refusal.
    if (source == credentials.gateway_endpoint_source and gateway_endpoint.isSet()) return switch (mode) {
        .reload, .stored => credentials.loadSourceWith(alloc, transport, host.unavailable_secret_store, source, binding),
        .if_needed, .force => null,
    };
    return switch (source) {
        .fx_login => switch (mode) {
            .if_needed, .reload => credentials.loadFxLoginCredentialForAccountWith(alloc, transport, expected_account_id, expected_team, binding),
            .force => credentials.refreshFxLoginCredentialWith(alloc, transport, expected_account_id, expected_team, rejected_token, true, binding),
            .stored => credentials.loadStoredSourceWith(alloc, source, binding),
        },
        .chatgpt_subscription => switch (mode) {
            .if_needed, .reload => credentials.loadSourceWith(alloc, transport, host.unavailable_secret_store, source, binding),
            .force => credentials.refreshChatGptCredential(alloc, transport, rejected_token),
            .stored => credentials.loadStoredSourceWith(alloc, source, binding),
        },
        .grok_subscription => switch (mode) {
            .if_needed, .reload => credentials.loadSourceWith(alloc, transport, host.unavailable_secret_store, source, binding),
            .force => credentials.refreshGrokCredential(alloc, transport, rejected_token),
            .stored => credentials.loadStoredSourceWith(alloc, source, binding),
        },
        .google_subscription => switch (mode) {
            .if_needed, .reload => credentials.loadGoogleCredentialForAccount(alloc, transport, expected_account_id),
            .force => credentials.refreshGoogleCredential(alloc, transport, rejected_token, expected_account_id),
            .stored => credentials.loadStoredSourceWith(alloc, source, binding),
        },
        else => null,
    };
}

pub const CredentialPreparationError = Allocator.Error || gateway_endpoint.LoadError || error{
    CredentialStorageUnavailable,
    CredentialTemporarilyUnavailable,
    /// The issuer did not answer fx's check of the fx login's account; no
    /// refresh ran. A temporary failure, named apart only for its text
    /// (`CredentialFailure.account_check_unavailable`).
    FxLoginAccountCheckUnavailable,
    /// A legacy fx login awaits account verification before refresh or use.
    FxLoginVerificationRequired,
    CredentialRefreshPersistenceUncertain,
    CredentialAuthorityChanged,
    GoogleSignInRequired,
    GoogleSessionDamaged,
    /// A cancel stopped the credential load. It is not a failure, so callers
    /// end their work as a cancel and show no credential notice.
    Cancelled,
    /// A saved session's custom connection no longer has the protocol,
    /// base_url, or auth it was saved with (`model_provider.ProviderId.bind`).
    /// Its history may go only to that connection, so nothing is sent
    /// (`tests/tla/configured_provider/ConfiguredResume.tla` ChangedBindingSaysSo).
    ConfiguredProviderChanged,
    /// A saved session's custom connection is no longer in settings
    /// (`tests/tla/configured_provider/ConfiguredResume.tla` RemovedConnectionIsUnknown).
    ConfiguredProviderRemoved,
};

/// Resolves and refreshes one provider credential. The returned value is owned
/// by the caller and must be released with `Credential.deinit`.
/// Null means authentication is needed; storage, transport and authority
/// failures stay errors. Non-null `preferred` is an exact Gateway source.
pub fn prepareCredential(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    secret_store: host.SecretStore,
    provider: model_provider.ProviderId,
    preferred: ?credentials.Source,
) CredentialPreparationError!?credentials.Credential {
    return prepareCredentialWith(alloc, transport, secret_store, provider, preferred, null);
}

pub fn prepareCredentialWith(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    secret_store: host.SecretStore,
    provider: model_provider.ProviderId,
    preferred: ?credentials.Source,
    binding: ?*oauth_session.RouteBinding,
) CredentialPreparationError!?credentials.Credential {
    const start_generation = currentRequestPathVerificationGeneration();
    return prepareCredentialReadWith(alloc, provider, preferred, credentials.resolveForProviderWith(
        alloc,
        transport,
        secret_store,
        .refresh_if_needed,
        provider,
        preferred,
        binding,
    ), binding, start_generation);
}

/// `prepareCredential` for what a read in `.refresh_if_needed` mode gave,
/// such as one made beside the caller (`startup_credential_read`), so a read
/// that ended with an error gets the same errors. Takes the credential; the
/// caller owns the result.
pub fn prepareCredentialRead(
    alloc: Allocator,
    provider: model_provider.ProviderId,
    preferred: ?credentials.Source,
    read: anyerror!credentials.Resolution,
) CredentialPreparationError!?credentials.Credential {
    return prepareCredentialReadWith(alloc, provider, preferred, read, null, null);
}

fn prepareCredentialReadWith(
    alloc: Allocator,
    provider: model_provider.ProviderId,
    preferred: ?credentials.Source,
    read: anyerror!credentials.Resolution,
    binding: ?*oauth_session.RouteBinding,
    expected_generation: ?u64,
) CredentialPreparationError!?credentials.Credential {
    var resolution = read catch |err| failure: {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (err == error.Cancelled) return error.Cancelled;
        if (err == error.ConfiguredProviderChanged or err == error.ConfiguredProviderRemoved) {
            debug_trace.logf("auth", "credential preparation stopped provider={t} err={s}: the session's connection changed or was removed in settings", .{ provider, @errorName(err) });
            return if (err == error.ConfiguredProviderChanged) error.ConfiguredProviderChanged else error.ConfiguredProviderRemoved;
        }
        debug_trace.logf(
            "auth",
            "credential preparation failed provider={t} source={s} err={s}",
            .{
                provider,
                if (requestedSource(provider, preferred)) |source| @tagName(source) else "automatic",
                @errorName(err),
            },
        );
        break :failure credentials.Resolution{ .failure = .{
            .source = requestedSource(provider, preferred) orelse .fx_login,
            .err = err,
        } };
    };
    return prepareResolvedCredentialWith(
        alloc,
        provider,
        io_mod.milliTimestamp(),
        &resolution,
        binding,
        expected_generation,
    );
}

/// `prepareCredential` for a credential the caller already read with
/// `credentials.resolveForProvider` in `.refresh_if_needed` mode, as ACP's
/// startup does, so the store is not read a second time. Takes
/// `resolution.credential`; the caller owns the result.
pub fn prepareReadCredential(
    alloc: Allocator,
    provider: model_provider.ProviderId,
    resolution: *credentials.Resolution,
) CredentialPreparationError!?credentials.Credential {
    return prepareResolvedCredentialWith(alloc, provider, io_mod.milliTimestamp(), resolution, null, null);
}

fn prepareResolvedCredential(
    alloc: Allocator,
    provider: model_provider.ProviderId,
    now_ms: i64,
    resolution: *credentials.Resolution,
) CredentialPreparationError!?credentials.Credential {
    return prepareResolvedCredentialWith(alloc, provider, now_ms, resolution, null, null);
}

fn prepareResolvedCredentialWith(
    alloc: Allocator,
    provider: model_provider.ProviderId,
    now_ms: i64,
    resolution: *credentials.Resolution,
    binding: ?*oauth_session.RouteBinding,
    expected_generation: ?u64,
) CredentialPreparationError!?credentials.Credential {
    var credential = resolution.credential orelse {
        if (resolution.failure) |failure| {
            if (failure.err == error.Cancelled) return error.Cancelled;
            if (failure.err == error.GoogleSignInRequired) return error.GoogleSignInRequired;
            if (failure.source == .google_subscription and isGoogleSessionDamagedError(failure.err)) {
                return error.GoogleSessionDamaged;
            }
            if (preparationError(classifyCredentialFailure(failure.source, failure.err))) |err| return err;
            return null;
        }
        if (resolution.fx_login_status == .unavailable or resolution.stored_key_status == .unavailable) {
            return error.CredentialStorageUnavailable;
        }
        return null;
    };
    resolution.credential = null;

    const blocked = (credential.token.len == 0 and !(provider == .configured and credential.source == .configured)) or
        !model_provider.authorizesCredential(provider, credential.source) or
        credential.needsRefreshAt(now_ms) or
        (credential.source == .fx_login and
            (credential.gatewayTeam() == null or
                !types.validGatewayTeam(credential.gatewayTeam().?))) or
        ((provider == .codex or provider == .grok or credential.source == .google_subscription) and
            (credential.accountId() == null or
                !types.validCredentialAccountId(credential.accountId().?)));

    if (blocked) {
        credential.deinit(alloc);
        return null;
    }
    if (expected_generation) |gen| {
        if (credentials.sourceRefreshable(credential.source)) {
            noteRequestPathCredentialVerifiedAt(
                gen,
                credential.source,
                credential.accountId(),
                credential.gatewayTeam(),
                binding,
                credential.refresh_after_ms,
            );
        }
    }
    return credential;
}

pub fn requestedSource(
    provider: model_provider.ProviderId,
    preferred: ?credentials.Source,
) ?credentials.Source {
    if (provider == .google) {
        if (model_provider.authorizesCredential(.google, preferred) and preferred != .host_managed) {
            return preferred;
        }
        return provider_catalog.find(provider).login_source;
    }
    if (provider != .gateway) return provider_catalog.find(provider).login_source;
    return if (model_provider.authorizesCredential(provider, preferred)) preferred else null;
}

test "requested credential source follows provider authority" {
    const cases = [_]struct {
        provider: model_provider.ProviderId,
        preferred: ?credentials.Source,
        required: ?credentials.Source,
    }{
        .{ .provider = .gateway, .preferred = null, .required = null },
        .{ .provider = .gateway, .preferred = .fx_login, .required = .fx_login },
        .{ .provider = .gateway, .preferred = .stored_key, .required = .stored_key },
        .{ .provider = .gateway, .preferred = .ai_gateway_api_key, .required = .ai_gateway_api_key },
        .{ .provider = .gateway, .preferred = .vercel_oidc_token, .required = .vercel_oidc_token },
        .{ .provider = .gateway, .preferred = .chatgpt_subscription, .required = null },
        .{ .provider = .gateway, .preferred = .grok_subscription, .required = null },
        .{ .provider = .codex, .preferred = .fx_login, .required = .chatgpt_subscription },
        .{ .provider = .grok, .preferred = .fx_login, .required = .grok_subscription },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.required, requestedSource(case.provider, case.preferred));
    }
}

pub fn preparationError(failure: CredentialFailure) ?CredentialPreparationError {
    if (failure.cause) |cause| return cause;
    if (failure.account_check_unavailable) return error.FxLoginAccountCheckUnavailable;
    return switch (failure.reason) {
        .invalid_credential => null,
        .invalid_storage => error.CredentialStorageUnavailable,
        .temporary_unavailable => error.CredentialTemporarilyUnavailable,
        .persistence_uncertain => error.CredentialRefreshPersistenceUncertain,
        .authority_changed => error.CredentialAuthorityChanged,
        .verification_required => error.FxLoginVerificationRequired,
    };
}

pub fn preparationFailureNotice(err: anyerror) ?[]const u8 {
    if (gateway_endpoint.failureText(err)) |text| return text;
    return switch (err) {
        error.CredentialStorageUnavailable => "Saved credential storage is unavailable. Check the saved credential, then retry.",
        error.CredentialTemporarilyUnavailable => "Credential refresh is temporarily unavailable. Retry shortly.",
        error.FxLoginAccountCheckUnavailable => credentials.account_check_unavailable_cli_message,
        error.FxLoginVerificationRequired => credentials.fx_login_verification_required_message,
        error.CredentialRefreshPersistenceUncertain => "Credential could not be saved. Check authentication storage before signing in again.",
        error.CredentialAuthorityChanged => "The credential account or team changed. Review authentication before retrying.",
        error.GoogleSignInRequired => credentials.google_sign_in_required_message,
        error.GoogleNoActiveAccount => credentials.no_active_google_account_message,
        error.GoogleSessionDamaged,
        error.InvalidGoogleSession,
        error.GoogleSessionTooLarge,
        error.GoogleSessionTooManyAccounts,
        => credentials.google_session_damaged_message,
        error.ConfiguredProviderChanged, error.ConfiguredProviderRemoved => config_runtime.sessionConnectionNotice(err),
        else => null,
    };
}

/// Returns an owned, secret-free explanation shared by activation surfaces.
pub fn preparationFailureText(alloc: Allocator, provider: model_provider.ProviderId, err: anyerror) ![]u8 {
    if (err == error.GoogleSignInRequired) return alloc.dupe(u8, credentials.google_sign_in_required_message);
    if (err == error.GoogleNoActiveAccount) return alloc.dupe(u8, credentials.no_active_google_account_message);
    if (isGoogleSessionDamagedError(err)) return alloc.dupe(u8, credentials.google_session_damaged_message);
    const label = provider_catalog.label(provider);
    if (gateway_endpoint.failureText(err)) |text| return std.mem.concat(alloc, u8, &.{ label, ": ", text });
    if (err == error.ConfiguredProviderChanged or err == error.ConfiguredProviderRemoved) return alloc.print("{s}: {s}", .{ label, preparationFailureNotice(err).? });
    const failure = classifyCredentialFailure(provider_catalog.find(provider).login_source, err);
    const normalized = preparationError(failure) orelse return alloc.print("{s} requires a new sign-in.", .{label});
    // A login index that fx leaves as it is says which file and what to do,
    // which only a look at the file can tell.
    if (normalized == error.CredentialStorageUnavailable and failure.source == .fx_login) {
        var buffer: [store_file.fix_text_bytes]u8 = undefined;
        if (oauth_session.loginIndexRefusalText(&buffer)) |why| return alloc.print("{s}: {s}", .{ label, why });
    }
    return alloc.print("{s}: {s}", .{ label, preparationFailureNotice(normalized).? });
}

test "credential preparation blocks an unavailable explicit source" {
    var resolution = credentials.Resolution{ .fx_login_status = .unavailable };
    try std.testing.expectError(error.CredentialStorageUnavailable, prepareResolvedCredential(
        std.testing.allocator,
        .gateway,
        100,
        &resolution,
    ));
}

test "credential preparation moves one fresh provider-authorized credential" {
    var resolution = credentials.Resolution{ .credential = .{
        .token = try std.testing.allocator.dupe(u8, "fresh-token"),
        .source = .fx_login,
        .team_id = try std.testing.allocator.dupe(u8, "team_123"),
        .refresh_after_ms = 200,
    } };
    var credential = (try prepareResolvedCredential(
        std.testing.allocator,
        .gateway,
        100,
        &resolution,
    )) orelse return error.TestExpectedPreparedCredential;
    defer credential.deinit(std.testing.allocator);

    try std.testing.expect(resolution.credential == null);
    try std.testing.expectEqual(credentials.Source.fx_login, credential.source);
    try std.testing.expectEqualStrings("fresh-token", credential.token);
    try std.testing.expectEqualStrings("team_123", credential.gatewayTeam().?);
}

test "credential preparation rejects refresh-due and provider-mismatched credentials" {
    const cases = [_]struct {
        provider: model_provider.ProviderId,
        credential: credentials.Credential,
    }{
        .{
            .provider = .gateway,
            .credential = .{
                .token = try std.testing.allocator.dupe(u8, "expired-token"),
                .source = .fx_login,
                .team_id = try std.testing.allocator.dupe(u8, "team_123"),
                .refresh_after_ms = 100,
            },
        },
        .{
            .provider = .codex,
            .credential = .{
                .token = try std.testing.allocator.dupe(u8, "gateway-token"),
                .source = .ai_gateway_api_key,
            },
        },
    };
    for (cases) |case| {
        var resolution = credentials.Resolution{ .credential = case.credential };
        var prepared = try prepareResolvedCredential(
            std.testing.allocator,
            case.provider,
            100,
            &resolution,
        );
        defer if (prepared) |*credential| credential.deinit(std.testing.allocator);
        try std.testing.expect(prepared == null);
    }
}

test "credential preparation preserves failure categories across providers" {
    const alloc = std.testing.allocator;
    for (provider_catalog.entries) |provider| {
        const cases = [_]struct { original: anyerror, expected: CredentialPreparationError }{
            .{ .original = error.CredentialStorageUnavailable, .expected = error.CredentialStorageUnavailable },
            .{ .original = error.ConnectionResetByPeer, .expected = error.CredentialTemporarilyUnavailable },
            .{ .original = error.CredentialRefreshPersistenceUncertain, .expected = error.CredentialRefreshPersistenceUncertain },
            .{ .original = error.CredentialAuthorityChanged, .expected = error.CredentialAuthorityChanged },
        };
        for (cases) |case| {
            var resolution: credentials.Resolution = .{ .failure = .{ .source = provider.login_source, .err = case.original } };
            try std.testing.expectError(case.expected, prepareResolvedCredential(alloc, provider.id, 100, &resolution));
        }
        var rejected: credentials.Resolution = .{ .failure = .{ .source = provider.login_source, .err = error.CredentialRefreshRejected } };
        try std.testing.expect((try prepareResolvedCredential(alloc, provider.id, 100, &rejected)) == null);
    }
    var google_sign_in: credentials.Resolution = .{ .failure = .{ .source = .google_subscription, .err = error.GoogleSignInRequired } };
    try std.testing.expectError(error.GoogleSignInRequired, prepareResolvedCredential(alloc, .google, 100, &google_sign_in));
    try std.testing.expectEqualStrings(
        "Sign in with Google again: run fx login google.",
        preparationFailureNotice(error.GoogleSignInRequired).?,
    );
    const failure_text = try preparationFailureText(alloc, .google, error.GoogleSignInRequired);
    defer alloc.free(failure_text);
    try std.testing.expectEqualStrings("Sign in with Google again: run fx login google.", failure_text);

    for ([_]anyerror{ error.InvalidGoogleSession, error.GoogleSessionTooLarge, error.GoogleSessionTooManyAccounts }) |err| {
        var damaged_google: credentials.Resolution = .{ .failure = .{ .source = .google_subscription, .err = err } };
        try std.testing.expectError(error.GoogleSessionDamaged, prepareResolvedCredential(alloc, .google, 100, &damaged_google));
        const damaged_text = try preparationFailureText(alloc, .google, err);
        defer alloc.free(damaged_text);
        try std.testing.expectEqualStrings(credentials.google_session_damaged_message, damaged_text);
        const damaged_snapshot = StatusSnapshot{ .failure = classifyCredentialFailure(.google_subscription, err) };
        try std.testing.expectEqualStrings(credentials.google_session_damaged_message, damaged_snapshot.missingHelp(.cli).?);
    }
    try std.testing.expectEqualStrings(
        credentials.google_session_damaged_message,
        preparationFailureNotice(error.GoogleSessionDamaged).?,
    );
}

/// Every request ends as a cancel, as after a Ctrl-C that stopped the refresh.
const CancelledCredentialTransport = struct {
    fn execute(_: ?*anyopaque, _: Allocator, _: oauth_transport.Request) !oauth_transport.Response {
        return error.Cancelled;
    }

    const provider: oauth_transport.Provider = .{ .context = null, .execute_fn = execute };
};

test "a cancel during an expired Codex login refresh stays a cancel through prepareCredential" {
    const alloc = std.testing.allocator;
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    try home.tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = ".fx/" ++ profile_paths.chatgpt_auth_file_name,
        .data = "{\"version\":1,\"access_token\":\"expired-access\",\"refresh_token\":\"saved-refresh\",\"expires_at_ms\":1,\"account_id\":\"acct_fixture\"}",
        .flags = .{ .permissions = std.Io.File.Permissions.fromMode(0o600) },
    });
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ home.home, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);

    try std.testing.expectError(error.Cancelled, prepareCredential(
        alloc,
        CancelledCredentialTransport.provider,
        host.unavailable_secret_store,
        .codex,
        null,
    ));
    const trace = try traceText(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "credential preparation failed") == null);
}

test "a cancel during an expired login refresh logs no refresh failure" {
    const alloc = std.testing.allocator;
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    try home.store("expired-access", "team_fixture", 1);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ home.home, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);

    try std.testing.expectError(error.Cancelled, refreshCredentialForAccount(
        CancelledCredentialTransport.provider,
        alloc,
        .fx_login,
        .if_needed,
        null,
        null,
    ));
    const trace = try traceText(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "credential refresh provider failed") == null);
}

/// The trace log's text, or empty when nothing was written to it.
fn traceText(alloc: Allocator, path: []const u8) ![]u8 {
    const zio = io_mod.getIo();
    var file = std.Io.Dir.openFileAbsolute(zio, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return alloc.dupe(u8, ""),
        else => return err,
    };
    defer file.close(zio);
    return io_mod.readFileToEnd(alloc, &file, 8192);
}

test "a cancelled credential load is never a failure in prepareResolvedCredential" {
    var resolution: credentials.Resolution = .{ .failure = .{ .source = .chatgpt_subscription, .err = error.Cancelled } };
    try std.testing.expectError(error.Cancelled, prepareResolvedCredential(std.testing.allocator, .codex, 100, &resolution));
}

pub const ApiKeyTarget = enum {
    gateway,
    google,
};

pub const AcquisitionAction = enum {
    connections,
    login,
    chatgpt_login,
    grok_login,
    google_login,
    gemini_api_key,
    setup,
    change_team,
    switch_credential,
    switch_provider,
    /// Clears a remembered choice so resolution returns to plain precedence.
    /// Without it the only way back would be editing settings.json by hand.
    automatic,
};

pub const PickerStage = enum {
    root,
    connections,
    provider,
    sign_in,
    api_key,
    change_team,
    switch_credential,
};

pub const ApiKeySaveStart = enum {
    started,
    /// Nothing typed, so Enter is a no-op the user already understands.
    empty,
    /// A previous save is still in flight. The entered key is discarded rather
    /// than queued, so the caller must say so instead of failing silently.
    busy,
};

pub const ApiKeySaveResult = union(enum) {
    empty,
    saved: SavedApiKey,
    gateway_refused,
    /// The error that kept the key check from an answer, as
    /// `api_key_validator.Result.unavailable` gives it.
    gateway_unavailable: ?anyerror,
    store_unsupported_for_keychain,
    store_failed,
    reload_failed,
    /// The key is stored, and the gateway endpoint's key stays in use until
    /// the setting is removed.
    saved_while_endpoint_set,
    gemini_saved: SavedApiKey,
    gemini_store_unsupported_for_keychain,
    gemini_store_failed,
    gemini_reload_failed,
};

/// What a key save is checked against when it lands. `choice_generation`
/// counts the person's provider choices, also ones that changed nothing, and
/// `routing_stamp` names what the agent runs on (`Runtime.routingStamp`), so
/// a change that came without a choice, such as a second instance's resume,
/// also counts. `credential_stamp` names the credential the agent's provider
/// uses (`Runtime.credentialStampFor`), or is null while fx has not picked
/// one for it yet: fx picking it later on its own, at startup or at a local
/// connection's first turn, is no change.
pub const KeySaveContext = struct {
    choice_generation: u64,
    credential_stamp: ?u64,
    routing_stamp: u64,
};

/// The context when the person pressed Enter on a key, and whether they
/// asked the save to switch to its provider.
pub const ApiKeySaveTicket = struct {
    asked: KeySaveContext,
    switch_provider: bool,
};

pub const SavedApiKey = struct {
    /// Whether the save made the key the live credential. A save that a newer
    /// provider choice replaced only stores it, so it cancels no preparation
    /// and replaces no credential that choice made (R4.7).
    adopted: bool = true,
    /// Whether the live credential changed.
    changed: bool = false,
    /// Whether the caller should switch to the key's provider.
    switch_provider: bool = false,
};

/// The save does a gateway round trip and a key-store write, either of which can
/// take seconds. It runs on a worker so the event loop keeps drawing; the worker
/// performs I/O only and hands the loaded credential back for the main thread to
/// adopt, keeping `selected_credential` single-threaded.
const ApiKeySaveOutcome = union(enum) {
    gateway_refused,
    gateway_unavailable: ?anyerror,
    store_unsupported_for_keychain,
    store_failed,
    reload_failed,
    saved_while_endpoint_set,
    loaded: credentials.Credential,
    gemini_store_unsupported_for_keychain,
    gemini_store_failed,
    gemini_reload_failed,
    gemini_loaded: credentials.Credential,

    pub fn deinit(self: *ApiKeySaveOutcome, alloc: Allocator) void {
        switch (self.*) {
            .loaded, .gemini_loaded => |*credential| credential.deinit(alloc),
            else => {},
        }
        self.* = .reload_failed;
    }
};

const ApiKeySaveDeps = struct {
    ctx: ?*anyopaque = null,
    target: ApiKeyTarget = .gateway,
    validator: api_key_validator.Provider = api_key_validator.unavailable_provider,
    store: StoredKeyStoreFn = storeUnavailableSecret,
    store_gemini: StoredKeyStoreFn = storeGeminiSecret,
    loader: CredentialLoaderFn = loadCredentialSource,
};

/// The whole save sequence with no runtime state, so outcome behaviour can be
/// tested synchronously while the worker owns only threading.
fn performApiKeySave(alloc: Allocator, key: []const u8, deps: ApiKeySaveDeps) ApiKeySaveOutcome {
    switch (deps.target) {
        .gateway => {
            switch (deps.validator.validate(alloc, key)) {
                .accepted => {},
                .refused => return .gateway_refused,
                .unavailable => |cause| return .{ .gateway_unavailable = cause },
            }
            deps.store(deps.ctx, alloc, key) catch |err| {
                debug_trace.logf("auth", "api key save failed step=store err={s}", .{@errorName(err)});
                if (err == error.StoredKeyUnsupportedForKeychain) return .store_unsupported_for_keychain;
                return .store_failed;
            };
            // While the gateway endpoint is set, usable or not, every Gateway
            // source loads as its key, so the saved key waits until the
            // setting is removed and nothing is read back.
            if (gateway_endpoint.isSet()) return .saved_while_endpoint_set;
            const loaded = deps.loader(deps.ctx, alloc, .stored_key) catch |err| {
                debug_trace.logf("auth", "api key save failed step=reload err={s}", .{@errorName(err)});
                return .reload_failed;
            };
            const credential = loaded orelse return .reload_failed;
            if (credential.source != .stored_key) {
                var wrong = credential;
                wrong.deinit(alloc);
                return .reload_failed;
            }
            return .{ .loaded = credential };
        },
        .google => {
            deps.store_gemini(deps.ctx, alloc, key) catch |err| {
                debug_trace.logf("auth", "gemini api key save failed step=store err={s}", .{@errorName(err)});
                if (err == error.StoredKeyUnsupportedForKeychain) return .gemini_store_unsupported_for_keychain;
                return .gemini_store_failed;
            };
            const loaded = deps.loader(deps.ctx, alloc, .gemini_api_key) catch |err| {
                debug_trace.logf("auth", "gemini api key save failed step=reload err={s}", .{@errorName(err)});
                return .gemini_reload_failed;
            };
            const credential = loaded orelse return .gemini_reload_failed;
            if (credential.source != .gemini_api_key) {
                var wrong = credential;
                wrong.deinit(alloc);
                return .gemini_reload_failed;
            }
            return .{ .gemini_loaded = credential };
        },
    }
}

const ApiKeySaveRuntime = struct {
    const Self = @This();

    mutex: std.Io.Mutex = .init,
    thread: ?std.Thread = null,
    running: bool = false,
    /// Owned for the worker's lifetime and zeroed by it, so the entry stage can
    /// drop its own buffer the moment the save starts.
    key: std.ArrayList(u8) = .empty,
    outcome: ?ApiKeySaveOutcome = null,
    deps: ApiKeySaveDeps = .{},

    fn start(self: *Self, alloc: Allocator, key: std.ArrayList(u8), deps: ApiKeySaveDeps) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        if (self.running or self.thread != null) {
            self.mutex.unlock(io_mod.getIo());
            var rejected = key;
            secret.zeroAndFree(alloc, rejected.allocatedSlice());
            return false;
        }
        self.running = true;
        self.key = key;
        self.deps = deps;
        self.mutex.unlock(io_mod.getIo());

        self.thread = std.Thread.spawn(.{}, workerMain, .{ self, alloc }) catch {
            self.mutex.lockUncancelable(io_mod.getIo());
            self.running = false;
            var abandoned = self.key;
            self.key = .empty;
            self.mutex.unlock(io_mod.getIo());
            secret.zeroAndFree(alloc, abandoned.allocatedSlice());
            debug_trace.logf("auth", "api key save worker failed to spawn", .{});
            return false;
        };
        return true;
    }

    fn workerMain(self: *Self, alloc: Allocator) void {
        const result = performApiKeySave(alloc, self.key.items, self.deps);

        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var spent = self.key;
        self.key = .empty;
        secret.zeroAndFree(alloc, spent.allocatedSlice());
        self.outcome = result;
        self.running = false;
    }

    /// Returns the finished outcome once, joining the worker first. Ownership of a
    /// loaded credential passes to the caller.
    fn take(self: *Self, alloc: Allocator) ?ApiKeySaveOutcome {
        self.mutex.lockUncancelable(io_mod.getIo());
        if (self.running) {
            self.mutex.unlock(io_mod.getIo());
            return null;
        }
        const thread = self.thread;
        self.thread = null;
        const outcome = self.outcome;
        self.outcome = null;
        self.mutex.unlock(io_mod.getIo());

        if (thread) |handle| handle.join();
        _ = alloc;
        return outcome;
    }

    fn finished(self: *const Self) bool {
        const mutable = @constCast(self);
        mutable.mutex.lockUncancelable(io_mod.getIo());
        defer mutable.mutex.unlock(io_mod.getIo());
        return !self.running and self.outcome != null;
    }

    fn isSaving(self: *const Self) bool {
        const mutable = @constCast(self);
        mutable.mutex.lockUncancelable(io_mod.getIo());
        defer mutable.mutex.unlock(io_mod.getIo());
        return self.running;
    }

    fn deinit(self: *Self, alloc: Allocator) void {
        const thread = self.thread;
        self.thread = null;
        if (thread) |handle| handle.join();
        if (self.outcome) |*outcome| outcome.deinit(alloc);
        self.outcome = null;
        var spent = self.key;
        self.key = .empty;
        secret.zeroAndFree(alloc, spent.allocatedSlice());
        self.running = false;
    }
};

pub const InventoryRefreshDestination = enum {
    auth_picker,
    provider_picker_login,
    provider_picker_command,
};

pub const InventoryRefreshAction = struct {
    provider: model_provider.ProviderId,
    destination: InventoryRefreshDestination = .auth_picker,
};

pub const InventoryRefreshStart = enum {
    started,
    busy,
    failed,
};

pub const InventoryRefreshResult = union(enum) {
    ready: InventoryRefreshAction,
    failed: InventoryRefreshAction,
};

const InventoryRefreshDeps = struct {
    ctx: ?*anyopaque,
    probe: SourceProbeFn,
};

const SourceInventory = struct {
    available: SourceSet = .empty,
    unavailable: SourceSet = .empty,
    google_email_buf: [256]u8 = undefined,
    google_email_len: usize = 0,
    google_saved_without_active: bool = false,

    fn detect(alloc: Allocator, ctx: ?*anyopaque, probe: SourceProbeFn) !SourceInventory {
        var inventory: SourceInventory = .{};
        for (credential_source_order) |source| {
            const present = probe(ctx, alloc, source) catch |err| switch (err) {
                error.CredentialStorageUnavailable => {
                    debug_trace.logf("auth", "inventory source unavailable source={t}", .{source});
                    inventory.unavailable.insert(source);
                    continue;
                },
                else => return err,
            };
            if (present) inventory.available.insert(source);
        }
        if (probe == probeCredentialSource and inventory.available.contains(.google_subscription)) {
            if (google_oauth.activeEmailInto(alloc, &inventory.google_email_buf)) |email| {
                inventory.google_email_len = email.len;
            }
        }
        if (probe == probeCredentialSource and !inventory.available.contains(.google_subscription)) {
            inventory.google_saved_without_active = googleSavedWithoutActive(alloc, .google);
        }
        return inventory;
    }

    fn googleEmail(self: *const SourceInventory) []const u8 {
        return self.google_email_buf[0..self.google_email_len];
    }
};

pub const PromptCredentialRefreshStart = enum {
    not_needed,
    started,
    pending,
    failed,
};

pub const PromptCredentialRefreshPoll = union(enum) {
    idle,
    pending,
    ready: credentials.Credential,
    failed: struct {
        source: credentials.Source,
        err: anyerror,
    },

    pub fn deinit(self: *PromptCredentialRefreshPoll) void {
        switch (self.*) {
            .ready => |*credential| credential.deinit(std.heap.c_allocator),
            .idle, .pending, .failed => {},
        }
        self.* = .idle;
    }
};

/// Joins a task's worker thread. The input loop guard reports the join
/// unless the task already set `done`, its last step.
fn joinWorker(thread: std.Thread, done: *const std.atomic.Value(bool)) void {
    const finished_wait = input_loop_guard.beginFinishedWait(done.load(.acquire));
    defer finished_wait.end();
    input_loop_guard.noteBlockingWork(.thread_join);
    thread.join();
}

/// Refreshes the prompt's credential on its own thread. A refresh is never
/// cut off once it starts (`oauth_transport.Request` `outlives_cancel`): an
/// issuer that rotates the refresh token has already retired the stored one,
/// so a dropped answer would sign out every fx process that shares the login.
/// A prompt that stops waiting hands the task to the runtime, which keeps it
/// until the refresh ends and saves the new login
/// (`Runtime.cancelPromptCredentialRefresh`).
const PromptCredentialRefreshTask = struct {
    transport: oauth_transport.Provider,
    source: credentials.Source,
    expected_account_id: ?[]u8,
    expected_team: ?[]u8 = null,
    binding: oauth_session.RouteBinding = .init(),
    has_binding: bool = false,
    start_epoch: u64 = 0,
    wake: ?*const fn () void = null,
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = .init(false),
    credential: ?credentials.Credential = null,
    failure: ?anyerror = null,

    fn start(
        transport: oauth_transport.Provider,
        source: credentials.Source,
        expected_account_id: ?[]const u8,
        expected_team: ?[]const u8,
        initial_binding: ?*oauth_session.RouteBinding,
        start_epoch: u64,
        wake: ?*const fn () void,
    ) !*PromptCredentialRefreshTask {
        const alloc = std.heap.c_allocator;
        const task = try alloc.create(PromptCredentialRefreshTask);
        errdefer alloc.destroy(task);
        const owned_account_id = if (expected_account_id) |account_id|
            try alloc.dupe(u8, account_id)
        else
            null;
        errdefer if (owned_account_id) |account_id| alloc.free(account_id);
        const owned_team = if (expected_team) |team|
            try alloc.dupe(u8, team)
        else
            null;
        errdefer if (owned_team) |team| alloc.free(team);
        task.* = .{
            .transport = transport,
            .source = source,
            .expected_account_id = owned_account_id,
            .expected_team = owned_team,
            .has_binding = initial_binding != null,
            .start_epoch = start_epoch,
            .wake = wake,
        };
        if (initial_binding) |src| task.binding.copyFrom(src);
        task.thread = try std.Thread.spawn(.{}, workerMain, .{task});
        return task;
    }

    fn workerMain(self: *PromptCredentialRefreshTask) void {
        self.credential = refreshCredentialForRoute(
            self.transport,
            std.heap.c_allocator,
            self.source,
            .if_needed,
            self.expected_account_id,
            self.expected_team,
            null,
            if (self.has_binding) &self.binding else null,
        ) catch |err| blk: {
            self.failure = err;
            break :blk null;
        };
        if (self.credential == null and self.failure == null) self.failure = error.CredentialRefreshUnavailable;
        const wake = self.wake;
        self.done.store(true, .release);
        if (wake) |notify| notify();
    }

    fn poll(self: *const PromptCredentialRefreshTask) bool {
        return self.done.load(.acquire);
    }

    fn takeResult(self: *PromptCredentialRefreshTask, target_binding: ?*oauth_session.RouteBinding) PromptCredentialRefreshPoll {
        if (self.thread) |thread| joinWorker(thread, &self.done);
        self.thread = null;
        const result: PromptCredentialRefreshPoll = if (self.credential) |credential|
            .{ .ready = credential }
        else
            .{ .failed = .{
                .source = self.source,
                .err = self.failure orelse error.CredentialRefreshUnavailable,
            } };
        if (result == .ready and self.has_binding) {
            if (target_binding) |dst| dst.adoptIfUnbound(&self.binding);
        }
        self.credential = null;
        self.destroy();
        return result;
    }

    /// Waits for the refresh to end and frees the task.
    fn deinit(self: *PromptCredentialRefreshTask) void {
        if (self.thread) |thread| joinWorker(thread, &self.done);
        self.thread = null;
        if (self.credential) |*credential| credential.deinit(std.heap.c_allocator);
        self.credential = null;
        self.destroy();
    }

    /// `deinit` for process exit, which never waits: a refresh still running
    /// is left to end with the process. It holds only its own copies and a
    /// static transport.
    fn leaveForExit(self: *PromptCredentialRefreshTask) void {
        if (self.poll()) return self.deinit();
        debug_trace.logf("auth", "prompt credential refresh left running reason=process_exit source={t}", .{self.source});
        if (self.thread) |thread| thread.detach();
        self.thread = null;
    }

    fn destroy(self: *PromptCredentialRefreshTask) void {
        const alloc = std.heap.c_allocator;
        if (self.expected_account_id) |account_id| alloc.free(account_id);
        self.expected_account_id = null;
        if (self.expected_team) |team| alloc.free(team);
        self.expected_team = null;
        alloc.destroy(self);
    }
};

/// The tokens of a session the user signed out of, to revoke at its issuer.
pub const RemoteRevocation = union(enum) {
    /// Owned; allocated with `std.heap.c_allocator`.
    fx_login: oauth_session.Session,
    /// The Grok refresh token. Owned; allocated with `std.heap.c_allocator`.
    grok: []u8,
    /// The Codex refresh token. Owned; allocated with `std.heap.c_allocator`.
    codex: []u8,
    /// The Google refresh token. Owned; allocated with `std.heap.c_allocator`.
    google: []u8,

    pub fn source(self: RemoteRevocation) credentials.Source {
        return switch (self) {
            .fx_login => .fx_login,
            .grok => .grok_subscription,
            .codex => .chatgpt_subscription,
            .google => .google_subscription,
        };
    }

    fn keptSource(self: RemoteRevocation) pending_revocation.Source {
        return switch (self) {
            .fx_login => .fx_login,
            .grok => .grok,
            .codex => .codex,
            .google => .google,
        };
    }

    /// The revocation of the tokens a cancelled sign-in got for `source`, or
    /// null when they cannot be revoked, such as without a refresh token.
    /// Copies the tokens with `std.heap.c_allocator`.
    fn ofDiscardedSignIn(sign_in_source: credentials.Source, discarded: login_flow.DiscardedSignIn) std.mem.Allocator.Error!?RemoteRevocation {
        const alloc = std.heap.c_allocator;
        const refresh = discarded.refresh_token orelse return null;
        const refresh_copy = try alloc.dupe(u8, refresh);
        errdefer secret.zeroAndFree(alloc, refresh_copy);
        return switch (sign_in_source) {
            .fx_login => fx_login: {
                const access = try alloc.dupe(u8, discarded.access_token);
                errdefer secret.zeroAndFree(alloc, access);
                const issuer = try alloc.dupe(u8, discarded.issuer);
                errdefer alloc.free(issuer);
                const client_id = try alloc.dupe(u8, discarded.client_id);
                errdefer alloc.free(client_id);
                const scope = try alloc.dupe(u8, "");
                errdefer alloc.free(scope);
                break :fx_login .{ .fx_login = .{
                    .issuer = issuer,
                    .client_id = client_id,
                    .access_token = access,
                    .refresh_token = refresh_copy,
                    .expires_at_ms = 0,
                    .scope = scope,
                    .token_type = try alloc.dupe(u8, ""),
                } };
            },
            .chatgpt_subscription => .{ .codex = refresh_copy },
            .grok_subscription => .{ .grok = refresh_copy },
            .google_subscription => .{ .google = refresh_copy },
            else => null_source: {
                secret.zeroAndFree(alloc, refresh_copy);
                break :null_source null;
            },
        };
    }

    /// What `pending_revocation` keeps to revoke the tokens later.
    fn keptTokens(self: RemoteRevocation) pending_revocation.Tokens {
        return switch (self) {
            .fx_login => |session| .{
                .refresh_token = session.refresh_token,
                .access_token = session.access_token,
                .issuer = session.issuer,
                .client_id = session.client_id,
            },
            .grok, .codex, .google => |token| .{ .refresh_token = token },
        };
    }

    /// Identifies the sign-out in `pending_revocation`.
    fn refreshToken(self: RemoteRevocation) []const u8 {
        return switch (self) {
            .fx_login => |session| session.refresh_token,
            .grok, .codex, .google => |token| token,
        };
    }

    pub fn deinit(self: *RemoteRevocation) void {
        const alloc = std.heap.c_allocator;
        switch (self.*) {
            .fx_login => |*session| session.deinit(alloc),
            .grok, .codex, .google => |token| secret.zeroAndFree(alloc, token),
        }
        self.* = undefined;
    }

    /// Frees a revocation that will not be sent, and gives back `kept`, this
    /// fx's lease on its kept tokens, or null when they are not kept: no
    /// request sends them now, so the next retry, in another fx too, sends
    /// them while this one stays open.
    pub fn abandon(self: *RemoteRevocation, kept: ?pending_revocation.Lease) void {
        if (kept) |lease| pending_revocation.release(std.heap.c_allocator, self.keptSource(), self.refreshToken(), lease);
        self.deinit();
    }
};

pub const RemoteRevocationOutcome = struct {
    source: credentials.Source,
    failed: bool,
    /// The failed revocation's tokens are kept, and fx revokes them later.
    retry_kept: bool,
    /// A cancelled sign-in's revocation, which the person did not ask for,
    /// so fx says nothing about it.
    quiet: bool = false,
};

/// How long a teardown (`deinit`) waits for revocations in flight before
/// cancelling them. The process's exit waits instead until its handover
/// (`waitForExit`).
const remote_revocation_shutdown_grace_ms: i64 = 2_000;

/// How often the process's exit looks whether an API key save ended. The save
/// signals no one, and the exit's deadline bounds the wait.
const api_key_save_exit_poll_ms: u64 = 5;

const RemoteRevocationTask = struct {
    transport: oauth_transport.Provider,
    target: RemoteRevocation,
    future: std.Io.Future(void) = undefined,
    /// Set when the revocation returns, so shutdown can wait on it.
    done: std.Io.Event = .unset,
    cancel: std.atomic.Value(bool) = .init(false),
    /// Written only by the worker; read only after `future.await`.
    failed: bool = false,
    /// This fx's lease on `target`'s tokens, kept to revoke later
    /// (`pending_revocation`), or null when they are not kept: a confirmed
    /// revocation forgets them, and any other end leaves them for a later
    /// retry. Set before the worker starts and never changed, so shutdown
    /// may read it while the worker runs.
    kept: ?pending_revocation.Lease,
    /// The worker forgot the kept tokens, because no retry could ever send
    /// them. Written only by the worker; read only after `future.await`.
    forgotten: bool = false,
    quiet: bool = false,

    /// Takes ownership of `target` only when the task starts.
    fn start(transport: oauth_transport.Provider, target: RemoteRevocation, kept: ?pending_revocation.Lease, quiet: bool) !*RemoteRevocationTask {
        const alloc = std.heap.c_allocator;
        const task = try alloc.create(RemoteRevocationTask);
        errdefer alloc.destroy(task);
        task.* = .{ .transport = transport, .target = target, .kept = kept, .quiet = quiet };
        task.future = try io_mod.getIo().concurrent(workerMain, .{task});
        return task;
    }

    fn workerMain(self: *RemoteRevocationTask) void {
        const alloc = std.heap.c_allocator;
        var transport: oauth_transport.Cancellable = .{ .inner = self.transport, .cancel_flag = &self.cancel };
        const revoked: anyerror!void = switch (self.target) {
            .fx_login => |session| login_flow.revokeLoggedOutSession(alloc, transport.provider(), session),
            .grok => |token| grok_oauth.revokeToken(alloc, transport.provider(), token),
            .codex => |token| chatgpt_oauth.revokeToken(alloc, transport.provider(), token),
            .google => |token| google_oauth.revokeToken(alloc, transport.provider(), token),
        };
        revoked catch |err| {
            debug_trace.logf("auth", "remote revocation failed source={t} err={s} kept={}", .{ self.target.source(), @errorName(err), self.kept != null });
            self.failed = true;
            if (self.kept) |lease| self.keepFailed(alloc, err, lease);
        };
        if (!self.failed and self.kept != null) pending_revocation.forget(alloc, self.target.keptSource(), self.target.refreshToken());
        self.done.set(io_mod.getIo());
    }

    /// The revocation failed with `err`. One that a retry could never send is
    /// forgotten. Any other stays kept, and its lease goes back, since no
    /// request sends it now: the next retry, in another fx too, sends it while
    /// this one stays open. On shutdown's cancel, the lease ends with this fx.
    fn keepFailed(self: *RemoteRevocationTask, alloc: Allocator, err: anyerror, lease: pending_revocation.Lease) void {
        if (!pending_revocation.retryable(err)) {
            pending_revocation.forget(alloc, self.target.keptSource(), self.target.refreshToken());
            self.forgotten = true;
            return;
        }
        if (self.cancel.load(.acquire)) return;
        pending_revocation.release(alloc, self.target.keptSource(), self.target.refreshToken(), lease);
    }

    /// Awaits the task, releases it, and returns its outcome.
    fn finish(self: *RemoteRevocationTask) RemoteRevocationOutcome {
        self.future.await(io_mod.getIo());
        const outcome: RemoteRevocationOutcome = .{
            .source = self.target.source(),
            .failed = self.failed,
            .retry_kept = self.failed and self.kept != null and !self.forgotten,
            .quiet = self.quiet,
        };
        self.target.deinit();
        std.heap.c_allocator.destroy(self);
        return outcome;
    }
};

/// Revokes, on a worker, the sign-outs that earlier logouts kept because their
/// provider did not confirm them (`pending_revocation`). The TUI starts one at
/// launch, and shutdown cancels it: what it did not revoke stays kept, and so
/// does what it found dropped and the TUI did not tell yet. The records keep
/// the dropped counts until the TUI told them, so a TUI killed first leaves
/// them for the next start (`tests/tla/auth/KeptDropped.tla` `NeverLost`).
const KeptSignOutRetryTask = struct {
    transport: oauth_transport.Provider,
    future: std.Io.Future(void) = undefined,
    cancel: std.atomic.Value(bool) = .init(false),
    /// Sign-outs of every source that were dropped before fx could revoke
    /// them, set by the worker when its retries end and taken once by the
    /// main thread (`takeDropped`), which tells them.
    dropped: std.atomic.Value(u32) = .init(0),
    /// Set once the main thread took `dropped` to tell it.
    told: std.atomic.Value(bool) = .init(false),
    /// Wakes the worker, which waits after its retries to end its holds on
    /// the dropped counts, once they were told or the TUI stops. The worker
    /// writes the records, so the main thread never waits on them (R2.1).
    told_or_stopping: std.Io.Event = .unset,
    /// Each source's outcome, in `sources` order. Only the worker reads and
    /// writes them.
    outcomes: [sources.len]pending_revocation.RetryOutcome = @splat(.{}),

    const sources = [_]pending_revocation.Source{ .codex, .grok, .google, .fx_login, .mcp };

    fn start(transport: oauth_transport.Provider) !*KeptSignOutRetryTask {
        const alloc = std.heap.c_allocator;
        const task = try alloc.create(KeptSignOutRetryTask);
        errdefer alloc.destroy(task);
        task.* = .{ .transport = transport };
        task.future = try io_mod.getIo().concurrent(workerMain, .{task});
        return task;
    }

    fn workerMain(self: *KeptSignOutRetryTask) void {
        const alloc = std.heap.c_allocator;
        var transport: oauth_transport.Cancellable = .{ .inner = self.transport, .cancel_flag = &self.cancel };
        for (sources, &self.outcomes) |source, *outcome| {
            // A quit ends the retry here: the sources it did not reach keep
            // their records, with what they dropped, for the next start.
            if (self.cancel.load(.seq_cst)) break;
            outcome.* = retrySource(alloc, source, transport.provider());
        }
        var revoked: usize = 0;
        var failed = false;
        var dropped: u32 = 0;
        for (self.outcomes) |outcome| {
            revoked += outcome.revoked;
            failed = failed or outcome.failed;
            dropped +|= outcome.dropped;
        }
        self.dropped.store(dropped, .release);
        if (revoked == 0 and !failed and dropped == 0) return;
        debug_trace.logf("auth", "kept sign-outs retried at start codex={d} grok={d} google={d} fx_login={d} mcp={d} failed={} dropped={d}", .{
            self.outcomes[0].revoked,
            self.outcomes[1].revoked,
            self.outcomes[2].revoked,
            self.outcomes[3].revoked,
            self.outcomes[4].revoked,
            failed,
            dropped,
        });
        if (dropped == 0) return;
        // `stop` sets the event too, so this wait ends with the TUI.
        self.told_or_stopping.waitUncancelable(io_mod.getIo());
        const end: pending_revocation.DroppedEnd = if (self.told.load(.acquire)) .told else .not_told;
        for (sources, self.outcomes) |source, outcome| endDropped(alloc, source, outcome, end);
    }

    fn endDropped(alloc: Allocator, source: pending_revocation.Source, outcome: pending_revocation.RetryOutcome, end: pending_revocation.DroppedEnd) void {
        switch (source) {
            .mcp => if (io_mod.homeDir()) |home| mcp_kept_sign_outs.endDropped(alloc, home, outcome, end),
            else => pending_revocation.endDropped(alloc, source, outcome, end),
        }
    }

    fn retrySource(alloc: Allocator, source: pending_revocation.Source, transport: oauth_transport.Provider) pending_revocation.RetryOutcome {
        return switch (source) {
            .codex => chatgpt_oauth.retryKeptSignOuts(alloc, transport, null),
            .grok => grok_oauth.retryKeptSignOuts(alloc, transport, null),
            .google => google_oauth.retryKeptSignOuts(alloc, transport, null),
            .fx_login => login_flow.retryKeptSignOuts(alloc, transport, null),
            .mcp => if (io_mod.homeDir()) |home| mcp_kept_sign_outs.retry(alloc, home, transport, null) else .{},
        };
    }

    /// The sign-outs the worker found dropped, once: 0 before its retries end
    /// and after the first call. The caller tells them; the worker then takes
    /// them out of their records.
    fn takeDropped(self: *KeptSignOutRetryTask) u32 {
        const dropped = self.dropped.swap(0, .acq_rel);
        if (dropped != 0) {
            self.told.store(true, .release);
            self.told_or_stopping.set(io_mod.getIo());
        }
        return dropped;
    }

    /// A count the TUI did not tell yet stays in its record for the next
    /// retry to tell.
    fn stop(self: *KeptSignOutRetryTask) void {
        self.cancel.store(true, .seq_cst);
        self.told_or_stopping.set(io_mod.getIo());
        self.future.await(io_mod.getIo());
        std.heap.c_allocator.destroy(self);
    }
};

/// The launch credential lookup a run makes beside its start instead of
/// before it: the terminal after its first frame, `fx acp` and `fx ask`
/// while they start (`startup_credential_read`).
pub const StartupCredentialRequest = struct {
    provider: model_provider.ProviderId,
    preferred: ?credentials.Source,
    mode: credentials.LoadMode = .stored,

    /// Whether this lookup is the one a caller that reads `provider`'s
    /// credential with `preferred` in `mode` would make, compared as
    /// `credentials.resolveForProvider` reads `preferred`.
    pub fn answers(
        self: StartupCredentialRequest,
        provider: model_provider.ProviderId,
        preferred: ?credentials.Source,
        mode: credentials.LoadMode,
    ) bool {
        return self.provider.same_authority(provider) and self.mode == mode and
            std.meta.eql(credentials.effectivePreferred(self.provider, self.preferred), credentials.effectivePreferred(provider, preferred));
    }
};

const StartupCredentialOutcome = union(enum) {
    /// The credential, when present, is owned by `std.heap.c_allocator`.
    resolved: credentials.Resolution,
    failed: anyerror,

    pub fn deinit(self: *StartupCredentialOutcome) void {
        switch (self.*) {
            .resolved => |*resolution| if (resolution.credential) |*credential| {
                credential.deinit(std.heap.c_allocator);
                resolution.credential = null;
            },
            .failed => {},
        }
    }
};

/// Runs the launch credential resolution on a worker so the first frame does
/// not wait for Keychain reads. Only the worker writes `outcome` and `binding`;
/// the main thread reads them after the release/acquire completion and join.
const StartupCredentialTask = struct {
    secret_store: host.SecretStore,
    request: StartupCredentialRequest,
    binding: oauth_session.RouteBinding = .init(),
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = .init(false),
    outcome: StartupCredentialOutcome = .{ .resolved = .{} },

    fn start(
        secret_store: host.SecretStore,
        request: StartupCredentialRequest,
        initial_binding: ?*oauth_session.RouteBinding,
    ) !*StartupCredentialTask {
        const alloc = std.heap.c_allocator;
        const task = try alloc.create(StartupCredentialTask);
        errdefer alloc.destroy(task);
        task.* = .{ .secret_store = secret_store, .request = request };
        if (initial_binding) |src| task.binding.copyFrom(src);
        task.thread = try std.Thread.spawn(.{}, workerMain, .{task});
        return task;
    }

    fn workerMain(self: *StartupCredentialTask) void {
        defer self.done.store(true, .release);
        // Matches the blocking launch path: stored credentials only, no network.
        const resolution = credentials.resolveForProviderWith(
            std.heap.c_allocator,
            oauth_transport.unavailable_provider,
            self.secret_store,
            .stored,
            self.request.provider,
            self.request.preferred,
            &self.binding,
        ) catch |err| {
            self.outcome = .{ .failed = err };
            return;
        };
        self.outcome = .{ .resolved = resolution };
    }

    fn takeOutcome(self: *StartupCredentialTask, out_binding: ?*oauth_session.RouteBinding) StartupCredentialOutcome {
        if (self.thread) |thread| joinWorker(thread, &self.done);
        self.thread = null;
        if (out_binding) |dst| dst.copyFrom(&self.binding);
        const outcome = self.outcome;
        self.outcome = .{ .resolved = .{} };
        std.heap.c_allocator.destroy(self);
        return outcome;
    }

    /// Waits for the worker: a Keychain read cannot be interrupted, so this
    /// joins the same way an abandoned prompt credential refresh does.
    fn deinit(self: *StartupCredentialTask) void {
        var outcome = self.takeOutcome(null);
        outcome.deinit();
    }
};

pub const ProviderPreparationKind = std.meta.Tag(ProviderPreparationIntent);

pub const ProviderPreparationIntent = union(enum) {
    provider: struct {
        target: model_provider.ProviderId,
        allow_login: bool,
        origin: auth_transition.ProviderSwitchIntent,
        fallback: ?model_provider.ProviderId = null,
    },
    team: struct {
        index: usize,
        activate_gateway: bool,
    },

    /// Whether it changes the provider: a provider switch, or a team pick
    /// that turns AI Gateway on.
    pub fn switchesProvider(self: ProviderPreparationIntent) bool {
        return switch (self) {
            .provider => true,
            .team => |team| team.activate_gateway,
        };
    }
};

/// How long team preparation waits for a slower `/credits` reply after
/// `/models` finishes, so a stalled credits check never blocks login (`RULES.md` R2.3).
pub const default_team_credits_wait_ms: i64 = 1_500;
const team_credits_poll_ms: u64 = 10;

pub const ProviderPreparationInput = struct {
    intent: ProviderPreparationIntent,
    catalog_provider: model_catalog.Provider,
    credits_provider: ?gateway_provider.CreditsProvider = null,
    team_credits_wait_ms: i64 = default_team_credits_wait_ms,
    models_path: []const u8,
    preferred_source: ?credentials.Source = null,
    primary_model: ?[]const u8 = null,
    preferred_model: ?[]const u8 = null,
    candidate: ?credentials.Credential = null,

    pub fn target(self: ProviderPreparationInput) model_provider.ProviderId {
        return switch (self.intent) {
            .provider => |request| request.target,
            .team => .gateway,
        };
    }
};

fn cloneOAuthSession(alloc: Allocator, session: oauth_session.Session) Allocator.Error!oauth_session.Session {
    const issuer = try alloc.dupe(u8, session.issuer);
    errdefer alloc.free(issuer);
    const client_id = try alloc.dupe(u8, session.client_id);
    errdefer alloc.free(client_id);
    const access_token = try alloc.dupe(u8, session.access_token);
    errdefer secret.zeroAndFree(alloc, access_token);
    const refresh_token = try alloc.dupe(u8, session.refresh_token);
    errdefer secret.zeroAndFree(alloc, refresh_token);
    const scope = try alloc.dupe(u8, session.scope);
    errdefer alloc.free(scope);
    const token_type = try alloc.dupe(u8, session.token_type);
    errdefer alloc.free(token_type);
    const team_slug = if (session.team_slug) |value| try alloc.dupe(u8, value) else null;
    errdefer if (team_slug) |value| alloc.free(value);
    const team_id = if (session.team_id) |value| try alloc.dupe(u8, value) else null;
    errdefer if (team_id) |value| alloc.free(value);
    const account_id = if (session.account_id) |value| try alloc.dupe(u8, value) else null;
    errdefer if (account_id) |value| alloc.free(value);
    const fx_account = if (session.fx_account) |value| try alloc.dupe(u8, value) else null;
    return .{
        .issuer = issuer,
        .client_id = client_id,
        .access_token = access_token,
        .refresh_token = refresh_token,
        .expires_at_ms = session.expires_at_ms,
        .scope = scope,
        .token_type = token_type,
        .team_slug = team_slug,
        .team_id = team_id,
        .account_id = account_id,
        .fx_account = fx_account,
    };
}

/// Owns the preparation inputs and outcome until the event loop consumes it.
/// Provider capabilities must outlive the task. Only the worker writes results;
/// the main thread reads them after the release/acquire completion and join.
pub const ProviderPreparation = struct {
    alloc: Allocator,
    input: ProviderPreparationInput,
    transport: oauth_transport.Provider,
    secret_store: host.SecretStore,
    host_managed: bool,
    binding: ?*oauth_session.RouteBinding = null,
    /// Cloned from `Runtime.team_selection` at start when preparing a team
    /// choice so `run` can refresh an expiring session off the input loop.
    team_session: ?oauth_session.Session = null,
    team_refreshed_at_ms: ?i64 = null,
    team_session_token_digest: ?[std.crypto.hash.sha2.Sha256.digest_length]u8 = null,
    /// Updated session and refresh timestamp when `run` refreshed `team_session`.
    /// Apply to the live `TeamSelection` via `takeRefreshedTeamSession` before
    /// calling `TeamSelection.selectWith` so `SessionChanged` is not triggered.
    refreshed_team_session: ?oauth_session.Session = null,
    refreshed_team_at_ms: ?i64 = null,
    thread: ?std.Thread = null,
    cancel_requested: std.atomic.Value(bool) = .init(false),
    credits_cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    credential: ?credentials.Credential = null,
    catalog: ?model_catalog.ProviderResult = null,
    credits: ?output_contracts.CreditsSnapshot = null,
    failure: ?anyerror = null,
    /// When the main thread started it, for the activity row's clock.
    started_ms: i64 = 0,

    fn start(alloc: Allocator, runtime: *Runtime, input: ProviderPreparationInput) !*ProviderPreparation {
        const self = try alloc.create(ProviderPreparation);
        self.* = .{
            .alloc = alloc,
            .input = input,
            .transport = runtime.oauth_transport,
            .secret_store = runtime.secret_store,
            .host_managed = runtime.isHostManaged(),
            .binding = runtime.routeBinding(),
        };
        self.input.primary_model = null;
        self.input.preferred_model = null;
        self.input.candidate = null;
        self.input.models_path = "";
        errdefer self.deinit();
        self.input.models_path = try alloc.dupe(u8, input.models_path);
        if (input.primary_model) |value| self.input.primary_model = try alloc.dupe(u8, value);
        if (input.preferred_model) |value| self.input.preferred_model = try alloc.dupe(u8, value);
        if (input.candidate) |candidate| self.input.candidate = try candidate.clone(alloc);
        if (input.intent == .team and input.candidate != null and input.candidate.?.source == .fx_login) {
            if (runtime.loadedTeamSelection()) |selection| {
                if (selection.session) |session| {
                    if (std.mem.eql(u8, session.access_token, input.candidate.?.token)) {
                        self.team_session = try cloneOAuthSession(alloc, session);
                        self.team_refreshed_at_ms = selection.refreshed_at_ms;
                        var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
                        std.crypto.hash.sha2.Sha256.hash(session.access_token, &digest, .{});
                        self.team_session_token_digest = digest;
                    }
                }
            }
        }
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }

    const TeamCreditsTask = struct {
        alloc: Allocator,
        provider: gateway_provider.CreditsProvider,
        credential: ?[]const u8,
        credential_source: credentials.Source,
        tenant: ?[]const u8,
        cancel_flag: *std.atomic.Value(bool),
        done: std.atomic.Value(bool) = .init(false),
        snapshot: output_contracts.CreditsSnapshot = .{},

        fn run(task: *TeamCreditsTask) void {
            task.snapshot = task.provider.fetch(task.alloc, .{
                .credential = task.credential,
                .credential_source = task.credential_source,
                .tenant = task.tenant,
                .cancel_flag = task.cancel_flag,
            });
            task.done.store(true, .release);
        }
    };

    fn run(self: *ProviderPreparation) void {
        defer self.done.store(true, .release);
        if (self.cancel_requested.load(.seq_cst)) return;
        if (self.input.candidate) |candidate| {
            self.credential = candidate;
            self.input.candidate = null;
            if (self.input.intent == .team and !self.host_managed and candidate.source == .fx_login) {
                if (self.team_session) |session| {
                    self.team_session = null;
                    var transport: oauth_transport.Cancellable = .{ .inner = self.transport, .cancel_flag = &self.cancel_requested };
                    var temp: login_flow.TeamSelection = .{
                        .session = session,
                        .refreshed_at_ms = self.team_refreshed_at_ms,
                    };
                    defer temp.deinit(self.alloc);
                    const refreshed = temp.refreshIfNeededWith(self.alloc, transport.provider(), self.binding) catch |err| {
                        self.failure = err;
                        return;
                    };
                    if (refreshed) {
                        const updated = temp.session.?;
                        const new_token = self.alloc.dupe(u8, updated.access_token) catch |err| {
                            self.failure = err;
                            return;
                        };
                        const new_account_id: ?[]u8 = if (updated.account_id) |id|
                            self.alloc.dupe(u8, id) catch |err| {
                                secret.zeroAndFree(self.alloc, new_token);
                                self.failure = err;
                                return;
                            }
                        else
                            null;
                        if (self.credential) |*cred| {
                            secret.zeroAndFree(self.alloc, cred.token);
                            cred.token = new_token;
                            if (cred.account_id) |old_id| self.alloc.free(old_id);
                            cred.account_id = new_account_id;
                            cred.refresh_after_ms = credentials.credentialRefreshAfterMs(updated.expires_at_ms, temp.refreshed_at_ms);
                        } else {
                            secret.zeroAndFree(self.alloc, new_token);
                            if (new_account_id) |id| self.alloc.free(id);
                        }
                        self.refreshed_team_session = updated;
                        temp.session = null;
                        self.refreshed_team_at_ms = temp.refreshed_at_ms;
                    }
                }
            }
        } else if (!self.host_managed) {
            var transport: oauth_transport.Cancellable = .{ .inner = self.transport, .cancel_flag = &self.cancel_requested };
            self.credential = prepareCredentialWith(
                self.alloc,
                transport.provider(),
                self.secret_store,
                self.input.target(),
                self.input.preferred_source,
                self.binding,
            ) catch |err| {
                self.failure = err;
                return;
            };
            if (self.credential == null) return;
        }
        if (self.cancel_requested.load(.seq_cst)) return;
        // A sign-in such as a saved login's team goes to no Gateway address
        // while the gateway endpoint is set, so neither the credits lookup
        // nor the catalog request starts.
        if (self.input.target() == .gateway and !self.host_managed and credentials.gatewayEndpointRefuses(self.credential.?.source)) {
            self.failure = error.GatewayEndpointInUse;
            return;
        }
        const access: credentials.CatalogAccess = if (self.host_managed)
            .host_managed
        else
            credentials.catalogAccessForCredentialAndAccount(
                self.credential.?.source,
                self.credential.?.token,
                self.credential.?.gatewayTeam(),
                self.credential.?.accountId(),
            );

        var credits_task: TeamCreditsTask = undefined;
        var credits_future: ?std.Io.Future(void) = null;
        if (comptime !builtin.single_threaded) {
            if (self.input.intent == .team and !self.host_managed) {
                if (self.input.credits_provider) |credits_provider| {
                    if (self.credential) |credential| {
                        credits_task = .{
                            .alloc = self.alloc,
                            .provider = credits_provider,
                            .credential = credential.token,
                            .credential_source = credential.source,
                            .tenant = credential.gatewayTeam(),
                            .cancel_flag = &self.credits_cancel,
                        };
                        credits_future = io_mod.getIo().concurrent(TeamCreditsTask.run, .{&credits_task}) catch null;
                    }
                }
            }
        }
        defer if (credits_future) |*future| {
            self.credits_cancel.store(true, .seq_cst);
            future.await(io_mod.getIo());
            credits_task.snapshot.deinit(self.alloc);
        };

        self.catalog = self.input.catalog_provider.fetch(self.alloc, .{
            .access = access,
            .endpoint = self.input.models_path,
            .cancel_flag = &self.cancel_requested,
            .view = .picker,
        }) catch |err| {
            self.failure = err;
            return;
        };

        if (credits_future) |*future| {
            const catalog_ok = self.catalog != null and self.catalog.? == .catalog;
            if (catalog_ok and !self.cancel_requested.load(.seq_cst)) {
                const deadline = io_mod.awakeMilliTimestamp() + self.input.team_credits_wait_ms;
                while (!credits_task.done.load(.acquire)) {
                    if (self.cancel_requested.load(.seq_cst) or io_mod.awakeMilliTimestamp() >= deadline) {
                        self.credits_cancel.store(true, .seq_cst);
                        break;
                    }
                    // Poll the concurrent credits task until it finishes or hits the wait budget (RULES.md R2.3).
                    io_mod.sleep(team_credits_poll_ms * std.time.ns_per_ms);
                }
            } else {
                self.credits_cancel.store(true, .seq_cst);
            }
            const finished_in_time = credits_task.done.load(.acquire) and catalog_ok and !self.cancel_requested.load(.seq_cst);
            future.await(io_mod.getIo());
            credits_future = null;
            if (finished_in_time) {
                self.credits = credits_task.snapshot;
            } else {
                credits_task.snapshot.deinit(self.alloc);
            }
        }
    }

    pub fn requestCancel(self: *ProviderPreparation) void {
        self.credits_cancel.store(true, .seq_cst);
        if (!self.cancel_requested.swap(true, .seq_cst)) {
            debug_trace.logf("auth", "provider preparation cancelled target={t}", .{self.input.target()});
        }
    }

    /// Moves a refreshed team session produced by `run` into `selection` when
    /// `selection.session` still matches the token cloned at start, updating
    /// `selection.refreshed_at_ms` so `selectWith` does not report
    /// `SessionChanged`. Returns false when no refresh ran or the selection
    /// was replaced. `alloc` must match `self.alloc` and `selection`'s owner.
    pub fn takeRefreshedTeamSession(
        self: *ProviderPreparation,
        alloc: Allocator,
        selection: *login_flow.TeamSelection,
    ) bool {
        const refreshed = self.refreshed_team_session orelse return false;
        if (self.team_session_token_digest) |expected| {
            const current = selection.session orelse return false;
            var actual: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(current.access_token, &actual, .{});
            if (!std.mem.eql(u8, &expected, &actual)) return false;
        }
        self.refreshed_team_session = null;
        if (selection.session) |*old| old.deinit(alloc);
        selection.session = refreshed;
        selection.refreshed_at_ms = self.refreshed_team_at_ms;
        return true;
    }

    pub fn deinit(self: *ProviderPreparation) void {
        if (self.thread) |thread| {
            self.requestCancel();
            joinWorker(thread, &self.done);
        }
        if (self.credential) |*credential| credential.deinit(self.alloc);
        if (self.input.candidate) |*credential| credential.deinit(self.alloc);
        if (self.team_session) |*session| session.deinit(self.alloc);
        if (self.refreshed_team_session) |*session| session.deinit(self.alloc);
        if (self.catalog) |*result| switch (result.*) {
            .catalog => |*catalog| model_catalog.freeModelCatalog(self.alloc, catalog),
            .failure => {},
        };
        if (self.credits) |*snapshot| snapshot.deinit(self.alloc);
        if (self.input.primary_model) |value| self.alloc.free(value);
        if (self.input.preferred_model) |value| self.alloc.free(value);
        self.alloc.free(self.input.models_path);
        const alloc = self.alloc;
        alloc.destroy(self);
    }
};

const PreparationTestCatalog = struct {
    entered: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),
    cancelled: std.atomic.Value(bool) = .init(false),
    /// Runs until released however it is cancelled, as a sign-in refresh does.
    ignores_cancel: bool = false,

    fn provider(self: *PreparationTestCatalog) model_catalog.Provider {
        return .{ .context = self, .fetch_fn = fetch };
    }

    fn fetch(raw: ?*anyopaque, alloc: Allocator, input: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
        const self: *PreparationTestCatalog = @ptrCast(@alignCast(raw.?));
        self.entered.store(true, .release);
        while (!self.release.load(.acquire)) {
            if (!self.ignores_cancel and input.cancel_flag.?.load(.seq_cst)) {
                self.cancelled.store(true, .release);
                return .{ .failure = .{ .category = .cancellation } };
            }
            io_mod.sleep(std.time.ns_per_ms);
        }
        var catalog: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
        errdefer model_catalog.freeModelCatalog(alloc, &catalog);
        const id = try alloc.dupe(u8, "test/prepared");
        errdefer alloc.free(id);
        const model_type = try alloc.dupe(u8, "language");
        errdefer alloc.free(model_type);
        try catalog.append(alloc, .{ .id = id, .model_type = model_type });
        return .{ .catalog = catalog };
    }
};

/// Frees a preparation that `leaveProviderPreparationForExit` left running,
/// once it ends; the caller releases its catalog first. A preparation the
/// runtime still holds, as when the exit kept it, is left for the runtime's
/// deinit, so it is freed once.
fn finishPreparationLeftForExit(runtime: *const Runtime, task: *ProviderPreparation) void {
    if (runtime.provider_preparation == task) return;
    for (runtime.cancelled_provider_preparations.items) |held| {
        if (held == task) return;
    }
    // A failed yield only spins once more.
    while (!task.done.load(.acquire)) std.Thread.yield() catch {};
    task.deinit();
}

fn waitForPreparationTest(flag: *const std.atomic.Value(bool)) !void {
    const deadline = io_mod.milliTimestamp() + 5000;
    while (!flag.load(.acquire)) {
        if (io_mod.milliTimestamp() >= deadline) return error.TestUnexpectedResult;
        io_mod.sleep(std.time.ns_per_ms);
    }
}

test "provider preparation owns inputs and transfers its result once" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    var catalog: PreparationTestCatalog = .{};
    var candidate: credentials.Credential = .{ .source = .ai_gateway_api_key, .token = try alloc.dupe(u8, "original-key") };
    const preferred = try alloc.dupe(u8, "test/prepared");
    try runtime.beginProviderPreparation(alloc, .{
        .intent = .{ .provider = .{ .target = .gateway, .allow_login = false, .origin = .manual } },
        .catalog_provider = catalog.provider(),
        .models_path = "/models",
        .candidate = candidate,
        .preferred_model = preferred,
    });
    candidate.deinit(alloc);
    alloc.free(preferred);
    try waitForPreparationTest(&catalog.entered);
    try std.testing.expect(runtime.takeProviderPreparation() == null);
    catalog.release.store(true, .release);
    try waitForPreparationTest(&runtime.provider_preparation.?.done);
    const prepared = runtime.takeProviderPreparation().?;
    defer prepared.deinit();
    try std.testing.expectEqualStrings("original-key", prepared.credential.?.token);
    try std.testing.expectEqualStrings("test/prepared", prepared.input.preferred_model.?);
    try std.testing.expectEqualStrings("test/prepared", prepared.catalog.?.catalog.items[0].id);
    try std.testing.expect(!runtime.providerPreparationPending());
    try std.testing.expect(runtime.takeProviderPreparation() == null);
    try std.testing.expect(runtime.credentialSource() == null);
}

test "provider preparation cancellation reaches blocked transport and teardown joins it" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    var catalog: PreparationTestCatalog = .{};
    const candidate: credentials.Credential = .{ .source = .ai_gateway_api_key, .token = @constCast("key") };
    try runtime.beginProviderPreparation(alloc, .{
        .intent = .{ .provider = .{ .target = .gateway, .allow_login = false, .origin = .manual } },
        .catalog_provider = catalog.provider(),
        .models_path = "/models",
        .candidate = candidate,
    });
    try waitForPreparationTest(&catalog.entered);
    try std.testing.expect(runtime.cancelProviderPreparation());
    runtime.stopProviderPreparation();
    try std.testing.expect(catalog.cancelled.load(.acquire));
    try std.testing.expect(!runtime.providerPreparationPending());
    runtime.stopProviderPreparation();
}

test "a running provider preparation tells when it started and what it switches to, until a cancel" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    try std.testing.expectEqual(@as(?i64, null), runtime.providerPreparationStartedMs());
    try std.testing.expectEqual(@as(?ProviderPreparationIntent, null), runtime.providerPreparationIntent());
    try std.testing.expectEqual(@as(?ProviderPreparationIntent, null), runtime.pickerView().preparation);

    var catalog: PreparationTestCatalog = .{};
    const candidate: credentials.Credential = .{ .source = .ai_gateway_api_key, .token = @constCast("key") };
    const before_ms = io_mod.milliTimestamp();
    try runtime.beginProviderPreparation(alloc, .{
        .intent = .{ .provider = .{ .target = .gateway, .allow_login = false, .origin = .manual } },
        .catalog_provider = catalog.provider(),
        .models_path = "/models",
        .candidate = candidate,
    });
    defer runtime.stopProviderPreparation();
    try waitForPreparationTest(&catalog.entered);
    const started_ms = runtime.providerPreparationStartedMs() orelse return error.TestExpectedStart;
    try std.testing.expect(started_ms >= before_ms and started_ms <= io_mod.milliTimestamp());
    try std.testing.expect(runtime.providerPreparationIntent().?.provider.target == .gateway);
    try std.testing.expectEqualStrings(pending_choice_label, runtime.pickerView().choiceDescription(.{ .provider = .gateway }));

    // A cancelled switch is no longer the person's to wait for.
    try std.testing.expect(runtime.cancelProviderPreparation());
    try std.testing.expectEqual(@as(?i64, null), runtime.providerPreparationStartedMs());
    try std.testing.expectEqual(@as(?ProviderPreparationIntent, null), runtime.providerPreparationIntent());
    try std.testing.expectEqual(@as(?ProviderPreparationIntent, null), runtime.pickerView().preparation);
}

test "provider preparation at exit is cancelled and left running instead of waited for" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    var catalog: PreparationTestCatalog = .{ .ignores_cancel = true };
    // Released before a failed check waits for the task.
    defer catalog.release.store(true, .release);
    const candidate: credentials.Credential = .{ .source = .ai_gateway_api_key, .token = @constCast("key") };
    try runtime.beginProviderPreparation(alloc, .{
        .intent = .{ .provider = .{ .target = .gateway, .allow_login = false, .origin = .manual } },
        .catalog_provider = catalog.provider(),
        .models_path = "/models",
        .candidate = candidate,
    });
    try waitForPreparationTest(&catalog.entered);
    const task = runtime.provider_preparation.?;

    runtime.leaveProviderPreparationForExit();
    // The process would end here; the test lets the task finish and frees it,
    // also when a check below fails.
    defer {
        catalog.release.store(true, .release);
        finishPreparationLeftForExit(&runtime, task);
    }
    try std.testing.expect(!runtime.providerPreparationPending());
    try std.testing.expect(task.cancel_requested.load(.seq_cst));
    try std.testing.expect(!task.done.load(.acquire));
}

test "a cancelled provider switch ends at once while its sign-in refresh finishes and saves the new login" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    try home.store("stale-token", "team-id", 1);
    var transport: HeldRefreshTransport = .{};
    var runtime: Runtime = .{ .oauth_transport = transport.provider() };
    errdefer runtime.deinit(alloc);
    // Released before a failed check waits for the task.
    defer transport.release.store(true, .seq_cst);
    var catalog: PreparationTestCatalog = .{};
    catalog.release.store(true, .release);
    try runtime.beginProviderPreparation(alloc, .{
        .intent = .{ .provider = .{ .target = .gateway, .allow_login = false, .origin = .manual } },
        .catalog_provider = catalog.provider(),
        .models_path = "/models",
        .preferred_source = .fx_login,
    });
    try waitForPreparationTest(&transport.token_request_seen);

    // Esc while the token request is on the wire: the switch ends at once,
    // and the refresh, which is never cut off, keeps running.
    try std.testing.expect(runtime.cancelProviderPreparation());
    try std.testing.expect(runtime.takeCancelledProviderPreparation());
    try std.testing.expect(!runtime.providerPreparationPending());
    try std.testing.expectEqual(@as(usize, 1), runtime.cancelled_provider_preparations.items.len);
    try std.testing.expect(!transport.token_request_cancellable.load(.seq_cst));
    // The refresh can hold the login's lock until it ends.
    try std.testing.expect(runtime.signInRefreshFinishing());

    // Once it ends, the new login is saved and the runtime frees it.
    const task = runtime.cancelled_provider_preparations.items[0];
    transport.release.store(true, .seq_cst);
    try waitForPreparationTest(&task.done);
    try std.testing.expect(!runtime.signInRefreshFinishing());
    try std.testing.expectEqual(@as(usize, 0), runtime.cancelled_provider_preparations.items.len);
    runtime.deinit(alloc);
    var stored = (try readStoredCredential(alloc, .{ .source = .fx_login, .team = "team-id" })).?;
    defer stored.deinit(alloc);
    try std.testing.expectEqualStrings("renewed-token", stored.token);
}

test "a cancelled provider preparation that already finished is freed at once" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    var catalog: PreparationTestCatalog = .{};
    catalog.release.store(true, .release);
    try runtime.beginProviderPreparation(alloc, .{
        .intent = .{ .provider = .{ .target = .gateway, .allow_login = false, .origin = .manual } },
        .catalog_provider = catalog.provider(),
        .models_path = "/models",
        .candidate = .{ .source = .ai_gateway_api_key, .token = @constCast("key") },
    });
    try waitForPreparationTest(&runtime.provider_preparation.?.done);
    try std.testing.expect(!runtime.takeCancelledProviderPreparation());
    try std.testing.expect(runtime.cancelProviderPreparation());
    try std.testing.expect(runtime.takeCancelledProviderPreparation());
    try std.testing.expect(!runtime.providerPreparationPending());
    try std.testing.expectEqual(@as(usize, 0), runtime.cancelled_provider_preparations.items.len);
}

test "process exit leaves a cancelled provider preparation running instead of waiting for it" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    var catalog: PreparationTestCatalog = .{ .ignores_cancel = true };
    // Released before a failed check waits for the task.
    defer catalog.release.store(true, .release);
    try runtime.beginProviderPreparation(alloc, .{
        .intent = .{ .provider = .{ .target = .gateway, .allow_login = false, .origin = .manual } },
        .catalog_provider = catalog.provider(),
        .models_path = "/models",
        .candidate = .{ .source = .ai_gateway_api_key, .token = @constCast("key") },
    });
    try waitForPreparationTest(&catalog.entered);
    const task = runtime.provider_preparation.?;
    try std.testing.expect(runtime.cancelProviderPreparation());
    try std.testing.expect(runtime.takeCancelledProviderPreparation());

    runtime.leaveProviderPreparationForExit();
    // The process would end here; the test lets the task finish and frees it,
    // also when a check below fails.
    defer {
        catalog.release.store(true, .release);
        finishPreparationLeftForExit(&runtime, task);
    }
    try std.testing.expectEqual(@as(usize, 0), runtime.cancelled_provider_preparations.items.len);
    try std.testing.expect(!task.done.load(.acquire));
}

test "provider preparation cleanup after exit leaves a preparation the runtime still holds to its deinit, which frees it once" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    // Runs on through its cancel, so the runtime keeps it as cancelled.
    var cancelled_catalog: PreparationTestCatalog = .{ .ignores_cancel = true };
    var running_catalog: PreparationTestCatalog = .{};
    // Released before a failed check waits for the tasks.
    defer cancelled_catalog.release.store(true, .release);
    defer running_catalog.release.store(true, .release);
    try runtime.beginProviderPreparation(alloc, .{
        .intent = .{ .provider = .{ .target = .gateway, .allow_login = false, .origin = .manual } },
        .catalog_provider = cancelled_catalog.provider(),
        .models_path = "/models",
        .candidate = .{ .source = .ai_gateway_api_key, .token = @constCast("key") },
    });
    try waitForPreparationTest(&cancelled_catalog.entered);
    const cancelled = runtime.provider_preparation.?;
    try std.testing.expect(runtime.cancelProviderPreparation());
    try std.testing.expect(runtime.takeCancelledProviderPreparation());
    try runtime.beginProviderPreparation(alloc, .{
        .intent = .{ .provider = .{ .target = .gateway, .allow_login = false, .origin = .manual } },
        .catalog_provider = running_catalog.provider(),
        .models_path = "/models",
        .candidate = .{ .source = .ai_gateway_api_key, .token = @constCast("key") },
    });
    const running = runtime.provider_preparation.?;
    // Both end first, and the cleanup must still leave them to the deinit.
    cancelled_catalog.release.store(true, .release);
    running_catalog.release.store(true, .release);
    try waitForPreparationTest(&cancelled.done);
    try waitForPreparationTest(&running.done);

    finishPreparationLeftForExit(&runtime, cancelled);
    finishPreparationLeftForExit(&runtime, running);
    try std.testing.expectEqual(@as(usize, 1), runtime.cancelled_provider_preparations.items.len);
    try std.testing.expect(runtime.cancelled_provider_preparations.items[0] == cancelled);
    try std.testing.expect(runtime.provider_preparation == running);
}

test "provider preparation retains cancellation when a result wins the transport race" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    var catalog: PreparationTestCatalog = .{};
    catalog.release.store(true, .release);
    try runtime.beginProviderPreparation(alloc, .{
        .intent = .{ .provider = .{ .target = .gateway, .allow_login = false, .origin = .manual } },
        .catalog_provider = catalog.provider(),
        .models_path = "/models",
        .candidate = .{ .source = .ai_gateway_api_key, .token = @constCast("key") },
    });
    try waitForPreparationTest(&runtime.provider_preparation.?.done);
    try std.testing.expect(runtime.cancelProviderPreparation());
    const prepared = runtime.takeProviderPreparation().?;
    defer prepared.deinit();
    try std.testing.expect(prepared.cancel_requested.load(.seq_cst));
    try std.testing.expect(prepared.catalog.? == .catalog);
    try std.testing.expect(runtime.credentialSource() == null);
}

test "provider preparation is invalidated by a credential authority change" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    var catalog: PreparationTestCatalog = .{};
    try runtime.beginProviderPreparation(alloc, .{
        .intent = .{ .provider = .{ .target = .gateway, .allow_login = false, .origin = .manual } },
        .catalog_provider = catalog.provider(),
        .models_path = "/models",
        .candidate = .{ .source = .ai_gateway_api_key, .token = @constCast("old-key") },
    });
    try waitForPreparationTest(&catalog.entered);
    var replacement: credentials.Credential = .{ .source = .stored_key, .token = try alloc.dupe(u8, "replacement-key") };
    defer replacement.deinit(alloc);
    _ = runtime.adoptCredential(alloc, &replacement);
    try waitForPreparationTest(&runtime.provider_preparation.?.done);
    const prepared = runtime.takeProviderPreparation().?;
    defer prepared.deinit();
    try std.testing.expect(prepared.cancel_requested.load(.seq_cst));
    try std.testing.expectEqual(credentials.Source.stored_key, runtime.credentialSource().?);
    try std.testing.expectEqualStrings("replacement-key", runtime.selected_credential.?.token);
}

const InventoryRefreshTask = struct {
    alloc: Allocator,
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    action: InventoryRefreshAction,
    deps: InventoryRefreshDeps,
    inventory: ?SourceInventory = null,
    failure: ?anyerror = null,

    fn start(
        alloc: Allocator,
        action: InventoryRefreshAction,
        deps: InventoryRefreshDeps,
    ) !*InventoryRefreshTask {
        const task = try alloc.create(InventoryRefreshTask);
        task.* = .{
            .alloc = alloc,
            .action = action,
            .deps = deps,
        };
        task.thread = std.Thread.spawn(.{}, workerMain, .{task}) catch |err| {
            alloc.destroy(task);
            return err;
        };
        return task;
    }

    fn workerMain(self: *InventoryRefreshTask) void {
        self.inventory = SourceInventory.detect(self.alloc, self.deps.ctx, self.deps.probe) catch |err| {
            self.failure = err;
            self.done.store(true, .release);
            return;
        };
        self.done.store(true, .release);
    }

    fn deinit(self: *InventoryRefreshTask) void {
        if (self.thread) |thread| joinWorker(thread, &self.done);
        const alloc = self.alloc;
        alloc.destroy(self);
    }
};

/// What a team list was loaded for, so its result resumes the screen that
/// asked for it.
const TeamListPurpose = enum { change_team, provider_picker };

/// Asks AI Gateway for one team's model list, the request that tells fx
/// whether it can use the team (`login_flow.checkTeams`).
pub const GatewayTeamCheck = struct {
    catalog_provider: model_catalog.Provider,
    models_path: []const u8,

    pub fn checker(self: *const GatewayTeamCheck) login_flow.TeamChecker {
        return .{ .context = @constCast(self), .check_fn = check };
    }

    fn check(
        raw: ?*anyopaque,
        alloc: Allocator,
        credential: credentials.Credential,
        cancel_flag: *std.atomic.Value(bool),
    ) Allocator.Error!team_readiness.Answer {
        const self: *const GatewayTeamCheck = @ptrCast(@alignCast(raw.?));
        const access = credentials.catalogAccessForCredentialAndAccount(credential.source, credential.token, credential.gatewayTeam(), credential.accountId());
        var result = try self.catalog_provider.fetch(alloc, .{
            .access = access,
            .endpoint = self.models_path,
            .cancel_flag = cancel_flag,
            .view = .picker,
        });
        switch (result) {
            .catalog => |*catalog| {
                const count = catalog.items.len;
                model_catalog.freeModelCatalog(alloc, catalog);
                return .{ .models = count };
            },
            .failure => |failure| return answerOfCatalogFailure(failure),
        }
    }
};

/// A team sign-in in progress: the team it is for, and the old login's
/// teams with what fx knew about them, so fx can name the teams the new
/// login loses (`team_readiness.lostWithNewLogin`).
pub const TeamSignInRequest = struct {
    target: login_flow.Team,
    old_teams: std.ArrayList(login_flow.Team) = .empty,
    /// Set when the user cancelled or left the sign-in stage after `SaveGate`
    /// had already entered `.saving`; kept attached until the save settles.
    cancel_requested: bool = false,

    /// Copies `target` and `old_teams` from a loaded team list.
    pub fn init(alloc: Allocator, target: login_flow.Team, old_teams: []const login_flow.Team) Allocator.Error!TeamSignInRequest {
        var request: TeamSignInRequest = .{ .target = try target.clone(alloc) };
        errdefer request.deinit(alloc);
        try request.old_teams.ensureTotalCapacityPrecise(alloc, old_teams.len);
        for (old_teams) |team| request.old_teams.appendAssumeCapacity(try team.clone(alloc));
        return request;
    }

    pub fn deinit(self: *TeamSignInRequest, alloc: Allocator) void {
        self.target.deinit(alloc);
        for (self.old_teams.items) |*team| team.deinit(alloc);
        self.old_teams.deinit(alloc);
        self.* = undefined;
    }
};

/// A `GatewayTeamCheck` on the heap with its own `models_path`, for a
/// team sign-in's worker; `login_flow` frees it when the sign-in ends.
fn boxTeamCheck(alloc: Allocator, check: GatewayTeamCheck) Allocator.Error!*GatewayTeamCheck {
    const box = try alloc.create(GatewayTeamCheck);
    errdefer alloc.destroy(box);
    box.* = .{ .catalog_provider = check.catalog_provider, .models_path = try alloc.dupe(u8, check.models_path) };
    return box;
}

fn freeBoxedTeamCheck(raw: ?*anyopaque, alloc: Allocator) void {
    const box: *GatewayTeamCheck = @ptrCast(@alignCast(raw orelse return));
    alloc.free(box.models_path);
    alloc.destroy(box);
}

/// The answer a failed model list request gives a team check. Only a
/// status AI Gateway sent as its answer counts: a reply cut off or not
/// readable, even after a 200, is no answer, so it never refuses a team
/// (`tests/tla/team_readiness/TeamPick.tla` PassingNeverRefused).
pub fn answerOfCatalogFailure(failure: model_catalog.Failure) team_readiness.Answer {
    switch (failure.category) {
        .transport, .cancellation, .malformed_response, .runtime => return .no_answer,
        .authentication, .rate_limited, .gateway_unavailable, .resource_exhausted, .http_status => {},
    }
    if (failure.http_status) |status| {
        const code: u16 = @backingInt(status);
        if (code >= 200 and code < 300) return .no_answer;
        return .{ .http_status = code };
    }
    return switch (failure.category) {
        .authentication => .{ .http_status = 401 },
        .rate_limited => .{ .http_status = 429 },
        .gateway_unavailable => .{ .http_status = 503 },
        .resource_exhausted, .http_status, .transport, .cancellation, .malformed_response, .runtime => .no_answer,
    };
}

test "only a status AI Gateway answered with refuses a team; a reply fx could not read is no answer" {
    const Case = struct { failure: model_catalog.Failure, want: team_readiness.Answer };
    const cases = [_]Case{
        // A 200 whose body is not JSON, or is cut off after the headers.
        .{ .failure = .{ .category = .malformed_response, .http_status = @fromBackingInt(@intCast(200)) }, .want = .no_answer },
        .{ .failure = .{ .category = .transport, .http_status = @fromBackingInt(@intCast(200)) }, .want = .no_answer },
        .{ .failure = .{ .category = .malformed_response }, .want = .no_answer },
        .{ .failure = .{ .category = .transport }, .want = .no_answer },
        .{ .failure = .{ .category = .cancellation }, .want = .no_answer },
        .{ .failure = .{ .category = .runtime, .http_status = @fromBackingInt(@intCast(500)) }, .want = .no_answer },
        .{ .failure = .{ .category = .http_status, .http_status = @fromBackingInt(@intCast(204)) }, .want = .no_answer },
        // Answers AI Gateway sent keep their status.
        .{ .failure = .{ .category = .authentication, .http_status = @fromBackingInt(@intCast(403)) }, .want = .{ .http_status = 403 } },
        .{ .failure = .{ .category = .authentication }, .want = .{ .http_status = 401 } },
        .{ .failure = .{ .category = .rate_limited, .http_status = @fromBackingInt(@intCast(429)) }, .want = .{ .http_status = 429 } },
        .{ .failure = .{ .category = .gateway_unavailable }, .want = .{ .http_status = 503 } },
        .{ .failure = .{ .category = .http_status, .http_status = @fromBackingInt(@intCast(402)) }, .want = .{ .http_status = 402 } },
    };
    for (cases) |case| try std.testing.expectEqualDeep(case.want, answerOfCatalogFailure(case.failure));
    // The pick path refuses none of the unreadable answers.
    for (cases[0..7]) |case| {
        const next = team_readiness.afterAnswer(team_readiness.max_tries_per_team - 1, answerOfCatalogFailure(case.failure));
        try std.testing.expectEqualDeep(team_readiness.Next{ .settled = .{ .busy = .{ .http_status = 0 } } }, next);
    }
}

/// Lists the fx login's Vercel teams off the input loop, then checks each
/// team with AI Gateway. Listing can renew the session first, and every
/// step talks to the network.
const TeamListTask = struct {
    alloc: Allocator,
    transport: oauth_transport.Provider,
    purpose: TeamListPurpose,
    /// Owns `models_path`; null skips the team checks.
    check: ?GatewayTeamCheck,
    binding: ?*oauth_session.RouteBinding = null,
    future: std.Io.Future(void) = undefined,
    done: std.atomic.Value(bool) = .init(false),
    cancel: std.atomic.Value(bool) = .init(false),
    selection: anyerror!login_flow.TeamSelection = error.TeamListPending,

    fn start(
        alloc: Allocator,
        transport: oauth_transport.Provider,
        purpose: TeamListPurpose,
        check: ?GatewayTeamCheck,
        binding: ?*oauth_session.RouteBinding,
    ) !*TeamListTask {
        const task = try alloc.create(TeamListTask);
        errdefer alloc.destroy(task);
        var owned_check = check;
        if (owned_check) |*value| value.models_path = try alloc.dupe(u8, value.models_path);
        errdefer if (owned_check) |value| alloc.free(value.models_path);
        task.* = .{ .alloc = alloc, .transport = transport, .purpose = purpose, .check = owned_check, .binding = binding };
        task.future = try io_mod.getIo().concurrent(workerMain, .{task});
        return task;
    }

    fn workerMain(self: *TeamListTask) void {
        defer self.done.store(true, .release);
        var transport: oauth_transport.Cancellable = .{ .inner = self.transport, .cancel_flag = &self.cancel };
        self.selection = login_flow.loadTeamSelectionWith(self.alloc, transport.provider(), self.binding);
        const check = if (self.check) |*value| value else return;
        const selection = if (self.selection) |*value| value else |_| return;
        login_flow.checkTeams(self.alloc, selection, check.checker(), &self.cancel) catch |err| {
            debug_trace.logf("auth", "team checks stopped err={s}", .{@errorName(err)});
        };
    }

    /// Cancels the requests, awaits the task, and frees a list nobody took.
    fn deinit(self: *TeamListTask) void {
        self.cancel.store(true, .seq_cst);
        self.future.await(io_mod.getIo());
        if (self.selection) |*selection| selection.deinit(self.alloc) else |_| {}
        if (self.check) |value| self.alloc.free(value.models_path);
        self.alloc.destroy(self);
    }
};

const ApiKeyExitReason = enum {
    cancel,
    saved,
    screen_replacement,
    runtime_deinit,
};

const ManualCodeClearReason = enum {
    cancel,
    submitted,
    screen_replacement,
    runtime_deinit,
};

pub const Choice = union(enum) {
    provider: model_provider.ProviderId,
    source: credentials.Source,
    action: AcquisitionAction,
    team: usize,

    pub fn eql(self: Choice, other: Choice) bool {
        return switch (self) {
            .provider => |provider| switch (other) {
                .provider => |other_provider| provider.eql(other_provider),
                .source, .action, .team => false,
            },
            .source => |source| switch (other) {
                .source => |other_source| source == other_source,
                .provider, .action, .team => false,
            },
            .action => |action| switch (other) {
                .provider, .source, .team => false,
                .action => |other_action| action == other_action,
            },
            .team => |team| switch (other) {
                .provider, .source, .action => false,
                .team => |other_team| team == other_team,
            },
        };
    }
};

/// What a picker row or column says while the team list loads in the
/// background.
pub const team_list_loading_label = "loading teams...";

/// What the row of the provider or team a switch prepares for says until
/// the switch ends.
pub const pending_choice_label = "pending";

/// Whether a preparation switches to picker row `choice`: its provider, its
/// team's row in the loaded team list, and AI Gateway for a team pick that
/// turns it on.
pub fn preparationTargets(intent: ProviderPreparationIntent, choice: Choice) bool {
    return switch (intent) {
        .provider => |request| switch (choice) {
            .provider => |provider| provider.eql(request.target),
            .source, .action, .team => false,
        },
        .team => |team| switch (choice) {
            .team => |index| index == team.index,
            .provider => |provider| team.activate_gateway and provider == .gateway,
            .source, .action => false,
        },
    };
}

const google_plan_linked_details = [_][]const u8{
    "Sign out on this device: /logout google",
    "Disconnect Google Account: /logout google --disconnect",
    "Manage access: " ++ google_oauth.connections_url,
    "Help: " ++ google_oauth.plan_help_url,
};

/// The Google plan row while Google accounts are saved but none is active:
/// choosing it signs in, which picks the account to use.
const google_plan_none_active_label = "No Google account active · Sign in with Google (AI Ultra)";

pub const PickerView = struct {
    active: bool,
    available_sources: SourceSet,
    unavailable_sources: SourceSet = .empty,
    selected_choice: ?Choice,
    active_source: ?credentials.Source,
    active_provider: model_provider.ProviderId = .gateway,
    include_skip: bool,
    stage: PickerStage = .root,
    fx_login_session_available: bool = false,
    /// A team list is loading in the background for a picker.
    team_list_loading: bool = false,
    teams: []const login_flow.Team = &.{},
    current_team: ?[]const u8 = null,
    team_query: []const u8 = &.{},
    sign_in: login_flow.SignInSnapshot = .{},
    sign_in_source: credentials.Source = .fx_login,
    sign_in_code_visible: bool = false,
    sign_in_code_mask_count: usize = 0,
    api_key_mask_count: usize = 0,
    api_key_inline: bool = false,
    api_key_target: ApiKeyTarget = .gateway,
    api_key_backend_label: []const u8 = credentials.stored_key_backend_label,
    google_plan_label: []const u8 = "",
    google_plan_current_label: []const u8 = "",
    /// Google accounts are saved but none is active.
    google_saved_without_active: bool = false,
    /// The running preparation, whose rows say pending until the switch
    /// ends (`preparationTargets`).
    preparation: ?ProviderPreparationIntent = null,

    pub fn activeSourceLabel(self: PickerView) []const u8 {
        return sourceLabelOrMissing(self.active_source);
    }

    pub fn googlePlanLabel(self: PickerView) []const u8 {
        if (!self.available_sources.contains(.google_subscription)) {
            return if (self.google_saved_without_active) google_plan_none_active_label else "Sign in with Google (AI Ultra)";
        }
        return if (self.google_plan_label.len > 0) self.google_plan_label else "Google AI Ultra plan";
    }

    pub fn googlePlanCurrentLabel(self: PickerView) []const u8 {
        if (!self.available_sources.contains(.google_subscription)) {
            return if (self.google_saved_without_active) google_plan_none_active_label else "Sign in with Google (AI Ultra)";
        }
        return if (self.google_plan_current_label.len > 0) self.google_plan_current_label else "Google AI Ultra plan · current";
    }

    pub fn selectedDetailLines(self: PickerView) []const []const u8 {
        if (self.stage == .connections and
            self.available_sources.contains(.google_subscription) and
            self.selected_choice != null and
            self.selected_choice.?.eql(.{ .action = .google_login }))
        {
            return &google_plan_linked_details;
        }
        return &.{};
    }

    pub fn methodDetailLines(
        self: PickerView,
        provider: model_provider.ProviderId,
        method_slug: []const u8,
    ) []const []const u8 {
        if (provider == .google and
            std.ascii.eqlIgnoreCase(method_slug, "plan") and
            self.available_sources.contains(.google_subscription))
        {
            return &google_plan_linked_details;
        }
        return &.{};
    }

    pub fn choiceCount(self: PickerView) usize {
        return switch (self.stage) {
            .root => if (self.include_skip)
                connectionChoiceCount()
            else if (comptime host_target.is_wasm)
                3
            else
                4,
            .connections => connectionChoiceCount(),
            .provider => provider_picker_catalog.visible_providers.len,
            .sign_in, .api_key => 0,
            .change_team => teamFilter(self.teams, self.team_query).count(),
            .switch_credential => gatewaySourceCount(self.available_sources) + 1,
        };
    }

    pub fn choiceAt(self: PickerView, index: usize) ?Choice {
        return switch (self.stage) {
            .root => if (self.include_skip) connectionChoiceAt(index) else if (comptime host_target.is_wasm)
                switch (index) {
                    0 => .{ .action = .connections },
                    1 => .{ .action = .change_team },
                    2 => .{ .action = .switch_credential },
                    else => null,
                }
            else switch (index) {
                0 => .{ .action = .connections },
                1 => .{ .action = .switch_provider },
                2 => .{ .action = .change_team },
                3 => .{ .action = .switch_credential },
                else => null,
            },
            .connections => connectionChoiceAt(index),
            .provider => if (index < provider_picker_catalog.visible_providers.len)
                .{ .provider = provider_picker_catalog.visible_providers[index] }
            else
                null,
            .sign_in, .api_key => null,
            .change_team => if (teamFilter(self.teams, self.team_query).at(index)) |team_index| .{ .team = team_index } else null,
            .switch_credential => if (index < gatewaySourceCount(self.available_sources))
                .{ .source = gatewaySourceAtIndex(self.available_sources, index).? }
            else if (index == gatewaySourceCount(self.available_sources))
                .{ .action = .automatic }
            else
                null,
        };
    }

    pub fn choiceIsSelected(self: PickerView, choice: Choice) bool {
        const selected = self.selected_choice orelse return false;
        return selected.eql(choice);
    }

    pub fn selectedIndex(self: PickerView) usize {
        const selected = self.selected_choice orelse return 0;
        var index: usize = 0;
        while (self.choiceAt(index)) |choice| : (index += 1) {
            if (choice.eql(selected)) return index;
        }
        return 0;
    }

    pub fn choiceLabel(self: PickerView, choice: Choice) []const u8 {
        return switch (choice) {
            .provider => |provider| provider_catalog.label(provider),
            .source => |source| credentials.sourceLabel(source),
            .action => |action| switch (action) {
                .connections => "Connections",
                .login => "Sign in with Vercel",
                .chatgpt_login => "Sign in with Codex",
                .grok_login => "Sign in with Grok",
                .google_login => self.googlePlanLabel(),
                .gemini_api_key => "Gemini API key",
                .setup => if (self.include_skip) "Add an API key" else "API key",
                .change_team => "Change team",
                .switch_credential => "Switch credential",
                .switch_provider => "Switch provider",
                .automatic => "Automatic",
            },
            .team => |index| if (index < self.teams.len) self.teams[index].name else "",
        };
    }

    pub fn choiceDescription(self: PickerView, choice: Choice) []const u8 {
        if (self.preparation) |intent| {
            if (preparationTargets(intent, choice)) return pending_choice_label;
        }
        return switch (choice) {
            .provider => |provider| if (provider.eql(self.active_provider)) "current" else "available",
            .source => |source| if (self.active_source == source) "current" else "available",
            .action => |action| switch (action) {
                .connections => "",
                .login => if (self.fx_login_session_available) "connected" else "",
                .chatgpt_login => if (self.available_sources.contains(.chatgpt_subscription)) "connected" else "",
                .grok_login => if (self.available_sources.contains(.grok_subscription)) "connected" else "",
                .google_login => if (self.available_sources.contains(.google_subscription)) "connected" else "",
                .gemini_api_key => if (self.available_sources.contains(.gemini_api_key)) "connected" else "",
                .setup, .switch_credential, .switch_provider => "",
                .automatic => "use the first available source",
                .change_team => if (self.team_list_loading)
                    team_list_loading_label
                else if (self.fx_login_session_available)
                    "choose a team"
                else
                    "sign in first",
            },
            .team => |index| teamDetail: {
                // Why fx cannot use a team says more than "current".
                if (index < self.teams.len) {
                    const mark = team_readiness.rowMark(self.teams[index].state);
                    if (mark.len > 0) break :teamDetail mark;
                }
                break :teamDetail if (self.teamIsCurrent(index)) "current" else "";
            },
        };
    }

    pub fn choiceEnabled(self: PickerView, choice: Choice) bool {
        return switch (choice) {
            .action => |action| (action != .change_team or self.fx_login_session_available) and
                (action != .chatgpt_login or !host_target.is_wasm) and
                (action != .grok_login or !host_target.is_wasm) and
                (action != .google_login or !host_target.is_wasm) and
                (action != .gemini_api_key or !host_target.is_wasm),
            .provider, .source, .team => true,
        };
    }

    fn teamIsCurrent(self: PickerView, index: usize) bool {
        if (index >= self.teams.len) return false;
        const current = self.current_team orelse return false;
        const team = self.teams[index];
        return std.mem.eql(u8, current, team.id) or std.mem.eql(u8, current, team.slug);
    }
};

/// The sign-in rows a provider adds to the Welcome and Connections lists.
/// The WASM terminal signs in only to Vercel, through its host's device
/// login, so its other providers add none.
fn connectionActions(id: model_provider.ProviderId) []const AcquisitionAction {
    if (comptime host_target.is_wasm) return if (id == .gateway) &.{.login} else &.{};
    return switch (id) {
        .gateway => &.{.login},
        .google => &.{ .google_login, .gemini_api_key },
        .codex => &.{.chatgpt_login},
        .grok => &.{.grok_login},
        .configured => &.{},
    };
}

/// Each visible provider's sign-in rows in catalog order, then the AI Gateway
/// key row.
const connection_actions: []const AcquisitionAction = blk: {
    var actions: []const AcquisitionAction = &.{};
    for (provider_picker_catalog.visible_providers) |id| actions = actions ++ connectionActions(id);
    break :blk actions ++ [_]AcquisitionAction{.setup};
};

fn connectionChoiceCount() usize {
    return connection_actions.len;
}

fn connectionChoiceAt(index: usize) ?Choice {
    return if (index < connection_actions.len) .{ .action = connection_actions[index] } else null;
}

/// Teams match by name or slug, and keep their order, as every fx menu
/// filters (`fuzzy_match.Filter`).
const TeamMatches = struct {
    teams: []const login_flow.Team,
    query: []const u8,

    pub fn matchAt(self: TeamMatches, position: usize) ?fuzzy_match.Match {
        const team = self.teams[position];
        return fuzzy_match.match(self.query, &.{ .{ .text = team.name }, .{ .text = team.slug } });
    }
};

fn teamFilter(teams: []const login_flow.Team, query: []const u8) fuzzy_match.Filter(TeamMatches) {
    return .init(.{ .teams = teams, .query = query }, teams.len);
}

const GatewayTeamStatus = enum {
    set,
    unset,
    unknown,

    pub fn label(self: GatewayTeamStatus) []const u8 {
        return switch (self) {
            .set => "set",
            .unset => "unset",
            .unknown => "unknown",
        };
    }
};

const MissingHelpSurface = enum {
    cli,
    interactive,
};

const configured_missing_help = "The configured provider credential is unavailable. Check the connection's auth in ~/.fx/settings.json; no other provider was selected.";

pub const StatusSnapshot = struct {
    active_source: ?credentials.Source = null,
    required_source: ?credentials.Source = null,
    team: ?[]const u8 = null,
    owned_team: ?[]u8 = null,
    stored_key_status: credentials.StoredKeyReadStatus = .not_attempted,
    fx_login_status: credentials.FxLoginReadStatus = .not_attempted,
    failure: ?CredentialFailure = null,
    gateway_connected: bool = false,
    chatgpt_connected: bool = false,
    grok_connected: bool = false,
    google_connected: bool = false,
    /// Google accounts are saved but none is active: the active one signed
    /// out and the person has not picked another.
    google_saved_without_active: bool = false,
    /// The active credential is past its refresh deadline. Distinct from `refreshable`,
    /// which answers whether this source type can refresh at all.
    expired: bool = false,

    pub fn deinit(self: *StatusSnapshot, alloc: Allocator) void {
        if (self.owned_team) |team| alloc.free(team);
        self.* = .{};
    }

    pub fn activeSourceLabel(self: StatusSnapshot) []const u8 {
        if (self.active_source == null and (self.fx_login_status == .unavailable or (self.failure != null and self.failure.?.reason == .invalid_storage))) {
            return "unavailable";
        }
        return sourceLabelOrMissing(self.active_source);
    }

    pub fn refreshable(self: StatusSnapshot) bool {
        const source = self.active_source orelse return false;
        return credentials.sourceRefreshable(source);
    }

    pub fn missingHelp(self: StatusSnapshot, surface: MissingHelpSurface) ?[]const u8 {
        if (self.active_source != null) return null;
        if (self.stored_key_status == .unavailable) {
            if (self.required_source == .stored_key) return switch (surface) {
                .cli => if (native_keychain.mayUseKeychain())
                    "The selected stored API key could not be read from " ++ credentials.keychain_backend_label ++ ". Start fx and open /provider to choose an available credential; no other credential was selected."
                else
                    "The selected stored API key could not be read from " ++ credentials.profile_file_backend_label ++ ". Start fx and open /provider to choose an available credential; no other credential was selected.",
                .interactive => if (native_keychain.mayUseKeychain())
                    "The selected stored API key could not be read from " ++ credentials.keychain_backend_label ++ ". Run /provider to choose an available credential; no other credential was selected."
                else
                    "The selected stored API key could not be read from " ++ credentials.profile_file_backend_label ++ ". Run /provider to choose an available credential; no other credential was selected.",
            };
            return credentials.unreadableStoreMessage();
        }
        if (self.failure) |failure| {
            if (failure.no_active_google_account) return switch (surface) {
                .cli => credentials.no_active_google_account_message,
                .interactive => credentials.no_active_google_account_interactive_message,
            };
            if (failure.older_fx_changed_login) return switch (surface) {
                .cli => credentials.older_fx_changed_login_cli_message,
                .interactive => credentials.older_fx_changed_login_interactive_message,
            };
            if (failure.account_check_unavailable) return switch (surface) {
                .cli => credentials.account_check_unavailable_cli_message,
                .interactive => credentials.account_check_unavailable_interactive_message,
            };
            if (failure.source == .google_subscription and failure.reason == .invalid_credential) {
                return credentials.google_sign_in_required_message;
            }
            if (failure.source == .google_subscription and failure.damaged_google_session) {
                return credentials.google_session_damaged_message;
            }
            if (preparationError(failure)) |err| return preparationFailureNotice(err);
        }
        if (self.google_saved_without_active) if (self.required_source) |required| switch (required) {
            .google_subscription, .gemini_api_key => return switch (surface) {
                .cli => credentials.no_active_google_account_message,
                .interactive => credentials.no_active_google_account_interactive_message,
            },
            else => {},
        };
        const automatic_help: []const u8 = switch (surface) {
            .cli => credentials.missing_credential_message,
            .interactive => credentials.missing_interactive_credential_message,
        };
        const required_source = self.required_source orelse return automatic_help;
        return switch (required_source) {
            .vercel_oidc_token => "VERCEL_OIDC_TOKEN is selected but unavailable. Set VERCEL_OIDC_TOKEN before starting fx; no other credential was selected.",
            .ai_gateway_api_key => "AI_GATEWAY_API_KEY is selected but unavailable. Set AI_GATEWAY_API_KEY before starting fx; no other credential was selected.",
            .stored_key => switch (surface) {
                .cli => "A stored API key is selected but unavailable. Start fx and open /provider to choose an available credential; no other credential was selected.",
                .interactive => "A stored API key is selected but unavailable. Run /provider to choose an available credential; no other credential was selected.",
            },
            .fx_login => switch (surface) {
                .cli => if (self.fx_login_status == .unavailable)
                    "The saved fx login could not be loaded. Run fx login to repair this source; no other credential was selected."
                else
                    "fx login is selected but unavailable. Run fx login to reconnect; no other credential was selected.",
                .interactive => if (self.fx_login_status == .unavailable)
                    "The saved fx login could not be loaded. Run /login to repair this source; no other credential was selected."
                else
                    "fx login is selected but unavailable. Run /login to reconnect; no other credential was selected.",
            },
            .chatgpt_subscription => switch (surface) {
                .cli => credentials.missing_chatgpt_credential_message,
                .interactive => credentials.missing_chatgpt_interactive_credential_message,
            },
            .grok_subscription => switch (surface) {
                .cli => credentials.missing_grok_credential_message,
                .interactive => credentials.missing_grok_interactive_credential_message,
            },
            .gemini_api_key => switch (surface) {
                .cli => credentials.missing_google_credential_message,
                .interactive => credentials.missing_google_interactive_credential_message,
            },
            .google_subscription => switch (surface) {
                .cli => "Sign in to your Google AI Ultra plan with fx login google.",
                .interactive => "Sign in to your Google AI Ultra plan with /provider google plan.",
            },
            .host_managed => automatic_help,
            .configured => profile_paths.displayText(configured_missing_help),
        };
    }

    /// `missingHelp`, plus the place and fix for a saved key file the profile
    /// store refused (`refusedFileHelp`). Null when `missingHelp` is (unless a
    /// refused key file explains why). Caller owns the text.
    pub fn missingHelpFor(self: StatusSnapshot, alloc: Allocator, surface: MissingHelpSurface) Allocator.Error!?[]u8 {
        if (try self.refusedFileHelp(alloc, surface)) |help| return help;
        const help = self.missingHelp(surface) orelse return null;
        return try alloc.dupe(u8, help);
    }

    /// `missingHelp` for a saved key file the profile store refuses: the
    /// file's place and the fix for its cause, which only a look at the file
    /// can say. Null when no such file is why. Caller owns the text.
    fn refusedFileHelp(self: StatusSnapshot, alloc: Allocator, surface: MissingHelpSurface) Allocator.Error!?[]u8 {
        if (self.active_source != null) return null;
        var buffer: [store_file.fix_text_bytes]u8 = undefined;
        if (self.stored_key_status == .unavailable) {
            const why = credentials.storedKeyRefusalText(&buffer) orelse return null;
            if (self.required_source == .stored_key) return try alloc.print("The selected stored API key could not be read: {s} {s}", .{ why, switch (surface) {
                .cli => "Or start fx and open /provider to choose an available credential; no other credential was selected.",
                .interactive => "Or run /provider to choose an available credential; no other credential was selected.",
            } });
            return try alloc.print("fx could not read the stored API key: {s} Set FX_TRACE_LOG for the failing step, or set AI_GATEWAY_API_KEY.", .{why});
        }
        const failure = self.failure orelse return null;
        if (failure.source != .gemini_api_key or failure.reason != .invalid_storage) return null;
        const why = gemini_api_key.refusalText(&buffer) orelse return null;
        return try alloc.print("fx could not read the saved Gemini API key: {s}", .{why});
    }

    /// Returns owned doctor status text containing no credential bytes.
    pub fn formatDoctorDetail(self: StatusSnapshot, alloc: Allocator) ![]u8 {
        if (try self.refusedFileHelp(alloc, .cli)) |help| return help;
        if (self.missingHelp(.cli)) |help| return alloc.dupe(u8, help);

        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();

        try out.writer.print("{s} is configured", .{self.activeSourceLabel()});
        if (self.expired) try out.writer.writeAll("; session expired");
        try out.writer.print("; refreshable={s}", .{if (self.refreshable()) "true" else "false"});
        if (self.team) |team| try out.writer.print("; team={s}", .{team});
        return try out.toOwnedSlice();
    }
};

pub fn loadStatusSnapshot(
    alloc: Allocator,
    secret_store: host.SecretStore,
    preferred: ?credentials.Source,
) !StatusSnapshot {
    return loadStatusSnapshotForProvider(alloc, secret_store, null, preferred);
}

const StatusSnapshotOptions = struct {
    /// Whether to probe unrelated provider auth files (`chatgpt-auth.json`,
    /// `grok-auth.json`, `google-auth.json`, `gemini-api-key`) for
    /// `connected_providers`. Status views omit `connected_providers` when the
    /// active provider is `.gateway`.
    probe_other_providers: bool = true,
};

pub fn loadStatusSnapshotForProvider(
    alloc: Allocator,
    secret_store: host.SecretStore,
    provider: ?model_provider.ProviderId,
    preferred: ?credentials.Source,
) !StatusSnapshot {
    return loadStatusSnapshotForProviderWithOptions(alloc, secret_store, provider, preferred, .{});
}

pub fn loadStatusSnapshotForProviderWithOptions(
    alloc: Allocator,
    secret_store: host.SecretStore,
    provider: ?model_provider.ProviderId,
    preferred: ?credentials.Source,
    options: StatusSnapshotOptions,
) !StatusSnapshot {
    const chatgpt_connected = if (options.probe_other_providers)
        credentials.sourceExists(
            alloc,
            secret_store,
            .chatgpt_subscription,
        ) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => false,
        }
    else
        false;
    const grok_connected = if (options.probe_other_providers)
        credentials.sourceExists(
            alloc,
            secret_store,
            .grok_subscription,
        ) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => false,
        }
    else
        false;
    const google_plan_connected = if (options.probe_other_providers)
        credentials.sourceExists(
            alloc,
            secret_store,
            .google_subscription,
        ) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => false,
        }
    else
        false;
    const google_key_connected = if (options.probe_other_providers)
        credentials.sourceExists(
            alloc,
            secret_store,
            .gemini_api_key,
        ) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => false,
        }
    else
        false;
    const google_connected = google_plan_connected or google_key_connected;
    const is_google = if (provider) |selected| selected == .google else false;
    const google_saved_without_active = if (options.probe_other_providers or is_google)
        !google_plan_connected and google_oauth.savedWithoutActive(alloc)
    else
        false;
    // Resolves in `.stored` mode: a diagnostic must not refresh, because refreshing
    // rewrites the session file and performs network I/O. It reports the expired state
    // instead of repairing it.
    const resolution = (if (provider) |selected_provider|
        credentials.resolveForProvider(
            alloc,
            oauth_transport.unavailable_provider,
            secret_store,
            .stored,
            selected_provider,
            preferred,
        )
    else
        credentials.resolvePreferring(
            alloc,
            oauth_transport.unavailable_provider,
            secret_store,
            .stored,
            preferred,
        )) catch |err| switch (err) {
        error.OutOfMemory => return err,
        // The store could not be interrogated, so its contents are unknown rather than absent.
        else => blk: {
            debug_trace.logf("auth", "status snapshot failed step=resolve err={t}", .{err});
            break :blk credentials.Resolution{ .stored_key_status = .unavailable };
        },
    };
    const resolved_source = if (resolution.credential) |credential| credential.source else null;
    var gateway_connected = resolved_source != null and
        resolved_source != .chatgpt_subscription and
        resolved_source != .grok_subscription and
        resolved_source != .gemini_api_key and
        resolved_source != .google_subscription and
        resolved_source != .configured;
    const gateway_probe_required = (provider != null and (provider.? == .codex or provider.? == .grok or provider.? == .google)) or
        resolved_source == .chatgpt_subscription or resolved_source == .grok_subscription or resolved_source == .gemini_api_key or resolved_source == .google_subscription;
    if (gateway_probe_required) {
        for ([_]credentials.Source{ .vercel_oidc_token, .ai_gateway_api_key, .fx_login, .stored_key }) |source| {
            if (credentials.sourceExists(alloc, secret_store, source) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => false,
            }) {
                gateway_connected = true;
                break;
            }
        }
    }
    if (resolution.credential) |loaded| {
        var credential = loaded;
        defer credential.deinit(alloc);
        const expired = credential.needsRefreshAt(io_mod.milliTimestamp());
        const owned_team = takeDisplayTeam(alloc, &credential);
        return .{
            .active_source = credential.source,
            .team = owned_team,
            .owned_team = owned_team,
            .stored_key_status = resolution.stored_key_status,
            .fx_login_status = resolution.fx_login_status,
            .gateway_connected = gateway_connected,
            .chatgpt_connected = chatgpt_connected,
            .grok_connected = grok_connected,
            .google_connected = google_connected,
            .expired = expired,
        };
    }
    return .{
        .required_source = if (provider) |selected_provider| requestedSource(selected_provider, preferred) else preferred,
        .stored_key_status = resolution.stored_key_status,
        .fx_login_status = resolution.fx_login_status,
        .failure = if (resolution.failure) |failure| classifyCredentialFailure(failure.source, failure.err) else null,
        .gateway_connected = gateway_connected,
        .chatgpt_connected = chatgpt_connected,
        .grok_connected = grok_connected,
        .google_connected = google_connected,
        .google_saved_without_active = google_saved_without_active,
    };
}

/// Whether a request for `provider` would find Google accounts saved while
/// none is active (`google_oauth.savedWithoutActive`).
pub fn googleSavedWithoutActive(alloc: Allocator, provider: model_provider.ProviderId) bool {
    return provider == .google and google_oauth.savedWithoutActive(alloc);
}

pub const View = struct {
    active_source: ?credentials.Source,
    available_inactive_sources: SourceSet,
    selected_team: ?[]const u8,
    refreshable: bool,
    stored_key_status: credentials.StoredKeyReadStatus,
    fx_login_status: credentials.FxLoginReadStatus,
    onboarding_skipped: bool,

    pub fn activeSourceLabel(self: View) []const u8 {
        return sourceLabelOrMissing(self.active_source);
    }

    pub fn gatewayTeamStatus(self: View) GatewayTeamStatus {
        if (self.active_source == null) return .unknown;
        return if (self.selected_team == null) .unset else .set;
    }
};

pub const GatewayCredential = struct {
    api_key: ?[]const u8,
    gateway_team: ?[]const u8,
    source: credentials.Source,
    /// The fx login account, when the credential carries one.
    account: ?[]const u8 = null,
    /// The fx login team's slug, for display.
    team_slug: ?[]const u8 = null,
};

pub const ProviderCredentialSelection = union(enum) {
    unchanged,
    selected,
    missing,
    failed: credentials.LoadFailure,
};

const PickerOpening = struct {
    context: *anyopaque,
    run: *const fn (context: *anyopaque) void,
};

pub const Runtime = struct {
    const Self = @This();

    api_key_validator: api_key_validator.Provider = api_key_validator.unavailable_provider,
    oauth_transport: oauth_transport.Provider = oauth_transport.unavailable_provider,
    secret_store: host.SecretStore = host.unavailable_secret_store,
    auth_mode: credentials.AuthMode = .local,
    selected_credential: ?credentials.Credential = null,
    /// Held while `selected_credential` changes, and while a worker thread
    /// reads it (`workerRefreshDecision`). The main thread is its only writer,
    /// so its own reads need no lock.
    selection_mutex: std.Io.Mutex = .init,
    /// Per-runtime credential epoch and route binding.
    auth_epoch: std.atomic.Value(usize) = .init(0),
    route_binding: oauth_session.RouteBinding = .init(),
    /// Vault epoch when the current deferred startup credential lookup began (`F-055b`).
    /// Set on an explicit Gateway `/logout` so the session stays signed out
    /// instead of silently falling back to `stored_key` (`PCQ-6`). Cleared when
    /// any Gateway credential is explicitly adopted again.
    gateway_signed_out: bool = false,
    startup_credential_epoch: u64 = 0,
    /// The configured connection `selected_credential` was resolved for, or null. Every configured connection's
    /// credential has the source `.configured`, so only this says whose it is. `selectForProvider` sets it, and every
    /// other adoption clears it (R4.8).
    configured_for: ?model_provider.ProviderId = null,
    credential_failure: ?struct {
        failure: CredentialFailure,
        /// The screens that showed this failure's notice
        /// (`recordCredentialFailure`).
        notice_screens: NoticeScreens,
    } = null,
    source_inventory: SourceSet = .empty,
    unavailable_sources: SourceSet = .empty,
    /// Google accounts are saved but none is active, as the last inventory
    /// refresh read.
    google_saved_without_active: bool = false,
    stored_key_status: credentials.StoredKeyReadStatus = .not_attempted,
    fx_login_status: credentials.FxLoginReadStatus = .not_attempted,
    onboarding_skipped: bool = false,
    picker_active: bool = false,
    /// Runs each time the picker opens from closed, before it shows, so the
    /// app closes what the picker takes the footer from: the menus that
    /// search with the composer, the session picker and its open too. The
    /// app sets it once it has its final address (`App.rebindAfterInit`).
    picker_opening: ?PickerOpening = null,
    picker_selection: ?Choice = null,
    picker_include_skip: bool = false,
    picker_stage: PickerStage = .root,
    provider_picker_active: model_provider.ProviderId = .gateway,
    fx_login_session_available: bool = false,
    team_selection: ?login_flow.TeamSelection = null,
    /// The team list on screen is the one a sign-in that just completed
    /// opened (`openSignedInTeamPicker`), not a team change.
    team_list_from_sign_in: bool = false,
    team_query: std.ArrayList(u8) = .empty,
    sign_in_flow: login_flow.SignInRuntime = .{},
    sign_in_source: credentials.Source = .fx_login,
    sign_in_returns_to_root: bool = false,
    sign_in_from_provider_picker: bool = false,
    sign_in_code_visible: bool = false,
    sign_in_code_input: std.ArrayList(u8) = .empty,
    api_key_input: std.ArrayList(u8) = .empty,
    /// The key field is rendered as a `/provider` column instead of the staged
    /// panel, so the composer keeps showing which path the user walked.
    api_key_inline: bool = false,
    api_key_returns_to_root: bool = false,
    api_key_target: ApiKeyTarget = .gateway,
    /// How many secret entries have opened, counting on and wrapping: an
    /// API key field, inline or staged, or the sign-in code entry. A
    /// clipboard read compares it to learn that one opened while it ran
    /// (`clipboard_read.Runtime.noteKeyEntriesOpened`). Only the loop bumps
    /// it; Ctrl+V's text read loads it in its task right before it reads
    /// (`clipboard_read.SecretGuard`), so it is atomic.
    secret_entries_opened: std.atomic.Value(u32) = .init(0),
    api_key_save: ApiKeySaveRuntime = .{},
    /// The running save's ticket, or null when its caller keeps no provider
    /// choice generation.
    api_key_save_ticket: ?ApiKeySaveTicket = null,
    inventory_refresh_task: ?*InventoryRefreshTask = null,
    prompt_credential_refresh_task: ?*PromptCredentialRefreshTask = null,
    /// Optional loop-wake callback copied into each prompt refresh task so the
    /// UI loop wakes when it finishes instead of waiting for its idle poll.
    prompt_refresh_wake: ?*const fn () void = null,
    /// Refreshes a prompt stopped waiting for, still running. Each still saves
    /// the new login; finished ones are freed as the prompt refresh is used,
    /// `deinit` waits for the rest, and process exit leaves them.
    abandoned_prompt_refreshes: std.ArrayList(*PromptCredentialRefreshTask) = .empty,
    /// Preparations the user cancelled that still run, such as one in the
    /// middle of a sign-in refresh, which is never cut off. The switch ends at
    /// once (`takeCancelledProviderPreparation`); finished ones are freed as
    /// preparations start, a full shutdown waits for the rest, and process
    /// exit leaves them.
    cancelled_provider_preparations: std.ArrayList(*ProviderPreparation) = .empty,
    /// Revocations of signed-out sessions still talking to their issuer.
    remote_revocation_tasks: std.ArrayList(*RemoteRevocationTask) = .empty,
    /// The launch's retry of kept sign-outs (`beginKeptSignOutRetry`).
    kept_sign_out_retry_task: ?*KeptSignOutRetryTask = null,
    team_list_task: ?*TeamListTask = null,
    /// The team the running sign-in is for, when it is a team sign-in
    /// (`openTeamSignIn`).
    team_sign_in: ?TeamSignInRequest = null,
    provider_preparation: ?*ProviderPreparation = null,
    startup_credential_task: ?*StartupCredentialTask = null,
    /// The launch source inventory waits for the first frame.
    startup_inventory_deferred: bool = false,
    google_plan_label_buf: [288]u8 = undefined,
    google_plan_label_len: usize = 0,
    google_plan_current_label_buf: [304]u8 = undefined,
    google_plan_current_label_len: usize = 0,

    pub fn init(
        validator: api_key_validator.Provider,
        transport: oauth_transport.Provider,
        secret_store: host.SecretStore,
    ) Self {
        return initWithMode(validator, transport, secret_store, .local);
    }

    pub fn initWithMode(
        validator: api_key_validator.Provider,
        transport: oauth_transport.Provider,
        secret_store: host.SecretStore,
        auth_mode: credentials.AuthMode,
    ) Self {
        return .{
            .api_key_validator = validator,
            .oauth_transport = transport,
            .secret_store = secret_store,
            .auth_mode = auth_mode,
        };
    }

    /// Fieldwise initialization avoids retaining inactive credential and
    /// worker payloads in a static release-binary template.
    pub fn initInto(
        storage: *Self,
        validator: api_key_validator.Provider,
        transport: oauth_transport.Provider,
        secret_store: host.SecretStore,
    ) void {
        initIntoWithMode(storage, validator, transport, secret_store, .local);
    }

    pub fn initIntoWithMode(
        storage: *Self,
        validator: api_key_validator.Provider,
        transport: oauth_transport.Provider,
        secret_store: host.SecretStore,
        auth_mode: credentials.AuthMode,
    ) void {
        comptime {
            if (@typeInfo(Self).@"struct".field_names.len != 57) {
                @compileError("update Runtime.initInto for the changed field set");
            }
        }
        storage.* = undefined;
        storage.api_key_validator = validator;
        storage.oauth_transport = transport;
        storage.secret_store = secret_store;
        storage.auth_mode = auth_mode;
        storage.selected_credential = null;
        storage.selection_mutex = .init;
        storage.auth_epoch = .init(0);
        storage.route_binding = .init();
        storage.gateway_signed_out = false;
        storage.startup_credential_epoch = 0;
        storage.configured_for = null;
        storage.credential_failure = null;
        storage.source_inventory = .empty;
        storage.unavailable_sources = .empty;
        storage.google_saved_without_active = false;
        storage.stored_key_status = .not_attempted;
        storage.fx_login_status = .not_attempted;
        storage.onboarding_skipped = false;
        storage.picker_active = false;
        storage.picker_opening = null;
        storage.picker_selection = null;
        storage.picker_include_skip = false;
        storage.picker_stage = .root;
        storage.provider_picker_active = .gateway;
        storage.fx_login_session_available = false;
        storage.team_selection = null;
        storage.team_list_from_sign_in = false;
        storage.team_query = .empty;
        storage.sign_in_flow = .{};
        storage.sign_in_source = .fx_login;
        storage.sign_in_returns_to_root = false;
        storage.sign_in_from_provider_picker = false;
        storage.sign_in_code_visible = false;
        storage.sign_in_code_input = .empty;
        storage.api_key_input = .empty;
        storage.api_key_inline = false;
        storage.api_key_returns_to_root = false;
        storage.api_key_target = .gateway;
        storage.secret_entries_opened = .init(0);
        storage.api_key_save = .{};
        storage.api_key_save_ticket = null;
        storage.inventory_refresh_task = null;
        storage.prompt_credential_refresh_task = null;
        storage.prompt_refresh_wake = null;
        storage.abandoned_prompt_refreshes = .empty;
        storage.cancelled_provider_preparations = .empty;
        storage.remote_revocation_tasks = .empty;
        storage.kept_sign_out_retry_task = null;
        storage.team_list_task = null;
        storage.team_sign_in = null;
        storage.provider_preparation = null;
        storage.startup_credential_task = null;
        storage.startup_inventory_deferred = false;
        storage.google_plan_label_buf = undefined;
        storage.google_plan_label_len = 0;
        storage.google_plan_current_label_buf = undefined;
        storage.google_plan_current_label_len = 0;
    }

    pub fn deinit(self: *Self, alloc: Allocator) void {
        if (self.startup_credential_task) |task| task.deinit();
        self.startup_credential_task = null;
        self.stopProviderPreparation();
        if (self.inventory_refresh_task) |task| task.deinit();
        self.inventory_refresh_task = null;
        if (self.prompt_credential_refresh_task) |task| task.deinit();
        self.prompt_credential_refresh_task = null;
        if (self.kept_sign_out_retry_task) |task| task.stop();
        self.kept_sign_out_retry_task = null;
        for (self.abandoned_prompt_refreshes.items) |task| task.deinit();
        self.abandoned_prompt_refreshes.deinit(std.heap.c_allocator);
        self.abandoned_prompt_refreshes = .empty;
        if (self.team_list_task) |task| {
            if (!task.done.load(.acquire)) debug_trace.logf("auth", "team list dropped reason=shutdown", .{});
            task.deinit();
        }
        self.team_list_task = null;
        // The user asked to end these sessions at their issuer, so shutdown
        // gives revocations in flight a short grace period. A stalled issuer
        // must not hold exit, so whatever is left after it is cancelled.
        const io = io_mod.getIo();
        const grace_deadline = std.Io.Clock.Timestamp.fromNow(io, .{
            .raw = .fromMilliseconds(remote_revocation_shutdown_grace_ms),
            .clock = .awake,
        });
        for (self.remote_revocation_tasks.items) |task| {
            // A spurious wakeup also reports a timeout, so the clock decides.
            while (!task.done.isSet() and std.Io.Clock.Timestamp.now(io, .awake).compare(.lt, grace_deadline)) {
                task.done.waitTimeout(io, .{ .deadline = grace_deadline }) catch |err| switch (err) {
                    error.Timeout => {},
                    error.Canceled => break,
                };
            }
            if (!task.done.isSet()) {
                debug_trace.logf("auth", "remote revocation dropped reason=shutdown source={t} kept={}", .{ task.target.source(), task.kept != null });
                task.cancel.store(true, .seq_cst);
            }
            _ = task.finish();
        }
        self.remote_revocation_tasks.deinit(std.heap.c_allocator);
        self.api_key_save.deinit(alloc);
        // No worker can start now, so the tokens stay kept and the next start
        // revokes them.
        _ = self.sign_in_flow.cancel(alloc);
        self.sign_in_flow.awaitRetired(null);
        self.revokeDiscardedSignIn(alloc, .keep_only);
        self.revokeLateSignIns(alloc, .keep_only);
        self.sign_in_flow.deinit(alloc);
        if (self.team_sign_in) |*request| request.deinit(alloc);
        self.team_sign_in = null;
        self.clearSignInCodeInput(alloc, .runtime_deinit);
        self.exitApiKeyStage(alloc, .runtime_deinit);
        self.clearTeamSelection(alloc);
        self.team_query.deinit(alloc);
        if (self.selected_credential) |*credential| credential.deinit(alloc);
        secret.clearActiveHostManagedTokenFor(@intFromPtr(self));
        self.* = .{};
    }

    pub fn routeBinding(self: *Self) *oauth_session.RouteBinding {
        return &self.route_binding;
    }

    pub fn vaultEpoch(self: *const Self) u64 {
        return self.auth_epoch.load(.acquire);
    }

    pub fn invalidateVault(self: *Self, source: ?credentials.Source, event: VaultEvent) u64 {
        _ = source;
        _ = event;
        const epoch = self.auth_epoch.fetchAdd(1, .acq_rel) + 1;
        resetRequestPathCredentialVerification();
        return epoch;
    }

    /// Returns `login_flow.shared_credential_updated_notice` once when the most
    /// recent non-SSO sign-in replaced a credential shared with sibling teams.
    pub fn takeReplacedSharedCredentialNotice(self: *Self) ?[]const u8 {
        return self.sign_in_flow.takeReplacedSharedCredentialNotice();
    }

    pub fn pendingSsoAccountMismatch(self: *const Self) ?*const login_flow.PendingAccountMismatch {
        return self.sign_in_flow.pendingAccountMismatch();
    }

    pub fn confirmSsoAccountMismatch(self: *Self, alloc: Allocator) !login_flow.TeamSelection {
        self.sign_in_flow.setRouteBinding(self.routeBinding());
        return self.sign_in_flow.confirmSsoAccountMismatch(alloc);
    }

    pub fn declineSsoAccountMismatch(self: *Self, alloc: Allocator) Allocator.Error!void {
        if (self.sign_in_flow.takePendingAccountMismatch(alloc)) |dropped| {
            self.revokeDroppedSignIn(alloc, dropped, .fx_login, .now);
        }
    }

    /// Borrows the current credential until this runtime replaces or releases it.
    pub fn gatewayCredential(self: *const Self) ?GatewayCredential {
        return self.gatewayCredentialAt(io_mod.milliTimestamp(), .current);
    }

    /// Borrows the credential a queued prompt hands to the worker, until this
    /// runtime replaces or releases it. A refreshable credential past its
    /// refresh deadline still qualifies, because the worker refreshes it before
    /// the turn's first request. Queuing a prompt never waits on the network.
    pub fn queuedPromptCredential(self: *const Self) ?GatewayCredential {
        return self.gatewayCredentialAt(io_mod.milliTimestamp(), .worker_refreshes);
    }

    const CredentialFreshness = enum {
        /// The token must be usable now.
        current,
        /// A refreshable token may be due; the worker refreshes it first.
        worker_refreshes,
    };

    fn gatewayCredentialAt(self: *const Self, now_ms: i64, freshness: CredentialFreshness) ?GatewayCredential {
        if (self.auth_mode == .host_managed) return .{
            .api_key = null,
            .gateway_team = null,
            .source = .host_managed,
        };
        const credential = self.selected_credential orelse return null;
        if (credential.needsRefreshAt(now_ms)) {
            if (freshness == .current or !credentials.sourceRefreshable(credential.source)) return null;
        }
        if (credential.source == .fx_login) {
            const team = credential.gatewayTeam() orelse return null;
            if (!types.validGatewayTeam(team)) return null;
        }
        return .{
            .api_key = credential.token,
            .gateway_team = credential.gatewayTeam(),
            .source = credential.source,
            .account = credential.account_id,
            .team_slug = credential.team_slug,
        };
    }

    pub fn apiKey(self: *const Self) ?[]const u8 {
        const credential = self.gatewayCredential() orelse return null;
        return credential.api_key;
    }

    pub fn isHostManaged(self: *const Self) bool {
        return self.auth_mode == .host_managed;
    }

    pub fn authMode(self: *const Self) credentials.AuthMode {
        return self.auth_mode;
    }

    pub fn oauthTransport(self: *const Self) oauth_transport.Provider {
        return self.oauth_transport;
    }

    /// The selected sign-in as a background request sends with it, or null
    /// when fx stores none for it.
    pub fn backgroundSignIn(self: *const Self) ?SharedSignIn {
        return SharedSignIn.forSource(self.credentialSource(), self.accountId(), self.gatewayTeam());
    }

    pub fn secretStore(self: *const Self) host.SecretStore {
        return self.secret_store;
    }

    pub fn modelCatalogAccess(self: *const Self) credentials.CatalogAccess {
        if (self.auth_mode == .host_managed) return .host_managed;
        if (self.credentialFailure()) |failure| {
            return credentials.catalogAccessAfterRefreshFailure(failure.source);
        }
        return credentials.catalogAccessAt(self.selected_credential, io_mod.milliTimestamp());
    }

    /// Records recovery state even when silent. Returns true only when claiming
    /// the first requested notice of this failure episode on `screen`. A prompt
    /// shows on its own agent's screen, so a failure the person saw on one
    /// screen is still news to a prompt that waits on another.
    pub fn recordCredentialFailure(
        self: *Self,
        failure: CredentialFailure,
        options: struct { notify: bool = true, screen: NoticeScreen = main_notice_screen },
    ) bool {
        std.debug.assert(self.credentialSource() == failure.source);
        const same_failure = if (self.credential_failure) |current|
            current.failure.source == failure.source and current.failure.reason == failure.reason
        else
            false;
        if (!same_failure) self.credential_failure = .{ .failure = failure, .notice_screens = .{} };
        const screens = &self.credential_failure.?.notice_screens;
        if (!options.notify or screens.contains(options.screen)) return false;
        screens.add(options.screen);
        return true;
    }

    /// Recovery and catalog access concern only the selected credential.
    pub fn credentialFailure(self: *const Self) ?CredentialFailure {
        const episode = self.credential_failure orelse return null;
        return if (self.credentialSource() == episode.failure.source) episode.failure else null;
    }

    pub fn credentialSource(self: *const Self) ?credentials.Source {
        if (self.auth_mode == .host_managed) return .host_managed;
        const credential = self.selected_credential orelse return null;
        return credential.source;
    }

    /// The configured connection the selected credential was resolved for, or null when the credential is no
    /// configured connection's, or none is selected.
    pub fn configuredCredentialFor(self: *const Self) ?model_provider.ProviderId {
        const credential = self.selected_credential orelse return null;
        if (credential.source != .configured) return null;
        return self.configured_for;
    }

    pub fn accountId(self: *const Self) ?[]const u8 {
        if (self.auth_mode == .host_managed) return null;
        const credential = self.selected_credential orelse return null;
        return credential.accountId();
    }

    pub fn gatewayTeam(self: *const Self) ?[]const u8 {
        const credential = self.gatewayCredential() orelse return null;
        return credential.gateway_team;
    }

    pub fn credentialNeedsRefresh(self: *const Self) bool {
        return self.credentialNeedsRefreshAt(io_mod.milliTimestamp());
    }

    fn credentialNeedsRefreshAt(self: *const Self, now_ms: i64) bool {
        const credential = self.selected_credential orelse return false;
        return credential.needsRefreshAt(now_ms);
    }

    pub fn statusSnapshot(self: *const Self, provider: model_provider.ProviderId, preferred: ?credentials.Source) StatusSnapshot {
        return self.statusSnapshotAt(io_mod.milliTimestamp(), provider, preferred);
    }

    fn statusSnapshotAt(self: *const Self, now_ms: i64, provider: model_provider.ProviderId, preferred: ?credentials.Source) StatusSnapshot {
        if (self.auth_mode == .host_managed) return .{
            .active_source = .host_managed,
            .gateway_connected = true,
            .chatgpt_connected = true,
            .grok_connected = true,
            .google_connected = true,
        };
        const gateway_connected = self.source_inventory.contains(.vercel_oidc_token) or
            self.source_inventory.contains(.ai_gateway_api_key) or
            self.source_inventory.contains(.fx_login) or
            self.source_inventory.contains(.stored_key);
        const chatgpt_connected = self.source_inventory.contains(.chatgpt_subscription);
        const grok_connected = self.source_inventory.contains(.grok_subscription);
        const google_connected = self.source_inventory.contains(.google_subscription) or
            self.source_inventory.contains(.gemini_api_key);
        const credential = self.selected_credential orelse return .{
            .required_source = requestedSource(provider, preferred),
            .failure = if (self.credential_failure) |episode|
                if (model_provider.authorizesCredential(provider, episode.failure.source)) episode.failure else null
            else
                null,
            .stored_key_status = if (provider == .gateway) self.stored_key_status else .not_attempted,
            .fx_login_status = if (provider == .gateway) self.fx_login_status else .not_attempted,
            .gateway_connected = gateway_connected,
            .chatgpt_connected = chatgpt_connected,
            .grok_connected = grok_connected,
            .google_connected = google_connected,
            .google_saved_without_active = provider == .google and self.google_saved_without_active,
        };
        return .{
            .active_source = credential.source,
            .team = displayTeam(credential),
            .gateway_connected = gateway_connected,
            .chatgpt_connected = chatgpt_connected,
            .grok_connected = grok_connected,
            .google_connected = google_connected,
            .expired = credential.needsRefreshAt(now_ms),
        };
    }

    pub fn view(self: *const Self) View {
        const active_source = self.credentialSource();
        var available_inactive_sources = self.source_inventory;
        if (active_source) |source| available_inactive_sources.remove(source);

        return .{
            .active_source = active_source,
            .available_inactive_sources = available_inactive_sources,
            .selected_team = if (self.selected_credential) |credential| credential.gatewayTeam() else null,
            .refreshable = if (active_source) |source| credentials.sourceRefreshable(source) else false,
            .stored_key_status = self.stored_key_status,
            .fx_login_status = self.fx_login_status,
            .onboarding_skipped = self.onboarding_skipped,
        };
    }

    pub fn recordStartupStatus(
        self: *Self,
        stored_key_status: credentials.StoredKeyReadStatus,
        fx_login_status: credentials.FxLoginReadStatus,
        load_failure: ?credentials.LoadFailure,
        onboarding_skipped: bool,
    ) void {
        self.stored_key_status = stored_key_status;
        self.fx_login_status = fx_login_status;
        self.onboarding_skipped = onboarding_skipped;
        if (self.auth_mode == .local and self.selected_credential == null) {
            self.credential_failure = if (load_failure) |failure| .{
                .failure = classifyCredentialFailure(failure.source, failure.err),
                .notice_screens = .only(main_notice_screen),
            } else null;
        }
    }

    pub fn beginProviderPreparation(self: *Self, alloc: Allocator, input: ProviderPreparationInput) !void {
        if (self.provider_preparation != null) return error.ProviderPreparationInProgress;
        self.freeFinishedProviderPreparations();
        self.cancelPromptCredentialRefresh();
        const task = try ProviderPreparation.start(alloc, self, input);
        task.started_ms = io_mod.milliTimestamp();
        self.provider_preparation = task;
    }

    pub fn providerPreparationPending(self: *const Self) bool {
        return self.provider_preparation != null;
    }

    /// The preparation that still runs for the person, or null with none or
    /// once a cancel was asked for.
    fn runningPreparation(self: *const Self) ?*const ProviderPreparation {
        const task = self.provider_preparation orelse return null;
        if (task.cancel_requested.load(.seq_cst)) return null;
        return task;
    }

    /// When the running preparation started, or null with none.
    pub fn providerPreparationStartedMs(self: *const Self) ?i64 {
        const task = self.runningPreparation() orelse return null;
        return task.started_ms;
    }

    /// The provider or team the running preparation switches to, or null
    /// with none.
    pub fn providerPreparationIntent(self: *const Self) ?ProviderPreparationIntent {
        const task = self.runningPreparation() orelse return null;
        return task.input.intent;
    }

    /// Whether the preparation that runs switches the provider or the
    /// team, or null with none.
    pub fn providerPreparationKind(self: *const Self) ?ProviderPreparationKind {
        const task = self.provider_preparation orelse return null;
        return std.meta.activeTag(task.input.intent);
    }

    /// Whether the preparation that runs changes the provider
    /// (`ProviderPreparationIntent.switchesProvider`).
    pub fn providerPreparationSwitchesProvider(self: *const Self) bool {
        const task = self.provider_preparation orelse return false;
        return task.input.intent.switchesProvider();
    }

    pub fn cancelProviderPreparation(self: *Self) bool {
        const task = self.provider_preparation orelse return false;
        task.requestCancel();
        return true;
    }

    /// Ends a cancelled preparation for the app at once and returns whether
    /// there was one. One still running, such as one in the middle of a
    /// sign-in refresh, which is never cut off (`oauth_transport.Request`
    /// `outlives_cancel`), is kept until it ends, so nothing waits for it.
    pub fn takeCancelledProviderPreparation(self: *Self) bool {
        const task = self.provider_preparation orelse return false;
        if (!task.cancel_requested.load(.seq_cst)) return false;
        self.provider_preparation = null;
        if (task.done.load(.acquire)) {
            task.deinit();
            return true;
        }
        self.cancelled_provider_preparations.append(std.heap.c_allocator, task) catch {
            debug_trace.logf("auth", "cancelled provider preparation awaited reason=no_memory_to_keep_it", .{});
            task.deinit();
            return true;
        };
        debug_trace.logf("auth", "cancelled provider preparation left running target={t}", .{task.input.target()});
        return true;
    }

    /// Whether a sign-in refresh that nothing waits for still runs: a
    /// cancelled provider preparation or a refresh a prompt stopped waiting
    /// for. It can hold the sign-in's lock, so the input loop must not take
    /// that lock, as a logout or a team change does, until it ends.
    pub fn signInRefreshFinishing(self: *Self) bool {
        self.freeFinishedProviderPreparations();
        self.freeFinishedPromptRefreshes();
        return self.cancelled_provider_preparations.items.len > 0 or self.abandoned_prompt_refreshes.items.len > 0;
    }

    fn freeFinishedProviderPreparations(self: *Self) void {
        var i: usize = 0;
        while (i < self.cancelled_provider_preparations.items.len) {
            const task = self.cancelled_provider_preparations.items[i];
            if (!task.done.load(.acquire)) {
                i += 1;
                continue;
            }
            _ = self.cancelled_provider_preparations.swapRemove(i);
            task.deinit();
        }
    }

    pub fn takeProviderPreparation(self: *Self) ?*ProviderPreparation {
        const task = self.provider_preparation orelse return null;
        if (!task.done.load(.acquire)) return null;
        if (task.thread) |thread| joinWorker(thread, &task.done);
        task.thread = null;
        self.provider_preparation = null;
        return task;
    }

    /// Waits for every preparation, cancelled ones too, and frees them.
    pub fn stopProviderPreparation(self: *Self) void {
        for (self.cancelled_provider_preparations.items) |task| task.deinit();
        self.cancelled_provider_preparations.clearAndFree(std.heap.c_allocator);
        const task = self.provider_preparation orelse return;
        self.provider_preparation = null;
        task.deinit();
    }

    /// `stopProviderPreparation` for process exit, which never waits. A
    /// preparation still running, such as one in the middle of a sign-in
    /// refresh, which is never cut off (`oauth_transport.Request`
    /// `outlives_cancel`), is cancelled and left to end with the process. It
    /// holds only its own copies and static providers.
    pub fn leaveProviderPreparationForExit(self: *Self) void {
        for (self.cancelled_provider_preparations.items) |task| leavePreparationForExit(task);
        self.cancelled_provider_preparations.clearAndFree(std.heap.c_allocator);
        const task = self.provider_preparation orelse return;
        self.provider_preparation = null;
        leavePreparationForExit(task);
    }

    fn leavePreparationForExit(task: *ProviderPreparation) void {
        if (task.done.load(.acquire)) return task.deinit();
        task.requestCancel();
        debug_trace.logf("auth", "provider preparation left running reason=process_exit target={t}", .{task.input.target()});
        if (task.thread) |thread| thread.detach();
        task.thread = null;
    }

    pub fn skipOnboarding(self: *Self) void {
        self.onboarding_skipped = true;
    }

    pub fn refreshSourceInventory(self: *Self, alloc: Allocator) !void {
        if (self.auth_mode == .host_managed) {
            self.source_inventory = .empty;
            self.unavailable_sources = .empty;
            return;
        }
        try self.refreshSourceInventoryWithProbe(alloc, self, probeCredentialSource);
    }

    pub fn beginSourceInventoryRefresh(
        self: *Self,
        alloc: Allocator,
        action: InventoryRefreshAction,
    ) InventoryRefreshStart {
        return self.beginSourceInventoryRefreshWithDeps(alloc, action, .{
            .ctx = self,
            .probe = probeCredentialSource,
        });
    }

    fn beginSourceInventoryRefreshWithDeps(
        self: *Self,
        alloc: Allocator,
        action: InventoryRefreshAction,
        deps: InventoryRefreshDeps,
    ) InventoryRefreshStart {
        if (self.inventory_refresh_task != null) return .busy;
        self.inventory_refresh_task = InventoryRefreshTask.start(
            alloc,
            action,
            deps,
        ) catch return .failed;
        return .started;
    }

    pub fn takeSourceInventoryRefresh(
        self: *Self,
    ) ?InventoryRefreshResult {
        const task = self.inventory_refresh_task orelse return null;
        if (!task.done.load(.acquire)) return null;
        if (task.thread) |thread| {
            joinWorker(thread, &task.done);
            task.thread = null;
        }
        self.inventory_refresh_task = null;
        defer task.deinit();
        if (task.failure != null or task.inventory == null) {
            return .{ .failed = task.action };
        }
        self.applySourceInventory(task.inventory.?);
        return .{ .ready = task.action };
    }

    /// Starts listing the fx login's teams in a `std.Io` task, unless one is
    /// loading; `takeTeamList` returns the result once to the screen that
    /// asked for it.
    pub fn beginTeamList(self: *Self, alloc: Allocator, purpose: TeamListPurpose, check: ?GatewayTeamCheck) !void {
        if (self.team_list_task != null) return;
        self.team_list_task = try TeamListTask.start(alloc, self.oauth_transport, purpose, check, self.routeBinding());
    }

    pub fn teamListLoading(self: *const Self) bool {
        return self.team_list_task != null;
    }

    /// Returns the finished list loaded for `purpose`, and null while it
    /// loads or when none was asked for. The caller owns a returned list.
    pub fn takeTeamList(self: *Self, purpose: TeamListPurpose) ?anyerror!login_flow.TeamSelection {
        const task = self.team_list_task orelse return null;
        if (task.purpose != purpose or !task.done.load(.acquire)) return null;
        self.team_list_task = null;
        const selection = task.selection;
        task.selection = error.TeamListTaken;
        const finished_wait = input_loop_guard.beginFinishedWait(task.done.load(.acquire));
        task.deinit();
        finished_wait.end();
        return selection;
    }

    pub fn sourceInventoryRefreshActive(self: *const Self) bool {
        return self.inventory_refresh_task != null;
    }

    pub fn refreshChatGptSourceInventory(self: *Self, alloc: Allocator) !void {
        if (self.auth_mode == .host_managed) return;
        if (try credentials.sourceExists(alloc, self.secret_store, .chatgpt_subscription)) {
            self.source_inventory.insert(.chatgpt_subscription);
        } else if (self.credentialSource() != .chatgpt_subscription) {
            self.source_inventory.remove(.chatgpt_subscription);
        }
    }

    fn refreshSourceInventoryWithProbe(
        self: *Self,
        alloc: Allocator,
        ctx: ?*anyopaque,
        probe: SourceProbeFn,
    ) !void {
        self.applySourceInventory(try SourceInventory.detect(alloc, ctx, probe));
    }

    fn setGooglePlanEmail(self: *Self, email: []const u8) void {
        if (email.len == 0) {
            self.google_plan_label_len = 0;
            self.google_plan_current_label_len = 0;
            return;
        }
        const prefix = "Google AI Ultra plan · ";
        const suffix = " · current";
        const max_email = @min(email.len, self.google_plan_label_buf.len - prefix.len);
        const safe_email = text_utils.prefixTerminalSafeByWidth(email[0..max_email], max_email);
        const label = std.mem.print(&self.google_plan_label_buf, "{s}{s}", .{ prefix, safe_email }) catch {
            self.google_plan_label_len = 0;
            self.google_plan_current_label_len = 0;
            return;
        };
        self.google_plan_label_len = label.len;
        const current_label = std.mem.print(&self.google_plan_current_label_buf, "{s}{s}", .{ label, suffix }) catch {
            self.google_plan_current_label_len = 0;
            return;
        };
        self.google_plan_current_label_len = current_label.len;
    }

    fn applySourceInventory(self: *Self, inventory: SourceInventory) void {
        self.source_inventory = inventory.available;
        self.unavailable_sources = inventory.unavailable;
        self.fx_login_session_available = inventory.available.contains(.fx_login);
        self.google_saved_without_active = inventory.google_saved_without_active;
        self.setGooglePlanEmail(inventory.googleEmail());
        if (!inventory.available.contains(.stored_key) and !inventory.unavailable.contains(.stored_key)) {
            self.stored_key_status = .not_found;
        }
        if (!inventory.available.contains(.fx_login) and !inventory.unavailable.contains(.fx_login)) {
            self.fx_login_status = .absent;
        }
        if (self.credentialSource()) |source| {
            if (source != .host_managed and !inventory.unavailable.contains(source)) self.source_inventory.insert(source);
        } else if (self.credential_failure) |episode| {
            const failure = episode.failure;
            if (!inventory.available.contains(failure.source) and !inventory.unavailable.contains(failure.source)) {
                debug_trace.logf("auth", "credential load failure cleared source={t} reason=source_absent", .{failure.source});
                self.credential_failure = null;
            }
        }
    }

    /// Every way the picker opens goes through here.
    fn activatePicker(self: *Self) void {
        if (!self.picker_active) {
            if (self.picker_opening) |opening| opening.run(opening.context);
        }
        self.picker_active = true;
    }

    pub fn openPicker(self: *Self, alloc: Allocator) void {
        self.openPickerForProvider(alloc, .gateway);
    }

    pub fn openPickerForProvider(
        self: *Self,
        alloc: Allocator,
        active_provider: model_provider.ProviderId,
    ) void {
        self.provider_picker_active = active_provider;
        self.openPickerWithSkip(alloc, false);
    }

    pub fn openOnboardingPicker(self: *Self, alloc: Allocator) void {
        self.openPickerWithSkip(alloc, true);
    }

    fn openPickerWithSkip(self: *Self, alloc: Allocator, include_skip: bool) void {
        self.exitSignInStage(alloc);
        self.exitApiKeyStage(alloc, .screen_replacement);
        self.clearTeamSelection(alloc);
        self.activatePicker();
        self.picker_include_skip = include_skip;
        self.picker_stage = .root;
        self.picker_selection = self.pickerView().choiceAt(0);
    }

    pub fn pickerView(self: *const Self) PickerView {
        return .{
            .active = self.picker_active,
            .available_sources = self.source_inventory,
            .unavailable_sources = self.unavailable_sources,
            .selected_choice = self.picker_selection,
            .active_source = self.credentialSource(),
            .active_provider = self.provider_picker_active,
            .include_skip = self.picker_include_skip,
            .stage = self.picker_stage,
            .fx_login_session_available = self.fx_login_session_available,
            .team_list_loading = self.team_list_task != null,
            .teams = if (self.team_selection) |*selection| selection.teams.items else &.{},
            .current_team = if (self.team_selection) |*selection|
                selection.currentTeam()
            else if (self.selected_credential) |credential|
                credential.gatewayTeam()
            else
                null,
            .team_query = self.team_query.items,
            .sign_in = self.sign_in_flow.snapshot(),
            .sign_in_source = self.sign_in_source,
            .sign_in_code_visible = self.sign_in_code_visible,
            .sign_in_code_mask_count = @min(self.sign_in_code_input.items.len, max_manual_code_mask_glyphs),
            .api_key_mask_count = self.apiKeyMaskCount(),
            .api_key_inline = self.api_key_inline,
            .api_key_target = self.api_key_target,
            .api_key_backend_label = if (self.api_key_target == .google)
                gemini_api_key.backendLabel()
            else
                credentials.storedKeyBackendLabel(),
            .google_plan_label = self.google_plan_label_buf[0..self.google_plan_label_len],
            .google_plan_current_label = self.google_plan_current_label_buf[0..self.google_plan_current_label_len],
            .google_saved_without_active = self.google_saved_without_active,
            .preparation = self.providerPreparationIntent(),
        };
    }

    pub fn movePicker(self: *Self, delta: i32) bool {
        if (!self.picker_active or delta == 0) return false;
        const picker = self.pickerView();
        const choice_count = picker.choiceCount();
        if (choice_count < 2) return false;
        var next_index = picker.selectedIndex();
        for (0..choice_count) |_| {
            next_index = if (delta < 0)
                if (next_index == 0) choice_count - 1 else next_index - 1
            else if (next_index + 1 == choice_count)
                0
            else
                next_index + 1;
            const choice = picker.choiceAt(next_index) orelse continue;
            if (!picker.choiceEnabled(choice)) continue;
            self.picker_selection = choice;
            return true;
        }
        return false;
    }

    /// Frees a team list adopted for the inline `/provider` picker. The staged
    /// picker owns its list through its stages, so an active staged picker is
    /// left alone.
    pub fn releaseLoadedTeamSelection(self: *Self, alloc: Allocator) void {
        if (self.picker_active) return;
        self.clearTeamSelection(alloc);
    }

    /// Takes ownership of a loaded team list without opening the staged picker
    /// band, so the inline `/provider` picker can render the teams as a column.
    pub fn adoptTeamSelection(self: *Self, alloc: Allocator, selection: *login_flow.TeamSelection) void {
        self.clearTeamSelection(alloc);
        self.team_selection = selection.take();
    }

    pub fn openTeamPicker(self: *Self, alloc: Allocator, selection: *login_flow.TeamSelection) void {
        self.exitSignInStage(alloc);
        self.exitApiKeyStage(alloc, .screen_replacement);
        self.clearTeamSelection(alloc);
        self.team_selection = selection.take();
        self.picker_include_skip = false;
        self.picker_stage = .change_team;
        self.picker_selection = self.defaultTeamChoice() orelse self.pickerView().choiceAt(0);
        self.team_list_from_sign_in = false;
    }

    /// Opens the team list of a Vercel sign-in that just completed. Its
    /// choice finishes that sign-in.
    pub fn openSignedInTeamPicker(self: *Self, alloc: Allocator, selection: *login_flow.TeamSelection) void {
        self.openTeamPicker(alloc, selection);
        self.team_list_from_sign_in = true;
    }

    /// Whether the team list of a Vercel sign-in that just completed is on
    /// screen (`openSignedInTeamPicker`).
    pub fn signedInTeamPickerActive(self: *const Self) bool {
        return self.teamPickerActive() and self.team_list_from_sign_in;
    }

    fn openConnectionPicker(self: *Self, alloc: Allocator) void {
        self.exitSignInStage(alloc);
        self.exitApiKeyStage(alloc, .screen_replacement);
        self.clearTeamSelection(alloc);
        self.activatePicker();
        self.picker_stage = .connections;
        self.picker_selection = self.pickerView().choiceAt(0);
    }

    pub fn openProviderPicker(
        self: *Self,
        alloc: Allocator,
        active_provider: model_provider.ProviderId,
    ) void {
        self.exitSignInStage(alloc);
        self.exitApiKeyStage(alloc, .screen_replacement);
        self.clearTeamSelection(alloc);
        self.activatePicker();
        self.picker_include_skip = false;
        self.picker_stage = .provider;
        self.provider_picker_active = active_provider;
        self.picker_selection = .{ .provider = active_provider };
    }

    pub fn teamPickerActive(self: *const Self) bool {
        return self.picker_active and self.picker_stage == .change_team;
    }

    pub fn appendTeamQueryByte(self: *Self, alloc: Allocator, byte: u8) !bool {
        if (!self.teamPickerActive()) return false;
        if (byte < 0x20 or byte == 0x7f) return false;
        if (self.team_query.items.len < max_team_query_bytes) {
            try self.team_query.append(alloc, byte);
            self.resetTeamPickerSelection();
        }
        return true;
    }

    pub fn deleteTeamQueryByte(self: *Self) bool {
        if (!self.teamPickerActive()) return false;
        if (self.team_query.items.len > 0) {
            const end = text_utils.utf8BackwardBoundary(
                self.team_query.items,
                self.team_query.items.len - 1,
            );
            self.team_query.shrinkRetainingCapacity(end);
            self.resetTeamPickerSelection();
        }
        return true;
    }

    pub fn openSwitchCredentialPicker(self: *Self, alloc: Allocator) void {
        self.exitSignInStage(alloc);
        self.exitApiKeyStage(alloc, .screen_replacement);
        self.picker_stage = .switch_credential;
        const active_source = self.credentialSource();
        self.picker_selection = if (active_source) |source|
            if (isGatewayCredentialSource(source) and self.source_inventory.contains(source))
                .{ .source = source }
            else
                self.pickerView().choiceAt(0)
        else
            self.pickerView().choiceAt(0);
    }

    pub fn openApiKeyPicker(self: *Self, alloc: Allocator) void {
        self.openApiKeyPickerWithOptions(alloc, false, false, .gateway);
    }

    pub fn openApiKeyPickerFromRoot(self: *Self, alloc: Allocator) void {
        self.openApiKeyPickerWithOptions(alloc, true, false, .gateway);
    }

    pub fn openGoogleApiKeyPicker(self: *Self, alloc: Allocator) void {
        self.openApiKeyPickerWithOptions(alloc, false, false, .google);
    }

    pub fn openGoogleApiKeyPickerFromRoot(self: *Self, alloc: Allocator) void {
        self.openApiKeyPickerWithOptions(alloc, true, false, .google);
    }

    /// Opens the key field for the inline `/provider` picker. The stage is the
    /// same one the staged panel uses, so entry, saving, and cancelling all
    /// keep working; only the rendering differs.
    pub fn openApiKeyPickerInline(self: *Self, alloc: Allocator) void {
        self.openApiKeyPickerWithOptions(alloc, false, true, .gateway);
    }

    pub fn openGoogleApiKeyPickerInline(self: *Self, alloc: Allocator) void {
        self.openApiKeyPickerWithOptions(alloc, false, true, .google);
    }

    fn openApiKeyPickerWithOptions(
        self: *Self,
        alloc: Allocator,
        returns_to_root: bool,
        is_inline: bool,
        target: ApiKeyTarget,
    ) void {
        self.exitSignInStage(alloc);
        self.exitApiKeyStage(alloc, .screen_replacement);
        self.clearTeamSelection(alloc);
        self.activatePicker();
        self.picker_stage = .api_key;
        self.picker_selection = null;
        self.api_key_returns_to_root = returns_to_root;
        self.api_key_inline = is_inline;
        self.api_key_target = target;
        _ = self.secret_entries_opened.fetchAdd(1, .release);
    }

    pub fn apiKeyInlineActive(self: *const Self) bool {
        return self.apiKeyEntryActive() and self.api_key_inline;
    }

    pub fn apiKeyMaskCount(self: *const Self) usize {
        return @min(self.api_key_input.items.len, max_api_key_mask_glyphs);
    }

    /// Leaves the key field without saving, zeroing whatever was typed.
    pub fn cancelInlineApiKeyEntry(self: *Self, alloc: Allocator) void {
        if (!self.apiKeyInlineActive()) return;
        self.exitApiKeyStage(alloc, .screen_replacement);
        self.picker_active = false;
        self.picker_stage = .root;
    }

    pub fn openSignInPicker(self: *Self, alloc: Allocator) !bool {
        return self.openSignInPickerWithParent(alloc, false, .fx_login);
    }

    pub fn openSignInPickerFromRoot(self: *Self, alloc: Allocator) !bool {
        return self.openSignInPickerWithParent(alloc, true, .fx_login);
    }

    pub fn openChatGptSignInPickerFromRoot(self: *Self, alloc: Allocator) !bool {
        if (comptime host_target.is_wasm) return error.ChatGptOAuthUnavailable;
        return self.openSignInPickerWithParent(alloc, true, .chatgpt_subscription);
    }

    pub fn openChatGptSignInPickerForProviderSwitch(self: *Self, alloc: Allocator) !bool {
        if (comptime host_target.is_wasm) return error.ChatGptOAuthUnavailable;
        return self.openSignInPickerWithParent(alloc, false, .chatgpt_subscription);
    }

    pub fn openGrokSignInPickerFromRoot(self: *Self, alloc: Allocator) !bool {
        if (comptime host_target.is_wasm) return error.GrokOAuthUnavailable;
        return self.openSignInPickerWithParent(alloc, true, .grok_subscription);
    }

    pub fn openGrokSignInPickerForProviderSwitch(self: *Self, alloc: Allocator) !bool {
        if (comptime host_target.is_wasm) return error.GrokOAuthUnavailable;
        return self.openSignInPickerWithParent(alloc, false, .grok_subscription);
    }

    pub fn openGoogleSignInPickerFromRoot(self: *Self, alloc: Allocator) !bool {
        if (comptime host_target.is_wasm) return error.GoogleOAuthUnavailable;
        return self.openSignInPickerWithParent(alloc, true, .google_subscription);
    }

    pub fn openGoogleSignInPickerForProviderSwitch(self: *Self, alloc: Allocator) !bool {
        if (comptime host_target.is_wasm) return error.GoogleOAuthUnavailable;
        return self.openSignInPickerWithParent(alloc, false, .google_subscription);
    }

    fn openSignInPickerWithParent(
        self: *Self,
        alloc: Allocator,
        returns_to_root: bool,
        source: credentials.Source,
    ) !bool {
        self.exitSignInStage(alloc);
        if (self.sign_in_flow.isSaving()) return false;
        // Before the start, so the attempt's late tokens are revoked as it.
        self.sign_in_flow.source = source;
        self.sign_in_flow.setRouteBinding(self.routeBinding());
        const started = switch (source) {
            .fx_login => try self.sign_in_flow.start(alloc, self.oauth_transport),
            .chatgpt_subscription => try chatgpt_oauth.startSignIn(&self.sign_in_flow, alloc, self.oauth_transport),
            .grok_subscription => try grok_oauth.startSignIn(&self.sign_in_flow, alloc, self.oauth_transport),
            .google_subscription => try google_oauth.startSignIn(&self.sign_in_flow, alloc, self.oauth_transport),
            else => return error.InvalidSignInSource,
        };
        if (!started) return false;
        if (self.team_sign_in) |*stale| {
            stale.deinit(alloc);
            self.team_sign_in = null;
        }
        self.exitApiKeyStage(alloc, .screen_replacement);
        self.clearTeamSelection(alloc);
        self.activatePicker();
        self.picker_stage = .sign_in;
        self.picker_selection = null;
        self.sign_in_source = source;
        self.sign_in_returns_to_root = returns_to_root;
        self.sign_in_from_provider_picker = false;
        self.sign_in_code_visible = false;
        return true;
    }

    /// Starts Vercel's sign-in for one team of the fx login, such as a team
    /// with SAML single sign-on, on the sign-in screen
    /// (`login_flow.SignInRuntime.startTeamSignIn`). Takes `request`, also
    /// when the sign-in does not start. `check` checks the teams with the
    /// new login.
    pub fn openTeamSignIn(
        self: *Self,
        alloc: Allocator,
        request: *TeamSignInRequest,
        check: ?GatewayTeamCheck,
    ) !bool {
        var owned = request.*;
        request.* = undefined;
        var request_kept = false;
        defer if (!request_kept) owned.deinit(alloc);

        self.exitSignInStage(alloc);
        const fallback_account_id: ?[]u8 = if (self.credentialSource() == .fx_login)
            null
        else
            try self.fallbackTeamSignInAccountId(alloc);
        defer if (fallback_account_id) |id| alloc.free(id);
        const expected_account_id: ?[]const u8 = if (self.credentialSource() == .fx_login)
            self.accountId()
        else
            fallback_account_id;
        const box = if (check) |value| try boxTeamCheck(alloc, value) else null;
        self.sign_in_flow.source = .fx_login;
        self.sign_in_flow.setRouteBinding(self.routeBinding());
        const started = try self.sign_in_flow.startTeamSignIn(alloc, self.oauth_transport, .{
            .team_id = owned.target.id,
            .expected_account_id = expected_account_id,
            .checker = if (box) |value| value.checker() else null,
            .checker_deinit = if (box != null) freeBoxedTeamCheck else null,
        });
        if (!started) return false;
        self.exitApiKeyStage(alloc, .screen_replacement);
        self.clearTeamSelection(alloc);
        self.activatePicker();
        self.picker_stage = .sign_in;
        self.picker_selection = null;
        self.sign_in_source = .fx_login;
        self.sign_in_returns_to_root = false;
        self.sign_in_from_provider_picker = false;
        self.sign_in_code_visible = false;
        if (self.team_sign_in) |*stale| stale.deinit(alloc);
        self.team_sign_in = owned;
        request_kept = true;
        sign_in_trace.record(.team_sso, false, "outcome=opened", .{});
        return true;
    }

    /// Returns an owned copy of the Vercel account ID from the loaded team
    /// selection or stored fx login when a team sign-in starts while another
    /// credential source is active, so cross-account detection still fires
    /// without borrowing a non-Vercel source's account ID.
    fn fallbackTeamSignInAccountId(self: *Self, alloc: Allocator) Allocator.Error!?[]u8 {
        if (self.loadedTeamSelection()) |selection| {
            if (selection.session) |session| {
                if (session.account_id) |account_id| return try alloc.dupe(u8, account_id);
            }
        }
        if (comptime !host_target.is_wasm) {
            const checked = oauth_session.loadCheckedWith(alloc, self.routeBinding()) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            };
            switch (checked) {
                .use, .learn => |loaded| {
                    var session = loaded;
                    defer session.deinit(alloc);
                    if (session.account_id) |account_id| return try alloc.dupe(u8, account_id);
                },
                .none, .verify, .changed => {},
            }
        }
        return null;
    }

    /// The team sign-in that just finished, once. The caller owns it.
    pub fn takeTeamSignIn(self: *Self) ?TeamSignInRequest {
        const request = self.team_sign_in orelse return null;
        self.team_sign_in = null;
        return request;
    }

    /// Ends a team sign-in that the person cancelled or another screen
    /// replaced. When `sign_in_flow` is already inside `.saving` or has an
    /// unpolled `.succeeded`/`.failed` transition (`.pending_settlement`), keep
    /// the request attached with `cancel_requested = true` until
    /// `pollSignInTransition` drains it so `takeTeamSignIn` still attributes
    /// the settled transition.
    fn dropTeamSignIn(self: *Self, alloc: Allocator, outcome: login_flow.CancelOutcome) void {
        const request_ptr = if (self.team_sign_in) |*request| request else return;
        switch (outcome) {
            .saving, .pending_settlement => {
                request_ptr.cancel_requested = true;
                debug_trace.logf("auth", "team sign-in kept attached while sign-in settles outcome={t}", .{outcome});
                return;
            },
            .cancelled, .idle => {},
        }
        var request = self.team_sign_in.?;
        self.team_sign_in = null;
        if (outcome == .cancelled or request.cancel_requested) sign_in_trace.record(.team_sso, false, "outcome=cancelled", .{});
        request.deinit(alloc);
    }

    pub fn signInEntryActive(self: *const Self) bool {
        return self.picker_active and self.picker_stage == .sign_in;
    }

    pub fn signInCodeEntryActive(self: *const Self) bool {
        return self.signInEntryActive() and
            self.sign_in_flow.snapshot().accepts_manual_code and
            self.sign_in_code_visible;
    }

    pub fn toggleSignInCodeEntry(self: *Self) bool {
        if (!self.signInEntryActive() or !self.sign_in_flow.snapshot().accepts_manual_code) {
            return false;
        }
        self.sign_in_code_visible = !self.sign_in_code_visible;
        if (self.sign_in_code_visible) _ = self.secret_entries_opened.fetchAdd(1, .release);
        return true;
    }

    pub fn signInBrowserUrlAlloc(self: *Self, alloc: Allocator) !?[]u8 {
        if (!self.signInEntryActive()) return null;
        return self.sign_in_flow.browserUrlAlloc(alloc);
    }

    /// True once when the sign-in worker has the device code ready.
    pub fn takeSignInBrowserPending(self: *Self) bool {
        return self.sign_in_flow.takeBrowserPending() and self.signInEntryActive();
    }

    pub fn pollSignInTransition(self: *Self, alloc: Allocator) login_flow.SignInTransition {
        const transition = self.sign_in_flow.pollTransition(alloc);
        // A failed or cancelled sign-in whose provider had already granted tokens.
        if (transition == .failed or transition == .cancelled) {
            self.revokeDiscardedSignIn(alloc, .now);
        }
        // A cancelled sign-in that its provider granted after the cancel.
        self.revokeLateSignIns(alloc, .now);
        return transition;
    }

    pub fn pulseSignIn(self: *Self, alloc: Allocator) void {
        self.sign_in_flow.pulse(alloc);
    }

    /// Forgets the access token saved before team selection once the sign-in
    /// completes, so late sign-in waiters may load the completed login.
    pub fn clearSavedSignInToken(self: *Self) void {
        self.sign_in_flow.clearSavedToken();
    }

    pub fn appendSignInCodeByte(self: *Self, alloc: Allocator, byte: u8) !bool {
        if (!self.signInCodeEntryActive()) return false;
        if (byte <= 0x20 or byte > 0x7e) return true;
        if (self.sign_in_code_input.items.len >= login_flow.max_manual_code_bytes) return true;
        try self.sign_in_code_input.ensureTotalCapacityPrecise(alloc, login_flow.max_manual_code_bytes);
        self.sign_in_code_input.appendAssumeCapacity(byte);
        return true;
    }

    pub fn deleteSignInCodeByte(self: *Self) bool {
        if (!self.signInCodeEntryActive()) return false;
        if (self.sign_in_code_input.items.len > 0) {
            self.sign_in_code_input.items.len -= 1;
            self.sign_in_code_input.allocatedSlice()[self.sign_in_code_input.items.len] = 0;
        }
        return true;
    }

    pub fn replaceSignInCodeInput(self: *Self, alloc: Allocator, input: []const u8) !bool {
        if (!self.signInCodeEntryActive()) return false;
        const code = std.mem.trim(u8, input, " \t\r\n");
        if (code.len == 0 or code.len > login_flow.max_manual_code_bytes) return false;
        for (code) |byte| {
            if (byte < 0x21 or byte > 0x7e) return false;
        }
        if (self.sign_in_code_input.capacity > 0) {
            self.sign_in_code_input.clearRetainingCapacity();
            std.crypto.secureZero(u8, self.sign_in_code_input.allocatedSlice());
        }
        try self.sign_in_code_input.ensureTotalCapacityPrecise(alloc, login_flow.max_manual_code_bytes);
        self.sign_in_code_input.appendSliceAssumeCapacity(code);
        return true;
    }

    pub fn submitSignInCode(self: *Self, alloc: Allocator) !bool {
        if (!self.signInCodeEntryActive() or self.sign_in_code_input.items.len == 0) return false;
        if (!try self.sign_in_flow.submitManualCode(alloc, self.sign_in_code_input.items)) return false;
        self.clearSignInCodeInput(alloc, .submitted);
        return true;
    }

    pub fn apiKeyEntryActive(self: *const Self) bool {
        return self.picker_active and self.picker_stage == .api_key;
    }

    pub fn secretEntriesOpened(self: *const Self) u32 {
        return self.secret_entries_opened.load(.monotonic);
    }

    /// The count of secret entries opened, for a task that must see one open
    /// the moment it does (`clipboard_read.SecretGuard`). Valid while the
    /// runtime lives.
    pub fn secretEntriesCounter(self: *const Self) *const std.atomic.Value(u32) {
        return &self.secret_entries_opened;
    }

    pub fn appendApiKeyByte(self: *Self, alloc: Allocator, byte: u8) !bool {
        if (!self.apiKeyEntryActive()) return false;
        if (self.api_key_input.items.len >= max_api_key_entry_bytes) return true;
        if (!apiKeyTakesByte(byte)) return true;
        // Reserve the entry ceiling up front so growth never abandons an
        // unzeroed buffer holding part of the key.
        try self.api_key_input.ensureTotalCapacityPrecise(alloc, max_api_key_entry_bytes);
        self.api_key_input.appendAssumeCapacity(byte);
        return true;
    }

    pub const KeyPaste = enum { taken, too_long, no_key_field };

    /// Adds pasted text to the key field whole, or not at all when the field
    /// has no room for it. Bytes the field never takes are dropped, as when
    /// typed.
    pub fn appendApiKeySlice(self: *Self, alloc: Allocator, bytes: []const u8) !KeyPaste {
        if (!self.apiKeyEntryActive()) return .no_key_field;
        var kept: usize = 0;
        for (bytes) |byte| {
            if (apiKeyTakesByte(byte)) kept += 1;
        }
        if (kept > max_api_key_entry_bytes -| self.api_key_input.items.len) return .too_long;
        for (bytes) |byte| _ = try self.appendApiKeyByte(alloc, byte);
        return .taken;
    }

    fn apiKeyTakesByte(byte: u8) bool {
        return byte >= 0x20 and byte != 0x7f;
    }

    pub fn deleteApiKeyByte(self: *Self) bool {
        if (!self.apiKeyEntryActive()) return false;
        if (self.api_key_input.items.len > 0) _ = self.api_key_input.pop();
        return true;
    }

    /// Hands the entered key to a worker and pops the stage immediately. The key
    /// store write can block for seconds on a locked keychain, and the gateway
    /// check is a network round trip; neither may run on the event loop.
    /// `takeApiKeySaveResult` reads `ticket` when the save finishes.
    pub fn beginApiKeySave(self: *Self, alloc: Allocator, ticket: ?ApiKeySaveTicket) ApiKeySaveStart {
        const start = self.beginApiKeySaveWithDeps(alloc, .{
            .ctx = self,
            .target = self.api_key_target,
            .validator = self.api_key_validator,
            .store = storeRuntimeSecret,
            .store_gemini = storeGeminiSecret,
            .loader = loadRuntimeCredentialSource,
        });
        if (start == .started) self.api_key_save_ticket = ticket;
        return start;
    }

    fn beginApiKeySaveWithDeps(self: *Self, alloc: Allocator, deps: ApiKeySaveDeps) ApiKeySaveStart {
        if (!self.apiKeyEntryActive() or self.api_key_input.items.len == 0) return .empty;

        // Ownership moves to the worker, so the stage exit below has nothing to zero.
        const key = self.api_key_input;
        self.api_key_input = .empty;

        const returns_to_root = self.api_key_returns_to_root;
        const target = deps.target;
        const action: AcquisitionAction = if (target == .google) .gemini_api_key else .setup;
        self.exitApiKeyStage(alloc, .saved);
        if (returns_to_root) self.activatePicker() else self.picker_active = false;
        if (!returns_to_root or self.picker_include_skip) {
            self.picker_stage = .root;
            self.picker_selection = if (returns_to_root) .{ .action = action } else null;
        } else {
            self.picker_stage = .connections;
            self.picker_selection = .{ .action = action };
        }

        return if (self.api_key_save.start(alloc, key, deps)) .started else .busy;
    }

    pub fn apiKeySaveInFlight(self: *const Self) bool {
        return self.api_key_save.isSaving();
    }

    /// Whether a finished save waits for `takeApiKeySaveResult`, so the
    /// caller builds its context only then.
    pub fn apiKeySaveFinished(self: *const Self) bool {
        return self.api_key_save.finished();
    }

    /// Applies a finished save on the main thread. Adopting the credential here
    /// keeps `selected_credential` off the worker. `now` is the caller's
    /// context now: a save whose ticket names another only stores its key.
    pub fn takeApiKeySaveResult(self: *Self, alloc: Allocator, now: ?KeySaveContext) ?ApiKeySaveResult {
        var outcome = self.api_key_save.take(alloc) orelse return null;
        const ticket = self.api_key_save_ticket;
        self.api_key_save_ticket = null;
        const staleness = ticketStaleness(ticket, now);
        const current = staleness == .current;
        const switch_provider = current and ticket != null and ticket.?.switch_provider;
        return switch (outcome) {
            .gateway_refused => .gateway_refused,
            .gateway_unavailable => |cause| .{ .gateway_unavailable = cause },
            .store_unsupported_for_keychain => .store_unsupported_for_keychain,
            .store_failed => .store_failed,
            .reload_failed => .reload_failed,
            .saved_while_endpoint_set => blk: {
                if (!current) {
                    debug_trace.logf("auth", "api key save stored the key only reason={t}", .{staleness});
                    break :blk .{ .saved = .{ .adopted = false } };
                }
                break :blk .saved_while_endpoint_set;
            },
            .gemini_store_unsupported_for_keychain => .gemini_store_unsupported_for_keychain,
            .gemini_store_failed => .gemini_store_failed,
            .gemini_reload_failed => .gemini_reload_failed,
            .loaded => |*credential| blk: {
                var owned = credential.*;
                outcome = .reload_failed;
                defer owned.deinit(alloc);
                if (!current) {
                    debug_trace.logf("auth", "api key save stored the key only reason={t}", .{staleness});
                    break :blk .{ .saved = .{ .adopted = false } };
                }
                break :blk .{ .saved = .{
                    .changed = self.adoptCredential(alloc, &owned),
                    .switch_provider = switch_provider,
                } };
            },
            .gemini_loaded => |*credential| blk: {
                var owned = credential.*;
                outcome = .gemini_reload_failed;
                defer owned.deinit(alloc);
                if (!current) {
                    debug_trace.logf("auth", "api key save stored the key only reason={t}", .{staleness});
                    break :blk .{ .gemini_saved = .{ .adopted = false } };
                }
                break :blk .{ .gemini_saved = .{
                    .changed = self.adoptCredential(alloc, &owned),
                    .switch_provider = switch_provider,
                } };
            },
        };
    }

    const TicketStaleness = enum { current, provider_choice_changed, routing_changed, credential_changed };

    /// Whether the context changed since the person pressed Enter, and how.
    /// A save with no ticket keeps no context, so it always adopts. A
    /// credential fx had not picked at Enter may be picked since.
    fn ticketStaleness(ticket: ?ApiKeySaveTicket, now: ?KeySaveContext) TicketStaleness {
        const asked = (ticket orelse return .current).asked;
        const context = now orelse return .provider_choice_changed;
        if (asked.choice_generation != context.choice_generation) return .provider_choice_changed;
        if (asked.routing_stamp != context.routing_stamp) return .routing_changed;
        const asked_credential = asked.credential_stamp orelse return .current;
        if (context.credential_stamp != asked_credential) return .credential_changed;
        return .current;
    }

    /// Names the credential a request to `provider` would be sent with: its
    /// authority, but not its token. Null while fx has picked none for
    /// `provider` yet, such as before a local connection's first turn, when
    /// the credential held is the gateway's.
    pub fn credentialStampFor(self: *const Self, provider: model_provider.ProviderId) ?u64 {
        const credential = self.selected_credential orelse return null;
        const facts = credentialAuthorityFacts(credential);
        if (!model_provider.authorizesCredential(provider, facts.source)) return null;
        if (provider == .configured) {
            const bound = self.configured_for orelse return null;
            if (!bound.eql(provider)) return null;
        }
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(@tagName(facts.source));
        hashOptionalBytes(&hasher, facts.account_id);
        hashOptionalBytes(&hasher, facts.team);
        return hasher.final();
    }

    /// Changes whenever a provider preparation, a sign-in, or its team
    /// choice starts or ends. A model change keeps it.
    pub fn routingStamp(self: *const Self) u64 {
        const sign_in_runs = self.sign_in_flow.snapshot().state == .polling;
        const flags = [_]u8{
            @intFromBool(self.provider_preparation != null),
            @intFromBool(sign_in_runs),
            @intFromBool(self.team_selection != null),
        };
        return std.hash.Wyhash.hash(0, &flags);
    }

    pub fn signInFromProviderPicker(self: *const Self) bool {
        return self.sign_in_from_provider_picker;
    }

    pub fn setSignInFromProviderPicker(self: *Self, value: bool) void {
        self.sign_in_from_provider_picker = value;
    }

    pub fn popPickerStage(self: *Self, alloc: Allocator) bool {
        if (!self.picker_active) return false;
        const stage = self.picker_stage;
        if (stage == .root) {
            self.closePicker(alloc);
            return true;
        }
        if (stage == .provider) {
            self.picker_stage = .root;
            self.picker_selection = .{ .action = .switch_provider };
            return true;
        }
        if (stage == .connections) {
            self.picker_stage = .root;
            self.picker_selection = .{ .action = .connections };
            return true;
        }

        if (stage == .sign_in) {
            const returns_to_root = self.sign_in_returns_to_root;
            self.dropTeamSignIn(alloc, self.cancelSignInOutcome(alloc));
            self.clearSignInCodeInput(alloc, .cancel);
            self.sign_in_returns_to_root = false;
            self.sign_in_from_provider_picker = false;
            if (!returns_to_root) {
                self.picker_active = false;
                self.picker_stage = .root;
                self.picker_selection = null;
                return true;
            }
            if (!self.picker_include_skip) {
                self.clearTeamSelection(alloc);
                self.picker_stage = .connections;
                self.picker_selection = .{ .action = switch (self.sign_in_source) {
                    .chatgpt_subscription => .chatgpt_login,
                    .grok_subscription => .grok_login,
                    .google_subscription => .google_login,
                    else => .login,
                } };
                return true;
            }
        }

        if (stage == .api_key) {
            const returns_to_root = self.api_key_returns_to_root;
            const target = self.api_key_target;
            const action: AcquisitionAction = if (target == .google) .gemini_api_key else .setup;
            self.exitApiKeyStage(alloc, .cancel);
            if (!returns_to_root) {
                self.picker_active = false;
                self.picker_stage = .root;
                self.picker_selection = null;
                return true;
            }
            if (!self.picker_include_skip) {
                self.clearTeamSelection(alloc);
                self.picker_stage = .connections;
                self.picker_selection = .{ .action = action };
                return true;
            }
            self.clearTeamSelection(alloc);
            self.picker_stage = .root;
            self.picker_selection = .{ .action = action };
            return true;
        }

        self.clearTeamSelection(alloc);
        self.picker_stage = .root;
        self.picker_selection = .{ .action = switch (stage) {
            .root => unreachable,
            .connections => unreachable,
            .provider => unreachable,
            .sign_in => if (self.sign_in_source == .chatgpt_subscription)
                .chatgpt_login
            else if (self.sign_in_source == .grok_subscription)
                .grok_login
            else if (self.sign_in_source == .google_subscription)
                .google_login
            else
                .login,
            .api_key => unreachable,
            .change_team => .change_team,
            .switch_credential => .switch_credential,
        } };
        return true;
    }

    pub fn closePicker(self: *Self, alloc: Allocator) void {
        self.exitSignInStage(alloc);
        self.exitApiKeyStage(alloc, .screen_replacement);
        self.clearTeamSelection(alloc);
        self.picker_active = false;
        self.picker_stage = .root;
    }

    pub fn takePickerChoice(self: *Self, alloc: Allocator) ?Choice {
        if (!self.picker_active) return null;
        if (self.picker_stage == .sign_in or self.picker_stage == .api_key) return null;
        const choice = self.picker_selection;
        const selected = choice orelse return null;
        if (!self.pickerView().choiceEnabled(selected)) return null;

        switch (self.picker_stage) {
            .sign_in, .api_key => unreachable,
            .connections => switch (selected) {
                .action => |action| switch (action) {
                    .login, .chatgpt_login, .grok_login, .google_login => self.closePicker(alloc),
                    .gemini_api_key, .setup => {},
                    .connections,
                    .change_team,
                    .switch_credential,
                    .switch_provider,
                    .automatic,
                    => unreachable,
                },
                .provider, .source, .team => unreachable,
            },
            .provider => switch (selected) {
                .provider => self.closePicker(alloc),
                .source, .action, .team => unreachable,
            },
            .root => switch (selected) {
                .provider => unreachable,
                .source => self.closePicker(alloc),
                .action => |action| switch (action) {
                    .connections => {
                        self.openConnectionPicker(alloc);
                        return null;
                    },
                    .change_team => {},
                    .switch_provider => {},
                    .switch_credential => {
                        self.openSwitchCredentialPicker(alloc);
                        return null;
                    },
                    .gemini_api_key, .setup => {},
                    // Only reachable from the switch screen, never the root.
                    .automatic => unreachable,
                    .login, .chatgpt_login, .grok_login, .google_login => self.closePicker(alloc),
                },
                .team => unreachable,
            },
            .change_team => switch (selected) {
                .team => {},
                .provider, .source, .action => unreachable,
            },
            .switch_credential => switch (selected) {
                .source => self.closePicker(alloc),
                // Automatic is the only action this stage offers; the app
                // handler clears the stored choice and closes the picker.
                .action => |action| std.debug.assert(action == .automatic),
                .provider, .team => unreachable,
            },
        }
        return choice;
    }

    /// Cancels the sign-in atomically under `sign_in_flow`'s mutex, revokes the
    /// tokens its provider had already granted, and returns the resulting
    /// `login_flow.CancelOutcome`.
    pub fn cancelSignInOutcome(self: *Self, alloc: Allocator) login_flow.CancelOutcome {
        const outcome = self.sign_in_flow.cancelOutcome(alloc);
        self.revokeDiscardedSignIn(alloc, .now);
        return outcome;
    }

    /// Revokes the tokens of a sign-in that a cancel or a failed completion
    /// dropped after its provider granted them, quietly, since the person did
    /// not ask for it.
    /// The tokens are kept first (`pending_revocation`), so a revocation
    /// that does not finish now runs again at the next start.
    fn revokeDiscardedSignIn(self: *Self, alloc: Allocator, when: RevokeWhen) void {
        const discarded = self.sign_in_flow.takeDiscarded() orelse return;
        self.revokeDroppedSignIn(alloc, discarded, self.sign_in_source, when);
    }

    /// Revokes the tokens each cancelled sign-in got from its provider after
    /// the cancel, once its worker ended, as the source it signed in to.
    fn revokeLateSignIns(self: *Self, alloc: Allocator, when: RevokeWhen) void {
        while (self.sign_in_flow.takeLate()) |late| self.revokeDroppedSignIn(alloc, late.tokens, late.source, when);
    }

    const RevokeWhen = enum { now, keep_only };

    fn revokeDroppedSignIn(self: *Self, alloc: Allocator, dropped: login_flow.DiscardedSignIn, source: credentials.Source, when: RevokeWhen) void {
        var discarded = dropped;
        defer discarded.deinit(alloc);
        if (comptime host_target.is_wasm) return;
        const target = (RemoteRevocation.ofDiscardedSignIn(source, discarded) catch null) orelse {
            debug_trace.logf("auth", "dropped sign-in tokens not revoked source={t} reason=unrevocable", .{source});
            return;
        };
        // Only a revocation that starts now holds the kept tokens with a lease.
        switch (when) {
            .now => {
                const kept = pending_revocation.keep(alloc, target.keptSource(), target.keptTokens());
                debug_trace.logf("auth", "dropped sign-in tokens to revoke source={t} kept={} when={t}", .{ source, kept != null, when });
                // Abandons `target` itself when the worker cannot start.
                _ = self.startRemoteRevocation(target, kept, true);
            },
            .keep_only => {
                const kept = pending_revocation.keepUnleased(alloc, target.keptSource(), target.keptTokens());
                debug_trace.logf("auth", "dropped sign-in tokens to revoke source={t} kept={} when={t}", .{ source, kept, when });
                var owned = target;
                owned.deinit();
            },
        }
    }

    fn exitSignInStage(self: *Self, alloc: Allocator) void {
        if (self.picker_stage != .sign_in) return;
        self.dropTeamSignIn(alloc, self.cancelSignInOutcome(alloc));
        self.clearSignInCodeInput(alloc, .screen_replacement);
        self.sign_in_returns_to_root = false;
        self.sign_in_from_provider_picker = false;
    }

    fn clearSignInCodeInput(self: *Self, alloc: Allocator, reason: ManualCodeClearReason) void {
        const byte_count = self.sign_in_code_input.items.len;
        self.sign_in_code_visible = false;
        if (self.sign_in_code_input.capacity > 0) {
            secret.zeroAndFree(alloc, self.sign_in_code_input.allocatedSlice());
            self.sign_in_code_input = .empty;
        }
        if (byte_count > 0) {
            debug_trace.logf(
                "auth",
                "authorization code entry cleared reason={s} bytes={d}",
                .{ @tagName(reason), byte_count },
            );
        }
    }

    /// The loaded team list regardless of which picker is presenting it: the
    /// staged picker only shows it during its team stage, while the inline
    /// `/provider` picker renders it as a column without opening a stage.
    pub fn loadedTeamSelection(self: *Self) ?*login_flow.TeamSelection {
        return if (self.team_selection) |*selection| selection else null;
    }

    /// Moves the credential into this session and returns whether any observed
    /// credential field changed. Callers that distinguish secret rotation from
    /// authority replacement should use `adoptPreparedCredential`.
    pub fn adoptCredential(self: *Self, alloc: Allocator, credential: *credentials.Credential) bool {
        return self.adoptPreparedCredential(alloc, credential) != .none;
    }

    /// Moves one complete prepared credential into this runtime. The result
    /// separates token/refresh-deadline rotation from provider, source,
    /// account, or team authority changes so callers can preserve valid caches.
    pub fn adoptPreparedCredential(
        self: *Self,
        alloc: Allocator,
        credential: *credentials.Credential,
    ) auth_transition.CredentialChange {
        const change = self.preparedCredentialChange(credential.*);
        if (change == .authority) _ = self.cancelProviderPreparation();
        self.cancelPromptCredentialRefresh();
        const source = credential.source;
        {
            self.selection_mutex.lockUncancelable(io_mod.getIo());
            defer self.selection_mutex.unlock(io_mod.getIo());
            if (self.selected_credential) |*selected| selected.deinit(alloc);
            self.selected_credential = credential.*;
        }
        if (isGatewayCredentialSource(source)) self.gateway_signed_out = false;
        self.configured_for = null;
        self.credential_failure = null;
        credential.token = &.{};
        credential.account_id = null;
        credential.team_id = null;
        credential.team_slug = null;
        self.source_inventory.insert(source);
        self.unavailable_sources.remove(source);
        if (source == .fx_login) self.fx_login_session_available = true;
        if (source == .stored_key) self.stored_key_status = .not_attempted;
        if (self.selected_credential) |adopted| {
            const owner = @intFromPtr(self);
            if (source == .host_managed or self.auth_mode == .host_managed) {
                if (adopted.token.len > 0) {
                    secret.setActiveHostManagedTokenFor(owner, adopted.token);
                } else {
                    secret.clearActiveHostManagedTokenFor(owner);
                }
            } else {
                secret.clearActiveHostManagedTokenFor(owner);
            }
            if (adopted.source == .fx_login and !self.route_binding.isBound()) {
                var key_buf: login_store.KeyBuffer = .{};
                if (login_store.keyFor(&key_buf, adopted.account_id, adopted.team_id, adopted.team_slug)) |_| {
                    // Best-effort initial pin when startup resolved the credential before Runtime existed.
                    self.route_binding.bind(key_buf.slice()) catch {};
                } else |_| {}
            }
            _ = self.auth_epoch.fetchAdd(1, .acq_rel);
            resetRequestPathCredentialVerification();
        }
        return change;
    }

    /// Decides, on a worker thread, a credential that worker refreshed for
    /// the request it sent with `job` (`auth_transition.decideWorkerRefresh`).
    /// It reads the selection under `selection_mutex`, so a switch on the
    /// main thread never changes it under the read.
    pub fn workerRefreshDecision(
        self: *Self,
        job: auth_transition.WorkerSignIn,
        refreshed: credentials.Credential,
    ) auth_transition.WorkerRefresh {
        self.selection_mutex.lockUncancelable(io_mod.getIo());
        defer self.selection_mutex.unlock(io_mod.getIo());
        const selected = if (self.selected_credential) |credential| credentialAuthorityFacts(credential) else null;
        return auth_transition.decideWorkerRefresh(job, selected, credentialAuthorityFacts(refreshed));
    }

    /// What `adoptWorkerRefresh` did with a worker's refreshed credential.
    pub const WorkerAdoption = enum {
        /// The selection took it.
        adopted,
        /// The selection is on another provider, so it stays as it is.
        other_provider,
        /// The selection no longer takes it: there is none, such as after
        /// the person signed out since the worker read it, or it is on the
        /// same provider with another authority, such as a team the person
        /// chose since then.
        authority_changed,
    };

    /// Adopts, on the main thread, a credential a worker refreshed and sent
    /// for the selection: only when the selection is on the credential's
    /// provider and keeps its authority. A selection on another provider,
    /// such as the fork on screen's while a hidden worker renews its own
    /// sign-in, stays as it is.
    pub fn adoptWorkerRefresh(self: *Self, alloc: Allocator, credential: *credentials.Credential) WorkerAdoption {
        const selected = self.selected_credential orelse return .authority_changed;
        if (!credentialAuthorityFacts(selected).provider.same_authority(credentialAuthorityFacts(credential.*).provider)) return .other_provider;
        if (self.storedCredentialChange(credential.*) == .authority) return .authority_changed;
        _ = self.adoptPreparedCredential(alloc, credential);
        return .adopted;
    }

    pub fn preparedCredentialChange(
        self: *const Self,
        credential: credentials.Credential,
    ) auth_transition.CredentialChange {
        return if (self.selected_credential) |selected|
            auth_transition.decideCredentialChange(
                credentialAuthorityFacts(selected),
                credentialAuthorityFacts(credential),
                !std.mem.eql(u8, selected.token, credential.token) or
                    selected.refresh_after_ms != credential.refresh_after_ms,
            )
        else
            .authority;
    }

    /// How a login read again from the store differs from the selected one.
    /// It is the selected login once more, so not a change of authority,
    /// only when it is of the same account and the same team: the same team
    /// id, or the same slug when one of them names no id, as an old login
    /// saved with only the slug that a sign-in saved again with the id. Any
    /// other team or account is a change of authority, which fx never takes
    /// without the person's choice (`LoginPerTeam.tla` `NoSilentMove`).
    pub fn storedCredentialChange(
        self: *const Self,
        credential: credentials.Credential,
    ) auth_transition.CredentialChange {
        const change = self.preparedCredentialChange(credential);
        if (change != .authority) return change;
        const selected = self.selected_credential orelse return change;
        if (selected.source != .fx_login or credential.source != .fx_login) return change;
        if (!sameGatewayTeam(selected, credential)) return change;
        // An account fx learned since the selected login was read is the
        // same login; a different one is not.
        if (selected.accountId()) |account| {
            const other = credential.accountId() orelse return change;
            if (!std.mem.eql(u8, account, other)) return change;
        }
        return .secret_only;
    }

    fn selectSourceWithLoader(
        self: *Self,
        alloc: Allocator,
        source: credentials.Source,
        ctx: ?*anyopaque,
        loader: CredentialLoaderFn,
    ) !?bool {
        var credential = (try loader(ctx, alloc, source)) orelse return null;
        defer credential.deinit(alloc);
        if (credential.source != source) {
            // While the gateway endpoint is set, every Gateway source loads
            // as its key, so another Gateway sign-in waits until the setting
            // is removed and the choice reads as unavailable.
            if (credential.source == credentials.gateway_endpoint_source and gateway_endpoint.isSet()) return null;
            return error.CredentialSourceMismatch;
        }
        return self.adoptCredential(alloc, &credential);
    }

    pub fn selectSource(self: *Self, alloc: Allocator, source: credentials.Source) !?bool {
        return self.selectSourceWithLoader(alloc, source, self, loadRuntimeCredentialSource);
    }

    pub fn selectForProvider(
        self: *Self,
        alloc: Allocator,
        provider: model_provider.ProviderId,
        preferred: ?credentials.Source,
    ) Allocator.Error!ProviderCredentialSelection {
        if (self.auth_mode == .host_managed) return .unchanged;
        const current_source = self.credentialSource();
        const effective_preferred = credentials.effectivePreferred(provider, preferred);
        const matches_preferred = if (effective_preferred) |wanted| current_source == wanted else true;
        const gateway_endpoint_active = provider == .gateway and gateway_endpoint.isSet();
        // PCQ-6: after an explicit Gateway `/logout`, stay signed out until the
        // user explicitly signs in or selects a Gateway credential source again.
        if (provider == .gateway and self.gateway_signed_out and preferred == null and !gateway_endpoint_active) {
            return .missing;
        }
        if (provider != .configured and
            !gateway_endpoint_active and
            model_provider.authorizesCredential(provider, current_source) and
            matches_preferred)
        {
            return .unchanged;
        }

        var resolution = credentials.resolveForProviderWith(
            alloc,
            self.oauth_transport,
            self.secret_store,
            .stored,
            provider,
            preferred,
            self.routeBinding(),
        ) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return .{ .failed = .{
                .source = requestedSource(provider, preferred) orelse .fx_login,
                .err = err,
            } };
        };
        defer if (resolution.credential) |*credential| credential.deinit(alloc);
        if (resolution.credential) |*credential| {
            const changed = self.adoptCredential(alloc, credential);
            if (provider == .configured) self.configured_for = provider;
            return if (changed) .selected else .unchanged;
        }
        if (resolution.failure) |failure| return .{ .failed = failure };
        return .missing;
    }

    /// `wake` wakes the terminal loop when a prompt credential refresh ends so
    /// a waiting turn starts at once instead of waiting for the next idle poll.
    /// Copied into each task at spawn and invoked on its worker thread.
    pub fn wakeLoopOnPromptRefresh(self: *Self, wake: *const fn () void) void {
        self.prompt_refresh_wake = wake;
    }

    pub fn beginPromptCredentialRefresh(self: *Self) PromptCredentialRefreshStart {
        if (comptime host_target.is_wasm or builtin.single_threaded) return .not_needed;
        if (self.auth_mode == .host_managed) return .not_needed;
        self.freeFinishedPromptRefreshes();
        if (self.prompt_credential_refresh_task != null) return .pending;
        const credential = self.selected_credential orelse return .not_needed;
        if (!credentials.sourceRefreshable(credential.source)) return .not_needed;
        self.prompt_credential_refresh_task = PromptCredentialRefreshTask.start(
            self.oauth_transport,
            credential.source,
            credential.accountId(),
            if (credential.source == .fx_login) credential.gatewayTeam() else null,
            self.routeBinding(),
            self.vaultEpoch(),
            self.prompt_refresh_wake,
        ) catch |err| {
            debug_trace.logf("auth", "prompt credential refresh task unavailable err={s}", .{@errorName(err)});
            return .failed;
        };
        return .started;
    }

    pub fn pollPromptCredentialRefresh(self: *Self) PromptCredentialRefreshPoll {
        const task = self.prompt_credential_refresh_task orelse return .idle;
        if (!task.poll()) return .pending;
        self.prompt_credential_refresh_task = null;
        const adopt_binding = if (task.start_epoch == self.vaultEpoch()) &self.route_binding else null;
        return task.takeResult(adopt_binding);
    }

    /// The prompt no longer waits for its refresh. A refresh that still runs
    /// is never cut off: the runtime keeps it until it ends and saves the new
    /// login, and nothing waits for it here.
    pub fn cancelPromptCredentialRefresh(self: *Self) void {
        const task = self.prompt_credential_refresh_task orelse return;
        self.prompt_credential_refresh_task = null;
        self.freeFinishedPromptRefreshes();
        if (task.poll()) return task.deinit();
        self.abandoned_prompt_refreshes.append(std.heap.c_allocator, task) catch {
            debug_trace.logf("auth", "prompt credential refresh awaited reason=no_memory_to_keep_it", .{});
            return task.deinit();
        };
        debug_trace.logf("auth", "prompt credential refresh left running reason=prompt_cancelled", .{});
    }

    fn freeFinishedPromptRefreshes(self: *Self) void {
        var i: usize = 0;
        while (i < self.abandoned_prompt_refreshes.items.len) {
            const task = self.abandoned_prompt_refreshes.items[i];
            if (!task.poll()) {
                i += 1;
                continue;
            }
            _ = self.abandoned_prompt_refreshes.swapRemove(i);
            task.deinit();
        }
    }

    /// For the process's exit, which waits only until the awake-clock time
    /// `deadline_ms`, the exit's handover (`closer.exitHandoverMs`), and frees
    /// nothing: the process ends next. Sign-out revocations in flight and an
    /// API key save get until then, and the rest ends with the process. A
    /// revocation left this way whose tokens are kept (`pending_revocation`) is
    /// retried at the next start; a key save left this way did not happen. A
    /// sign-in still running is cancelled, its worker gets until the
    /// deadline, and the tokens its provider granted are kept for the next
    /// start to revoke, as `deinit` does; a worker still running then ends
    /// with the process.
    pub fn waitForExit(self: *Self, alloc: Allocator, deadline_ms: i64) void {
        const io = io_mod.getIo();
        for (self.remote_revocation_tasks.items) |task| {
            while (!task.done.isSet()) {
                const left_ms = deadline_ms - io_mod.awakeMilliTimestamp();
                if (left_ms <= 0) break;
                const deadline = std.Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromMilliseconds(left_ms), .clock = .awake });
                // A spurious wakeup also reports a timeout, so the clock decides.
                task.done.waitTimeout(io, .{ .deadline = deadline }) catch |err| switch (err) {
                    error.Timeout => {},
                    error.Canceled => break,
                };
            }
            if (!task.done.isSet()) {
                debug_trace.logf("auth", "remote revocation dropped reason=exit_deadline source={t} kept={}", .{ task.target.source(), task.kept != null });
                task.cancel.store(true, .seq_cst);
            }
        }
        while (self.api_key_save.isSaving()) {
            if (io_mod.awakeMilliTimestamp() >= deadline_ms) {
                debug_trace.logf("auth", "api key save left reason=exit_deadline", .{});
                break;
            }
            io_mod.sleep(api_key_save_exit_poll_ms * std.time.ns_per_ms);
        }
        _ = self.sign_in_flow.cancel(alloc);
        // A cancelled sign-in's worker gets until the deadline, so tokens its
        // provider granted after the cancel are kept for the next start, and
        // so does a save that passed its gate before the cancel.
        self.sign_in_flow.awaitRetired(deadline_ms);
        self.sign_in_flow.awaitSave(deadline_ms);
        self.revokeDiscardedSignIn(alloc, .keep_only);
        self.revokeLateSignIns(alloc, .keep_only);
    }

    /// For process exit, which never waits: prompt refreshes still running,
    /// which are never cut off, are left to end with the process.
    pub fn leavePromptRefreshesForExit(self: *Self) void {
        if (self.prompt_credential_refresh_task) |task| task.leaveForExit();
        self.prompt_credential_refresh_task = null;
        for (self.abandoned_prompt_refreshes.items) |task| task.leaveForExit();
        self.abandoned_prompt_refreshes.deinit(std.heap.c_allocator);
        self.abandoned_prompt_refreshes = .empty;
    }

    /// Revokes a signed-out session's tokens on a worker and takes ownership
    /// of `target`. Returns false, after abandoning `target`, when the worker
    /// cannot start; the revocation then did not happen, and the tokens stay
    /// kept for a retry. `kept` is this fx's lease on `target`'s tokens, kept
    /// to revoke later (`pending_revocation`), or null when they are not kept.
    pub fn beginRemoteRevocation(self: *Self, target: RemoteRevocation, kept: ?pending_revocation.Lease) bool {
        return self.startRemoteRevocation(target, kept, false);
    }

    fn startRemoteRevocation(self: *Self, target: RemoteRevocation, kept: ?pending_revocation.Lease, quiet: bool) bool {
        var owned = target;
        if (comptime builtin.single_threaded) {
            owned.abandon(kept);
            return false;
        }
        self.remote_revocation_tasks.ensureUnusedCapacity(std.heap.c_allocator, 1) catch {
            owned.abandon(kept);
            return false;
        };
        const task = RemoteRevocationTask.start(self.oauth_transport, owned, kept, quiet) catch |err| {
            debug_trace.logf("auth", "remote revocation task unavailable source={t} err={s}", .{ owned.source(), @errorName(err) });
            owned.abandon(kept);
            return false;
        };
        self.remote_revocation_tasks.appendAssumeCapacity(task);
        return true;
    }

    /// Starts revoking, on a worker, the sign-outs that earlier logouts kept
    /// because their provider did not confirm them. A host that manages
    /// credentials keeps none.
    pub fn beginKeptSignOutRetry(self: *Self) void {
        if (comptime builtin.single_threaded) return;
        if (self.kept_sign_out_retry_task != null or self.authMode() == .host_managed) return;
        self.kept_sign_out_retry_task = KeptSignOutRetryTask.start(self.oauth_transport) catch |err| blk: {
            debug_trace.logf("auth", "kept sign-out retry unavailable err={s}", .{@errorName(err)});
            break :blk null;
        };
    }

    /// How many kept sign-outs the start retry found dropped before fx could
    /// revoke them, once; 0 until that retry ends.
    pub fn takeKeptSignOutsDropped(self: *Self) u32 {
        const task = self.kept_sign_out_retry_task orelse return 0;
        return task.takeDropped();
    }

    /// Returns one finished revocation's outcome, or null when none finished.
    pub fn takeRemoteRevocation(self: *Self) ?RemoteRevocationOutcome {
        for (self.remote_revocation_tasks.items, 0..) |task, index| {
            if (!task.done.isSet()) continue;
            _ = self.remote_revocation_tasks.swapRemove(index);
            const finished_wait = input_loop_guard.beginFinishedWait(task.done.isSet());
            defer finished_wait.end();
            return task.finish();
        }
        return null;
    }

    /// Starts resolving the launch credential on a worker. Returns false when
    /// the worker cannot start; the caller then resolves the credential inline.
    pub fn beginStartupCredentialLoad(self: *Self, request: StartupCredentialRequest) bool {
        // Single-threaded builds have no worker; the caller resolves inline.
        if (comptime builtin.single_threaded) return false;
        std.debug.assert(self.startup_credential_task == null);
        self.startup_credential_epoch = self.vaultEpoch();
        self.startup_credential_task = StartupCredentialTask.start(self.secret_store, request, self.routeBinding()) catch |err| {
            debug_trace.logf("auth", "startup credential worker unavailable err={s}", .{@errorName(err)});
            return false;
        };
        return true;
    }

    /// Probing every source loads the Keychain framework, and the launch only
    /// needs the inventory for onboarding, so an active credential lets the
    /// probe wait until after the first frame.
    pub fn deferStartupSourceInventory(self: *Self) void {
        self.startup_inventory_deferred = true;
    }

    /// Returns true once when the deferred launch inventory is due.
    pub fn takeDeferredStartupSourceInventory(self: *Self) bool {
        const deferred = self.startup_inventory_deferred;
        self.startup_inventory_deferred = false;
        return deferred;
    }

    pub fn startupCredentialPending(self: *const Self) bool {
        return self.startup_credential_task != null;
    }

    /// Returns the finished launch credential lookup once; null while it runs.
    pub fn takeStartupCredentialLoad(self: *Self) ?StartupCredentialOutcome {
        const task = self.startup_credential_task orelse return null;
        if (!task.done.load(.acquire)) return null;
        self.startup_credential_task = null;
        var task_binding: oauth_session.RouteBinding = .init();
        const outcome = task.takeOutcome(&task_binding);
        if (self.vaultEpoch() == self.startup_credential_epoch) {
            self.route_binding.adoptIfUnbound(&task_binding);
        }
        return outcome;
    }

    pub fn refreshSelectedCredentialIfNeeded(
        self: *Self,
        alloc: Allocator,
    ) !auth_transition.CredentialChange {
        if (self.auth_mode == .host_managed) return .none;
        const selected = self.selected_credential orelse return .none;
        const source = selected.source;
        if (!credentials.sourceRefreshable(source)) return .none;
        const expected_account_id = selected.accountId();
        const expected_team = if (source == .fx_login) selected.gatewayTeam() else null;

        var credential = (try refreshCredentialForRoute(
            self.oauth_transport,
            alloc,
            source,
            .if_needed,
            expected_account_id,
            expected_team,
            null,
            self.routeBinding(),
        )) orelse {
            if (self.credentialNeedsRefresh()) return error.CredentialRefreshUnavailable;
            return .none;
        };
        defer credential.deinit(alloc);
        if (self.storedCredentialChange(credential) == .authority) {
            return error.CredentialAuthorityChanged;
        }
        return self.adoptPreparedCredential(alloc, &credential);
    }

    /// Drops the selected credential, invalidates its vault slot, and clears
    /// the active host-managed redaction token (`RULES.md` R4.8).
    pub fn clearCredential(self: *Self, alloc: Allocator) void {
        self.dropSelectedCredentialWithEvent(alloc, .invalidated);
    }

    /// Drops the selected credential, whose it was (`configured_for`), and its failure, so no part of the old
    /// selection outlives it (R4.8).
    fn dropSelectedCredential(self: *Self, alloc: Allocator) void {
        self.dropSelectedCredentialWithEvent(alloc, .invalidated);
    }

    fn dropSelectedCredentialWithEvent(self: *Self, alloc: Allocator, event: VaultEvent) void {
        var previous_source: ?credentials.Source = null;
        {
            self.selection_mutex.lockUncancelable(io_mod.getIo());
            defer self.selection_mutex.unlock(io_mod.getIo());
            if (self.selected_credential) |*credential| {
                previous_source = credential.source;
                credential.deinit(alloc);
            }
            self.selected_credential = null;
        }
        self.configured_for = null;
        self.credential_failure = null;
        secret.clearActiveHostManagedTokenFor(@intFromPtr(self));
        _ = self.invalidateVault(previous_source, event);
    }

    /// Drops the current selection and re-runs precedence after the user clears
    /// a remembered credential source.
    pub fn reselectByPrecedence(self: *Self, alloc: Allocator) !bool {
        return self.reselectByPrecedenceWithDeps(alloc, self, probeCredentialSource, loadRuntimeCredentialSource);
    }

    fn reselectByPrecedenceWithDeps(
        self: *Self,
        alloc: Allocator,
        ctx: ?*anyopaque,
        probe: SourceProbeFn,
        loader: CredentialLoaderFn,
    ) !bool {
        const previous = self.credentialSource();
        self.dropSelectedCredential(alloc);

        try self.refreshSourceInventoryWithProbe(alloc, ctx, probe);
        // While the gateway endpoint is set, its key is the one Gateway
        // credential, whichever other sources are there.
        if (gateway_endpoint.isSet()) {
            if (try self.selectSourceWithLoader(alloc, credentials.gateway_endpoint_source, ctx, loader) != null) {
                return self.credentialSource() != previous;
            }
            self.onboarding_skipped = false;
            return previous != null;
        }
        for (credential_source_order) |source| {
            if (!isGatewayCredentialSource(source)) continue;
            if (!self.source_inventory.contains(source)) continue;
            if (try self.selectSourceWithLoader(alloc, source, ctx, loader) != null) {
                return self.credentialSource() != previous;
            }
            self.source_inventory.remove(source);
        }
        self.onboarding_skipped = false;
        return previous != null;
    }

    pub fn reconcileAfterChatGptLogout(self: *Self, alloc: Allocator) !bool {
        const was_available = self.source_inventory.contains(.chatgpt_subscription);
        const was_active = self.credentialSource() == .chatgpt_subscription;
        if (was_active) {
            self.dropSelectedCredentialWithEvent(alloc, .signed_out);
        } else {
            _ = self.invalidateVault(.chatgpt_subscription, .signed_out);
        }
        try self.refreshSourceInventory(alloc);
        return was_active or was_available;
    }

    pub fn reconcileAfterGrokLogout(self: *Self, alloc: Allocator) !bool {
        const was_available = self.source_inventory.contains(.grok_subscription);
        const was_active = self.credentialSource() == .grok_subscription;
        if (was_active) {
            self.dropSelectedCredentialWithEvent(alloc, .signed_out);
        } else {
            _ = self.invalidateVault(.grok_subscription, .signed_out);
        }
        try self.refreshSourceInventory(alloc);
        return was_active or was_available;
    }

    pub fn reconcileAfterGoogleLogout(self: *Self, alloc: Allocator) !bool {
        const was_available = self.source_inventory.contains(.gemini_api_key) or
            self.source_inventory.contains(.google_subscription);
        const was_active = self.credentialSource() == .gemini_api_key or
            self.credentialSource() == .google_subscription;
        if (was_active) {
            self.dropSelectedCredentialWithEvent(alloc, .signed_out);
        }
        _ = self.invalidateVault(.google_subscription, .signed_out);
        _ = self.invalidateVault(.gemini_api_key, .signed_out);
        try self.refreshSourceInventory(alloc);
        return was_active or was_available;
    }

    pub fn reconcileAfterFxLoginLogout(self: *Self, alloc: Allocator) !bool {
        return self.reconcileAfterFxLoginLogoutWithDeps(
            alloc,
            self,
            probeCredentialSource,
            loadRuntimeCredentialSource,
        );
    }

    fn reconcileAfterFxLoginLogoutWithDeps(
        self: *Self,
        alloc: Allocator,
        ctx: ?*anyopaque,
        probe: SourceProbeFn,
        loader: CredentialLoaderFn,
    ) !bool {
        const login_was_active = self.credentialSource() == .fx_login;
        if (login_was_active) {
            self.dropSelectedCredentialWithEvent(alloc, .signed_out);
        } else {
            _ = self.invalidateVault(.fx_login, .signed_out);
        }

        try self.refreshSourceInventoryWithProbe(alloc, ctx, probe);
        _ = loader;
        if (!login_was_active) return false;

        // PCQ-6: stay signed out after `/logout`; do not auto-activate a
        // fallback Gateway credential such as `stored_key`.
        self.gateway_signed_out = true;
        self.onboarding_skipped = false;
        return true;
    }

    fn currentTeamChoice(self: *const Self) ?Choice {
        const picker = self.pickerView();
        for (picker.teams, 0..) |_, index| {
            if (picker.teamIsCurrent(index)) return .{ .team = index };
        }
        return null;
    }

    /// The row the team list offers first: the saved team when fx can use
    /// it, else the first team it can use (`team_readiness.defaultIndex`).
    fn defaultTeamChoice(self: *const Self) ?Choice {
        const teams = self.pickerView().teams;
        if (teams.len == 0) return null;
        const saved: ?usize = if (self.currentTeamChoice()) |choice| choice.team else null;
        return .{ .team = team_readiness.defaultIndex(teams, saved) };
    }

    fn clearTeamSelection(self: *Self, alloc: Allocator) void {
        if (self.provider_preparation) |task| {
            if (task.input.intent == .team) task.requestCancel();
        }
        if (self.team_selection) |*selection| selection.deinit(alloc);
        self.team_selection = null;
        self.team_query.clearRetainingCapacity();
    }

    fn resetTeamPickerSelection(self: *Self) void {
        self.picker_selection = if (self.team_query.items.len == 0)
            self.defaultTeamChoice() orelse self.pickerView().choiceAt(0)
        else
            self.pickerView().choiceAt(0);
    }

    fn exitApiKeyStage(self: *Self, alloc: Allocator, reason: ApiKeyExitReason) void {
        self.api_key_inline = false;
        const byte_count = self.api_key_input.items.len;
        if (self.api_key_input.capacity > 0) {
            const allocated = self.api_key_input.allocatedSlice();
            secret.zeroAndFree(alloc, allocated);
            self.api_key_input = .empty;
        }
        self.api_key_returns_to_root = false;
        self.api_key_target = .gateway;
        if (byte_count > 0) {
            debug_trace.logf(
                "auth",
                "api key entry cleared reason={s} bytes={d}",
                .{ @tagName(reason), byte_count },
            );
        }
    }
};

test "auth in-place initialization preserves empty runtime state" {
    var runtime: Runtime = undefined;
    Runtime.initInto(
        &runtime,
        api_key_validator.unavailable_provider,
        oauth_transport.unavailable_provider,
        host.unavailable_secret_store,
    );
    defer runtime.deinit(std.testing.allocator);

    try std.testing.expect(runtime.selected_credential == null);
    try std.testing.expect(runtime.credential_failure == null);
    try std.testing.expect(runtime.source_inventory.count() == 0);
    try std.testing.expect(runtime.stored_key_status == .not_attempted);
    try std.testing.expect(!runtime.picker_active);
    try std.testing.expect(runtime.picker_selection == null);
    try std.testing.expect(runtime.picker_stage == .root);
    try std.testing.expect(runtime.provider_picker_active == .gateway);
    try std.testing.expect(runtime.team_selection == null);
    try std.testing.expect(runtime.team_query.items.len == 0);
    try std.testing.expect(runtime.sign_in_code_input.items.len == 0);
    try std.testing.expect(runtime.api_key_input.items.len == 0);
    try std.testing.expect(runtime.prompt_refresh_wake == null);
}

test "host-managed runtime exposes authority without local credential state" {
    var runtime = Runtime.initWithMode(
        api_key_validator.unavailable_provider,
        oauth_transport.unavailable_provider,
        host.unavailable_secret_store,
        .host_managed,
    );
    defer runtime.deinit(std.testing.allocator);

    try std.testing.expect(runtime.isHostManaged());
    try std.testing.expect(runtime.apiKey() == null);
    try std.testing.expect(runtime.accountId() == null);
    try std.testing.expect(runtime.gatewayTeam() == null);
    try std.testing.expectEqual(credentials.Source.host_managed, runtime.credentialSource().?);
    try std.testing.expectEqual(credentials.Source.host_managed, runtime.gatewayCredential().?.source);
    try std.testing.expect(runtime.gatewayCredential().?.api_key == null);
    try std.testing.expectEqual(credentials.CatalogAccess.host_managed, runtime.modelCatalogAccess());
    const status = runtime.statusSnapshot(.gateway, null);
    try std.testing.expectEqual(credentials.Source.host_managed, status.active_source.?);
    try std.testing.expect(status.gateway_connected);
    try std.testing.expect(status.chatgpt_connected);
    try std.testing.expect(status.grok_connected);
    try std.testing.expect(!status.refreshable());
    try runtime.refreshSourceInventory(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), runtime.source_inventory.count());
}

fn probeCredentialSource(raw_context: ?*anyopaque, alloc: Allocator, source: credentials.Source) !bool {
    const self: *Runtime = @ptrCast(@alignCast(raw_context.?));
    if (self.auth_mode == .host_managed) return false;
    return switch (credentials.credentialPresenceWith(alloc, self.secret_store, source, self.routeBinding())) {
        .present => true,
        .missing => false,
        .unavailable => error.CredentialStorageUnavailable,
    };
}

fn loadCredentialSource(_: ?*anyopaque, alloc: Allocator, source: credentials.Source) !?credentials.Credential {
    return credentials.loadSource(
        alloc,
        oauth_transport.unavailable_provider,
        host.unavailable_secret_store,
        source,
    );
}

fn loadRuntimeCredentialSource(raw: ?*anyopaque, alloc: Allocator, source: credentials.Source) !?credentials.Credential {
    const self: *Runtime = @ptrCast(@alignCast(raw.?));
    // Interactive selection paths run on keypresses; a source whose refresh
    // the issuer rejects must read as "unavailable" (the callers all explain
    // that), not ride a `try` chain out of the event loop. `resolve()` keeps
    // its own error handling for startup status reporting.
    return credentials.loadSourceWith(alloc, self.oauth_transport, self.secret_store, source, self.routeBinding()) catch |err| switch (err) {
        error.OutOfMemory => err,
        else => {
            debug_trace.logf("auth", "credential load failed source={t} err={s}", .{ source, @errorName(err) });
            return null;
        },
    };
}

fn storeRuntimeSecret(raw: ?*anyopaque, alloc: Allocator, value: []const u8) !void {
    const self: *Runtime = @ptrCast(@alignCast(raw.?));
    return self.secret_store.store(alloc, value);
}

fn storeGeminiSecret(_: ?*anyopaque, alloc: Allocator, value: []const u8) !void {
    return gemini_api_key.save(alloc, value);
}

fn storeUnavailableSecret(_: ?*anyopaque, _: Allocator, _: []const u8) !void {
    return error.StoredKeyWriteFailed;
}

fn displayTeam(credential: credentials.Credential) ?[]const u8 {
    return types.displayGatewayTeam(credential.team_slug, credential.team_id);
}

/// Takes the field `displayTeam` names out of `credential`, which keeps the
/// other for its own `deinit`. Null when neither is a valid team name.
fn takeDisplayTeam(alloc: Allocator, credential: *credentials.Credential) ?[]u8 {
    const shown = displayTeam(credential.*) orelse return null;
    if (credential.team_slug) |slug| if (slug.ptr == shown.ptr) {
        credential.team_slug = null;
        if (credential.team_id) |id| alloc.free(id);
        credential.team_id = null;
        return slug;
    };
    const id = credential.team_id.?;
    credential.team_id = null;
    return id;
}

test "the status view names a login's team only by a valid team name" {
    const alloc = std.testing.allocator;
    // A saved login's slug is not checked when it loads.
    var bad_slug = credentials.Credential{
        .token = try alloc.dupe(u8, "token"),
        .source = .fx_login,
        .team_id = try alloc.dupe(u8, "team_123"),
        .team_slug = try alloc.dupe(u8, "\x1b]2;title\x07"),
    };
    defer bad_slug.deinit(alloc);
    try std.testing.expectEqualStrings("team_123", displayTeam(bad_slug).?);
    const taken_id = takeDisplayTeam(alloc, &bad_slug).?;
    defer alloc.free(taken_id);
    try std.testing.expectEqualStrings("team_123", taken_id);
    try std.testing.expect(bad_slug.team_id == null);

    var good_slug = credentials.Credential{
        .token = try alloc.dupe(u8, "token"),
        .source = .fx_login,
        .team_id = try alloc.dupe(u8, "team_123"),
        .team_slug = try alloc.dupe(u8, "vercel-labs"),
    };
    defer good_slug.deinit(alloc);
    try std.testing.expectEqualStrings("vercel-labs", displayTeam(good_slug).?);
    const taken_slug = takeDisplayTeam(alloc, &good_slug).?;
    defer alloc.free(taken_slug);
    try std.testing.expectEqualStrings("vercel-labs", taken_slug);
    try std.testing.expect(good_slug.team_slug == null and good_slug.team_id == null);

    var neither = credentials.Credential{
        .token = try alloc.dupe(u8, "token"),
        .source = .fx_login,
        .team_id = try alloc.dupe(u8, "team 123"),
        .team_slug = try alloc.dupe(u8, "\xe2\x80\xaeslug"),
    };
    defer neither.deinit(alloc);
    try std.testing.expect(displayTeam(neither) == null);
    try std.testing.expect(takeDisplayTeam(alloc, &neither) == null);
    // Nothing was taken, so the credential still frees both.
    try std.testing.expect(neither.team_slug != null and neither.team_id != null);
}

fn gatewaySourceCount(sources: SourceSet) usize {
    var count: usize = 0;
    for (credential_source_order) |source| {
        if (!isGatewayCredentialSource(source) or !sources.contains(source)) continue;
        count += 1;
    }
    return count;
}

fn gatewaySourceAtIndex(sources: SourceSet, wanted_index: usize) ?credentials.Source {
    var index: usize = 0;
    for (credential_source_order) |source| {
        if (!isGatewayCredentialSource(source) or !sources.contains(source)) continue;
        if (index == wanted_index) return source;
        index += 1;
    }
    return null;
}

/// Whether `credential` is the fx login of login key `key`: the key its team
/// and account file it under, by its team's id or by the slug an old login
/// was saved under, with or without the account an old login lacks. A login
/// of any other key never serves it (`LoginPerTeam.tla` `NoSilentMove`).
pub fn credentialServesKey(credential: credentials.Credential, key: []const u8) bool {
    if (credential.source != .fx_login) return false;
    const account = credential.accountId();
    const accounts = [_]?[]const u8{ account, null };
    for (accounts, 0..) |owner, round| {
        if (round == 1 and (account == null or login_store.hasAccount(key))) break;
        var own: login_store.KeyBuffer = .{};
        if (login_store.keyFor(&own, owner, credential.team_id, credential.team_slug)) |_| {
            if (std.mem.eql(u8, own.slice(), key)) return true;
        } else |_| {}
        if (credential.team_slug) |slug| {
            if (login_store.keyFor(&own, owner, null, slug)) |_| {
                if (std.mem.eql(u8, own.slice(), key)) return true;
            } else |_| {}
        }
    }
    return false;
}

/// Whether two fx logins name one team: the same team id, or the same slug
/// when one of them names no id.
fn sameGatewayTeam(left: credentials.Credential, right: credentials.Credential) bool {
    if (left.team_id != null and right.team_id != null) return std.mem.eql(u8, left.team_id.?, right.team_id.?);
    const left_slug = left.team_slug orelse return false;
    const right_slug = right.team_slug orelse return false;
    return std.mem.eql(u8, left_slug, right_slug);
}

/// Marks an absent value apart from an empty one, and each value's end, so
/// two fields never read as one.
fn hashOptionalBytes(hasher: *std.hash.Wyhash, bytes: ?[]const u8) void {
    const value = bytes orelse return hasher.update(&.{0});
    hasher.update(&.{1});
    hasher.update(std.mem.asBytes(&value.len));
    hasher.update(value);
}

fn credentialAuthorityFacts(credential: credentials.Credential) auth_transition.CredentialAuthorityFacts {
    return .{
        .provider = switch (credential.source) {
            .chatgpt_subscription => .codex,
            .grok_subscription => .grok,
            .gemini_api_key, .google_subscription => .google,
            else => .gateway,
        },
        .source = credential.source,
        .account_id = credential.accountId(),
        .team = credential.gatewayTeam(),
    };
}

test "a hidden worker's own refreshed sign-in passes when a sign-out left no selection, and nothing is selected" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    // The fork on screen signed out of its fx login, which dropped the
    // selection, and the person then signed in to Codex.
    var codex = try makeTestCredential(alloc, "codex-new", .chatgpt_subscription, null, null);
    codex.account_id = try alloc.dupe(u8, "acct_1");
    defer codex.deinit(alloc);
    var other_account = try makeTestCredential(alloc, "codex-other", .chatgpt_subscription, null, null);
    other_account.account_id = try alloc.dupe(u8, "acct_2");
    defer other_account.deinit(alloc);
    var fx_login = try makeTestCredential(alloc, "fx-new", .fx_login, "team_1", "team-one");
    defer fx_login.deinit(alloc);

    const codex_job: auth_transition.WorkerSignIn = .{ .source = .chatgpt_subscription, .account_id = "acct_1" };
    try std.testing.expectEqual(auth_transition.WorkerRefresh.worker_only, runtime.workerRefreshDecision(codex_job, codex));
    try std.testing.expectEqual(auth_transition.WorkerRefresh.refuse, runtime.workerRefreshDecision(codex_job, other_account));
    try std.testing.expectEqual(auth_transition.WorkerRefresh.refuse, runtime.workerRefreshDecision(.{ .source = .fx_login, .account_id = null }, fx_login));
    // A refreshed credential the main thread receives selects nothing.
    var copy = try codex.clone(alloc);
    defer copy.deinit(alloc);
    try std.testing.expectEqual(Runtime.WorkerAdoption.authority_changed, runtime.adoptWorkerRefresh(alloc, &copy));
    try std.testing.expect(runtime.selected_credential == null);
}

test "a hidden worker's own refreshed sign-in passes another provider's selection, and the selection stays" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    // The fork on screen sent a Gateway turn, so the selection is its key.
    var gateway_key = try makeTestCredential(alloc, "gateway-key", .ai_gateway_api_key, null, null);
    _ = runtime.adoptCredential(alloc, &gateway_key);

    var codex = try makeTestCredential(alloc, "codex-new", .chatgpt_subscription, null, null);
    codex.account_id = try alloc.dupe(u8, "acct_1");
    defer codex.deinit(alloc);
    var google = try makeTestCredential(alloc, "google-new", .google_subscription, null, null);
    google.account_id = try alloc.dupe(u8, "sub-1");
    defer google.deinit(alloc);

    const codex_job: auth_transition.WorkerSignIn = .{ .source = .chatgpt_subscription, .account_id = "acct_1" };
    const google_job: auth_transition.WorkerSignIn = .{ .source = .google_subscription, .account_id = "sub-1" };
    try std.testing.expectEqual(auth_transition.WorkerRefresh.worker_only, runtime.workerRefreshDecision(codex_job, codex));
    try std.testing.expectEqual(auth_transition.WorkerRefresh.worker_only, runtime.workerRefreshDecision(google_job, google));
    // Another provider's or another account's login is never the worker's.
    try std.testing.expectEqual(auth_transition.WorkerRefresh.refuse, runtime.workerRefreshDecision(codex_job, google));
    try std.testing.expectEqual(auth_transition.WorkerRefresh.refuse, runtime.workerRefreshDecision(.{ .source = .chatgpt_subscription, .account_id = "acct_2" }, codex));

    // The selection, on another provider, takes none of it.
    var copy = try codex.clone(alloc);
    defer copy.deinit(alloc);
    try std.testing.expectEqual(Runtime.WorkerAdoption.other_provider, runtime.adoptWorkerRefresh(alloc, &copy));
    try std.testing.expectEqual(credentials.Source.ai_gateway_api_key, runtime.selected_credential.?.source);
    try std.testing.expectEqualStrings("gateway-key", runtime.selected_credential.?.token);

    // Once the selection is that provider's, it takes the renewed token.
    var codex_old = try makeTestCredential(alloc, "codex-old", .chatgpt_subscription, null, null);
    codex_old.account_id = try alloc.dupe(u8, "acct_1");
    _ = runtime.adoptCredential(alloc, &codex_old);
    try std.testing.expectEqual(auth_transition.WorkerRefresh.share, runtime.workerRefreshDecision(codex_job, codex));
    var renewed = try codex.clone(alloc);
    defer renewed.deinit(alloc);
    try std.testing.expectEqual(Runtime.WorkerAdoption.adopted, runtime.adoptWorkerRefresh(alloc, &renewed));
    try std.testing.expectEqualStrings("codex-new", runtime.selected_credential.?.token);
    // Another account's login does not replace that selection.
    var other_account = try makeTestCredential(alloc, "codex-other", .chatgpt_subscription, null, null);
    other_account.account_id = try alloc.dupe(u8, "acct_2");
    defer other_account.deinit(alloc);
    try std.testing.expectEqual(Runtime.WorkerAdoption.authority_changed, runtime.adoptWorkerRefresh(alloc, &other_account));
    try std.testing.expectEqualStrings("codex-new", runtime.selected_credential.?.token);
}

test "a hidden worker refuses a teamless fx login or a refresh for a request that named no account, with or without a selection" {
    // Another Vercel account's fx login, saved before its team was chosen,
    // never goes out on a hidden fx login request with that request's old team.
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    var teamless_fx_login = try makeTestCredential(alloc, "other-account-fx", .fx_login, null, null);
    defer teamless_fx_login.deinit(alloc);
    var codex_without_account = try makeTestCredential(alloc, "codex-no-account", .chatgpt_subscription, null, null);
    defer codex_without_account.deinit(alloc);
    var codex = try makeTestCredential(alloc, "codex-new", .chatgpt_subscription, null, null);
    codex.account_id = try alloc.dupe(u8, "acct_1");
    defer codex.deinit(alloc);
    const fx_job: auth_transition.WorkerSignIn = .{ .source = .fx_login, .account_id = null };
    const codex_job_without_account: auth_transition.WorkerSignIn = .{ .source = .chatgpt_subscription, .account_id = null };

    // No selection, such as after `/logout vercel` on the fork on screen.
    try std.testing.expect(runtime.selected_credential == null);
    try std.testing.expectEqual(auth_transition.WorkerRefresh.refuse, runtime.workerRefreshDecision(fx_job, teamless_fx_login));
    try std.testing.expectEqual(auth_transition.WorkerRefresh.refuse, runtime.workerRefreshDecision(codex_job_without_account, codex_without_account));
    try std.testing.expectEqual(auth_transition.WorkerRefresh.refuse, runtime.workerRefreshDecision(codex_job_without_account, codex));

    // Another provider's selection: the fork on screen runs Google.
    var google = try makeTestCredential(alloc, "google-selected", .google_subscription, null, null);
    google.account_id = try alloc.dupe(u8, "sub-1");
    _ = runtime.adoptCredential(alloc, &google);
    try std.testing.expectEqual(auth_transition.WorkerRefresh.refuse, runtime.workerRefreshDecision(fx_job, teamless_fx_login));
    try std.testing.expectEqual(auth_transition.WorkerRefresh.refuse, runtime.workerRefreshDecision(codex_job_without_account, codex_without_account));
    // The request's own account still passes.
    try std.testing.expectEqual(auth_transition.WorkerRefresh.worker_only, runtime.workerRefreshDecision(.{ .source = .chatgpt_subscription, .account_id = "acct_1" }, codex));

    // A teamless fx login selected on the same provider does not let a
    // teamless refresh through either.
    var selected_teamless = try teamless_fx_login.clone(alloc);
    _ = runtime.adoptCredential(alloc, &selected_teamless);
    try std.testing.expectEqual(auth_transition.WorkerRefresh.refuse, runtime.workerRefreshDecision(fx_job, teamless_fx_login));
    // The selection's own team does.
    var team_login = try makeTestCredential(alloc, "fx-team", .fx_login, "team_1", "team-one");
    defer team_login.deinit(alloc);
    var selected_team = try team_login.clone(alloc);
    _ = runtime.adoptCredential(alloc, &selected_team);
    try std.testing.expectEqual(auth_transition.WorkerRefresh.share, runtime.workerRefreshDecision(fx_job, team_login));
}

fn makeTestCredential(
    alloc: Allocator,
    token: []const u8,
    source: credentials.Source,
    team_id: ?[]const u8,
    team_slug: ?[]const u8,
) !credentials.Credential {
    const owned_token = try alloc.dupe(u8, token);
    errdefer secret.zeroAndFree(alloc, owned_token);
    const owned_team_id = if (team_id) |team| try alloc.dupe(u8, team) else null;
    errdefer if (owned_team_id) |team| alloc.free(team);
    const owned_team_slug = if (team_slug) |team| try alloc.dupe(u8, team) else null;
    errdefer if (owned_team_slug) |team| alloc.free(team);
    return .{
        .token = owned_token,
        .source = source,
        .team_id = owned_team_id,
        .team_slug = owned_team_slug,
    };
}

const ApiKeySaveFixture = struct {
    validation: api_key_validator.Result = .accepted,
    fail_store: bool = false,
    unsupported_for_keychain: bool = false,
    fail_load: bool = false,
    /// Holds the worker inside `store` so a test can observe the in-flight
    /// window without racing it.
    gate: ?*std.atomic.Value(bool) = null,
    validate_calls: usize = 0,
    store_calls: usize = 0,
    load_calls: usize = 0,

    fn validate(raw_ctx: ?*anyopaque, _: Allocator, _: []const u8) api_key_validator.Result {
        const self: *@This() = @ptrCast(@alignCast(raw_ctx.?));
        self.validate_calls += 1;
        return self.validation;
    }

    fn validator(self: *@This()) api_key_validator.Provider {
        return .{
            .context = self,
            .validate_fn = validate,
        };
    }

    fn secretStore(self: *@This()) host.SecretStore {
        return .{
            .context = self,
            .backend_label = "test credential store",
            .load_fn = secretStoreLoad,
            .store_fn = secretStoreWrite,
            .store_interactive_fn = secretStoreInteractiveWrite,
        };
    }

    fn secretStoreLoad(
        raw_ctx: ?*anyopaque,
        alloc: Allocator,
    ) host.SecretStoreLoadError!?[]u8 {
        const self: *@This() = @ptrCast(@alignCast(raw_ctx.?));
        self.load_calls += 1;
        if (self.fail_load) return error.StoredKeyUnreadable;
        return try alloc.dupe(u8, "loaded-key");
    }

    fn secretStoreWrite(
        raw_ctx: ?*anyopaque,
        _: Allocator,
        _: []const u8,
    ) host.SecretStoreWriteError!void {
        const self: *@This() = @ptrCast(@alignCast(raw_ctx.?));
        if (self.gate) |gate| while (!gate.load(.seq_cst)) {};
        self.store_calls += 1;
        if (self.unsupported_for_keychain) return error.StoredKeyUnsupportedForKeychain;
        if (self.fail_store) return error.StoredKeyWriteFailed;
    }

    fn secretStoreInteractiveWrite(
        _: ?*anyopaque,
    ) host.SecretStoreWriteError!bool {
        return false;
    }

    fn store(raw_ctx: ?*anyopaque, _: Allocator, _: []const u8) !void {
        const self: *@This() = @ptrCast(@alignCast(raw_ctx.?));
        if (self.gate) |gate| while (!gate.load(.seq_cst)) {};
        self.store_calls += 1;
        if (self.unsupported_for_keychain) return error.StoredKeyUnsupportedForKeychain;
        if (self.fail_store) return error.TestStoreFailed;
    }

    fn load(
        raw_ctx: ?*anyopaque,
        alloc: Allocator,
        source: credentials.Source,
    ) !?credentials.Credential {
        const self: *@This() = @ptrCast(@alignCast(raw_ctx.?));
        self.load_calls += 1;
        if (self.fail_load) return error.TestLoadFailed;
        return try makeTestCredential(alloc, "loaded-key", source, null, null);
    }
};

fn enterTestApiKey(runtime: *Runtime, alloc: Allocator, value: []const u8) !void {
    runtime.openApiKeyPicker(alloc);
    for (value) |byte| try std.testing.expect(try runtime.appendApiKeyByte(alloc, byte));
}

fn appendTestTeam(
    selection: *login_flow.TeamSelection,
    alloc: Allocator,
    id_value: []const u8,
    slug_value: []const u8,
    name_value: []const u8,
) !void {
    const id = try alloc.dupe(u8, id_value);
    errdefer alloc.free(id);
    const slug = try alloc.dupe(u8, slug_value);
    errdefer alloc.free(slug);
    const name = try alloc.dupe(u8, name_value);
    errdefer alloc.free(name);
    try selection.teams.append(alloc, .{ .id = id, .slug = slug, .name = name });
}

fn expectApiKeyAllocationCleared(
    runtime: *const Runtime,
    backing: []const u8,
    sentinel: []const u8,
) !void {
    try std.testing.expectEqual(@as(usize, 0), runtime.api_key_input.items.len);
    try std.testing.expectEqual(@as(usize, 0), runtime.api_key_input.capacity);
    try std.testing.expect(std.mem.find(u8, backing, sentinel) == null);
}

test "a shared sign-in accepts only a stored credential with its source, account, and team" {
    const sign_in = SharedSignIn.forSource(.fx_login, null, "team-a").?;
    const same: credentials.Credential = .{ .token = @constCast("t"), .source = .fx_login, .team_id = @constCast("team-a") };
    const other_team: credentials.Credential = .{ .token = @constCast("t"), .source = .fx_login, .team_id = @constCast("team-b") };
    const no_team: credentials.Credential = .{ .token = @constCast("t"), .source = .fx_login };
    const other_source: credentials.Credential = .{ .token = @constCast("t"), .source = .chatgpt_subscription, .team_id = @constCast("team-a") };
    try std.testing.expect(sign_in.accepts(same));
    try std.testing.expect(!sign_in.accepts(other_team));
    try std.testing.expect(!sign_in.accepts(no_team));
    try std.testing.expect(!sign_in.accepts(other_source));

    const codex = SharedSignIn.forSource(.chatgpt_subscription, "acct-a", null).?;
    try std.testing.expect(codex.accepts(.{ .token = @constCast("t"), .source = .chatgpt_subscription, .account_id = @constCast("acct-a") }));
    try std.testing.expect(!codex.accepts(.{ .token = @constCast("t"), .source = .chatgpt_subscription, .account_id = @constCast("acct-b") }));

    for ([_]credentials.Source{ .vercel_oidc_token, .ai_gateway_api_key, .stored_key, .host_managed }) |source| {
        try std.testing.expect(SharedSignIn.forSource(source, null, null) == null);
    }
    try std.testing.expect(SharedSignIn.forSource(null, null, null) == null);
}

test "a background request reads the stored sign-in without a refresh or a request-path proof" {
    const alloc = std.testing.allocator;
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    // Expired long ago, as a login no fx process has refreshed.
    try home.store("stored-token", "team-id", 1);
    resetRequestPathCredentialVerification();
    defer resetRequestPathCredentialVerification();

    const sign_in: SharedSignIn = .{ .source = .fx_login, .team = "team-id" };
    // Expired, and no transport exists here: the token comes back as saved.
    var stored = (try readStoredCredential(alloc, sign_in)).?;
    defer stored.deinit(alloc);
    try std.testing.expectEqualStrings("stored-token", stored.token);
    try std.testing.expect(!requestPathCredentialVerifiedRecently(.fx_login, null, "team-id", null));

    // Another team's sign-in is never used.
    try std.testing.expect((try readStoredCredential(alloc, .{ .source = .fx_login, .team = "team-other" })) == null);
    // Nothing stored for this source.
    try std.testing.expect((try readStoredCredential(alloc, .{ .source = .chatgpt_subscription })) == null);

    // After a 401: a replacement only when the store holds another token.
    try std.testing.expect((try storedReplacement(alloc, sign_in, "stored-token")) == null);
    var replacement = (try storedReplacement(alloc, sign_in, "launch-token")).?;
    defer replacement.deinit(alloc);
    try std.testing.expectEqualStrings("stored-token", replacement.token);
    try std.testing.expect(!requestPathCredentialVerifiedRecently(.fx_login, null, "team-id", null));
}

test "a stored read for a request waiting for a sign-in finds only a login other than the refused one" {
    const alloc = std.testing.allocator;
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    resetRequestPathCredentialVerification();
    defer resetRequestPathCredentialVerification();
    // No transport exists here, so a refresh would fail.
    const transport = oauth_transport.unavailable_provider;

    // Nothing stored, as after another fx process removed the login.
    try std.testing.expect((try refreshCredentialForAccount(transport, alloc, .fx_login, .stored, null, "refused-token")) == null);
    // The store still holds the refused token.
    try home.store("refused-token", "team-id", stored_login_testing.far_future_ms);
    try std.testing.expect((try refreshCredentialForAccount(transport, alloc, .fx_login, .stored, null, "refused-token")) == null);
    // Another fx process signed in, and its login is read as saved, even
    // expired, without a refresh or a request-path proof.
    try home.store("another-fx-token", "team-id", 1);
    var found = (try refreshCredentialForAccount(transport, alloc, .fx_login, .stored, null, "refused-token")).?;
    defer found.deinit(alloc);
    try std.testing.expectEqualStrings("another-fx-token", found.token);
    try std.testing.expect(!requestPathCredentialVerifiedRecently(.fx_login, null, "team-id", null));
}

test "auth runtime complete credential refresher ignores non-refreshable sources" {
    for ([_]credentials.Source{ .vercel_oidc_token, .ai_gateway_api_key, .stored_key }) |source| {
        try std.testing.expect((try refreshCredentialForAccount(
            oauth_transport.unavailable_provider,
            std.testing.allocator,
            source,
            .force,
            null,
            null,
        )) == null);
    }
}

test "auth runtime refuses google_subscription refresh when active Google account changed" {
    const alloc = std.testing.allocator;
    const dpop = @import("dpop.zig");
    const google_session = @import("google_session.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(home);

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("HOME", home);
    try env_map.put("FX_DISABLE_KEYCHAIN", "1");
    io_mod.setEnvironMap(&env_map);
    defer io_mod.resetEnvironForTest();

    const now_s = @divFloor(io_mod.milliTimestamp(), std.time.ms_per_s);
    const seed: [dpop.seed_bytes]u8 = @splat(0x51);
    const kp = try dpop.keyPairFromSeed(seed);
    const dpop_key = try dpop.encodeSecretKeyAlloc(alloc, kp);
    defer secret.zeroAndFree(alloc, dpop_key);

    {
        var mutation = try google_session.beginMutation(alloc);
        defer mutation.deinit(alloc);
        var record = google_session.Record{};
        defer record.deinit(alloc);
        try record.upsertAccount(alloc, .{
            .subject = "sub-other",
            .email = "other@example.com",
            .client_id = "test-client-id",
            .refresh_token = "1//refresh-other",
            .refresh_token_expires_at_s = now_s + 7 * std.time.s_per_day,
            .access_token = "ya29.other",
            .access_token_expires_at_s = now_s - 10,
            .dpop_private_key = dpop_key,
            .granted_scopes = &.{google_oauth.required_scope},
        }, true);
        try mutation.save(alloc, record);
    }

    const TrapTransport = struct {
        calls: usize = 0,
        fn execute(raw: ?*anyopaque, _: Allocator, _: oauth_transport.Request) !oauth_transport.Response {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            return error.TestUnexpectedSend;
        }
    };
    var trap = TrapTransport{};
    const transport: oauth_transport.Provider = .{ .context = &trap, .execute_fn = TrapTransport.execute };
    try std.testing.expectError(
        error.GoogleAccountChanged,
        refreshCredentialForAccount(transport, alloc, .google_subscription, .force, "sub-expected", "ya29.rejected"),
    );
    try std.testing.expectEqual(@as(usize, 0), trap.calls);
}

test "a Google refresh for one account never redeems another account another fx made active while the refresh waited for google-auth.lock" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const dpop = @import("dpop.zig");
    const google_session = @import("google_session.zig");
    const leased_lock = @import("../shared/leased_lock.zig");
    const testing_event = @import("../shared/testing_event.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(home);
    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("HOME", home);
    try env_map.put("FX_DISABLE_KEYCHAIN", "1");
    try env_map.put("FX_TEST_GOOGLE_TOKEN_URL", "http://127.0.0.1:1/token");
    try env_map.put("FX_TEST_GOOGLE_CLIENT_ID", "test-client-id");
    try env_map.put("FX_TEST_GOOGLE_CLIENT_SECRET", "test-client-secret");
    io_mod.setEnvironMap(&env_map);
    defer io_mod.resetEnvironForTest();

    const now_s = @divFloor(io_mod.milliTimestamp(), std.time.ms_per_s);
    const seed: [dpop.seed_bytes]u8 = @splat(0x52);
    const dpop_key = try dpop.encodeSecretKeyAlloc(alloc, try dpop.keyPairFromSeed(seed));
    defer secret.zeroAndFree(alloc, dpop_key);
    const Accounts = struct {
        fn input(sub: []const u8, refresh_token: []const u8, access_token: []const u8, access_expires_at_s: i64, key: []const u8, now: i64) google_session.AccountInput {
            return .{
                .subject = sub,
                .email = "person@example.com",
                .client_id = "test-client-id",
                .refresh_token = refresh_token,
                .refresh_token_expires_at_s = now + 7 * std.time.s_per_day,
                .access_token = access_token,
                .access_token_expires_at_s = access_expires_at_s,
                .dpop_private_key = key,
                .granted_scopes = &.{google_oauth.required_scope},
            };
        }
    };
    const Probe = struct {
        calls: std.atomic.Value(usize) = .init(0),
        sent_refresh_b: std.atomic.Value(bool) = .init(false),
        fn execute(raw: ?*anyopaque, _: Allocator, request: oauth_transport.Request) !oauth_transport.Response {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            _ = self.calls.fetchAdd(1, .seq_cst);
            if (std.mem.find(u8, request.payload orelse "", "fxsentinel-w1-refresh-B") != null) self.sent_refresh_b.store(true, .seq_cst);
            return error.TestUnexpectedSend;
        }
    };
    const Refresh = struct {
        transport: oauth_transport.Provider,
        mode: CredentialRefreshMode,
        err: ?anyerror = null,
        fn run(self: *@This()) void {
            var credential = (refreshCredentialForAccount(self.transport, std.testing.allocator, .google_subscription, self.mode, "sub-A", "fxsentinel-w1-access-A") catch |err| {
                self.err = err;
                return;
            }) orelse return;
            credential.deinit(std.testing.allocator);
        }
    };

    // Every mode a caller with an expected account refreshes in.
    for ([_]CredentialRefreshMode{ .force, .reload, .if_needed }) |mode| {
        {
            var mutation = try google_session.beginMutation(alloc);
            defer mutation.deinit(alloc);
            var record = google_session.Record{};
            defer record.deinit(alloc);
            try record.upsertAccount(alloc, Accounts.input("sub-A", "fxsentinel-w1-refresh-A", "fxsentinel-w1-access-A", now_s + 3600, dpop_key, now_s), true);
            try mutation.save(alloc, record);
        }
        var probe: Probe = .{};
        var refresh: Refresh = .{ .transport = .{ .context = &probe, .execute_fn = Probe.execute }, .mode = mode };

        // Another fx holds google-auth.lock while it makes sub-B, whose access
        // token is due, the active account.
        var other_fx = (try google_session.beginExistingMutation(alloc)).?;
        var other_fx_holds = true;
        defer if (other_fx_holds) other_fx.deinit(alloc);
        var refresh_waits: std.Io.Event = .unset;
        leased_lock.test_busy_event.store(&refresh_waits, .release);
        defer leased_lock.test_busy_event.store(null, .release);
        const thread = try std.Thread.spawn(.{}, Refresh.run, .{&refresh});
        {
            defer thread.join();
            // Lets the refresh go on every way out, before the join.
            defer if (other_fx_holds) {
                other_fx.deinit(alloc);
                other_fx_holds = false;
            };
            try std.testing.expect(testing_event.setInTime(&refresh_waits));
            const record = &(other_fx.record orelse return error.TestExpectedSavedRecord);
            try record.upsertAccount(alloc, Accounts.input("sub-B", "fxsentinel-w1-refresh-B", "fxsentinel-w1-access-B", now_s - 10, dpop_key, now_s), true);
            try other_fx.save(alloc, record.*);
        }

        try std.testing.expectEqual(false, probe.sent_refresh_b.load(.seq_cst));
        try std.testing.expectEqual(@as(usize, 0), probe.calls.load(.seq_cst));
        try std.testing.expectEqual(@as(?anyerror, error.GoogleAccountChanged), refresh.err);
        var saved = (try google_session.load(alloc)).?;
        defer saved.deinit(alloc);
        try std.testing.expectEqualStrings("sub-B", saved.active_account_sub.?);
        try std.testing.expectEqualStrings("fxsentinel-w1-refresh-A", saved.findAccount("sub-A").?.refresh_token);
        try std.testing.expectEqualStrings("fxsentinel-w1-refresh-B", saved.findAccount("sub-B").?.refresh_token);
    }
}

test "the Google plan row says no account is active and offers the sign-in while accounts are saved but none is active" {
    const none_active: PickerView = .{ .active = true, .available_sources = .empty, .selected_choice = null, .active_source = null, .include_skip = false, .google_saved_without_active = true };
    try std.testing.expectEqualStrings(google_plan_none_active_label, none_active.googlePlanLabel());
    try std.testing.expectEqualStrings(google_plan_none_active_label, none_active.googlePlanCurrentLabel());
    const none_saved: PickerView = .{ .active = true, .available_sources = .empty, .selected_choice = null, .active_source = null, .include_skip = false };
    try std.testing.expectEqualStrings("Sign in with Google (AI Ultra)", none_saved.googlePlanLabel());
    const signed_in: PickerView = .{ .active = true, .available_sources = SourceSet.initOne(.google_subscription), .selected_choice = null, .active_source = null, .include_skip = false, .google_plan_label = "Google AI Ultra plan · a@example.com" };
    try std.testing.expectEqualStrings("Google AI Ultra plan · a@example.com", signed_in.googlePlanLabel());
}

test "a Google request with accounts saved but none active says no Google account is active and how to choose one" {
    const saved_without_active: StatusSnapshot = .{ .required_source = .gemini_api_key, .google_saved_without_active = true };
    try std.testing.expectEqualStrings(credentials.no_active_google_account_message, saved_without_active.missingHelp(.cli).?);
    try std.testing.expectEqualStrings(credentials.no_active_google_account_interactive_message, saved_without_active.missingHelp(.interactive).?);
    const plan: StatusSnapshot = .{ .required_source = .google_subscription, .google_saved_without_active = true };
    try std.testing.expectEqualStrings(credentials.no_active_google_account_message, plan.missingHelp(.cli).?);
    // Another provider's help is unchanged.
    const gateway: StatusSnapshot = .{ .required_source = .fx_login, .google_saved_without_active = true };
    try std.testing.expect(std.mem.find(u8, gateway.missingHelp(.cli).?, "Google") == null);
    // No saved account: the help is as before.
    const none: StatusSnapshot = .{ .required_source = .gemini_api_key };
    try std.testing.expect(std.mem.find(u8, none.missingHelp(.cli).?, "No Google account is active") == null);

    // A held account's refresh that found no account active.
    const failure = classifyCredentialFailure(.google_subscription, error.GoogleNoActiveAccount);
    try std.testing.expect(failure.no_active_google_account);
    try std.testing.expectEqual(CredentialFailureReason.invalid_credential, failure.reason);
    const refused: StatusSnapshot = .{ .required_source = .google_subscription, .failure = failure };
    try std.testing.expectEqualStrings(credentials.no_active_google_account_message, refused.missingHelp(.cli).?);
    try std.testing.expectEqualStrings(credentials.no_active_google_account_message, preparationFailureNotice(error.GoogleNoActiveAccount).?);
    const text = try preparationFailureText(std.testing.allocator, .google, error.GoogleNoActiveAccount);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(credentials.no_active_google_account_message, text);
}

test "auth failure snapshot names every selected source without exposing styling" {
    const sources = [_]credentials.Source{
        .vercel_oidc_token,
        .ai_gateway_api_key,
        .fx_login,
        .stored_key,
    };
    for (sources) |source| {
        const snapshot = FailureSnapshot.fromHttp(.unauthorized, source).?;
        try std.testing.expectEqual(FailureReason.http_unauthorized, snapshot.reason);
        try std.testing.expectEqual(std.http.Status.unauthorized, snapshot.http_status.?);

        const message = try snapshot.renderText(std.testing.allocator);
        defer std.testing.allocator.free(message);
        try std.testing.expect(std.mem.find(u8, message, credentials.sourceLabel(source)) != null);
        try std.testing.expect(std.mem.find(u8, message, "HTTP 401") != null);
        try std.testing.expect(std.mem.find(u8, message, "\x1b") == null);

        const json = try snapshot.renderJson(std.testing.allocator);
        defer std.testing.allocator.free(json);
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(credentials.sourceLabel(source), parsed.value.object.get("source").?.string);
        try std.testing.expectEqualStrings("http_unauthorized", parsed.value.object.get("reason").?.string);
        try std.testing.expectEqual(@as(i64, 401), parsed.value.object.get("http_status").?.integer);
        try std.testing.expect(std.mem.find(u8, json, "\x1b") == null);
    }
}

test "auth failure snapshot keeps refresh failures distinct from HTTP rejection" {
    const snapshot = FailureSnapshot{
        .source = .fx_login,
        .reason = .credential_refresh_failed,
    };

    const message = try snapshot.renderText(std.testing.allocator);
    defer std.testing.allocator.free(message);
    try std.testing.expectEqualStrings("fx login credential refresh failed", message);

    const json = try snapshot.renderJson(std.testing.allocator);
    defer std.testing.allocator.free(json);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("fx login", parsed.value.object.get("source").?.string);
    try std.testing.expectEqualStrings("credential_refresh_failed", parsed.value.object.get("reason").?.string);
    try std.testing.expect(parsed.value.object.get("http_status") == null);

    try std.testing.expect(FailureSnapshot.fromHttp(.forbidden, .fx_login) == null);
    try std.testing.expect(FailureSnapshot.fromHttp(.unauthorized, null) == null);
}

test "credential refresh failures preserve repair and retry semantics" {
    const cases = [_]struct {
        err: anyerror,
        expected_reason: CredentialFailureReason,
        expected_retryable: bool,
    }{
        .{ .err = error.InvalidGrant, .expected_reason = .invalid_credential, .expected_retryable = false },
        .{ .err = error.NoRefreshToken, .expected_reason = .invalid_credential, .expected_retryable = false },
        .{ .err = error.CredentialRefreshRejected, .expected_reason = .invalid_credential, .expected_retryable = false },
        .{ .err = error.InvalidAuthSession, .expected_reason = .invalid_storage, .expected_retryable = false },
        .{ .err = error.OAuthSessionKeychainWriteMismatch, .expected_reason = .persistence_uncertain, .expected_retryable = false },
        .{ .err = error.CredentialRefreshPersistenceUncertain, .expected_reason = .persistence_uncertain, .expected_retryable = false },
        .{ .err = error.CredentialAuthorityChanged, .expected_reason = .authority_changed, .expected_retryable = false },
        .{ .err = error.ConnectionResetByPeer, .expected_reason = .temporary_unavailable, .expected_retryable = true },
    };

    for (cases) |case| {
        const failure = classifyCredentialFailure(.fx_login, case.err);
        try std.testing.expectEqual(credentials.Source.fx_login, failure.source);
        try std.testing.expectEqual(case.expected_reason, failure.reason);
        try std.testing.expectEqual(case.expected_retryable, failure.retryable());
    }
}

test "credential failure classification keeps storage failures out of sign-in recovery" {
    for ([_]credentials.Source{ .fx_login, .chatgpt_subscription, .grok_subscription }) |source| {
        for ([_]anyerror{
            error.CredentialStorageUnavailable,
            error.DurablePathUnsafe,
            error.InsecureAuthFile,
            error.StoredKeyUnreadable,
            error.InvalidChatGptAuthSession,
            error.InvalidGrokAuthSession,
        }) |err| {
            const failure = classifyCredentialFailure(source, err);
            try std.testing.expectEqual(CredentialFailureReason.invalid_storage, failure.reason);
        }
    }
}

test "catalog access records a refresh failure until another credential is adopted" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);

    var login = try makeTestCredential(alloc, "login-token", .fx_login, null, null);
    defer login.deinit(alloc);
    _ = runtime.adoptCredential(alloc, &login);
    _ = runtime.recordCredentialFailure(classifyCredentialFailure(
        .fx_login,
        error.OAuthRequestFailed,
    ), .{});

    const failed = runtime.modelCatalogAccess();
    try std.testing.expectEqual(credentials.CatalogPublicOnlyReason.credential_refresh_failed, failed.publicOnlyReason().?);

    var api_key = try makeTestCredential(alloc, "api-key", .ai_gateway_api_key, null, null);
    defer api_key.deinit(alloc);
    _ = runtime.adoptCredential(alloc, &api_key);

    const authenticated = runtime.modelCatalogAccess();
    try std.testing.expectEqualStrings("api-key", authenticated.authorizationCredential().?);
}

test "credential failure episodes deduplicate and clear on adoption" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);

    var login = try makeTestCredential(alloc, "login-token", .fx_login, null, null);
    _ = runtime.adoptCredential(alloc, &login);

    const failure = classifyCredentialFailure(.fx_login, error.InvalidGrant);
    try std.testing.expect(!runtime.recordCredentialFailure(failure, .{ .notify = false }));
    try std.testing.expectEqual(failure, runtime.credentialFailure().?);
    runtime.cancelPromptCredentialRefresh();
    try std.testing.expect(runtime.recordCredentialFailure(failure, .{}));
    try std.testing.expect(!runtime.recordCredentialFailure(failure, .{ .notify = false }));
    try std.testing.expect(!runtime.recordCredentialFailure(failure, .{}));
    try std.testing.expectEqual(failure, runtime.credentialFailure().?);
    try std.testing.expectEqual(
        credentials.CatalogPublicOnlyReason.credential_refresh_failed,
        runtime.modelCatalogAccess().publicOnlyReason().?,
    );

    const temporary = classifyCredentialFailure(.fx_login, error.OAuthRequestFailed);
    try std.testing.expect(!runtime.recordCredentialFailure(temporary, .{ .notify = false }));
    try std.testing.expectEqual(temporary, runtime.credentialFailure().?);
    try std.testing.expect(runtime.recordCredentialFailure(temporary, .{}));
    try std.testing.expect(!runtime.recordCredentialFailure(temporary, .{}));

    var refreshed = try makeTestCredential(alloc, "fresh-login-token", .fx_login, null, null);
    _ = runtime.adoptCredential(alloc, &refreshed);
    try std.testing.expect(runtime.credentialFailure() == null);
    try std.testing.expect(runtime.recordCredentialFailure(temporary, .{}));
    try std.testing.expect(!runtime.recordCredentialFailure(temporary, .{}));
}

test "a credential failure claims one notice on each screen that hears of it" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    var login = try makeTestCredential(alloc, "login-token", .fx_login, null, null);
    _ = runtime.adoptCredential(alloc, &login);
    const temporary = classifyCredentialFailure(.fx_login, error.OAuthRequestFailed);
    const subagent_screen: NoticeScreen = 7;

    // Main's screen hears of it once; a subagent's screen still has to.
    try std.testing.expect(runtime.recordCredentialFailure(temporary, .{}));
    try std.testing.expect(!runtime.recordCredentialFailure(temporary, .{}));
    try std.testing.expect(runtime.recordCredentialFailure(temporary, .{ .screen = subagent_screen }));
    try std.testing.expect(!runtime.recordCredentialFailure(temporary, .{ .screen = subagent_screen }));
    try std.testing.expect(!runtime.recordCredentialFailure(temporary, .{ .notify = false, .screen = main_notice_screen }));
    try std.testing.expectEqual(temporary, runtime.credentialFailure().?);
    // Back on main after the subagent's screen: main already heard of it.
    try std.testing.expect(!runtime.recordCredentialFailure(temporary, .{}));
    try std.testing.expect(!runtime.recordCredentialFailure(temporary, .{ .screen = subagent_screen }));

    // A new failure is news to every screen again.
    const expired = classifyCredentialFailure(.fx_login, error.InvalidGrant);
    try std.testing.expect(runtime.recordCredentialFailure(expired, .{ .screen = subagent_screen }));
    try std.testing.expect(runtime.recordCredentialFailure(expired, .{}));
    try std.testing.expect(!runtime.recordCredentialFailure(expired, .{}));
}

test "a credential failure seen on more screens than it notes repeats its notice, never drops it" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    var login = try makeTestCredential(alloc, "login-token", .fx_login, null, null);
    _ = runtime.adoptCredential(alloc, &login);
    const temporary = classifyCredentialFailure(.fx_login, error.OAuthRequestFailed);

    for (0..NoticeScreens.capacity) |screen| {
        try std.testing.expect(runtime.recordCredentialFailure(temporary, .{ .screen = screen }));
    }
    for (0..NoticeScreens.capacity) |screen| {
        try std.testing.expect(!runtime.recordCredentialFailure(temporary, .{ .screen = screen }));
    }
    const past_the_list: NoticeScreen = NoticeScreens.capacity;
    try std.testing.expect(runtime.recordCredentialFailure(temporary, .{ .screen = past_the_list }));
    try std.testing.expect(runtime.recordCredentialFailure(temporary, .{ .screen = past_the_list }));
}

test "auth runtime adopts credential ownership and prefers team id" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);

    var credential = try makeTestCredential(alloc, "token-a", .stored_key, "team_123", "vercel-labs");
    defer credential.deinit(alloc);

    try std.testing.expect(runtime.adoptCredential(alloc, &credential));
    try std.testing.expectEqualStrings("token-a", runtime.apiKey().?);
    try std.testing.expectEqual(credentials.Source.stored_key, runtime.credentialSource().?);
    try std.testing.expectEqualStrings("team_123", runtime.gatewayTeam().?);
    try std.testing.expectEqual(@as(usize, 0), credential.token.len);
    try std.testing.expect(credential.team_id == null);
    try std.testing.expect(credential.team_slug == null);

    var different_source = try makeTestCredential(alloc, "token-a", .fx_login, null, "team_123");
    defer different_source.deinit(alloc);

    try std.testing.expect(runtime.adoptCredential(alloc, &different_source));
    try std.testing.expectEqual(credentials.Source.fx_login, runtime.credentialSource().?);

    var unchanged = try makeTestCredential(alloc, "token-a", .fx_login, null, "team_123");
    defer unchanged.deinit(alloc);
    try std.testing.expect(!runtime.adoptCredential(alloc, &unchanged));
}

test "auth runtime adoption distinguishes secret rotation from authority change" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);

    var initial = try makeTestCredential(alloc, "token-a", .fx_login, "team_123", "vercel-labs");
    defer initial.deinit(alloc);
    try std.testing.expectEqual(
        auth_transition.CredentialChange.authority,
        runtime.adoptPreparedCredential(alloc, &initial),
    );

    var refreshed = try makeTestCredential(alloc, "token-b", .fx_login, "team_123", "vercel-labs");
    defer refreshed.deinit(alloc);
    try std.testing.expectEqual(
        auth_transition.CredentialChange.secret_only,
        runtime.adoptPreparedCredential(alloc, &refreshed),
    );

    var moved_team = try makeTestCredential(alloc, "token-c", .fx_login, "team_456", "other-team");
    defer moved_team.deinit(alloc);
    try std.testing.expectEqual(
        auth_transition.CredentialChange.authority,
        runtime.adoptPreparedCredential(alloc, &moved_team),
    );
}

test "a login read again from the store keeps its key when only how its team reads changed, and nothing else" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    // An old login saved with only the team slug.
    var old = try makeTestCredential(alloc, "token-a", .fx_login, null, "example-team");
    defer old.deinit(alloc);
    _ = runtime.adoptCredential(alloc, &old);

    // The same key read again after a sign-in saved the team id too.
    var same_key = try makeTestCredential(alloc, "token-b", .fx_login, "team_123", "example-team");
    defer same_key.deinit(alloc);
    try std.testing.expectEqual(auth_transition.CredentialChange.authority, runtime.preparedCredentialChange(same_key));
    try std.testing.expectEqual(auth_transition.CredentialChange.secret_only, runtime.storedCredentialChange(same_key));

    // Another source is still a change of authority.
    var key = try makeTestCredential(alloc, "token-c", .stored_key, null, null);
    defer key.deinit(alloc);
    try std.testing.expectEqual(auth_transition.CredentialChange.authority, runtime.storedCredentialChange(key));
}

test "a login read again from the store of another team or another account is a change of authority" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    var selected = try makeTestCredential(alloc, "token-a", .fx_login, "team_a", "a-slug");
    defer selected.deinit(alloc);
    selected.account_id = try alloc.dupe(u8, "user_x");
    _ = runtime.adoptCredential(alloc, &selected);

    // Team B's login of the same account: never sent for team A's chats.
    var team_b = try makeTestCredential(alloc, "token-b", .fx_login, "team_b", "b-slug");
    defer team_b.deinit(alloc);
    team_b.account_id = try alloc.dupe(u8, "user_x");
    try std.testing.expectEqual(auth_transition.CredentialChange.authority, runtime.storedCredentialChange(team_b));

    // Team A's login of another account.
    var other_account = try makeTestCredential(alloc, "token-y", .fx_login, "team_a", "a-slug");
    defer other_account.deinit(alloc);
    other_account.account_id = try alloc.dupe(u8, "user_y");
    try std.testing.expectEqual(auth_transition.CredentialChange.authority, runtime.storedCredentialChange(other_account));

    // Team A's login that names no account, such as an old record.
    var no_account = try makeTestCredential(alloc, "token-old", .fx_login, "team_a", "a-slug");
    defer no_account.deinit(alloc);
    try std.testing.expectEqual(auth_transition.CredentialChange.authority, runtime.storedCredentialChange(no_account));

    // Team A's renewed login of the same account.
    var renewed = try makeTestCredential(alloc, "token-a2", .fx_login, "team_a", "a-slug");
    defer renewed.deinit(alloc);
    renewed.account_id = try alloc.dupe(u8, "user_x");
    try std.testing.expectEqual(auth_transition.CredentialChange.secret_only, runtime.storedCredentialChange(renewed));
}

test "an fx login serves only its own login key" {
    const alloc = std.testing.allocator;
    var credential = try makeTestCredential(alloc, "token-a", .fx_login, "team_a", "a-slug");
    defer credential.deinit(alloc);
    credential.account_id = try alloc.dupe(u8, "user_x");
    try std.testing.expect(credentialServesKey(credential, "user_x.team_a"));
    try std.testing.expect(credentialServesKey(credential, "user_x.a-slug"));
    // A key saved before accounts names none.
    try std.testing.expect(credentialServesKey(credential, "team_a"));
    try std.testing.expect(!credentialServesKey(credential, "user_x.team_b"));
    try std.testing.expect(!credentialServesKey(credential, "user_y.team_a"));
    var key = try makeTestCredential(alloc, "key", .stored_key, null, null);
    defer key.deinit(alloc);
    try std.testing.expect(!credentialServesKey(key, "team_a"));
}

test "auth runtime exposes one current Gateway credential for prompt admission" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);

    try std.testing.expect(runtime.gatewayCredential() == null);

    var credential = try makeTestCredential(alloc, "token-a", .fx_login, "team_123", "vercel-labs");
    defer credential.deinit(alloc);
    _ = runtime.adoptCredential(alloc, &credential);

    const gateway_credential = runtime.gatewayCredential().?;
    try std.testing.expectEqualStrings("token-a", gateway_credential.api_key.?);
    try std.testing.expectEqualStrings("team_123", gateway_credential.gateway_team.?);
    try std.testing.expectEqual(credentials.Source.fx_login, gateway_credential.source);
}

test "auth runtime never admits a teamless fx login credential" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    var credential = try makeTestCredential(alloc, "token-a", .fx_login, null, null);
    defer credential.deinit(alloc);
    _ = runtime.adoptCredential(alloc, &credential);

    try std.testing.expect(runtime.gatewayCredential() == null);
}

test "auth runtime withholds an fx credential across its expiry boundary" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);

    var credential = try makeTestCredential(alloc, "stale-token", .fx_login, "team_123", "vercel-labs");
    defer credential.deinit(alloc);
    credential.refresh_after_ms = 40_000;
    _ = runtime.adoptCredential(alloc, &credential);

    try std.testing.expect(!runtime.credentialNeedsRefreshAt(39_999));
    try std.testing.expect(runtime.gatewayCredentialAt(39_999, .current) != null);
    try std.testing.expect(runtime.credentialNeedsRefreshAt(40_000));
    try std.testing.expect(runtime.gatewayCredentialAt(40_000, .current) == null);
    try std.testing.expectEqual(credentials.Source.fx_login, runtime.credentialSource().?);
    try std.testing.expectEqualStrings("team_123", runtime.view().selected_team.?);
    try std.testing.expectEqual(credentials.Source.fx_login, runtime.statusSnapshotAt(40_000, .gateway, null).active_source.?);

    // The source is still reported; only its freshness changes across the boundary.
    try std.testing.expect(!runtime.statusSnapshotAt(39_999, .gateway, null).expired);
    try std.testing.expect(runtime.statusSnapshotAt(40_000, .gateway, null).expired);
    try std.testing.expect(runtime.statusSnapshotAt(40_000, .gateway, null).refreshable());

    var refreshed = try makeTestCredential(alloc, "stale-token", .fx_login, "team_123", "vercel-labs");
    defer refreshed.deinit(alloc);
    refreshed.refresh_after_ms = 140_000;
    try std.testing.expect(runtime.adoptCredential(alloc, &refreshed));
    try std.testing.expect(!runtime.credentialNeedsRefreshAt(40_000));
    try std.testing.expectEqualStrings("stale-token", runtime.gatewayCredentialAt(40_000, .current).?.api_key.?);
}

test "auth runtime lets a queued prompt carry a refreshable credential past its deadline" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);

    var credential = try makeTestCredential(alloc, "due-token", .fx_login, "team_123", "vercel-labs");
    defer credential.deinit(alloc);
    credential.refresh_after_ms = 40_000;
    _ = runtime.adoptCredential(alloc, &credential);

    try std.testing.expect(runtime.gatewayCredentialAt(40_000, .current) == null);
    const queued = runtime.gatewayCredentialAt(40_000, .worker_refreshes).?;
    try std.testing.expectEqualStrings("due-token", queued.api_key.?);
    try std.testing.expectEqualStrings("team_123", queued.gateway_team.?);
    try std.testing.expectEqual(credentials.Source.fx_login, queued.source);
}

test "auth runtime withholds a due credential the worker cannot refresh from queued prompts" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);

    var credential = try makeTestCredential(alloc, "oidc-token", .vercel_oidc_token, null, null);
    defer credential.deinit(alloc);
    credential.refresh_after_ms = 40_000;
    _ = runtime.adoptCredential(alloc, &credential);

    try std.testing.expect(runtime.gatewayCredentialAt(39_999, .worker_refreshes) != null);
    try std.testing.expect(runtime.gatewayCredentialAt(40_000, .worker_refreshes) == null);
}

test "auth runtime view preserves missing and loaded states" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);

    runtime.recordStartupStatus(.unavailable, .unavailable, null, true);
    const missing = runtime.view();
    try std.testing.expect(missing.active_source == null);
    try std.testing.expect(missing.selected_team == null);
    try std.testing.expect(!missing.refreshable);
    try std.testing.expectEqual(credentials.StoredKeyReadStatus.unavailable, missing.stored_key_status);
    try std.testing.expectEqual(credentials.FxLoginReadStatus.unavailable, missing.fx_login_status);
    try std.testing.expect(missing.onboarding_skipped);
    try std.testing.expectEqual(GatewayTeamStatus.unknown, missing.gatewayTeamStatus());
    try std.testing.expectEqual(@as(usize, 0), missing.available_inactive_sources.count());

    runtime.source_inventory.insert(.fx_login);
    var credential = try makeTestCredential(alloc, "token", .fx_login, "team_123", null);
    defer credential.deinit(alloc);
    _ = runtime.adoptCredential(alloc, &credential);
    const loaded = runtime.view();
    try std.testing.expectEqual(credentials.Source.fx_login, loaded.active_source.?);
    try std.testing.expectEqualStrings("team_123", loaded.selected_team.?);
    try std.testing.expect(loaded.refreshable);
    try std.testing.expectEqual(GatewayTeamStatus.set, loaded.gatewayTeamStatus());
    try std.testing.expect(!loaded.available_inactive_sources.contains(.fx_login));
}

test "provider status snapshot retains required sources without selecting a credential" {
    var runtime: Runtime = .{};
    defer runtime.deinit(std.testing.allocator);
    runtime.provider_picker_active = .grok;
    runtime.source_inventory.insert(.grok_subscription);
    const cases = [_]struct {
        provider: model_provider.ProviderId,
        preferred: ?credentials.Source = null,
        required: ?credentials.Source,
    }{
        .{ .provider = .codex, .required = .chatgpt_subscription },
        .{ .provider = .grok, .required = .grok_subscription },
        .{ .provider = .gateway, .required = null },
        .{ .provider = .gateway, .preferred = .fx_login, .required = .fx_login },
        .{ .provider = .gateway, .preferred = .ai_gateway_api_key, .required = .ai_gateway_api_key },
        .{ .provider = .gateway, .preferred = .vercel_oidc_token, .required = .vercel_oidc_token },
        .{ .provider = .gateway, .preferred = .stored_key, .required = .stored_key },
        .{ .provider = .gateway, .preferred = .chatgpt_subscription, .required = null },
        .{ .provider = .gateway, .preferred = .grok_subscription, .required = null },
        .{ .provider = .codex, .preferred = .fx_login, .required = .chatgpt_subscription },
        .{ .provider = .grok, .preferred = .fx_login, .required = .grok_subscription },
    };
    for (cases) |case| {
        const snapshot = runtime.statusSnapshotAt(100, case.provider, case.preferred);
        try std.testing.expectEqual(case.required, snapshot.required_source);
        try std.testing.expect(snapshot.active_source == null);
        try std.testing.expect(snapshot.grok_connected);
        try std.testing.expect(!snapshot.refreshable());
    }
    try std.testing.expect(runtime.selected_credential == null);
}

test "provider status snapshot preserves loaded and host-managed authority" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    var credential = try makeTestCredential(alloc, "token", .fx_login, "team_123", "team");
    defer credential.deinit(alloc);
    credential.refresh_after_ms = 100;
    _ = runtime.adoptCredential(alloc, &credential);
    const loaded = runtime.statusSnapshotAt(100, .gateway, .ai_gateway_api_key);
    try std.testing.expectEqual(credentials.Source.fx_login, loaded.active_source.?);
    try std.testing.expectEqualStrings("team", loaded.team.?);
    try std.testing.expect(loaded.expired);
    try std.testing.expect(loaded.required_source == null);
    try std.testing.expect(loaded.missingHelp(.interactive) == null);

    runtime.auth_mode = .host_managed;
    const hosted = runtime.statusSnapshotAt(100, .codex, .fx_login);
    try std.testing.expectEqual(credentials.Source.host_managed, hosted.active_source.?);
    try std.testing.expect(hosted.required_source == null);
    try std.testing.expect(hosted.missingHelp(.interactive) == null);
}

test "startup credential failures reach only the matching provider status" {
    for ([_]credentials.Source{ .stored_key, .fx_login, .chatgpt_subscription, .grok_subscription }) |source| {
        const help = if (source == .stored_key)
            credentials.unreadableStoreMessage()
        else
            preparationFailureNotice(error.CredentialStorageUnavailable).?;
        var runtime: Runtime = .{};
        defer runtime.deinit(std.testing.allocator);
        runtime.recordStartupStatus(
            if (source == .stored_key) .unavailable else .not_attempted,
            if (source == .fx_login) .unavailable else .not_attempted,
            .{ .source = source, .err = error.CredentialStorageUnavailable },
            true,
        );

        try std.testing.expect(runtime.credentialSource() == null);
        try std.testing.expect(runtime.credentialFailure() == null);
        try std.testing.expectEqual(credentials.CatalogPublicOnlyReason.no_credential, runtime.modelCatalogAccess().publicOnlyReason().?);
        for ([_]model_provider.ProviderId{ .gateway, .codex, .grok }) |provider| {
            const snapshot = runtime.statusSnapshotAt(100, provider, null);
            if (model_provider.authorizesCredential(provider, source)) {
                try std.testing.expectEqual(classifyCredentialFailure(source, error.CredentialStorageUnavailable), snapshot.failure.?);
                try std.testing.expectEqualStrings(help, snapshot.missingHelp(.interactive).?);
            } else {
                try std.testing.expect(snapshot.failure == null);
                try std.testing.expect(!std.mem.eql(u8, help, snapshot.missingHelp(.interactive).?));
            }
        }
    }
}

test "startup credential failures clear after source removal or credential adoption" {
    const alloc = std.testing.allocator;
    for ([_]credentials.Source{ .stored_key, .fx_login, .chatgpt_subscription, .grok_subscription }) |source| {
        var runtime: Runtime = .{};
        defer runtime.deinit(alloc);
        runtime.recordStartupStatus(
            if (source == .stored_key) .unavailable else .not_attempted,
            if (source == .fx_login) .unavailable else .not_attempted,
            .{ .source = source, .err = error.CredentialStorageUnavailable },
            true,
        );
        runtime.applySourceInventory(.{ .available = SourceSet.initOne(source) });
        try std.testing.expect(runtime.credential_failure != null);
        runtime.applySourceInventory(.{ .unavailable = SourceSet.initOne(source) });
        try std.testing.expect(runtime.credential_failure != null);
        runtime.applySourceInventory(.{});
        try std.testing.expect(runtime.credential_failure == null);
        try std.testing.expect(runtime.stored_key_status != .unavailable);
        try std.testing.expect(runtime.fx_login_status != .unavailable);

        runtime.recordStartupStatus(.not_attempted, .not_attempted, .{
            .source = source,
            .err = error.CredentialStorageUnavailable,
        }, true);
        var credential = try makeTestCredential(alloc, "replacement-token", .ai_gateway_api_key, null, null);
        defer credential.deinit(alloc);
        _ = runtime.adoptCredential(alloc, &credential);
        try std.testing.expect(runtime.credential_failure == null);
        try std.testing.expect(runtime.statusSnapshotAt(100, .gateway, null).missingHelp(.interactive) == null);
    }
}

test "startup status and inventory preserve selected and host-managed failure semantics" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    var credential = try makeTestCredential(alloc, "selected-token", .fx_login, "team_1", null);
    defer credential.deinit(alloc);
    _ = runtime.adoptCredential(alloc, &credential);
    const failure = classifyCredentialFailure(.fx_login, error.OAuthRequestFailed);
    _ = runtime.recordCredentialFailure(failure, .{});
    runtime.recordStartupStatus(.not_attempted, .not_attempted, .{
        .source = .grok_subscription,
        .err = error.InvalidGrokAuthSession,
    }, true);
    runtime.applySourceInventory(.{});
    try std.testing.expectEqual(failure, runtime.credentialFailure().?);
    try std.testing.expectEqual(credentials.CatalogPublicOnlyReason.credential_refresh_failed, runtime.modelCatalogAccess().publicOnlyReason().?);

    var hosted: Runtime = .{ .auth_mode = .host_managed };
    defer hosted.deinit(alloc);
    hosted.recordStartupStatus(.unavailable, .unavailable, .{
        .source = .chatgpt_subscription,
        .err = error.InvalidChatGptAuthSession,
    }, true);
    try std.testing.expect(hosted.credential_failure == null);
    try std.testing.expectEqual(credentials.CatalogAccess.host_managed, hosted.modelCatalogAccess());
    try std.testing.expect(hosted.statusSnapshotAt(100, .codex, null).missingHelp(.interactive) == null);
}

test "credential inventory retains startup failure while storage is unavailable" {
    const alloc = std.testing.allocator;
    var fixture: ApiKeySaveFixture = .{};
    var runtime: Runtime = .{ .secret_store = fixture.secretStore() };
    defer runtime.deinit(alloc);
    runtime.recordStartupStatus(.unavailable, .not_attempted, .{
        .source = .stored_key,
        .err = error.StoredKeyUnreadable,
    }, true);

    try runtime.refreshSourceInventory(alloc);

    try std.testing.expect(runtime.credential_failure != null);
    try std.testing.expect(runtime.unavailable_sources.contains(.stored_key));
    try std.testing.expect(!runtime.source_inventory.contains(.stored_key));
    try std.testing.expectEqual(credentials.StoredKeyReadStatus.unavailable, runtime.stored_key_status);
    try std.testing.expectEqual(@as(usize, 0), fixture.load_calls);
}

test "confirmed source removal clears stale store status after adoption and logout" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    runtime.recordStartupStatus(.unavailable, .not_attempted, .{
        .source = .stored_key,
        .err = error.StoredKeyUnreadable,
    }, true);
    var login = try makeTestCredential(alloc, "login-token", .fx_login, "team_1", null);
    defer login.deinit(alloc);
    _ = runtime.adoptCredential(alloc, &login);
    runtime.applySourceInventory(.{ .available = SourceSet.initOne(.fx_login) });
    var fixture: LogoutFixture = .{ .existing = .empty };
    _ = try runtime.reconcileAfterFxLoginLogoutWithDeps(alloc, &fixture, LogoutFixture.probe, LogoutFixture.load);

    try std.testing.expectEqualStrings(credentials.missing_interactive_credential_message, runtime.statusSnapshotAt(100, .gateway, null).missingHelp(.interactive).?);
}

test "auth status snapshot labels every credential source without exposing tokens" {
    const alloc = std.testing.allocator;
    const sources = [_]credentials.Source{
        .vercel_oidc_token,
        .ai_gateway_api_key,
        .fx_login,
        .stored_key,
    };

    for (sources) |source| {
        var runtime: Runtime = .{};
        defer runtime.deinit(alloc);
        var credential = try makeTestCredential(alloc, "credential-secret", source, null, null);
        defer credential.deinit(alloc);
        _ = runtime.adoptCredential(alloc, &credential);

        const snapshot = runtime.statusSnapshot(.gateway, null);
        try std.testing.expectEqualStrings(credentials.sourceLabel(source), snapshot.activeSourceLabel());
        try std.testing.expectEqual(credentials.sourceRefreshable(source), snapshot.refreshable());
        const detail = try snapshot.formatDoctorDetail(alloc);
        defer alloc.free(detail);
        try std.testing.expect(std.mem.find(u8, detail, snapshot.activeSourceLabel()) != null);
        try std.testing.expect(std.mem.find(u8, detail, "credential-secret") == null);
    }
}

test "a missing custom connection credential names settings.json, and FX_HOME moves the name" {
    const configured: StatusSnapshot = .{ .required_source = .configured };
    try std.testing.expectEqualStrings(
        "The configured provider credential is unavailable. Check the connection's auth in ~/.fx/settings.json; no other provider was selected.",
        configured.missingHelp(.cli).?,
    );
    try profile_paths.useFxHome("/Users/example/fx-home", "/Users/example");
    defer profile_paths.resetFxHomeForTest();
    try std.testing.expectEqualStrings(
        "The configured provider credential is unavailable. Check the connection's auth in $FX_HOME/settings.json; no other provider was selected.",
        configured.missingHelp(.cli).?,
    );
}

test "missingHelpFor names settings.json for a custom connection, and FX_HOME moves the path" {
    const alloc = std.testing.allocator;
    const configured: StatusSnapshot = .{ .required_source = .configured };

    const from_settings = (try configured.missingHelpFor(alloc, .interactive)).?;
    defer alloc.free(from_settings);
    try std.testing.expectEqualStrings("The configured provider credential is unavailable. Check the connection's auth in ~/.fx/settings.json; no other provider was selected.", from_settings);
    const gateway: StatusSnapshot = .{ .required_source = .ai_gateway_api_key };
    const gateway_help = (try gateway.missingHelpFor(alloc, .cli)).?;
    defer alloc.free(gateway_help);
    try std.testing.expectEqualStrings("AI_GATEWAY_API_KEY is selected but unavailable. Set AI_GATEWAY_API_KEY before starting fx; no other credential was selected.", gateway_help);

    try profile_paths.useFxHome("/Users/example/fx-home", "/Users/example");
    defer profile_paths.resetFxHomeForTest();
    const moved = (try configured.missingHelpFor(alloc, .cli)).?;
    defer alloc.free(moved);
    try std.testing.expectEqualStrings("The configured provider credential is unavailable. Check the connection's auth in $FX_HOME/settings.json; no other provider was selected.", moved);
}

test "auth status snapshot preserves display team and surface-specific missing help" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);

    const missing = runtime.statusSnapshot(.gateway, null);
    try std.testing.expectEqualStrings(credentials.missing_credential_message, missing.missingHelp(.cli).?);
    try std.testing.expectEqualStrings(credentials.missing_interactive_credential_message, missing.missingHelp(.interactive).?);

    var credential = try makeTestCredential(alloc, "token", .fx_login, "team_123", "vercel-labs");
    defer credential.deinit(alloc);
    _ = runtime.adoptCredential(alloc, &credential);

    const selected = runtime.statusSnapshot(.gateway, null);
    try std.testing.expectEqualStrings("vercel-labs", selected.team.?);
    try std.testing.expect(selected.missingHelp(.cli) == null);
}

test "auth status snapshot distinguishes an absent store from an unreadable one" {
    const alloc = std.testing.allocator;

    const absent = StatusSnapshot{ .stored_key_status = .not_found };
    try std.testing.expectEqualStrings(credentials.missing_credential_message, absent.missingHelp(.cli).?);

    const unreadable = StatusSnapshot{
        .stored_key_status = .unavailable,
        .failure = .{ .source = .stored_key, .reason = .invalid_storage },
    };
    try std.testing.expectEqualStrings(credentials.unreadableStoreMessage(), unreadable.missingHelp(.cli).?);
    try std.testing.expectEqualStrings(credentials.unreadableStoreMessage(), unreadable.missingHelp(.interactive).?);

    const detail = try unreadable.formatDoctorDetail(alloc);
    defer alloc.free(detail);
    try std.testing.expectEqualStrings(credentials.unreadableStoreMessage(), detail);

    const resolved = StatusSnapshot{ .active_source = .fx_login, .stored_key_status = .unavailable };
    try std.testing.expect(resolved.missingHelp(.cli) == null);
}

test "auth status names each explicit key source and its recovery" {
    const cases = [_]struct {
        source: credentials.Source,
        label: []const u8,
        cli_recovery: []const u8,
        interactive_recovery: []const u8,
    }{
        .{ .source = .vercel_oidc_token, .label = "VERCEL_OIDC_TOKEN", .cli_recovery = "Set VERCEL_OIDC_TOKEN before starting fx", .interactive_recovery = "Set VERCEL_OIDC_TOKEN before starting fx" },
        .{ .source = .ai_gateway_api_key, .label = "AI_GATEWAY_API_KEY", .cli_recovery = "Set AI_GATEWAY_API_KEY before starting fx", .interactive_recovery = "Set AI_GATEWAY_API_KEY before starting fx" },
        .{ .source = .stored_key, .label = "stored API key", .cli_recovery = "Start fx and open /provider", .interactive_recovery = "Run /provider" },
    };
    for (cases) |case| {
        const status = StatusSnapshot{ .required_source = case.source };
        for ([_]MissingHelpSurface{ .cli, .interactive }) |surface| {
            const help = status.missingHelp(surface).?;
            try std.testing.expect(std.mem.find(u8, help, case.label) != null);
            try std.testing.expect(std.mem.find(u8, help, if (surface == .cli) case.cli_recovery else case.interactive_recovery) != null);
            try std.testing.expect(std.mem.find(u8, help, "no other credential was selected") != null);
            if (case.source != .ai_gateway_api_key) try std.testing.expect(std.mem.find(u8, help, "AI_GATEWAY_API_KEY") == null);
        }
    }
}

test "auth status preserves selected stored-key read failure without suggesting an excluded key" {
    var status = StatusSnapshot{
        .required_source = .stored_key,
        .stored_key_status = .unavailable,
        .failure = classifyCredentialFailure(.stored_key, error.CredentialStorageUnavailable),
    };
    for ([_]MissingHelpSurface{ .cli, .interactive }) |surface| {
        const help = status.missingHelp(surface).?;
        try std.testing.expect(std.mem.find(u8, help, "could not be read") != null);
        try std.testing.expect(std.mem.find(u8, help, credentials.storedKeyBackendLabel()) != null);
        try std.testing.expect(std.mem.find(u8, help, "/provider") != null);
        try std.testing.expect(std.mem.find(u8, help, "AI_GATEWAY_API_KEY") == null);
    }
    status.required_source = null;
    try std.testing.expectEqualStrings(credentials.unreadableStoreMessage(), status.missingHelp(.cli).?);
    status.active_source = .ai_gateway_api_key;
    try std.testing.expect(status.missingHelp(.cli) == null);
}

test "auth status keeps an unavailable explicit fx login distinct from automatic absence" {
    for ([_]credentials.FxLoginReadStatus{ .absent, .unavailable }) |read_status| {
        const status = StatusSnapshot{
            .required_source = .fx_login,
            .fx_login_status = read_status,
        };
        const help = status.missingHelp(.cli).?;
        try std.testing.expect(std.mem.find(u8, help, "Run fx login") != null);
        try std.testing.expect(std.mem.find(u8, help, "no other credential was selected") != null);
        const interactive = status.missingHelp(.interactive).?;
        try std.testing.expect(std.mem.find(u8, interactive, "Run /login") != null);
        try std.testing.expect(std.mem.find(u8, interactive, "no other credential was selected") != null);
    }
}

test "auth status snapshot reports an expired session without claiming it is unrefreshable" {
    const alloc = std.testing.allocator;

    const fresh = StatusSnapshot{ .active_source = .fx_login, .team = "vercel-labs" };
    const fresh_detail = try fresh.formatDoctorDetail(alloc);
    defer alloc.free(fresh_detail);
    try std.testing.expectEqualStrings(
        "fx login is configured; refreshable=true; team=vercel-labs",
        fresh_detail,
    );

    const stale = StatusSnapshot{ .active_source = .fx_login, .team = "vercel-labs", .expired = true };
    const stale_detail = try stale.formatDoctorDetail(alloc);
    defer alloc.free(stale_detail);
    try std.testing.expectEqualStrings(
        "fx login is configured; session expired; refreshable=true; team=vercel-labs",
        stale_detail,
    );

    // The expired signal is additional state, never a downgrade of `refreshable`.
    try std.testing.expect(stale.refreshable());
    try std.testing.expect(stale.missingHelp(.cli) == null);
}

test "auth runtime view lists only detected credential sources" {
    var runtime: Runtime = .{};

    try std.testing.expectEqual(@as(usize, 0), runtime.view().available_inactive_sources.count());
}

test "auth runtime detects only credential sources that exist" {
    const Probe = struct {
        existing: SourceSet,

        fn exists(ctx: ?*anyopaque, _: Allocator, source: credentials.Source) !bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            return self.existing.contains(source);
        }
    };

    var runtime: Runtime = .{};
    var probe = Probe{ .existing = SourceSet.initMany(&.{ .ai_gateway_api_key, .fx_login }) };

    try runtime.refreshSourceInventoryWithProbe(std.testing.allocator, &probe, Probe.exists);

    const inventory = runtime.view().available_inactive_sources;
    try std.testing.expectEqual(@as(usize, 2), inventory.count());
    try std.testing.expect(inventory.contains(.ai_gateway_api_key));
    try std.testing.expect(inventory.contains(.fx_login));
    try std.testing.expect(!inventory.contains(.vercel_oidc_token));
    try std.testing.expect(!inventory.contains(.stored_key));
}

/// How long a test waits for a background source-inventory refresh. A busy
/// machine can leave the refresh thread unscheduled for a long time, so this
/// is a time limit, not a count of polls; a refresh that lands returns at once.
const test_inventory_wait_ms: i64 = 10_000;

/// Polls until the started inventory refresh finishes, or returns null if it
/// does not finish within `test_inventory_wait_ms`.
fn waitForSourceInventoryRefreshForTest(runtime: *Runtime) ?InventoryRefreshResult {
    const deadline_ms = io_mod.milliTimestamp() + test_inventory_wait_ms;
    while (true) {
        if (runtime.takeSourceInventoryRefresh()) |result| return result;
        if (io_mod.milliTimestamp() >= deadline_ms) return null;
        io_mod.sleep(std.time.ns_per_ms);
    }
}

test "auth inventory skips unavailable sources and keeps later sources" {
    const Probe = struct {
        unavailable: bool = true,

        fn exists(ctx: ?*anyopaque, _: Allocator, source: credentials.Source) !bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (source == .fx_login and self.unavailable) return error.CredentialStorageUnavailable;
            return source == .ai_gateway_api_key or source == .stored_key or source == .fx_login;
        }
    };
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    runtime.selected_credential = .{ .source = .fx_login, .token = try alloc.dupe(u8, "loaded-token") };
    var probe: Probe = .{};
    const expected = SourceSet.initMany(&.{ .ai_gateway_api_key, .stored_key });

    try runtime.refreshSourceInventoryWithProbe(alloc, &probe, Probe.exists);
    try std.testing.expectEqual(expected, runtime.source_inventory);
    try std.testing.expect(runtime.pickerView().unavailable_sources.contains(.fx_login));
    try std.testing.expect(!runtime.fx_login_session_available);
    try std.testing.expectEqual(credentials.Source.fx_login, runtime.credentialSource().?);

    try std.testing.expectEqual(InventoryRefreshStart.started, runtime.beginSourceInventoryRefreshWithDeps(
        alloc,
        .{ .provider = .gateway },
        .{ .ctx = &probe, .probe = Probe.exists },
    ));
    const result = waitForSourceInventoryRefreshForTest(&runtime);
    try std.testing.expect(result != null);
    try std.testing.expect(result.? == .ready);
    try std.testing.expectEqual(expected, runtime.source_inventory);
    try std.testing.expect(runtime.pickerView().unavailable_sources.contains(.fx_login));

    probe.unavailable = false;
    try runtime.refreshSourceInventoryWithProbe(alloc, &probe, Probe.exists);
    try std.testing.expect(runtime.source_inventory.contains(.fx_login));
    try std.testing.expect(runtime.fx_login_session_available);
    try std.testing.expectEqual(SourceSet.empty, runtime.pickerView().unavailable_sources);
}

test "auth inventory worker publishes one current action and preserves state on failure" {
    const Probe = struct {
        existing: SourceSet,
        fail: bool = false,

        fn exists(ctx: ?*anyopaque, _: Allocator, source: credentials.Source) !bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.fail) return error.InjectedInventoryFailure;
            return self.existing.contains(source);
        }
    };

    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    var probe = Probe{
        .existing = SourceSet.initMany(&.{ .ai_gateway_api_key, .fx_login }),
    };
    const action = InventoryRefreshAction{ .provider = .codex };
    try std.testing.expectEqual(
        InventoryRefreshStart.started,
        runtime.beginSourceInventoryRefreshWithDeps(alloc, action, .{
            .ctx = &probe,
            .probe = Probe.exists,
        }),
    );
    const first = waitForSourceInventoryRefreshForTest(&runtime);
    try std.testing.expect(first != null);
    switch (first.?) {
        .ready => |ready| try std.testing.expectEqual(
            model_provider.ProviderId.codex,
            ready.provider,
        ),
        .failed => return error.UnexpectedInventoryFailure,
    }
    try std.testing.expect(runtime.source_inventory.contains(.fx_login));

    const preserved = runtime.source_inventory;
    probe.fail = true;
    try std.testing.expectEqual(
        InventoryRefreshStart.started,
        runtime.beginSourceInventoryRefreshWithDeps(alloc, action, .{
            .ctx = &probe,
            .probe = Probe.exists,
        }),
    );
    const second = waitForSourceInventoryRefreshForTest(&runtime);
    try std.testing.expect(second != null);
    switch (second.?) {
        .failed => {},
        .ready => return error.ExpectedInventoryFailure,
    }
    try std.testing.expectEqual(preserved, runtime.source_inventory);
}

test "auth runtime owns onboarding skip state" {
    var runtime: Runtime = .{};

    try std.testing.expect(!runtime.view().onboarding_skipped);
    runtime.skipOnboarding();
    try std.testing.expect(runtime.view().onboarding_skipped);
}

test "auth runtime pins every supported credential source to the session" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);

    const sources = [_]credentials.Source{
        .vercel_oidc_token,
        .ai_gateway_api_key,
        .fx_login,
        .stored_key,
    };
    for (sources) |source| {
        var credential = try makeTestCredential(
            alloc,
            @tagName(source),
            source,
            if (source == .fx_login) "team_1" else null,
            null,
        );
        defer credential.deinit(alloc);
        _ = runtime.adoptCredential(alloc, &credential);

        try std.testing.expectEqual(source, runtime.credentialSource().?);
        try std.testing.expectEqualStrings(@tagName(source), runtime.apiKey().?);
    }
}

test "auth runtime explicitly selects the requested credential source" {
    const Loader = struct {
        fn load(_: ?*anyopaque, alloc: Allocator, source: credentials.Source) !?credentials.Credential {
            return try makeTestCredential(
                alloc,
                @tagName(source),
                source,
                if (source == .fx_login) "team_1" else null,
                null,
            );
        }
    };

    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);

    var startup = try makeTestCredential(alloc, "startup-token", .vercel_oidc_token, null, null);
    defer startup.deinit(alloc);
    _ = runtime.adoptCredential(alloc, &startup);

    try std.testing.expect((try runtime.selectSourceWithLoader(alloc, .fx_login, null, Loader.load)).?);
    try std.testing.expectEqual(credentials.Source.fx_login, runtime.credentialSource().?);
    try std.testing.expectEqualStrings("fx_login", runtime.apiKey().?);
}

test "auth runtime failed selection preserves the active credential" {
    const Loader = struct {
        missing: credentials.Source,
        failing: credentials.Source,

        fn load(ctx: ?*anyopaque, alloc: Allocator, source: credentials.Source) !?credentials.Credential {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (source == self.failing) return error.SourceReadFailed;
            if (source == self.missing) return null;
            return try makeTestCredential(alloc, @tagName(source), source, null, null);
        }
    };

    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    var active = try makeTestCredential(alloc, "active-token", .ai_gateway_api_key, null, null);
    defer active.deinit(alloc);
    _ = runtime.adoptCredential(alloc, &active);

    var loader = Loader{ .missing = .fx_login, .failing = .stored_key };
    try std.testing.expect((try runtime.selectSourceWithLoader(alloc, .fx_login, &loader, Loader.load)) == null);
    try std.testing.expectEqual(credentials.Source.ai_gateway_api_key, runtime.credentialSource().?);
    try std.testing.expectEqualStrings("active-token", runtime.apiKey().?);

    try std.testing.expectError(
        error.SourceReadFailed,
        runtime.selectSourceWithLoader(alloc, .stored_key, &loader, Loader.load),
    );
    try std.testing.expectEqual(credentials.Source.ai_gateway_api_key, runtime.credentialSource().?);
    try std.testing.expectEqualStrings("active-token", runtime.apiKey().?);
}

test "provider selection preserves failure provenance and prior authority until recovery" {
    const FailedAllocation = struct {
        fn load(_: ?*anyopaque, _: Allocator) host.SecretStoreLoadError!?[]u8 {
            return error.OutOfMemory;
        }
    };
    const alloc = std.testing.allocator;
    var fixture: ApiKeySaveFixture = .{ .fail_load = true };
    var runtime: Runtime = .{ .secret_store = fixture.secretStore() };
    defer runtime.deinit(alloc);
    var previous = try makeTestCredential(alloc, "previous-token", .grok_subscription, null, null);
    defer previous.deinit(alloc);
    _ = runtime.adoptCredential(alloc, &previous);

    switch (try runtime.selectForProvider(alloc, .gateway, .stored_key)) {
        .failed => |failure| {
            try std.testing.expectEqual(credentials.Source.stored_key, failure.source);
            try std.testing.expectEqual(error.StoredKeyUnreadable, failure.err);
        },
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(credentials.Source.grok_subscription, runtime.credentialSource().?);
    try std.testing.expectEqualStrings("previous-token", runtime.selected_credential.?.token);

    runtime.secret_store = host.unavailable_secret_store;
    try std.testing.expectEqual(ProviderCredentialSelection.missing, try runtime.selectForProvider(alloc, .gateway, .stored_key));
    try std.testing.expectEqual(credentials.Source.grok_subscription, runtime.credentialSource().?);
    runtime.secret_store.load_fn = FailedAllocation.load;
    try std.testing.expectError(error.OutOfMemory, runtime.selectForProvider(alloc, .gateway, .stored_key));
    try std.testing.expectEqualStrings("previous-token", runtime.selected_credential.?.token);

    fixture.fail_load = false;
    runtime.secret_store = fixture.secretStore();
    try std.testing.expectEqual(ProviderCredentialSelection.selected, try runtime.selectForProvider(alloc, .gateway, .stored_key));
    try std.testing.expectEqual(credentials.Source.stored_key, runtime.credentialSource().?);
    try std.testing.expectEqualStrings("loaded-key", runtime.selected_credential.?.token);
}

test "provider selection leaves compatible expired credentials for deferred refresh" {
    const alloc = std.testing.allocator;
    var fixture: ApiKeySaveFixture = .{ .fail_load = true };
    var runtime: Runtime = .{ .secret_store = fixture.secretStore() };
    defer runtime.deinit(alloc);
    var credential = try makeTestCredential(alloc, "expired-token", .fx_login, "team_1", null);
    defer credential.deinit(alloc);
    credential.refresh_after_ms = 0;
    _ = runtime.adoptCredential(alloc, &credential);

    try std.testing.expectEqual(ProviderCredentialSelection.unchanged, try runtime.selectForProvider(alloc, .gateway, null));
    try std.testing.expectEqual(ProviderCredentialSelection.unchanged, try runtime.selectForProvider(alloc, .gateway, .fx_login));
    try std.testing.expectEqual(@as(usize, 0), fixture.load_calls);
    try std.testing.expectEqual(@as(?i64, 0), runtime.selected_credential.?.refresh_after_ms);
}

/// A HOME whose settings name three configured connections: `local` and `remote` with no auth, so both resolve to
/// the same empty token, and `keyed`, whose key variable is unset, so its check finds no credential.
const ConfiguredConnectionsHome = struct {
    home: stored_login_testing.StoredLoginHome,
    registry: configured_provider.Registry,

    /// `self` must stay in place until `deinit`.
    fn install(self: *ConfiguredConnectionsHome, alloc: Allocator) !void {
        try self.home.install(alloc);
        errdefer self.home.deinit();
        try self.home.tmp.dir.writeFile(io_mod.getIo(), .{
            .sub_path = ".fx/settings.json",
            .data = "{\"providers\":{" ++
                "\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://127.0.0.1:1/v1\",\"auth\":{\"type\":\"none\"}}," ++
                "\"remote\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://127.0.0.1:2/v1\",\"auth\":{\"type\":\"none\"}}," ++
                "\"keyed\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://127.0.0.1:3/v1\",\"auth\":{\"type\":\"bearer\",\"env\":\"FIXTURE_UNSET_CONNECTION_KEY\"}}}}",
            .flags = .{ .permissions = std.Io.File.Permissions.fromMode(0o600) },
        });
        self.registry = try config_runtime.loadConfiguredProviders(alloc);
    }

    fn connection(self: *const ConfiguredConnectionsHome, name: []const u8) !model_provider.ProviderId {
        return try model_provider.parse(name).?.bind(self.registry);
    }

    fn deinit(self: *ConfiguredConnectionsHome, alloc: Allocator) void {
        self.registry.deinit(alloc);
        self.home.deinit();
    }
};

test "a configured credential names the connection its check resolved it for, also when the token stays the same" {
    const alloc = std.testing.allocator;
    var fixture: ConfiguredConnectionsHome = undefined;
    try fixture.install(alloc);
    defer fixture.deinit(alloc);
    const local = try fixture.connection("local");
    const remote = try fixture.connection("remote");
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    var configured = try makeTestCredential(alloc, "", .configured, null, null);
    defer configured.deinit(alloc);
    // An adoption that no check made for a connection names none, so no configured check holds on it.
    _ = runtime.adoptCredential(alloc, &configured);
    try std.testing.expectEqual(@as(?model_provider.ProviderId, null), runtime.configuredCredentialFor());
    // The check for `local` resolves the same empty token, so nothing is adopted, but the credential is now local's.
    try std.testing.expectEqual(ProviderCredentialSelection.unchanged, try runtime.selectForProvider(alloc, local, null));
    try std.testing.expect(runtime.configuredCredentialFor().?.eql(local));
    // `remote` resolves the same token too, and the credential becomes remote's.
    try std.testing.expectEqual(ProviderCredentialSelection.unchanged, try runtime.selectForProvider(alloc, remote, null));
    try std.testing.expect(runtime.configuredCredentialFor().?.eql(remote));
    // A check that finds no credential changes neither the credential nor whose it is.
    const missing = try runtime.selectForProvider(alloc, try fixture.connection("keyed"), null);
    try std.testing.expect(missing == .missing);
    try std.testing.expect(runtime.configuredCredentialFor().?.eql(remote));
    // Any later adoption, such as a source choice, forgets the connection.
    var gateway = try makeTestCredential(alloc, "gateway-key", .ai_gateway_api_key, null, null);
    defer gateway.deinit(alloc);
    _ = runtime.adoptCredential(alloc, &gateway);
    try std.testing.expectEqual(@as(?model_provider.ProviderId, null), runtime.configured_for);
    try std.testing.expectEqual(@as(?model_provider.ProviderId, null), runtime.configuredCredentialFor());
}

test "clearing a remembered choice that leaves no credential also forgets whose the configured one was" {
    const alloc = std.testing.allocator;
    var fixture: ConfiguredConnectionsHome = undefined;
    try fixture.install(alloc);
    defer fixture.deinit(alloc);
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    try std.testing.expectEqual(ProviderCredentialSelection.selected, try runtime.selectForProvider(alloc, try fixture.connection("local"), null));
    try std.testing.expect(runtime.configured_for != null);

    // No source is left to select, so the runtime ends with no credential, and with no connection it was for.
    var sources = LogoutFixture{ .existing = .empty };
    _ = try runtime.reselectByPrecedenceWithDeps(alloc, &sources, LogoutFixture.probe, LogoutFixture.load);
    try std.testing.expect(runtime.selected_credential == null);
    try std.testing.expectEqual(@as(?model_provider.ProviderId, null), runtime.configured_for);
}

test "host-managed provider selection never reads local credentials" {
    const alloc = std.testing.allocator;
    var fixture: ApiKeySaveFixture = .{ .fail_load = true };
    var runtime: Runtime = .{ .auth_mode = .host_managed, .secret_store = fixture.secretStore() };
    defer runtime.deinit(alloc);
    for ([_]model_provider.ProviderId{ .gateway, .codex, .grok }) |provider| {
        try std.testing.expectEqual(ProviderCredentialSelection.unchanged, try runtime.selectForProvider(alloc, provider, .stored_key));
    }
    try std.testing.expectEqual(@as(usize, 0), fixture.load_calls);
}

const LogoutFixture = struct {
    existing: SourceSet,
    load_count: usize = 0,

    fn probe(ctx: ?*anyopaque, _: Allocator, source: credentials.Source) !bool {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        return self.existing.contains(source);
    }

    fn load(ctx: ?*anyopaque, alloc: Allocator, source: credentials.Source) !?credentials.Credential {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        self.load_count += 1;
        if (!self.existing.contains(source)) return null;
        return try makeTestCredential(
            alloc,
            @tagName(source),
            source,
            if (source == .fx_login) "team_1" else null,
            null,
        );
    }
};

test "logout keeps session signed out instead of auto-activating fallback sources" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    runtime.skipOnboarding();

    var active = try makeTestCredential(alloc, "fx-token", .fx_login, null, null);
    defer active.deinit(alloc);
    _ = runtime.adoptCredential(alloc, &active);

    var fixture = LogoutFixture{
        .existing = SourceSet.initMany(&.{ .ai_gateway_api_key, .stored_key }),
    };
    try std.testing.expect(try runtime.reconcileAfterFxLoginLogoutWithDeps(
        alloc,
        &fixture,
        LogoutFixture.probe,
        LogoutFixture.load,
    ));

    // PCQ-6: stay signed out; do not auto-activate ai_gateway_api_key or stored_key.
    try std.testing.expectEqual(@as(?credentials.Source, null), runtime.credentialSource());
    try std.testing.expect(runtime.gateway_signed_out);
    try std.testing.expect(!runtime.source_inventory.contains(.fx_login));
    try std.testing.expect(runtime.source_inventory.contains(.stored_key));
    try std.testing.expect(!runtime.view().onboarding_skipped);
    try std.testing.expectEqual(ProviderCredentialSelection.missing, try runtime.selectForProvider(alloc, .gateway, null));

    // Explicitly adopting a Gateway credential clears the signed-out guard.
    var explicit = try makeTestCredential(alloc, "stored-token", .stored_key, null, null);
    defer explicit.deinit(alloc);
    _ = runtime.adoptCredential(alloc, &explicit);
    try std.testing.expect(!runtime.gateway_signed_out);
}

test "logout preserves an active non-login credential" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);

    var active = try makeTestCredential(alloc, "active-api-key", .ai_gateway_api_key, null, null);
    defer active.deinit(alloc);
    _ = runtime.adoptCredential(alloc, &active);
    runtime.source_inventory.insert(.fx_login);

    var fixture = LogoutFixture{ .existing = SourceSet.initOne(.ai_gateway_api_key) };
    try std.testing.expect(!try runtime.reconcileAfterFxLoginLogoutWithDeps(
        alloc,
        &fixture,
        LogoutFixture.probe,
        LogoutFixture.load,
    ));

    try std.testing.expectEqual(credentials.Source.ai_gateway_api_key, runtime.credentialSource().?);
    try std.testing.expectEqualStrings("active-api-key", runtime.apiKey().?);
    try std.testing.expect(!runtime.source_inventory.contains(.fx_login));
    try std.testing.expectEqual(@as(usize, 0), fixture.load_count);
}

test "logout clears the active login and re-enables auth selection when no source remains" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    runtime.skipOnboarding();

    var active = try makeTestCredential(alloc, "fx-token", .fx_login, null, null);
    defer active.deinit(alloc);
    _ = runtime.adoptCredential(alloc, &active);

    var fixture = LogoutFixture{ .existing = .empty };
    try std.testing.expect(try runtime.reconcileAfterFxLoginLogoutWithDeps(
        alloc,
        &fixture,
        LogoutFixture.probe,
        LogoutFixture.load,
    ));

    try std.testing.expect(runtime.credentialSource() == null);
    try std.testing.expectEqual(@as(usize, 0), runtime.source_inventory.count());
    try std.testing.expect(!runtime.view().onboarding_skipped);
}

test "logout reconciliation stays signed out even when another fx login exists in inventory" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);

    var active = try makeTestCredential(alloc, "old-fx-token", .fx_login, "team_1", null);
    defer active.deinit(alloc);
    _ = runtime.adoptCredential(alloc, &active);

    var fixture = LogoutFixture{ .existing = SourceSet.initOne(.fx_login) };
    try std.testing.expect(try runtime.reconcileAfterFxLoginLogoutWithDeps(
        alloc,
        &fixture,
        LogoutFixture.probe,
        LogoutFixture.load,
    ));

    // PCQ-6: explicit logout stays signed out while keeping inventory refreshed.
    try std.testing.expectEqual(@as(?credentials.Source, null), runtime.credentialSource());
    try std.testing.expect(runtime.gateway_signed_out);
    try std.testing.expect(runtime.source_inventory.contains(.fx_login));
}

test "auth picker root exposes four setup sections" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);

    runtime.source_inventory = SourceSet.initMany(&.{ .ai_gateway_api_key, .fx_login });
    var credential = try makeTestCredential(alloc, "token", .ai_gateway_api_key, null, null);
    defer credential.deinit(alloc);
    _ = runtime.adoptCredential(alloc, &credential);

    runtime.openPicker(alloc);

    const picker = runtime.pickerView();
    try std.testing.expect(picker.active);
    try std.testing.expect((Choice{ .action = .connections }).eql(picker.selected_choice.?));
    try std.testing.expectEqual(@as(usize, 4), picker.choiceCount());
}

test "credential switcher excludes provider-routed subscription sessions" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    runtime.source_inventory = SourceSet.initMany(&.{ .ai_gateway_api_key, .chatgpt_subscription, .grok_subscription });
    runtime.openPicker(alloc);
    runtime.openSwitchCredentialPicker(alloc);

    const picker = runtime.pickerView();
    try std.testing.expectEqual(@as(usize, 2), picker.choiceCount());
    try std.testing.expect((Choice{ .source = .ai_gateway_api_key }).eql(picker.choiceAt(0).?));
    try std.testing.expect((Choice{ .action = .automatic }).eql(picker.choiceAt(1).?));
    try std.testing.expectEqualStrings(
        "use the first available source",
        picker.choiceDescription(picker.choiceAt(1).?),
    );
}

test "auth picker navigation wraps across the four setup sections" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    runtime.source_inventory = SourceSet.initMany(&.{ .ai_gateway_api_key, .fx_login });
    runtime.fx_login_session_available = true;
    runtime.openPicker(alloc);

    try std.testing.expect(runtime.movePicker(1));
    try std.testing.expectEqualStrings("Switch provider", runtime.pickerView().choiceLabel(runtime.pickerView().selected_choice.?));
    try std.testing.expect(runtime.movePicker(1));
    try std.testing.expect((Choice{ .action = .change_team }).eql(runtime.pickerView().selected_choice.?));
    try std.testing.expect(runtime.movePicker(1));
    try std.testing.expect((Choice{ .action = .switch_credential }).eql(runtime.pickerView().selected_choice.?));
    try std.testing.expect(runtime.movePicker(1));
    try std.testing.expect((Choice{ .action = .connections }).eql(runtime.pickerView().selected_choice.?));
    try std.testing.expect(runtime.movePicker(-1));
    try std.testing.expect((Choice{ .action = .switch_credential }).eql(runtime.pickerView().selected_choice.?));
}

test "auth picker navigation skips disabled hub actions" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    runtime.openPicker(alloc);

    for (0..4) |_| try std.testing.expect(runtime.movePicker(1));
    try std.testing.expect((Choice{ .action = .switch_provider }).eql(
        runtime.pickerView().selected_choice.?,
    ));

    try std.testing.expect(runtime.movePicker(1));
    try std.testing.expect((Choice{ .action = .switch_credential }).eql(
        runtime.pickerView().selected_choice.?,
    ));

    try std.testing.expect(runtime.movePicker(-1));
    try std.testing.expect((Choice{ .action = .switch_provider }).eql(
        runtime.pickerView().selected_choice.?,
    ));
}

test "provider picker projects the active Vercel team" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    var credential = try makeTestCredential(alloc, "token", .fx_login, "team_1", null);
    defer credential.deinit(alloc);
    _ = runtime.adoptCredential(alloc, &credential);
    runtime.openPicker(alloc);

    const current_team = runtime.pickerView().current_team;
    try std.testing.expect(current_team != null);
    try std.testing.expectEqualStrings("team_1", current_team.?);
}

test "adopting fx login publishes Vercel session availability to setup" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    var credential = try makeTestCredential(alloc, "token", .fx_login, null, null);
    defer credential.deinit(alloc);

    _ = runtime.adoptCredential(alloc, &credential);

    const picker = runtime.pickerView();
    try std.testing.expect(picker.fx_login_session_available);
    try std.testing.expect(picker.choiceEnabled(.{ .action = .change_team }));
}

test "connections picker closes before returning its typed choice" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    runtime.source_inventory = SourceSet.initMany(&.{ .ai_gateway_api_key, .fx_login });

    try std.testing.expect(runtime.takePickerChoice(alloc) == null);
    runtime.openPicker(alloc);
    try std.testing.expect(runtime.takePickerChoice(alloc) == null);
    try std.testing.expectEqual(PickerStage.connections, runtime.pickerView().stage);

    try std.testing.expect((Choice{ .action = .login }).eql(runtime.takePickerChoice(alloc).?));
    try std.testing.expect(!runtime.pickerView().active);
}

test "auth picker without credentials exposes acquisition actions" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    runtime.openPicker(alloc);

    const picker = runtime.pickerView();
    try std.testing.expect(picker.active_source == null);
    try std.testing.expect((Choice{ .action = .connections }).eql(picker.selected_choice.?));
    try std.testing.expectEqual(@as(usize, 0), picker.available_sources.count());
    try std.testing.expectEqual(@as(usize, 4), picker.choiceCount());
    try std.testing.expect(!picker.choiceEnabled(.{ .action = .change_team }));
    try std.testing.expectEqualStrings("missing", picker.activeSourceLabel());
}

test "auth onboarding picker exposes the setup paths" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    runtime.openOnboardingPicker(alloc);

    const picker = runtime.pickerView();
    try std.testing.expect(picker.include_skip);
    try std.testing.expectEqual(@as(usize, 6), picker.choiceCount());
    try std.testing.expect((Choice{ .action = .login }).eql(picker.choiceAt(0).?));
    try std.testing.expect((Choice{ .action = .google_login }).eql(picker.choiceAt(1).?));
    try std.testing.expectEqualStrings("Sign in with Google (AI Ultra)", picker.choiceLabel(picker.choiceAt(1).?));
    try std.testing.expect((Choice{ .action = .gemini_api_key }).eql(picker.choiceAt(2).?));
    try std.testing.expectEqualStrings("Gemini API key", picker.choiceLabel(picker.choiceAt(2).?));
    try std.testing.expect((Choice{ .action = .chatgpt_login }).eql(picker.choiceAt(3).?));
    try std.testing.expect((Choice{ .action = .grok_login }).eql(picker.choiceAt(4).?));
    try std.testing.expect((Choice{ .action = .setup }).eql(picker.choiceAt(5).?));
    try std.testing.expectEqualStrings("Add an API key", picker.choiceLabel(picker.choiceAt(5).?));
    try std.testing.expect(picker.choiceAt(6) == null);
}

test "setup provider and connections pickers expose Google on native builds" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    runtime.source_inventory = SourceSet.initOne(.gemini_api_key);
    runtime.openPicker(alloc);

    try std.testing.expect(runtime.takePickerChoice(alloc) == null);
    const connections = runtime.pickerView();
    try std.testing.expectEqual(PickerStage.connections, connections.stage);
    try std.testing.expectEqualStrings("Sign in with Google (AI Ultra)", connections.choiceLabel(.{ .action = .google_login }));
    try std.testing.expectEqualStrings("", connections.choiceDescription(.{ .action = .google_login }));
    try std.testing.expectEqualStrings("connected", connections.choiceDescription(.{ .action = .gemini_api_key }));

    runtime.source_inventory.insert(.google_subscription);
    runtime.setGooglePlanEmail("ultra@example.com");
    const linked = runtime.pickerView();
    try std.testing.expectEqualStrings("Google AI Ultra plan · ultra@example.com", linked.choiceLabel(.{ .action = .google_login }));
    try std.testing.expectEqualStrings("connected", linked.choiceDescription(.{ .action = .google_login }));

    runtime.openProviderPicker(alloc, .google);
    const providers = runtime.pickerView();
    try std.testing.expectEqual(PickerStage.provider, providers.stage);
    try std.testing.expectEqual(@as(usize, 4), providers.choiceCount());
    try std.testing.expect((Choice{ .provider = .google }).eql(providers.choiceAt(1).?));
    try std.testing.expectEqualStrings("current", providers.choiceDescription(.{ .provider = .google }));
}

test "clearing a remembered choice re-resolves even when no login was active" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);

    // stored_key is last in precedence, so a session sitting on it must move
    // once the remembered choice that pinned it there is gone.
    var pinned = try makeTestCredential(alloc, "stored-token", .stored_key, null, null);
    defer pinned.deinit(alloc);
    _ = runtime.adoptCredential(alloc, &pinned);
    try std.testing.expectEqual(credentials.Source.stored_key, runtime.credentialSource().?);

    var fixture = LogoutFixture{
        .existing = SourceSet.initMany(&.{ .ai_gateway_api_key, .stored_key }),
    };
    const changed = try runtime.reselectByPrecedenceWithDeps(
        alloc,
        &fixture,
        LogoutFixture.probe,
        LogoutFixture.load,
    );
    try std.testing.expect(changed);
    try std.testing.expectEqual(credentials.Source.ai_gateway_api_key, runtime.credentialSource().?);
}

/// Loads every Gateway source as the gateway endpoint's key, as
/// `credentials.loadSource` does while the setting is there, and finds no
/// source present: no `AI_GATEWAY_API_KEY`, login, or stored key.
const EndpointLoadFixture = struct {
    fn probe(_: ?*anyopaque, _: Allocator, _: credentials.Source) !bool {
        return false;
    }

    fn load(_: ?*anyopaque, alloc: Allocator, source: credentials.Source) !?credentials.Credential {
        if (!credentials.isGatewaySource(source)) return null;
        return try makeTestCredential(alloc, "endpoint-key", credentials.gateway_endpoint_source, null, null);
    }
};

test "Automatic keeps the gateway endpoint's key while the setting is there" {
    const alloc = std.testing.allocator;
    defer gateway_endpoint.resetForTest();
    gateway_endpoint.setForTest("http://127.0.0.1:8787", "a.key");
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    var endpoint_key = try makeTestCredential(alloc, "endpoint-key", credentials.gateway_endpoint_source, null, null);
    defer endpoint_key.deinit(alloc);
    _ = runtime.adoptCredential(alloc, &endpoint_key);

    const changed = try runtime.reselectByPrecedenceWithDeps(alloc, null, EndpointLoadFixture.probe, EndpointLoadFixture.load);

    try std.testing.expect(!changed);
    try std.testing.expectEqual(@as(?credentials.Source, credentials.gateway_endpoint_source), runtime.credentialSource());
    try std.testing.expectEqualStrings("endpoint-key", runtime.selected_credential.?.token);
}

test "an API key saved while the gateway endpoint is set is kept for when the setting is removed" {
    const alloc = std.testing.allocator;
    defer gateway_endpoint.resetForTest();
    gateway_endpoint.setForTest("http://127.0.0.1:8787", "a.key");
    var fixture: ApiKeySaveFixture = .{};

    var outcome = performApiKeySave(alloc, "vck_saved_for_later", .{
        .ctx = @ptrCast(&fixture),
        .validator = fixture.validator(),
        .store = ApiKeySaveFixture.store,
        .loader = EndpointLoadFixture.load,
    });
    defer outcome.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), fixture.store_calls);
    try std.testing.expectEqualStrings("saved_while_endpoint_set", @tagName(outcome));
}

/// Loads nothing, as `loadRuntimeCredentialSource` does while the gateway
/// endpoint's key file or setting cannot be used, and counts its calls.
const UnusableEndpointLoader = struct {
    var calls: usize = 0;

    fn load(_: ?*anyopaque, _: Allocator, _: credentials.Source) !?credentials.Credential {
        calls += 1;
        return null;
    }
};

test "an API key saved while the gateway endpoint cannot be used is still kept for when the setting is removed" {
    const alloc = std.testing.allocator;
    defer gateway_endpoint.resetForTest();
    // A setting whose key file other users can read, and a setting fx cannot use at all.
    for ([_]bool{ true, false }) |usable_setting| {
        if (usable_setting) {
            gateway_endpoint.setForTest("http://127.0.0.1:8787", "a.key");
        } else {
            gateway_endpoint.test_setting = .{ .unusable = error.GatewayEndpointBaseUrlInvalid };
        }
        UnusableEndpointLoader.calls = 0;
        var fixture: ApiKeySaveFixture = .{};

        var outcome = performApiKeySave(alloc, "vck_saved_for_later", .{
            .ctx = @ptrCast(&fixture),
            .validator = fixture.validator(),
            .store = ApiKeySaveFixture.store,
            .loader = UnusableEndpointLoader.load,
        });
        defer outcome.deinit(alloc);

        try std.testing.expectEqual(@as(usize, 1), fixture.store_calls);
        try std.testing.expectEqualStrings("saved_while_endpoint_set", @tagName(outcome));
        try std.testing.expectEqual(@as(usize, 0), UnusableEndpointLoader.calls);
    }
}

test "a key saved while the gateway endpoint is set, after a newer choice, stores the key and chooses nothing" {
    const alloc = std.testing.allocator;
    defer gateway_endpoint.resetForTest();
    gateway_endpoint.setForTest("http://127.0.0.1:8787", "a.key");
    var fixture: ApiKeySaveFixture = .{};
    var runtime = Runtime.init(fixture.validator(), oauth_transport.unavailable_provider, fixture.secretStore());
    defer runtime.deinit(alloc);

    try enterTestApiKey(&runtime, alloc, "vck_saved_for_later");
    try std.testing.expectEqual(ApiKeySaveStart.started, runtime.beginApiKeySaveWithDeps(alloc, .{
        .ctx = @ptrCast(&fixture),
        .validator = fixture.validator(),
        .store = ApiKeySaveFixture.store,
        .loader = EndpointLoadFixture.load,
    }));
    runtime.api_key_save_ticket = .{ .asked = .{ .choice_generation = 7, .credential_stamp = null, .routing_stamp = 3 }, .switch_provider = true };

    const result = while (true) {
        if (runtime.takeApiKeySaveResult(alloc, .{ .choice_generation = 8, .credential_stamp = null, .routing_stamp = 3 })) |value| break value;
    };

    try std.testing.expectEqual(ApiKeySaveResult{ .saved = .{ .adopted = false } }, result);
    try std.testing.expectEqual(@as(usize, 1), fixture.store_calls);
}

test "a key saved while the gateway endpoint is set, after a change of routing, names that reason in the trace" {
    const alloc = std.testing.allocator;
    defer gateway_endpoint.resetForTest();
    gateway_endpoint.setForTest("http://127.0.0.1:8787", "a.key");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);

    var fixture: ApiKeySaveFixture = .{};
    var runtime = Runtime.init(fixture.validator(), oauth_transport.unavailable_provider, fixture.secretStore());
    defer runtime.deinit(alloc);
    try enterTestApiKey(&runtime, alloc, "vck_saved_for_later");
    try std.testing.expectEqual(ApiKeySaveStart.started, runtime.beginApiKeySaveWithDeps(alloc, .{
        .ctx = @ptrCast(&fixture),
        .validator = fixture.validator(),
        .store = ApiKeySaveFixture.store,
        .loader = EndpointLoadFixture.load,
    }));
    runtime.api_key_save_ticket = .{ .asked = .{ .choice_generation = 7, .credential_stamp = null, .routing_stamp = 3 }, .switch_provider = true };
    const result = while (true) {
        if (runtime.takeApiKeySaveResult(alloc, .{ .choice_generation = 7, .credential_stamp = null, .routing_stamp = 4 })) |value| break value;
    };
    try std.testing.expectEqual(ApiKeySaveResult{ .saved = .{ .adopted = false } }, result);

    debug_trace.shutdown();
    const trace = try tmp.dir.readFileAlloc(io_mod.getIo(), "trace.log", alloc, .limited(1 << 16));
    defer alloc.free(trace);
    errdefer std.debug.print("trace:\n{s}\n", .{trace});
    try std.testing.expect(std.mem.find(u8, trace, "api key save stored the key only reason=routing_changed") != null);
}

test "switch credential stage includes the active source and pops to its root action" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);

    var active = try makeTestCredential(alloc, "active-token", .stored_key, null, null);
    defer active.deinit(alloc);
    _ = runtime.adoptCredential(alloc, &active);
    runtime.openPicker(alloc);
    runtime.openSwitchCredentialPicker(alloc);

    const switch_view = runtime.pickerView();
    try std.testing.expectEqual(PickerStage.switch_credential, switch_view.stage);
    // One resolvable source plus the trailing Automatic row.
    try std.testing.expectEqual(@as(usize, 2), switch_view.choiceCount());
    try std.testing.expect((Choice{ .action = .automatic }).eql(switch_view.choiceAt(1).?));
    try std.testing.expect((Choice{ .source = .stored_key }).eql(switch_view.selected_choice.?));
    try std.testing.expectEqualStrings(
        credentials.sourceLabel(.stored_key),
        switch_view.choiceLabel(switch_view.selected_choice.?),
    );

    try std.testing.expect(runtime.popPickerStage(alloc));
    const root_view = runtime.pickerView();
    try std.testing.expect(root_view.active);
    try std.testing.expectEqual(PickerStage.root, root_view.stage);
    try std.testing.expect((Choice{ .action = .switch_credential }).eql(root_view.selected_choice.?));
}

test "provider stage pops to its setup root action" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    runtime.openPicker(alloc);
    runtime.openProviderPicker(alloc, .codex);

    try std.testing.expect(runtime.popPickerStage(alloc));
    const root_view = runtime.pickerView();
    try std.testing.expect(root_view.active);
    try std.testing.expectEqual(PickerStage.root, root_view.stage);
    try std.testing.expectEqualStrings("Switch provider", root_view.choiceLabel(root_view.selected_choice.?));
}

test "change team stage owns fetched rows and releases them when popped" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    runtime.openPicker(alloc);

    var selection: login_flow.TeamSelection = .{};
    defer selection.deinit(alloc);
    try appendTestTeam(&selection, alloc, "team_123", "vercel-labs", "Vercel Labs");

    runtime.openTeamPicker(alloc, &selection);
    const team_view = runtime.pickerView();
    try std.testing.expectEqual(PickerStage.change_team, team_view.stage);
    try std.testing.expectEqual(@as(usize, 1), team_view.choiceCount());
    try std.testing.expectEqualStrings("Vercel Labs", team_view.choiceLabel(.{ .team = 0 }));

    try std.testing.expect(runtime.popPickerStage(alloc));
    try std.testing.expectEqual(PickerStage.root, runtime.pickerView().stage);
    try std.testing.expectEqual(@as(usize, 0), runtime.pickerView().teams.len);
}

test "only the team list a completed sign-in opens counts as that sign-in's, until it closes" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    runtime.openPicker(alloc);

    var signed_in: login_flow.TeamSelection = .{};
    defer signed_in.deinit(alloc);
    try appendTestTeam(&signed_in, alloc, "team_123", "vercel-labs", "Vercel Labs");
    runtime.openSignedInTeamPicker(alloc, &signed_in);
    try std.testing.expect(runtime.signedInTeamPickerActive());

    // A team change's list over it is not the sign-in's.
    var changed: login_flow.TeamSelection = .{};
    defer changed.deinit(alloc);
    try appendTestTeam(&changed, alloc, "team_456", "other-team", "Other Team");
    runtime.openTeamPicker(alloc, &changed);
    try std.testing.expect(runtime.teamPickerActive());
    try std.testing.expect(!runtime.signedInTeamPickerActive());

    runtime.openSignedInTeamPicker(alloc, &signed_in);
    try std.testing.expect(runtime.popPickerStage(alloc));
    try std.testing.expect(!runtime.signedInTeamPickerActive());
}

test "team selection reached from onboarding returns to the setup hub" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    runtime.fx_login_session_available = true;
    runtime.openOnboardingPicker(alloc);

    var selection: login_flow.TeamSelection = .{};
    defer selection.deinit(alloc);
    try appendTestTeam(&selection, alloc, "team_123", "vercel-labs", "Vercel Labs");
    runtime.openTeamPicker(alloc, &selection);

    try std.testing.expect(runtime.popPickerStage(alloc));
    const root = runtime.pickerView();
    try std.testing.expectEqual(PickerStage.root, root.stage);
    try std.testing.expect(!root.include_skip);
    try std.testing.expect((Choice{ .action = .change_team }).eql(root.selected_choice.?));
    try std.testing.expect(root.choiceEnabled(root.selected_choice.?));
}

test "change team search filters by name and slug without losing original indexes" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    runtime.openPicker(alloc);

    var selection: login_flow.TeamSelection = .{};
    defer selection.deinit(alloc);
    try appendTestTeam(&selection, alloc, "team_456", "other-team", "Other Team");
    try appendTestTeam(
        &selection,
        alloc,
        "team_123",
        "example-internal-team",
        "Example Internal Team",
    );
    try appendTestTeam(&selection, alloc, "team_789", "zero-conf", "Zero Conf");

    runtime.openTeamPicker(alloc, &selection);
    for ("EXAMPLE") |byte| try std.testing.expect(try runtime.appendTeamQueryByte(alloc, byte));

    const name_match = runtime.pickerView();
    try std.testing.expectEqualStrings("EXAMPLE", name_match.team_query);
    try std.testing.expectEqual(@as(usize, 1), name_match.choiceCount());
    try std.testing.expect((Choice{ .team = 1 }).eql(name_match.choiceAt(0).?));
    try std.testing.expectEqualStrings("Example Internal Team", name_match.choiceLabel(name_match.choiceAt(0).?));

    for (0..7) |_| try std.testing.expect(runtime.deleteTeamQueryByte());
    for ("zero-conf") |byte| try std.testing.expect(try runtime.appendTeamQueryByte(alloc, byte));
    const slug_match = runtime.pickerView();
    try std.testing.expectEqual(@as(usize, 1), slug_match.choiceCount());
    try std.testing.expect((Choice{ .team = 2 }).eql(slug_match.selected_choice.?));

    try std.testing.expect(runtime.popPickerStage(alloc));
    try std.testing.expectEqualStrings("", runtime.pickerView().team_query);
}

test "change team view marks the session team as current" {
    var team_id = [_]u8{ 't', 'e', 'a', 'm', '_', '1' };
    var team_slug = [_]u8{ 'v', 'e', 'r', 'c', 'e', 'l' };
    var team_name = [_]u8{ 'V', 'e', 'r', 'c', 'e', 'l' };
    const teams = [_]login_flow.Team{.{
        .id = &team_id,
        .slug = &team_slug,
        .name = &team_name,
    }};
    const view = PickerView{
        .active = true,
        .available_sources = .empty,
        .selected_choice = .{ .team = 0 },
        .active_source = .stored_key,
        .include_skip = false,
        .stage = .change_team,
        .teams = &teams,
        .current_team = "team_1",
    };

    try std.testing.expectEqualStrings("current", view.choiceDescription(.{ .team = 0 }));
}

test "a picker row says pending for the provider or team a switch prepares, and only that row" {
    var team_id = [_]u8{ 't', 'e', 'a', 'm', '_', '1' };
    var team_slug = [_]u8{ 'v', 'e', 'r', 'c', 'e', 'l' };
    var team_name = [_]u8{ 'V', 'e', 'r', 'c', 'e', 'l' };
    var other_id = [_]u8{ 't', 'e', 'a', 'm', '_', '2' };
    var other_slug = [_]u8{ 'a', 'c', 'm', 'e' };
    var other_name = [_]u8{ 'A', 'c', 'm', 'e' };
    const teams = [_]login_flow.Team{
        .{ .id = &team_id, .slug = &team_slug, .name = &team_name },
        .{ .id = &other_id, .slug = &other_slug, .name = &other_name },
    };
    var view = PickerView{
        .active = true,
        .available_sources = .empty,
        .selected_choice = .{ .team = 1 },
        .active_source = .stored_key,
        .active_provider = .codex,
        .include_skip = false,
        .stage = .change_team,
        .teams = &teams,
        .current_team = "team_1",
    };
    try std.testing.expectEqualStrings("", view.choiceDescription(.{ .team = 1 }));

    // The person picked Acme, and its switch prepares: Acme waits, Vercel is still current.
    view.preparation = .{ .team = .{ .index = 1, .activate_gateway = true } };
    try std.testing.expectEqualStrings(pending_choice_label, view.choiceDescription(.{ .team = 1 }));
    try std.testing.expectEqualStrings("current", view.choiceDescription(.{ .team = 0 }));
    // That team pick turns AI Gateway on, so its row waits too.
    try std.testing.expectEqualStrings(pending_choice_label, view.choiceDescription(.{ .provider = .gateway }));
    try std.testing.expectEqualStrings("current", view.choiceDescription(.{ .provider = .codex }));
    view.preparation = .{ .team = .{ .index = 1, .activate_gateway = false } };
    try std.testing.expectEqualStrings("available", view.choiceDescription(.{ .provider = .gateway }));

    view.preparation = .{ .provider = .{ .target = .grok, .allow_login = true, .origin = .manual } };
    try std.testing.expectEqualStrings(pending_choice_label, view.choiceDescription(.{ .provider = .grok }));
    try std.testing.expectEqualStrings("current", view.choiceDescription(.{ .provider = .codex }));
    try std.testing.expectEqualStrings("", view.choiceDescription(.{ .team = 1 }));
    try std.testing.expectEqualStrings("current", view.choiceDescription(.{ .source = .stored_key }));
}

test "auth picker cancellation preserves the active credential source" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    runtime.source_inventory = SourceSet.initMany(&.{ .ai_gateway_api_key, .fx_login });
    var active = try makeTestCredential(alloc, "active-token", .ai_gateway_api_key, null, null);
    defer active.deinit(alloc);
    _ = runtime.adoptCredential(alloc, &active);

    runtime.openPicker(alloc);
    _ = runtime.movePicker(1);
    runtime.closePicker(alloc);

    try std.testing.expectEqual(credentials.Source.ai_gateway_api_key, runtime.credentialSource().?);
    try std.testing.expectEqualStrings("active-token", runtime.apiKey().?);
}

test "an api key save runs off the event loop and is reaped" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    var fixture: ApiKeySaveFixture = .{};

    runtime.openApiKeyPicker(alloc);
    for ("vck_worker_probe") |byte| _ = try runtime.appendApiKeyByte(alloc, byte);

    try std.testing.expectEqual(ApiKeySaveStart.started, runtime.beginApiKeySaveWithDeps(alloc, .{
        .ctx = @ptrCast(&fixture),
        .validator = fixture.validator(),
        .store = ApiKeySaveFixture.store,
        .loader = ApiKeySaveFixture.load,
    }));
    // The stage releases its buffer immediately; the worker owns the key now.
    try std.testing.expectEqual(@as(usize, 0), runtime.api_key_input.capacity);
    try std.testing.expect(!runtime.apiKeyEntryActive());

    const result = while (true) {
        if (runtime.takeApiKeySaveResult(alloc, null)) |value| break value;
    };
    try std.testing.expect(result == .saved);
    try std.testing.expectEqual(@as(usize, 1), fixture.validate_calls);
    try std.testing.expectEqual(@as(usize, 1), fixture.store_calls);
    try std.testing.expect(!runtime.apiKeySaveInFlight());
    try std.testing.expect(runtime.api_key_save.thread == null);
}

test "api key save from setup returns to the selected Connections row" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    var fixture: ApiKeySaveFixture = .{};

    runtime.openPicker(alloc);
    try std.testing.expect(runtime.takePickerChoice(alloc) == null);
    try std.testing.expectEqual(PickerStage.connections, runtime.pickerView().stage);
    for (0..5) |_| try std.testing.expect(runtime.movePicker(1));
    try std.testing.expect((Choice{ .action = .setup }).eql(runtime.takePickerChoice(alloc).?));

    runtime.openApiKeyPickerFromRoot(alloc);
    for ("vck_setup_parent") |byte| _ = try runtime.appendApiKeyByte(alloc, byte);
    try std.testing.expectEqual(ApiKeySaveStart.started, runtime.beginApiKeySaveWithDeps(alloc, .{
        .ctx = @ptrCast(&fixture),
        .validator = fixture.validator(),
        .store = ApiKeySaveFixture.store,
        .loader = ApiKeySaveFixture.load,
    }));

    const picker = runtime.pickerView();
    try std.testing.expectEqual(PickerStage.connections, picker.stage);
    try std.testing.expect((Choice{ .action = .setup }).eql(picker.selected_choice.?));
    try std.testing.expect((Choice{ .action = .grok_login }).eql(picker.choiceAt(4).?));
    try std.testing.expect(picker.choiceIsSelected(picker.choiceAt(5).?));
}

test "auth runtime saves and reloads through its injected secret store" {
    const alloc = std.testing.allocator;
    var fixture: ApiKeySaveFixture = .{};
    var runtime = Runtime.init(
        fixture.validator(),
        oauth_transport.unavailable_provider,
        fixture.secretStore(),
    );
    defer runtime.deinit(alloc);

    try enterTestApiKey(&runtime, alloc, "host-port-test-value");
    const ticket: ApiKeySaveTicket = .{ .asked = .{ .choice_generation = 7, .credential_stamp = 5, .routing_stamp = 3 }, .switch_provider = true };
    try std.testing.expectEqual(ApiKeySaveStart.started, runtime.beginApiKeySave(alloc, ticket));

    while (!runtime.apiKeySaveFinished()) {}
    const result = runtime.takeApiKeySaveResult(alloc, ticket.asked).?;
    try std.testing.expect(!runtime.apiKeySaveFinished());

    try std.testing.expectEqual(ApiKeySaveResult{ .saved = .{ .changed = true, .switch_provider = true } }, result);
    try std.testing.expectEqual(@as(?ApiKeySaveTicket, null), runtime.api_key_save_ticket);
    try std.testing.expectEqual(@as(usize, 1), fixture.validate_calls);
    try std.testing.expectEqual(@as(usize, 1), fixture.store_calls);
    try std.testing.expectEqual(@as(usize, 1), fixture.load_calls);
    try std.testing.expectEqual(credentials.Source.stored_key, runtime.credentialSource().?);
    try std.testing.expectEqualStrings("loaded-key", runtime.apiKey().?);
}

test "a key save that a newer choice or a change of routing replaced stores the key and adopts nothing" {
    const alloc = std.testing.allocator;
    const asked: KeySaveContext = .{ .choice_generation = 7, .credential_stamp = 5, .routing_stamp = 3 };
    const later = [_]KeySaveContext{
        .{ .choice_generation = 8, .credential_stamp = 5, .routing_stamp = 3 },
        .{ .choice_generation = 7, .credential_stamp = 5, .routing_stamp = 4 },
        .{ .choice_generation = 7, .credential_stamp = 6, .routing_stamp = 3 },
        // A sign-out that left no credential.
        .{ .choice_generation = 7, .credential_stamp = null, .routing_stamp = 3 },
    };
    for (later) |now| {
        for ([_]ApiKeyTarget{ .gateway, .google }) |target| {
            var fixture: ApiKeySaveFixture = .{};
            var runtime = Runtime.init(
                fixture.validator(),
                oauth_transport.unavailable_provider,
                fixture.secretStore(),
            );
            defer runtime.deinit(alloc);

            try enterTestApiKey(&runtime, alloc, "host-port-test-value");
            runtime.api_key_target = target;
            try std.testing.expectEqual(ApiKeySaveStart.started, runtime.beginApiKeySaveWithDeps(alloc, .{
                .ctx = @ptrCast(&fixture),
                .target = target,
                .validator = fixture.validator(),
                .store = ApiKeySaveFixture.store,
                .store_gemini = ApiKeySaveFixture.store,
                .loader = ApiKeySaveFixture.load,
            }));
            runtime.api_key_save_ticket = .{ .asked = asked, .switch_provider = true };

            const result = while (true) {
                if (runtime.takeApiKeySaveResult(alloc, now)) |value| break value;
            };

            const stored_only: ApiKeySaveResult = switch (target) {
                .gateway => .{ .saved = .{ .adopted = false } },
                .google => .{ .gemini_saved = .{ .adopted = false } },
            };
            try std.testing.expectEqual(stored_only, result);
            try std.testing.expectEqual(@as(usize, 1), fixture.store_calls);
            try std.testing.expectEqual(@as(?credentials.Source, null), runtime.credentialSource());
        }
    }
}

test "the credential stamp follows the credential's authority, but not its token" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    try std.testing.expectEqual(@as(?u64, null), runtime.credentialStampFor(.gateway));

    var team_a = try makeTestCredential(alloc, "token-1", .fx_login, "team_a", "a");
    _ = runtime.adoptCredential(alloc, &team_a);
    team_a.deinit(alloc);
    const signed_in = runtime.credentialStampFor(.gateway).?;

    // A refreshed token keeps the stamp: the request goes where it went.
    var rotated = try makeTestCredential(alloc, "token-2", .fx_login, "team_a", "a");
    _ = runtime.adoptCredential(alloc, &rotated);
    rotated.deinit(alloc);
    try std.testing.expectEqual(signed_in, runtime.credentialStampFor(.gateway).?);

    var team_b = try makeTestCredential(alloc, "token-2", .fx_login, "team_b", "b");
    _ = runtime.adoptCredential(alloc, &team_b);
    team_b.deinit(alloc);
    try std.testing.expect(runtime.credentialStampFor(.gateway).? != signed_in);

    runtime.dropSelectedCredential(alloc);
    try std.testing.expectEqual(@as(?u64, null), runtime.credentialStampFor(.gateway));
}

test "the routing stamp follows a preparation, a sign-in, and its team choice" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    const idle = runtime.routingStamp();

    // A sign-in that came back with teams to pick from waits on the person.
    runtime.team_selection = .{};
    try std.testing.expect(runtime.routingStamp() != idle);
    runtime.team_selection = null;
    try std.testing.expectEqual(idle, runtime.routingStamp());
}

test "a key save asked before fx picked a credential still adopts once fx picks one" {
    const alloc = std.testing.allocator;
    var fixture: ApiKeySaveFixture = .{};
    var runtime = Runtime.init(
        fixture.validator(),
        oauth_transport.unavailable_provider,
        fixture.secretStore(),
    );
    defer runtime.deinit(alloc);

    try enterTestApiKey(&runtime, alloc, "host-port-test-value");
    const ticket: ApiKeySaveTicket = .{ .asked = .{ .choice_generation = 7, .credential_stamp = null, .routing_stamp = 3 }, .switch_provider = true };
    try std.testing.expectEqual(ApiKeySaveStart.started, runtime.beginApiKeySave(alloc, ticket));
    while (!runtime.apiKeySaveFinished()) {}
    const picked: KeySaveContext = .{ .choice_generation = 7, .credential_stamp = 5, .routing_stamp = 3 };
    try std.testing.expectEqual(ApiKeySaveResult{ .saved = .{ .changed = true, .switch_provider = true } }, runtime.takeApiKeySaveResult(alloc, picked).?);
    try std.testing.expectEqual(credentials.Source.stored_key, runtime.credentialSource().?);
}

test "an empty api key entry starts no save worker" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);

    runtime.openApiKeyPicker(alloc);
    try std.testing.expectEqual(ApiKeySaveStart.empty, runtime.beginApiKeySave(alloc, null));
    try std.testing.expect(!runtime.apiKeySaveInFlight());
}

test "a second key submitted mid-save is refused, not silently dropped" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    var gate = std.atomic.Value(bool).init(false);
    var fixture: ApiKeySaveFixture = .{ .gate = &gate };
    const deps: ApiKeySaveDeps = .{
        .ctx = @ptrCast(&fixture),
        .validator = fixture.validator(),
        .store = ApiKeySaveFixture.store,
        .loader = ApiKeySaveFixture.load,
    };

    runtime.openApiKeyPicker(alloc);
    for ("vck_first") |byte| _ = try runtime.appendApiKeyByte(alloc, byte);
    try std.testing.expectEqual(ApiKeySaveStart.started, runtime.beginApiKeySaveWithDeps(alloc, deps));
    while (!runtime.apiKeySaveInFlight()) {}

    runtime.openApiKeyPicker(alloc);
    for ("vck_second") |byte| _ = try runtime.appendApiKeyByte(alloc, byte);
    try std.testing.expectEqual(ApiKeySaveStart.busy, runtime.beginApiKeySaveWithDeps(alloc, deps));
    // The refused key is wiped rather than leaked or left in the entry buffer.
    try std.testing.expectEqual(@as(usize, 0), runtime.api_key_input.capacity);
    try std.testing.expect(runtime.takeApiKeySaveResult(alloc, null) == null);

    gate.store(true, .seq_cst);
    const result = while (true) {
        if (runtime.takeApiKeySaveResult(alloc, null)) |value| break value;
    };
    try std.testing.expect(result == .saved);
    // Exactly one save ran: the second key never reached the store.
    try std.testing.expectEqual(@as(usize, 1), fixture.store_calls);
}

test "deinit joins a save worker that is still running" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    var fixture: ApiKeySaveFixture = .{};

    runtime.openApiKeyPicker(alloc);
    for ("vck_deinit_probe") |byte| _ = try runtime.appendApiKeyByte(alloc, byte);
    try std.testing.expectEqual(ApiKeySaveStart.started, runtime.beginApiKeySaveWithDeps(alloc, .{
        .ctx = @ptrCast(&fixture),
        .validator = fixture.validator(),
        .store = ApiKeySaveFixture.store,
        .loader = ApiKeySaveFixture.load,
    }));

    // Must not hang, must not leak the loaded credential the worker produced.
    runtime.deinit(alloc);
    try std.testing.expect(runtime.api_key_save.thread == null);
}

test "api key entry never reallocates while the key is in memory" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);

    runtime.openApiKeyPicker(alloc);
    try std.testing.expect(try runtime.appendApiKeyByte(alloc, 'a'));
    const base = runtime.api_key_input.items.ptr;
    try std.testing.expectEqual(max_api_key_entry_bytes, runtime.api_key_input.capacity);

    for (0..1200) |_| try std.testing.expect(try runtime.appendApiKeyByte(alloc, 'b'));

    try std.testing.expectEqual(base, runtime.api_key_input.items.ptr);
    try std.testing.expectEqual(max_api_key_entry_bytes, runtime.api_key_input.capacity);
}

test "api key stage zeroes its allocation on every exit path" {
    const sentinel = "FX_API_KEY_ZERO_SENTINEL";

    {
        var backing: [16384]u8 = @splat(0xa5);
        var fixed = std.heap.FixedBufferAllocator.init(&backing);
        const alloc = fixed.allocator();
        var runtime: Runtime = .{};
        defer runtime.deinit(alloc);
        try enterTestApiKey(&runtime, alloc, sentinel);

        try std.testing.expect(runtime.popPickerStage(alloc));
        try expectApiKeyAllocationCleared(&runtime, &backing, sentinel);
    }

    {
        var backing: [16384]u8 = @splat(0xa5);
        var fixed = std.heap.FixedBufferAllocator.init(&backing);
        const alloc = fixed.allocator();
        var runtime: Runtime = .{};
        defer runtime.deinit(alloc);
        var fixture: ApiKeySaveFixture = .{ .validation = .{ .unavailable = error.NameServerFailure } };
        try enterTestApiKey(&runtime, alloc, sentinel);

        var outcome = performApiKeySave(alloc, runtime.api_key_input.items, .{
            .ctx = @ptrCast(&fixture),
            .validator = fixture.validator(),
            .store = ApiKeySaveFixture.store,
            .loader = ApiKeySaveFixture.load,
        });
        defer outcome.deinit(alloc);
        runtime.exitApiKeyStage(alloc, .saved);
        const result = apiKeySaveResultForTest(outcome);
        try std.testing.expectEqual(ApiKeySaveResult{ .gateway_unavailable = error.NameServerFailure }, result);
        try std.testing.expectEqual(@as(usize, 0), fixture.store_calls);
        try expectApiKeyAllocationCleared(&runtime, &backing, sentinel);
    }

    {
        var backing: [16384]u8 = @splat(0xa5);
        var fixed = std.heap.FixedBufferAllocator.init(&backing);
        const alloc = fixed.allocator();
        var runtime: Runtime = .{};
        defer runtime.deinit(alloc);
        var fixture: ApiKeySaveFixture = .{};
        try enterTestApiKey(&runtime, alloc, sentinel);

        var outcome = performApiKeySave(alloc, runtime.api_key_input.items, .{
            .ctx = @ptrCast(&fixture),
            .validator = fixture.validator(),
            .store = ApiKeySaveFixture.store,
            .loader = ApiKeySaveFixture.load,
        });
        defer outcome.deinit(alloc);
        runtime.exitApiKeyStage(alloc, .saved);
        const result = apiKeySaveResultForTest(outcome);
        try std.testing.expect(result == .saved);
        try std.testing.expectEqual(@as(usize, 1), fixture.store_calls);
        try expectApiKeyAllocationCleared(&runtime, &backing, sentinel);
    }

    {
        var backing: [16384]u8 = @splat(0xa5);
        var fixed = std.heap.FixedBufferAllocator.init(&backing);
        const alloc = fixed.allocator();
        var runtime: Runtime = .{};
        defer runtime.deinit(alloc);
        var fixture: ApiKeySaveFixture = .{ .validation = .refused };
        try enterTestApiKey(&runtime, alloc, sentinel);

        var outcome = performApiKeySave(alloc, runtime.api_key_input.items, .{
            .ctx = @ptrCast(&fixture),
            .validator = fixture.validator(),
            .store = ApiKeySaveFixture.store,
            .loader = ApiKeySaveFixture.load,
        });
        defer outcome.deinit(alloc);
        runtime.exitApiKeyStage(alloc, .saved);
        const result = apiKeySaveResultForTest(outcome);
        try std.testing.expect(result == .gateway_refused);
        try std.testing.expectEqual(@as(usize, 0), fixture.store_calls);
        try expectApiKeyAllocationCleared(&runtime, &backing, sentinel);
    }

    {
        var backing: [16384]u8 = @splat(0xa5);
        var fixed = std.heap.FixedBufferAllocator.init(&backing);
        const alloc = fixed.allocator();
        var runtime: Runtime = .{};
        defer runtime.deinit(alloc);
        var fixture: ApiKeySaveFixture = .{ .fail_store = true };
        try enterTestApiKey(&runtime, alloc, sentinel);

        var outcome = performApiKeySave(alloc, runtime.api_key_input.items, .{
            .ctx = @ptrCast(&fixture),
            .validator = fixture.validator(),
            .store = ApiKeySaveFixture.store,
            .loader = ApiKeySaveFixture.load,
        });
        defer outcome.deinit(alloc);
        runtime.exitApiKeyStage(alloc, .saved);
        const result = apiKeySaveResultForTest(outcome);
        try std.testing.expect(result == .store_failed);
        try std.testing.expectEqual(@as(usize, 1), fixture.store_calls);
        try expectApiKeyAllocationCleared(&runtime, &backing, sentinel);
    }

    {
        var backing: [16384]u8 = @splat(0xa5);
        var fixed = std.heap.FixedBufferAllocator.init(&backing);
        const alloc = fixed.allocator();
        var runtime: Runtime = .{};
        defer runtime.deinit(alloc);
        var fixture: ApiKeySaveFixture = .{ .fail_load = true };
        try enterTestApiKey(&runtime, alloc, sentinel);

        var outcome = performApiKeySave(alloc, runtime.api_key_input.items, .{
            .ctx = @ptrCast(&fixture),
            .validator = fixture.validator(),
            .store = ApiKeySaveFixture.store,
            .loader = ApiKeySaveFixture.load,
        });
        defer outcome.deinit(alloc);
        runtime.exitApiKeyStage(alloc, .saved);
        const result = apiKeySaveResultForTest(outcome);
        try std.testing.expect(result == .reload_failed);
        try expectApiKeyAllocationCleared(&runtime, &backing, sentinel);
    }

    {
        var backing: [16384]u8 = @splat(0xa5);
        var fixed = std.heap.FixedBufferAllocator.init(&backing);
        const alloc = fixed.allocator();
        var runtime: Runtime = .{};
        defer runtime.deinit(alloc);
        try enterTestApiKey(&runtime, alloc, sentinel);

        runtime.openSwitchCredentialPicker(alloc);
        try expectApiKeyAllocationCleared(&runtime, &backing, sentinel);
    }

    {
        var backing: [16384]u8 = @splat(0xa5);
        var fixed = std.heap.FixedBufferAllocator.init(&backing);
        const alloc = fixed.allocator();
        var runtime: Runtime = .{};
        try enterTestApiKey(&runtime, alloc, sentinel);

        runtime.deinit(alloc);
        try expectApiKeyAllocationCleared(&runtime, &backing, sentinel);
    }
}

fn makeManualCodeTestLogin(alloc: Allocator) !login_flow.PreparedLogin {
    const issuer = try alloc.dupe(u8, "https://issuer.test");
    errdefer alloc.free(issuer);
    const authorization_endpoint = try alloc.dupe(u8, "https://issuer.test/authorize");
    errdefer alloc.free(authorization_endpoint);
    const token_endpoint = try alloc.dupe(u8, "https://issuer.test/token");
    errdefer alloc.free(token_endpoint);
    const device_code = try alloc.dupe(u8, "device-code");
    errdefer alloc.free(device_code);
    const user_code = try alloc.dupe(u8, "");
    errdefer alloc.free(user_code);
    const verification_uri = try alloc.dupe(u8, "https://issuer.test/authorize");
    errdefer alloc.free(verification_uri);
    const client_id = try alloc.dupe(u8, "client-id");
    errdefer alloc.free(client_id);
    return .{
        .metadata = .{
            .issuer = issuer,
            .device_authorization_endpoint = authorization_endpoint,
            .token_endpoint = token_endpoint,
        },
        .device = .{
            .device_code = device_code,
            .user_code = user_code,
            .verification_uri = verification_uri,
            .expires_in = 300,
            .interval = 1,
        },
        .client_id = client_id,
    };
}

fn pendingManualCodeTestPoll(
    _: ?*anyopaque,
    _: Allocator,
    _: oauth_transport.Provider,
    _: oauth.Metadata,
    _: []const u8,
    _: []const u8,
    cancel_flag: *std.atomic.Value(bool),
    _: std.Io.Clock.Timestamp,
) !oauth.PollResult {
    while (!cancel_flag.load(.seq_cst)) io_mod.sleep(std.time.ns_per_ms);
    return error.Cancelled;
}

fn acceptManualCodeForTest(_: ?*anyopaque, _: Allocator, _: []const u8) !void {}

fn enterPendingTestSignIn(runtime: *Runtime, alloc: Allocator, accepts_manual_code: bool) !void {
    const prepared = try makeManualCodeTestLogin(alloc);
    try std.testing.expect(try runtime.sign_in_flow.startPrepared(alloc, prepared, .{
        .poll = .{ .poll_device_token = pendingManualCodeTestPoll },
        .submit_manual_code = if (accepts_manual_code) acceptManualCodeForTest else null,
    }));
    runtime.picker_active = true;
    runtime.picker_stage = .sign_in;
    runtime.sign_in_source = .grok_subscription;
}

test "manual code capability starts collapsed" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    try enterPendingTestSignIn(&runtime, alloc, true);

    try std.testing.expect(runtime.pickerView().sign_in.accepts_manual_code);
    try std.testing.expect(!runtime.signInCodeEntryActive());
}

test "manual code visibility preserves a draft across Tab toggles and clears it on exit" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    try enterPendingTestSignIn(&runtime, alloc, true);

    try std.testing.expect(runtime.toggleSignInCodeEntry());
    try std.testing.expect(runtime.signInCodeEntryActive());
    for ("draft-code") |byte| try std.testing.expect(try runtime.appendSignInCodeByte(alloc, byte));
    try std.testing.expectEqual(@as(usize, 10), runtime.pickerView().sign_in_code_mask_count);

    try std.testing.expect(runtime.toggleSignInCodeEntry());
    try std.testing.expect(!runtime.signInCodeEntryActive());
    try std.testing.expect(!runtime.pickerView().sign_in_code_visible);
    try std.testing.expectEqual(@as(usize, 10), runtime.pickerView().sign_in_code_mask_count);

    try std.testing.expect(runtime.toggleSignInCodeEntry());
    try std.testing.expect(runtime.signInCodeEntryActive());
    try std.testing.expect(runtime.popPickerStage(alloc));
    try std.testing.expect(!runtime.pickerView().sign_in_code_visible);
    try std.testing.expectEqual(@as(usize, 0), runtime.pickerView().sign_in_code_mask_count);
}

test "a dropped sign-in becomes the revocation its sign-in source needs" {
    const alloc = std.testing.allocator;
    var discarded = try login_flow.DiscardedSignIn.copy(alloc, "access", "refresh", "https://vercel.test", "client");
    defer discarded.deinit(alloc);
    for ([_]credentials.Source{ .chatgpt_subscription, .grok_subscription, .google_subscription }) |source| {
        var target = (try RemoteRevocation.ofDiscardedSignIn(source, discarded)).?;
        defer target.deinit();
        try std.testing.expectEqual(source, target.source());
        try std.testing.expectEqualStrings("refresh", target.refreshToken());
        try std.testing.expectEqualStrings("refresh", target.keptTokens().refresh_token);
    }
    var fx_login = (try RemoteRevocation.ofDiscardedSignIn(.fx_login, discarded)).?;
    defer fx_login.deinit();
    const kept = fx_login.keptTokens();
    try std.testing.expectEqualStrings("access", kept.access_token);
    try std.testing.expectEqualStrings("https://vercel.test", kept.issuer);
    try std.testing.expectEqualStrings("client", kept.client_id);
    // A source fx cannot revoke, and tokens without a refresh token, give none.
    try std.testing.expect((try RemoteRevocation.ofDiscardedSignIn(.ai_gateway_api_key, discarded)) == null);
    var without_refresh = try login_flow.DiscardedSignIn.copy(alloc, "access", null, "https://vercel.test", "client");
    defer without_refresh.deinit(alloc);
    try std.testing.expect((try RemoteRevocation.ofDiscardedSignIn(.fx_login, without_refresh)) == null);
}

test "fx exit during a sign-in keeps its granted tokens, and the next start revokes them" {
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

    // A sign-in that a cancel dropped after Vercel granted its tokens, when
    // fx exits: deinit keeps them instead of starting a revocation.
    {
        var runtime: Runtime = .{};
        defer runtime.deinit(alloc);
        runtime.sign_in_source = .fx_login;
        runtime.sign_in_flow.discarded = .{
            .access_token = try alloc.dupe(u8, "granted-access"),
            .refresh_token = try alloc.dupe(u8, "granted-refresh"),
            .issuer = try alloc.dupe(u8, "https://vercel.test"),
            .client_id = try alloc.dupe(u8, "client"),
        };
    }
    try pending_revocation.expectKept(pending_revocation.Place.of(.fx_login), &.{"granted-refresh"});

    // Nothing sends it now, so no lease holds it back: a retry, as the next
    // start runs, sends it at once.
    const Issuer = struct {
        revoked: std.ArrayList([]u8) = .empty,
        fn execute(raw: ?*anyopaque, a: std.mem.Allocator, request: oauth_transport.Request) !oauth_transport.Response {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (std.mem.find(u8, request.url, "/.well-known/") != null) return .{ .disposition = .accepted, .body = try a.dupe(u8,
                \\{"issuer":"https://vercel.test","device_authorization_endpoint":"https://vercel.test/device","token_endpoint":"https://vercel.test/token","revocation_endpoint":"https://vercel.test/revoke"}
            ) };
            try self.revoked.append(std.testing.allocator, try std.testing.allocator.dupe(u8, request.payload orelse ""));
            return .{ .disposition = .accepted, .body = try a.dupe(u8, "{}") };
        }
    };
    var issuer: Issuer = .{};
    defer {
        for (issuer.revoked.items) |body| std.testing.allocator.free(body);
        issuer.revoked.deinit(std.testing.allocator);
    }
    const outcome = login_flow.retryKeptSignOuts(alloc, .{ .context = &issuer, .execute_fn = Issuer.execute }, null);
    try std.testing.expectEqual(@as(usize, 1), outcome.revoked);
    try std.testing.expect(!outcome.failed);
    // The refresh token and the access token, each revoked once.
    try std.testing.expectEqual(@as(usize, 2), issuer.revoked.items.len);
    try std.testing.expect(std.mem.find(u8, issuer.revoked.items[0], "granted-refresh") != null);
    try std.testing.expect(std.mem.find(u8, issuer.revoked.items[1], "granted-access") != null);
    try pending_revocation.expectKept(pending_revocation.Place.of(.fx_login), &.{});
}

test "manual code visibility cannot toggle without provider capability" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    try enterPendingTestSignIn(&runtime, alloc, false);

    try std.testing.expect(!runtime.toggleSignInCodeEntry());
    try std.testing.expect(!runtime.pickerView().sign_in_code_visible);
    try std.testing.expect(!runtime.signInCodeEntryActive());
}

test "request-path credential verification stamp scopes by identity, profile, epoch, and expiry" {
    const alloc = std.testing.allocator;
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();

    resetRequestPathCredentialVerification();
    defer resetRequestPathCredentialVerification();

    var binding: oauth_session.RouteBinding = .init();
    try binding.bind("acct_1.team_1");
    var other_binding: oauth_session.RouteBinding = .init();
    try other_binding.bind("acct_1.team_2");

    try std.testing.expect(!requestPathCredentialVerifiedRecently(.fx_login, "acct_1", "team_1", &binding));

    const far_refresh_ms = io_mod.milliTimestamp() + 120_000;
    noteRequestPathCredentialVerified(.fx_login, "acct_1", "team_1", &binding, far_refresh_ms);
    try std.testing.expect(requestPathCredentialVerifiedRecently(.fx_login, "acct_1", "team_1", &binding));
    try std.testing.expect(!requestPathCredentialVerifiedRecently(.chatgpt_subscription, "acct_1", "team_1", &binding));
    try std.testing.expect(!requestPathCredentialVerifiedRecently(.fx_login, "acct_2", "team_1", &binding));
    try std.testing.expect(!requestPathCredentialVerifiedRecently(.fx_login, "acct_1", "team_2", &binding));
    try std.testing.expect(!requestPathCredentialVerifiedRecently(.fx_login, "acct_1", "team_1", &other_binding));
    try std.testing.expect(!requestPathCredentialVerifiedRecently(.fx_login, "acct_1", "team_1", null));

    {
        const io = io_mod.getIo();
        request_path_verified_mutex.lockUncancelable(io);
        defer request_path_verified_mutex.unlock(io);
        try std.testing.expectEqual(
            request_path_verified.stamp_ms + @as(i64, request_path_verified_window_ms),
            request_path_verified.valid_until_ms,
        );
    }

    if (comptime !host_target.is_wasm and builtin.target.os.tag != .windows) {
        var tmp_other = std.testing.tmpDir(.{});
        defer tmp_other.cleanup();
        const other_home = try io_mod.dirRealpathAlloc(alloc, tmp_other.dir, "");
        defer alloc.free(other_home);
        var env_other = std.process.Environ.Map.init(alloc);
        defer env_other.deinit();
        try env_other.put("HOME", other_home);

        noteRequestPathCredentialVerified(.fx_login, "acct_1", "team_1", null, io_mod.milliTimestamp() + 60_000);
        try std.testing.expect(requestPathCredentialVerifiedRecently(.fx_login, "acct_1", "team_1", null));
        io_mod.setEnvironMap(&env_other);
        try std.testing.expect(!requestPathCredentialVerifiedRecently(.fx_login, "acct_1", "team_1", null));
        io_mod.setEnvironMap(&home.map);
        try std.testing.expect(requestPathCredentialVerifiedRecently(.fx_login, "acct_1", "team_1", null));

        var tmp_fx = std.testing.tmpDir(.{});
        defer tmp_fx.cleanup();
        const custom_fx_home = try io_mod.dirRealpathAlloc(alloc, tmp_fx.dir, "");
        defer alloc.free(custom_fx_home);
        try profile_paths.useFxHome(custom_fx_home, home.home);
        defer profile_paths.resetFxHomeForTest();
        try std.testing.expect(!requestPathCredentialVerifiedRecently(.fx_login, "acct_1", "team_1", null));
    }

    // Explicit reset and `auth_epoch` advancement clear the stamp.
    noteRequestPathCredentialVerified(.fx_login, "acct_1", "team_1", &binding, io_mod.milliTimestamp() + 60_000);
    resetRequestPathCredentialVerification();
    try std.testing.expect(!requestPathCredentialVerifiedRecently(.fx_login, "acct_1", "team_1", &binding));

    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    noteRequestPathCredentialVerified(.fx_login, "acct_1", "team_1", &binding, io_mod.milliTimestamp() + 60_000);
    _ = runtime.invalidateVault(.fx_login, .signed_out);
    try std.testing.expect(!requestPathCredentialVerifiedRecently(.fx_login, "acct_1", "team_1", &binding));

    noteRequestPathCredentialVerified(.fx_login, "acct_1", "team_1", &binding, io_mod.milliTimestamp() + 60_000);
    var adopted: credentials.Credential = .{
        .token = try alloc.dupe(u8, "tok-adopted"),
        .source = .stored_key,
    };
    defer adopted.deinit(alloc);
    _ = runtime.adoptCredential(alloc, &adopted);
    try std.testing.expect(!requestPathCredentialVerifiedRecently(.fx_login, "acct_1", "team_1", &binding));

    // A stale generation captured before a reset must not repopulate the stamp.
    const stale_gen = currentRequestPathVerificationGeneration();
    resetRequestPathCredentialVerification();
    noteRequestPathCredentialVerifiedAt(stale_gen, .fx_login, "acct_1", "team_1", &binding, io_mod.milliTimestamp() + 60_000);
    try std.testing.expect(!requestPathCredentialVerifiedRecently(.fx_login, "acct_1", "team_1", &binding));

    // `refresh_after_ms` caps validity inside the 30s window, and an already-due
    // deadline misses immediately.
    const now_ms = io_mod.milliTimestamp();
    const soon_deadline = now_ms + 20_000;
    noteRequestPathCredentialVerified(.fx_login, "acct_1", "team_1", &binding, soon_deadline);
    {
        const io = io_mod.getIo();
        request_path_verified_mutex.lockUncancelable(io);
        defer request_path_verified_mutex.unlock(io);
        try std.testing.expect(request_path_verified.valid_until_ms <= soon_deadline);
        request_path_verified.valid_until_ms = now_ms - 1;
    }
    try std.testing.expect(!requestPathCredentialVerifiedRecently(.fx_login, "acct_1", "team_1", &binding));

    noteRequestPathCredentialVerified(.fx_login, "acct_1", "team_1", &binding, io_mod.milliTimestamp() - 1);
    try std.testing.expect(!requestPathCredentialVerifiedRecently(.fx_login, "acct_1", "team_1", &binding));
}

const RevocationTestTransport = struct {
    accept: bool,
    calls: std.atomic.Value(usize) = .init(0),

    fn provider(self: *RevocationTestTransport) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(raw: ?*anyopaque, alloc: Allocator, _: oauth_transport.Request) !oauth_transport.Response {
        const self: *RevocationTestTransport = @ptrCast(@alignCast(raw.?));
        _ = self.calls.fetchAdd(1, .seq_cst);
        if (!self.accept) return error.OAuthRequestFailed;
        return .{ .disposition = .accepted, .body = try alloc.dupe(u8, "{}") };
    }
};

test "auth runtime revokes a signed-out Grok session on a worker" {
    if (builtin.single_threaded) return error.SkipZigTest;
    for ([_]bool{ true, false }) |accept| {
        var transport: RevocationTestTransport = .{ .accept = accept };
        var runtime: Runtime = .{ .oauth_transport = transport.provider() };
        defer runtime.deinit(std.testing.allocator);

        const token = try std.heap.c_allocator.dupe(u8, "grok-refresh-token");
        try std.testing.expect(runtime.beginRemoteRevocation(.{ .grok = token }, null));
        const outcome = while (true) {
            if (runtime.takeRemoteRevocation()) |finished| break finished;
            std.Thread.yield() catch {};
        };
        try std.testing.expectEqual(credentials.Source.grok_subscription, outcome.source);
        try std.testing.expectEqual(!accept, outcome.failed);
        try std.testing.expectEqual(@as(usize, 1), transport.calls.load(.seq_cst));
        try std.testing.expect(runtime.takeRemoteRevocation() == null);
    }
}

test "auth runtime shutdown waits for a remote revocation in flight" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var transport: RevocationTestTransport = .{ .accept = true };
    var runtime: Runtime = .{ .oauth_transport = transport.provider() };

    const token = try std.heap.c_allocator.dupe(u8, "grok-refresh-token");
    try std.testing.expect(runtime.beginRemoteRevocation(.{ .grok = token }, null));
    runtime.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), transport.calls.load(.seq_cst));
}

test "a refused revocation on a worker gives its lease back, so a retry while the TUI stays open sends it" {
    if (builtin.single_threaded) return error.SkipZigTest;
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

    // As `/logout` keeps the Grok token, leased to this fx, then revokes it
    // on a worker, which the issuer refuses for now.
    const kept = pending_revocation.keep(alloc, .grok, .{ .refresh_token = "grok-refused" }).?;
    var refusing: RevocationTestTransport = .{ .accept = false };
    var runtime: Runtime = .{ .oauth_transport = refusing.provider() };
    defer runtime.deinit(alloc);
    const token = try std.heap.c_allocator.dupe(u8, "grok-refused");
    try std.testing.expect(runtime.beginRemoteRevocation(.{ .grok = token }, kept));
    const outcome = while (true) {
        if (runtime.takeRemoteRevocation()) |finished| break finished;
        // A yield that fails only makes the loop look again sooner.
        std.Thread.yield() catch {};
    };
    try std.testing.expect(outcome.failed);
    try std.testing.expect(outcome.retry_kept);
    try pending_revocation.expectKept(pending_revocation.Place.of(.grok), &.{"grok-refused"});

    // The runtime stays open. A retry, as another fx's `fx login grok` runs,
    // finds no live lease on it and sends it.
    var accepting: RevocationTestTransport = .{ .accept = true };
    const retried = grok_oauth.retryKeptSignOuts(alloc, accepting.provider(), null);
    try std.testing.expectEqual(@as(usize, 1), retried.revoked);
    try std.testing.expectEqual(@as(usize, 1), accepting.calls.load(.seq_cst));
    try pending_revocation.expectKept(pending_revocation.Place.of(.grok), &.{});
}

test "a revocation whose worker cannot start gives its lease back, so a retry while the TUI stays open sends it" {
    if (builtin.single_threaded) return error.SkipZigTest;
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

    // As `/logout` keeps the Grok token, leased to this fx, then finds no
    // worker to revoke it on, as in a single-threaded build.
    const kept = pending_revocation.keep(alloc, .grok, .{ .refresh_token = "grok-unstarted" }).?;
    var unused: RevocationTestTransport = .{ .accept = true };
    var runtime: Runtime = .{ .oauth_transport = unused.provider() };
    defer runtime.deinit(alloc);
    const token = try std.heap.c_allocator.dupe(u8, "grok-unstarted");
    {
        const previous_limit = std.testing.io_instance.concurrent_limit;
        std.testing.io_instance.concurrent_limit = .nothing;
        defer std.testing.io_instance.concurrent_limit = previous_limit;
        try std.testing.expect(!runtime.beginRemoteRevocation(.{ .grok = token }, kept));
    }
    try std.testing.expectEqual(@as(usize, 0), unused.calls.load(.seq_cst));
    try pending_revocation.expectKept(pending_revocation.Place.of(.grok), &.{"grok-unstarted"});

    // The runtime stays open. A retry, as another fx's `fx login grok` runs,
    // finds no live lease on it and sends it.
    var accepting: RevocationTestTransport = .{ .accept = true };
    const retried = grok_oauth.retryKeptSignOuts(alloc, accepting.provider(), null);
    try std.testing.expectEqual(@as(usize, 1), retried.revoked);
    try std.testing.expectEqual(@as(usize, 1), accepting.calls.load(.seq_cst));
    try pending_revocation.expectKept(pending_revocation.Place.of(.grok), &.{});
}

/// Answers the issuer's discovery without a revocation endpoint, so the
/// revocation fails for good, but only once shutdown's grace for it has
/// passed. It never reads the cancel flag, as a request stuck in connect
/// would not, so nothing orders the worker's end after shutdown's look at the
/// task: ThreadSanitizer reports any field that both of them touch.
const LateEndpointlessIssuer = struct {
    /// When the test began shutdown, on the wall clock.
    shutdown_started_ms: std.atomic.Value(i64) = .init(not_shut_down_ms),

    const not_shut_down_ms: i64 = std.math.maxInt(i64);
    const answer_after_grace_ms: i64 = 500;

    fn provider(self: *LateEndpointlessIssuer) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(raw: ?*anyopaque, alloc: Allocator, _: oauth_transport.Request) !oauth_transport.Response {
        const self: *LateEndpointlessIssuer = @ptrCast(@alignCast(raw.?));
        while (io_mod.milliTimestamp() < self.shutdown_started_ms.load(.seq_cst) +| (remote_revocation_shutdown_grace_ms + answer_after_grace_ms)) {
            // A yield that fails only makes the loop look again sooner.
            std.Thread.yield() catch {};
        }
        return .{ .disposition = .accepted, .body = try alloc.dupe(u8,
            \\{"issuer":"https://vercel.test","device_authorization_endpoint":"https://vercel.test/device","token_endpoint":"https://vercel.test/token"}
        ) };
    }
};

test "shutdown that gives up on a revocation the issuer then refuses for good reads only what the worker never writes" {
    if (builtin.single_threaded) return error.SkipZigTest;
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
    // In fx, tracing can be turned on, so shutdown's trace line reads the
    // task. A filtered test build that never turns it on would drop that line
    // and its read. Turning it on would order the threads through the trace
    // lock, which hides the race, so this only keeps it possible.
    std.mem.doNotOptimizeAway(&debug_trace.configure);

    // As TUI `/logout` keeps the fx login, leased to this fx, then revokes it
    // on a worker, whose issuer answers only after shutdown's grace, and
    // without a revocation endpoint.
    var discarded = try login_flow.DiscardedSignIn.copy(alloc, "late-access", "late-refresh", "https://vercel.test", "client");
    defer discarded.deinit(alloc);
    const target = (try RemoteRevocation.ofDiscardedSignIn(.fx_login, discarded)).?;
    const kept = pending_revocation.keep(alloc, .fx_login, target.keptTokens()).?;
    var issuer: LateEndpointlessIssuer = .{};
    var runtime: Runtime = .{ .oauth_transport = issuer.provider() };
    try std.testing.expect(runtime.beginRemoteRevocation(target, kept));
    issuer.shutdown_started_ms.store(io_mod.milliTimestamp(), .seq_cst);
    runtime.deinit(alloc);

    // No retry could ever send it, so the worker forgot it.
    try pending_revocation.expectKept(pending_revocation.Place.of(.fx_login), &.{});
}

/// Answers discovery, then holds the token request until the test releases
/// it, as a slow issuer would. It gives up early only when the request
/// carries a cancel flag that is set.
const HeldRefreshTransport = struct {
    token_request_seen: std.atomic.Value(bool) = .init(false),
    token_request_cancellable: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),

    fn provider(self: *HeldRefreshTransport) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(raw: ?*anyopaque, alloc: Allocator, request: oauth_transport.Request) !oauth_transport.Response {
        const self: *HeldRefreshTransport = @ptrCast(@alignCast(raw.?));
        if (request.method == .get) return .{
            .disposition = .accepted,
            .body = try alloc.dupe(u8, "{\"issuer\":\"https://vercel.com\",\"device_authorization_endpoint\":\"https://vercel.com/oauth/device\",\"token_endpoint\":\"https://vercel.com/oauth/token\"}"),
        };
        self.token_request_cancellable.store(request.cancel_flag != null, .seq_cst);
        self.token_request_seen.store(true, .seq_cst);
        while (!self.release.load(.seq_cst)) {
            if (request.cancel_flag) |flag| if (flag.load(.seq_cst)) return error.Cancelled;
            std.Thread.yield() catch {};
        }
        return .{
            .disposition = .accepted,
            .body = try alloc.dupe(u8, "{\"access_token\":\"renewed-token\",\"refresh_token\":\"renewed-refresh\",\"expires_in\":3600,\"scope\":\"openid offline_access\",\"token_type\":\"Bearer\"}"),
        };
    }
};

test "a prompt that leaves during its credential refresh lets the refresh finish and save the new login" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    try home.store("stale-token", "team-id", 1);
    var transport: HeldRefreshTransport = .{};
    var runtime: Runtime = .{ .oauth_transport = transport.provider() };
    // Frees the refresh when a check fails before the shutdown below.
    defer runtime.deinit(alloc);
    // Before the deinit, which waits for the refresh, when a check fails first.
    defer transport.release.store(true, .seq_cst);
    runtime.prompt_credential_refresh_task = try PromptCredentialRefreshTask.start(transport.provider(), .fx_login, null, null, null, 0, null);
    while (!transport.token_request_seen.load(.seq_cst)) std.Thread.yield() catch {};

    // The prompt leaves while the token request is on the wire. Nothing waits
    // for the issuer, and nothing cuts the request off: the runtime keeps it.
    runtime.cancelPromptCredentialRefresh();
    try std.testing.expect(runtime.prompt_credential_refresh_task == null);
    try std.testing.expectEqual(@as(usize, 1), runtime.abandoned_prompt_refreshes.items.len);
    try std.testing.expect(!transport.token_request_cancellable.load(.seq_cst));
    try std.testing.expect(runtime.signInRefreshFinishing());

    // A full shutdown waits for it, and the new login is saved.
    transport.release.store(true, .seq_cst);
    runtime.deinit(alloc);
    // Leaves the deferred deinit nothing to free.
    runtime = .{};
    var stored = (try readStoredCredential(alloc, .{ .source = .fx_login, .team = "team-id" })).?;
    defer stored.deinit(alloc);
    try std.testing.expectEqualStrings("renewed-token", stored.token);
}

/// Frees a refresh that `leavePromptRefreshesForExit` left running, once it
/// ends; the caller releases its transport first. A refresh the runtime still
/// holds, as when the exit kept it, is left for the runtime's deinit, so it
/// is freed once.
fn finishPromptRefreshLeftForExit(runtime: *const Runtime, task: *PromptCredentialRefreshTask) void {
    if (runtime.prompt_credential_refresh_task == task) return;
    for (runtime.abandoned_prompt_refreshes.items) |held| {
        if (held == task) return;
    }
    // A failed yield only spins once more.
    while (!task.poll()) std.Thread.yield() catch {};
    task.deinit();
}

test "process exit leaves a prompt's credential refresh running instead of waiting for it" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    try home.store("stale-token", "team-id", 1);
    var transport: HeldRefreshTransport = .{};
    var runtime: Runtime = .{ .oauth_transport = transport.provider() };
    defer runtime.deinit(alloc);
    // Before the deinit, which waits for the refresh, when a check fails first.
    defer transport.release.store(true, .seq_cst);
    runtime.prompt_credential_refresh_task = try PromptCredentialRefreshTask.start(transport.provider(), .fx_login, null, null, null, 0, null);
    while (!transport.token_request_seen.load(.seq_cst)) std.Thread.yield() catch {};
    runtime.cancelPromptCredentialRefresh();
    const task = runtime.abandoned_prompt_refreshes.items[0];

    runtime.leavePromptRefreshesForExit();
    // The process would end here; the test lets the refresh finish and frees
    // it, also when a check below fails.
    defer {
        transport.release.store(true, .seq_cst);
        finishPromptRefreshLeftForExit(&runtime, task);
    }
    try std.testing.expectEqual(@as(usize, 0), runtime.abandoned_prompt_refreshes.items.len);
    try std.testing.expect(!task.poll());
}

/// Holds a task's worker until the input loop guard reports a wait after
/// `seen`, or for 5 seconds, so a join on the input loop that the guard does
/// not report fails its test instead of hanging.
fn holdUntilJoinReported(seen: u32) void {
    const until_ms = io_mod.awakeMilliTimestamp() + 5_000;
    while (input_loop_guard.reportCountForTest() == seen and io_mod.awakeMilliTimestamp() < until_ms) std.Thread.yield() catch {};
}

/// Answers discovery, then holds the token request until the input loop
/// guard reports a wait, and refuses it.
const JoinReportRefreshTransport = struct {
    hold: bool,
    seen: u32 = 0,
    token_request_seen: std.atomic.Value(bool) = .init(false),

    fn provider(self: *JoinReportRefreshTransport) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(raw: ?*anyopaque, alloc: Allocator, request: oauth_transport.Request) !oauth_transport.Response {
        const self: *JoinReportRefreshTransport = @ptrCast(@alignCast(raw.?));
        if (request.method == .get) return .{
            .disposition = .accepted,
            .body = try alloc.dupe(u8, "{\"issuer\":\"https://vercel.com\",\"device_authorization_endpoint\":\"https://vercel.com/oauth/device\",\"token_endpoint\":\"https://vercel.com/oauth/token\"}"),
        };
        self.token_request_seen.store(true, .seq_cst);
        if (self.hold) holdUntilJoinReported(self.seen);
        return error.Cancelled;
    }
};

test "the input loop guard reports joining a prompt's running credential refresh, and not taking one that ended" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    try home.store("stale-token", "team-id", 1);

    var held: JoinReportRefreshTransport = .{ .hold = true, .seen = input_loop_guard.reportCountForTest() };
    const running = try PromptCredentialRefreshTask.start(held.provider(), .fx_login, null, null, null, 0, null);
    while (!held.token_request_seen.load(.seq_cst)) std.Thread.yield() catch {};
    // As `cancelPromptCredentialRefresh` does when it has no memory to keep the refresh.
    input_loop_guard.enter();
    running.deinit();
    input_loop_guard.leave();
    try std.testing.expectEqual(held.seen + 1, input_loop_guard.reportCountForTest());

    var quick: JoinReportRefreshTransport = .{ .hold = false };
    var runtime: Runtime = .{ .oauth_transport = quick.provider() };
    defer runtime.deinit(alloc);
    runtime.prompt_credential_refresh_task = try PromptCredentialRefreshTask.start(quick.provider(), .fx_login, null, null, null, 0, null);
    while (!runtime.prompt_credential_refresh_task.?.poll()) std.Thread.yield() catch {};
    const reports = input_loop_guard.reportCountForTest();
    input_loop_guard.enter();
    var result = runtime.pollPromptCredentialRefresh();
    input_loop_guard.leave();
    defer result.deinit();
    try std.testing.expect(result == .failed);
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
}

test "prompt credential refresh wakes the loop after publishing done on success and failure" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const Woken = struct {
        var calls: std.atomic.Value(usize) = .init(0);
        var task: std.atomic.Value(?*PromptCredentialRefreshTask) = .init(null);
        var saw_done: std.atomic.Value(bool) = .init(false);

        fn reset() void {
            calls.store(0, .seq_cst);
            task.store(null, .seq_cst);
            saw_done.store(false, .seq_cst);
        }

        fn wake() void {
            if (task.load(.acquire)) |current| {
                if (current.poll()) saw_done.store(true, .seq_cst);
            }
            _ = calls.fetchAdd(1, .seq_cst);
        }
    };

    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();

    // Success path through Runtime.wakeLoopOnPromptRefresh and beginPromptCredentialRefresh.
    {
        try home.store("stale-token", "team-id", 1);
        Woken.reset();
        var transport: HeldRefreshTransport = .{};
        var runtime: Runtime = .{ .oauth_transport = transport.provider() };
        defer runtime.deinit(alloc);
        defer transport.release.store(true, .seq_cst);
        runtime.selected_credential = try readStoredCredential(alloc, .{ .source = .fx_login, .team = "team-id" });
        runtime.wakeLoopOnPromptRefresh(Woken.wake);
        try std.testing.expectEqual(PromptCredentialRefreshStart.started, runtime.beginPromptCredentialRefresh());
        while (!transport.token_request_seen.load(.seq_cst)) std.Thread.yield() catch {};
        Woken.task.store(runtime.prompt_credential_refresh_task, .release);
        transport.release.store(true, .seq_cst);
        while (!runtime.prompt_credential_refresh_task.?.poll()) std.Thread.yield() catch {};
        var result = runtime.pollPromptCredentialRefresh();
        defer result.deinit();
        try std.testing.expect(result == .ready);
        try std.testing.expectEqual(@as(usize, 1), Woken.calls.load(.seq_cst));
        try std.testing.expect(Woken.saw_done.load(.seq_cst));
    }

    // Failure path also invokes the wake callback.
    {
        try home.store("stale-token", "team-id", 1);
        Woken.reset();
        var transport: JoinReportRefreshTransport = .{ .hold = false };
        var runtime: Runtime = .{ .oauth_transport = transport.provider() };
        defer runtime.deinit(alloc);
        runtime.wakeLoopOnPromptRefresh(Woken.wake);
        const task = try PromptCredentialRefreshTask.start(transport.provider(), .fx_login, null, null, null, 0, runtime.prompt_refresh_wake);
        runtime.prompt_credential_refresh_task = task;
        while (!task.poll()) std.Thread.yield() catch {};
        var result = runtime.pollPromptCredentialRefresh();
        defer result.deinit();
        try std.testing.expect(result == .failed);
        try std.testing.expectEqual(@as(usize, 1), Woken.calls.load(.seq_cst));
    }
}

test "the input loop guard reports joining a running launch credential load, and not taking one that ended" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const HeldSecretStore = struct {
        hold: bool,
        seen: u32 = 0,

        fn secretStore(self: *@This()) host.SecretStore {
            var store = host.unavailable_secret_store;
            store.context = self;
            store.load_fn = load;
            return store;
        }

        fn load(raw: ?*anyopaque, _: Allocator) host.SecretStoreLoadError!?[]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (self.hold) holdUntilJoinReported(self.seen);
            return null;
        }
    };
    const request: StartupCredentialRequest = .{ .provider = .gateway, .preferred = .stored_key };

    var held: HeldSecretStore = .{ .hold = true, .seen = input_loop_guard.reportCountForTest() };
    const running = try StartupCredentialTask.start(held.secretStore(), request, null);
    input_loop_guard.enter();
    running.deinit();
    input_loop_guard.leave();
    try std.testing.expectEqual(held.seen + 1, input_loop_guard.reportCountForTest());

    const alloc = std.testing.allocator;
    var quick: HeldSecretStore = .{ .hold = false };
    var runtime: Runtime = .{ .secret_store = quick.secretStore() };
    defer runtime.deinit(alloc);
    try std.testing.expect(runtime.beginStartupCredentialLoad(request));
    try waitForPreparationTest(&runtime.startup_credential_task.?.done);
    const reports = input_loop_guard.reportCountForTest();
    input_loop_guard.enter();
    var outcome = runtime.takeStartupCredentialLoad().?;
    input_loop_guard.leave();
    outcome.deinit();
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
}

test "the input loop guard reports joining a running provider preparation, and not taking one that ended" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const HeldCatalog = struct {
        hold: bool,
        seen: u32 = 0,
        entered: std.atomic.Value(bool) = .init(false),

        fn provider(self: *@This()) model_catalog.Provider {
            return .{ .context = self, .fetch_fn = fetch };
        }

        fn fetch(raw: ?*anyopaque, _: Allocator, _: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.entered.store(true, .release);
            if (self.hold) holdUntilJoinReported(self.seen);
            return .{ .failure = .{ .category = .cancellation } };
        }
    };
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    const candidate: credentials.Credential = .{ .source = .ai_gateway_api_key, .token = @constCast("key") };

    var held: HeldCatalog = .{ .hold = true, .seen = input_loop_guard.reportCountForTest() };
    try runtime.beginProviderPreparation(alloc, .{
        .intent = .{ .provider = .{ .target = .gateway, .allow_login = false, .origin = .manual } },
        .catalog_provider = held.provider(),
        .models_path = "/models",
        .candidate = candidate,
    });
    // In the catalog request, so the cancel below cannot end it before the join.
    try waitForPreparationTest(&held.entered);
    const running = runtime.provider_preparation.?;
    runtime.provider_preparation = null;
    input_loop_guard.enter();
    running.deinit();
    input_loop_guard.leave();
    try std.testing.expectEqual(held.seen + 1, input_loop_guard.reportCountForTest());

    var quick: HeldCatalog = .{ .hold = false };
    try runtime.beginProviderPreparation(alloc, .{
        .intent = .{ .provider = .{ .target = .gateway, .allow_login = false, .origin = .manual } },
        .catalog_provider = quick.provider(),
        .models_path = "/models",
        .candidate = candidate,
    });
    try waitForPreparationTest(&runtime.provider_preparation.?.done);
    const reports = input_loop_guard.reportCountForTest();
    input_loop_guard.enter();
    const prepared = runtime.takeProviderPreparation().?;
    input_loop_guard.leave();
    prepared.deinit();
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
}

test "the input loop guard reports joining a running source inventory refresh, and not taking one that ended" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const HeldProbe = struct {
        hold: bool,
        seen: u32 = 0,

        fn exists(ctx: ?*anyopaque, _: Allocator, _: credentials.Source) !bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.hold) holdUntilJoinReported(self.seen);
            return false;
        }
    };
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);

    var held: HeldProbe = .{ .hold = true, .seen = input_loop_guard.reportCountForTest() };
    try std.testing.expectEqual(InventoryRefreshStart.started, runtime.beginSourceInventoryRefreshWithDeps(alloc, .{ .provider = .gateway }, .{ .ctx = &held, .probe = HeldProbe.exists }));
    const running = runtime.inventory_refresh_task.?;
    runtime.inventory_refresh_task = null;
    input_loop_guard.enter();
    running.deinit();
    input_loop_guard.leave();
    try std.testing.expectEqual(held.seen + 1, input_loop_guard.reportCountForTest());

    var quick: HeldProbe = .{ .hold = false };
    try std.testing.expectEqual(InventoryRefreshStart.started, runtime.beginSourceInventoryRefreshWithDeps(alloc, .{ .provider = .gateway }, .{ .ctx = &quick, .probe = HeldProbe.exists }));
    try waitForPreparationTest(&runtime.inventory_refresh_task.?.done);
    const reports = input_loop_guard.reportCountForTest();
    input_loop_guard.enter();
    const result = runtime.takeSourceInventoryRefresh();
    input_loop_guard.leave();
    try std.testing.expect(result.? == .ready);
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
}

const PreparationTestCredits = struct {
    entered: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),
    cancelled: std.atomic.Value(bool) = .init(false),
    remaining: ?[]const u8 = null,
    no_token_pass: bool = false,

    fn provider(self: *PreparationTestCredits) gateway_provider.CreditsProvider {
        return .{ .context = self, .fetch_fn = fetch };
    }

    fn fetch(raw: ?*anyopaque, alloc: Allocator, input: gateway_provider.CreditsLookupInput) output_contracts.CreditsSnapshot {
        const self: *PreparationTestCredits = @ptrCast(@alignCast(raw.?));
        self.entered.store(true, .release);
        while (!self.release.load(.acquire)) {
            if (input.cancel_flag) |flag| {
                if (flag.load(.seq_cst)) {
                    self.cancelled.store(true, .release);
                    return .{ .err_message = alloc.dupe(u8, "cancelled") catch null };
                }
            }
            // Yielding is best-effort while the test waits for release or cancel.
            std.Thread.yield() catch {};
        }
        if (self.no_token_pass) return .{ .no_token_pass = true };
        return .{
            .token_pass = .{
                .remaining = if (self.remaining) |value| alloc.dupe(u8, value) catch null else null,
            },
        };
    }
};

test "team preparation fetches credits in parallel with the model catalog" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);

    var catalog: PreparationTestCatalog = .{};
    catalog.release.store(true, .release);
    var credits: PreparationTestCredits = .{ .remaining = "79.92906" };
    credits.release.store(true, .release);

    var candidate: credentials.Credential = .{
        .token = try alloc.dupe(u8, "candidate-token"),
        .source = .fx_login,
        .team_id = try alloc.dupe(u8, "team_tp"),
        .team_slug = try alloc.dupe(u8, "tp-team"),
    };
    defer candidate.deinit(alloc);

    try runtime.beginProviderPreparation(alloc, .{
        .intent = .{ .team = .{ .index = 0, .activate_gateway = false } },
        .catalog_provider = catalog.provider(),
        .credits_provider = credits.provider(),
        .models_path = "/coding-agent/v1/models",
        .candidate = candidate,
    });

    while (true) {
        if (runtime.takeProviderPreparation()) |task| {
            defer task.deinit();
            try std.testing.expect(task.catalog != null and task.catalog.? == .catalog);
            try std.testing.expect(task.credits != null);
            try std.testing.expectEqualStrings("79.92906", task.credits.?.token_pass.?.remaining.?);
            break;
        }
        // Yielding is best-effort while waiting for the worker thread to finish.
        std.Thread.yield() catch {};
    }
}

test "team preparation sends a saved login nowhere while the gateway endpoint is set" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    defer gateway_endpoint.resetForTest();
    gateway_endpoint.setForTest("http://127.0.0.1:8787", "a.key");

    var catalog: PreparationTestCatalog = .{};
    catalog.release.store(true, .release);
    var credits: PreparationTestCredits = .{ .remaining = "79.92906" };
    credits.release.store(true, .release);
    var candidate: credentials.Credential = .{
        .token = try alloc.dupe(u8, "login-token"),
        .source = .fx_login,
        .team_id = try alloc.dupe(u8, "team_tp"),
        .team_slug = try alloc.dupe(u8, "tp-team"),
    };
    defer candidate.deinit(alloc);

    try runtime.beginProviderPreparation(alloc, .{
        .intent = .{ .team = .{ .index = 0, .activate_gateway = false } },
        .catalog_provider = catalog.provider(),
        .credits_provider = credits.provider(),
        .models_path = "/coding-agent/v1/models",
        .candidate = candidate,
    });
    while (true) {
        if (runtime.takeProviderPreparation()) |task| {
            defer task.deinit();
            try std.testing.expectEqual(@as(?anyerror, error.GatewayEndpointInUse), task.failure);
            break;
        }
        // Yielding is best-effort while waiting for the worker thread to finish.
        std.Thread.yield() catch {};
    }
    // Neither the credits lookup nor the catalog request started.
    try std.testing.expect(!credits.entered.load(.acquire));
    try std.testing.expect(!catalog.entered.load(.acquire));
}

test "team preparation cancels a slow credits lookup at its wait budget" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);

    var catalog: PreparationTestCatalog = .{};
    catalog.release.store(true, .release);
    var credits: PreparationTestCredits = .{ .remaining = "79.92906" };

    var candidate: credentials.Credential = .{
        .token = try alloc.dupe(u8, "candidate-token"),
        .source = .fx_login,
        .team_id = try alloc.dupe(u8, "team_slow"),
        .team_slug = try alloc.dupe(u8, "slow-team"),
    };
    defer candidate.deinit(alloc);

    try runtime.beginProviderPreparation(alloc, .{
        .intent = .{ .team = .{ .index = 0, .activate_gateway = false } },
        .catalog_provider = catalog.provider(),
        .credits_provider = credits.provider(),
        .team_credits_wait_ms = 25,
        .models_path = "/coding-agent/v1/models",
        .candidate = candidate,
    });

    while (true) {
        if (runtime.takeProviderPreparation()) |task| {
            defer task.deinit();
            try std.testing.expect(task.catalog != null and task.catalog.? == .catalog);
            try std.testing.expect(task.credits == null);
            try std.testing.expect(credits.cancelled.load(.acquire));
            break;
        }
        // Yielding is best-effort while waiting for the worker thread to finish.
        std.Thread.yield() catch {};
    }
}

test "google api key save stores off the event loop without gateway validation" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    var fixture: ApiKeySaveFixture = .{ .validation = .refused };

    runtime.openGoogleApiKeyPickerInline(alloc);
    try std.testing.expectEqual(ApiKeyTarget.google, runtime.pickerView().api_key_target);
    for ("AIza-google-worker-test") |byte| _ = try runtime.appendApiKeyByte(alloc, byte);

    try std.testing.expectEqual(ApiKeySaveStart.started, runtime.beginApiKeySaveWithDeps(alloc, .{
        .ctx = @ptrCast(&fixture),
        .target = .google,
        .validator = fixture.validator(),
        .store_gemini = ApiKeySaveFixture.store,
        .loader = ApiKeySaveFixture.load,
    }));
    try std.testing.expectEqual(@as(usize, 0), runtime.api_key_input.capacity);
    try std.testing.expect(!runtime.apiKeyEntryActive());

    const result = while (true) {
        if (runtime.takeApiKeySaveResult(alloc, null)) |value| break value;
    };
    try std.testing.expectEqual(ApiKeySaveResult{ .gemini_saved = .{ .changed = true } }, result);
    try std.testing.expectEqual(@as(usize, 0), fixture.validate_calls);
    try std.testing.expectEqual(@as(usize, 1), fixture.store_calls);
    try std.testing.expectEqual(credentials.Source.gemini_api_key, runtime.credentialSource().?);
}

test "google api key save failure keeps any earlier active credential" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    var existing = try makeTestCredential(alloc, "AIza-earlier-key", .gemini_api_key, null, null);
    defer existing.deinit(alloc);
    _ = runtime.adoptCredential(alloc, &existing);

    var fixture: ApiKeySaveFixture = .{ .fail_store = true };
    runtime.openGoogleApiKeyPickerFromRoot(alloc);
    for ("AIza-replacement-fail") |byte| _ = try runtime.appendApiKeyByte(alloc, byte);
    try std.testing.expectEqual(ApiKeySaveStart.started, runtime.beginApiKeySaveWithDeps(alloc, .{
        .ctx = @ptrCast(&fixture),
        .target = .google,
        .store_gemini = ApiKeySaveFixture.store,
        .loader = ApiKeySaveFixture.load,
    }));

    const result = while (true) {
        if (runtime.takeApiKeySaveResult(alloc, null)) |value| break value;
    };
    try std.testing.expectEqual(ApiKeySaveResult.gemini_store_failed, result);
    try std.testing.expectEqual(credentials.Source.gemini_api_key, runtime.credentialSource().?);
    try std.testing.expectEqualStrings("AIza-earlier-key", runtime.apiKey().?);
}

test "google api key cancel pops back to Connections when opened from setup" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    runtime.openPicker(alloc);
    runtime.openGoogleApiKeyPickerFromRoot(alloc);
    for ("AIza-cancel") |byte| _ = try runtime.appendApiKeyByte(alloc, byte);

    try std.testing.expect(runtime.popPickerStage(alloc));
    const view = runtime.pickerView();
    try std.testing.expect(view.active);
    try std.testing.expectEqual(PickerStage.connections, view.stage);
    try std.testing.expect((Choice{ .action = .gemini_api_key }).eql(view.selected_choice.?));
    try std.testing.expectEqual(@as(usize, 0), view.api_key_mask_count);
}

test "reconcileAfterGoogleLogout clears active gemini_api_key credential" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    var cred = try makeTestCredential(alloc, "AIza-active", .gemini_api_key, null, null);
    defer cred.deinit(alloc);
    _ = runtime.adoptCredential(alloc, &cred);
    try std.testing.expectEqual(credentials.Source.gemini_api_key, runtime.credentialSource().?);

    const changed = try runtime.reconcileAfterGoogleLogout(alloc);
    try std.testing.expect(changed);
    try std.testing.expect(runtime.credentialSource() == null);
}

test "auth provider stage lists Vercel, Google, Codex, then Grok" {
    var picker: Runtime = .{};
    var view = picker.pickerView();
    view.stage = .provider;
    const expected = [_]model_provider.ProviderId{ .gateway, .google, .codex, .grok };
    try std.testing.expectEqual(expected.len, view.choiceCount());
    for (expected, 0..) |id, index| {
        try std.testing.expect((Choice{ .provider = id }).eql(view.choiceAt(index).?));
    }
}

test "the start retry hands its dropped sign-out count to the main thread once" {
    // Never started: the worker would retry the real profile's sign-outs.
    var task: KeptSignOutRetryTask = .{ .transport = undefined };
    try std.testing.expectEqual(@as(u32, 0), task.takeDropped());
    task.dropped.store(3, .release);
    try std.testing.expectEqual(@as(u32, 3), task.takeDropped());
    try std.testing.expectEqual(@as(u32, 0), task.takeDropped());
}

fn apiKeySaveResultForTest(outcome: ApiKeySaveOutcome) ApiKeySaveResult {
    return switch (outcome) {
        .loaded => .{ .saved = .{ .changed = true } },
        .gateway_refused => .gateway_refused,
        .gateway_unavailable => |cause| .{ .gateway_unavailable = cause },
        .store_unsupported_for_keychain => .store_unsupported_for_keychain,
        .store_failed => .store_failed,
        .reload_failed => .reload_failed,
        .saved_while_endpoint_set => .saved_while_endpoint_set,
        .gemini_loaded => .{ .gemini_saved = .{ .changed = true } },
        .gemini_store_unsupported_for_keychain => .gemini_store_unsupported_for_keychain,
        .gemini_store_failed => .gemini_store_failed,
        .gemini_reload_failed => .gemini_reload_failed,
    };
}

test "performApiKeySave for gateway stores and reloads .stored_key when FX_DISABLE_KEYCHAIN=1" {
    const native_secret_store = @import("../hosts/native_secret_store.zig");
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

    var runtime: Runtime = .{ .secret_store = native_secret_store.provider };
    defer runtime.deinit(alloc);
    var fixture: ApiKeySaveFixture = .{ .validation = .accepted };
    const sentinel = "fxsentinel-k1-tui-save";

    var outcome = performApiKeySave(alloc, sentinel, .{
        .ctx = @ptrCast(&runtime),
        .target = .gateway,
        .validator = fixture.validator(),
        .store = storeRuntimeSecret,
        .loader = loadRuntimeCredentialSource,
    });
    defer outcome.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), fixture.validate_calls);
    switch (outcome) {
        .loaded => |credential| {
            try std.testing.expectEqual(credentials.Source.stored_key, credential.source);
            try std.testing.expectEqualStrings(sentinel, credential.token);
        },
        else => return error.TestExpectedLoadedStoredKey,
    }
    const stat = try tmp.dir.statFile(std.testing.io, ".fx/" ++ profile_paths.api_key_file_name, .{});
    try std.testing.expectEqual(@as(u32, 0o600), stat.permissions.toMode() & 0o777);
}

test "a stored key file the profile store refuses is named with its own fix, on every surface" {
    if (native_keychain.mayUseKeychain()) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(home);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("FX_DISABLE_KEYCHAIN", "1");
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    var fx_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(tmp.dir, ".fx");
    defer fx_dir.close();
    try fx_dir.dir.writeFile(io_mod.getIo(), .{ .sub_path = profile_paths.api_key_file_name, .data = "fxsentinel-f5001-status", .flags = .{ .permissions = .fromMode(0o644) } });

    const unreadable = StatusSnapshot{ .stored_key_status = .unavailable };
    const selected = StatusSnapshot{ .stored_key_status = .unavailable, .required_source = .stored_key };
    const cli = (try unreadable.missingHelpFor(alloc, .cli)).?;
    defer alloc.free(cli);
    try std.testing.expectEqualStrings("fx could not read the stored API key: ~/.fx/api-key is open to other users, so fx does not read it. Run `chmod 600 ~/.fx/api-key`, then try again. Set FX_TRACE_LOG for the failing step, or set AI_GATEWAY_API_KEY.", cli);
    const picked = (try selected.missingHelpFor(alloc, .interactive)).?;
    defer alloc.free(picked);
    try std.testing.expect(std.mem.startsWith(u8, picked, "The selected stored API key could not be read: ~/.fx/api-key is open to other users"));
    const doctor = try selected.formatDoctorDetail(alloc);
    defer alloc.free(doctor);
    try std.testing.expect(std.mem.find(u8, doctor, "chmod 600 ~/.fx/api-key") != null);
    for ([_][]const u8{ cli, picked, doctor }) |text| try std.testing.expect(std.mem.find(u8, text, "fxsentinel") == null);

    // With FX_HOME outside the home folder, the text names the real place.
    var moved_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer moved_tmp.cleanup();
    const moved_parent = try io_mod.dirRealpathAlloc(alloc, moved_tmp.dir, "");
    defer alloc.free(moved_parent);
    const moved = try std.Io.Dir.path.join(alloc, &.{ moved_parent, "fx-profile" });
    defer alloc.free(moved);
    try profile_paths.useFxHome(moved, home);
    defer profile_paths.resetFxHomeForTest();
    var moved_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(moved_tmp.dir, "fx-profile");
    defer moved_dir.close();
    try moved_dir.dir.writeFile(io_mod.getIo(), .{ .sub_path = profile_paths.api_key_file_name, .data = "fxsentinel-f5001-moved", .flags = .{ .permissions = .fromMode(0o600) } });
    try std.Io.Dir.hardLink(moved_dir.dir, profile_paths.api_key_file_name, moved_tmp.dir, "second-link", io_mod.getIo(), .{});
    const moved_text = (try unreadable.missingHelpFor(alloc, .cli)).?;
    defer alloc.free(moved_text);
    const moved_key = try std.Io.Dir.path.join(alloc, &.{ moved, profile_paths.api_key_file_name });
    defer alloc.free(moved_key);
    try std.testing.expect(std.mem.find(u8, moved_text, moved_key) != null);
    try std.testing.expect(std.mem.find(u8, moved_text, "Remove the other link") != null);
    try std.testing.expect(std.mem.find(u8, moved_text, "~/.fx") == null);
}

test "a Gemini key file the profile store refuses is named with its fix in the status" {
    if (native_keychain.mayUseKeychain()) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(home);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("FX_DISABLE_KEYCHAIN", "1");
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    var fx_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(tmp.dir, ".fx");
    defer fx_dir.close();
    try fx_dir.dir.symLink(io_mod.getIo(), "/nowhere/fxsentinel-f5001-gemini", profile_paths.gemini_api_key_file_name, .{});

    const status = StatusSnapshot{ .failure = .{ .source = .gemini_api_key, .reason = .invalid_storage } };
    const help = (try status.missingHelpFor(alloc, .cli)).?;
    defer alloc.free(help);
    try std.testing.expectEqualStrings("fx could not read the saved Gemini API key: ~/.fx/gemini-api-key is not a plain file, so fx does not read it. Replace it with the real file, then try again.", help);
}

test "performApiKeySave maps StoredKeyUnsupportedForKeychain for gateway and google and wipes the key" {
    const sentinel = "fxsentinel-k4-keychain-unsupported-secret";
    inline for (.{
        .{ .target = ApiKeyTarget.gateway, .expected = ApiKeySaveResult.store_unsupported_for_keychain },
        .{ .target = ApiKeyTarget.google, .expected = ApiKeySaveResult.gemini_store_unsupported_for_keychain },
    }) |case| {
        var backing: [16384]u8 = @splat(0xa5);
        var fixed = std.heap.FixedBufferAllocator.init(&backing);
        const alloc = fixed.allocator();
        var runtime: Runtime = .{};
        defer runtime.deinit(alloc);
        var fixture: ApiKeySaveFixture = .{ .unsupported_for_keychain = true };
        try enterTestApiKey(&runtime, alloc, sentinel);

        var outcome = performApiKeySave(alloc, runtime.api_key_input.items, .{
            .ctx = @ptrCast(&fixture),
            .target = case.target,
            .validator = fixture.validator(),
            .store = ApiKeySaveFixture.store,
            .store_gemini = ApiKeySaveFixture.store,
            .loader = ApiKeySaveFixture.load,
        });
        defer outcome.deinit(alloc);
        runtime.exitApiKeyStage(alloc, .saved);

        try std.testing.expectEqual(case.expected, apiKeySaveResultForTest(outcome));
        try std.testing.expectEqual(@as(usize, 1), fixture.store_calls);
        try std.testing.expectEqual(@as(usize, 0), fixture.load_calls);
        try expectApiKeyAllocationCleared(&runtime, &backing, sentinel);
    }
}

test "a gateway endpoint failure keeps its cause and says its own fix" {
    const failure = classifyCredentialFailure(credentials.gateway_endpoint_source, error.GatewayEndpointKeyFileInsecure);
    try std.testing.expectEqual(@as(?gateway_endpoint.LoadError, error.GatewayEndpointKeyFileInsecure), failure.cause);
    try std.testing.expect(!failure.retryable());
    try std.testing.expect(!failure.requiresSignIn());
    const text = gateway_endpoint.failureText(error.GatewayEndpointKeyFileInsecure).?;
    try std.testing.expectEqualStrings(text, preparationFailureNotice(preparationError(failure).?).?);
    const snapshot: StatusSnapshot = .{ .failure = failure };
    try std.testing.expectEqualStrings(text, snapshot.missingHelp(.cli).?);
}

test "the gateway endpoint key is read again from its file after a refusal, and only a reload or a stored read reads it" {
    if (comptime !@import("../gateway_endpoint/key_file.zig").supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    // Opened for iteration, so that setPermissions can change its mode on
    // Linux, where a path-only handle cannot.
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.setPermissions(std.testing.io, .fromMode(0o700));
    try tmp.dir.createDirPath(io_mod.getIo(), ".fx");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("HOME", home);
    try env_map.put("FX_DISABLE_KEYCHAIN", "1");
    io_mod.setEnvironMap(&env_map);
    defer io_mod.resetEnvironForTest();
    const writeKey = struct {
        fn run(dir: std.Io.Dir, key: []const u8) !void {
            const file = try dir.createFile(io_mod.getIo(), ".fx/a.key", .{ .permissions = std.Io.File.Permissions.fromMode(0o600) });
            defer file.close(io_mod.getIo());
            try file.writeStreamingAll(io_mod.getIo(), key);
        }
    }.run;
    try writeKey(tmp.dir, "vck_first\n");
    const source = credentials.gateway_endpoint_source;
    const transport = oauth_transport.unavailable_provider;

    // Without the setting, an API key is never read again.
    try std.testing.expect(!credentials.sourceRenewsAfterRejection(source));
    try std.testing.expect(try refreshCredentialForAccount(transport, alloc, source, .reload, null, "vck_first") == null);

    defer gateway_endpoint.resetForTest();
    gateway_endpoint.setForTest("http://127.0.0.1:8787", "a.key");
    try std.testing.expect(credentials.sourceRenewsAfterRejection(source));
    try std.testing.expect(!credentials.sourceRefreshable(source));
    // Nothing is read before a refusal, and nothing can make a new key.
    try std.testing.expect(try refreshCredentialForAccount(transport, alloc, source, .if_needed, null, null) == null);
    try std.testing.expect(try refreshCredentialForAccount(transport, alloc, source, .force, null, "vck_first") == null);
    // A stored read of the key the gateway refused is no replacement.
    try std.testing.expect(try refreshCredentialForAccount(transport, alloc, source, .stored, null, "vck_first") == null);

    try writeKey(tmp.dir, "vck_second\n");
    var reloaded = (try refreshCredentialForAccount(transport, alloc, source, .reload, null, null)).?;
    defer reloaded.deinit(alloc);
    try std.testing.expectEqualStrings("vck_second", reloaded.token);
    try std.testing.expectEqual(source, reloaded.source);
    var stored = (try refreshCredentialForAccount(transport, alloc, source, .stored, null, "vck_first")).?;
    defer stored.deinit(alloc);
    try std.testing.expectEqualStrings("vck_second", stored.token);

    // A key file that can no longer be used fails the read; nothing stands in.
    try tmp.dir.setFilePermissions(io_mod.getIo(), ".fx/a.key", .fromMode(0o644), .{});
    try std.testing.expectError(error.GatewayEndpointKeyFileInsecure, refreshCredentialForAccount(transport, alloc, source, .reload, null, null));
}

test "choosing another Gateway sign-in while the gateway endpoint is set keeps the endpoint key and does not fail" {
    if (comptime !@import("../gateway_endpoint/key_file.zig").supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    // Opened for iteration, so that setPermissions can change its mode on
    // Linux, where a path-only handle cannot.
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.setPermissions(std.testing.io, .fromMode(0o700));
    try tmp.dir.createDirPath(io_mod.getIo(), ".fx");
    {
        const file = try tmp.dir.createFile(io_mod.getIo(), ".fx/a.key", .{ .permissions = std.Io.File.Permissions.fromMode(0o600) });
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "vck_endpoint\n");
    }
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("HOME", home);
    try env_map.put("FX_DISABLE_KEYCHAIN", "1");
    io_mod.setEnvironMap(&env_map);
    defer io_mod.resetEnvironForTest();
    defer gateway_endpoint.resetForTest();
    gateway_endpoint.setForTest("http://127.0.0.1:8787", "a.key");

    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    try std.testing.expect((try runtime.selectSource(alloc, credentials.gateway_endpoint_source)).?);
    for ([_]credentials.Source{ .fx_login, .stored_key, .vercel_oidc_token }) |other| {
        try std.testing.expect(try runtime.selectSource(alloc, other) == null);
        try std.testing.expectEqual(credentials.gateway_endpoint_source, runtime.credentialSource().?);
        try std.testing.expectEqualStrings("vck_endpoint", runtime.apiKey().?);
    }
}

test "an older fx's change to the shared fx login waits for the person to confirm their account" {
    const failure = classifyCredentialFailure(.fx_login, error.OldFxLoginChanged);
    try std.testing.expect(failure.older_fx_changed_login);
    try std.testing.expect(failure.requiresSignIn());
    try std.testing.expect(!failure.retryable());
    try std.testing.expect(!classifyCredentialFailure(.fx_login, error.InvalidGrant).older_fx_changed_login);
}

test "an issuer outage during an fx login account check is a failure to retry, not a sign-in" {
    const failure = classifyCredentialFailure(.fx_login, error.UserInfoUnavailable);
    try std.testing.expectEqual(CredentialFailureReason.temporary_unavailable, failure.reason);
    try std.testing.expect(failure.retryable());
    try std.testing.expect(!failure.older_fx_changed_login);
    try std.testing.expect(failure.account_check_unavailable);
    try std.testing.expect(!classifyCredentialFailure(.fx_login, error.ConnectionRefused).account_check_unavailable);
    // `fx ask` and ACP show the check's own text, through the same error.
    const prepared = preparationError(failure).?;
    try std.testing.expectEqual(error.FxLoginAccountCheckUnavailable, prepared);
    try std.testing.expectEqualStrings(credentials.account_check_unavailable_cli_message, preparationFailureNotice(prepared).?);
    const again = classifyCredentialFailure(.fx_login, prepared);
    try std.testing.expectEqual(CredentialFailureReason.temporary_unavailable, again.reason);
    try std.testing.expect(again.account_check_unavailable);
}

test "FxLoginVerificationRequired classifies as verification_required, neither retryable nor sign-in" {
    const failure = classifyCredentialFailure(.fx_login, error.FxLoginVerificationRequired);
    try std.testing.expectEqual(CredentialFailureReason.verification_required, failure.reason);
    try std.testing.expect(!failure.retryable());
    try std.testing.expect(!failure.requiresSignIn());
    const prepared = preparationError(failure).?;
    try std.testing.expectEqual(error.FxLoginVerificationRequired, prepared);
    try std.testing.expectEqualStrings(credentials.fx_login_verification_required_message, preparationFailureNotice(prepared).?);
}

test "selectForProvider honors explicit preferred source when current source differs" {
    const alloc = std.testing.allocator;
    var fixture: ApiKeySaveFixture = .{};
    var runtime: Runtime = .{ .secret_store = fixture.secretStore() };
    defer runtime.deinit(alloc);

    var login = try makeTestCredential(alloc, "login-token", .fx_login, "team_1", null);
    defer login.deinit(alloc);
    _ = runtime.adoptCredential(alloc, &login);

    try std.testing.expectEqual(ProviderCredentialSelection.selected, try runtime.selectForProvider(alloc, .gateway, .stored_key));
    try std.testing.expectEqual(credentials.Source.stored_key, runtime.credentialSource().?);
    try std.testing.expectEqualStrings("loaded-key", runtime.selected_credential.?.token);
    try std.testing.expectEqual(@as(usize, 1), fixture.load_calls);
}

test "refreshSelectedCredentialIfNeeded enforces expected_account_id and expected_team" {
    const alloc = std.testing.allocator;
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();

    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    var selected = try makeTestCredential(alloc, "tok-1", .fx_login, "team_1", "team-one");
    defer selected.deinit(alloc);
    selected.account_id = try alloc.dupe(u8, "acct_test_1");
    selected.refresh_after_ms = stored_login_testing.far_future_ms;
    _ = runtime.adoptCredential(alloc, &selected);

    // Store a credential for a different account on the same route binding.
    const other_account: oauth_session.Session = .{
        .issuer = @constCast("https://vercel.com"),
        .client_id = @constCast("client"),
        .access_token = @constCast("tok-other"),
        .refresh_token = @constCast("refresh-other"),
        .expires_at_ms = stored_login_testing.far_future_ms,
        .scope = @constCast(oauth.default_scope),
        .token_type = @constCast("Bearer"),
        .team_id = @constCast("team_1"),
        .team_slug = @constCast("team-one"),
        .account_id = @constCast("acct_test_2"),
    };
    try oauth_session.saveNewSessionWith(alloc, other_account, runtime.routeBinding());
    try std.testing.expectError(error.FxLoginAccountChanged, runtime.refreshSelectedCredentialIfNeeded(alloc));
    try std.testing.expectEqualStrings("tok-1", runtime.selected_credential.?.token);

    // Same account, different team -> CredentialAuthorityChanged.
    const other_team: oauth_session.Session = .{
        .issuer = @constCast("https://vercel.com"),
        .client_id = @constCast("client"),
        .access_token = @constCast("tok-team-2"),
        .refresh_token = @constCast("refresh-team-2"),
        .expires_at_ms = stored_login_testing.far_future_ms,
        .scope = @constCast(oauth.default_scope),
        .token_type = @constCast("Bearer"),
        .team_id = @constCast("team_2"),
        .team_slug = @constCast("team-two"),
        .account_id = @constCast("acct_test_1"),
    };
    try oauth_session.saveNewSessionWith(alloc, other_team, runtime.routeBinding());
    try std.testing.expectError(error.CredentialAuthorityChanged, runtime.refreshSelectedCredentialIfNeeded(alloc));
    try std.testing.expectEqualStrings("tok-1", runtime.selected_credential.?.token);

    // Matching account and team updates the selected token.
    const matching: oauth_session.Session = .{
        .issuer = @constCast("https://vercel.com"),
        .client_id = @constCast("client"),
        .access_token = @constCast("tok-refreshed"),
        .refresh_token = @constCast("refresh-1"),
        .expires_at_ms = stored_login_testing.far_future_ms,
        .scope = @constCast(oauth.default_scope),
        .token_type = @constCast("Bearer"),
        .team_id = @constCast("team_1"),
        .team_slug = @constCast("team-one"),
        .account_id = @constCast("acct_test_1"),
    };
    try oauth_session.saveNewSessionWith(alloc, matching, runtime.routeBinding());
    try std.testing.expectEqual(auth_transition.CredentialChange.secret_only, try runtime.refreshSelectedCredentialIfNeeded(alloc));
    try std.testing.expectEqualStrings("tok-refreshed", runtime.selected_credential.?.token);
}

test "vaultEpoch bumps on adopt and clear and host-managed token slot tracks active credential" {
    const alloc = std.testing.allocator;
    defer secret.clearActiveHostManagedToken();
    secret.clearActiveHostManagedToken();

    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    const epoch0 = runtime.vaultEpoch();

    var host_cred = try makeTestCredential(alloc, "host-secret-token", .host_managed, null, null);
    defer host_cred.deinit(alloc);
    _ = runtime.adoptCredential(alloc, &host_cred);
    const epoch1 = runtime.vaultEpoch();
    try std.testing.expect(epoch1 > epoch0);
    const copied = (try secret.copyActiveHostManagedToken(alloc)) orelse return error.TestUnexpectedResult;
    defer secret.zeroAndFree(alloc, copied);
    try std.testing.expectEqualStrings("host-secret-token", copied);

    runtime.clearCredential(alloc);
    const epoch2 = runtime.vaultEpoch();
    try std.testing.expect(epoch2 > epoch1);
    try std.testing.expectEqual(@as(?[]u8, null), try secret.copyActiveHostManagedToken(alloc));
}

test "two Runtime instances isolate their routeBinding across saved fx logins" {
    const alloc = std.testing.allocator;
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();

    var runtime_a: Runtime = .{};
    defer runtime_a.deinit(alloc);
    var runtime_b: Runtime = .{};
    defer runtime_b.deinit(alloc);

    const session_a: oauth_session.Session = .{
        .issuer = @constCast("https://vercel.com"),
        .client_id = @constCast("client"),
        .access_token = @constCast("token-a"),
        .refresh_token = @constCast("refresh-a"),
        .expires_at_ms = stored_login_testing.far_future_ms,
        .scope = @constCast(oauth.default_scope),
        .token_type = @constCast("Bearer"),
        .team_id = @constCast("team_1"),
        .team_slug = @constCast("team-one"),
        .account_id = @constCast("acct_test_1"),
    };
    const session_b: oauth_session.Session = .{
        .issuer = @constCast("https://vercel.com"),
        .client_id = @constCast("client"),
        .access_token = @constCast("token-b"),
        .refresh_token = @constCast("refresh-b"),
        .expires_at_ms = stored_login_testing.far_future_ms,
        .scope = @constCast(oauth.default_scope),
        .token_type = @constCast("Bearer"),
        .team_id = @constCast("team_2"),
        .team_slug = @constCast("team-two"),
        .account_id = @constCast("acct_test_2"),
    };
    try oauth_session.saveNewSessionWith(alloc, session_a, runtime_a.routeBinding());
    try oauth_session.saveNewSessionWith(alloc, session_b, runtime_b.routeBinding());

    try std.testing.expectEqual(@as(?bool, true), try runtime_a.selectSource(alloc, .fx_login));
    try std.testing.expectEqual(@as(?bool, true), try runtime_b.selectSource(alloc, .fx_login));
    try std.testing.expectEqualStrings("token-a", runtime_a.selected_credential.?.token);
    try std.testing.expectEqualStrings("token-b", runtime_b.selected_credential.?.token);
    try std.testing.expectEqualStrings("acct_test_1", runtime_a.accountId().?);
    try std.testing.expectEqualStrings("acct_test_2", runtime_b.accountId().?);
}

test "accountChangedError distinguishes Grok, fx login, Google, and ChatGPT" {
    try std.testing.expectEqual(@as(anyerror, error.GrokAccountChanged), accountChangedError(.grok_subscription));
    try std.testing.expectEqual(@as(anyerror, error.FxLoginAccountChanged), accountChangedError(.fx_login));
    try std.testing.expectEqual(@as(anyerror, error.GoogleAccountChanged), accountChangedError(.google_subscription));
    try std.testing.expectEqual(@as(anyerror, error.ChatGptAccountChanged), accountChangedError(.chatgpt_subscription));
}

test "dropTeamSignIn keeps team_sign_in attached with cancel_requested while saving" {
    const alloc = std.testing.allocator;
    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);

    const target: login_flow.Team = .{
        .id = @constCast("team_sso"),
        .slug = @constCast("sso"),
        .name = @constCast("SSO"),
    };
    runtime.team_sign_in = try TeamSignInRequest.init(alloc, target, &.{});
    runtime.sign_in_flow.state = .saving;
    defer runtime.sign_in_flow.state = .idle;

    runtime.dropTeamSignIn(alloc, runtime.cancelSignInOutcome(alloc));
    try std.testing.expect(runtime.team_sign_in != null);
    try std.testing.expect(runtime.team_sign_in.?.cancel_requested);

    // Once settled, takeTeamSignIn delivers the preserved request and clears it.
    runtime.sign_in_flow.state = .idle;
    var taken = runtime.takeTeamSignIn() orelse return error.TestUnexpectedResult;
    defer taken.deinit(alloc);
    try std.testing.expectEqualStrings("team_sso", taken.target.id);
    try std.testing.expect(taken.cancel_requested);
    try std.testing.expect(runtime.team_sign_in == null);
}

test "StartupCredentialTask stays valid when Runtime moves by value before takeStartupCredentialLoad" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const GateSecretStore = struct {
        started: std.atomic.Value(bool) = .init(false),
        release: std.atomic.Value(bool) = .init(false),

        fn secretStore(self: *@This()) host.SecretStore {
            var store = host.unavailable_secret_store;
            store.context = self;
            store.load_fn = load;
            return store;
        }

        fn load(raw: ?*anyopaque, _: Allocator) host.SecretStoreLoadError!?[]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.started.store(true, .release);
            while (!self.release.load(.acquire)) std.Thread.yield() catch {};
            return null;
        }
    };

    const alloc = std.testing.allocator;
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();

    const request: StartupCredentialRequest = .{ .provider = .gateway, .preferred = .stored_key };

    {
        var gate: GateSecretStore = .{};
        var moved: Runtime = blk: {
            var initial: Runtime = .{ .secret_store = gate.secretStore() };
            errdefer {
                gate.release.store(true, .release);
                initial.deinit(alloc);
            }
            try std.testing.expect(initial.beginStartupCredentialLoad(request));
            try waitForPreparationTest(&gate.started);
            const copy = initial;
            initial = .{};
            break :blk copy;
        };
        defer moved.deinit(alloc);
        defer gate.release.store(true, .release);

        gate.release.store(true, .release);
        try waitForPreparationTest(&moved.startup_credential_task.?.done);
        var outcome = moved.takeStartupCredentialLoad() orelse return error.TestUnexpectedResult;
        defer outcome.deinit();
        try std.testing.expect(!moved.startupCredentialPending());
    }

    {
        var gate: GateSecretStore = .{};
        var moved: Runtime = blk: {
            var initial: Runtime = .{ .secret_store = gate.secretStore() };
            errdefer {
                gate.release.store(true, .release);
                initial.deinit(alloc);
            }
            try std.testing.expect(initial.beginStartupCredentialLoad(request));
            try waitForPreparationTest(&gate.started);
            const copy = initial;
            initial = .{};
            break :blk copy;
        };
        gate.release.store(true, .release);
        moved.deinit(alloc);
    }
}

test "refreshCredentialForRoute accepts expected_team matching team_slug when team_id differs" {
    const alloc = std.testing.allocator;
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();

    var binding: oauth_session.RouteBinding = .init();
    const session: oauth_session.Session = .{
        .issuer = @constCast("https://vercel.com"),
        .client_id = @constCast("client"),
        .access_token = @constCast("tok-slug"),
        .refresh_token = @constCast("refresh-slug"),
        .expires_at_ms = stored_login_testing.far_future_ms,
        .scope = @constCast(oauth.default_scope),
        .token_type = @constCast("Bearer"),
        .team_id = @constCast("team_1"),
        .team_slug = @constCast("team-one"),
        .account_id = @constCast("acct_test_1"),
    };
    try oauth_session.saveNewSessionWith(alloc, session, &binding);

    var by_slug = (try refreshCredentialForRoute(
        oauth_transport.unavailable_provider,
        alloc,
        .fx_login,
        .stored,
        "acct_test_1",
        "team-one",
        null,
        &binding,
    )) orelse return error.TestUnexpectedResult;
    defer by_slug.deinit(alloc);
    try std.testing.expectEqualStrings("tok-slug", by_slug.token);

    var by_id = (try refreshCredentialForRoute(
        oauth_transport.unavailable_provider,
        alloc,
        .fx_login,
        .stored,
        "acct_test_1",
        "team_1",
        null,
        &binding,
    )) orelse return error.TestUnexpectedResult;
    defer by_id.deinit(alloc);
    try std.testing.expectEqualStrings("tok-slug", by_id.token);

    try std.testing.expectError(
        error.CredentialAuthorityChanged,
        refreshCredentialForRoute(
            oauth_transport.unavailable_provider,
            alloc,
            .fx_login,
            .stored,
            "acct_test_1",
            "team-two",
            null,
            &binding,
        ),
    );
}

test "refreshCredentialForRoute rejects mismatched team before rotating and rotates matching team" {
    const alloc = std.testing.allocator;
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();

    var binding: oauth_session.RouteBinding = .init();
    const session: oauth_session.Session = .{
        .issuer = @constCast("https://vercel.com"),
        .client_id = @constCast("client"),
        .access_token = @constCast("tok_a1"),
        .refresh_token = @constCast("rt_a1"),
        .expires_at_ms = stored_login_testing.far_future_ms,
        .scope = @constCast(oauth.default_scope),
        .token_type = @constCast("Bearer"),
        .team_id = @constCast("team1"),
        .account_id = @constCast("acctA"),
    };
    try oauth_session.saveNewSessionWith(alloc, session, &binding);

    const Issuer = struct {
        requests: usize = 0,
        token_calls: usize = 0,

        fn provider(self: *@This()) oauth_transport.Provider {
            return .{ .context = self, .execute_fn = execute };
        }

        fn execute(raw: ?*anyopaque, req_alloc: Allocator, request: oauth_transport.Request) !oauth_transport.Response {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.requests += 1;
            if (request.method == .get and std.mem.endsWith(u8, request.url, "/.well-known/openid-configuration")) {
                return .{
                    .disposition = .accepted,
                    .status = 200,
                    .body = try req_alloc.dupe(
                        u8,
                        "{\"issuer\":\"https://vercel.com\",\"device_authorization_endpoint\":\"https://vercel.com/oauth/device\",\"token_endpoint\":\"https://vercel.com/oauth/token\"}",
                    ),
                };
            }
            if (request.method == .post_form and std.mem.endsWith(u8, request.url, "/oauth/token")) {
                self.token_calls += 1;
                return .{
                    .disposition = .accepted,
                    .status = 200,
                    .body = try req_alloc.dupe(
                        u8,
                        "{\"access_token\":\"tok_a2\",\"refresh_token\":\"rt_a2\",\"expires_in\":3600,\"scope\":\"openid offline_access\",\"token_type\":\"Bearer\"}",
                    ),
                };
            }
            return error.UnexpectedOAuthRequest;
        }
    };

    var issuer: Issuer = .{};
    sign_in_trace.reset();
    defer sign_in_trace.reset();

    // Tamper the entry's team_id to team2 while the route expects team1.
    try home.tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".fx/logins/acctA.team1.json",
        .data = "{\"version\":2,\"account_id\":\"acctA\",\"team_id\":\"team2\",\"credential\":\"acctA\"}\n",
        .flags = .{ .permissions = .fromMode(0o600) },
    });
    try std.testing.expectError(
        error.CredentialAuthorityChanged,
        refreshCredentialForRoute(issuer.provider(), alloc, .fx_login, .force, "acctA", "team1", "tok_a1", &binding),
    );
    try std.testing.expectEqual(@as(usize, 0), issuer.requests);
    try std.testing.expectEqual(@as(usize, 0), issuer.token_calls);
    try std.testing.expectError(error.FileNotFound, home.tmp.dir.statFile(std.testing.io, ".fx/logins/acctA.team2.json", .{}));
    {
        var cred_file = try home.tmp.dir.openFile(io_mod.getIo(), ".fx/credentials/acctA.json", .{});
        defer cred_file.close(io_mod.getIo());
        const cred_bytes = try io_mod.readFileToEnd(alloc, &cred_file, 64 * 1024);
        defer alloc.free(cred_bytes);
        try std.testing.expect(std.mem.find(u8, cred_bytes, "\"access_token\":\"tok_a1\"") != null);
        try std.testing.expect(std.mem.find(u8, cred_bytes, "\"refresh_token\":\"rt_a1\"") != null);
    }
    {
        var events: [sign_in_trace.ring_capacity]sign_in_trace.Event = undefined;
        const count = sign_in_trace.snapshot(&events);
        var saw_team_changed = false;
        for (events[0..count]) |event| {
            if (event.kind == .refresh and event.failed and std.mem.find(u8, event.detail(), "outcome=team_changed step=account") != null) {
                saw_team_changed = true;
            }
        }
        try std.testing.expect(saw_team_changed);
    }

    // Missing team metadata on the entry is also rejected without calling the issuer.
    try home.tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".fx/logins/acctA.team1.json",
        .data = "{\"version\":2,\"account_id\":\"acctA\",\"credential\":\"acctA\"}\n",
        .flags = .{ .permissions = .fromMode(0o600) },
    });
    try std.testing.expectError(
        error.CredentialAuthorityChanged,
        refreshCredentialForRoute(issuer.provider(), alloc, .fx_login, .force, "acctA", "team1", "tok_a1", &binding),
    );
    try std.testing.expectEqual(@as(usize, 0), issuer.requests);
    try std.testing.expectEqual(@as(usize, 0), issuer.token_calls);

    // Matching team still rotates when the current access token was rejected.
    try home.tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".fx/logins/acctA.team1.json",
        .data = "{\"version\":2,\"account_id\":\"acctA\",\"team_id\":\"team1\",\"credential\":\"acctA\"}\n",
        .flags = .{ .permissions = .fromMode(0o600) },
    });
    var refreshed = (try refreshCredentialForRoute(issuer.provider(), alloc, .fx_login, .force, "acctA", "team1", "tok_a1", &binding)) orelse return error.TestUnexpectedResult;
    defer refreshed.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), issuer.token_calls);
    try std.testing.expectEqualStrings("tok_a2", refreshed.token);
}

test "fallbackTeamSignInAccountId resolves loaded or saved fx login when another source is active" {
    const alloc = std.testing.allocator;
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();

    var runtime: Runtime = .{};
    defer runtime.deinit(alloc);
    defer runtime.selected_credential = null;
    defer runtime.team_selection = null;

    // A non-Vercel source's account ID is never returned when no fx login is loaded or saved.
    runtime.selected_credential = .{
        .source = .chatgpt_subscription,
        .token = @constCast("codex-tok"),
        .account_id = @constCast("acct_codex_9"),
    };
    try std.testing.expect((try runtime.fallbackTeamSignInAccountId(alloc)) == null);

    // Loaded team selection provides the expected account ID when stored_key is active.
    runtime.selected_credential = .{
        .source = .stored_key,
        .token = @constCast("vck_test"),
    };
    const loaded_session: oauth_session.Session = .{
        .issuer = @constCast("https://vercel.com"),
        .client_id = @constCast("client"),
        .access_token = @constCast("loaded-access"),
        .refresh_token = @constCast("loaded-refresh"),
        .expires_at_ms = stored_login_testing.far_future_ms,
        .scope = @constCast(oauth.default_scope),
        .token_type = @constCast("Bearer"),
        .team_id = @constCast("team_1"),
        .account_id = @constCast("acct_loaded_1"),
    };
    runtime.team_selection = .{ .session = loaded_session };
    const from_loaded = (try runtime.fallbackTeamSignInAccountId(alloc)) orelse return error.TestUnexpectedResult;
    defer alloc.free(from_loaded);
    try std.testing.expectEqualStrings("acct_loaded_1", from_loaded);

    if (comptime !host_target.is_wasm) {
        const saved_session: oauth_session.Session = .{
            .issuer = @constCast("https://vercel.com"),
            .client_id = @constCast("client"),
            .access_token = @constCast("saved-access"),
            .refresh_token = @constCast("saved-refresh"),
            .expires_at_ms = stored_login_testing.far_future_ms,
            .scope = @constCast(oauth.default_scope),
            .token_type = @constCast("Bearer"),
            .team_id = @constCast("team_2"),
            .account_id = @constCast("acct_saved_2"),
        };
        try oauth_session.saveNewSessionWith(alloc, saved_session, runtime.routeBinding());

        // Loaded team selection still wins over the stored session when both are present.
        const still_loaded = (try runtime.fallbackTeamSignInAccountId(alloc)) orelse return error.TestUnexpectedResult;
        defer alloc.free(still_loaded);
        try std.testing.expectEqualStrings("acct_loaded_1", still_loaded);

        // Without a loaded team selection, ai_gateway_api_key falls back to the stored fx login.
        runtime.team_selection = null;
        runtime.selected_credential = .{
            .source = .ai_gateway_api_key,
            .token = @constCast("vck_env"),
        };
        const from_saved = (try runtime.fallbackTeamSignInAccountId(alloc)) orelse return error.TestUnexpectedResult;
        defer alloc.free(from_saved);
        try std.testing.expectEqualStrings("acct_saved_2", from_saved);
    }
}

test "PromptCredentialRefreshTask survives Runtime move and adopts binding only on ready with matching epoch" {
    if (builtin.single_threaded or host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();

    var key_buf: login_store.KeyBuffer = .{};
    _ = try login_store.keyFor(&key_buf, "acct_move_1", "team_1", null);
    const expected_key = key_buf.slice();

    // 1. Moving Runtime by value while the worker runs keeps it valid and adopts on ready + matching epoch.
    {
        try home.store("stale-token", "team-id", 1);
        var transport: HeldRefreshTransport = .{};
        var initial_slot: Runtime = .{};
        var moved: Runtime = blk: {
            initial_slot = .{ .oauth_transport = transport.provider() };
            errdefer {
                transport.release.store(true, .seq_cst);
                initial_slot.deinit(alloc);
            }
            initial_slot.selected_credential = try readStoredCredential(alloc, .{ .source = .fx_login, .team = "team-id" });
            try std.testing.expectEqual(PromptCredentialRefreshStart.started, initial_slot.beginPromptCredentialRefresh());
            while (!transport.token_request_seen.load(.seq_cst)) std.Thread.yield() catch {};
            const copy = initial_slot;
            initial_slot = .{};
            break :blk copy;
        };
        defer moved.deinit(alloc);
        defer transport.release.store(true, .seq_cst);

        transport.release.store(true, .seq_cst);
        const task = moved.prompt_credential_refresh_task.?;
        while (!task.poll()) std.Thread.yield() catch {};
        try task.binding.bind(expected_key);

        var result = moved.pollPromptCredentialRefresh();
        defer result.deinit();
        try std.testing.expect(result == .ready);
        try std.testing.expect(moved.route_binding.isBound());
        try std.testing.expect(!initial_slot.route_binding.isBound());
    }

    // 2. Ready result with mismatched vaultEpoch does not adopt the task's binding.
    {
        try home.store("stale-token", "team-id", 1);
        var transport: HeldRefreshTransport = .{ .release = .init(true) };
        var runtime: Runtime = .{ .oauth_transport = transport.provider() };
        defer runtime.deinit(alloc);
        runtime.selected_credential = try readStoredCredential(alloc, .{ .source = .fx_login, .team = "team-id" });
        try std.testing.expectEqual(PromptCredentialRefreshStart.started, runtime.beginPromptCredentialRefresh());
        const task = runtime.prompt_credential_refresh_task.?;
        while (!task.poll()) std.Thread.yield() catch {};
        try task.binding.bind(expected_key);
        _ = runtime.invalidateVault(.fx_login, .invalidated);

        var result = runtime.pollPromptCredentialRefresh();
        defer result.deinit();
        try std.testing.expect(result == .ready);
        try std.testing.expect(!runtime.route_binding.isBound());
    }

    // 3. Failed result with matching vaultEpoch does not adopt the task's binding.
    {
        try home.store("stale-token", "team-id", 1);
        var quick: JoinReportRefreshTransport = .{ .hold = false };
        var runtime: Runtime = .{ .oauth_transport = quick.provider() };
        defer runtime.deinit(alloc);
        const task = try PromptCredentialRefreshTask.start(
            quick.provider(),
            .fx_login,
            null,
            null,
            runtime.routeBinding(),
            runtime.vaultEpoch(),
            null,
        );
        runtime.prompt_credential_refresh_task = task;
        while (!task.poll()) std.Thread.yield() catch {};
        try task.binding.bind(expected_key);

        var result = runtime.pollPromptCredentialRefresh();
        defer result.deinit();
        try std.testing.expect(result == .failed);
        try std.testing.expect(!runtime.route_binding.isBound());
    }
}

test "adoptPreparedCredential clears host-managed token slot when leaving host_managed auth_mode" {
    const alloc = std.testing.allocator;
    defer secret.clearActiveHostManagedToken();
    secret.clearActiveHostManagedToken();

    var runtime: Runtime = .{ .auth_mode = .host_managed };
    defer runtime.deinit(alloc);

    var first = try makeTestCredential(alloc, "host-mode-token", .ai_gateway_api_key, null, null);
    defer first.deinit(alloc);
    _ = runtime.adoptCredential(alloc, &first);
    const copied = (try secret.copyActiveHostManagedToken(alloc)) orelse return error.TestUnexpectedResult;
    defer secret.zeroAndFree(alloc, copied);
    try std.testing.expectEqualStrings("host-mode-token", copied);

    runtime.auth_mode = .local;
    var second = try makeTestCredential(alloc, "local-key-token", .ai_gateway_api_key, null, null);
    defer second.deinit(alloc);
    _ = runtime.adoptCredential(alloc, &second);
    try std.testing.expectEqual(@as(?[]u8, null), try secret.copyActiveHostManagedToken(alloc));
}

test "popPickerStage preserves team_sign_in with cancel_requested during pending_settlement" {
    const alloc = std.testing.allocator;
    const target: login_flow.Team = .{
        .id = @constCast("team_sso"),
        .slug = @constCast("sso"),
        .name = @constCast("SSO"),
    };

    inline for (.{ .succeeded, .failed }) |terminal_state| {
        var runtime: Runtime = .{};
        defer runtime.deinit(alloc);
        runtime.picker_active = true;
        runtime.picker_stage = .sign_in;
        runtime.team_sign_in = try TeamSignInRequest.init(alloc, target, &.{});
        runtime.sign_in_flow.state = terminal_state;
        if (terminal_state == .failed) runtime.sign_in_flow.failure = error.OAuthRequestFailed;
        defer {
            runtime.sign_in_flow.state = .idle;
            runtime.sign_in_flow.failure = null;
        }

        try std.testing.expect(runtime.popPickerStage(alloc));
        try std.testing.expect(runtime.team_sign_in != null);
        try std.testing.expect(runtime.team_sign_in.?.cancel_requested);
        var taken = runtime.takeTeamSignIn() orelse return error.TestUnexpectedResult;
        defer taken.deinit(alloc);
        try std.testing.expectEqualStrings("team_sso", taken.target.id);
    }
}

test "Runtime.declineSsoAccountMismatch queues revocation asynchronously without blocking" {
    if (builtin.single_threaded or host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();

    const HeldRevokeTransport = struct {
        revoke_seen: std.atomic.Value(bool) = .init(false),
        release: std.atomic.Value(bool) = .init(false),

        fn provider(self: *@This()) oauth_transport.Provider {
            return .{ .context = self, .execute_fn = execute };
        }

        fn execute(raw: ?*anyopaque, req_alloc: Allocator, request: oauth_transport.Request) !oauth_transport.Response {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (request.method == .get) return .{
                .disposition = .accepted,
                .body = try req_alloc.dupe(
                    u8,
                    "{\"issuer\":\"https://vercel.com\",\"device_authorization_endpoint\":\"https://vercel.com/oauth/device\",\"token_endpoint\":\"https://vercel.com/oauth/token\",\"revocation_endpoint\":\"https://vercel.com/oauth/revoke\"}",
                ),
            };
            self.revoke_seen.store(true, .seq_cst);
            while (!self.release.load(.seq_cst)) {
                if (request.cancel_flag) |flag| if (flag.load(.seq_cst)) return error.Cancelled;
                std.Thread.yield() catch {};
            }
            return .{ .disposition = .accepted, .body = try req_alloc.dupe(u8, "{}") };
        }
    };

    var transport: HeldRevokeTransport = .{};
    var runtime: Runtime = .{ .oauth_transport = transport.provider() };
    defer {
        transport.release.store(true, .seq_cst);
        runtime.deinit(alloc);
    }

    runtime.sign_in_flow.pending_account_mismatch = blk: {
        const session = try cloneOAuthSession(alloc, .{
            .issuer = @constCast("https://vercel.com"),
            .client_id = @constCast("client"),
            .access_token = @constCast("mismatch-access"),
            .refresh_token = @constCast("mismatch-refresh"),
            .expires_at_ms = stored_login_testing.far_future_ms,
            .scope = @constCast(oauth.default_scope),
            .token_type = @constCast("Bearer"),
            .account_id = @constCast("acct_other"),
        });
        errdefer {
            var owned = session;
            owned.deinit(alloc);
        }
        const expected_id = try alloc.dupe(u8, "acct_expected");
        errdefer alloc.free(expected_id);
        const actual_id = try alloc.dupe(u8, "acct_other");
        break :blk .{
            .selection = .{ .session = session },
            .expected_account_id = expected_id,
            .actual_account_id = actual_id,
        };
    };

    try runtime.declineSsoAccountMismatch(alloc);
    try std.testing.expect(runtime.pendingSsoAccountMismatch() == null);
    try std.testing.expectEqual(@as(usize, 1), runtime.remote_revocation_tasks.items.len);
    try std.testing.expect(!transport.release.load(.seq_cst));
    transport.release.store(true, .seq_cst);
}

test "ProviderPreparation refreshes expiring team selection and takeRefreshedTeamSession preserves selectWith" {
    if (builtin.single_threaded or host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();

    var transport: HeldRefreshTransport = .{ .release = .init(true) };
    var catalog: PreparationTestCatalog = .{ .release = .init(true) };
    var runtime: Runtime = .{ .oauth_transport = transport.provider() };
    defer runtime.deinit(alloc);

    const saved_session: oauth_session.Session = .{
        .issuer = @constCast("https://vercel.com"),
        .client_id = @constCast("client"),
        .access_token = @constCast("stale-team-token"),
        .refresh_token = @constCast("stale-team-refresh"),
        .expires_at_ms = 1,
        .scope = @constCast(oauth.default_scope),
        .token_type = @constCast("Bearer"),
        .team_id = @constCast("team_1"),
        .team_slug = @constCast("team-one"),
        .account_id = @constCast("acct_test_1"),
    };
    try oauth_session.saveNewSessionWith(alloc, saved_session, runtime.routeBinding());

    runtime.team_selection = blk: {
        var selection: login_flow.TeamSelection = .{
            .session = try cloneOAuthSession(alloc, saved_session),
        };
        errdefer selection.deinit(alloc);
        {
            const id = try alloc.dupe(u8, "team_1");
            errdefer alloc.free(id);
            const slug = try alloc.dupe(u8, "team-one");
            errdefer alloc.free(slug);
            const name = try alloc.dupe(u8, "Team One");
            errdefer alloc.free(name);
            try selection.teams.append(alloc, .{ .id = id, .slug = slug, .name = name });
        }
        {
            const id = try alloc.dupe(u8, "team_2");
            errdefer alloc.free(id);
            const slug = try alloc.dupe(u8, "team-two");
            errdefer alloc.free(slug);
            const name = try alloc.dupe(u8, "Team Two");
            errdefer alloc.free(name);
            try selection.teams.append(alloc, .{ .id = id, .slug = slug, .name = name });
        }
        break :blk selection;
    };

    var candidate = try runtime.loadedTeamSelection().?.validationCredential(alloc, 1);
    defer candidate.deinit(alloc);
    try runtime.beginProviderPreparation(alloc, .{
        .intent = .{ .team = .{ .index = 1, .activate_gateway = false } },
        .catalog_provider = catalog.provider(),
        .models_path = "/models",
        .candidate = candidate,
    });
    try waitForPreparationTest(&runtime.provider_preparation.?.done);
    const prepared = runtime.takeProviderPreparation() orelse return error.TestUnexpectedResult;
    defer prepared.deinit();

    try std.testing.expectEqual(@as(?anyerror, null), prepared.failure);
    try std.testing.expectEqualStrings("renewed-token", prepared.credential.?.token);
    try std.testing.expect(prepared.credential.?.refresh_after_ms != null);
    try std.testing.expect(prepared.takeRefreshedTeamSession(alloc, runtime.loadedTeamSelection().?));
    try std.testing.expect(runtime.loadedTeamSelection().?.refreshed_at_ms != null);

    var selected = try runtime.loadedTeamSelection().?.selectWith(alloc, 1, runtime.routeBinding());
    defer selected.deinit(alloc);
    try std.testing.expectEqualStrings("team_2", selected.id);
}
