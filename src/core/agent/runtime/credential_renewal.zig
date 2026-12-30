//! Renews a credential the provider rejected with 401, for one more send.
//! Every fx process shares a sign-in, so the store is read first, and a
//! refresh is forced only while the store still holds the rejected token: each
//! forced refresh rotates the sign-in for all of them.

const std = @import("std");
const types = @import("../../shared/types.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const io_mod = @import("../../shared/io.zig");
const secret = @import("../../auth/secret.zig");
const credentials = @import("../../auth/credentials.zig");
const auth_runtime = @import("../../auth/auth_runtime.zig");
const runtime_deps = @import("deps.zig");

pub const refresh_retry_cause = auth_runtime.refresh_retry_cause;

const Allocator = std.mem.Allocator;
const AgentRuntimeDeps = runtime_deps.AgentRuntimeDeps;
const CredentialRefreshMode = runtime_deps.CredentialRefreshMode;
const RefreshedGatewayCredential = runtime_deps.RefreshedGatewayCredential;
const TraceContext = debug_trace.TraceContext;

/// The sign-in a request sent. Borrowed.
pub const SignIn = struct {
    source: ?types.CredentialSource,
    account_id: ?[]const u8 = null,
};

/// What the host gave after a 401. Both credentials are owned by the caller;
/// adopt `stored` first and then `forced`, or `free` them.
pub const Renewal = struct {
    /// The stored credential; null when the host holds none this sign-in can
    /// send.
    stored: ?RefreshedGatewayCredential = null,
    /// The forced refresh's credential, asked for only while the store still
    /// held the rejected token; null when there was none.
    forced: ?RefreshedGatewayCredential = null,
    /// Whether the newest credential differs from the rejected token, so one
    /// more send can work.
    resend: bool = false,
    /// What to tell the person when refresh failed for a reason only they
    /// can fix and fx can name: the Google sign-in must be renewed, no Google
    /// account is active, or an older fx changed the shared fx login and fx
    /// could not check the account; null otherwise.
    sign_in_detail: ?[]const u8 = null,
    /// Whether renewal failed due to a temporary outage and may be retried.
    temporary_failure: bool = false,

    /// The forced credential when there is one, else the stored one.
    pub fn newest(self: Renewal) ?RefreshedGatewayCredential {
        return self.forced orelse self.stored;
    }
};

pub fn free(alloc: Allocator, credential: RefreshedGatewayCredential) void {
    secret.zeroAndFree(alloc, credential.token);
    if (credential.gateway_team) |team| alloc.free(team);
    if (credential.gateway_team_label) |label| alloc.free(label);
}

/// Why a pre-request credential check refused to send with the held token.
pub const PreflightRefusal = enum {
    none,
    google_no_active_account,
    credential_unavailable,
    authority_changed,
};

/// The sign-in's credential from the host in `mode`, owned by the caller.
/// `load` for the step before a model request: `refusal` records when the host
/// found a sign-in state that must stop the request from going out with the
/// held token.
pub fn loadBeforeRequest(
    deps: *const AgentRuntimeDeps,
    alloc: Allocator,
    sign_in: SignIn,
    mode: CredentialRefreshMode,
    trace_ctx: TraceContext,
    refusal: *PreflightRefusal,
    old_fx_login_changed: *bool,
) Allocator.Error!?RefreshedGatewayCredential {
    refusal.* = .none;
    var detail: ?[]const u8 = null;
    var saw_error = false;
    const loaded = try loadCheckingSignIn(deps, alloc, sign_in, mode, null, trace_ctx, &detail, refusal, &saw_error, null);
    old_fx_login_changed.* = detail != null and detail.?.ptr == credentials.older_fx_changed_login_message.ptr;
    if (sign_in.source) |source| {
        const outcome: []const u8 = switch (refusal.*) {
            .google_no_active_account => "refused_no_google_account",
            .credential_unavailable => "refused_unavailable",
            .authority_changed => "refused_authority",
            .none => if (saw_error) "error_ignored" else "allowed",
        };
        const source_name: []const u8 = @typeInfo(types.CredentialSource).@"enum".field_names[@backingInt(source)];
        debug_trace.eventf("gateway", "auth.preflight.v1", trace_ctx, "source={s} outcome={s}", .{ source_name, outcome });
    }
    return loaded;
}

/// Checks an unlearned old login refused with `error.OldFxLoginChanged`
/// against `turn_token` during a model pick (`AgentRuntimeDeps.prove_changed_fx_login`).
pub fn proveChangedFxLogin(
    deps: *const AgentRuntimeDeps,
    alloc: Allocator,
    turn_token: []const u8,
    trace_ctx: TraceContext,
) ?runtime_deps.ChangedFxLoginProof {
    const prove = deps.prove_changed_fx_login orelse return null;
    return prove(deps.ctx, alloc, turn_token) catch |err| {
        debug_trace.eventf("gateway", "turn_account_unchecked", trace_ctx, "err={t}", .{err});
        return .unproven;
    };
}

/// What a model pick may do with `new_token` in place of `turn_token`
/// (`AgentRuntimeDeps.same_fx_login_account`). A host without the hook, or a
/// lookup that fails, such as an issuer outage, proves nothing.
pub fn turnAccountProof(
    deps: *const AgentRuntimeDeps,
    alloc: Allocator,
    turn_token: []const u8,
    new_token: []const u8,
    trace_ctx: TraceContext,
) credentials.TurnAccountProof {
    const prove = deps.same_fx_login_account orelse return .unproven;
    return prove(deps.ctx, alloc, turn_token, new_token) catch |err| {
        debug_trace.eventf("gateway", "turn_account_unchecked", trace_ctx, "err={t}", .{err});
        return .unproven;
    };
}

/// Null when its source is not refreshable, the host holds none, or the host
/// refused it, such as a stored sign-in for another account or team.
/// `rejected_token` is the token the provider refused, for a forced refresh:
/// the host refreshes only while the store still holds it.
pub fn load(
    deps: *const AgentRuntimeDeps,
    alloc: Allocator,
    sign_in: SignIn,
    mode: CredentialRefreshMode,
    rejected_token: ?[]const u8,
    trace_ctx: TraceContext,
) Allocator.Error!?RefreshedGatewayCredential {
    var unused: ?[]const u8 = null;
    return loadCheckingSignIn(deps, alloc, sign_in, mode, rejected_token, trace_ctx, &unused, null, null, null);
}

noinline fn loadCheckingSignIn(
    deps: *const AgentRuntimeDeps,
    alloc: Allocator,
    sign_in: SignIn,
    mode: CredentialRefreshMode,
    rejected_token: ?[]const u8,
    trace_ctx: TraceContext,
    sign_in_detail: *?[]const u8,
    refusal: ?*PreflightRefusal,
    saw_error: ?*bool,
    temporary_failure: ?*bool,
) Allocator.Error!?RefreshedGatewayCredential {
    if (refusal) |out| out.* = .none;
    if (saw_error) |out| out.* = false;
    if (temporary_failure) |out| out.* = false;
    const source = sign_in.source orelse return null;
    if (!credentials.sourceRenewsAfterRejection(source)) return null;
    const refresh = deps.refresh_gateway_credential orelse return null;
    return refresh(deps.ctx, alloc, source, mode, sign_in.account_id, rejected_token) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (err == error.GoogleSignInRequired) sign_in_detail.* = credentials.google_sign_in_required_message;
        if (err == error.GoogleNoActiveAccount) {
            sign_in_detail.* = credentials.no_active_google_account_message;
        }
        if (err == error.OldFxLoginChanged) sign_in_detail.* = credentials.older_fx_changed_login_message;
        const refused: PreflightRefusal = switch (err) {
            error.GoogleNoActiveAccount => .google_no_active_account,
            error.CredentialRefreshUnavailable,
            error.CredentialRefreshRejected,
            error.GoogleSessionDamaged,
            error.InvalidGoogleSession,
            error.GoogleSessionTooLarge,
            error.GoogleSessionTooManyAccounts,
            error.InvalidGrant,
            error.ExpiredToken,
            error.InvalidClient,
            error.NoRefreshToken,
            => .credential_unavailable,
            error.CredentialAuthorityChanged,
            error.ChatGptAccountChanged,
            error.GrokAccountChanged,
            error.GoogleAccountChanged,
            error.SessionChanged,
            => .authority_changed,
            else => .none,
        };
        if (refusal) |out| out.* = refused;
        if (err == error.Cancelled) {
            debug_trace.eventf(
                "gateway",
                "credential_refresh_cancelled",
                trace_ctx,
                "source={s} mode={s}",
                .{ @tagName(source), @tagName(mode) },
            );
            return null;
        }
        if (saw_error) |out| out.* = true;
        if (temporary_failure) |out| out.* = refused == .none and err != error.OAuthTransportUnavailable and auth_runtime.classifyCredentialFailure(source, err).retryable();
        debug_trace.eventf(
            "gateway",
            "credential_refresh_failed",
            trace_ctx,
            "source={s} mode={s} err={t}",
            .{ @tagName(source), @tagName(mode), err },
        );
        return null;
    };
}

/// The stored credential when another fx process already replaced
/// `rejected`, and a forced refresh only while the store still holds it
/// (`tests/e2e/auth-refresh.test.ts` "fx ask replays a rejected request with
/// the login another fx already renewed, without refreshing"). When the store
/// holds nothing this sign-in can send, such as another team's sign-in,
/// nothing is refreshed (`tests/e2e/auth-refresh.test.ts` "fx ask does not
/// refresh the login another fx signed in to another team when its request is
/// rejected"). `rejected` must be the caller's own copy: a host can free its
/// key while it loads the stored one.
pub fn renewRejected(
    deps: *const AgentRuntimeDeps,
    alloc: Allocator,
    sign_in: SignIn,
    rejected: []const u8,
    trace_ctx: TraceContext,
) Allocator.Error!Renewal {
    var sign_in_detail: ?[]const u8 = null;
    var temporary_failure = false;
    const stored = (try loadCheckingSignIn(deps, alloc, sign_in, .reload, null, trace_ctx, &sign_in_detail, null, null, &temporary_failure)) orelse {
        debug_trace.eventf("gateway", "credential_renewal_skipped", trace_ctx, "reason=no_usable_stored_credential", .{});
        return .{ .sign_in_detail = sign_in_detail, .temporary_failure = temporary_failure };
    };
    errdefer free(alloc, stored);
    if (!std.mem.eql(u8, stored.token, rejected)) return .{ .stored = stored, .resend = true };
    const forced = (try loadCheckingSignIn(deps, alloc, sign_in, .force, rejected, trace_ctx, &sign_in_detail, null, null, &temporary_failure)) orelse
        return .{ .stored = stored, .sign_in_detail = sign_in_detail, .temporary_failure = temporary_failure };
    return .{ .stored = stored, .forced = forced, .resend = true };
}

const RefreshCancelled = struct {
    fn refresh(_: *anyopaque, _: Allocator, _: types.CredentialSource, _: CredentialRefreshMode, _: ?[]const u8, _: ?[]const u8) anyerror!?RefreshedGatewayCredential {
        return error.Cancelled;
    }
};

test "a refresh that finds no Google account active tells the person so, and one that needs a new sign-in says that" {
    const Refresh = struct {
        fn noActive(_: *anyopaque, _: Allocator, _: types.CredentialSource, _: CredentialRefreshMode, _: ?[]const u8, _: ?[]const u8) anyerror!?RefreshedGatewayCredential {
            return error.GoogleNoActiveAccount;
        }
        fn signIn(_: *anyopaque, _: Allocator, _: types.CredentialSource, _: CredentialRefreshMode, _: ?[]const u8, _: ?[]const u8) anyerror!?RefreshedGatewayCredential {
            return error.GoogleSignInRequired;
        }
    };
    var marker: u8 = 0;
    var deps: AgentRuntimeDeps = undefined;
    deps.ctx = &marker;
    const sign_in: SignIn = .{ .source = .google_subscription, .account_id = "sub-a" };

    deps.refresh_gateway_credential = Refresh.noActive;
    const no_active = try renewRejected(&deps, std.testing.allocator, sign_in, "ya29.rejected", .{});
    try std.testing.expectEqualStrings(credentials.no_active_google_account_message, no_active.sign_in_detail.?);
    try std.testing.expect(!no_active.resend);
    try std.testing.expect(!no_active.temporary_failure);

    deps.refresh_gateway_credential = Refresh.signIn;
    const sign_in_again = try renewRejected(&deps, std.testing.allocator, sign_in, "ya29.rejected", .{});
    try std.testing.expectEqualStrings(credentials.google_sign_in_required_message, sign_in_again.sign_in_detail.?);
    try std.testing.expect(!sign_in_again.temporary_failure);
}

test "a cancelled sign-in refresh traces credential_refresh_cancelled, not credential_refresh_failed" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(dir);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ dir, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);

    var marker: u8 = 0;
    var deps: AgentRuntimeDeps = undefined;
    deps.ctx = &marker;
    deps.refresh_gateway_credential = RefreshCancelled.refresh;
    try std.testing.expect((try load(&deps, alloc, .{ .source = .fx_login }, .stored, null, .{})) == null);

    const io = io_mod.getIo();
    var file = try std.Io.Dir.openFileAbsolute(io, trace_path, .{});
    defer file.close(io);
    const trace = try io_mod.readFileToEnd(alloc, &file, 8192);
    defer alloc.free(trace);
    try std.testing.expectEqual(true, std.mem.find(u8, trace, "credential_refresh_cancelled") != null);
    try std.testing.expectEqual(true, std.mem.find(u8, trace, "source=fx_login mode=stored") != null);
    try std.testing.expectEqual(false, std.mem.find(u8, trace, "credential_refresh_failed") != null);
    try std.testing.expectEqual(false, std.mem.find(u8, trace, "err=Cancelled") != null);
}

test "loadBeforeRequest classifies preflight refusal outcomes and emits auth.preflight.v1" {
    const t = std.testing;
    const R = RefreshedGatewayCredential;
    const CS = types.CredentialSource;
    const M = CredentialRefreshMode;
    const S = struct {
        err: anyerror,
        fn rf(raw: *anyopaque, _: Allocator, _: CS, _: M, _: ?[]const u8, _: ?[]const u8) !?R {
            return @as(*const @This(), @ptrCast(@alignCast(raw))).err;
        }
    };
    const cases = [_]struct { e: anyerror, r: PreflightRefusal, o: []const u8 }{
        .{ .e = error.GoogleNoActiveAccount, .r = .google_no_active_account, .o = "refused_no_google_account" },
        .{ .e = error.CredentialRefreshUnavailable, .r = .credential_unavailable, .o = "refused_unavailable" },
        .{ .e = error.CredentialRefreshRejected, .r = .credential_unavailable, .o = "refused_unavailable" },
        .{ .e = error.GoogleSessionDamaged, .r = .credential_unavailable, .o = "outcome=refused_unavailable" },
        .{ .e = error.InvalidGoogleSession, .r = .credential_unavailable, .o = "outcome=refused_unavailable" },
        .{ .e = error.InvalidGrant, .r = .credential_unavailable, .o = "outcome=refused_unavailable" },
        .{ .e = error.CredentialAuthorityChanged, .r = .authority_changed, .o = "refused_authority" },
        .{ .e = error.ChatGptAccountChanged, .r = .authority_changed, .o = "refused_authority" },
        .{ .e = error.GrokAccountChanged, .r = .authority_changed, .o = "refused_authority" },
        .{ .e = error.GoogleAccountChanged, .r = .authority_changed, .o = "refused_authority" },
        .{ .e = error.SessionChanged, .r = .authority_changed, .o = "refused_authority" },
        .{ .e = error.GoogleSignInRequired, .r = .none, .o = "outcome=error_ignored" },
        .{ .e = error.OldFxLoginChanged, .r = .none, .o = "outcome=error_ignored" },
        .{ .e = error.OAuthRequestFailed, .r = .none, .o = "error_ignored" },
        .{ .e = error.Cancelled, .r = .none, .o = "allowed" },
    };
    var st: S = .{ .err = error.Cancelled };
    var deps: AgentRuntimeDeps = undefined;
    deps.ctx = &st;
    deps.refresh_gateway_credential = S.rf;
    var tr = try debug_trace.TestTraceFile.start(t.allocator, "cr.log", "gateway");
    defer tr.deinit(t.allocator);
    var cur: usize = 0;
    for (cases) |c| {
        st.err = c.e;
        var ref: PreflightRefusal = .none;
        var old = false;
        const si: SignIn = .{ .source = .chatgpt_subscription };
        try t.expect(try loadBeforeRequest(&deps, t.allocator, si, .if_needed, .{}, &ref, &old) == null);
        const bytes = try tr.read(t.allocator, 65536);
        defer t.allocator.free(bytes);
        if (c.r != .none) try t.expect(std.mem.find(u8, bytes[cur..], "outcome=error_ignored") == null);
        try t.expect(std.mem.find(u8, bytes[cur..], c.o) != null and ref == c.r);
        cur = bytes.len;
    }
    for (cases) |c| {
        if (c.r == .none) continue;
        st.err = c.e;
        try t.expect(!(try renewRejected(&deps, t.allocator, .{ .source = .chatgpt_subscription }, "tok", .{})).temporary_failure);
    }
}
