//! RAII guard for a freshly minted OAuth `TokenSet` that has not yet been
//! durably committed to storage. If `deinit` runs before `markCommitted` or
//! `takeCommitted`, the guard revokes the grant (or queues a Vercel refresh
//! token via `pending_revocation` on failure or when no endpoint/transport is
//! supplied) and wipes the token bytes (`RULES.md` R3.9, R4.8).

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const debug_trace = @import("../shared/debug_trace.zig");
const host_target = @import("../hosts/target.zig");
const io_mod = @import("../shared/io.zig");
const oauth = @import("oauth.zig");
const oauth_transport = @import("oauth_transport.zig");
const pending_revocation = @import("pending_revocation.zig");
const secret = @import("secret.zig");

const Allocator = std.mem.Allocator;

/// Provider-specific revocation hook used by `UncommittedGrant.initCustom`
/// (for example Codex, Grok, or Google sign-ins).
const CustomRevoke = struct {
    ctx: ?*anyopaque = null,
    revoke_fn: *const fn (?*anyopaque, Allocator, *const oauth.TokenSet) void,
};

pub const UncommittedGrant = struct {
    const Self = @This();

    alloc: Allocator,
    token: oauth.TokenSet,
    committed: bool = false,
    taken: bool = false,
    provider_label: []const u8,
    transport: ?oauth_transport.Provider = null,
    revoke_endpoint: ?[]const u8 = null,
    issuer: []const u8 = "",
    client_id: []const u8 = "",
    /// Optional cancellation flag. When already set during `deinit`, network
    /// revocation is skipped and any Vercel refresh token is queued directly
    /// into `pending_revocation` (preserving quiet shutdown/hang-up semantics).
    cancel_flag: ?*const std.atomic.Value(bool) = null,
    custom_revoke: ?CustomRevoke = null,
    queue_vercel_on_failure: bool = false,

    /// Takes ownership of `token` for a Vercel OAuth grant. Borrowed string
    /// slices (`revoke_endpoint`, `issuer`, `client_id`) and `transport` must
    /// outlive the guard. Passing `null` for `transport` or `revoke_endpoint`
    /// skips synchronous HTTP revocation on `deinit` and queues the refresh
    /// token into `pending_revocation` when present.
    pub fn initVercel(
        alloc: Allocator,
        token: oauth.TokenSet,
        transport: ?oauth_transport.Provider,
        revoke_endpoint: ?[]const u8,
        issuer: []const u8,
        client_id: []const u8,
    ) Self {
        return .{
            .alloc = alloc,
            .token = token,
            .provider_label = "vercel",
            .transport = transport,
            .revoke_endpoint = revoke_endpoint,
            .issuer = issuer,
            .client_id = client_id,
            .queue_vercel_on_failure = true,
        };
    }

    /// Takes ownership of `token` with a caller-supplied revocation hook.
    pub fn initCustom(
        alloc: Allocator,
        token: oauth.TokenSet,
        provider_label: []const u8,
        custom_revoke: ?CustomRevoke,
    ) Self {
        return .{
            .alloc = alloc,
            .token = token,
            .provider_label = provider_label,
            .custom_revoke = custom_revoke,
            .queue_vercel_on_failure = false,
        };
    }

    /// Marks the grant as durably committed so `deinit` only wipes and frees
    /// the wrapped `TokenSet` without revoking or queueing it.
    pub fn markCommitted(self: *Self) void {
        self.committed = true;
    }

    /// Returns a mutable pointer to the wrapped `TokenSet` while owned by `self`.
    pub fn tokenSet(self: *Self) *oauth.TokenSet {
        return &self.token;
    }

    /// Marks the grant committed and transfers ownership of its `TokenSet` to
    /// the caller, who must call `TokenSet.deinit(alloc)`.
    pub fn takeCommitted(self: *Self) oauth.TokenSet {
        self.committed = true;
        self.taken = true;
        const owned = self.token;
        self.token = undefined;
        return owned;
    }

    /// Revokes (or queues) the wrapped grant when still uncommitted and non-empty,
    /// then wipes and frees the wrapped `TokenSet` unless taken.
    pub fn deinit(self: *Self) void {
        if (!self.taken) {
            if (!self.committed) self.revokeIfPresent();
            self.token.deinit(self.alloc);
            self.taken = true;
        }
        self.* = undefined;
    }

    fn hasTokens(self: *const Self) bool {
        if (self.token.access_token.len > 0) return true;
        if (self.token.refresh_token) |refresh| return refresh.len > 0;
        return false;
    }

    fn isCancelled(self: *const Self) bool {
        const flag = self.cancel_flag orelse return false;
        return flag.load(.acquire);
    }

    fn revokeIfPresent(self: *Self) void {
        if (!self.hasTokens()) return;
        if (self.custom_revoke) |custom| {
            custom.revoke_fn(custom.ctx, self.alloc, &self.token);
            return;
        }

        const cancelled = self.isCancelled();
        var should_queue = false;
        if (!cancelled and self.transport != null and self.revoke_endpoint != null and self.client_id.len > 0) {
            const BoundedTransport = struct {
                inner: oauth_transport.Provider,
                deadline: std.Io.Clock.Timestamp,

                fn execute(raw: ?*anyopaque, alloc: Allocator, request: oauth_transport.Request) anyerror!oauth_transport.Response {
                    const wrapper: *@This() = @ptrCast(@alignCast(raw.?));
                    var bounded = request;
                    if (bounded.deadline == null) bounded.deadline = wrapper.deadline;
                    return wrapper.inner.execute(alloc, bounded);
                }
            };
            var bounded_transport: BoundedTransport = .{
                .inner = self.transport.?,
                .deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
                    .clock = .awake,
                    .raw = .fromSeconds(5),
                }),
            };
            const transport: oauth_transport.Provider = .{
                .context = &bounded_transport,
                .execute_fn = BoundedTransport.execute,
            };
            const endpoint = self.revoke_endpoint.?;
            if (self.token.refresh_token) |refresh| {
                if (refresh.len > 0) {
                    oauth.revokeToken(self.alloc, transport, endpoint, self.client_id, refresh, .refresh_token) catch |err| {
                        debug_trace.logf("auth", "uncommitted grant refresh revocation failed provider={s} err={s}", .{ self.provider_label, @errorName(err) });
                        if (pending_revocation.retryable(err)) should_queue = true;
                    };
                }
            }
            if (self.token.access_token.len > 0) {
                oauth.revokeToken(self.alloc, transport, endpoint, self.client_id, self.token.access_token, .access_token) catch |err| {
                    debug_trace.logf("auth", "uncommitted grant access revocation failed provider={s} err={s}", .{ self.provider_label, @errorName(err) });
                    if (pending_revocation.retryable(err)) should_queue = true;
                };
            }
        } else {
            should_queue = true;
        }

        if (should_queue and self.queue_vercel_on_failure) {
            self.enqueueVercelRefresh();
        }
    }

    fn enqueueVercelRefresh(self: *const Self) void {
        if (comptime host_target.is_wasm or build_options.libfx_kernel) return;
        const refresh = self.token.refresh_token orelse {
            debug_trace.logf("auth", "uncommitted grant not queued provider={s} reason=no_refresh_token", .{self.provider_label});
            return;
        };
        if (refresh.len == 0) return;
        const kept = pending_revocation.keepUnleased(self.alloc, .fx_login, .{
            .refresh_token = refresh,
            .access_token = self.token.access_token,
            .issuer = self.issuer,
            .client_id = self.client_id,
        });
        debug_trace.logf("auth", "uncommitted grant queued provider={s} kept={}", .{ self.provider_label, kept });
    }
};

fn makeTestToken(alloc: Allocator, access: []const u8, refresh: ?[]const u8) !oauth.TokenSet {
    const owned_access = try alloc.dupe(u8, access);
    errdefer secret.zeroAndFree(alloc, owned_access);
    const owned_refresh = if (refresh) |value| try alloc.dupe(u8, value) else null;
    errdefer if (owned_refresh) |value| secret.zeroAndFree(alloc, value);
    const scope = try alloc.dupe(u8, oauth.default_scope);
    errdefer alloc.free(scope);
    const token_type = try alloc.dupe(u8, "Bearer");
    errdefer alloc.free(token_type);
    return .{
        .access_token = owned_access,
        .refresh_token = owned_refresh,
        .expires_in = 3600,
        .scope = scope,
        .token_type = token_type,
    };
}

const RevokeRecorder = struct {
    calls: usize = 0,
    fail: bool = false,

    fn provider(self: *RevokeRecorder) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(raw: ?*anyopaque, alloc: Allocator, _: oauth_transport.Request) !oauth_transport.Response {
        const self: *RevokeRecorder = @ptrCast(@alignCast(raw.?));
        self.calls += 1;
        if (self.fail) return error.OAuthTemporarilyUnavailable;
        return .{ .disposition = .accepted, .status = 200, .body = try alloc.dupe(u8, "") };
    }
};

test "UncommittedGrant.markCommitted and takeCommitted skip revocation" {
    const alloc = std.testing.allocator;
    var recorder: RevokeRecorder = .{};

    {
        const tok = try makeTestToken(alloc, "acc-1", "ref-1");
        var grant = UncommittedGrant.initVercel(alloc, tok, recorder.provider(), "https://vercel.test/oauth/revoke", "https://vercel.test", "client");
        defer grant.deinit();
        try std.testing.expectEqualStrings("acc-1", grant.tokenSet().access_token);
        grant.markCommitted();
    }
    try std.testing.expectEqual(@as(usize, 0), recorder.calls);

    {
        const tok = try makeTestToken(alloc, "acc-2", "ref-2");
        var grant = UncommittedGrant.initVercel(alloc, tok, recorder.provider(), "https://vercel.test/oauth/revoke", "https://vercel.test", "client");
        defer grant.deinit();
        var taken = grant.takeCommitted();
        defer taken.deinit(alloc);
        try std.testing.expectEqualStrings("acc-2", taken.access_token);
    }
    try std.testing.expectEqual(@as(usize, 0), recorder.calls);
}

test "UncommittedGrant uncommitted deinit revokes and queues Vercel refresh token on failure" {
    if (comptime builtin.target.os.tag == .wasi or builtin.target.os.tag == .windows) return error.SkipZigTest;
    const stored_login_testing = @import("stored_login_testing.zig");
    const alloc = std.testing.allocator;
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();

    // Successful revocation hits endpoint for both refresh and access tokens and leaves nothing queued.
    {
        var ok_recorder: RevokeRecorder = .{};
        const tok = try makeTestToken(alloc, "acc-ok", "ref-ok");
        var grant = UncommittedGrant.initVercel(alloc, tok, ok_recorder.provider(), "https://vercel.test/oauth/revoke", "https://vercel.test", "client");
        grant.deinit();
        try std.testing.expectEqual(@as(usize, 2), ok_recorder.calls);
        try pending_revocation.expectKept(pending_revocation.Place.of(.fx_login), &.{});
    }

    // Failed revocation queues the refresh token into pending_revocation.
    {
        var fail_recorder: RevokeRecorder = .{ .fail = true };
        const tok = try makeTestToken(alloc, "acc-fail", "ref-fail");
        var grant = UncommittedGrant.initVercel(alloc, tok, fail_recorder.provider(), "https://vercel.test/oauth/revoke", "https://vercel.test", "client");
        grant.deinit();
        try std.testing.expectEqual(@as(usize, 2), fail_recorder.calls);
        try pending_revocation.expectKept(pending_revocation.Place.of(.fx_login), &.{"ref-fail"});
    }

    // Cancelled grant skips network revocation and queues directly.
    {
        var cancelled_recorder: RevokeRecorder = .{};
        var cancel_flag = std.atomic.Value(bool).init(true);
        const tok = try makeTestToken(alloc, "acc-cancel", "ref-cancel");
        var grant = UncommittedGrant.initVercel(alloc, tok, cancelled_recorder.provider(), "https://vercel.test/oauth/revoke", "https://vercel.test", "client");
        grant.cancel_flag = &cancel_flag;
        grant.deinit();
        try std.testing.expectEqual(@as(usize, 0), cancelled_recorder.calls);
        try pending_revocation.expectKept(pending_revocation.Place.of(.fx_login), &.{ "ref-fail", "ref-cancel" });
    }
}

test "UncommittedGrant.initCustom invokes callback only when uncommitted" {
    const alloc = std.testing.allocator;
    const Hook = struct {
        calls: usize = 0,
        fn revoke(raw: ?*anyopaque, _: Allocator, tok: *const oauth.TokenSet) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (tok.access_token.len > 0) self.calls += 1;
        }
    };
    var hook: Hook = .{};
    {
        const tok = try makeTestToken(alloc, "acc-custom-1", "ref-custom-1");
        var grant = UncommittedGrant.initCustom(alloc, tok, "codex", .{ .ctx = &hook, .revoke_fn = Hook.revoke });
        grant.markCommitted();
        grant.deinit();
    }
    try std.testing.expectEqual(@as(usize, 0), hook.calls);

    {
        const tok = try makeTestToken(alloc, "acc-custom-2", "ref-custom-2");
        var grant = UncommittedGrant.initCustom(alloc, tok, "codex", .{ .ctx = &hook, .revoke_fn = Hook.revoke });
        grant.deinit();
    }
    try std.testing.expectEqual(@as(usize, 1), hook.calls);
}
