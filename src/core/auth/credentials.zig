const std = @import("std");
const text_utils = @import("../shared/text_utils.zig");
const builtin = @import("builtin");
const chatgpt_oauth = @import("chatgpt_oauth.zig");
const chatgpt_session = @import("chatgpt_session.zig");
const gemini_api_key = @import("gemini_api_key.zig");
const google_oauth = @import("google_oauth.zig");
const google_session = @import("google_session.zig");
const grok_oauth = @import("grok_oauth.zig");
const grok_session = @import("grok_session.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const gateway_endpoint = @import("../gateway_endpoint/gateway_endpoint.zig");
const host = @import("../hosts/host.zig");
const io_mod = @import("../shared/io.zig");
const native_keychain = @import("../hosts/native_keychain.zig");
const model_provider = @import("../config/model_provider.zig");
const provider_catalog = @import("provider_catalog.zig");
const oauth = @import("oauth.zig");
const oauth_session = @import("oauth_session.zig");
const oauth_transport = @import("oauth_transport.zig");
const login_plan = @import("plan.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const secret = @import("secret.zig");
const store_file = @import("store.zig");
const host_target = @import("../hosts/target.zig");
const sign_in_trace = @import("sign_in_trace.zig");
const types = @import("../shared/types.zig");

pub const Source = types.CredentialSource;

pub const AuthMode = enum {
    local,
    host_managed,
};

const AuthModeError = error{InvalidAuthMode};

pub fn parseAuthMode(value: ?[]const u8) AuthModeError!AuthMode {
    const raw = value orelse return .local;
    if (std.mem.eql(u8, raw, "local")) return .local;
    if (std.mem.eql(u8, raw, "host-managed")) return .host_managed;
    return error.InvalidAuthMode;
}

const CatalogPublicOnly = union(enum) {
    no_credential,
    fx_login_team_required,
    fx_login_refresh_required,
    credential_refresh_required: Source,
    credential_refresh_failed: Source,
    authenticated_credential_rejected: Source,
    chatgpt_subscription,
    grok_subscription,

    fn credentialSource(self: CatalogPublicOnly) ?Source {
        return switch (self) {
            .no_credential => null,
            .fx_login_team_required, .fx_login_refresh_required => .fx_login,
            .credential_refresh_required => |source| source,
            .credential_refresh_failed => |source| source,
            .authenticated_credential_rejected => |source| source,
            .chatgpt_subscription => .chatgpt_subscription,
            .grok_subscription => .grok_subscription,
        };
    }
};

pub const CatalogPublicOnlyReason = std.meta.Tag(CatalogPublicOnly);

const CatalogAuthenticatedSource = enum {
    vercel_oidc_token,
    ai_gateway_api_key,
    fx_login,
    stored_key,
    chatgpt_subscription,
    grok_subscription,
    gemini_api_key,
    google_subscription,

    fn credentialSource(self: CatalogAuthenticatedSource) Source {
        return switch (self) {
            .vercel_oidc_token => .vercel_oidc_token,
            .ai_gateway_api_key => .ai_gateway_api_key,
            .fx_login => .fx_login,
            .stored_key => .stored_key,
            .chatgpt_subscription => .chatgpt_subscription,
            .grok_subscription => .grok_subscription,
            .gemini_api_key => .gemini_api_key,
            .google_subscription => .google_subscription,
        };
    }
};

const CatalogAuthority = enum {
    automatic,
    explicit,
};

/// A borrowed authorization decision for one model-catalog request. Public-only
/// states cannot carry credential or team bytes; authenticated states carry the
/// only values the request is allowed to send.
pub const CatalogAccess = union(enum) {
    public_only: CatalogPublicOnly,
    authenticated: struct {
        source: CatalogAuthenticatedSource,
        credential: []const u8,
        team_context: ?[]const u8,
        account_id: ?[]const u8 = null,
        authority: CatalogAuthority = .automatic,
    },
    host_managed,

    pub fn credentialSource(self: CatalogAccess) ?Source {
        return switch (self) {
            .public_only => |access| access.credentialSource(),
            .authenticated => |access| access.source.credentialSource(),
            .host_managed => .host_managed,
        };
    }

    pub fn publicOnlyReason(self: CatalogAccess) ?CatalogPublicOnlyReason {
        const access = self.publicOnly() orelse return null;
        return std.meta.activeTag(access);
    }

    pub fn publicOnly(self: CatalogAccess) ?CatalogPublicOnly {
        return switch (self) {
            .public_only => |access| access,
            .authenticated, .host_managed => null,
        };
    }

    pub fn publicFallbackAfterRejection(self: CatalogAccess) ?CatalogAccess {
        if (gateway_endpoint.isSet()) return null;
        return switch (self) {
            .public_only => null,
            .authenticated => |access| if (access.authority == .explicit or
                access.source == .chatgpt_subscription or
                access.source == .grok_subscription or
                access.source == .gemini_api_key or
                access.source == .google_subscription)
                null
            else
                .{
                    .public_only = .{
                        .authenticated_credential_rejected = access.source.credentialSource(),
                    },
                },
            .host_managed => null,
        };
    }

    /// The same access with another token for the same sign-in, such as one
    /// renewed after the first was rejected. Public access is unchanged.
    pub fn withCredential(self: CatalogAccess, credential: []const u8) CatalogAccess {
        return switch (self) {
            .authenticated => |access| blk: {
                var renewed = access;
                renewed.credential = credential;
                break :blk .{ .authenticated = renewed };
            },
            .public_only, .host_managed => self,
        };
    }

    pub fn withExplicitAuthority(self: CatalogAccess) CatalogAccess {
        return switch (self) {
            .public_only => |access| .{ .public_only = access },
            .authenticated => |access| .{ .authenticated = .{
                .source = access.source,
                .credential = access.credential,
                .team_context = access.team_context,
                .account_id = access.account_id,
                .authority = .explicit,
            } },
            .host_managed => .host_managed,
        };
    }

    pub fn authorizationCredential(self: CatalogAccess) ?[]const u8 {
        return switch (self) {
            .public_only => null,
            .authenticated => |access| access.credential,
            .host_managed => null,
        };
    }

    pub fn teamContext(self: CatalogAccess) ?[]const u8 {
        const team = switch (self) {
            .public_only => return null,
            .authenticated => |access| access.team_context orelse return null,
            .host_managed => return null,
        };
        return if (team.len > 0) team else null;
    }

    pub fn accountId(self: CatalogAccess) ?[]const u8 {
        const account_id = switch (self) {
            .public_only => return null,
            .authenticated => |access| access.account_id orelse return null,
            .host_managed => return null,
        };
        return if (account_id.len > 0) account_id else null;
    }
};

pub fn catalogAccessAt(credential: ?Credential, now_ms: i64) CatalogAccess {
    const selected = credential orelse return .{ .public_only = .no_credential };
    if (selected.source == .fx_login and selected.needsRefreshAt(now_ms)) {
        return .{ .public_only = .fx_login_refresh_required };
    }
    if (sourceRefreshable(selected.source) and selected.needsRefreshAt(now_ms)) {
        return .{ .public_only = .{ .credential_refresh_required = selected.source } };
    }
    return catalogAccessForCredentialAndAccount(
        selected.source,
        selected.token,
        selected.gatewayTeam(),
        selected.accountId(),
    );
}

pub fn catalogAccessAfterRefreshFailure(source: Source) CatalogAccess {
    return .{
        .public_only = .{
            .credential_refresh_failed = source,
        },
    };
}

pub fn catalogAccessForCredential(
    source: ?Source,
    credential: []const u8,
    team_context: ?[]const u8,
) CatalogAccess {
    return catalogAccessForCredentialAndAccount(source, credential, team_context, null);
}

pub fn catalogAccessForCredentialAndAccount(
    source: ?Source,
    credential: []const u8,
    team_context: ?[]const u8,
    account_id: ?[]const u8,
) CatalogAccess {
    const selected_source = source orelse return .{ .public_only = .no_credential };
    if (selected_source == .host_managed) return .host_managed;
    const authenticated_source: CatalogAuthenticatedSource = switch (selected_source) {
        .vercel_oidc_token => .vercel_oidc_token,
        .ai_gateway_api_key => .ai_gateway_api_key,
        .stored_key => .stored_key,
        .chatgpt_subscription => .chatgpt_subscription,
        .grok_subscription => .grok_subscription,
        .gemini_api_key => .gemini_api_key,
        .google_subscription => .google_subscription,
        .host_managed => unreachable,
        .configured => return .{ .public_only = .no_credential },
        .fx_login => blk: {
            const team = team_context orelse
                return .{ .public_only = .fx_login_team_required };
            if (!types.validGatewayTeam(team))
                return .{ .public_only = .fx_login_team_required };
            break :blk .fx_login;
        },
    };
    return .{
        .authenticated = .{
            .source = authenticated_source,
            .credential = credential,
            .team_context = if (authenticated_source == .chatgpt_subscription or
                authenticated_source == .grok_subscription or
                authenticated_source == .gemini_api_key or
                authenticated_source == .google_subscription)
                null
            else
                team_context,
            .account_id = if (authenticated_source == .grok_subscription or
                authenticated_source == .google_subscription or
                authenticated_source == .fx_login) account_id else null,
        },
    };
}

pub const keychain_backend_label = "macOS Keychain";
pub const profile_file_backend_label = "profile file";

/// Platform default backend label for struct defaults where no runtime env is read.
pub const stored_key_backend_label = if (builtin.target.os.tag == .macos) keychain_backend_label else profile_file_backend_label;

pub fn storedKeyBackendLabel() []const u8 {
    return storedKeyBackendLabelFor(native_keychain.mayUseKeychain());
}

fn storedKeyBackendLabelFor(uses_keychain: bool) []const u8 {
    return if (uses_keychain) keychain_backend_label else profile_file_backend_label;
}

pub fn unreadableStoreMessage() []const u8 {
    return if (native_keychain.mayUseKeychain())
        "fx could not read the stored API key from " ++ keychain_backend_label ++ ". A key may be saved but unreadable. Set FX_TRACE_LOG for the failing step, or set AI_GATEWAY_API_KEY."
    else
        "fx could not read the stored API key from " ++ profile_file_backend_label ++ ". A key may be saved but unreadable. Set FX_TRACE_LOG for the failing step, or set AI_GATEWAY_API_KEY.";
}

/// Why fx does not read the stored API key's profile file, with the file's
/// place and the fix for its cause, held in `buffer`, at least
/// `store_file.fix_text_bytes`. Null when fx reads it, there is none, or the
/// key is kept in the Keychain.
pub fn storedKeyRefusalText(buffer: []u8) ?[]const u8 {
    if (comptime host_target.is_wasm) return null;
    if (native_keychain.mayUseKeychain()) return null;
    const home = io_mod.homeDir() orelse return null;
    return store_file.refusalTextIn(buffer, home, profile_paths.api_key_file_name, .secret);
}

const keychain_prompt_limit_text = std.fmt.comptimePrint("{d}", .{native_keychain.max_prompt_value_bytes});

pub const keychain_gateway_key_unsupported_message =
    "That API key can't be saved in the " ++ keychain_backend_label ++ " this way: it takes at most " ++ keychain_prompt_limit_text ++ " bytes on one line. Set AI_GATEWAY_API_KEY, or set FX_DISABLE_KEYCHAIN=1 to keep it in ~/.fx/. Nothing was stored.";
pub const keychain_gemini_key_unsupported_message =
    "That Gemini API key can't be saved in the " ++ keychain_backend_label ++ " this way: it takes at most " ++ keychain_prompt_limit_text ++ " bytes on one line. Set GEMINI_API_KEY, or set FX_DISABLE_KEYCHAIN=1 to keep it in ~/.fx/. Nothing was stored.";

/// Both modes resolve the same source set; the mode selects only whether an expired
/// fx login session is refreshed first.
pub const LoadMode = enum { stored, refresh_if_needed };

/// When `refreshFxLoginCredentialLocked` rotates the saved fx login.
const FxLoginRefreshMode = union(enum) {
    /// Only when the saved login is past its refresh deadline.
    if_needed,
    /// Whatever the saved login holds.
    force,
    /// The gateway rejected this access token: as `oauth.rejectedLoginRotates`
    /// decides.
    replace_rejected: []const u8,
};

pub const missing_credential_message = "fx needs access to Vercel AI Gateway. Run fx login to sign in, fx login vercel --api-key to use an API key, or set AI_GATEWAY_API_KEY.";
pub const missing_interactive_credential_message = "fx needs access to Vercel AI Gateway. Run /login to sign in, /provider to use an API key, or set AI_GATEWAY_API_KEY.";
pub const missing_chatgpt_credential_message = "fx needs a Codex subscription login for this model. Run fx login codex.";
pub const missing_chatgpt_interactive_credential_message = "Codex needs a subscription login. Run /login, open Connections, then choose Codex subscription.";
pub const missing_grok_credential_message = "fx needs a Grok subscription login for this model. Run fx login grok.";
pub const missing_grok_interactive_credential_message = "Grok needs a subscription login. Run /login, open Connections, then choose Grok subscription.";
pub const google_login_options = "fx login google, fx login google --api-key, or set GEMINI_API_KEY";
pub const missing_google_credential_message = "fx needs a Google login or Gemini API key for this model. Run " ++ google_login_options ++ ".";
pub const missing_google_interactive_credential_message = "Run /provider google to sign in with your Google AI Ultra plan or enter a Gemini API key, or set GEMINI_API_KEY.";
pub const google_sign_in_required_message = "Sign in with Google again: run fx login google.";
pub const no_active_google_account_message = "No Google account is active. Run fx login google to choose the Google account to use.";
pub const no_active_google_account_interactive_message = "No Google account is active. Run /login google to choose the Google account to use.";
/// Said after a sign-out, or a sign-out with nothing to sign out of, while
/// other Google accounts stay saved and none is active.
pub const google_others_saved_message = "No Google account is active. Your other Google accounts stay saved on this device; run fx login google to choose one.";
pub const google_others_saved_interactive_message = "No Google account is active. Your other Google accounts stay saved on this device; run /login google to choose one.";
pub const google_session_damaged_message = "Your saved Google sign-in is damaged. Run fx login google to sign in again.";
/// The text for a Google model with no usable credential: that no Google
/// account is active when accounts are saved but none is, else
/// `missing_google_credential_message`.
pub fn missingGoogleCredentialMessage(alloc: std.mem.Allocator) []const u8 {
    if (google_oauth.savedWithoutActive(alloc)) return no_active_google_account_message;
    return missing_google_credential_message;
}

const missing_google_interactive_message = "Google authentication is unavailable.";

/// The TUI's text for a Google model with no usable credential, as
/// `missingGoogleCredentialMessage` decides it.
pub fn missingGoogleInteractiveMessage(alloc: std.mem.Allocator) []const u8 {
    if (google_oauth.savedWithoutActive(alloc)) return no_active_google_account_interactive_message;
    return missing_google_interactive_message;
}

pub const host_managed_auth_message = "Authentication is managed by the host.";

test "public credential guidance spells fx lowercase" {
    try std.testing.expect(std.mem.startsWith(u8, missing_credential_message, "fx needs"));
    try std.testing.expect(std.mem.startsWith(u8, missing_interactive_credential_message, "fx needs"));
    try std.testing.expect(std.mem.startsWith(u8, missing_google_credential_message, "fx needs"));
    try std.testing.expect(std.mem.startsWith(u8, unreadableStoreMessage(), "fx could"));
    try std.testing.expect(std.mem.find(u8, keychain_gateway_key_unsupported_message, "macOS Keychain") != null);
    try std.testing.expect(std.mem.find(u8, keychain_gateway_key_unsupported_message, "AI_GATEWAY_API_KEY") != null);
    try std.testing.expect(std.mem.find(u8, keychain_gateway_key_unsupported_message, "FX_DISABLE_KEYCHAIN=1") != null);
    try std.testing.expect(std.mem.find(u8, keychain_gemini_key_unsupported_message, "macOS Keychain") != null);
    try std.testing.expect(std.mem.find(u8, keychain_gemini_key_unsupported_message, "GEMINI_API_KEY") != null);
    try std.testing.expect(std.mem.find(u8, keychain_gemini_key_unsupported_message, "FX_DISABLE_KEYCHAIN=1") != null);
}

test "auth mode accepts only local and host-managed process values" {
    try std.testing.expectEqual(AuthMode.local, try parseAuthMode(null));
    try std.testing.expectEqual(AuthMode.local, try parseAuthMode("local"));
    try std.testing.expectEqual(AuthMode.host_managed, try parseAuthMode("host-managed"));
    try std.testing.expectError(error.InvalidAuthMode, parseAuthMode("host_managed"));
    try std.testing.expectError(error.InvalidAuthMode, parseAuthMode(""));
}

test "host-managed catalog access is authenticated without local headers" {
    const access: CatalogAccess = .host_managed;
    try std.testing.expect(access.authorizationCredential() == null);
    try std.testing.expect(access.accountId() == null);
    try std.testing.expect(access.teamContext() == null);
    try std.testing.expectEqual(Source.host_managed, access.credentialSource().?);
    try std.testing.expect(access.publicOnlyReason() == null);
    try std.testing.expect(access.publicFallbackAfterRejection() == null);
}

pub const Credential = struct {
    token: []u8,
    source: Source,
    account_id: ?[]u8 = null,
    team_id: ?[]u8 = null,
    team_slug: ?[]u8 = null,
    refresh_after_ms: ?i64 = null,

    pub fn clone(self: Credential, alloc: std.mem.Allocator) !Credential {
        const token = try alloc.dupe(u8, self.token);
        errdefer secret.zeroAndFree(alloc, token);
        const account_id = if (self.account_id) |value| try alloc.dupe(u8, value) else null;
        errdefer if (account_id) |value| alloc.free(value);
        const team_id = if (self.team_id) |value| try alloc.dupe(u8, value) else null;
        errdefer if (team_id) |value| alloc.free(value);
        const team_slug = if (self.team_slug) |value| try alloc.dupe(u8, value) else null;
        errdefer if (team_slug) |value| alloc.free(value);
        return .{
            .token = token,
            .source = self.source,
            .account_id = account_id,
            .team_id = team_id,
            .team_slug = team_slug,
            .refresh_after_ms = self.refresh_after_ms,
        };
    }

    pub fn deinit(self: *Credential, alloc: std.mem.Allocator) void {
        secret.zeroAndFree(alloc, self.token);
        if (self.account_id) |account_id| alloc.free(account_id);
        if (self.team_id) |team| alloc.free(team);
        if (self.team_slug) |team| alloc.free(team);
        self.* = undefined;
    }

    pub fn gatewayTeam(self: Credential) ?[]const u8 {
        if (self.team_id) |team| return team;
        return self.team_slug;
    }

    pub fn accountId(self: Credential) ?[]const u8 {
        return self.account_id;
    }

    pub fn needsRefreshAt(self: Credential, now_ms: i64) bool {
        const refresh_after_ms = self.refresh_after_ms orelse return false;
        return refresh_after_ms <= now_ms;
    }
};

pub const StoredKeyReadStatus = enum {
    not_attempted,
    not_found,
    unavailable,
};

/// Why the fx login produced no credential. Only meaningful once resolution has
/// reached the fx-login step and it stayed silent. `unavailable` means the
/// session could not be loaded or its refresh failed, which is different from
/// having no session at all: the login exists and may still be repairable.
pub const FxLoginReadStatus = enum {
    not_attempted,
    absent,
    unavailable,
};

pub const LoadFailure = struct {
    source: Source,
    err: anyerror,
};

pub const Resolution = struct {
    credential: ?Credential = null,
    stored_key_status: StoredKeyReadStatus = .not_attempted,
    fx_login_status: FxLoginReadStatus = .not_attempted,
    failure: ?LoadFailure = null,
    /// True when no Gateway source was pinned and an ambient environment
    /// variable (`VERCEL_OIDC_TOKEN` or `AI_GATEWAY_API_KEY`) preempted
    /// automatic selection over another available Gateway credential.
    env_preempted: bool = false,
    /// Borrowed static notice explaining ambient environment preemption when
    /// `env_preempted` is true.
    env_preempted_notice: ?[]const u8 = null,
};

/// The single credential resolution method. Walks source precedence, then falls back to
/// the stored key, reporting why that store was silent when it produced nothing.
pub fn resolve(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    secret_store: host.SecretStore,
    mode: LoadMode,
) !Resolution {
    return resolvePreferring(alloc, transport, secret_store, mode, null);
}

pub fn resolveForProvider(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    secret_store: host.SecretStore,
    mode: LoadMode,
    provider: model_provider.ProviderId,
    preferred: ?Source,
) !Resolution {
    return resolveForProviderWith(alloc, transport, secret_store, mode, provider, preferred, null);
}

pub fn resolveForProviderWith(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    secret_store: host.SecretStore,
    mode: LoadMode,
    provider: model_provider.ProviderId,
    preferred: ?Source,
    binding: ?*oauth_session.RouteBinding,
) !Resolution {
    if (provider == .configured) {
        var registry = try @import("../config/config_runtime.zig").loadConfiguredProviders(alloc);
        defer registry.deinit(alloc);
        const bound = try provider.bind(registry);
        const definition = registry.get(bound.label()).?;
        return switch (definition.auth) {
            .none => .{ .credential = .{ .token = try alloc.dupe(u8, ""), .source = .configured } },
            .bearer => |env| .{ .credential = try loadEnvCredential(alloc, env, .configured) },
            .bearer_file => |name| .{ .credential = .{ .token = try gateway_endpoint.loadKeyFile(alloc, name), .source = .configured } },
            // Startup never runs the helper (RULES.md R2.2); the transport asks
            // `command_auth` at request time.
            .command => .{ .credential = .{ .token = try alloc.dupe(u8, ""), .source = .configured } },
        };
    }
    if (provider == .google) {
        if (effectivePreferred(.google, preferred)) |explicit| {
            const chosen = loadPreferredSourceWith(alloc, transport, secret_store, mode, explicit, binding) catch |err| {
                if (err == error.OutOfMemory or err == error.Cancelled) return err;
                debug_trace.logf("auth", "provider source load failed source={t} err={t}", .{ explicit, err });
                return .{ .failure = .{ .source = explicit, .err = err } };
            };
            return .{ .credential = chosen };
        }
        // Prefer the Google AI Ultra plan login over a Gemini API key when both exist,
        // and never fall back between sources once the plan login fails (SEC-31).
        const plan = loadPreferredSourceWith(alloc, transport, secret_store, mode, .google_subscription, binding) catch |err| {
            if (err == error.OutOfMemory or err == error.Cancelled) return err;
            debug_trace.logf("auth", "provider source load failed source=google_subscription err={t}", .{err});
            return .{ .failure = .{ .source = .google_subscription, .err = err } };
        };
        if (plan) |credential| return .{ .credential = credential };

        const api_key = loadPreferredSourceWith(alloc, transport, secret_store, mode, .gemini_api_key, binding) catch |err| {
            if (err == error.OutOfMemory or err == error.Cancelled) return err;
            debug_trace.logf("auth", "provider source load failed source=gemini_api_key err={t}", .{err});
            return .{ .failure = .{ .source = .gemini_api_key, .err = err } };
        };
        return .{ .credential = api_key };
    }
    if (provider != .gateway) {
        const source = provider_catalog.find(provider).login_source;
        const credential = loadPreferredSourceWith(alloc, transport, secret_store, mode, source, binding) catch |err| {
            if (err == error.OutOfMemory or err == error.Cancelled) return err;
            debug_trace.logf("auth", "provider source load failed source={t} err={t}", .{ source, err });
            return .{ .failure = .{ .source = source, .err = err } };
        };
        return .{ .credential = credential };
    }
    return resolvePreferringWith(alloc, transport, secret_store, mode, effectivePreferred(.gateway, preferred), binding);
}

test "a preference reads as resolveForProvider acts on it" {
    try std.testing.expectEqual(@as(?Source, null), effectivePreferred(.gateway, .chatgpt_subscription));
    try std.testing.expectEqual(@as(?Source, null), effectivePreferred(.gateway, .google_subscription));
    try std.testing.expectEqual(@as(?Source, .fx_login), effectivePreferred(.gateway, .fx_login));
    // The Gateway still asks for a custom connection's credential by name.
    try std.testing.expectEqual(@as(?Source, .configured), effectivePreferred(.gateway, .configured));
    try std.testing.expectEqual(@as(?Source, .gemini_api_key), effectivePreferred(.google, .gemini_api_key));
    try std.testing.expectEqual(@as(?Source, null), effectivePreferred(.google, .host_managed));
    try std.testing.expectEqual(@as(?Source, null), effectivePreferred(.codex, .chatgpt_subscription));
    try std.testing.expectEqual(@as(?Source, null), effectivePreferred(.gateway, null));
}

/// The source preference `resolveForProvider` acts on for `provider`: null
/// where it reads as none, such as a Codex login preferred for the Gateway
/// or any preference for a provider with one login source.
pub fn effectivePreferred(provider: model_provider.ProviderId, preferred: ?Source) ?Source {
    const source = preferred orelse return null;
    return switch (provider) {
        .gateway => switch (source) {
            .chatgpt_subscription, .grok_subscription, .gemini_api_key, .google_subscription => null,
            else => source,
        },
        .google => if (model_provider.authorizesCredential(.google, source) and source != .host_managed) source else null,
        .codex, .grok, .configured => null,
    };
}

/// `preferred` is the source the user last chose in the hub. It is an exact
/// authority choice, not a precedence hint: absence or refresh failure must not
/// silently select a different billing, account, or team boundary. Only null
/// runs automatic precedence.
pub fn resolvePreferring(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    secret_store: host.SecretStore,
    mode: LoadMode,
    preferred: ?Source,
) !Resolution {
    return resolvePreferringWith(alloc, transport, secret_store, mode, preferred, null);
}

fn resolvePreferringWith(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    secret_store: host.SecretStore,
    mode: LoadMode,
    preferred: ?Source,
    binding: ?*oauth_session.RouteBinding,
) !Resolution {
    // The setting beats every saved or environment source, and nothing
    // stands in for it when it cannot be used.
    if (gateway_endpoint.isSet()) {
        const credential = loadGatewayEndpointCredential(alloc) catch |err| {
            if (err == error.OutOfMemory) return err;
            debug_trace.logf("auth", "gateway endpoint load failed err={t}", .{err});
            return .{ .failure = .{ .source = gateway_endpoint_source, .err = err } };
        };
        return .{ .credential = credential };
    }
    if (preferred) |source| {
        if (source == .fx_login) {
            return probeFxLoginWith(alloc, transport, mode, binding);
        }
        const chosen = loadPreferredSourceWith(alloc, transport, secret_store, mode, source, binding) catch |err| {
            if (err == error.OutOfMemory or err == error.Cancelled) return err;
            debug_trace.logf("auth", "explicit source load failed source={t} err={t}", .{ source, err });
            return unavailableExplicitResolution(source, err);
        };
        if (chosen) |credential| return .{ .credential = credential };
        debug_trace.logf("auth", "explicit source unavailable source={t}", .{source});
        return missingExplicitResolution(source);
    }

    if (try loadSourceWith(alloc, transport, secret_store, .vercel_oidc_token, binding)) |credential| {
        return envPreemptedResolutionWith(secret_store, credential, binding);
    }
    if (try loadSourceWith(alloc, transport, secret_store, .ai_gateway_api_key, binding)) |credential| {
        return envPreemptedResolutionWith(secret_store, credential, binding);
    }

    // Fail closed when `fx_login` is anything other than `.absent` (5xx,
    // offline, 429, `OldFxLoginChanged`, `FxLoginVerificationRequired`,
    // `InvalidGrant`, or unreadable storage): never silently fall back to
    // `stored_key` across credential boundaries.
    const fx_resolution = try probeFxLoginWith(alloc, transport, mode, binding);
    if (fx_resolution.credential != null or fx_resolution.fx_login_status != .absent) return fx_resolution;

    const fx_login_status: FxLoginReadStatus = .absent;
    var status: StoredKeyReadStatus = .not_found;
    var failure: ?LoadFailure = null;
    const stored = loadSourceWith(alloc, transport, secret_store, .stored_key, binding) catch |err| blk: {
        if (err == error.OutOfMemory) return err;
        status = .unavailable;
        failure = .{ .source = .stored_key, .err = err };
        debug_trace.logf("auth", "stored key load failed err={t} status={t}", .{ err, status });
        break :blk null;
    };
    if (stored) |credential| {
        if (oauth_session.v2EndedMarkerPresentWith(binding)) {
            var owned = credential;
            owned.deinit(alloc);
            debug_trace.logf("auth", "stored key suppressed after retired v2 fx login", .{});
            return unavailableExplicitResolution(.fx_login, error.InvalidGrant);
        }
        return .{ .credential = credential, .fx_login_status = fx_login_status };
    }
    return .{ .stored_key_status = status, .fx_login_status = fx_login_status, .failure = failure };
}

fn envPreemptedResolutionWith(
    secret_store: host.SecretStore,
    credential: Credential,
    binding: ?*oauth_session.RouteBinding,
) Resolution {
    const preempted = savedCredentialMayExistWith(secret_store, .gateway, null, binding) or
        (credential.source == .vercel_oidc_token and nonEmptyEnvValue("AI_GATEWAY_API_KEY") != null);
    if (!preempted) return .{ .credential = credential };
    return .{
        .credential = credential,
        .env_preempted = true,
        .env_preempted_notice = switch (credential.source) {
            .vercel_oidc_token => "Using VERCEL_OIDC_TOKEN from the environment instead of another Gateway credential.",
            .ai_gateway_api_key => "Using AI_GATEWAY_API_KEY from the environment instead of a saved Gateway credential.",
            else => null,
        },
    };
}

/// Probes the saved fx login without contacting the issuer, preserving the
/// distinction between absent, valid, unverified legacy `.verify`, ended,
/// unreadable, and unavailable states. Caller owns any returned `credential`.
fn probeStoredFxLoginWith(
    alloc: std.mem.Allocator,
    binding: ?*oauth_session.RouteBinding,
) std.mem.Allocator.Error!Resolution {
    requireSourceStorageWith(.fx_login, binding) catch |err| return unavailableExplicitResolution(.fx_login, err);
    var session = switch (oauth_session.loadCheckedWith(alloc, binding) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return unavailableExplicitResolution(.fx_login, err);
    }) {
        .none => return .{ .fx_login_status = .absent },
        .use, .learn => |found| found,
        .verify => return unavailableExplicitResolution(.fx_login, error.FxLoginVerificationRequired),
        .changed => return unavailableExplicitResolution(.fx_login, error.OldFxLoginChanged),
    };
    defer session.deinit(alloc);
    return .{ .credential = takeCredentialFromSession(&session, null) };
}

fn probeFxLoginWith(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    mode: LoadMode,
    binding: ?*oauth_session.RouteBinding,
) !Resolution {
    return switch (mode) {
        .stored => try probeStoredFxLoginWith(alloc, binding),
        .refresh_if_needed => blk: {
            const loaded = loadFxLoginCredentialWith(alloc, transport, binding) catch |err| {
                if (err == error.OutOfMemory or err == error.Cancelled) return err;
                debug_trace.logf("auth", "fx login load failed mode={t} err={t}; failing closed", .{ mode, err });
                break :blk unavailableExplicitResolution(.fx_login, err);
            };
            if (loaded) |credential| break :blk .{ .credential = credential };
            break :blk .{ .fx_login_status = .absent };
        },
    };
}

fn missingExplicitResolution(source: Source) Resolution {
    return switch (source) {
        .fx_login => .{ .fx_login_status = .absent },
        .stored_key => .{ .stored_key_status = .not_found },
        .vercel_oidc_token,
        .ai_gateway_api_key,
        .chatgpt_subscription,
        .grok_subscription,
        .gemini_api_key,
        .google_subscription,
        .host_managed,
        .configured,
        => .{},
    };
}

fn unavailableExplicitResolution(source: Source, err: anyerror) Resolution {
    var resolution: Resolution = switch (source) {
        .fx_login => .{ .fx_login_status = .unavailable },
        .stored_key => .{ .stored_key_status = .unavailable },
        .vercel_oidc_token,
        .ai_gateway_api_key,
        .chatgpt_subscription,
        .grok_subscription,
        .gemini_api_key,
        .google_subscription,
        .host_managed,
        .configured,
        => .{},
    };
    resolution.failure = .{ .source = source, .err = err };
    return resolution;
}

/// `loadSource` always refreshes an expired fx login, which `.stored` mode
/// forbids: a diagnostic must not rewrite the session file or make an OAuth
/// request. Honour the mode for the preferred source too.
fn loadPreferredSourceWith(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    secret_store: host.SecretStore,
    mode: LoadMode,
    source: Source,
    binding: ?*oauth_session.RouteBinding,
) !?Credential {
    return switch (source) {
        .fx_login => switch (mode) {
            .stored => loadStoredFxLoginCredentialWith(alloc, binding),
            .refresh_if_needed => loadFxLoginCredentialWith(alloc, transport, binding),
        },
        .chatgpt_subscription => switch (mode) {
            .stored => loadStoredChatGptCredential(alloc),
            .refresh_if_needed => loadChatGptCredential(alloc, transport, .if_needed),
        },
        .grok_subscription => switch (mode) {
            .stored => loadStoredGrokCredential(alloc),
            .refresh_if_needed => loadGrokCredential(alloc, transport, .if_needed),
        },
        .google_subscription => switch (mode) {
            .stored => loadStoredGoogleCredential(alloc),
            .refresh_if_needed => loadGoogleCredential(alloc, transport, .if_needed, null),
        },
        .vercel_oidc_token,
        .ai_gateway_api_key,
        .stored_key,
        .gemini_api_key,
        .host_managed,
        .configured,
        => loadSourceWith(alloc, transport, secret_store, source, binding),
    };
}

pub fn loadSource(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    secret_store: host.SecretStore,
    source: Source,
) !?Credential {
    return loadSourceWith(alloc, transport, secret_store, source, null);
}

pub fn loadSourceWith(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    secret_store: host.SecretStore,
    source: Source,
    binding: ?*oauth_session.RouteBinding,
) !?Credential {
    if (isGatewaySource(source) and gateway_endpoint.isSet()) return try loadGatewayEndpointCredential(alloc);
    return switch (source) {
        .vercel_oidc_token => loadEnvCredential(alloc, "VERCEL_OIDC_TOKEN", source),
        .ai_gateway_api_key => loadEnvCredential(alloc, "AI_GATEWAY_API_KEY", source),
        .fx_login => loadFxLoginCredentialWith(alloc, transport, binding),
        .stored_key => loadStoredKeyCredential(alloc, secret_store),
        .chatgpt_subscription => loadChatGptCredential(alloc, transport, .if_needed),
        .grok_subscription => loadGrokCredential(alloc, transport, .if_needed),
        .gemini_api_key => loadGeminiApiKeyCredential(alloc),
        .google_subscription => loadGoogleCredential(alloc, transport, .if_needed, null),
        .host_managed, .configured => null,
    };
}

/// The source the `gateway_endpoint` key loads as. It holds an API key for
/// the Gateway, never refreshes and names no team, as an
/// `AI_GATEWAY_API_KEY` key does; while the setting is there, no other key
/// loads as this source.
pub const gateway_endpoint_source: Source = .ai_gateway_api_key;

/// A source that signs in to AI Gateway.
pub fn isGatewaySource(source: Source) bool {
    return switch (source) {
        .vercel_oidc_token, .ai_gateway_api_key, .fx_login, .stored_key => true,
        .chatgpt_subscription, .grok_subscription, .gemini_api_key, .google_subscription, .host_managed, .configured => false,
    };
}

/// The key `gateway_endpoint` names, as the Gateway credential, while the
/// setting is there; its error while it cannot be used.
fn loadGatewayEndpointCredential(alloc: std.mem.Allocator) !Credential {
    const key = (try gateway_endpoint.loadKey(alloc)) orelse return error.GatewayEndpointInvalid;
    return .{ .token = key, .source = gateway_endpoint_source };
}

pub fn sourceExists(
    alloc: std.mem.Allocator,
    secret_store: host.SecretStore,
    source: Source,
) !bool {
    try requireSourceStorage(source);
    return switch (source) {
        .vercel_oidc_token => nonEmptyEnvValue("VERCEL_OIDC_TOKEN") != null,
        .ai_gateway_api_key => nonEmptyEnvValue("AI_GATEWAY_API_KEY") != null,
        .fx_login => blk: {
            var resolution = try probeStoredFxLoginWith(alloc, null);
            defer if (resolution.credential) |*credential| credential.deinit(alloc);
            if (resolution.credential != null) break :blk true;
            if (resolution.failure) |failure| {
                if (failure.err == error.FxLoginVerificationRequired) break :blk true;
                debug_trace.logf("auth", "source probe failed source=fx_login err={t}", .{failure.err});
            }
            break :blk false;
        },
        .chatgpt_subscription => chatgpt_oauth.sourceExists(alloc) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => blk: {
                debug_trace.logf("auth", "source probe failed source=chatgpt err={t}", .{err});
                break :blk false;
            },
        },
        .grok_subscription => grok_oauth.sourceExists(alloc) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => blk: {
                debug_trace.logf("auth", "source probe failed source=grok err={t}", .{err});
                break :blk false;
            },
        },
        .stored_key => switch (secret_store.presence()) {
            .present => true,
            .missing => false,
            .unavailable => {
                debug_trace.logf(
                    "auth",
                    "source probe failed source=stored_key err=StoredKeyUnreadable",
                    .{},
                );
                return error.StoredKeyUnreadable;
            },
        },
        .gemini_api_key => blk: {
            if (nonEmptyEnvValue("GEMINI_API_KEY") != null) break :blk true;
            break :blk switch (gemini_api_key.presence()) {
                .present => true,
                .missing => false,
                .unavailable => {
                    debug_trace.logf(
                        "auth",
                        "source probe failed source=gemini_api_key err=StoredKeyUnreadable",
                        .{},
                    );
                    return error.StoredKeyUnreadable;
                },
            };
        },
        .google_subscription => google_oauth.sourceExists(alloc) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => blk: {
                debug_trace.logf("auth", "source probe failed source=google err={t}", .{err});
                break :blk false;
            },
        },
        .host_managed, .configured => false,
    };
}

pub fn sourcePresence(
    secret_store: host.SecretStore,
    source: Source,
) host.SecretStorePresence {
    return sourcePresenceWith(secret_store, source, null);
}

fn sourcePresenceWith(
    secret_store: host.SecretStore,
    source: Source,
    binding: ?*oauth_session.RouteBinding,
) host.SecretStorePresence {
    return switch (source) {
        .vercel_oidc_token => if (nonEmptyEnvValue("VERCEL_OIDC_TOKEN") != null)
            .present
        else
            .missing,
        .ai_gateway_api_key => if (nonEmptyEnvValue("AI_GATEWAY_API_KEY") != null)
            .present
        else
            .missing,
        .fx_login => oauth_session.presenceWith(binding),
        .stored_key => secret_store.presence(),
        .chatgpt_subscription => chatgpt_session.presence(),
        .grok_subscription => grok_session.presence(),
        .gemini_api_key => if (nonEmptyEnvValue("GEMINI_API_KEY") != null)
            .present
        else
            gemini_api_key.presence(),
        .google_subscription => google_session.presence(),
        .host_managed, .configured => .missing,
    };
}

/// `sourcePresence`, except that Google accounts saved with none active read
/// as missing: there is no Google plan login to use until the person picks
/// one by signing in.
pub fn credentialPresenceWith(
    alloc: std.mem.Allocator,
    secret_store: host.SecretStore,
    source: Source,
    binding: ?*oauth_session.RouteBinding,
) host.SecretStorePresence {
    const presence = sourcePresenceWith(secret_store, source, binding);
    if (source == .google_subscription and presence == .present and google_oauth.savedWithoutActive(alloc)) return .missing;
    return presence;
}

pub fn geminiApiKeyEnvPresent() bool {
    return nonEmptyEnvValue("GEMINI_API_KEY") != null;
}

/// Whether reading `provider`'s credential with `preferred` can find a saved
/// one, from presence alone: no secret is read and nothing asks the person,
/// so a run can answer before its read ends. False only when each source the
/// read would try is missing; storage that cannot tell may hold one.
pub fn savedCredentialMayExist(
    secret_store: host.SecretStore,
    provider: model_provider.ProviderId,
    preferred: ?Source,
) bool {
    return savedCredentialMayExistWith(secret_store, provider, preferred, null);
}

fn savedCredentialMayExistWith(
    secret_store: host.SecretStore,
    provider: model_provider.ProviderId,
    preferred: ?Source,
    binding: ?*oauth_session.RouteBinding,
) bool {
    // Every Gateway source loads the endpoint's key file first (`loadSource`),
    // and an unusable setting must reach the read to say why.
    if (provider == .gateway and gateway_endpoint.isSet()) return true;
    const sources: []const Source = switch (provider) {
        .gateway => if (effectivePreferred(.gateway, preferred)) |source| &.{source} else &.{ .fx_login, .stored_key },
        .google => if (effectivePreferred(.google, preferred)) |source| &.{source} else &.{ .google_subscription, .gemini_api_key },
        .codex, .grok, .configured => return true,
    };
    for (sources) |source| {
        switch (source) {
            .fx_login, .stored_key, .google_subscription, .gemini_api_key => if (sourcePresenceWith(secret_store, source, binding) != .missing) return true,
            else => return true,
        }
    }
    return false;
}

test "a saved credential may exist unless each source the read tries is missing" {
    const Store = struct {
        fn presence(raw: ?*anyopaque) host.SecretStorePresence {
            const value: *const host.SecretStorePresence = @ptrCast(@alignCast(raw.?));
            return value.*;
        }
    };
    var stored: host.SecretStorePresence = .missing;
    var store = host.unavailable_secret_store;
    store.context = &stored;
    store.presence_fn = Store.presence;
    // Tests keep the fx login and Google login in a profile that holds none.
    var home: @import("stored_login_testing.zig").StoredLoginHome = undefined;
    try home.install(std.testing.allocator);
    defer home.deinit();
    try std.testing.expect(!savedCredentialMayExist(store, .gateway, null));
    try std.testing.expect(!savedCredentialMayExist(store, .gateway, .fx_login));
    try std.testing.expect(!savedCredentialMayExist(store, .gateway, .stored_key));
    // A ChatGPT preference reads as none for the Gateway.
    try std.testing.expect(!savedCredentialMayExist(store, .gateway, .chatgpt_subscription));
    stored = .present;
    try std.testing.expect(savedCredentialMayExist(store, .gateway, null));
    try std.testing.expect(!savedCredentialMayExist(store, .gateway, .fx_login));
    stored = .unavailable;
    try std.testing.expect(savedCredentialMayExist(store, .gateway, .stored_key));
    try std.testing.expect(savedCredentialMayExist(host.unavailable_secret_store, .gateway, .ai_gateway_api_key));

    // Google checks google_subscription and gemini_api_key.
    try std.testing.expect(!savedCredentialMayExist(host.unavailable_secret_store, .google, null));
    try std.testing.expect(!savedCredentialMayExist(host.unavailable_secret_store, .google, .google_subscription));
    try std.testing.expect(!savedCredentialMayExist(host.unavailable_secret_store, .google, .gemini_api_key));
    var fake_google: google_session.FakeGoogleKeychain = .{
        .alloc = std.testing.allocator,
        .value = try std.testing.allocator.dupe(u8, "{}"),
    };
    defer fake_google.deinit();
    fake_google.install();
    defer google_session.FakeGoogleKeychain.uninstall();
    try std.testing.expect(savedCredentialMayExist(host.unavailable_secret_store, .google, null));
    try std.testing.expect(savedCredentialMayExist(host.unavailable_secret_store, .google, .google_subscription));
    try std.testing.expect(!savedCredentialMayExist(host.unavailable_secret_store, .google, .gemini_api_key));
}

test "a gateway endpoint is a saved Gateway credential when nothing else is saved" {
    const Missing = struct {
        fn presence(_: ?*anyopaque) host.SecretStorePresence {
            return .missing;
        }
    };
    var store = host.unavailable_secret_store;
    store.presence_fn = Missing.presence;
    var home: @import("stored_login_testing.zig").StoredLoginHome = undefined;
    try home.install(std.testing.allocator);
    defer home.deinit();
    try std.testing.expect(!savedCredentialMayExist(store, .gateway, null));

    defer gateway_endpoint.resetForTest();
    gateway_endpoint.setForTest("http://127.0.0.1:8787", "a.key");
    try std.testing.expect(savedCredentialMayExist(store, .gateway, null));
    try std.testing.expect(savedCredentialMayExist(store, .gateway, .fx_login));
    try std.testing.expect(savedCredentialMayExist(store, .gateway, .stored_key));
    try std.testing.expect(savedCredentialMayExist(store, .gateway, .chatgpt_subscription));
    // The read names why a setting cannot be used, so it still runs.
    gateway_endpoint.test_setting = .{ .unusable = error.GatewayEndpointKeyFileInsecure };
    try std.testing.expect(savedCredentialMayExist(store, .gateway, null));
    // The setting moves only the Gateway.
    try std.testing.expect(!savedCredentialMayExist(store, .google, .google_subscription));
}

/// Shared admission for reading a saved OAuth credential.
fn requireSourceStorage(source: Source) error{CredentialStorageUnavailable}!void {
    return requireSourceStorageWith(source, null);
}

fn requireSourceStorageWith(
    source: Source,
    binding: ?*oauth_session.RouteBinding,
) error{CredentialStorageUnavailable}!void {
    if (!sourceRefreshable(source)) return;
    if (sourcePresenceWith(host.unavailable_secret_store, source, binding) == .unavailable) {
        debug_trace.logf("auth", "credential storage unavailable source={t}", .{source});
        return error.CredentialStorageUnavailable;
    }
}

pub fn requireSignInStorage(source: Source) error{CredentialStorageUnavailable}!void {
    switch (source) {
        .fx_login => try oauth_session.requireSignInStorage(),
        .chatgpt_subscription => try chatgpt_session.requireSignInStorage(),
        .grok_subscription => try grok_session.requireSignInStorage(),
        .google_subscription => try google_session.requireSignInStorage(),
        .vercel_oidc_token,
        .ai_gateway_api_key,
        .stored_key,
        .gemini_api_key,
        .host_managed,
        .configured,
        => {},
    }
}

fn loadEnvCredential(
    alloc: std.mem.Allocator,
    name: []const u8,
    source: Source,
) !?Credential {
    const value = nonEmptyEnvValue(name) orelse return null;
    return .{
        .token = try alloc.dupe(u8, value),
        .source = source,
    };
}

fn loadStoredKeyCredential(
    alloc: std.mem.Allocator,
    secret_store: host.SecretStore,
) !?Credential {
    const value = (try secret_store.load(alloc)) orelse return null;
    return .{ .token = value, .source = .stored_key };
}

fn loadGeminiApiKeyCredential(alloc: std.mem.Allocator) !?Credential {
    if (try loadEnvCredential(alloc, "GEMINI_API_KEY", .gemini_api_key)) |env_credential| {
        return env_credential;
    }
    const value = (try gemini_api_key.load(alloc)) orelse return null;
    return .{ .token = value, .source = .gemini_api_key };
}

fn loadChatGptCredential(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    mode: chatgpt_oauth.RefreshMode,
) !?Credential {
    try requireSourceStorage(.chatgpt_subscription);
    var access = (try chatgpt_oauth.loadAccess(alloc, transport, mode)) orelse return null;
    defer access.deinit(alloc);
    const token = access.access_token;
    access.access_token = &.{};
    const account_id = access.account_id;
    access.account_id = &.{};
    return .{
        .token = token,
        .source = .chatgpt_subscription,
        .account_id = account_id,
        .refresh_after_ms = access.refresh_after_ms,
    };
}

fn loadStoredChatGptCredential(alloc: std.mem.Allocator) !?Credential {
    return loadChatGptCredential(alloc, oauth_transport.unavailable_provider, .stored);
}

fn loadGrokCredential(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    mode: grok_oauth.RefreshMode,
) !?Credential {
    try requireSourceStorage(.grok_subscription);
    var access = (try grok_oauth.loadAccess(alloc, transport, mode)) orelse return null;
    defer access.deinit(alloc);
    const token = access.access_token;
    access.access_token = &.{};
    const account_id = access.account_id;
    access.account_id = &.{};
    return .{
        .token = token,
        .source = .grok_subscription,
        .account_id = account_id,
        .refresh_after_ms = access.refresh_after_ms,
    };
}

fn loadStoredGrokCredential(alloc: std.mem.Allocator) !?Credential {
    return loadGrokCredential(alloc, oauth_transport.unavailable_provider, .stored);
}

fn loadGoogleCredential(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    mode: google_oauth.RefreshMode,
    expected_account: ?[]const u8,
) !?Credential {
    try requireSourceStorage(.google_subscription);
    var access = (try google_oauth.loadAccess(alloc, transport, mode, expected_account)) orelse return null;
    defer access.deinit(alloc);
    const token = access.access_token;
    access.access_token = &.{};
    const account_id = access.account_id;
    access.account_id = &.{};
    return .{
        .token = token,
        .source = .google_subscription,
        .account_id = account_id,
        .refresh_after_ms = access.refresh_after_ms,
    };
}

fn loadStoredGoogleCredential(alloc: std.mem.Allocator) !?Credential {
    return loadGoogleCredential(alloc, oauth_transport.unavailable_provider, .stored, null);
}

fn nonEmptyEnvValue(name: []const u8) ?[]const u8 {
    return nonEmptyValue(io_mod.getenv(name));
}

fn nonEmptyValue(value: ?[]const u8) ?[]const u8 {
    const raw = value orelse return null;
    if (std.mem.trim(u8, raw, " \t\r\n").len == 0) return null;
    return raw;
}

/// What a chat says when an older fx changed the fx login it shares, and fx
/// could not check it is still the person's account (`error.OldFxLoginChanged`).
pub const older_fx_changed_login_message = "An older fx changed the login. Confirm your account to continue.";
/// `older_fx_changed_login_message` in the few words a wait's status row has.
pub const older_fx_changed_login_reason = "An older fx changed the login";
/// `older_fx_changed_login_message`, with the command that confirms it.
pub const older_fx_changed_login_cli_message = older_fx_changed_login_message ++ " Run fx login.";
/// `older_fx_changed_login_message`, with what the terminal's Enter does.
pub const older_fx_changed_login_interactive_message = older_fx_changed_login_message ++ "\npress enter to sign in. Your prompt is saved.";
/// The issuer did not answer fx's check of the fx login's account, which
/// spends no refresh token (`error.UserInfoUnavailable`).
const account_check_unavailable_message = "fx login could not check the account: the sign-in service did not answer.";
pub const account_check_unavailable_cli_message = account_check_unavailable_message ++ " Try again.";
pub const account_check_unavailable_interactive_message = account_check_unavailable_message ++ "\npress enter to retry. Your prompt is saved.";
/// A legacy fx login awaits account verification before fx refreshes or sends
/// with it (`error.FxLoginVerificationRequired`).
pub const fx_login_verification_required_message = "fx login must be verified before use. Run fx login to confirm your account.";
/// A model pick stopped its turn: fx could not prove a login read since the
/// turn began is the turn's account, and the turn's own token could not
/// safely go on (`TurnAccountProof.unproven`).
pub const turn_account_unproven_message = "fx could not confirm the login's account, so this turn stopped.";
pub const turn_account_unproven_restored_message = turn_account_unproven_message ++ "\nYour prompt is back in the composer. Send it again to continue.";
pub const turn_account_unproven_kept_message = turn_account_unproven_message ++ "\nIts completed work is kept. Send a message to continue.";

/// Whether `team_id` or `team_slug` matches `expected_team`.
pub fn teamMatchesExpected(team_id: ?[]const u8, team_slug: ?[]const u8, expected_team: []const u8) bool {
    if (team_id) |id| {
        if (std.mem.eql(u8, expected_team, id)) return true;
    }
    if (team_slug) |slug| {
        if (std.mem.eql(u8, expected_team, slug)) return true;
    }
    return false;
}

fn loadFxLoginCredentialWith(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    binding: ?*oauth_session.RouteBinding,
) !?Credential {
    return loadFxLoginCredentialForAccountWith(alloc, transport, null, null, binding);
}

/// Loads the saved fx login using `binding`, refreshing it when due. When
/// `expected_account_id` is non-null, a missing or mismatched account fails
/// with `error.FxLoginAccountChanged` before returning or redeeming a refresh
/// token. When `expected_team` is non-null, a login whose `team_id` and
/// `team_slug` are missing or match neither fails with
/// `error.CredentialAuthorityChanged` before returning or redeeming a refresh
/// token.
pub fn loadFxLoginCredentialForAccountWith(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    expected_account_id: ?[]const u8,
    expected_team: ?[]const u8,
    binding: ?*oauth_session.RouteBinding,
) !?Credential {
    try requireSourceStorageWith(.fx_login, binding);
    var session = switch (try oauth_session.loadCheckedWith(alloc, binding)) {
        .none => return null,
        // A login whose account fx has not checked is used as it is; a read
        // never asks the issuer to learn it (`learnOldLoginAccount`).
        .use, .learn => |found| found,
        // The old record's login, which an older fx changed since this
        // process's chats used it: the refresh checks whose login it is,
        // under its lock, before a chat sends with it.
        .verify, .changed => return refreshFxLoginCredentialLocked(alloc, transport, .if_needed, expected_account_id, expected_team, binding),
    };
    defer session.deinit(alloc);

    if (expected_account_id) |expected| {
        const actual = session.account_id orelse return error.FxLoginAccountChanged;
        if (!std.mem.eql(u8, expected, actual)) return error.FxLoginAccountChanged;
    }
    if (expected_team) |expected| {
        if (!teamMatchesExpected(session.team_id, session.team_slug, expected)) return error.CredentialAuthorityChanged;
    }

    if (session.expired(io_mod.milliTimestamp())) {
        return refreshFxLoginCredentialLocked(alloc, transport, .if_needed, expected_account_id, expected_team, binding);
    }

    return takeCredentialFromSession(&session, null);
}

fn loadStoredFxLoginCredentialWith(
    alloc: std.mem.Allocator,
    binding: ?*oauth_session.RouteBinding,
) !?Credential {
    const resolution = try probeStoredFxLoginWith(alloc, binding);
    if (resolution.credential) |credential| return credential;
    if (resolution.failure) |failure| return failure.err;
    return null;
}

/// Reads the stored credential of a source fx can refresh, as saved, and
/// never calls the issuer, even for an expired one. Null for every other
/// source and when nothing is stored. The caller owns the result.
pub fn loadStoredSourceWith(
    alloc: std.mem.Allocator,
    source: Source,
    binding: ?*oauth_session.RouteBinding,
) !?Credential {
    if (isGatewaySource(source) and gateway_endpoint.isSet()) return null;
    return switch (source) {
        .fx_login => loadStoredFxLoginCredentialWith(alloc, binding),
        .chatgpt_subscription => loadStoredChatGptCredential(alloc),
        .grok_subscription => loadStoredGrokCredential(alloc),
        .google_subscription => loadStoredGoogleCredential(alloc),
        .vercel_oidc_token, .ai_gateway_api_key, .stored_key, .gemini_api_key, .host_managed, .configured => null,
    };
}

/// Refreshes the saved fx login after the gateway rejected `rejected_token`.
/// The login rotates only while it still holds that token or is past its
/// refresh deadline; when another fx already replaced it, the saved login is
/// returned as it is. Null rotates it whatever it holds.
pub fn refreshFxLoginCredentialWith(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    expected_account_id: ?[]const u8,
    expected_team: ?[]const u8,
    rejected_token: ?[]const u8,
    force: bool,
    binding: ?*oauth_session.RouteBinding,
) !?Credential {
    const mode: FxLoginRefreshMode = if (rejected_token) |token|
        .{ .replace_rejected = token }
    else if (force)
        .force
    else
        .if_needed;
    return refreshFxLoginCredentialLocked(alloc, transport, mode, expected_account_id, expected_team, binding);
}

/// Refreshes the saved Codex login after OpenAI rejected `rejected_token`,
/// as `refreshFxLoginCredential` does for the fx login. Null rotates it
/// whatever it holds.
pub fn refreshChatGptCredential(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    rejected_token: ?[]const u8,
) !?Credential {
    const mode: chatgpt_oauth.RefreshMode = if (rejected_token) |token| .{ .replace_rejected = token } else .force;
    return loadChatGptCredential(alloc, transport, mode);
}

/// Refreshes the saved Grok login after xAI rejected `rejected_token`, as
/// `refreshFxLoginCredential` does for the fx login. Null rotates it
/// whatever it holds.
pub fn refreshGrokCredential(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    rejected_token: ?[]const u8,
) !?Credential {
    const mode: grok_oauth.RefreshMode = if (rejected_token) |token| .{ .replace_rejected = token } else .force;
    return loadGrokCredential(alloc, transport, mode);
}

/// Refreshes the saved Google plan login after Gemini rejected `rejected_token`.
/// Null forces a refresh of the active account regardless of its current token.
/// With `expected_account`, the active account read inside `google-auth.lock`
/// must be that one, or it fails with `error.GoogleAccountChanged`.
pub fn refreshGoogleCredential(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    rejected_token: ?[]const u8,
    expected_account: ?[]const u8,
) !?Credential {
    const mode: google_oauth.RefreshMode = if (rejected_token) |token| .{ .replace_rejected = token } else .force;
    return loadGoogleCredential(alloc, transport, mode, expected_account);
}

/// Loads the saved Google plan login, refreshing it when due, for a caller
/// that holds `expected_account`'s login (`refreshGoogleCredential`).
pub fn loadGoogleCredentialForAccount(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    expected_account: ?[]const u8,
) !?Credential {
    return loadGoogleCredential(alloc, transport, .if_needed, expected_account);
}

fn refreshFxLoginCredentialLocked(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    mode: FxLoginRefreshMode,
    expected_account_id: ?[]const u8,
    expected_team: ?[]const u8,
    binding: ?*oauth_session.RouteBinding,
) !?Credential {
    const started = io_mod.awakeMilliTimestamp();
    var step: FxLoginRefreshStep = .storage;
    return refreshFxLoginCredentialSteps(alloc, transport, mode, expected_account_id, expected_team, binding, started, &step) catch |err| {
        const cancelled = err == error.Cancelled;
        sign_in_trace.record(.refresh, !cancelled, "mode={t} outcome={s} step={t} err={s} ms={d}", .{
            mode,
            if (cancelled) "cancelled" else "failed",
            step,
            @errorName(err),
            io_mod.awakeMilliTimestamp() - started,
        });
        return err;
    };
}

/// `refreshFxLoginCredentialLocked`'s work, which keeps `step` at the step
/// it reached so a failure's record names it.
fn refreshFxLoginCredentialSteps(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    mode: FxLoginRefreshMode,
    expected_account_id: ?[]const u8,
    expected_team: ?[]const u8,
    binding: ?*oauth_session.RouteBinding,
    started: i64,
    step: *FxLoginRefreshStep,
) !?Credential {
    try requireSourceStorageWith(.fx_login, binding);
    step.* = .lock;
    var mutation = (try oauth_session.beginExistingMutationWith(alloc, binding)) orelse {
        sign_in_trace.record(.refresh, true, "mode={t} outcome=no_saved_login step=lock", .{mode});
        return null;
    };
    defer mutation.deinit();

    step.* = .load;
    var session = (try mutation.load(alloc)) orelse {
        sign_in_trace.record(.refresh, true, "mode={t} outcome=no_saved_login step=load", .{mode});
        return null;
    };
    defer session.deinit(alloc);

    if (expected_account_id) |expected| {
        const actual = session.account_id orelse {
            step.* = .account;
            sign_in_trace.record(.refresh, true, "mode={t} outcome=account_missing step=account", .{mode});
            return error.FxLoginAccountChanged;
        };
        if (!std.mem.eql(u8, expected, actual)) {
            step.* = .account;
            sign_in_trace.record(.refresh, true, "mode={t} outcome=account_changed step=account", .{mode});
            return error.FxLoginAccountChanged;
        }
    }
    const old_login = mutation.oldLoginCheck(session);
    if (old_login.use == .changed) {
        step.* = .account;
        sign_in_trace.record(.refresh, true, "mode={t} outcome=old_login_changed step=account", .{mode});
        return error.OldFxLoginChanged;
    }
    if (expected_team) |expected| {
        const effective_team_matches = if (old_login.keep_team) |*kept| blk: {
            if (kept.id == null and kept.slug == null) break :blk false;
            const kept_id = if (kept.id) |*value| value.slice() else null;
            const kept_slug = if (kept.slug) |*value| value.slice() else null;
            break :blk teamMatchesExpected(kept_id, kept_slug, expected);
        } else teamMatchesExpected(session.team_id, session.team_slug, expected);
        if (!effective_team_matches) {
            step.* = .account;
            sign_in_trace.record(.refresh, true, "mode={t} outcome=team_changed step=account", .{mode});
            return error.CredentialAuthorityChanged;
        }
    }

    var refreshed_at_ms: ?i64 = null;
    // The issuer's userinfo endpoint, from the discovery a renewal makes.
    var userinfo: UserInfoEndpoint = .{};
    defer userinfo.deinit(alloc);
    switch (old_login.use) {
        .use, .changed => {},
        .verify => if (!old_login.learn) {
            step.* = .account;
            if (session.expired(io_mod.milliTimestamp())) {
                sign_in_trace.record(.refresh, true, "mode={t} outcome=verification_required step=account", .{mode});
                return error.FxLoginVerificationRequired;
            }
            const did_refresh = try checkOldLoginAccount(alloc, transport, &mutation, &session, old_login, refreshed_at_ms != null);
            if (did_refresh) refreshed_at_ms = io_mod.milliTimestamp();
        },
    }
    const saved_expired = session.expired(io_mod.milliTimestamp());
    if (refreshed_at_ms == null and fxLoginNeedsRotation(mode, session.access_token, saved_expired)) {
        step.* = .issuer;
        try refreshFxSessionKeepingUserInfo(alloc, transport, &mutation, &session, &userinfo);
        refreshed_at_ms = io_mod.milliTimestamp();
    } else if (refreshed_at_ms == null and mode == .replace_rejected) {
        debug_trace.logf("auth", "fx login refresh skipped reason=saved_login_replaced", .{});
    }
    if (old_login.learn and refreshed_at_ms != null) try learnOldLoginAccountWith(alloc, transport, &mutation, &session, userinfo, binding);
    try mutation.useOldLogin(alloc, &session, old_login);
    sign_in_trace.record(.refresh, false, "mode={t} outcome={s} saved_expired={} ms={d}", .{
        mode,
        if (refreshed_at_ms != null) "rotated" else "saved_login_used",
        saved_expired,
        io_mod.awakeMilliTimestamp() - started,
    });
    return takeCredentialFromSession(&session, refreshed_at_ms);
}

/// How far a refresh of the saved fx login got, for its `/trace` record.
const FxLoginRefreshStep = enum { storage, lock, load, account, issuer };

/// Checks whose login the old record holds before this process's chats send
/// with it, under the record's lock, when an older fx wrote the record since
/// fx checked the chats' account: the issuer's userinfo names the account of
/// its access token, which spends no refresh token, so old fx holding the
/// same login is not disturbed. The same account as the chats' saves it in
/// the record, so the next read needs no check. Another account, or one the
/// issuer will not name, is `error.OldFxLoginChanged`, and the chats wait for
/// the person to confirm their account; the record keeps old fx's login.
fn checkOldLoginAccount(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    mutation: *oauth_session.Mutation,
    session: *oauth_session.Session,
    check: oauth_session.OldLoginCheck,
    already_refreshed: bool,
) !bool {
    var renewed = already_refreshed;
    const found: ?[]u8 = while (true) {
        break fxSessionAccount(alloc, transport, mutation, session.*) catch |err| {
            if (err != error.OAuthRequestFailed) return err;
            // A refusal can be the token's alone, such as one the issuer
            // ended early: at most one renewal, under the record's lock, gives
            // a fresh token to check with (`already_refreshed` forbids
            // double-rotation on the same check).
            if (!renewed) {
                renewed = true;
                try refreshFxSession(alloc, transport, mutation, session);
                continue;
            }
            debug_trace.logf("auth", "old login withheld reason=account_unconfirmed", .{});
            return error.OldFxLoginChanged;
        };
    };
    const account = found orelse {
        debug_trace.logf("auth", "old login withheld reason=account_unconfirmed", .{});
        return error.OldFxLoginChanged;
    };
    defer alloc.free(account);
    try mutation.saveOldAccount(alloc, session, account);
    if (check.expectedAccount()) |expected| if (!std.mem.eql(u8, expected, account)) {
        debug_trace.logf("auth", "old login withheld reason=another_account", .{});
        return error.OldFxLoginChanged;
    };
    debug_trace.logf("auth", "old login account checked", .{});
    return renewed and !already_refreshed;
}

/// Readies the old record's login for a team pick, under its lock, before
/// the team list it gives is shown: a login an older fx changed since the
/// chats' account was checked is checked now (`checkOldLoginAccount`), and
/// one whose account fx never learned learns it, so the entries the pick
/// files keep it (`oauth_session.oldRecordEntryAccount`). A pick asks the
/// issuer for its team list anyway; userinfo spends no refresh token. Any
/// other login is left as it is.
pub fn readyOldLoginForPick(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    mutation: *oauth_session.Mutation,
    session: *oauth_session.Session,
) !void {
    const check = mutation.oldLoginCheck(session.*);
    switch (check.use) {
        .use => {},
        .changed => return error.OldFxLoginChanged,
        .verify => {
            var userinfo: UserInfoEndpoint = .{};
            defer userinfo.deinit(alloc);
            if (!check.learn and session.expired(io_mod.milliTimestamp())) {
                return error.FxLoginVerificationRequired;
            }
            var renewed = false;
            if (session.expired(io_mod.milliTimestamp())) {
                try refreshFxSessionKeepingUserInfo(alloc, transport, mutation, session, &userinfo);
                renewed = true;
            }
            if (check.learn) {
                // A renewal's discovery already said where userinfo is, or
                // that there is none; only a pick without one asks for it.
                try learnOldLoginAccountWith(alloc, transport, mutation, session, if (renewed) userinfo else null, null);
            } else {
                _ = try checkOldLoginAccount(alloc, transport, mutation, session, check, renewed);
            }
        },
    }
    try mutation.useOldLogin(alloc, session, check);
}

/// What a model pick may do with a login read after the turn began, as
/// `sameFxLoginAccount` decides.
pub const TurnAccountProof = enum {
    /// The issuer names the new token the turn's account: send it.
    same,
    /// fx cannot prove the new token is the turn's account, but knows the
    /// turn's account, and every later read of the old record is checked
    /// against it (`oauth_session.isProcessOldAccount`): keep the turn's token.
    turn_bound,
    /// fx cannot name the turn's account, or later reads would not check
    /// against it: a 401 could then take another account's login, so the
    /// turn stops.
    unproven,
};

/// Whether `new_token`, a login read after a turn began, such as one an older
/// fx renewed, may replace `turn_token`, the fx login access token the turn
/// sends (`TurnAccountProof`). Userinfo spends no refresh token, and the
/// record is left as it is. A token the issuer will not name, or an issuer
/// with no userinfo, proves nothing; an issuer outage while it names the
/// turn's token is `error.UserInfoUnavailable`. When the process has no
/// old-login account to compare yet (`OldLoginCheck.learn`), the turn's
/// account becomes it, so later reads of the old record check against it
/// (`checkOldLoginAccount`).
pub fn sameFxLoginAccountWith(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    turn_token: []const u8,
    new_token: []const u8,
    binding: ?*oauth_session.RouteBinding,
) !TurnAccountProof {
    try requireSourceStorageWith(.fx_login, binding);
    var mutation = (try oauth_session.beginExistingMutationWith(alloc, binding)) orelse return .unproven;
    defer mutation.deinit();
    var session = (try mutation.load(alloc)) orelse return .unproven;
    defer session.deinit(alloc);
    mutation.restamp();
    var metadata = try oauth.discover(alloc, transport, session.issuer);
    defer metadata.deinit(alloc);
    const endpoint = metadata.userinfo_endpoint orelse return .unproven;
    try oauth_session.validateE2EEndpoint(session.issuer, endpoint);
    mutation.restamp();
    const turn_account = (try namedAccount(alloc, transport, metadata, turn_token)) orelse return .unproven;
    defer alloc.free(turn_account);
    mutation.noteTurnAccount(mutation.oldLoginCheck(session), turn_account);
    mutation.restamp();
    const new_account = namedAccount(alloc, transport, metadata, new_token) catch |err| switch (err) {
        error.UserInfoUnavailable => null,
        else => return err,
    };
    defer if (new_account) |account| alloc.free(account);
    const proof: TurnAccountProof = if (new_account != null and std.mem.eql(u8, turn_account, new_account.?))
        .same
    else if (mutation.holdsOldRecord() and oauth_session.isProcessOldAccountWith(turn_account, binding))
        .turn_bound
    else
        .unproven;
    debug_trace.logf("auth", "turn's fx login account compared proof={t}", .{proof});
    return proof;
}

/// The account the issuer names for `token`, or null when it names none or
/// refuses the token (`oauth.accountOfAccessToken`).
fn namedAccount(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    metadata: oauth.Metadata,
    token: []const u8,
) !?[]u8 {
    return oauth.accountOfAccessToken(alloc, transport, metadata, token) catch |err| switch (err) {
        error.OAuthRequestFailed => null,
        else => err,
    };
}

/// Learns the account of the old record's login after this process renewed
/// it, which it does under the record's lock anyway, so later checks have one
/// to compare (`OldLoginCheck.learn`). It asks the userinfo endpoint the
/// renewal's discovery named, with the fresh token, and never fails the
/// renewal: a login fx cannot learn the account of is used as it is.
fn learnOldLoginAccountWith(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    mutation: *oauth_session.Mutation,
    session: *oauth_session.Session,
    /// The renewal's userinfo endpoint; null asks discovery for it.
    userinfo: ?UserInfoEndpoint,
    binding: ?*oauth_session.RouteBinding,
) !void {
    const lookup = if (userinfo) |endpoint|
        endpoint.accountOf(alloc, transport, mutation, session.*)
    else
        fxSessionAccount(alloc, transport, mutation, session.*);
    const found = lookup catch |err| {
        if (err == error.Cancelled or err == error.OutOfMemory) return err;
        debug_trace.logf("auth", "old login account not learned err={s}", .{@errorName(err)});
        return;
    };
    const account = found orelse {
        oauth_session.noteOldAccountUncheckableWith(binding);
        debug_trace.logf("auth", "old login account not learned reason=no_userinfo", .{});
        return;
    };
    defer alloc.free(account);
    mutation.saveOldAccount(alloc, session, account) catch |err| {
        if (err == error.OutOfMemory) return err;
        debug_trace.logf("auth", "old login account not saved err={s}", .{@errorName(err)});
        return;
    };
    debug_trace.logf("auth", "old login account learned", .{});
}

/// The account the issuer names for `session`'s access token, or null when
/// the issuer names none (`oauth.accountOfAccessToken`).
fn fxSessionAccount(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    mutation: *oauth_session.Mutation,
    session: oauth_session.Session,
) !?[]u8 {
    mutation.restamp();
    // Discovery outages (5xx, 429, or network errors) say nothing about the
    // token itself and must never look like a token refusal.
    var metadata = oauth.discover(alloc, transport, session.issuer) catch |err| switch (err) {
        error.OutOfMemory, error.Cancelled, error.InvalidIssuer, error.InvalidOAuthResponse => return err,
        else => return error.UserInfoUnavailable,
    };
    defer metadata.deinit(alloc);
    const endpoint = metadata.userinfo_endpoint orelse return null;
    try oauth_session.validateE2EEndpoint(session.issuer, endpoint);
    mutation.restamp();
    return oauth.accountOfAccessToken(alloc, transport, metadata, session.access_token) catch |err| switch (err) {
        error.OutOfMemory, error.Cancelled, error.OAuthRequestFailed => return err,
        else => return error.UserInfoUnavailable,
    };
}

/// Whether a refresh in `mode` rotates the saved login, which holds
/// `saved_access_token` and is `saved_expired` when past its refresh deadline.
fn fxLoginNeedsRotation(mode: FxLoginRefreshMode, saved_access_token: []const u8, saved_expired: bool) bool {
    return switch (mode) {
        .if_needed => saved_expired,
        .force => true,
        .replace_rejected => |rejected| oauth.rejectedLoginRotates(saved_access_token, rejected, saved_expired),
    };
}

pub fn refreshFxSession(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    mutation: *oauth_session.Mutation,
    session: *oauth_session.Session,
) !void {
    var userinfo: UserInfoEndpoint = .{};
    defer userinfo.deinit(alloc);
    return refreshFxSessionKeepingUserInfo(alloc, transport, mutation, session, &userinfo);
}

/// The issuer's userinfo endpoint, as a renewal's discovery named it; none
/// when the issuer names none or no renewal ran.
const UserInfoEndpoint = struct {
    url: ?[]u8 = null,
    issuer: ?[]u8 = null,

    fn deinit(self: *UserInfoEndpoint, alloc: std.mem.Allocator) void {
        if (self.url) |value| alloc.free(value);
        if (self.issuer) |value| alloc.free(value);
        self.* = .{};
    }

    fn keep(self: *UserInfoEndpoint, alloc: std.mem.Allocator, metadata: oauth.Metadata) !void {
        self.deinit(alloc);
        const url = metadata.userinfo_endpoint orelse return;
        self.url = try alloc.dupe(u8, url);
        self.issuer = try alloc.dupe(u8, metadata.issuer);
    }

    /// The account the endpoint names for `session`'s access token, or null
    /// when there is no endpoint or it names none.
    fn accountOf(
        self: UserInfoEndpoint,
        alloc: std.mem.Allocator,
        transport: oauth_transport.Provider,
        mutation: *oauth_session.Mutation,
        session: oauth_session.Session,
    ) !?[]u8 {
        const url = self.url orelse return null;
        try oauth_session.validateE2EEndpoint(session.issuer, url);
        mutation.restamp();
        const metadata: oauth.Metadata = .{
            .issuer = self.issuer.?,
            .device_authorization_endpoint = @constCast(""),
            .token_endpoint = @constCast(""),
            .userinfo_endpoint = url,
        };
        return oauth.accountOfAccessToken(alloc, transport, metadata, session.access_token);
    }
};

/// `refreshFxSession`, which also keeps the userinfo endpoint its discovery
/// named in `userinfo`.
fn refreshFxSessionKeepingUserInfo(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    mutation: *oauth_session.Mutation,
    session: *oauth_session.Session,
    userinfo: *UserInfoEndpoint,
) !void {
    try mutation.requireWritable();
    const started = io_mod.awakeMilliTimestamp();
    var progress: IssuerProgress = .{};
    refreshFxSessionSteps(alloc, transport, mutation, session, &progress, userinfo) catch |err| {
        const cancelled = err == error.Cancelled;
        sign_in_trace.record(.issuer, !cancelled, "outcome={s} step={t} err={s} ms={d} login_deleted={}", .{
            if (cancelled) "cancelled" else "failed",
            progress.step,
            @errorName(err),
            io_mod.awakeMilliTimestamp() - started,
            progress.login_deleted,
        });
        return err;
    };
    sign_in_trace.record(.issuer, false, "outcome=rotated ms={d}", .{io_mod.awakeMilliTimestamp() - started});
}

/// `refreshFxSession`'s work, which keeps `progress` at the step it reached
/// and notes when it deleted the saved login.
fn refreshFxSessionSteps(
    alloc: std.mem.Allocator,
    transport: oauth_transport.Provider,
    mutation: *oauth_session.Mutation,
    session: *oauth_session.Session,
    progress: *IssuerProgress,
    userinfo: *UserInfoEndpoint,
) !void {
    const issuer_url = session.issuer;
    // Each request to the issuer has its whole budget from a fresh stamp, so
    // another fx waits for this one however slowly the issuer answers.
    mutation.restamp();
    var metadata = try oauth.discover(alloc, transport, issuer_url);
    defer metadata.deinit(alloc);
    try oauth_session.validateE2EEndpoint(issuer_url, metadata.token_endpoint);
    try userinfo.keep(alloc, metadata);

    progress.step = .token;
    mutation.restamp();
    var refreshed = oauth.refreshToken(
        alloc,
        transport,
        metadata,
        session.client_id,
        session.refresh_token,
    ) catch |err| {
        _ = try settleFailedFxRefresh(alloc, mutation, session, progress, fxRefreshFailure(err), null);
        return err;
    };
    defer refreshed.deinit(alloc);
    progress.step = .save;

    // The issuer always rotates the refresh token, so a reply without one is
    // not a usable reply. A later invalid_grant deletes the login if the
    // issuer spent the saved token.
    const rotated_refresh_token = refreshed.refresh_token orelse {
        _ = try settleFailedFxRefresh(alloc, mutation, session, progress, .malformed_reply, null);
        return error.InvalidOAuthResponse;
    };
    const expires_at_ms = oauth.expiryTimestampMs(
        io_mod.milliTimestamp(),
        refreshed.expires_in,
    ) catch |err| {
        _ = try settleFailedFxRefresh(alloc, mutation, session, progress, fxRefreshFailure(err), rotated_refresh_token);
        return err;
    };

    const replacement = oauth_session.Session{
        .issuer = session.issuer,
        .client_id = session.client_id,
        .access_token = refreshed.access_token,
        .refresh_token = rotated_refresh_token,
        .expires_at_ms = expires_at_ms,
        .scope = if (refreshed.scope.len > 0) refreshed.scope else session.scope,
        .token_type = refreshed.token_type,
        .team_slug = session.team_slug,
        .team_id = session.team_id,
        // The account the login was saved under; a renewal never moves it.
        .account_id = session.account_id,
        // The old record's checked account stays with the renewed tokens.
        .fx_account = session.fx_account,
    };
    mutation.save(alloc, replacement) catch |err| {
        debug_trace.logf("auth", "fx login refresh save failed err={s}", .{@errorName(err)});
        if (err == error.SessionChanged) return error.SessionChanged;
        const settled = try settleFailedFxRefresh(alloc, mutation, session, progress, .save_failed, rotated_refresh_token);
        // The kept login holds the rotated token, so a later refresh can use it.
        if (settled == .keep_with_rotated_token) return error.CredentialRefreshNotSaved;
        return error.CredentialRefreshPersistenceUncertain;
    };

    secret.zeroAndFree(alloc, session.access_token);
    session.access_token = refreshed.access_token;
    refreshed.access_token = &.{};

    secret.zeroAndFree(alloc, session.refresh_token);
    session.refresh_token = rotated_refresh_token;
    refreshed.refresh_token = null;

    if (refreshed.scope.len > 0) {
        alloc.free(session.scope);
        session.scope = refreshed.scope;
        refreshed.scope = &.{};
    }

    alloc.free(session.token_type);
    session.token_type = refreshed.token_type;
    refreshed.token_type = &.{};

    session.expires_at_ms = expires_at_ms;
}

/// How far a request to the issuer got, for its `/trace` record.
const IssuerProgress = struct {
    step: enum { discover, token, save } = .discover,
    login_deleted: bool = false,
};

/// The kind of failure `err` from the fx login's token request is, for
/// `login_plan.afterFailedRefresh`.
fn fxRefreshFailure(err: anyerror) login_plan.RefreshFailure {
    return switch (err) {
        // Strictly HTTP 400 + parsed JSON `error == "invalid_grant"` (`oauth.zig`).
        error.InvalidGrant => .issuer_refused,
        error.InvalidOAuthResponse => .malformed_reply,
        else => .temporary,
    };
}

/// Carries out what `login_plan.afterFailedRefreshFor` says for the saved fx
/// login `session` after a refresh failed, and returns that plan. `rotated` is
/// the refresh token the issuer rotated that nothing has saved, if any.
fn settleFailedFxRefresh(
    alloc: std.mem.Allocator,
    mutation: *oauth_session.Mutation,
    session: *const oauth_session.Session,
    progress: *IssuerProgress,
    failure: login_plan.RefreshFailure,
    rotated: ?[]u8,
) !login_plan.SavedLoginPlan {
    const saved_login = login_plan.afterFailedRefreshFor(failure, rotated != null, mutation.isOldRecord());
    debug_trace.logf("auth", "fx login refresh failed reason={t} saved_login={t}", .{ failure, saved_login });
    switch (saved_login) {
        .clear => {
            try retire_fx_session(alloc, mutation, session);
            progress.login_deleted = true;
        },
        .mark_ended => {
            keepRetiredTeam(alloc, mutation, session);
            mutation.markEnded(alloc) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                return error.OAuthSessionCleanupUncertain;
            };
        },
        .keep => {},
        .keep_with_rotated_token => {
            var kept = session.*;
            kept.refresh_token = rotated.?;
            mutation.save(alloc, kept) catch |err| {
                debug_trace.logf("auth", "fx login rotated refresh token not saved err={s}", .{@errorName(err)});
                if (err == error.SessionChanged) return error.SessionChanged;
                return error.CredentialRefreshPersistenceUncertain;
            };
        },
    }
    return saved_login;
}

fn retire_fx_session(
    alloc: std.mem.Allocator,
    mutation: *oauth_session.Mutation,
    session: *const oauth_session.Session,
) !void {
    keepRetiredTeam(alloc, mutation, session);
    const result = mutation.retire(alloc) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return error.OAuthSessionCleanupUncertain;
    };
    if (result.local_cleanup_failed) return error.OAuthSessionCleanupUncertain;
}

/// A later sign-in, in this fx process or another, starts on the retired
/// login's team; a login without one leaves no older team behind. A failure
/// only changes which team that sign-in starts on, so it is traced, not
/// returned.
fn keepRetiredTeam(
    alloc: std.mem.Allocator,
    mutation: *oauth_session.Mutation,
    session: *const oauth_session.Session,
) void {
    if (oauth_session.hasKeepableTeam(session.team_id, session.team_slug)) {
        mutation.keepTeam(alloc, session.team_id, session.team_slug) catch |err| {
            debug_trace.logf("auth", "retired fx login team not kept err={s}", .{@errorName(err)});
            return;
        };
        debug_trace.logf("auth", "retired fx login team kept", .{});
        return;
    }
    const forgotten = mutation.forgetTeam() catch |err| {
        debug_trace.logf("auth", "kept team not forgotten reason=retired_login_has_no_team err={s}", .{@errorName(err)});
        return;
    };
    if (forgotten) debug_trace.logf("auth", "kept team forgotten reason=retired_login_has_no_team", .{});
}

fn takeCredentialFromSession(session: *oauth_session.Session, refreshed_at_ms: ?i64) Credential {
    const token = session.access_token;
    session.access_token = &.{};
    const team_id = session.team_id;
    session.team_id = null;
    const team_slug = session.team_slug;
    session.team_slug = null;
    // The Vercel account the login was saved under, when the sign-in named
    // one: a login of another account is another authority.
    const account_id = session.account_id;
    session.account_id = null;
    return .{
        .token = token,
        .source = .fx_login,
        .account_id = account_id,
        .team_id = team_id,
        .team_slug = team_slug,
        .refresh_after_ms = credentialRefreshAfterMs(session.expires_at_ms, refreshed_at_ms),
    };
}

pub fn credentialRefreshAfterMs(expires_at_ms: i64, refreshed_at_ms: ?i64) i64 {
    const refresh_after_ms = oauth_session.refresh_deadline_ms(expires_at_ms);
    const refreshed_at = refreshed_at_ms orelse return refresh_after_ms;
    if (refresh_after_ms > refreshed_at) return refresh_after_ms;
    return expires_at_ms;
}

/// Display label shown in diagnostics when authentication is host-managed.
pub const host_managed_auth_label: []const u8 = "host managed";

/// Returns a static warning naming the non-empty AI Gateway environment
/// variable(s) still present after logout, or `null` when neither is set.
pub fn remainingGatewayEnvWarning() ?[]const u8 {
    const has_api_key = if (io_mod.getenv("AI_GATEWAY_API_KEY")) |value| value.len > 0 else false;
    const has_oidc = if (io_mod.getenv("VERCEL_OIDC_TOKEN")) |value| value.len > 0 else false;
    if (has_api_key and has_oidc) {
        return "AI_GATEWAY_API_KEY and VERCEL_OIDC_TOKEN are still set in the environment and will continue to authenticate AI Gateway requests.";
    }
    if (has_api_key) {
        return "AI_GATEWAY_API_KEY is still set in the environment and will continue to authenticate AI Gateway requests.";
    }
    if (has_oidc) {
        return "VERCEL_OIDC_TOKEN is still set in the environment and will continue to authenticate AI Gateway requests.";
    }
    return null;
}

pub fn sourceLabel(source: Source) []const u8 {
    return switch (source) {
        .vercel_oidc_token => "VERCEL_OIDC_TOKEN",
        .ai_gateway_api_key => if (gateway_endpoint.isSet()) gateway_endpoint.source_label else "AI_GATEWAY_API_KEY",
        .fx_login => "fx login",
        .stored_key => if (native_keychain.mayUseKeychain())
            "stored API key (" ++ keychain_backend_label ++ ")"
        else
            "stored API key (" ++ profile_file_backend_label ++ ")",
        .chatgpt_subscription => "Codex subscription",
        .grok_subscription => "Grok subscription",
        .gemini_api_key => "Gemini API key",
        .google_subscription => "Google AI Ultra plan",
        .host_managed => host_managed_auth_label,
        .configured => "configured provider",
    };
}

pub fn sourceRefreshable(source: Source) bool {
    return switch (source) {
        .fx_login, .chatgpt_subscription, .grok_subscription, .google_subscription => true,
        .vercel_oidc_token,
        .ai_gateway_api_key,
        .stored_key,
        .gemini_api_key,
        .host_managed,
        .configured,
        => false,
    };
}

/// Whether a Gateway request must not carry a credential of `source`: while
/// the gateway endpoint setting is there, only the key it names, which loads
/// as `gateway_endpoint_source`, goes to the Gateway. A sign-in saved
/// meanwhile, such as a login's team, waits until the setting is removed.
pub fn gatewayEndpointRefuses(source: ?Source) bool {
    return gateway_endpoint.isSet() and source != gateway_endpoint_source;
}

/// Whether fx reads `source` again after the provider refused it with 401: a
/// source it can refresh, and the gateway endpoint's key, which the gateway's
/// owner can replace in the key file at any time.
pub fn sourceRenewsAfterRejection(source: Source) bool {
    return sourceRefreshable(source) or (source == gateway_endpoint_source and gateway_endpoint.isSet() and gateway_endpoint.requestFile() == null);
}

test "stored key label discloses the backend that answered" {
    const label = storedKeyBackendLabel();
    try std.testing.expect(std.mem.find(u8, sourceLabel(.stored_key), label) != null);
    try std.testing.expect(std.mem.find(u8, unreadableStoreMessage(), label) != null);
    for ([_]Source{ .vercel_oidc_token, .ai_gateway_api_key, .fx_login }) |source| {
        try std.testing.expect(!std.mem.eql(u8, sourceLabel(source), sourceLabel(.stored_key)));
    }

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("FX_DISABLE_KEYCHAIN", "1");
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    try std.testing.expectEqualStrings("profile file", storedKeyBackendLabel());
    try std.testing.expectEqualStrings("stored API key (profile file)", sourceLabel(.stored_key));
    try std.testing.expect(std.mem.find(u8, unreadableStoreMessage(), "profile file") != null);
}

test "missing credential messages use surface commands in preferred order" {
    const cli_login = std.mem.find(u8, missing_credential_message, "fx login").?;
    const cli_api_key = std.mem.find(u8, missing_credential_message, "fx login vercel --api-key").?;
    const cli_env = std.mem.find(u8, missing_credential_message, "AI_GATEWAY_API_KEY").?;

    try std.testing.expect(cli_login < cli_api_key);
    try std.testing.expect(cli_api_key < cli_env);
    try std.testing.expect(std.mem.find(u8, missing_credential_message, "fx setup") == null);

    const tui_login = std.mem.find(u8, missing_interactive_credential_message, "/login").?;
    const tui_setup = std.mem.find(u8, missing_interactive_credential_message, "/provider").?;
    const tui_env = std.mem.find(u8, missing_interactive_credential_message, "AI_GATEWAY_API_KEY").?;

    try std.testing.expect(tui_login < tui_setup);
    try std.testing.expect(tui_setup < tui_env);
}

test "credential gateway team prefers team id" {
    var credential = Credential{
        .token = try std.testing.allocator.dupe(u8, "token"),
        .source = .fx_login,
        .team_id = try std.testing.allocator.dupe(u8, "team_123"),
        .team_slug = try std.testing.allocator.dupe(u8, "vercel-labs"),
    };
    defer credential.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("team_123", credential.gatewayTeam().?);
}

test "catalog access isolates public and authenticated provider credentials" {
    const missing = catalogAccessAt(null, 0);
    try std.testing.expectEqual(CatalogPublicOnlyReason.no_credential, missing.publicOnlyReason().?);
    try std.testing.expect(missing.credentialSource() == null);
    try std.testing.expect(missing.authorizationCredential() == null);
    try std.testing.expect(missing.teamContext() == null);

    const refresh_failed = catalogAccessAfterRefreshFailure(.fx_login);
    try std.testing.expectEqual(CatalogPublicOnlyReason.credential_refresh_failed, refresh_failed.publicOnlyReason().?);
    try std.testing.expectEqual(Source.fx_login, refresh_failed.credentialSource().?);

    const chatgpt = catalogAccessForCredential(
        .chatgpt_subscription,
        "chatgpt-secret",
        "chatgpt-account",
    );
    try std.testing.expectEqual(Source.chatgpt_subscription, chatgpt.credentialSource().?);
    try std.testing.expectEqualStrings("chatgpt-secret", chatgpt.authorizationCredential().?);
    try std.testing.expect(chatgpt.teamContext() == null);
    try std.testing.expect(chatgpt.publicFallbackAfterRejection() == null);

    var grok_credential = Credential{
        .token = try std.testing.allocator.dupe(u8, "grok-secret"),
        .source = .grok_subscription,
        .account_id = try std.testing.allocator.dupe(u8, "acct_grok"),
    };
    defer grok_credential.deinit(std.testing.allocator);
    const grok = catalogAccessAt(grok_credential, 0);
    try std.testing.expectEqualStrings("acct_grok", grok.accountId().?);
    try std.testing.expect(grok.teamContext() == null);

    const rejected: CatalogAccess = .{ .public_only = .{ .authenticated_credential_rejected = .stored_key } };
    try std.testing.expectEqual(CatalogPublicOnlyReason.authenticated_credential_rejected, rejected.publicOnlyReason().?);
    try std.testing.expectEqual(Source.stored_key, rejected.credentialSource().?);
    try std.testing.expect(rejected.authorizationCredential() == null);
    try std.testing.expect(rejected.teamContext() == null);
}

test "selected fx login authorizes its team model catalog" {
    var login = Credential{
        .token = try std.testing.allocator.dupe(u8, "login-token"),
        .source = .fx_login,
        .team_id = try std.testing.allocator.dupe(u8, "team_123"),
    };
    defer login.deinit(std.testing.allocator);

    const access = catalogAccessAt(login, 0);
    try std.testing.expectEqual(Source.fx_login, access.credentialSource().?);
    try std.testing.expect(access.authorizationCredential() != null);
    try std.testing.expectEqualStrings("login-token", access.authorizationCredential().?);
    try std.testing.expectEqualStrings("team_123", access.teamContext().?);
}

test "fx login catalog access requires a fresh credential and selected team" {
    var login = Credential{
        .token = try std.testing.allocator.dupe(u8, "login-token"),
        .source = .fx_login,
        .refresh_after_ms = 10,
    };
    defer login.deinit(std.testing.allocator);

    const expired = catalogAccessAt(login, 10);
    try std.testing.expectEqual(CatalogPublicOnlyReason.fx_login_refresh_required, expired.publicOnlyReason().?);
    try std.testing.expect(expired.authorizationCredential() == null);
    try std.testing.expect(expired.teamContext() == null);

    login.refresh_after_ms = null;
    const missing_team = catalogAccessAt(login, 10);
    try std.testing.expectEqual(CatalogPublicOnlyReason.fx_login_team_required, missing_team.publicOnlyReason().?);
    try std.testing.expect(missing_team.authorizationCredential() == null);
    try std.testing.expect(missing_team.teamContext() == null);
}

test "subscription catalog access never sends refresh-due credentials" {
    for ([_]Source{ .chatgpt_subscription, .grok_subscription }) |source| {
        var credential = Credential{
            .token = try std.testing.allocator.dupe(u8, "expired-subscription-token"),
            .source = source,
            .account_id = try std.testing.allocator.dupe(u8, "acct_123"),
            .refresh_after_ms = 10,
        };
        defer credential.deinit(std.testing.allocator);

        const access = catalogAccessAt(credential, 10);
        try std.testing.expectEqual(
            CatalogPublicOnlyReason.credential_refresh_required,
            access.publicOnlyReason().?,
        );
        try std.testing.expectEqual(source, access.credentialSource().?);
        try std.testing.expect(access.authorizationCredential() == null);
        try std.testing.expect(access.accountId() == null);
    }
}

test "authenticated catalog access carries source and permitted request context" {
    for ([_]Source{ .vercel_oidc_token, .ai_gateway_api_key, .stored_key }) |source| {
        var credential = Credential{
            .token = try std.testing.allocator.dupe(u8, "token"),
            .source = source,
            .team_slug = try std.testing.allocator.dupe(u8, "vercel-labs"),
        };
        defer credential.deinit(std.testing.allocator);

        const authenticated = catalogAccessAt(credential, 0);
        try std.testing.expect(authenticated.publicOnlyReason() == null);
        try std.testing.expectEqual(source, authenticated.credentialSource().?);
        try std.testing.expectEqualStrings("token", authenticated.authorizationCredential().?);
        try std.testing.expectEqualStrings("vercel-labs", authenticated.teamContext().?);

        const fallback = authenticated.publicFallbackAfterRejection().?;
        try std.testing.expectEqual(CatalogPublicOnlyReason.authenticated_credential_rejected, fallback.publicOnlyReason().?);
        try std.testing.expectEqual(source, fallback.credentialSource().?);
        try std.testing.expect(fallback.authorizationCredential() == null);
        try std.testing.expect(fallback.teamContext() == null);
        try std.testing.expect(fallback.publicFallbackAfterRejection() == null);

        const explicit = authenticated.withExplicitAuthority();
        try std.testing.expect(explicit.publicFallbackAfterRejection() == null);
    }
}

test "fresh short-lived credential remains ready for its admitted action" {
    try std.testing.expectEqual(@as(i64, 70_000), credentialRefreshAfterMs(130_000, null));
    try std.testing.expectEqual(@as(i64, 130_000), credentialRefreshAfterMs(130_000, 100_000));
    try std.testing.expectEqual(@as(i64, 140_000), credentialRefreshAfterMs(200_000, 100_000));
}

test "credential clone owns every secret and authority field independently" {
    const alloc = std.testing.allocator;
    var original = Credential{
        .token = try alloc.dupe(u8, "token"),
        .source = .fx_login,
        .account_id = try alloc.dupe(u8, "acct_1"),
        .team_id = try alloc.dupe(u8, "team_1"),
        .team_slug = try alloc.dupe(u8, "team-one"),
        .refresh_after_ms = 100,
    };
    defer original.deinit(alloc);
    var cloned = try original.clone(alloc);
    defer cloned.deinit(alloc);

    try std.testing.expectEqualStrings(original.token, cloned.token);
    try std.testing.expect(original.token.ptr != cloned.token.ptr);
    try std.testing.expectEqualStrings(original.account_id.?, cloned.account_id.?);
    try std.testing.expect(original.account_id.?.ptr != cloned.account_id.?.ptr);
    try std.testing.expectEqualStrings(original.team_id.?, cloned.team_id.?);
    try std.testing.expectEqualStrings(original.team_slug.?, cloned.team_slug.?);
    try std.testing.expectEqual(original.refresh_after_ms, cloned.refresh_after_ms);
}

const CredentialTestEnv = struct {
    alloc: std.mem.Allocator,
    map: std.process.Environ.Map,

    /// Installs exactly `entries`, so anything the resolver reads from the real
    /// environment, `HOME` included, is absent for the duration of the test.
    /// The Keychain is force-disabled: it is keyed by service and account, not
    /// by `HOME`, so without this a fixture session written under a tmp HOME
    /// migrates into the developer's real `FX_OAUTH_SESSION_V1` item and
    /// destroys their fx login.
    fn install(alloc: std.mem.Allocator, entries: []const [2][]const u8) !*CredentialTestEnv {
        const self = try alloc.create(CredentialTestEnv);
        errdefer alloc.destroy(self);
        self.* = .{
            .alloc = alloc,
            .map = std.process.Environ.Map.init(alloc),
        };
        errdefer self.map.deinit();

        try self.map.put("FX_DISABLE_KEYCHAIN", "1");
        for (entries) |entry| try self.map.put(entry[0], entry[1]);
        io_mod.setEnvironMap(&self.map);
        return self;
    }

    fn deinit(self: *CredentialTestEnv) void {
        io_mod.resetEnvironForTest();
        self.map.deinit();
        const alloc = self.alloc;
        alloc.destroy(self);
    }
};

const SecretStoreFixture = struct {
    value: ?[]const u8 = null,
    unreadable: bool = false,
    load_calls: usize = 0,
    presence_calls: usize = 0,

    fn provider(self: *@This()) host.SecretStore {
        return .{
            .context = self,
            .backend_label = "test credential store",
            .presence_fn = presence,
            .load_fn = load,
            .store_fn = store,
            .store_interactive_fn = storeInteractive,
        };
    }

    fn presence(raw_context: ?*anyopaque) host.SecretStorePresence {
        const self: *@This() = @ptrCast(@alignCast(raw_context.?));
        self.presence_calls += 1;
        if (self.unreadable) return .unavailable;
        return if (self.value == null) .missing else .present;
    }

    fn load(
        raw_context: ?*anyopaque,
        alloc: std.mem.Allocator,
    ) host.SecretStoreLoadError!?[]u8 {
        const self: *@This() = @ptrCast(@alignCast(raw_context.?));
        self.load_calls += 1;
        if (self.unreadable) return error.StoredKeyUnreadable;
        const value = self.value orelse return null;
        return try alloc.dupe(u8, value);
    }

    fn store(
        _: ?*anyopaque,
        _: std.mem.Allocator,
        _: []const u8,
    ) host.SecretStoreWriteError!void {
        return error.StoredKeyWriteFailed;
    }

    fn storeInteractive(
        _: ?*anyopaque,
    ) host.SecretStoreWriteError!bool {
        return false;
    }
};

test "source-specific credential loading bypasses generic precedence" {
    const alloc = std.testing.allocator;
    const env = try CredentialTestEnv.install(alloc, &.{
        .{ "VERCEL_OIDC_TOKEN", "oidc-token" },
        .{ "AI_GATEWAY_API_KEY", "api-key" },
    });
    defer env.deinit();

    const resolution = try resolve(alloc, oauth_transport.unavailable_provider, host.unavailable_secret_store, .refresh_if_needed);
    var startup = resolution.credential orelse return error.TestExpectedCredential;
    defer startup.deinit(alloc);
    try std.testing.expectEqualStrings("oidc-token", startup.token);
    try std.testing.expectEqual(Source.vercel_oidc_token, startup.source);

    var api_key = (try loadSource(alloc, oauth_transport.unavailable_provider, host.unavailable_secret_store, .ai_gateway_api_key)).?;
    defer api_key.deinit(alloc);
    try std.testing.expectEqualStrings("api-key", api_key.token);
    try std.testing.expectEqual(Source.ai_gateway_api_key, api_key.source);

    var oidc = (try loadSource(alloc, oauth_transport.unavailable_provider, host.unavailable_secret_store, .vercel_oidc_token)).?;
    defer oidc.deinit(alloc);
    try std.testing.expectEqualStrings("oidc-token", oidc.token);
    try std.testing.expectEqual(Source.vercel_oidc_token, oidc.source);

    try std.testing.expect(try sourceExists(alloc, host.unavailable_secret_store, .ai_gateway_api_key));
    try std.testing.expect(try sourceExists(alloc, host.unavailable_secret_store, .vercel_oidc_token));
    try std.testing.expect(!(try sourceExists(alloc, host.unavailable_secret_store, .stored_key)));
}

test "a remembered choice outranks the environment" {
    const alloc = std.testing.allocator;
    const env = try CredentialTestEnv.install(alloc, &.{
        .{ "VERCEL_OIDC_TOKEN", "oidc-token" },
        .{ "AI_GATEWAY_API_KEY", "api-key" },
    });
    defer env.deinit();

    const resolution = try resolvePreferring(alloc, oauth_transport.unavailable_provider, host.unavailable_secret_store, .refresh_if_needed, .ai_gateway_api_key);
    var credential = resolution.credential orelse return error.TestExpectedCredential;
    defer credential.deinit(alloc);
    try std.testing.expectEqual(Source.ai_gateway_api_key, credential.source);
    try std.testing.expectEqualStrings("api-key", credential.token);
}

test "a remembered fx login never refreshes in stored mode" {
    const alloc = std.testing.allocator;
    const env = try CredentialTestEnv.install(alloc, &.{});
    defer env.deinit();

    // No session exists, so both modes resolve to nothing. What matters is the
    // route taken: `.stored` must reach loadStoredFxLoginCredential, which never
    // performs the network refresh that a diagnostic is forbidden from making.
    for ([_]LoadMode{ .stored, .refresh_if_needed }) |mode| {
        var resolution = try resolvePreferring(alloc, oauth_transport.unavailable_provider, host.unavailable_secret_store, mode, .fx_login);
        defer if (resolution.credential) |*credential| credential.deinit(alloc);
        try std.testing.expect(resolution.credential == null);
    }

    try std.testing.expect((try loadPreferredSourceWith(alloc, oauth_transport.unavailable_provider, host.unavailable_secret_store, .stored, .vercel_oidc_token, null)) == null);
}

test "a remembered choice that no longer resolves never crosses to precedence" {
    const alloc = std.testing.allocator;
    const env = try CredentialTestEnv.install(alloc, &.{
        .{ "AI_GATEWAY_API_KEY", "api-key" },
    });
    defer env.deinit();

    // fx_login is an explicit authority choice. Its absence must not authorize
    // an environment key from a different billing or team boundary.
    var resolution = try resolvePreferring(alloc, oauth_transport.unavailable_provider, host.unavailable_secret_store, .refresh_if_needed, .fx_login);
    defer if (resolution.credential) |*credential| credential.deinit(alloc);
    try std.testing.expect(resolution.credential == null);
}

test "no remembered choice resolves exactly as plain precedence" {
    const alloc = std.testing.allocator;
    const env = try CredentialTestEnv.install(alloc, &.{
        .{ "VERCEL_OIDC_TOKEN", "oidc-token" },
        .{ "AI_GATEWAY_API_KEY", "api-key" },
    });
    defer env.deinit();

    var preferred = try resolvePreferring(alloc, oauth_transport.unavailable_provider, host.unavailable_secret_store, .refresh_if_needed, null);
    defer if (preferred.credential) |*credential| credential.deinit(alloc);
    var plain = try resolve(alloc, oauth_transport.unavailable_provider, host.unavailable_secret_store, .refresh_if_needed);
    defer if (plain.credential) |*credential| credential.deinit(alloc);

    try std.testing.expectEqual(plain.credential.?.source, preferred.credential.?.source);
    try std.testing.expectEqualStrings(plain.credential.?.token, preferred.credential.?.token);
}

test "stored key resolution reads ~/.fx/api-key when FX_DISABLE_KEYCHAIN=1" {
    const native_secret_store = @import("../hosts/native_secret_store.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(home);
    const env = try CredentialTestEnv.install(alloc, &.{
        .{ "HOME", home },
    });
    defer env.deinit();

    const sentinel = "fxsentinel-k1-credentials-file";
    try native_secret_store.provider.store(alloc, sentinel);
    try std.testing.expectEqual(host.SecretStorePresence.present, sourcePresence(native_secret_store.provider, .stored_key));
    try std.testing.expect(try sourceExists(alloc, native_secret_store.provider, .stored_key));

    for ([_]LoadMode{ .stored, .refresh_if_needed }) |mode| {
        var resolution = try resolve(alloc, oauth_transport.unavailable_provider, native_secret_store.provider, mode);
        defer if (resolution.credential) |*credential| credential.deinit(alloc);
        const cred = resolution.credential orelse return error.TestExpectedCredential;
        try std.testing.expectEqual(Source.stored_key, cred.source);
        try std.testing.expectEqualStrings(sentinel, cred.token);
    }

    var preferred = try resolvePreferring(alloc, oauth_transport.unavailable_provider, native_secret_store.provider, .stored, .stored_key);
    defer if (preferred.credential) |*credential| credential.deinit(alloc);
    const preferred_cred = preferred.credential orelse return error.TestExpectedCredential;
    try std.testing.expectEqual(Source.stored_key, preferred_cred.source);
    try std.testing.expectEqualStrings(sentinel, preferred_cred.token);
}

test "credential resolution loads a stored key only through the injected host port" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(home);
    const env = try CredentialTestEnv.install(alloc, &.{.{ "HOME", home }});
    defer env.deinit();
    var store_fixture = SecretStoreFixture{ .value = "injected-test-value" };

    var resolution = try resolve(
        alloc,
        oauth_transport.unavailable_provider,
        store_fixture.provider(),
        .stored,
    );
    defer if (resolution.credential) |*credential| credential.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), store_fixture.load_calls);
    try std.testing.expectEqual(StoredKeyReadStatus.not_attempted, resolution.stored_key_status);
    try std.testing.expectEqual(Source.stored_key, resolution.credential.?.source);
    try std.testing.expectEqualStrings("injected-test-value", resolution.credential.?.token);
}

test "stored key existence never loads secret bytes" {
    const alloc = std.testing.allocator;
    const env = try CredentialTestEnv.install(alloc, &.{});
    defer env.deinit();
    var store_fixture = SecretStoreFixture{ .value = "presence-only-secret" };

    try std.testing.expect(try sourceExists(
        alloc,
        store_fixture.provider(),
        .stored_key,
    ));
    try std.testing.expectEqual(@as(usize, 0), store_fixture.load_calls);
    try std.testing.expectEqual(@as(usize, 1), store_fixture.presence_calls);
}

test "credential source presence reads metadata without parsing session secrets" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), ".fx");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(home);
    const env = try CredentialTestEnv.install(alloc, &.{.{ "HOME", home }});
    defer env.deinit();

    const cases = [_]struct {
        source: Source,
        file_name: []const u8,
    }{
        .{ .source = .fx_login, .file_name = profile_paths.auth_file_name },
        .{ .source = .chatgpt_subscription, .file_name = profile_paths.chatgpt_auth_file_name },
        .{ .source = .grok_subscription, .file_name = profile_paths.grok_auth_file_name },
    };
    for (cases) |case| {
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const relative_path = try std.mem.print(
            &path_buffer,
            ".fx/{s}",
            .{case.file_name},
        );
        var file = try tmp.dir.createFile(io_mod.getIo(), relative_path, .{
            .truncate = true,
            .permissions = std.Io.File.Permissions.fromMode(0o600),
        });
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "not valid session JSON");

        try std.testing.expectEqual(
            host.SecretStorePresence.present,
            sourcePresence(host.unavailable_secret_store, case.source),
        );
        try file.setPermissions(
            io_mod.getIo(),
            std.Io.File.Permissions.fromMode(0o644),
        );
        try std.testing.expectEqual(
            host.SecretStorePresence.unavailable,
            sourcePresence(host.unavailable_secret_store, case.source),
        );
    }
}

test "credential resolution preserves unreadable store classification" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(home);
    const env = try CredentialTestEnv.install(alloc, &.{.{ "HOME", home }});
    defer env.deinit();
    var store_fixture = SecretStoreFixture{ .unreadable = true };

    const resolution = try resolve(
        alloc,
        oauth_transport.unavailable_provider,
        store_fixture.provider(),
        .stored,
    );

    try std.testing.expectEqual(@as(usize, 1), store_fixture.load_calls);
    try std.testing.expect(resolution.credential == null);
    try std.testing.expectEqual(StoredKeyReadStatus.unavailable, resolution.stored_key_status);
}

test "a failed fx-login refresh fails closed without falling through to the stored key" {
    const alloc = std.testing.allocator;
    var fixture = try ExpiredFxLoginFixture.install(alloc);
    defer fixture.deinit();
    var store_fixture = SecretStoreFixture{ .value = "stored-key-that-works" };

    // A failed fx login must fail closed and never cross to `stored_key`.
    var resolution = try resolve(
        alloc,
        oauth_transport.unavailable_provider,
        store_fixture.provider(),
        .refresh_if_needed,
    );
    defer if (resolution.credential) |*credential| credential.deinit(alloc);

    try std.testing.expect(resolution.credential == null);
    try std.testing.expectEqual(FxLoginReadStatus.unavailable, resolution.fx_login_status);
    try std.testing.expectEqual(StoredKeyReadStatus.not_attempted, resolution.stored_key_status);
    try std.testing.expectEqual(@as(usize, 0), store_fixture.load_calls);
    try std.testing.expect(resolution.failure != null);
    try std.testing.expectEqual(Source.fx_login, resolution.failure.?.source);
}

test "a failed fx-login refresh is still reported when nothing else resolves" {
    const alloc = std.testing.allocator;
    var fixture = try ExpiredFxLoginFixture.install(alloc);
    defer fixture.deinit();
    var store_fixture = SecretStoreFixture{};

    // Failing closed preserves why the login was silent without probing stored_key.
    var resolution = try resolve(
        alloc,
        oauth_transport.unavailable_provider,
        store_fixture.provider(),
        .refresh_if_needed,
    );
    defer if (resolution.credential) |*credential| credential.deinit(alloc);

    try std.testing.expect(resolution.credential == null);
    try std.testing.expectEqual(FxLoginReadStatus.unavailable, resolution.fx_login_status);
    try std.testing.expectEqual(StoredKeyReadStatus.not_attempted, resolution.stored_key_status);
}

/// A HOME holding an fx login whose session is expired and whose refresh token
/// the issuer rejects, which is what an expired or revoked login looks like on
/// disk. Paired with `oauth_transport.unavailable_provider`, the refresh fails.
const ExpiredFxLoginFixture = struct {
    fn install(alloc: std.mem.Allocator) !SavedLoginFixture {
        return savedFxLogin(alloc, "access", "rejected-refresh", 1);
    }
};

const FxLoginRefreshProbe = struct {
    /// The token request's HTTP status, which sets its disposition as every
    /// transport does: `accepted` only for a 200.
    token_status: u16 = 200,
    token_body: []const u8,
    auth_path_to_make_read_only: ?[]const u8 = null,
    /// Replaced by a folder during the token request, so neither saving the
    /// rotated login nor deleting it can work.
    auth_path_to_make_folder: ?[]const u8 = null,
    calls: usize = 0,

    fn provider(self: *FxLoginRefreshProbe) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(
        raw: ?*anyopaque,
        alloc: std.mem.Allocator,
        request: oauth_transport.Request,
    ) !oauth_transport.Response {
        const self: *FxLoginRefreshProbe = @ptrCast(@alignCast(raw.?));
        const response_body = switch (self.calls) {
            0 => blk: {
                if (request.method != .get) return error.UnexpectedOAuthRequest;
                break :blk "{\"issuer\":\"https://vercel.com\",\"device_authorization_endpoint\":\"https://vercel.com/oauth/device\",\"token_endpoint\":\"https://vercel.com/oauth/token\"}";
            },
            1 => blk: {
                if (request.method != .post_form) return error.UnexpectedOAuthRequest;
                if (self.auth_path_to_make_read_only) |auth_path| {
                    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), auth_path, .{ .mode = .read_write });
                    defer file.close(io_mod.getIo());
                    try file.setPermissions(
                        io_mod.getIo(),
                        std.Io.File.Permissions.fromMode(0o400),
                    );
                }
                if (self.auth_path_to_make_folder) |auth_path| {
                    try std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), auth_path);
                    try std.Io.Dir.createDirAbsolute(io_mod.getIo(), auth_path, .default_dir);
                    var inside = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), auth_path, .{});
                    defer inside.close(io_mod.getIo());
                    try inside.writeFile(io_mod.getIo(), .{ .sub_path = "keep", .data = "x" });
                }
                break :blk self.token_body;
            },
            else => return error.UnexpectedOAuthRequest,
        };
        const status: u16 = if (self.calls == 0) 200 else self.token_status;
        self.calls += 1;
        return .{
            .disposition = if (status == 200) .accepted else .rejected,
            .status = status,
            .body = try alloc.dupe(u8, response_body),
        };
    }
};

test "the stored fx login is read as saved, without a refresh" {
    const alloc = std.testing.allocator;
    var fixture = try ExpiredFxLoginFixture.install(alloc);
    defer fixture.deinit();

    // The session is expired, and the issuer is unreachable: a refresh would fail.
    var stored = (try loadStoredSourceWith(alloc, .fx_login, null)).?;
    defer stored.deinit(alloc);
    try std.testing.expectEqualStrings("access", stored.token);
    try std.testing.expectEqual(Source.fx_login, stored.source);
    try std.testing.expectEqualStrings("team-id", stored.gatewayTeam().?);

    var persisted = (try oauth_session.load(alloc)).?;
    defer persisted.deinit(alloc);
    try std.testing.expectEqualStrings("rejected-refresh", persisted.refresh_token);

    for ([_]Source{ .vercel_oidc_token, .ai_gateway_api_key, .stored_key, .gemini_api_key, .host_managed, .configured }) |source| {
        try std.testing.expect((try loadStoredSourceWith(alloc, source, null)) == null);
    }
}

/// A HOME holding one saved login file, as another fx would have left it:
/// `login` written as JSON to `~/.fx/<file_name>`.
const SavedLoginFixture = struct {
    alloc: std.mem.Allocator,
    tmp: std.testing.TmpDir,
    env: *CredentialTestEnv,
    home: []u8,
    auth_path: []u8,

    fn install(alloc: std.mem.Allocator, file_name: []const u8, login: anytype) !SavedLoginFixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
        errdefer alloc.free(home);
        const relative_path = try std.Io.Dir.path.join(alloc, &.{ ".fx", file_name });
        defer alloc.free(relative_path);
        try tmp.dir.createDirPath(io_mod.getIo(), std.Io.Dir.path.dirname(relative_path).?);
        const auth_path = try std.Io.Dir.path.join(alloc, &.{ home, ".fx", file_name });
        errdefer alloc.free(auth_path);

        var body: std.Io.Writer.Allocating = .init(alloc);
        defer body.deinit();
        try text_utils.writeJsonCompact(login, &body.writer);
        var file = try std.Io.Dir.createFileAbsolute(io_mod.getIo(), auth_path, .{
            .truncate = true,
            .permissions = std.Io.File.Permissions.fromMode(0o600),
        });
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), body.written());

        const env = try CredentialTestEnv.install(alloc, &.{.{ "HOME", home }});
        return .{ .alloc = alloc, .tmp = tmp, .env = env, .home = home, .auth_path = auth_path };
    }

    /// Writes `text` at `relative_path` under the profile, making its folder.
    fn writeProfileFile(self: *const SavedLoginFixture, relative_path: []const u8, text: []const u8) !void {
        const path = try std.Io.Dir.path.join(self.alloc, &.{ self.home, ".fx", relative_path });
        defer self.alloc.free(path);
        try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), std.Io.Dir.path.dirname(path).?);
        var file = try std.Io.Dir.createFileAbsolute(io_mod.getIo(), path, .{ .truncate = true, .permissions = std.Io.File.Permissions.fromMode(0o600) });
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), text);
    }

    fn readSaved(self: *const SavedLoginFixture) ![]u8 {
        var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), self.auth_path, .{});
        defer file.close(io_mod.getIo());
        return io_mod.readFileToEnd(self.alloc, &file, 64 * 1024);
    }

    fn deinit(self: *SavedLoginFixture) void {
        self.env.deinit();
        self.alloc.free(self.auth_path);
        self.alloc.free(self.home);
        self.tmp.cleanup();
    }
};

/// An fx login whose saved tokens and expiry the test chooses, in the login
/// store as the last key: the entry `team-id` names the credential
/// `cfixture`, and `auth_path` is that credential, which holds the tokens.
fn savedFxLogin(alloc: std.mem.Allocator, access_token: []const u8, refresh_token: []const u8, expires_at_ms: i64) !SavedLoginFixture {
    var fixture = try SavedLoginFixture.install(alloc, "credentials/cfixture.json", .{
        .version = 2,
        .issuer = "https://vercel.com",
        .client_id = "client",
        .access_token = access_token,
        .refresh_token = refresh_token,
        .expires_at_ms = expires_at_ms,
        .scope = "openid offline_access",
        .token_type = "Bearer",
    });
    errdefer fixture.deinit();
    try fixture.writeProfileFile("logins/team-id.json", "{\"version\":2,\"team_id\":\"team-id\",\"team_slug\":\"team-slug\",\"credential\":\"cfixture\"}\n");
    try fixture.writeProfileFile("logins.json", "{\"version\":2,\"last\":\"team-id\",\"keys\":[\"team-id\"]}\n");
    return fixture;
}

const rotated_fx_login_body = "{\"access_token\":\"rotated-access\",\"refresh_token\":\"rotated-refresh\",\"expires_in\":3600,\"scope\":\"openid offline_access\",\"token_type\":\"Bearer\"}";

/// Forces a refresh of the fixture's login after the gateway rejected
/// `rejected`, and checks that it rotated exactly when `rotates`: the issuer
/// was asked and the new token returned and saved, or else the saved login
/// was returned untouched.
fn expectReplaceRejected(fixture: *const SavedLoginFixture, saved: []const u8, rejected: []const u8, rotates: bool) !void {
    const alloc = fixture.alloc;
    const before = try fixture.readSaved();
    defer alloc.free(before);
    var refresh = FxLoginRefreshProbe{ .token_body = rotated_fx_login_body };
    var credential = (try refreshFxLoginCredentialWith(alloc, refresh.provider(), null, null, rejected, true, null)) orelse return error.TestUnexpectedResult;
    defer credential.deinit(alloc);
    const after = try fixture.readSaved();
    defer alloc.free(after);
    if (rotates) {
        try std.testing.expectEqual(@as(usize, 2), refresh.calls);
        try std.testing.expectEqualStrings("rotated-access", credential.token);
        try std.testing.expect(std.mem.find(u8, after, "rotated-access") != null);
    } else {
        try std.testing.expectEqual(@as(usize, 0), refresh.calls);
        try std.testing.expectEqualStrings(saved, credential.token);
        try std.testing.expectEqualStrings(before, after);
    }
}

const hour_ms: i64 = 60 * 60 * 1000;

test "a forced fx login refresh after a 401 uses the login another fx saved" {
    var fixture = try savedFxLogin(std.testing.allocator, "saved-by-another-fx", "saved-refresh", io_mod.milliTimestamp() + hour_ms);
    defer fixture.deinit();
    try expectReplaceRejected(&fixture, "saved-by-another-fx", "rejected-access", false);
}

test "a forced fx login refresh after a 401 rotates the saved login that holds the rejected token" {
    var fixture = try savedFxLogin(std.testing.allocator, "rejected-access", "saved-refresh", io_mod.milliTimestamp() + hour_ms);
    defer fixture.deinit();
    try expectReplaceRejected(&fixture, "rejected-access", "rejected-access", true);
}

test "a forced fx login refresh after a 401 rotates a replaced login past its refresh deadline" {
    // The refresh deadline is a minute before expiry (oauth_session expiry_skew_ms).
    var fixture = try savedFxLogin(std.testing.allocator, "saved-by-another-fx", "saved-refresh", io_mod.milliTimestamp() + 30 * 1000);
    defer fixture.deinit();
    try expectReplaceRejected(&fixture, "saved-by-another-fx", "rejected-access", true);
}

/// A token from a two-letter alphabet, so that equal tokens, prefixes, and
/// tokens one byte longer come up often.
fn fuzzLoginToken(smith: *std.testing.Smith, buf: []u8) []const u8 {
    const len: usize = smith.valueRangeAtMost(u8, 1, @intCast(buf.len));
    for (buf[0..len]) |*byte| byte.* = if (smith.value(bool)) 'a' else 'b';
    return buf[0..len];
}

/// A saved login and the token its provider rejected, drawn for the
/// replace-rejected fuzz targets. Its tokens point into its own buffers, so it
/// is drawn in place and never copied.
const FuzzRejectedLogin = struct {
    saved_buf: [8]u8 = undefined,
    rejected_buf: [9]u8 = undefined,
    saved: []const u8 = "",
    rejected: []const u8 = "",
    expires_at_ms: i64 = 0,
    expired: bool = false,

    fn draw(self: *FuzzRejectedLogin, smith: *std.testing.Smith) void {
        self.saved = fuzzLoginToken(smith, &self.saved_buf);
        self.rejected = switch (smith.valueRangeAtMost(u8, 0, 3)) {
            0 => self.saved,
            1 => self.saved[0..smith.valueRangeAtMost(u8, 0, @intCast(self.saved.len - 1))],
            2 => blk: {
                @memcpy(self.rejected_buf[0..self.saved.len], self.saved);
                self.rejected_buf[self.saved.len] = if (smith.value(bool)) 'a' else 'b';
                break :blk self.rejected_buf[0 .. self.saved.len + 1];
            },
            else => fuzzLoginToken(smith, &self.rejected_buf),
        };
        // Clear of the refresh deadline a minute before expiry, on either
        // side, so the milliseconds the refresh itself takes can't move it.
        self.expired = smith.value(bool);
        const offset_ms: i64 = if (self.expired)
            smith.valueRangeAtMost(i64, -hour_ms, 59 * 1000)
        else
            smith.valueRangeAtMost(i64, 61 * 1000, hour_ms);
        self.expires_at_ms = io_mod.milliTimestamp() + offset_ms;
    }

    /// Whether a forced refresh after the 401 must rotate the saved login.
    fn rotates(self: *const FuzzRejectedLogin) bool {
        return self.expired or std.mem.eql(u8, self.saved, self.rejected);
    }
};

/// The reads of `fuzzLoginToken` that draw `token`, a word of `a` and `b`.
fn loginTokenSeed(comptime token: []const u8) [1 + token.len]@import("fuzz_seed").Read {
    const fuzz_seed = @import("fuzz_seed");
    return comptime reads: {
        var reads: [1 + token.len]fuzz_seed.Read = undefined;
        reads[0] = .{ .int = token.len };
        for (token, reads[1..]) |byte, *read| {
            if (byte != 'a' and byte != 'b') @compileError("a login token seed holds only a and b: " ++ token);
            read.* = fuzz_seed.value(bool, byte == 'a');
        }
        break :reads reads;
    };
}

/// An input that `FuzzRejectedLogin.draw` reads as the saved token `saved`, the rejected token drawn by
/// `rejected` (its kind, then what that kind reads), and an expiry `offset_ms` from now.
fn rejectedLoginSeed(comptime saved: []const u8, comptime rejected: []const @import("fuzz_seed").Read, comptime expired: bool, comptime offset_ms: i64) []const @import("fuzz_seed").Read {
    const fuzz_seed = @import("fuzz_seed");
    return comptime reads: {
        const all = loginTokenSeed(saved) ++ rejected[0..rejected.len].* ++ [_]fuzz_seed.Read{ fuzz_seed.value(bool, expired), fuzz_seed.ranged(i64, offset_ms) };
        break :reads &all;
    };
}

/// A saved login and its rejected token in each way `FuzzRejectedLogin.draw` can draw them.
const rejected_login_seeds = seeds: {
    const fuzz_seed = @import("fuzz_seed");
    const half_hour_ms = 30 * 60 * 1000;
    break :seeds [_][]const fuzz_seed.Read{
        // The saved token itself, not yet expired: the refresh rotates it.
        rejectedLoginSeed("abab", &.{.{ .int = 0 }}, false, half_hour_ms),
        // A prefix of it, and one byte longer: the saved login is someone else's newer one, and stays.
        rejectedLoginSeed("abab", &.{ .{ .int = 1 }, .{ .int = 2 } }, false, half_hour_ms),
        rejectedLoginSeed("ab", &.{ .{ .int = 2 }, fuzz_seed.value(bool, true) }, false, 2 * 60 * 1000),
        // Another token while the saved login has expired: it rotates.
        rejectedLoginSeed("ab", &([_]fuzz_seed.Read{.{ .int = 3 }} ++ loginTokenSeed("bb")), true, -half_hour_ms),
        // An equal token drawn on its own, with the expiry 59 s away: a second past the refresh deadline.
        rejectedLoginSeed("a", &([_]fuzz_seed.Read{.{ .int = 3 }} ++ loginTokenSeed("a")), true, 59 * 1000),
    };
};

/// `rejected_login_seeds` as inputs of the fx login target, after the empty input.
fn fxLoginSeeds() [1 + rejected_login_seeds.len][]const u8 {
    return comptime seeds: {
        var out: [1 + rejected_login_seeds.len][]const u8 = undefined;
        out[0] = "";
        for (rejected_login_seeds, out[1..]) |reads, *seed| seed.* = @import("fuzz_seed").encode(reads);
        break :seeds out;
    };
}

/// `rejected_login_seeds` as inputs of the subscription target, each for Codex and for Grok, after the empty input.
fn subscriptionSeeds() [1 + 2 * rejected_login_seeds.len][]const u8 {
    const fuzz_seed = @import("fuzz_seed");
    return comptime seeds: {
        var out: [1 + 2 * rejected_login_seeds.len][]const u8 = undefined;
        out[0] = "";
        for (rejected_login_seeds, 0..) |reads, i| {
            out[1 + 2 * i] = fuzz_seed.encode(&([_]fuzz_seed.Read{fuzz_seed.value(bool, true)} ++ reads[0..reads.len].*));
            out[2 + 2 * i] = fuzz_seed.encode(&([_]fuzz_seed.Read{fuzz_seed.value(bool, false)} ++ reads[0..reads.len].*));
        }
        break :seeds out;
    };
}

fn fuzzFxLoginReplaceRejected(_: void, smith: *std.testing.Smith) !void {
    var drawn: FuzzRejectedLogin = .{};
    drawn.draw(smith);
    var fixture = try savedFxLogin(std.testing.allocator, drawn.saved, "saved-refresh", drawn.expires_at_ms);
    defer fixture.deinit();
    try expectReplaceRejected(&fixture, drawn.saved, drawn.rejected, drawn.rotates());
}

test "a forced fx login refresh rotates only a rejected or expired saved login on fuzzed tokens and deadlines" {
    try @import("fuzz_seed").expectSeedsReadWhole({}, fuzzFxLoginReplaceRejected, &fxLoginSeeds());
    try std.testing.fuzz({}, fuzzFxLoginReplaceRejected, .{
        .corpus = &(fxLoginSeeds() ++ @import("fuzz_corpus").fx_login_replace_rejected.*),
    });
}

const Subscription = enum { codex, grok };

/// A Codex or Grok subscription login whose saved access token and expiry the
/// test chooses.
fn savedSubscriptionLogin(alloc: std.mem.Allocator, which: Subscription, access_token: []const u8, expires_at_ms: i64) !SavedLoginFixture {
    const file_name = switch (which) {
        .codex => profile_paths.chatgpt_auth_file_name,
        .grok => profile_paths.grok_auth_file_name,
    };
    return SavedLoginFixture.install(alloc, file_name, .{
        .version = 1,
        .access_token = access_token,
        .refresh_token = "saved-refresh",
        .expires_at_ms = expires_at_ms,
        .account_id = "acct_fixture",
    });
}

/// The Codex token the probe hands out: a JWT whose claim names acct_fixture.
const rotated_codex_access = "header.eyJodHRwczovL2FwaS5vcGVuYWkuY29tL2F1dGgiOnsiY2hhdGdwdF9hY2NvdW50X2lkIjoiYWNjdF9maXh0dXJlIn19.rotated";
const rotated_grok_access = "grok-rotated";

/// Answers a Codex or Grok refresh with a rotated login for acct_fixture, and
/// Grok's userinfo with that account.
const SubscriptionRefreshProbe = struct {
    which: Subscription,
    token_calls: usize = 0,

    fn provider(self: *SubscriptionRefreshProbe) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn rotatedAccess(which: Subscription) []const u8 {
        return switch (which) {
            .codex => rotated_codex_access,
            .grok => rotated_grok_access,
        };
    }

    fn execute(raw: ?*anyopaque, alloc: std.mem.Allocator, request: oauth_transport.Request) !oauth_transport.Response {
        const self: *SubscriptionRefreshProbe = @ptrCast(@alignCast(raw.?));
        const body = switch (request.method) {
            .get => try alloc.dupe(u8, "{\"sub\":\"acct_fixture\"}"),
            .post_form, .post_json => blk: {
                self.token_calls += 1;
                break :blk try alloc.print(
                    "{{\"access_token\":\"{s}\",\"refresh_token\":\"rotated-refresh\",\"expires_in\":3600}}",
                    .{rotatedAccess(self.which)},
                );
            },
        };
        return .{ .disposition = .accepted, .body = body };
    }
};

/// Forces a refresh of the fixture's subscription login after the provider
/// rejected `rejected`, and checks that it rotated exactly when `rotates`.
fn expectSubscriptionReplaceRejected(fixture: *const SavedLoginFixture, which: Subscription, saved: []const u8, rejected: []const u8, rotates: bool) !void {
    const alloc = fixture.alloc;
    const before = try fixture.readSaved();
    defer alloc.free(before);
    var refresh = SubscriptionRefreshProbe{ .which = which };
    var credential = (switch (which) {
        .codex => try refreshChatGptCredential(alloc, refresh.provider(), rejected),
        .grok => try refreshGrokCredential(alloc, refresh.provider(), rejected),
    }) orelse return error.TestUnexpectedResult;
    defer credential.deinit(alloc);
    const after = try fixture.readSaved();
    defer alloc.free(after);
    if (rotates) {
        try std.testing.expectEqual(@as(usize, 1), refresh.token_calls);
        try std.testing.expectEqualStrings(SubscriptionRefreshProbe.rotatedAccess(which), credential.token);
        try std.testing.expect(std.mem.find(u8, after, "rotated-refresh") != null);
    } else {
        try std.testing.expectEqual(@as(usize, 0), refresh.token_calls);
        try std.testing.expectEqualStrings(saved, credential.token);
        try std.testing.expectEqualStrings(before, after);
    }
}

test "a forced Codex or Grok refresh after a 401 uses the login another fx saved" {
    for ([_]Subscription{ .codex, .grok }) |which| {
        var fixture = try savedSubscriptionLogin(std.testing.allocator, which, "saved-by-another-fx", io_mod.milliTimestamp() + hour_ms);
        defer fixture.deinit();
        try expectSubscriptionReplaceRejected(&fixture, which, "saved-by-another-fx", "rejected-access", false);
    }
}

test "a forced Codex or Grok refresh after a 401 rotates the saved login that holds the rejected token" {
    for ([_]Subscription{ .codex, .grok }) |which| {
        var fixture = try savedSubscriptionLogin(std.testing.allocator, which, "rejected-access", io_mod.milliTimestamp() + hour_ms);
        defer fixture.deinit();
        try expectSubscriptionReplaceRejected(&fixture, which, "rejected-access", "rejected-access", true);
    }
}

test "a forced Codex or Grok refresh after a 401 rotates a replaced login past its refresh deadline" {
    // The refresh deadline is a minute before expiry (subscription_session expiry_skew_ms).
    for ([_]Subscription{ .codex, .grok }) |which| {
        var fixture = try savedSubscriptionLogin(std.testing.allocator, which, "saved-by-another-fx", io_mod.milliTimestamp() + 30 * 1000);
        defer fixture.deinit();
        try expectSubscriptionReplaceRejected(&fixture, which, "saved-by-another-fx", "rejected-access", true);
    }
}

fn fuzzSubscriptionReplaceRejected(_: void, smith: *std.testing.Smith) !void {
    const which: Subscription = if (smith.value(bool)) .codex else .grok;
    var drawn: FuzzRejectedLogin = .{};
    drawn.draw(smith);
    var fixture = try savedSubscriptionLogin(std.testing.allocator, which, drawn.saved, drawn.expires_at_ms);
    defer fixture.deinit();
    try expectSubscriptionReplaceRejected(&fixture, which, drawn.saved, drawn.rejected, drawn.rotates());
}

test "a forced Codex or Grok refresh rotates only a rejected or expired saved login on fuzzed tokens and deadlines" {
    try @import("fuzz_seed").expectSeedsReadWhole({}, fuzzSubscriptionReplaceRejected, &subscriptionSeeds());
    try std.testing.fuzz({}, fuzzSubscriptionReplaceRejected, .{
        .corpus = &(subscriptionSeeds() ++ @import("fuzz_corpus").subscription_replace_rejected.*),
    });
}

/// A Codex or Grok token endpoint that refuses every refresh with `status`
/// and an `invalid_grant` body, and counts the refreshes it gets.
const RefusingSubscriptionIssuer = struct {
    status: u16,
    token_calls: usize = 0,

    fn provider(self: *RefusingSubscriptionIssuer) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(raw: ?*anyopaque, alloc: std.mem.Allocator, request: oauth_transport.Request) !oauth_transport.Response {
        const self: *RefusingSubscriptionIssuer = @ptrCast(@alignCast(raw.?));
        if (request.method == .get) return error.UnexpectedOAuthRequest;
        self.token_calls += 1;
        return .{ .disposition = .rejected, .status = self.status, .body = try alloc.dupe(u8, "{\"error\":\"invalid_grant\"}") };
    }
};

/// Refreshes the saved Codex or Grok login through `transport`, whatever it holds.
fn forceSubscriptionRefresh(alloc: std.mem.Allocator, which: Subscription, transport: oauth_transport.Provider) !?Credential {
    return switch (which) {
        .codex => refreshChatGptCredential(alloc, transport, null),
        .grok => refreshGrokCredential(alloc, transport, null),
    };
}

test "a Codex or Grok refresh refused with a 429 or a 5xx keeps the saved login, whatever its body says" {
    const alloc = std.testing.allocator;
    for ([_]Subscription{ .codex, .grok }) |which| {
        const request_failed: anyerror = switch (which) {
            .codex => error.ChatGptOAuthRequestFailed,
            .grok => error.GrokOAuthRequestFailed,
        };
        for ([_]u16{ 429, 502 }) |status| {
            var fixture = try savedSubscriptionLogin(alloc, which, "saved-access", io_mod.milliTimestamp() + hour_ms);
            defer fixture.deinit();
            const saved = try fixture.readSaved();
            defer alloc.free(saved);
            var issuer: RefusingSubscriptionIssuer = .{ .status = status };
            try std.testing.expectError(request_failed, forceSubscriptionRefresh(alloc, which, issuer.provider()));
            try std.testing.expectEqual(@as(usize, 1), issuer.token_calls);
            const kept = try fixture.readSaved();
            defer alloc.free(kept);
            try std.testing.expectEqualStrings(saved, kept);
        }
    }
}

test "a Codex or Grok refresh refused with a 400 that says invalid_grant ends the saved login" {
    const alloc = std.testing.allocator;
    for ([_]Subscription{ .codex, .grok }) |which| {
        var fixture = try savedSubscriptionLogin(alloc, which, "saved-access", io_mod.milliTimestamp() + hour_ms);
        defer fixture.deinit();
        var issuer: RefusingSubscriptionIssuer = .{ .status = 400 };
        try std.testing.expectError(error.CredentialRefreshRejected, forceSubscriptionRefresh(alloc, which, issuer.provider()));
        try std.testing.expectEqual(@as(usize, 1), issuer.token_calls);
        try std.testing.expectError(error.FileNotFound, fixture.readSaved());
    }
}

test "an invalid fx login refresh retires the rejected session" {
    const alloc = std.testing.allocator;
    var fixture = try ExpiredFxLoginFixture.install(alloc);
    defer fixture.deinit();
    var refresh = FxLoginRefreshProbe{
        .token_status = 400,
        .token_body = "{\"error\":\"invalid_grant\"}",
    };

    try std.testing.expectError(
        error.InvalidGrant,
        refreshFxLoginCredentialWith(alloc, refresh.provider(), null, null, null, true, null),
    );
    try std.testing.expectEqual(@as(usize, 2), refresh.calls);

    var persisted = try oauth_session.load(alloc);
    defer if (persisted) |*session| session.deinit(alloc);
    try std.testing.expect(persisted == null);
}

test "an fx login refresh refused with a 429 or a 5xx keeps the saved login, whatever its body says" {
    const alloc = std.testing.allocator;
    for ([_]u16{ 429, 502 }) |status| {
        var fixture = try ExpiredFxLoginFixture.install(alloc);
        defer fixture.deinit();
        const saved = try fixture.readSaved();
        defer alloc.free(saved);
        var refresh = FxLoginRefreshProbe{
            .token_status = status,
            .token_body = "{\"error\":\"invalid_grant\"}",
        };

        sign_in_trace.reset();
        defer sign_in_trace.reset();
        try std.testing.expectError(
            error.OAuthRequestFailed,
            refreshFxLoginCredentialWith(alloc, refresh.provider(), null, null, null, true, null),
        );
        try std.testing.expectEqual(@as(usize, 2), refresh.calls);
        const kept = try fixture.readSaved();
        defer alloc.free(kept);
        try std.testing.expectEqualStrings(saved, kept);
        try expectIssuerFailure("step=token err=OAuthRequestFailed", "login_deleted=false");
    }
}

test "an fx login refresh without a rotated refresh token keeps the saved login" {
    const alloc = std.testing.allocator;
    var fixture = try ExpiredFxLoginFixture.install(alloc);
    defer fixture.deinit();
    const before = try fixture.readSaved();
    defer alloc.free(before);
    var refresh = FxLoginRefreshProbe{
        .token_body = "{\"access_token\":\"new-access\",\"expires_in\":3600,\"scope\":\"openid offline_access\",\"token_type\":\"Bearer\"}",
    };

    // The same as a reply without its token fields: a later invalid_grant
    // deletes the login if the issuer spent the saved token.
    try std.testing.expectError(
        error.InvalidOAuthResponse,
        refreshFxLoginCredentialWith(alloc, refresh.provider(), null, null, null, true, null),
    );
    try std.testing.expectEqual(@as(usize, 2), refresh.calls);
    const after = try fixture.readSaved();
    defer alloc.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "a successful fx login refresh reply without its token fields keeps the session" {
    const alloc = std.testing.allocator;
    // JSON that is no token reply, as a captive portal or a proxy can answer.
    const replies = [_][]const u8{
        "{}",
        "[]",
        "{\"token_type\":\"Bearer\"}",
        "{\"access_token\":\"fxsentinel-l1g7-5-new-access\",\"token_type\":\"Bearer\"}",
        "{\"status\":\"ok\",\"portal\":\"https://login.example\"}",
    };
    for (replies) |reply| {
        var fixture = try ExpiredFxLoginFixture.install(alloc);
        defer fixture.deinit();
        const before = try fixture.readSaved();
        defer alloc.free(before);
        var refresh = FxLoginRefreshProbe{
            .token_body = reply,
        };

        try std.testing.expectError(
            error.InvalidOAuthResponse,
            refreshFxLoginCredentialWith(alloc, refresh.provider(), null, null, null, true, null),
        );
        try std.testing.expectEqual(@as(usize, 2), refresh.calls);
        const after = try fixture.readSaved();
        defer alloc.free(after);
        try std.testing.expectEqualStrings(before, after);
    }
}

test "an fx login refresh that rotates the token but gives an unusable lifetime keeps the session with the rotated token" {
    const alloc = std.testing.allocator;
    const rotated = "{\"access_token\":\"fxsentinel-l1g7-6-new-access\",\"refresh_token\":\"fxsentinel-l1g7-7-rotated-refresh\",\"scope\":\"openid offline_access\",\"token_type\":\"Bearer\"";
    // No lifetime, zero, below zero, one whose milliseconds overflow, null,
    // and one that is no integer.
    const replies = [_][]const u8{
        rotated ++ "}",
        rotated ++ ",\"expires_in\":0}",
        rotated ++ ",\"expires_in\":-1}",
        rotated ++ ",\"expires_in\":9223372036854775807}",
        rotated ++ ",\"expires_in\":null}",
        rotated ++ ",\"expires_in\":\"3600\"}",
    };
    for (replies) |reply| {
        var fixture = try ExpiredFxLoginFixture.install(alloc);
        defer fixture.deinit();
        var refresh = FxLoginRefreshProbe{ .token_body = reply };

        try std.testing.expectError(
            error.InvalidOAuthResponse,
            refreshFxLoginCredentialWith(alloc, refresh.provider(), null, null, null, true, null),
        );
        var persisted = (try oauth_session.load(alloc)) orelse return error.TestExpectedSavedLogin;
        defer persisted.deinit(alloc);
        try std.testing.expectEqualStrings("fxsentinel-l1g7-7-rotated-refresh", persisted.refresh_token);
        try std.testing.expectEqualStrings("access", persisted.access_token);
        try std.testing.expectEqualStrings("team-id", persisted.team_id.?);
    }
}

test "an fx login refresh keeps the saved login when durable replacement fails" {
    const alloc = std.testing.allocator;
    var fixture = try ExpiredFxLoginFixture.install(alloc);
    defer fixture.deinit();
    const before = try fixture.readSaved();
    defer alloc.free(before);
    var refresh = FxLoginRefreshProbe{
        .token_body = "{\"access_token\":\"new-access\",\"refresh_token\":\"rotated-refresh\",\"expires_in\":3600,\"scope\":\"openid offline_access\",\"token_type\":\"Bearer\"}",
        .auth_path_to_make_read_only = fixture.auth_path,
    };

    sign_in_trace.reset();
    defer sign_in_trace.reset();
    try std.testing.expectError(
        error.CredentialRefreshPersistenceUncertain,
        refreshFxLoginCredentialWith(alloc, refresh.provider(), null, null, null, true, null),
    );
    try std.testing.expectEqual(@as(usize, 2), refresh.calls);

    const after = try fixture.readSaved();
    defer alloc.free(after);
    try std.testing.expectEqualStrings(before, after);
    try expectIssuerFailure("step=save err=CredentialRefreshPersistenceUncertain", "login_deleted=false");
}

test "an fx login refresh whose first save fails keeps the login with the rotated token" {
    const alloc = std.testing.allocator;
    var fixture = try ExpiredFxLoginFixture.install(alloc);
    defer fixture.deinit();
    var refresh = FxLoginRefreshProbe{
        .token_body = "{\"access_token\":\"new-access\",\"refresh_token\":\"fxsentinel-l1g7-8-rotated-refresh\",\"expires_in\":3600,\"scope\":\"openid offline_access\",\"token_type\":\"Bearer\"}",
    };
    oauth_session.test_failing_saves = 1;
    defer oauth_session.test_failing_saves = 0;

    sign_in_trace.reset();
    defer sign_in_trace.reset();
    // The kept login can refresh again, so fx says the refresh failed for now.
    try std.testing.expectError(
        error.CredentialRefreshNotSaved,
        refreshFxLoginCredentialWith(alloc, refresh.provider(), null, null, null, true, null),
    );
    try std.testing.expectEqual(@as(usize, 0), oauth_session.test_failing_saves);
    var persisted = (try oauth_session.load(alloc)) orelse return error.TestExpectedSavedLogin;
    defer persisted.deinit(alloc);
    try std.testing.expectEqualStrings("fxsentinel-l1g7-8-rotated-refresh", persisted.refresh_token);
    try std.testing.expectEqualStrings("access", persisted.access_token);
    try std.testing.expectEqualStrings("team-id", persisted.team_id.?);
    try expectIssuerFailure("step=save err=CredentialRefreshNotSaved", "login_deleted=false");
}

test "an fx login refresh whose every save fails says the login was not deleted" {
    const alloc = std.testing.allocator;
    var fixture = try ExpiredFxLoginFixture.install(alloc);
    defer fixture.deinit();
    var refresh = FxLoginRefreshProbe{
        .token_body = "{\"access_token\":\"new-access\",\"refresh_token\":\"rotated-refresh\",\"expires_in\":3600,\"scope\":\"openid offline_access\",\"token_type\":\"Bearer\"}",
        .auth_path_to_make_folder = fixture.auth_path,
    };

    sign_in_trace.reset();
    defer sign_in_trace.reset();
    try std.testing.expectError(
        error.CredentialRefreshPersistenceUncertain,
        refreshFxLoginCredentialWith(alloc, refresh.provider(), null, null, null, true, null),
    );
    try std.testing.expectEqual(@as(usize, 2), refresh.calls);
    try expectIssuerFailure("step=save err=CredentialRefreshPersistenceUncertain", "login_deleted=false");
}

/// The one failed `issuer` record holds both parts, and no record holds a token.
fn expectIssuerFailure(step_and_error: []const u8, deleted: []const u8) !void {
    var events: [sign_in_trace.ring_capacity]sign_in_trace.Event = undefined;
    const count = sign_in_trace.snapshot(&events);
    var issuer_failures: usize = 0;
    for (events[0..count]) |*event| {
        try std.testing.expect(std.mem.find(u8, event.detail(), "rotated-refresh") == null);
        try std.testing.expect(std.mem.find(u8, event.detail(), "new-access") == null);
        if (event.kind != .issuer or !event.failed) continue;
        issuer_failures += 1;
        try std.testing.expect(std.mem.find(u8, event.detail(), step_and_error) != null);
        try std.testing.expect(std.mem.find(u8, event.detail(), deleted) != null);
    }
    try std.testing.expectEqual(@as(usize, 1), issuer_failures);
}

test "an empty stored key store still reports why the fx login was silent" {
    const alloc = std.testing.allocator;
    var fixture = try ExpiredFxLoginFixture.install(alloc);
    defer fixture.deinit();
    var store_fixture = SecretStoreFixture{};

    // No stored key exists, so resolution ends after probing it. The login failure
    // is still the useful diagnostic and must survive.
    var resolution = try resolve(
        alloc,
        oauth_transport.unavailable_provider,
        store_fixture.provider(),
        .refresh_if_needed,
    );
    defer if (resolution.credential) |*credential| credential.deinit(alloc);

    try std.testing.expect(resolution.credential == null);
    try std.testing.expectEqual(FxLoginReadStatus.unavailable, resolution.fx_login_status);
    try std.testing.expectEqual(StoredKeyReadStatus.not_attempted, resolution.stored_key_status);
    try std.testing.expect(resolution.failure != null);
    try std.testing.expectEqual(Source.fx_login, resolution.failure.?.source);
}

/// Answers an fx login refresh. A cancel arrives while the token request is
/// on the wire, and a request that carries the cancelled flag is cut off, as
/// the real transport does.
const CancelDuringFxLoginRefresh = struct {
    cancel: *std.atomic.Value(bool),

    fn provider(self: *CancelDuringFxLoginRefresh) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(raw: ?*anyopaque, alloc: std.mem.Allocator, request: oauth_transport.Request) !oauth_transport.Response {
        const self: *CancelDuringFxLoginRefresh = @ptrCast(@alignCast(raw.?));
        if (request.method == .get) return .{
            .disposition = .accepted,
            .body = try alloc.dupe(u8, "{\"issuer\":\"https://vercel.com\",\"device_authorization_endpoint\":\"https://vercel.com/oauth/device\",\"token_endpoint\":\"https://vercel.com/oauth/token\"}"),
        };
        self.cancel.store(true, .seq_cst);
        if (request.cancel_flag) |flag| if (flag.load(.seq_cst)) return error.Cancelled;
        return .{
            .disposition = .accepted,
            .body = try alloc.dupe(u8, "{\"access_token\":\"renewed-access\",\"refresh_token\":\"renewed-refresh\",\"expires_in\":3600,\"scope\":\"openid offline_access\",\"token_type\":\"Bearer\"}"),
        };
    }
};

test "a cancel while an fx login refresh is on the wire never cuts it off, and the new login is saved" {
    const alloc = std.testing.allocator;
    var fixture = try ExpiredFxLoginFixture.install(alloc);
    defer fixture.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    var issuer: CancelDuringFxLoginRefresh = .{ .cancel = &cancel };
    var cancellable: oauth_transport.Cancellable = .{ .inner = issuer.provider(), .cancel_flag = &cancel };

    var credential = (try refreshFxLoginCredentialWith(alloc, cancellable.provider(), null, null, null, true, null)).?;
    defer credential.deinit(alloc);
    try std.testing.expect(cancel.load(.seq_cst));
    try std.testing.expectEqualStrings("renewed-access", credential.token);
    var persisted = (try oauth_session.load(alloc)).?;
    defer persisted.deinit(alloc);
    try std.testing.expectEqualStrings("renewed-refresh", persisted.refresh_token);
}

/// Answers an fx login's discovery, then gets a cancel before the token
/// request sends, as a Ctrl-C does while the connect to the issuer stalls.
const CancelBeforeFxLoginSend = struct {
    cancel: *std.atomic.Value(bool),

    fn provider(self: *CancelBeforeFxLoginSend) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(raw: ?*anyopaque, alloc: std.mem.Allocator, request: oauth_transport.Request) !oauth_transport.Response {
        const self: *CancelBeforeFxLoginSend = @ptrCast(@alignCast(raw.?));
        if (request.method == .get) return .{
            .disposition = .accepted,
            .body = try alloc.dupe(u8, "{\"issuer\":\"https://vercel.com\",\"device_authorization_endpoint\":\"https://vercel.com/oauth/device\",\"token_endpoint\":\"https://vercel.com/oauth/token\"}"),
        };
        self.cancel.store(true, .seq_cst);
        const gate = request.send_gate orelse return error.TestUnexpectedResult;
        if (gate.cancelBeforeSend()) return error.Cancelled;
        return error.TestUnexpectedResult;
    }
};

test "a cancel before the fx login refresh sends ends resolution without reading the stored key" {
    const alloc = std.testing.allocator;
    var fixture = try ExpiredFxLoginFixture.install(alloc);
    defer fixture.deinit();
    const before = try fixture.readSaved();
    defer alloc.free(before);
    var store_fixture = SecretStoreFixture{ .value = "stored-key" };

    for ([_]?Source{ null, .fx_login }) |preferred| {
        var cancel = std.atomic.Value(bool).init(false);
        var issuer: CancelBeforeFxLoginSend = .{ .cancel = &cancel };
        var cancellable: oauth_transport.Cancellable = .{ .inner = issuer.provider(), .cancel_flag = &cancel, .cancel_until_sent = true };
        try std.testing.expectError(
            error.Cancelled,
            resolvePreferring(alloc, cancellable.provider(), store_fixture.provider(), .refresh_if_needed, preferred),
        );
    }
    try std.testing.expectEqual(@as(usize, 0), store_fixture.load_calls);
    try std.testing.expectEqual(@as(usize, 0), store_fixture.presence_calls);
    const after = try fixture.readSaved();
    defer alloc.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "a cancel before the fx login issuer sends records outcome=cancelled at both levels, not a failure" {
    const alloc = std.testing.allocator;
    var fixture = try ExpiredFxLoginFixture.install(alloc);
    defer fixture.deinit();
    sign_in_trace.reset();
    defer sign_in_trace.reset();
    var cancel = std.atomic.Value(bool).init(false);
    var issuer: CancelBeforeFxLoginSend = .{ .cancel = &cancel };
    var cancellable: oauth_transport.Cancellable = .{ .inner = issuer.provider(), .cancel_flag = &cancel, .cancel_until_sent = true };
    try std.testing.expectError(error.Cancelled, refreshFxLoginCredentialWith(alloc, cancellable.provider(), null, null, null, true, null));

    var events: [sign_in_trace.ring_capacity]sign_in_trace.Event = undefined;
    const count = sign_in_trace.snapshot(&events);
    var issuer_events: usize = 0;
    var refresh_events: usize = 0;
    for (events[0..count]) |event| {
        switch (event.kind) {
            .issuer => {
                issuer_events += 1;
                try std.testing.expectEqual(true, std.mem.startsWith(u8, event.detail(), "outcome=cancelled "));
            },
            .refresh => {
                refresh_events += 1;
                try std.testing.expectEqual(true, std.mem.find(u8, event.detail(), " outcome=cancelled ") != null);
            },
            else => continue,
        }
        try std.testing.expectEqual(false, event.failed);
    }
    try std.testing.expectEqual(@as(usize, 1), issuer_events);
    try std.testing.expectEqual(@as(usize, 1), refresh_events);
}

test "gemini api key prefers GEMINI_API_KEY env over stored key and stays isolated from gateway" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(home);

    {
        const env = try CredentialTestEnv.install(alloc, &.{.{ "HOME", home }});
        defer env.deinit();

        try std.testing.expectEqualStrings("Gemini API key", sourceLabel(.gemini_api_key));
        try std.testing.expect(!sourceRefreshable(.gemini_api_key));
        try std.testing.expect(!(try sourceExists(alloc, host.unavailable_secret_store, .gemini_api_key)));
        try std.testing.expectEqual(host.SecretStorePresence.missing, sourcePresence(host.unavailable_secret_store, .gemini_api_key));

        try gemini_api_key.save(alloc, "stored-gemini-key");
        try std.testing.expect(try sourceExists(alloc, host.unavailable_secret_store, .gemini_api_key));
        try std.testing.expectEqual(host.SecretStorePresence.present, sourcePresence(host.unavailable_secret_store, .gemini_api_key));

        var resolved_stored = try resolveForProvider(alloc, oauth_transport.unavailable_provider, host.unavailable_secret_store, .refresh_if_needed, .google, null);
        defer if (resolved_stored.credential) |*credential| credential.deinit(alloc);
        try std.testing.expectEqual(Source.gemini_api_key, resolved_stored.credential.?.source);
        try std.testing.expectEqualStrings("stored-gemini-key", resolved_stored.credential.?.token);

        var gateway_res = try resolveForProvider(alloc, oauth_transport.unavailable_provider, host.unavailable_secret_store, .refresh_if_needed, .gateway, .gemini_api_key);
        defer if (gateway_res.credential) |*credential| credential.deinit(alloc);
        try std.testing.expect(gateway_res.credential == null);
    }

    {
        const env = try CredentialTestEnv.install(alloc, &.{
            .{ "HOME", home },
            .{ "GEMINI_API_KEY", "env-gemini-key" },
        });
        defer env.deinit();

        var resolved_env = try resolveForProvider(alloc, oauth_transport.unavailable_provider, host.unavailable_secret_store, .refresh_if_needed, .google, null);
        defer if (resolved_env.credential) |*credential| credential.deinit(alloc);
        try std.testing.expectEqual(Source.gemini_api_key, resolved_env.credential.?.source);
        try std.testing.expectEqualStrings("env-gemini-key", resolved_env.credential.?.token);

        const access = catalogAccessForCredential(.gemini_api_key, "env-gemini-key", "team_123");
        try std.testing.expectEqual(Source.gemini_api_key, access.credentialSource().?);
        try std.testing.expectEqualStrings("env-gemini-key", access.authorizationCredential().?);
        try std.testing.expect(access.teamContext() == null);
        try std.testing.expect(access.accountId() == null);
        try std.testing.expect(access.publicFallbackAfterRejection() == null);
    }
}

/// A transport that a cancel already stopped: every request ends as a cancel.
const CancelledTransport = struct {
    fn execute(_: ?*anyopaque, _: std.mem.Allocator, _: oauth_transport.Request) !oauth_transport.Response {
        return error.Cancelled;
    }

    const provider: oauth_transport.Provider = .{ .context = null, .execute_fn = execute };
};

test "a cancel during a Codex or Grok login refresh ends resolveForProvider as a cancel" {
    const alloc = std.testing.allocator;
    for ([_]struct { which: Subscription, provider: model_provider.ProviderId }{
        .{ .which = .codex, .provider = .codex },
        .{ .which = .grok, .provider = .grok },
    }) |case| {
        var fixture = try savedSubscriptionLogin(alloc, case.which, "expired-access", 1);
        defer fixture.deinit();
        try std.testing.expectError(
            error.Cancelled,
            resolveForProvider(alloc, CancelledTransport.provider, host.unavailable_secret_store, .refresh_if_needed, case.provider, null),
        );
    }
}

test "a cancel during a Google plan login refresh ends resolveForProvider as a cancel" {
    const dpop = @import("dpop.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(home);
    const env = try CredentialTestEnv.install(alloc, &.{
        .{ "HOME", home },
        .{ "GEMINI_API_KEY", "env-gemini-key" },
        .{ "FX_TEST_GOOGLE_TOKEN_URL", "http://127.0.0.1:1/token" },
        .{ "FX_TEST_GOOGLE_CLIENT_ID", "test-client-id" },
        .{ "FX_TEST_GOOGLE_CLIENT_SECRET", "test-client-secret" },
    });
    defer env.deinit();

    const now_s = @divFloor(io_mod.milliTimestamp(), std.time.ms_per_s);
    const seed: [dpop.seed_bytes]u8 = @splat(0x42);
    const kp = try dpop.keyPairFromSeed(seed);
    const dpop_key = try dpop.encodeSecretKeyAlloc(alloc, kp);
    defer secret.zeroAndFree(alloc, dpop_key);
    // The access token has expired and the refresh token has not, so the load refreshes.
    {
        var mutation = try google_session.beginMutation(alloc);
        defer mutation.deinit(alloc);
        var record = google_session.Record{};
        defer record.deinit(alloc);
        try record.upsertAccount(alloc, .{
            .subject = "10769150350006150715113082367",
            .email = "user@example.com",
            .client_id = "test-client-id",
            .refresh_token = "1//refresh-token",
            .refresh_token_expires_at_s = now_s + 7 * std.time.s_per_day,
            .access_token = "ya29.old",
            .access_token_expires_at_s = now_s - 10,
            .dpop_private_key = dpop_key,
            .granted_scopes = &.{google_oauth.required_scope},
        }, true);
        try mutation.save(alloc, record);
    }

    // Automatic precedence, then the plan login chosen in the hub.
    for ([_]?Source{ null, .google_subscription }) |preferred| {
        try std.testing.expectError(
            error.Cancelled,
            resolveForProvider(alloc, CancelledTransport.provider, host.unavailable_secret_store, .refresh_if_needed, .google, preferred),
        );
    }
}

test "google provider prefers plan login over GEMINI_API_KEY and never falls back on failure (SEC-31)" {
    const dpop = @import("dpop.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(home);

    const env = try CredentialTestEnv.install(alloc, &.{
        .{ "HOME", home },
        .{ "GEMINI_API_KEY", "env-gemini-key" },
        .{ "FX_TEST_GOOGLE_TOKEN_URL", "http://127.0.0.1:1/token" },
        .{ "FX_TEST_GOOGLE_CLIENT_ID", "test-client-id" },
        .{ "FX_TEST_GOOGLE_CLIENT_SECRET", "test-client-secret" },
    });
    defer env.deinit();

    const now_s = @divFloor(io_mod.milliTimestamp(), std.time.ms_per_s);
    const seed: [dpop.seed_bytes]u8 = @splat(0x42);
    const kp = try dpop.keyPairFromSeed(seed);
    const dpop_key = try dpop.encodeSecretKeyAlloc(alloc, kp);
    defer secret.zeroAndFree(alloc, dpop_key);

    // Seed an active plan login alongside GEMINI_API_KEY.
    {
        var mutation = try google_session.beginMutation(alloc);
        defer mutation.deinit(alloc);
        var record = google_session.Record{};
        defer record.deinit(alloc);
        try record.upsertAccount(alloc, .{
            .subject = "10769150350006150715113082367",
            .email = "user@example.com",
            .client_id = "test-client-id",
            .refresh_token = "1//refresh-token",
            .refresh_token_expires_at_s = now_s + 7 * std.time.s_per_day,
            .access_token = "ya29.live-plan-token",
            .access_token_expires_at_s = now_s + 3600,
            .dpop_private_key = dpop_key,
            .dpop_nonce = "nonce-1",
            .granted_scopes = &.{google_oauth.required_scope},
        }, true);
        try mutation.save(alloc, record);
    }

    // 1. Automatic precedence prefers the plan login with sub as account_id.
    {
        var res = try resolveForProvider(alloc, oauth_transport.unavailable_provider, host.unavailable_secret_store, .refresh_if_needed, .google, null);
        defer if (res.credential) |*c| c.deinit(alloc);
        try std.testing.expectEqual(Source.google_subscription, res.credential.?.source);
        try std.testing.expectEqualStrings("ya29.live-plan-token", res.credential.?.token);
        try std.testing.expectEqualStrings("10769150350006150715113082367", res.credential.?.accountId().?);
    }

    // 2. Explicit preference for gemini_api_key selects it without falling back.
    {
        var res = try resolveForProvider(alloc, oauth_transport.unavailable_provider, host.unavailable_secret_store, .refresh_if_needed, .google, .gemini_api_key);
        defer if (res.credential) |*c| c.deinit(alloc);
        try std.testing.expectEqual(Source.gemini_api_key, res.credential.?.source);
        try std.testing.expectEqualStrings("env-gemini-key", res.credential.?.token);
    }

    // 3. replace_rejected refresh loads via google_oauth.loadAccess and keeps sub as account_id.
    const RefreshProbe = struct {
        calls: usize = 0,
        fn execute(raw: ?*anyopaque, a: std.mem.Allocator, request: oauth_transport.Request) !oauth_transport.Response {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            if (request.dpop == null) return error.TestExpectedDpop;
            return .{
                .disposition = .accepted,
                .status = 200,
                .body = try a.dupe(u8, "{\"access_token\":\"ya29.rotated-plan-token\",\"expires_in\":3599}"),
                .dpop_nonce = try a.dupe(u8, "nonce-2"),
            };
        }
    };
    var probe = RefreshProbe{};
    {
        var refreshed = (try refreshGoogleCredential(alloc, .{ .context = &probe, .execute_fn = RefreshProbe.execute }, "ya29.live-plan-token", null)).?;
        defer refreshed.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), probe.calls);
        try std.testing.expectEqual(Source.google_subscription, refreshed.source);
        try std.testing.expectEqualStrings("ya29.rotated-plan-token", refreshed.token);
        try std.testing.expectEqualStrings("10769150350006150715113082367", refreshed.accountId().?);
    }

    // 4. When the plan login fails with GoogleSignInRequired (7-day expiry), never fall back to GEMINI_API_KEY.
    {
        var mutation = try google_session.beginMutation(alloc);
        defer mutation.deinit(alloc);
        var record = google_session.Record{};
        defer record.deinit(alloc);
        try record.upsertAccount(alloc, .{
            .subject = "10769150350006150715113082367",
            .email = "user@example.com",
            .client_id = "test-client-id",
            .refresh_token = "1//expired-refresh",
            .refresh_token_expires_at_s = now_s - 10,
            .access_token = "ya29.old",
            .access_token_expires_at_s = now_s - 10,
            .dpop_private_key = dpop_key,
            .granted_scopes = &.{google_oauth.required_scope},
        }, true);
        try mutation.save(alloc, record);
    }
    {
        var res = try resolveForProvider(alloc, oauth_transport.unavailable_provider, host.unavailable_secret_store, .refresh_if_needed, .google, null);
        defer if (res.credential) |*c| c.deinit(alloc);
        try std.testing.expect(res.credential == null);
        try std.testing.expectEqual(Source.google_subscription, res.failure.?.source);
        try std.testing.expectEqual(error.GoogleSignInRequired, res.failure.?.err);
    }

    // 5. Explicit preference for google_subscription when no plan login exists never falls back to GEMINI_API_KEY.
    _ = try google_session.signOutOnDevice(alloc, "10769150350006150715113082367");
    {
        var res = try resolveForProvider(alloc, oauth_transport.unavailable_provider, host.unavailable_secret_store, .refresh_if_needed, .google, .google_subscription);
        defer if (res.credential) |*c| c.deinit(alloc);
        try std.testing.expect(res.credential == null);
        try std.testing.expect(res.failure == null);
    }

    // 6. After a sign-out of the active account of two, no Google account is
    // active: the plan login resolves to none, never to the other account, and
    // the missing-credential text says so.
    try std.testing.expectEqualStrings(missing_google_credential_message, missingGoogleCredentialMessage(alloc));
    try std.testing.expectEqualStrings(missing_google_interactive_message, missingGoogleInteractiveMessage(alloc));
    {
        var mutation = try google_session.beginMutation(alloc);
        defer mutation.deinit(alloc);
        var record = google_session.Record{};
        defer record.deinit(alloc);
        for ([_][]const u8{ "sub-a", "sub-b" }) |sub| try record.upsertAccount(alloc, .{
            .subject = sub,
            .email = "user@example.com",
            .client_id = "test-client-id",
            .refresh_token = "1//saved-refresh",
            .refresh_token_expires_at_s = now_s + 86400,
            .access_token = "ya29.live",
            .access_token_expires_at_s = now_s + 3600,
            .dpop_private_key = dpop_key,
            .granted_scopes = &.{google_oauth.required_scope},
        }, true);
        try mutation.save(alloc, record);
    }
    try std.testing.expect(try google_session.signOutOnDevice(alloc, "sub-b"));
    {
        var res = try resolveForProvider(alloc, oauth_transport.unavailable_provider, host.unavailable_secret_store, .refresh_if_needed, .google, .google_subscription);
        defer if (res.credential) |*c| c.deinit(alloc);
        try std.testing.expect(res.credential == null);
    }
    {
        var res = try resolveForProvider(alloc, oauth_transport.unavailable_provider, host.unavailable_secret_store, .refresh_if_needed, .google, null);
        defer if (res.credential) |*c| c.deinit(alloc);
        try std.testing.expectEqual(Source.gemini_api_key, res.credential.?.source);
    }
    try std.testing.expectEqualStrings(no_active_google_account_message, missingGoogleCredentialMessage(alloc));
    try std.testing.expectEqualStrings(no_active_google_account_interactive_message, missingGoogleInteractiveMessage(alloc));
    // The file is there, but no Google plan login is ready to use.
    try std.testing.expectEqual(host.SecretStorePresence.present, sourcePresence(host.unavailable_secret_store, .google_subscription));
    try std.testing.expectEqual(host.SecretStorePresence.missing, credentialPresenceWith(alloc, host.unavailable_secret_store, .google_subscription, null));
    try std.testing.expect(!(try sourceExists(alloc, host.unavailable_secret_store, .google_subscription)));
}

test "the gateway endpoint setting beats every Gateway source and has no stand-in when it cannot be used" {
    if (comptime !@import("../gateway_endpoint/key_file.zig").supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    // Opened for iteration, so that setPermissions can change its mode on
    // Linux, where a path-only handle cannot.
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.setPermissions(std.testing.io, .fromMode(0o700));
    try tmp.dir.createDirPath(io_mod.getIo(), ".fx");
    const key_file = try tmp.dir.createFile(io_mod.getIo(), ".fx/a.key", .{ .permissions = std.Io.File.Permissions.fromMode(0o600) });
    try key_file.writeStreamingAll(io_mod.getIo(), "vck_endpoint\n");
    key_file.close(io_mod.getIo());
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const env = try CredentialTestEnv.install(alloc, &.{
        .{ "HOME", home },
        .{ "AI_GATEWAY_API_KEY", "env-key" },
        .{ "VERCEL_OIDC_TOKEN", "oidc-token" },
    });
    defer env.deinit();
    var store = SecretStoreFixture{ .value = "stored-key" };
    defer gateway_endpoint.resetForTest();
    gateway_endpoint.setForTest("http://127.0.0.1:8787", "a.key");

    // The key file's key, whatever source is saved or in the environment.
    for ([_]?Source{ null, .fx_login, .stored_key, .ai_gateway_api_key, .vercel_oidc_token }) |preferred| {
        var resolution = try resolveForProvider(alloc, oauth_transport.unavailable_provider, store.provider(), .refresh_if_needed, .gateway, preferred);
        defer if (resolution.credential) |*credential| credential.deinit(alloc);
        try std.testing.expectEqualStrings("vck_endpoint", resolution.credential.?.token);
        try std.testing.expectEqual(gateway_endpoint_source, resolution.credential.?.source);
    }
    // A session that loads one Gateway source by name gets the key too, and
    // no saved sign-in is read for it.
    for ([_]Source{ .fx_login, .stored_key, .ai_gateway_api_key, .vercel_oidc_token }) |source| {
        var credential = (try loadSource(alloc, oauth_transport.unavailable_provider, store.provider(), source)).?;
        defer credential.deinit(alloc);
        try std.testing.expectEqualStrings("vck_endpoint", credential.token);
        try std.testing.expect(try loadStoredSourceWith(alloc, source, null) == null);
    }
    try std.testing.expectEqualStrings("gateway endpoint", sourceLabel(gateway_endpoint_source));
    // Only the key goes to the Gateway; any other sign-in waits.
    try std.testing.expect(!gatewayEndpointRefuses(gateway_endpoint_source));
    for ([_]?Source{ .fx_login, .stored_key, .vercel_oidc_token, null }) |other| try std.testing.expect(gatewayEndpointRefuses(other));
    // Other providers keep their own credentials.
    try std.testing.expect(try loadSource(alloc, oauth_transport.unavailable_provider, store.provider(), .chatgpt_subscription) == null);

    // A key file others can read is refused, and nothing stands in for it.
    try tmp.dir.setFilePermissions(io_mod.getIo(), ".fx/a.key", .fromMode(0o644), .{});
    const refused = try resolveForProvider(alloc, oauth_transport.unavailable_provider, store.provider(), .refresh_if_needed, .gateway, null);
    try std.testing.expect(refused.credential == null);
    try std.testing.expectEqual(@as(anyerror, error.GatewayEndpointKeyFileInsecure), refused.failure.?.err);
    try std.testing.expectError(error.GatewayEndpointKeyFileInsecure, loadSource(alloc, oauth_transport.unavailable_provider, store.provider(), .fx_login));

    // A setting fx cannot use is the same.
    gateway_endpoint.test_setting = .{ .unusable = error.GatewayEndpointBaseUrlInvalid };
    const unusable = try resolveForProvider(alloc, oauth_transport.unavailable_provider, store.provider(), .refresh_if_needed, .gateway, .stored_key);
    try std.testing.expect(unusable.credential == null);
    try std.testing.expectEqual(@as(anyerror, error.GatewayEndpointBaseUrlInvalid), unusable.failure.?.err);

    // Without the setting, the environment's key is the Gateway credential again.
    gateway_endpoint.resetForTest();
    var restored = try resolveForProvider(alloc, oauth_transport.unavailable_provider, store.provider(), .refresh_if_needed, .gateway, .ai_gateway_api_key);
    defer if (restored.credential) |*credential| credential.deinit(alloc);
    try std.testing.expectEqualStrings("env-key", restored.credential.?.token);
    try std.testing.expectEqualStrings("AI_GATEWAY_API_KEY", sourceLabel(.ai_gateway_api_key));
    try std.testing.expect(!gatewayEndpointRefuses(.fx_login));
}

/// An issuer for the old one-login record's account checks: discovery, which
/// advertises userinfo unless `userinfo` is false, userinfo, which names
/// `account` for any token, or answers `userinfo_status`, and a token
/// endpoint that rotates the login.
const OldLoginIssuer = struct {
    account: []const u8 = "user_x",
    /// A token userinfo names `other_account` for, in place of `account`.
    other_token: ?[]const u8 = null,
    other_account: []const u8 = "user_y",
    userinfo: bool = true,
    discovery_status: u16 = 200,
    userinfo_status: u16 = 200,
    /// Userinfo refusals before it answers `userinfo_status`.
    userinfo_refusals: usize = 0,
    userinfo_calls: usize = 0,
    token_calls: usize = 0,

    fn provider(self: *OldLoginIssuer) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(raw: ?*anyopaque, alloc: std.mem.Allocator, request: oauth_transport.Request) !oauth_transport.Response {
        const self: *OldLoginIssuer = @ptrCast(@alignCast(raw.?));
        var status: u16 = 200;
        const body: []u8 = if (std.mem.endsWith(u8, request.url, "/.well-known/openid-configuration")) blk: {
            status = self.discovery_status;
            break :blk try alloc.dupe(u8, if (self.userinfo)
                "{\"issuer\":\"https://vercel.com\",\"device_authorization_endpoint\":\"https://vercel.com/oauth/device\",\"token_endpoint\":\"https://vercel.com/oauth/token\",\"userinfo_endpoint\":\"https://vercel.com/userinfo\"}"
            else
                "{\"issuer\":\"https://vercel.com\",\"device_authorization_endpoint\":\"https://vercel.com/oauth/device\",\"token_endpoint\":\"https://vercel.com/oauth/token\"}");
        } else if (std.mem.endsWith(u8, request.url, "/userinfo")) blk: {
            if (request.authorization == null) return error.UnexpectedOAuthRequest;
            self.userinfo_calls += 1;
            if (self.userinfo_refusals > 0) {
                self.userinfo_refusals -= 1;
                status = 401;
                break :blk try alloc.dupe(u8, "{}");
            }
            status = self.userinfo_status;
            const other = if (self.other_token) |token| std.mem.endsWith(u8, request.authorization.?, token) else false;
            break :blk try alloc.print("{{\"sub\":\"{s}\"}}", .{if (other) self.other_account else self.account});
        } else if (std.mem.endsWith(u8, request.url, "/oauth/token")) blk: {
            self.token_calls += 1;
            break :blk try alloc.dupe(u8, rotated_fx_login_body);
        } else return error.UnexpectedOAuthRequest;
        return .{ .disposition = if (status == 200) .accepted else .rejected, .status = status, .body = body };
    }
};

/// The old one-login record, as old fx writes it: tokens and team, and no
/// account fx checked.
fn oldFxRecordJson(alloc: std.mem.Allocator, access_token: []const u8, refresh_token: []const u8, team: []const u8, expires_at_ms: i64) ![]u8 {
    return alloc.print("{{\"version\":1,\"issuer\":\"https://vercel.com\",\"client_id\":\"client\",\"access_token\":\"{s}\",\"refresh_token\":\"{s}\",\"expires_at_ms\":{d},\"scope\":\"openid offline_access\",\"token_type\":\"Bearer\",\"team_id\":\"{s}\"}}\n", .{ access_token, refresh_token, expires_at_ms, team });
}

/// An old record of `team` past its refresh deadline, so the first read
/// renews it, which is when fx learns the account of its login.
fn installOldFxRecord(alloc: std.mem.Allocator, team: []const u8) !SavedLoginFixture {
    var fixture = try SavedLoginFixture.install(alloc, "auth.json", .{ .version = 1 });
    errdefer fixture.deinit();
    const text = try oldFxRecordJson(alloc, "access", "refresh", team, 1);
    defer alloc.free(text);
    try fixture.writeProfileFile("auth.json", text);
    return fixture;
}

/// What an older fx does to the shared record: it rewrites it whole, with
/// no account fx checked.
fn writeOldFxRecord(fixture: *const SavedLoginFixture, access_token: []const u8, refresh_token: []const u8, team: []const u8) !void {
    const text = try oldFxRecordJson(fixture.alloc, access_token, refresh_token, team, io_mod.milliTimestamp() + hour_ms);
    defer fixture.alloc.free(text);
    try fixture.writeProfileFile("auth.json", text);
}

fn expectRecordHas(fixture: *const SavedLoginFixture, needle: []const u8) !void {
    const saved = try fixture.readSaved();
    defer fixture.alloc.free(saved);
    try std.testing.expect(std.mem.find(u8, saved, needle) != null);
}

/// Renews the fixture's old record, which learns its login's account into `binding`.
fn learnOldAccount(issuer: *OldLoginIssuer, binding: *oauth_session.RouteBinding) !void {
    var renewed = (try loadFxLoginCredentialWith(std.testing.allocator, issuer.provider(), binding)).?;
    defer renewed.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("rotated-access", renewed.token);
}

test "a read never asks the issuer for the old login's account" {
    const alloc = std.testing.allocator;
    var fixture = try SavedLoginFixture.install(alloc, "auth.json", .{ .version = 1 });
    defer fixture.deinit();
    try writeOldFxRecord(&fixture, "access", "refresh", "team_a");
    var credential = (try loadFxLoginCredentialWith(alloc, oauth_transport.unavailable_provider, null)).?;
    defer credential.deinit(alloc);
    try std.testing.expectEqualStrings("access", credential.token);
    try std.testing.expectEqualStrings("team_a", credential.gatewayTeam().?);
}

test "a renewal learns the old login's account, and a chat keeps its team when an older fx picks another" {
    const alloc = std.testing.allocator;
    var fixture = try installOldFxRecord(alloc, "team_a");
    defer fixture.deinit();
    var binding: oauth_session.RouteBinding = .init();
    var issuer: OldLoginIssuer = .{};
    try learnOldAccount(&issuer, &binding);
    try std.testing.expectEqual(@as(usize, 1), issuer.userinfo_calls);
    try expectRecordHas(&fixture, "\"fx_account\":\"user_x\"");

    // The older fx's team pick rewrites the record for team B, with the same
    // tokens: no chat sends with it until fx checks the account.
    try writeOldFxRecord(&fixture, "rotated-access", "rotated-refresh", "team_b");
    try std.testing.expect((try oauth_session.loadWith(alloc, &binding)) == null);
    var second = (try loadFxLoginCredentialWith(alloc, issuer.provider(), &binding)).?;
    defer second.deinit(alloc);
    try std.testing.expectEqualStrings("team_a", second.gatewayTeam().?);
    try std.testing.expectEqualStrings("rotated-access", second.token);
    try std.testing.expectEqual(@as(usize, 2), issuer.userinfo_calls);
    try std.testing.expectEqual(@as(usize, 1), issuer.token_calls);
    // The record stays old fx's: its team, now with the account fx checked.
    try expectRecordHas(&fixture, "\"team_id\":\"team_b\"");
    try expectRecordHas(&fixture, "\"fx_account\":\"user_x\"");
    // The next read needs no check, and still matches the checked account.
    var third = (try oauth_session.loadWith(alloc, &binding)).?;
    defer third.deinit(alloc);
    try std.testing.expectEqualStrings("team_a", third.team_id.?);
}

test "a chat that never learned the account pauses when an older fx moves the login to another team" {
    const alloc = std.testing.allocator;
    var fixture = try SavedLoginFixture.install(alloc, "auth.json", .{ .version = 1 });
    defer fixture.deinit();
    var binding: oauth_session.RouteBinding = .init();
    try writeOldFxRecord(&fixture, "access", "refresh", "team_a");
    var first = (try loadFxLoginCredentialWith(alloc, oauth_transport.unavailable_provider, &binding)).?;
    first.deinit(alloc);
    try writeOldFxRecord(&fixture, "access", "refresh", "team_b");
    try std.testing.expectError(error.OldFxLoginChanged, loadFxLoginCredentialWith(alloc, oauth_transport.unavailable_provider, &binding));
    try expectRecordHas(&fixture, "\"team_id\":\"team_b\"");
}

test "a chat pauses when an older fx signs in as another account, and old fx keeps that login" {
    const alloc = std.testing.allocator;
    var fixture = try installOldFxRecord(alloc, "team_a");
    defer fixture.deinit();
    var binding: oauth_session.RouteBinding = .init();
    var issuer: OldLoginIssuer = .{};
    try learnOldAccount(&issuer, &binding);

    try writeOldFxRecord(&fixture, "y-access", "y-refresh", "team_c");
    issuer.account = "user_y";
    try std.testing.expectError(error.OldFxLoginChanged, loadFxLoginCredentialWith(alloc, issuer.provider(), &binding));
    try expectRecordHas(&fixture, "\"refresh_token\":\"y-refresh\"");
    try expectRecordHas(&fixture, "\"fx_account\":\"user_y\"");
    // It stays paused without asking the issuer again.
    try std.testing.expectError(error.OldFxLoginChanged, loadFxLoginCredentialWith(alloc, issuer.provider(), &binding));
    try std.testing.expectEqual(@as(usize, 2), issuer.userinfo_calls);
    try std.testing.expect((try oauth_session.loadWith(alloc, &binding)) == null);
}

test "a chat goes on when an older fx renews the same account's login" {
    const alloc = std.testing.allocator;
    var fixture = try installOldFxRecord(alloc, "team_a");
    defer fixture.deinit();
    var binding: oauth_session.RouteBinding = .init();
    var issuer: OldLoginIssuer = .{};
    try learnOldAccount(&issuer, &binding);

    try writeOldFxRecord(&fixture, "renewed-access", "renewed-refresh", "team_a");
    var renewed = (try loadFxLoginCredentialWith(alloc, issuer.provider(), &binding)).?;
    defer renewed.deinit(alloc);
    try std.testing.expectEqualStrings("renewed-access", renewed.token);
    try std.testing.expectEqualStrings("team_a", renewed.gatewayTeam().?);
    try std.testing.expectEqual(@as(usize, 1), issuer.token_calls);
}

/// An old record this process read without renewing it, so fx never learned
/// its account; its chats send `turn-access`.
fn installUnlearnedOldRecord(alloc: std.mem.Allocator, binding: *oauth_session.RouteBinding) !SavedLoginFixture {
    var fixture = try SavedLoginFixture.install(alloc, "auth.json", .{ .version = 1 });
    errdefer fixture.deinit();
    try writeOldFxRecord(&fixture, "turn-access", "turn-refresh", "team_a");
    var first = (try loadFxLoginCredentialWith(alloc, oauth_transport.unavailable_provider, binding)).?;
    first.deinit(alloc);
    return fixture;
}

test "a model pick takes an older fx's renewal only when the issuer names it the turn's account, and notes that account" {
    const alloc = std.testing.allocator;
    var binding: oauth_session.RouteBinding = .init();
    var fixture = try installUnlearnedOldRecord(alloc, &binding);
    defer fixture.deinit();
    var issuer: OldLoginIssuer = .{};
    try writeOldFxRecord(&fixture, "renewed-access", "renewed-refresh", "team_a");
    try std.testing.expectEqual(TurnAccountProof.same, try sameFxLoginAccountWith(alloc, issuer.provider(), "turn-access", "renewed-access", &binding));
    try std.testing.expectEqual(@as(usize, 2), issuer.userinfo_calls);
    try std.testing.expectEqual(@as(usize, 0), issuer.token_calls);
    // A token the turn sends proves nothing about the record's own tokens.
    const saved = try fixture.readSaved();
    defer alloc.free(saved);
    try std.testing.expect(std.mem.find(u8, saved, "fx_account") == null);

    // The turn's account is the process's now: a later read checks the
    // record against it, and finds another account's login.
    try writeOldFxRecord(&fixture, "y-access", "y-refresh", "team_a");
    issuer.other_token = "y-access";
    try std.testing.expectError(error.OldFxLoginChanged, loadFxLoginCredentialWith(alloc, issuer.provider(), &binding));
    try expectRecordHas(&fixture, "\"refresh_token\":\"y-refresh\"");
}

test "a model pick keeps the turn's token against another account's, once the turn's account is the process's" {
    const alloc = std.testing.allocator;
    var binding: oauth_session.RouteBinding = .init();
    var fixture = try installUnlearnedOldRecord(alloc, &binding);
    defer fixture.deinit();
    var issuer: OldLoginIssuer = .{ .other_token = "y-access" };
    try writeOldFxRecord(&fixture, "y-access", "y-refresh", "team_a");
    // The turn's account X becomes the process's, so a later read of Y's
    // login pauses instead of sending it.
    try std.testing.expectEqual(TurnAccountProof.turn_bound, try sameFxLoginAccountWith(alloc, issuer.provider(), "turn-access", "y-access", &binding));
    try std.testing.expectError(error.OldFxLoginChanged, loadFxLoginCredentialWith(alloc, issuer.provider(), &binding));
    try std.testing.expectEqual(@as(usize, 0), issuer.token_calls);
}

test "a model pick never takes another account's token, also one that matches the account the process learned" {
    const alloc = std.testing.allocator;
    var binding: oauth_session.RouteBinding = .init();
    var fixture = try installUnlearnedOldRecord(alloc, &binding);
    defer fixture.deinit();
    var issuer: OldLoginIssuer = .{ .other_token = "y-access" };
    try writeOldFxRecord(&fixture, "y-access", "y-refresh", "team_a");
    // The process learns account Y first, as from its own renewal after an
    // older fx signed in as Y; a turn that began on X never takes Y's token,
    // and cannot keep its own either, since later reads check against Y
    // (`tests/tla/auth/LoginPerTeam.tla` TurnPick).
    try std.testing.expectEqual(TurnAccountProof.same, try sameFxLoginAccountWith(alloc, issuer.provider(), "y-access", "y-access", &binding));
    try std.testing.expectEqual(TurnAccountProof.unproven, try sameFxLoginAccountWith(alloc, issuer.provider(), "turn-access", "y-access", &binding));
    try std.testing.expectEqual(@as(usize, 0), issuer.token_calls);
}

test "a model pick's account check proves nothing when the issuer is down or will not name the turn's token" {
    const alloc = std.testing.allocator;
    var binding: oauth_session.RouteBinding = .init();
    var fixture = try installUnlearnedOldRecord(alloc, &binding);
    defer fixture.deinit();
    var down: OldLoginIssuer = .{ .userinfo_status = 503 };
    try std.testing.expectError(error.UserInfoUnavailable, sameFxLoginAccountWith(alloc, down.provider(), "turn-access", "renewed-access", &binding));
    var refusing: OldLoginIssuer = .{ .userinfo_refusals = 1 };
    try std.testing.expectEqual(TurnAccountProof.unproven, try sameFxLoginAccountWith(alloc, refusing.provider(), "turn-access", "renewed-access", &binding));
    var no_userinfo: OldLoginIssuer = .{ .userinfo = false };
    try std.testing.expectEqual(TurnAccountProof.unproven, try sameFxLoginAccountWith(alloc, no_userinfo.provider(), "turn-access", "renewed-access", &binding));
    try std.testing.expectEqual(@as(usize, 0), down.token_calls + refusing.token_calls + no_userinfo.token_calls);

    // Nothing was learned: the next read of an older fx's renewal is used
    // as it is, with no check.
    try writeOldFxRecord(&fixture, "renewed-access", "renewed-refresh", "team_a");
    var renewed = (try loadFxLoginCredentialWith(alloc, oauth_transport.unavailable_provider, &binding)).?;
    defer renewed.deinit(alloc);
    try std.testing.expectEqualStrings("renewed-access", renewed.token);
}

test "a check the issuer keeps refusing renews once, then pauses the chat" {
    const alloc = std.testing.allocator;
    var fixture = try installOldFxRecord(alloc, "team_a");
    defer fixture.deinit();
    var binding: oauth_session.RouteBinding = .init();
    var issuer: OldLoginIssuer = .{};
    try learnOldAccount(&issuer, &binding);

    try writeOldFxRecord(&fixture, "other-access", "other-refresh", "team_b");
    issuer.userinfo_refusals = 5;
    try std.testing.expectError(error.OldFxLoginChanged, loadFxLoginCredentialWith(alloc, issuer.provider(), &binding));
    try std.testing.expectEqual(@as(usize, 2), issuer.token_calls);
    // The renewal is saved in place, so old fx keeps the login.
    try expectRecordHas(&fixture, "\"refresh_token\":\"rotated-refresh\"");
}

test "an issuer that names no account leaves an unlearned old login usable, and pauses a learned one it moved" {
    const alloc = std.testing.allocator;
    {
        var fixture = try installOldFxRecord(alloc, "team_a");
        defer fixture.deinit();
        var binding: oauth_session.RouteBinding = .init();
        var issuer: OldLoginIssuer = .{ .userinfo = false };
        try learnOldAccount(&issuer, &binding);
        var again = (try loadFxLoginCredentialWith(alloc, oauth_transport.unavailable_provider, &binding)).?;
        defer again.deinit(alloc);
        try std.testing.expectEqualStrings("rotated-access", again.token);
    }
    {
        var fixture = try installOldFxRecord(alloc, "team_a");
        defer fixture.deinit();
        var binding: oauth_session.RouteBinding = .init();
        var issuer: OldLoginIssuer = .{};
        try learnOldAccount(&issuer, &binding);
        try writeOldFxRecord(&fixture, "rotated-access", "rotated-refresh", "team_b");
        issuer.userinfo = false;
        try std.testing.expectError(error.OldFxLoginChanged, loadFxLoginCredentialWith(alloc, issuer.provider(), &binding));
    }
}

test "a team picked on the old login keeps its account for a new fx when an older fx signs in as another" {
    const alloc = std.testing.allocator;
    var fixture = try installOldFxRecord(alloc, "team_c");
    defer fixture.deinit();
    var binding: oauth_session.RouteBinding = .init();
    try writeOldFxRecord(&fixture, "y-access", "y-refresh", "team_c");
    // The login store a team pick makes: an empty credentials folder, as the
    // pick copied no token, and the picked team's entry naming the record.
    try fixture.tmp.dir.createDirPath(io_mod.getIo(), ".fx/credentials");
    try fixture.writeProfileFile("logins/team_b.json", "{\"version\":2,\"team_id\":\"team_b\",\"old_record_account\":\"user_x\",\"credential\":\"_auth\"}\n");
    try fixture.writeProfileFile("logins.json", "{\"version\":2,\"last\":\"team_b\",\"keys\":[\"team_b\"]}\n");
    var issuer: OldLoginIssuer = .{ .account = "user_y" };
    try std.testing.expect((try oauth_session.loadWith(alloc, &binding)) == null);
    try std.testing.expectError(error.OldFxLoginChanged, loadFxLoginCredentialWith(alloc, issuer.provider(), &binding));

    issuer.account = "user_x";
    try writeOldFxRecord(&fixture, "x-access", "x-refresh", "team_a");
    var same = (try loadFxLoginCredentialWith(alloc, issuer.provider(), &binding)).?;
    defer same.deinit(alloc);
    try std.testing.expectEqualStrings("x-access", same.token);
    try std.testing.expectEqualStrings("team_b", same.gatewayTeam().?);
}

test "a team list on the old login learns its account first, so the pick's entries keep it, and refuses another account's" {
    const alloc = std.testing.allocator;
    var fixture = try SavedLoginFixture.install(alloc, "auth.json", .{ .version = 1 });
    defer fixture.deinit();
    var binding: oauth_session.RouteBinding = .init();
    try writeOldFxRecord(&fixture, "access", "refresh", "team_a");
    var issuer: OldLoginIssuer = .{};
    {
        var mutation = (try oauth_session.beginExistingMutationWith(alloc, &binding)).?;
        defer mutation.deinit();
        var session = (try mutation.load(alloc)).?;
        defer session.deinit(alloc);
        try readyOldLoginForPick(alloc, issuer.provider(), &mutation, &session);
        try std.testing.expectEqualStrings("user_x", session.fx_account.?);
    }
    try std.testing.expectEqual(@as(usize, 1), issuer.userinfo_calls);
    try std.testing.expectEqual(@as(usize, 0), issuer.token_calls);
    try expectRecordHas(&fixture, "\"fx_account\":\"user_x\"");

    // The older fx signs in as another account before the next pick.
    try writeOldFxRecord(&fixture, "y-access", "y-refresh", "team_a");
    issuer.account = "user_y";
    var mutation = (try oauth_session.beginExistingMutationWith(alloc, &binding)).?;
    defer mutation.deinit();
    var session = (try mutation.load(alloc)).?;
    defer session.deinit(alloc);
    try std.testing.expectError(error.OldFxLoginChanged, readyOldLoginForPick(alloc, issuer.provider(), &mutation, &session));
}

test "a stored read of an old login now holding another account's says so, without the issuer" {
    const alloc = std.testing.allocator;
    var fixture = try installOldFxRecord(alloc, "team_a");
    defer fixture.deinit();
    var binding: oauth_session.RouteBinding = .init();
    var issuer: OldLoginIssuer = .{};
    try learnOldAccount(&issuer, &binding);
    // Another process found the older fx's new sign-in is account Y.
    const text = try alloc.print("{{\"version\":1,\"issuer\":\"https://vercel.com\",\"client_id\":\"client\",\"access_token\":\"y-access\",\"refresh_token\":\"y-refresh\",\"expires_at_ms\":{d},\"scope\":\"openid offline_access\",\"token_type\":\"Bearer\",\"team_id\":\"team_a\",\"fx_account\":\"user_y\"}}\n", .{io_mod.milliTimestamp() + hour_ms});
    defer alloc.free(text);
    try fixture.writeProfileFile("auth.json", text);
    try std.testing.expectError(error.OldFxLoginChanged, loadStoredSourceWith(alloc, .fx_login, &binding));
    // One only an older fx rewrote awaits account verification without the issuer.
    try writeOldFxRecord(&fixture, "z-access", "z-refresh", "team_a");
    try std.testing.expectError(error.FxLoginVerificationRequired, loadStoredSourceWith(alloc, .fx_login, &binding));
}

test "a refused account check renews once and checks again, also on a plain read after a 401" {
    const alloc = std.testing.allocator;
    var fixture = try installOldFxRecord(alloc, "team_a");
    defer fixture.deinit();
    var binding: oauth_session.RouteBinding = .init();
    var issuer: OldLoginIssuer = .{};
    try learnOldAccount(&issuer, &binding);
    try writeOldFxRecord(&fixture, "team-b-access", "team-b-refresh", "team_b");
    issuer.userinfo_refusals = 1;
    var credential = (try refreshFxLoginCredentialWith(alloc, issuer.provider(), null, null, "team-b-access", true, &binding)).?;
    defer credential.deinit(alloc);
    try std.testing.expectEqualStrings("rotated-access", credential.token);
    try std.testing.expectEqualStrings("team_a", credential.gatewayTeam().?);
    try std.testing.expectEqual(@as(usize, 2), issuer.token_calls);
}

test "refreshFxLoginCredentialWith checks old_login before expected_team when an older fx moves auth.json" {
    const alloc = std.testing.allocator;
    // 1. Unlearned legacy binding whose auth.json moves to team_b reports OldFxLoginChanged with 0 issuer calls.
    {
        var fixture = try installOldFxRecord(alloc, "team_a");
        defer fixture.deinit();
        try writeOldFxRecord(&fixture, "init-access", "init-refresh", "team_a");
        var binding: oauth_session.RouteBinding = .init();
        var initial = (try loadFxLoginCredentialWith(alloc, oauth_transport.unavailable_provider, &binding)).?;
        defer initial.deinit(alloc);
        try writeOldFxRecord(&fixture, "other-access", "other-refresh", "team_b");
        var issuer: OldLoginIssuer = .{};
        try std.testing.expectError(
            error.OldFxLoginChanged,
            refreshFxLoginCredentialWith(alloc, issuer.provider(), null, "team_a", initial.token, true, &binding),
        );
        try std.testing.expectEqual(@as(usize, 0), issuer.token_calls);
    }
    // 2. Learned legacy binding moved to team_b for the same account keeps team_a; wrong expected_team fails closed with 0 calls.
    {
        var fixture = try installOldFxRecord(alloc, "team_a");
        defer fixture.deinit();
        var binding: oauth_session.RouteBinding = .init();
        var issuer: OldLoginIssuer = .{};
        try learnOldAccount(&issuer, &binding);
        try writeOldFxRecord(&fixture, "team-b-access", "team-b-refresh", "team_b");
        const calls_before = issuer.token_calls;
        try std.testing.expectError(
            error.CredentialAuthorityChanged,
            refreshFxLoginCredentialWith(alloc, issuer.provider(), null, "team_c", "stale", true, &binding),
        );
        try std.testing.expectEqual(calls_before, issuer.token_calls);

        var credential = (try refreshFxLoginCredentialWith(alloc, issuer.provider(), null, "team_a", "stale", true, &binding)).?;
        defer credential.deinit(alloc);
        try std.testing.expectEqualStrings("team_a", credential.gatewayTeam().?);
    }
    // 3. Learned legacy binding moved to team_b for another account reports OldFxLoginChanged.
    {
        var fixture = try installOldFxRecord(alloc, "team_a");
        defer fixture.deinit();
        var binding: oauth_session.RouteBinding = .init();
        var issuer: OldLoginIssuer = .{};
        try learnOldAccount(&issuer, &binding);
        try writeOldFxRecord(&fixture, "y-access", "y-refresh", "team_b");
        issuer.account = "user_y";
        try std.testing.expectError(
            error.OldFxLoginChanged,
            refreshFxLoginCredentialWith(alloc, issuer.provider(), null, "team_a", "stale", true, &binding),
        );
    }
}

test "a read after a 401 renews a token userinfo refuses, then keeps the chat's team" {
    const alloc = std.testing.allocator;
    var fixture = try installOldFxRecord(alloc, "team_a");
    defer fixture.deinit();
    var binding: oauth_session.RouteBinding = .init();
    var issuer: OldLoginIssuer = .{};
    try learnOldAccount(&issuer, &binding);
    try writeOldFxRecord(&fixture, "ended-early", "team-b-refresh", "team_b");
    issuer.userinfo_refusals = 1;
    var credential = (try loadFxLoginCredentialWith(alloc, issuer.provider(), &binding)).?;
    defer credential.deinit(alloc);
    try std.testing.expectEqualStrings("rotated-access", credential.token);
    try std.testing.expectEqualStrings("team_a", credential.gatewayTeam().?);
}

test "an issuer outage during an account check spends no refresh token and pauses no chat" {
    const alloc = std.testing.allocator;
    var fixture = try installOldFxRecord(alloc, "team_a");
    defer fixture.deinit();
    var binding: oauth_session.RouteBinding = .init();
    var issuer: OldLoginIssuer = .{};
    try learnOldAccount(&issuer, &binding);
    try writeOldFxRecord(&fixture, "team-b-access", "team-b-refresh", "team_b");
    for ([_]u16{ 429, 503 }) |status| {
        issuer.userinfo_status = status;
        try std.testing.expectError(error.UserInfoUnavailable, loadFxLoginCredentialWith(alloc, issuer.provider(), &binding));
    }
    // Only the renewal that learned the account spent a token, and the record
    // is the older fx's as it wrote it.
    try std.testing.expectEqual(@as(usize, 1), issuer.token_calls);
    try expectRecordHas(&fixture, "\"refresh_token\":\"team-b-refresh\"");
    // Once the issuer answers, the check goes on as before.
    issuer.userinfo_status = 200;
    var credential = (try loadFxLoginCredentialWith(alloc, issuer.provider(), &binding)).?;
    defer credential.deinit(alloc);
    try std.testing.expectEqualStrings("team_a", credential.gatewayTeam().?);
}

const AccountLoginHome = struct {
    alloc: std.mem.Allocator,
    tmp: std.testing.TmpDir,
    home: []u8,
    env: *CredentialTestEnv,

    fn install(
        alloc: std.mem.Allocator,
        extra_env: []const [2][]const u8,
        expires_at_ms: i64,
        scope: []const u8,
    ) !AccountLoginHome {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io_mod.getIo(), ".fx");
        var fx_dir = try tmp.dir.openDir(io_mod.getIo(), ".fx", .{ .iterate = true });
        defer fx_dir.close(io_mod.getIo());
        try fx_dir.setPermissions(io_mod.getIo(), .fromMode(0o700));
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
        errdefer alloc.free(home);

        var entries: std.ArrayList([2][]const u8) = .empty;
        defer entries.deinit(alloc);
        try entries.append(alloc, .{ "HOME", home });
        try entries.appendSlice(alloc, extra_env);
        const env = try CredentialTestEnv.install(alloc, entries.items);
        errdefer env.deinit();

        const session: oauth_session.Session = .{
            .issuer = @constCast("https://vercel.com"),
            .client_id = @constCast("client"),
            .access_token = @constCast("access-1"),
            .refresh_token = @constCast("refresh-1"),
            .expires_at_ms = expires_at_ms,
            .scope = @constCast(scope),
            .token_type = @constCast("Bearer"),
            .team_slug = @constCast("team-slug"),
            .team_id = @constCast("team-id"),
            .account_id = @constCast("acct_test_1"),
        };
        try oauth_session.saveNewSession(alloc, session);
        return .{ .alloc = alloc, .tmp = tmp, .home = home, .env = env };
    }

    fn deinit(self: *AccountLoginHome) void {
        self.env.deinit();
        self.alloc.free(self.home);
        self.tmp.cleanup();
    }
};

test "gateway endpoint blocks public catalog fallback for legacy key_file" {
    defer gateway_endpoint.resetForTest();
    gateway_endpoint.setForTest("http://127.0.0.1:8787", "a.key");
    const access: CatalogAccess = .{ .authenticated = .{
        .source = .fx_login,
        .credential = "token",
        .team_context = "team_a",
        .account_id = "acct_test_1",
        .authority = .automatic,
    } };
    try std.testing.expect(access.publicFallbackAfterRejection() == null);
}

test "invalid_grant on fx_login fails closed without falling back to stored_key" {
    const alloc = std.testing.allocator;
    var home = try AccountLoginHome.install(alloc, &.{}, 1, "openid offline_access");
    defer home.deinit();
    var store_fixture = SecretStoreFixture{ .value = "stored-key" };
    var refresh = FxLoginRefreshProbe{
        .token_status = 400,
        .token_body = "{\"error\":\"invalid_grant\"}",
    };

    var resolution = try resolve(alloc, refresh.provider(), store_fixture.provider(), .refresh_if_needed);
    defer if (resolution.credential) |*credential| credential.deinit(alloc);
    try std.testing.expect(resolution.credential == null);
    try std.testing.expectEqual(@as(usize, 0), store_fixture.load_calls);
    try std.testing.expectEqual(StoredKeyReadStatus.not_attempted, resolution.stored_key_status);
    try std.testing.expectEqual(Source.fx_login, resolution.failure.?.source);
    try std.testing.expectEqual(@as(anyerror, error.InvalidGrant), resolution.failure.?.err);
}

test "ambient env preemption sets env_preempted only when unpinned over another Gateway credential" {
    const alloc = std.testing.allocator;
    {
        var home = try AccountLoginHome.install(alloc, &.{.{ "AI_GATEWAY_API_KEY", "env-key" }}, io_mod.milliTimestamp() + hour_ms, "openid offline_access");
        defer home.deinit();
        var unpinned = try resolve(alloc, oauth_transport.unavailable_provider, host.unavailable_secret_store, .stored);
        defer if (unpinned.credential) |*credential| credential.deinit(alloc);
        try std.testing.expectEqual(Source.ai_gateway_api_key, unpinned.credential.?.source);
        try std.testing.expect(unpinned.env_preempted);
        try std.testing.expect(unpinned.env_preempted_notice != null);

        var pinned = try resolvePreferring(alloc, oauth_transport.unavailable_provider, host.unavailable_secret_store, .stored, .ai_gateway_api_key);
        defer if (pinned.credential) |*credential| credential.deinit(alloc);
        try std.testing.expect(!pinned.env_preempted);
        try std.testing.expect(pinned.env_preempted_notice == null);
    }
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const empty_home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
        defer alloc.free(empty_home);
        const env = try CredentialTestEnv.install(alloc, &.{
            .{ "HOME", empty_home },
            .{ "AI_GATEWAY_API_KEY", "env-key" },
        });
        defer env.deinit();
        var sole = try resolve(alloc, oauth_transport.unavailable_provider, host.unavailable_secret_store, .stored);
        defer if (sole.credential) |*credential| credential.deinit(alloc);
        try std.testing.expect(!sole.env_preempted);
        try std.testing.expect(sole.env_preempted_notice == null);
    }
}

test "expired legacy verify session returns FxLoginVerificationRequired without refreshing, and probeStoredFxLoginWith returns unavailable" {
    const alloc = std.testing.allocator;
    var fixture = try installOldFxRecord(alloc, "team_a");
    defer fixture.deinit();
    var binding: oauth_session.RouteBinding = .init();
    var issuer: OldLoginIssuer = .{ .account = "acct_test_1" };
    try learnOldAccount(&issuer, &binding);

    const expired_text = try oldFxRecordJson(alloc, "expired-access", "expired-refresh", "team_b", 1);
    defer alloc.free(expired_text);
    try fixture.writeProfileFile("auth.json", expired_text);

    var probe = try probeStoredFxLoginWith(alloc, &binding);
    defer if (probe.credential) |*credential| credential.deinit(alloc);
    try std.testing.expectEqual(FxLoginReadStatus.unavailable, probe.fx_login_status);
    try std.testing.expectEqual(@as(anyerror, error.FxLoginVerificationRequired), probe.failure.?.err);

    try std.testing.expectError(error.FxLoginVerificationRequired, loadFxLoginCredentialWith(alloc, issuer.provider(), &binding));
    // No refresh ran after learning the account.
    try std.testing.expectEqual(@as(usize, 1), issuer.token_calls);
    try expectRecordHas(&fixture, "\"refresh_token\":\"expired-refresh\"");
}

test "discovery outage during account check maps to UserInfoUnavailable without rotating the refresh token" {
    const alloc = std.testing.allocator;
    var fixture = try installOldFxRecord(alloc, "team_a");
    defer fixture.deinit();
    var binding: oauth_session.RouteBinding = .init();
    var issuer: OldLoginIssuer = .{ .account = "acct_test_1" };
    try learnOldAccount(&issuer, &binding);
    try writeOldFxRecord(&fixture, "team-b-access", "team-b-refresh", "team_b");

    for ([_]u16{ 429, 502, 503 }) |status| {
        issuer.discovery_status = status;
        try std.testing.expectError(error.UserInfoUnavailable, loadFxLoginCredentialWith(alloc, issuer.provider(), &binding));
    }
    try std.testing.expectEqual(@as(usize, 1), issuer.token_calls);
}

test "checkOldLoginAccount with already_refreshed forbids double-rotation" {
    const alloc = std.testing.allocator;
    var fixture = try installOldFxRecord(alloc, "team_a");
    defer fixture.deinit();
    var binding: oauth_session.RouteBinding = .init();
    var issuer: OldLoginIssuer = .{ .account = "acct_test_1" };
    try learnOldAccount(&issuer, &binding);
    try writeOldFxRecord(&fixture, "team-b-access", "team-b-refresh", "team_b");

    issuer.userinfo_refusals = 2;
    var mutation = (try oauth_session.beginExistingMutationWith(alloc, &binding)).?;
    defer mutation.deinit();
    var session = (try mutation.load(alloc)).?;
    defer session.deinit(alloc);
    const check = mutation.oldLoginCheck(session);
    try std.testing.expectError(error.OldFxLoginChanged, checkOldLoginAccount(alloc, issuer.provider(), &mutation, &session, check, true));
    try std.testing.expectEqual(@as(usize, 1), issuer.token_calls);
}

test "fx login refresh preserves prior scope when omitted or empty and retires only on HTTP 400 invalid_grant" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{
        "{\"access_token\":\"rotated-access\",\"refresh_token\":\"rotated-refresh\",\"expires_in\":3600,\"token_type\":\"Bearer\"}",
        "{\"access_token\":\"rotated-access\",\"refresh_token\":\"rotated-refresh\",\"expires_in\":3600,\"scope\":\"\",\"token_type\":\"Bearer\"}",
    }) |reply| {
        var home = try AccountLoginHome.install(alloc, &.{}, 1, "openid email offline_access");
        defer home.deinit();
        var refresh = FxLoginRefreshProbe{ .token_body = reply };
        var credential = (try refreshFxLoginCredentialWith(alloc, refresh.provider(), null, null, null, true, null)).?;
        defer credential.deinit(alloc);
        var saved = (try oauth_session.load(alloc)).?;
        defer saved.deinit(alloc);
        try std.testing.expectEqualStrings("openid email offline_access", saved.scope);
        try std.testing.expectEqualStrings("acct_test_1", saved.account_id.?);
    }

    const non_retiring = [_]struct { status: u16, body: []const u8, expected: anyerror }{
        .{ .status = 400, .body = "{\"error\":\"invalid_client\"}", .expected = error.InvalidClient },
        .{ .status = 400, .body = "{\"error\":\"access_denied\"}", .expected = error.AccessDenied },
        .{ .status = 400, .body = "{\"error\":\"expired_token\"}", .expected = error.ExpiredToken },
        .{ .status = 401, .body = "{\"error\":\"invalid_grant\"}", .expected = error.OAuthRequestFailed },
        .{ .status = 403, .body = "{\"error\":\"invalid_grant\"}", .expected = error.OAuthRequestFailed },
        .{ .status = 404, .body = "{\"error\":\"invalid_grant\"}", .expected = error.OAuthRequestFailed },
    };
    for (non_retiring) |case| {
        var home = try AccountLoginHome.install(alloc, &.{}, 1, "openid offline_access");
        defer home.deinit();
        var refresh = FxLoginRefreshProbe{ .token_status = case.status, .token_body = case.body };
        try std.testing.expectError(case.expected, refreshFxLoginCredentialWith(alloc, refresh.provider(), null, null, null, true, null));
        var saved = (try oauth_session.load(alloc)) orelse return error.TestExpectedSavedLogin;
        defer saved.deinit(alloc);
        try std.testing.expectEqualStrings("acct_test_1", saved.account_id.?);
    }
}

test "catalogAccessForCredentialAndAccount preserves fx_login account_id" {
    const with_account = catalogAccessForCredentialAndAccount(.fx_login, "tok", "team_1", "acct_test_1");
    try std.testing.expectEqualStrings("acct_test_1", with_account.accountId().?);
    try std.testing.expectEqualStrings("team_1", with_account.teamContext().?);

    const without_account = catalogAccessForCredentialAndAccount(.fx_login, "tok", "team_1", null);
    try std.testing.expectEqual(@as(?[]const u8, null), without_account.accountId());

    const alloc = std.testing.allocator;
    var cred: Credential = blk: {
        const token = try alloc.dupe(u8, "tok");
        errdefer secret.zeroAndFree(alloc, token);
        const account_id = try alloc.dupe(u8, "acct_test_1");
        errdefer alloc.free(account_id);
        const team_id = try alloc.dupe(u8, "team_1");
        errdefer alloc.free(team_id);
        break :blk .{
            .token = token,
            .source = .fx_login,
            .account_id = account_id,
            .team_id = team_id,
        };
    };
    defer cred.deinit(alloc);

    const from_cred = catalogAccessAt(cred, 0);
    try std.testing.expectEqualStrings("acct_test_1", from_cred.accountId().?);
}

test "remainingGatewayEnvWarning reports non-empty gateway env variables" {
    const alloc = std.testing.allocator;
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    try std.testing.expectEqual(@as(?[]const u8, null), remainingGatewayEnvWarning());

    try env.put("AI_GATEWAY_API_KEY", "");
    try env.put("VERCEL_OIDC_TOKEN", "");
    try std.testing.expectEqual(@as(?[]const u8, null), remainingGatewayEnvWarning());

    try env.put("AI_GATEWAY_API_KEY", "test-key");
    const key_warn = remainingGatewayEnvWarning().?;
    try std.testing.expect(std.mem.find(u8, key_warn, "AI_GATEWAY_API_KEY") != null);
    try std.testing.expect(std.mem.find(u8, key_warn, "VERCEL_OIDC_TOKEN") == null);

    try env.put("VERCEL_OIDC_TOKEN", "test-oidc");
    const both_warn = remainingGatewayEnvWarning().?;
    try std.testing.expect(std.mem.find(u8, both_warn, "AI_GATEWAY_API_KEY") != null);
    try std.testing.expect(std.mem.find(u8, both_warn, "VERCEL_OIDC_TOKEN") != null);

    try env.put("AI_GATEWAY_API_KEY", "");
    const oidc_warn = remainingGatewayEnvWarning().?;
    try std.testing.expect(std.mem.find(u8, oidc_warn, "AI_GATEWAY_API_KEY") == null);
    try std.testing.expect(std.mem.find(u8, oidc_warn, "VERCEL_OIDC_TOKEN") != null);
}

test "v2 invalid_grant prevents silent fallback to stored_key on subsequent resolutions" {
    const alloc = std.testing.allocator;
    var home = try AccountLoginHome.install(alloc, &.{}, 1, "openid offline_access");
    defer home.deinit();
    var store_fixture = SecretStoreFixture{ .value = "stored-key" };
    var refresh = FxLoginRefreshProbe{
        .token_status = 400,
        .token_body = "{\"error\":\"invalid_grant\"}",
    };

    var first = try resolve(alloc, refresh.provider(), store_fixture.provider(), .refresh_if_needed);
    defer if (first.credential) |*credential| credential.deinit(alloc);
    try std.testing.expect(first.credential == null);
    try std.testing.expectEqual(@as(anyerror, error.InvalidGrant), first.failure.?.err);
    try std.testing.expect(oauth_session.v2EndedMarkerPresent());

    for ([_]LoadMode{ .refresh_if_needed, .stored }) |mode| {
        var next = try resolve(alloc, oauth_transport.unavailable_provider, store_fixture.provider(), mode);
        defer if (next.credential) |*credential| credential.deinit(alloc);
        try std.testing.expect(next.credential == null);
        try std.testing.expectEqual(FxLoginReadStatus.unavailable, next.fx_login_status);
        try std.testing.expectEqual(Source.fx_login, next.failure.?.source);
        try std.testing.expectEqual(@as(anyerror, error.InvalidGrant), next.failure.?.err);
    }

    // Without a stored API key, resolution stays absent rather than unavailable.
    var empty_store = SecretStoreFixture{ .value = null };
    var missing = try resolve(alloc, oauth_transport.unavailable_provider, empty_store.provider(), .stored);
    defer if (missing.credential) |*credential| credential.deinit(alloc);
    try std.testing.expect(missing.credential == null);
    try std.testing.expectEqual(FxLoginReadStatus.absent, missing.fx_login_status);
    try std.testing.expectEqual(StoredKeyReadStatus.not_found, missing.stored_key_status);
    try std.testing.expect(missing.failure == null);

    // Explicit preference for stored_key still works.
    var pinned = try resolvePreferring(alloc, oauth_transport.unavailable_provider, store_fixture.provider(), .stored, .stored_key);
    defer if (pinned.credential) |*credential| credential.deinit(alloc);
    try std.testing.expectEqual(Source.stored_key, pinned.credential.?.source);
    try std.testing.expectEqualStrings("stored-key", pinned.credential.?.token);

    // Clearing the ended marker (explicit logout) re-enables automatic stored_key selection.
    oauth_session.clearEndedMarker();
    try std.testing.expect(!oauth_session.v2EndedMarkerPresent());
    var restored = try resolve(alloc, oauth_transport.unavailable_provider, store_fixture.provider(), .stored);
    defer if (restored.credential) |*credential| credential.deinit(alloc);
    try std.testing.expectEqual(Source.stored_key, restored.credential.?.source);
}

test "loadStoredSource and sourceExists resolve a bound team-slug login after another fx signs in by team id" {
    const alloc = std.testing.allocator;
    var fixture = try SavedLoginFixture.install(alloc, "credentials/cold.json", .{
        .version = 2,
        .issuer = "https://vercel.com",
        .client_id = "client",
        .access_token = "old-slug-token",
        .refresh_token = "old-slug-refresh",
        .expires_at_ms = io_mod.milliTimestamp() + hour_ms,
        .scope = "openid offline_access",
        .token_type = "Bearer",
    });
    defer fixture.deinit();
    try fixture.writeProfileFile("logins/example-team.json", "{\"version\":2,\"team_slug\":\"example-team\",\"credential\":\"cold\"}\n");
    try fixture.writeProfileFile("logins.json", "{\"version\":2,\"last\":\"example-team\",\"keys\":[\"example-team\"]}\n");

    var binding: oauth_session.RouteBinding = .{};
    // First read binds this route to the slug-only key `example-team`.
    {
        var initial = (try loadStoredSourceWith(alloc, .fx_login, &binding)) orelse return error.TestExpectedCredential;
        defer initial.deinit(alloc);
        try std.testing.expectEqualStrings("old-slug-token", initial.token);
    }

    // Retire the slug-only entry and file a new login for the same team under its team id.
    try fixture.tmp.dir.deleteFile(io_mod.getIo(), ".fx/logins/example-team.json");
    const new_cred = try alloc.print(
        "{{\"version\":2,\"issuer\":\"https://vercel.com\",\"client_id\":\"client\",\"access_token\":\"new-id-token\",\"refresh_token\":\"new-id-refresh\",\"expires_at_ms\":{d},\"scope\":\"openid offline_access\",\"token_type\":\"Bearer\"}}\n",
        .{io_mod.milliTimestamp() + hour_ms},
    );
    defer alloc.free(new_cred);
    try fixture.writeProfileFile("credentials/cnew.json", new_cred);
    try fixture.writeProfileFile("logins/team_fixture.json", "{\"version\":2,\"team_id\":\"team_fixture\",\"team_slug\":\"example-team\",\"credential\":\"cnew\"}\n");
    try fixture.writeProfileFile("logins.json", "{\"version\":2,\"last\":\"team_fixture\",\"keys\":[\"team_fixture\"]}\n");

    try std.testing.expect(try sourceExists(alloc, host.unavailable_secret_store, .fx_login));
    // Without a known matching account, a bound slug-only route refuses to move
    // silently onto another entry (`NoSilentMove`), while an unbound read sees
    // the newly filed login.
    try std.testing.expect((try loadStoredSourceWith(alloc, .fx_login, &binding)) == null);
    var resolved = (try loadStoredSourceWith(alloc, .fx_login, null)) orelse return error.TestExpectedCredential;
    defer resolved.deinit(alloc);
    try std.testing.expectEqualStrings("new-id-token", resolved.token);
}

test "refreshFxSession and settleFailedFxRefresh propagate SessionChanged, and retire_fx_session propagates OutOfMemory" {
    const alloc = std.testing.allocator;
    var home = try AccountLoginHome.install(alloc, &.{}, 1, "openid offline_access");
    defer home.deinit();

    var mutation = (try oauth_session.beginExistingMutation(alloc)).?;
    defer mutation.deinit();
    var session = (try mutation.load(alloc)).?;
    defer session.deinit(alloc);

    // retire_fx_session propagates OutOfMemory instead of returning OAuthSessionCleanupUncertain.
    try std.testing.expectError(
        error.OutOfMemory,
        retire_fx_session(std.testing.failing_allocator, &mutation, &session),
    );

    // Swing the entry pin so mutation.save reports SessionChanged on both save paths.
    try home.tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".fx/logins/acct_test_1.team-id.json",
        .data = "{\"version\":2,\"account_id\":\"acct_test_1\",\"team_id\":\"team-id\",\"credential\":\"acct_other\"}\n",
        .flags = .{ .permissions = .fromMode(0o600) },
    });
    var refresh = FxLoginRefreshProbe{
        .token_body = "{\"access_token\":\"new-access\",\"refresh_token\":\"rot-1\",\"expires_in\":3600,\"scope\":\"openid offline_access\",\"token_type\":\"Bearer\"}",
    };
    try std.testing.expectError(
        error.SessionChanged,
        refreshFxSession(alloc, refresh.provider(), &mutation, &session),
    );
    var progress: IssuerProgress = .{};
    try std.testing.expectError(
        error.SessionChanged,
        settleFailedFxRefresh(alloc, &mutation, &session, &progress, .save_failed, @constCast("rot-2")),
    );
}
