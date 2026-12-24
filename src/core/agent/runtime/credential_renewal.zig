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
const runtime_deps = @import("deps.zig");

const Allocator = std.mem.Allocator;
const AgentRuntimeDeps = runtime_deps.AgentRuntimeDeps;
const CredentialRefreshMode = runtime_deps.CredentialRefreshMode;
const RefreshedGatewayCredential = runtime_deps.RefreshedGatewayCredential;
const TraceContext = debug_trace.TraceContext;

/// Errors where the host could not safely verify or persist the sign-in, so a
/// caller must fail closed instead of sending or reusing a stale credential.
pub const FailClosedError = error{
    SessionChanged,
    LoginCredentialNotSaved,
    CredentialStorageUnavailable,
    FxLoginAccountChanged,
    OAuthSessionCleanupUncertain,
};

/// One-line notice shown in the terminal when `fx_login` switched to another
/// account while a turn is held for sign-in (`error.FxLoginAccountChanged`).
pub const fx_login_account_changed_message = "Signed in to a different account. A turn cannot change account, so this prompt waits; press Esc to cancel.";
/// Short reason for `fx_login_account_changed_message` in the sign-in wait
/// status row (`recovery.signInStatus`).
pub const fx_login_account_changed_reason = "Signed in to a different account · press Esc to cancel";

pub fn isAccountChangedDetail(detail: ?[]const u8) bool {
    const text = detail orelse return false;
    return std.mem.eql(u8, text, fx_login_account_changed_message);
}

pub const LoadError = Allocator.Error || FailClosedError;

fn asFailClosedError(err: anyerror) ?FailClosedError {
    return switch (err) {
        error.SessionChanged => error.SessionChanged,
        error.LoginCredentialNotSaved => error.LoginCredentialNotSaved,
        error.CredentialStorageUnavailable => error.CredentialStorageUnavailable,
        error.FxLoginAccountChanged => error.FxLoginAccountChanged,
        error.OAuthSessionCleanupUncertain => error.OAuthSessionCleanupUncertain,
        else => null,
    };
}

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
    /// Fail-closed error returned while reloading or forcing a refresh. When
    /// non-null, `stored`, `forced`, and `resend` are cleared so the caller
    /// never replays or adopts a stale credential.
    failure: ?FailClosedError = null,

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

/// The sign-in's credential from the host in `mode`, owned by the caller.
/// `load` for the step before a model request: `no_active_google_account`
/// is set when the host found that the Google account this sign-in holds
/// signed out and no account is active, so the request must not go out with
/// that account's token, and `sign_in_detail` records any host-named sign-in
/// reason such as `fx_login_account_changed_message` when held.
pub fn loadBeforeRequest(
    deps: *const AgentRuntimeDeps,
    alloc: Allocator,
    sign_in: SignIn,
    mode: CredentialRefreshMode,
    trace_ctx: TraceContext,
    no_active_google_account: *bool,
    sign_in_detail: *?[]const u8,
) LoadError!?RefreshedGatewayCredential {
    sign_in_detail.* = null;
    const loaded = try loadCheckingSignIn(deps, alloc, sign_in, mode, null, trace_ctx, sign_in_detail);
    no_active_google_account.* = sign_in_detail.* != null and sign_in_detail.*.?.ptr == credentials.no_active_google_account_message.ptr;
    return loaded;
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
        debug_trace.eventf("gateway", "turn_account_unchecked", trace_ctx, "err={s}", .{@errorName(err)});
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
) LoadError!?RefreshedGatewayCredential {
    var unused: ?[]const u8 = null;
    return loadCheckingSignIn(deps, alloc, sign_in, mode, rejected_token, trace_ctx, &unused);
}

fn loadCheckingSignIn(
    deps: *const AgentRuntimeDeps,
    alloc: Allocator,
    sign_in: SignIn,
    mode: CredentialRefreshMode,
    rejected_token: ?[]const u8,
    trace_ctx: TraceContext,
    sign_in_detail: *?[]const u8,
) LoadError!?RefreshedGatewayCredential {
    const source = sign_in.source orelse return null;
    if (!credentials.sourceRenewsAfterRejection(source)) return null;
    const refresh = deps.refresh_gateway_credential orelse return null;
    return refresh(deps.ctx, alloc, source, mode, sign_in.account_id, rejected_token) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (err == error.GoogleSignInRequired) sign_in_detail.* = credentials.google_sign_in_required_message;
        if (err == error.GoogleNoActiveAccount) sign_in_detail.* = credentials.no_active_google_account_message;
        if (err == error.OldFxLoginChanged) sign_in_detail.* = credentials.older_fx_changed_login_message;
        if (err == error.FxLoginAccountChanged) {
            sign_in_detail.* = fx_login_account_changed_message;
            if (deps.hold_prompt_on_account_change) {
                debug_trace.eventf(
                    "gateway",
                    "credential_refresh_held",
                    trace_ctx,
                    "source={s} mode={s} reason=fx_login_account_changed",
                    .{ @tagName(source), @tagName(mode) },
                );
                return null;
            }
        }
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
        debug_trace.eventf(
            "gateway",
            "credential_refresh_failed",
            trace_ctx,
            "source={s} mode={s} err={s}",
            .{ @tagName(source), @tagName(mode), @errorName(err) },
        );
        if (asFailClosedError(err)) |fail_closed| return fail_closed;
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
    const stored_or_null = loadCheckingSignIn(deps, alloc, sign_in, .reload, null, trace_ctx, &sign_in_detail) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SessionChanged,
        error.LoginCredentialNotSaved,
        error.CredentialStorageUnavailable,
        error.FxLoginAccountChanged,
        error.OAuthSessionCleanupUncertain,
        => |fail_closed| return .{ .sign_in_detail = sign_in_detail, .failure = fail_closed },
    };
    const stored = stored_or_null orelse {
        debug_trace.eventf("gateway", "credential_renewal_skipped", trace_ctx, "reason=no_usable_stored_credential", .{});
        return .{ .sign_in_detail = sign_in_detail };
    };
    errdefer free(alloc, stored);
    if (!std.mem.eql(u8, stored.token, rejected)) return .{ .stored = stored, .resend = stored.token.len > 0 };
    const forced_or_null = loadCheckingSignIn(deps, alloc, sign_in, .force, rejected, trace_ctx, &sign_in_detail) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SessionChanged,
        error.LoginCredentialNotSaved,
        error.CredentialStorageUnavailable,
        error.FxLoginAccountChanged,
        error.OAuthSessionCleanupUncertain,
        => |fail_closed| {
            free(alloc, stored);
            return .{ .sign_in_detail = sign_in_detail, .failure = fail_closed };
        },
    };
    const forced = forced_or_null orelse
        return .{ .stored = stored, .sign_in_detail = sign_in_detail };
    return .{
        .stored = stored,
        .forced = forced,
        .resend = forced.token.len > 0 and !std.mem.eql(u8, forced.token, rejected),
    };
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
    deps.hold_prompt_on_account_change = false;
    const sign_in: SignIn = .{ .source = .google_subscription, .account_id = "sub-a" };

    deps.refresh_gateway_credential = Refresh.noActive;
    const no_active = try renewRejected(&deps, std.testing.allocator, sign_in, "ya29.rejected", .{});
    try std.testing.expectEqualStrings(credentials.no_active_google_account_message, no_active.sign_in_detail.?);
    try std.testing.expect(!no_active.resend);

    deps.refresh_gateway_credential = Refresh.signIn;
    const sign_in_again = try renewRejected(&deps, std.testing.allocator, sign_in, "ya29.rejected", .{});
    try std.testing.expectEqualStrings(credentials.google_sign_in_required_message, sign_in_again.sign_in_detail.?);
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
    deps.hold_prompt_on_account_change = false;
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

test "fail-closed refresh errors propagate from loadBeforeRequest and surface on renewRejected" {
    const alloc = std.testing.allocator;
    const Hook = struct {
        err: anyerror,
        stored_before_force_err: bool = false,

        fn refresh(raw: *anyopaque, a: Allocator, _: types.CredentialSource, mode: CredentialRefreshMode, _: ?[]const u8, _: ?[]const u8) anyerror!?RefreshedGatewayCredential {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.stored_before_force_err and mode == .reload) {
                return .{ .token = try a.dupe(u8, "rejected-tok") };
            }
            return self.err;
        }
    };
    const errors = [_]FailClosedError{
        error.SessionChanged,
        error.LoginCredentialNotSaved,
        error.CredentialStorageUnavailable,
        error.FxLoginAccountChanged,
        error.OAuthSessionCleanupUncertain,
    };
    const sign_in: SignIn = .{ .source = .fx_login, .account_id = "acct_1" };
    for (errors) |expected| {
        var hook: Hook = .{ .err = expected };
        var deps: AgentRuntimeDeps = undefined;
        deps.ctx = &hook;
        deps.hold_prompt_on_account_change = false;
        deps.refresh_gateway_credential = Hook.refresh;
        var no_google = false;
        var detail: ?[]const u8 = null;
        try std.testing.expectError(expected, loadBeforeRequest(&deps, alloc, sign_in, .if_needed, .{}, &no_google, &detail));

        const reload_fail = try renewRejected(&deps, alloc, sign_in, "rejected-tok", .{});
        try std.testing.expectEqual(@as(?FailClosedError, expected), reload_fail.failure);
        try std.testing.expect(!reload_fail.resend);
        try std.testing.expect(reload_fail.stored == null);
        try std.testing.expect(reload_fail.forced == null);

        hook.stored_before_force_err = true;
        const force_fail = try renewRejected(&deps, alloc, sign_in, "rejected-tok", .{});
        try std.testing.expectEqual(@as(?FailClosedError, expected), force_fail.failure);
        try std.testing.expect(!force_fail.resend);
        try std.testing.expect(force_fail.stored == null);
        try std.testing.expect(force_fail.forced == null);
    }

    // Cancelled continues returning null from loadBeforeRequest.
    var cancelled_hook: Hook = .{ .err = error.Cancelled };
    var cancelled_deps: AgentRuntimeDeps = undefined;
    cancelled_deps.ctx = &cancelled_hook;
    cancelled_deps.hold_prompt_on_account_change = false;
    cancelled_deps.refresh_gateway_credential = Hook.refresh;
    var no_google = false;
    var detail: ?[]const u8 = null;
    try std.testing.expect((try loadBeforeRequest(&cancelled_deps, alloc, sign_in, .if_needed, .{}, &no_google, &detail)) == null);
    try std.testing.expect(detail == null);
}

test "hold_prompt_on_account_change keeps FxLoginAccountChanged waiting with detail while other fail-closed errors still propagate" {
    const alloc = std.testing.allocator;
    const Hook = struct {
        err: anyerror,
        stored_before_force_err: bool = false,

        fn refresh(raw: *anyopaque, a: Allocator, _: types.CredentialSource, mode: CredentialRefreshMode, _: ?[]const u8, _: ?[]const u8) anyerror!?RefreshedGatewayCredential {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.stored_before_force_err and mode == .reload) {
                return .{ .token = try a.dupe(u8, "rejected-tok") };
            }
            return self.err;
        }
    };
    const sign_in: SignIn = .{ .source = .fx_login, .account_id = "acct_1" };

    // Terminal waiting text is one line, states why it waits, and tells the user Esc cancels it.
    try std.testing.expect(std.mem.findScalar(u8, fx_login_account_changed_message, '\n') == null);
    try std.testing.expect(std.mem.find(u8, fx_login_account_changed_message, "different account") != null);
    try std.testing.expect(std.mem.find(u8, fx_login_account_changed_message, "Esc") != null);
    try std.testing.expect(std.mem.findScalar(u8, fx_login_account_changed_reason, '\n') == null);
    try std.testing.expect(std.mem.find(u8, fx_login_account_changed_reason, "different account") != null);
    try std.testing.expect(std.mem.find(u8, fx_login_account_changed_reason, "Esc") != null);
    try std.testing.expect(isAccountChangedDetail(fx_login_account_changed_message));
    try std.testing.expect(!isAccountChangedDetail(null));
    try std.testing.expect(!isAccountChangedDetail(credentials.older_fx_changed_login_message));

    var account_hook: Hook = .{ .err = error.FxLoginAccountChanged };
    var deps: AgentRuntimeDeps = undefined;
    deps.ctx = &account_hook;
    deps.hold_prompt_on_account_change = true;
    deps.refresh_gateway_credential = Hook.refresh;
    var no_google = true;
    var detail: ?[]const u8 = null;
    try std.testing.expect((try loadBeforeRequest(&deps, alloc, sign_in, .reload, .{}, &no_google, &detail)) == null);
    try std.testing.expect(!no_google);
    try std.testing.expectEqualStrings(fx_login_account_changed_message, detail.?);
    try std.testing.expect((try load(&deps, alloc, sign_in, .stored, "rejected-tok", .{})) == null);

    const reload_held = try renewRejected(&deps, alloc, sign_in, "rejected-tok", .{});
    try std.testing.expect(reload_held.failure == null);
    try std.testing.expect(!reload_held.resend);
    try std.testing.expect(reload_held.stored == null);
    try std.testing.expect(reload_held.forced == null);
    try std.testing.expectEqualStrings(fx_login_account_changed_message, reload_held.sign_in_detail.?);

    account_hook.stored_before_force_err = true;
    const force_held = try renewRejected(&deps, alloc, sign_in, "rejected-tok", .{});
    defer if (force_held.stored) |stored| free(alloc, stored);
    try std.testing.expect(force_held.failure == null);
    try std.testing.expect(!force_held.resend);
    try std.testing.expect(force_held.forced == null);
    try std.testing.expectEqualStrings("rejected-tok", force_held.stored.?.token);
    try std.testing.expectEqualStrings(fx_login_account_changed_message, force_held.sign_in_detail.?);

    const other_errors = [_]FailClosedError{
        error.SessionChanged,
        error.LoginCredentialNotSaved,
        error.CredentialStorageUnavailable,
        error.OAuthSessionCleanupUncertain,
    };
    for (other_errors) |expected| {
        var hook: Hook = .{ .err = expected };
        deps.ctx = &hook;
        try std.testing.expectError(expected, loadBeforeRequest(&deps, alloc, sign_in, .reload, .{}, &no_google, &detail));
        const renewal = try renewRejected(&deps, alloc, sign_in, "rejected-tok", .{});
        try std.testing.expectEqual(@as(?FailClosedError, expected), renewal.failure);
        try std.testing.expect(!renewal.resend);
        try std.testing.expect(renewal.stored == null);
        try std.testing.expect(renewal.forced == null);
    }
}

test "renewRejected sets resend only when forced token is non-empty and differs from rejected" {
    const alloc = std.testing.allocator;
    const Hook = struct {
        forced: []const u8,

        fn refresh(raw: *anyopaque, a: Allocator, _: types.CredentialSource, mode: CredentialRefreshMode, _: ?[]const u8, _: ?[]const u8) anyerror!?RefreshedGatewayCredential {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const token = if (mode == .reload) "rejected-tok" else self.forced;
            return .{ .token = try a.dupe(u8, token) };
        }
    };
    const cases = [_]struct { forced: []const u8, resend: bool }{
        .{ .forced = "", .resend = false },
        .{ .forced = "rejected-tok", .resend = false },
        .{ .forced = "fresh-tok", .resend = true },
    };
    for (cases) |case| {
        var hook: Hook = .{ .forced = case.forced };
        var deps: AgentRuntimeDeps = undefined;
        deps.ctx = &hook;
        deps.hold_prompt_on_account_change = false;
        deps.refresh_gateway_credential = Hook.refresh;
        const renewal = try renewRejected(&deps, alloc, .{ .source = .fx_login }, "rejected-tok", .{});
        defer if (renewal.stored) |stored| free(alloc, stored);
        defer if (renewal.forced) |forced| free(alloc, forced);
        try std.testing.expectEqual(case.resend, renewal.resend);
        try std.testing.expect(renewal.failure == null);
    }
}
