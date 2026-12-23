//! Reads a run's launch credential beside its start, so `fx acp` answers
//! `initialize` and `fx ask` gets on with its setup while the macOS Keychain
//! helper runs. The first step that needs the credential takes the result
//! (`finish`), so the store is read once. A Keychain read cannot be
//! interrupted, so `finish` and `deinit` wait for it to end.

const std = @import("std");
const auth_runtime = @import("auth_runtime.zig");
const credentials = @import("credentials.zig");
const host = @import("../hosts/host.zig");
const oauth_session = @import("oauth_session.zig");
const oauth_transport = @import("oauth_transport.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const host_target = @import("../hosts/target.zig");

const Allocator = std.mem.Allocator;

pub const Read = struct {
    alloc: Allocator,
    transport: oauth_transport.Provider,
    secret_store: host.SecretStore,
    request: auth_runtime.StartupCredentialRequest,
    /// A pipe the read writes one byte to when it ends, so a reader that
    /// waits for its input wakes for it, such as `fx acp`'s request loop.
    ended_fd: ?std.posix.fd_t = null,
    /// The task that runs `run`. Null when the read ran inline in `start`.
    task: ?std.Io.Future(void) = null,
    finished: std.atomic.Value(bool) = .init(false),
    done: std.Io.Event = .unset,
    /// Only the read writes it, before `finished`.
    result: anyerror!credentials.Resolution = .{},
    /// Owned binding populated by `run` and adopted into the caller's binding
    /// in `finishInto`, avoiding any cross-thread pointer to caller memory.
    route_binding: oauth_session.RouteBinding = .init(),

    /// Starts the read beside the caller, or reads now when no task can run
    /// beside it. `alloc` must be safe to use from another thread; the
    /// credential the read finds is allocated with it. `transport` must stay
    /// valid until `finish` or `deinit`, and `ended_fd` open until then.
    pub fn start(
        alloc: Allocator,
        transport: oauth_transport.Provider,
        secret_store: host.SecretStore,
        request: auth_runtime.StartupCredentialRequest,
        ended_fd: ?std.posix.fd_t,
    ) Allocator.Error!*Read {
        const self = try alloc.create(Read);
        self.* = .{ .alloc = alloc, .transport = transport, .secret_store = secret_store, .request = request, .ended_fd = ended_fd };
        self.task = std.Io.concurrent(io_mod.getIo(), run, .{self}) catch |err| inline_read: {
            debug_trace.logf("auth", "startup credential read runs inline err={s}", .{@errorName(err)});
            run(self);
            break :inline_read null;
        };
        return self;
    }

    fn run(self: *Read) void {
        self.result = credentials.resolveForProviderWith(
            self.alloc,
            self.transport,
            self.secret_store,
            self.request.mode,
            self.request.provider,
            self.request.preferred,
            &self.route_binding,
        );
        self.finished.store(true, .release);
        self.done.set(io_mod.getIo());
        if (comptime host_target.is_wasm) return;
        // A write that fails finds the pipe full, which already holds a wake.
        if (self.ended_fd) |fd| _ = std.c.write(fd, &[1]u8{0}, 1);
    }

    pub fn isFinished(self: *const Read) bool {
        return self.finished.load(.acquire);
    }

    /// Waits up to `timeout_ns` for the read to end. A cancelled task gets
    /// `Canceled` at once, so it sleeps the time instead.
    pub fn waitFor(self: *Read, timeout_ns: u64) void {
        self.done.waitTimeout(io_mod.getIo(), .{ .duration = .{ .raw = .fromNanoseconds(timeout_ns), .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => io_mod.sleep(timeout_ns),
        };
    }

    /// Waits for the read, frees it, and gives what it found. The caller
    /// owns the credential.
    pub fn finish(self: *Read) anyerror!credentials.Resolution {
        return self.finishInto(null);
    }

    /// Waits for the read, adopts its resolved login binding into `dest` when
    /// `dest` is still unbound, frees the read, and returns what it found.
    pub fn finishInto(self: *Read, dest: ?*oauth_session.RouteBinding) anyerror!credentials.Resolution {
        if (self.task) |*task| task.await(io_mod.getIo());
        if (dest) |target| target.adoptIfUnbound(&self.route_binding);
        const result = self.result;
        self.alloc.destroy(self);
        return result;
    }

    /// `finish` for a read no step takes, such as at shutdown.
    pub fn deinit(self: *Read) void {
        const alloc = self.alloc;
        var resolution = self.finish() catch return;
        if (resolution.credential) |*credential| credential.deinit(alloc);
    }
};

test "a launch credential read runs beside its caller, which takes the login it found from that one read" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var home: @import("stored_login_testing.zig").StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    var keychain: oauth_session.FakeOAuthKeychain = .{ .alloc = alloc, .hold_loads = .init(true) };
    defer keychain.deinit();
    keychain.install();
    try oauth_session.seedLoginForTest(alloc, &keychain, oauth_session.test_keychain_login_json);
    defer oauth_session.FakeOAuthKeychain.uninstall();

    const read = try Read.start(alloc, oauth_transport.unavailable_provider, host.unavailable_secret_store, .{
        .provider = .gateway,
        .preferred = .fx_login,
        .mode = .refresh_if_needed,
    }, null);
    try keychain.awaitLoadStarted();
    try std.testing.expect(!read.isFinished());
    keychain.release();
    var resolution = try read.finish();
    defer if (resolution.credential) |*credential| credential.deinit(alloc);
    try std.testing.expect(!keychain.timed_out.load(.acquire));
    try std.testing.expectEqualStrings("keychain-access", resolution.credential.?.token);
    try std.testing.expectEqual(@as(usize, 1), keychain.load_calls);
}

test "a launch credential read that no step takes frees its login" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var home: @import("stored_login_testing.zig").StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    var keychain: oauth_session.FakeOAuthKeychain = .{ .alloc = alloc };
    defer keychain.deinit();
    keychain.install();
    try oauth_session.seedLoginForTest(alloc, &keychain, oauth_session.test_keychain_login_json);
    defer oauth_session.FakeOAuthKeychain.uninstall();

    const read = try Read.start(alloc, oauth_transport.unavailable_provider, host.unavailable_secret_store, .{
        .provider = .gateway,
        .preferred = .fx_login,
        .mode = .refresh_if_needed,
    }, null);
    // The testing allocator fails the test on a login left unfreed.
    read.deinit();
    try std.testing.expectEqual(@as(usize, 1), keychain.load_calls);
}

test "a launch credential lookup answers only the read it stands for" {
    const request: auth_runtime.StartupCredentialRequest = .{ .provider = .gateway, .preferred = .fx_login, .mode = .refresh_if_needed };
    try std.testing.expect(request.answers(.gateway, .fx_login, .refresh_if_needed));
    try std.testing.expect(!request.answers(.gateway, .fx_login, .stored));
    try std.testing.expect(!request.answers(.gateway, null, .refresh_if_needed));
    try std.testing.expect(!request.answers(.codex, .fx_login, .refresh_if_needed));
    // The Gateway reads a ChatGPT preference as none.
    const automatic: auth_runtime.StartupCredentialRequest = .{ .provider = .gateway, .preferred = null, .mode = .refresh_if_needed };
    try std.testing.expect(automatic.answers(.gateway, .chatgpt_subscription, .refresh_if_needed));
}

test "finishInto adopts the resolved login binding so prepareCredentialWith stays pinned after another team becomes last" {
    const alloc = std.testing.allocator;
    const stored_login_testing = @import("stored_login_testing.zig");
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();

    try home.store("tok-team-a", "team_a", stored_login_testing.far_future_ms);
    var binding: oauth_session.RouteBinding = .init();
    {
        const read = try Read.start(alloc, oauth_transport.unavailable_provider, host.unavailable_secret_store, .{
            .provider = .gateway,
            .preferred = null,
            .mode = .stored,
        }, null);
        var resolution = try read.finishInto(&binding);
        defer if (resolution.credential) |*credential| credential.deinit(alloc);
        try std.testing.expectEqualStrings("team_a", resolution.credential.?.gatewayTeam().?);
    }
    try std.testing.expect(binding.isBound());

    // Another fx switches the profile's last team to team_b.
    try home.store("tok-team-b", "team_b", stored_login_testing.far_future_ms);

    // Bound preparation (as used by ACP and cross-provider subagents) stays on team_a.
    var prepared = (try auth_runtime.prepareCredentialWith(
        alloc,
        oauth_transport.unavailable_provider,
        host.unavailable_secret_store,
        .gateway,
        null,
        &binding,
    )).?;
    defer prepared.deinit(alloc);
    try std.testing.expectEqualStrings("team_a", prepared.gatewayTeam().?);
    try std.testing.expectEqualStrings("tok-team-a", prepared.token);
}
