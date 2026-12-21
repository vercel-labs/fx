//! Every connected account's usage at once, without switching providers:
//! one `Dashboard` for each built-in provider, each with its own sign-in,
//! fetch, floor, timer and cache entry, and a row for each configured
//! connection, which fx lists but never fetches. `usage.zig` documents the
//! report states and the refresh rules;
//! `tests/tla/usage/ConnectedAccounts.tla` models them.

const std = @import("std");
const builtin = @import("builtin");
const usage = @import("usage.zig");

const Allocator = std.mem.Allocator;
const Dashboard = usage.Dashboard;
const Credential = usage.Credential;
const Host = usage.Host;
const Snapshot = usage.Snapshot;
const Status = usage.Status;
const Unavailable = usage.Unavailable;

/// The built-in providers with an account, in the order their rows show.
pub const Provider = enum { gateway, codex, grok, google };

/// What the host found for one built-in provider.
pub const SignIn = union(enum) {
    /// No sign-in: the provider has no row.
    not_connected,
    /// The sign-in to read with. Borrowed for the call that receives it.
    credential: Credential,
    /// Signed in, but not with anything that can read usage.
    unavailable: Unavailable,
};

/// The sign-ins the host found now. Borrowed for the call that receives it.
pub const Connections = struct {
    built_in: std.EnumArray(Provider, SignIn) = .initFill(.not_connected),
    /// The configured connections' names, in settings order. The settings
    /// registry holds at most `configured_provider.max_providers` of them.
    configured: []const []const u8 = &.{},
};

pub const Account = union(enum) {
    built_in: Provider,
    configured: []const u8,
};

pub const Row = struct {
    account: Account,
    status: Status,
    /// When the report shown was fetched; null before the first.
    fetched_at_ms: ?i64,
    /// Every number a built-in account reports: budgets, credits, plan
    /// windows and their resets. Null for a configured connection.
    report: ?Snapshot,
    /// Account identifier for a connected built-in sign-in, when known.
    /// Borrowed from `Overview.arena`.
    account_id: ?[]const u8 = null,
};

/// Every account's row at one moment. Caller owns it.
pub const Overview = struct {
    arena: std.heap.ArenaAllocator,
    rows: []Row,
    now_ms: i64,

    pub fn deinit(self: *Overview) void {
        for (self.rows) |*row| if (row.report) |*r| r.deinit();
        self.arena.deinit();
    }
};

const configured_status: Status = .{ .unavailable = .unsupported_provider };

pub const Accounts = struct {
    gpa: Allocator,
    host: Host,
    dashboards: std.EnumArray(Provider, Dashboard),
    connected: std.EnumSet(Provider) = .empty,
    /// Owned account ID for each currently connected built-in provider, when known.
    account_ids: std.EnumArray(Provider, ?[]u8) = .initFill(null),
    /// Owned copies of the configured connections' names.
    configured: [][]u8 = &.{},
    is_open: bool = false,

    /// Reads nothing and fetches nothing.
    pub fn init(gpa: Allocator, host: Host) Accounts {
        return .{
            .gpa = gpa,
            .host = host,
            .dashboards = .initFill(Dashboard.init(gpa, host)),
        };
    }

    /// Cancels every fetch in flight, waits for each, and frees everything.
    pub fn deinit(self: *Accounts) void {
        self.cancelFetches();
        for (&self.dashboards.values) |*dashboard| dashboard.deinit();
        freeAccountIdArray(self.gpa, &self.account_ids);
        self.freeConfigured();
        self.* = init(self.gpa, self.host);
    }

    /// Shows what is cached for each sign-in at once and fetches each account
    /// whose floor allows. A switched sign-in starts over; a dropped one
    /// cancels its fetch. Never waits on the network.
    pub fn open(self: *Accounts, connections: Connections) Allocator.Error!void {
        const names = try copyNames(self.gpa, connections.configured);
        errdefer {
            for (names) |name| self.gpa.free(name);
            self.gpa.free(names);
        }
        const account_ids = try copyAccountIds(self.gpa, connections);
        self.freeConfigured();
        self.configured = names;
        freeAccountIdArray(self.gpa, &self.account_ids);
        self.account_ids = account_ids;
        self.is_open = true;
        for (std.enums.values(Provider)) |provider| {
            const dashboard = self.dashboards.getPtr(provider);
            switch (connections.built_in.get(provider)) {
                .not_connected => {
                    dashboard.forget();
                    self.connected.remove(provider);
                },
                .credential => |credential| {
                    var scoped = credential;
                    if (scoped.scope != .api_key) {
                        if (scoped.account_id) |account_id| if (account_id.len > 0) {
                            scoped.subject = account_id;
                        };
                    }
                    dashboard.open(scoped);
                    self.connected.insert(provider);
                },
                .unavailable => |reason| {
                    dashboard.openUnavailable(reason);
                    self.connected.insert(provider);
                },
            }
        }
    }

    pub fn close(self: *Accounts) void {
        self.is_open = false;
        for (&self.dashboards.values) |*dashboard| dashboard.close();
    }

    /// Ctrl+R: every connected account with no fetch in flight starts one.
    pub fn refresh(self: *Accounts) void {
        var it = self.connected.iterator();
        while (it.next()) |provider| _ = self.dashboards.getPtr(provider).refresh();
    }

    /// Call from the event loop while open: starts each account's owed first
    /// fetch and its 15-minute refresh when due.
    pub fn tick(self: *Accounts) void {
        if (!self.is_open) return;
        var it = self.connected.iterator();
        while (it.next()) |provider| self.dashboards.getPtr(provider).tick();
    }

    /// Waits for every fetch in flight, as `Dashboard.waitForFetchUnless`
    /// does: once `stop` is set, it cancels them.
    pub fn waitForFetchesUnless(self: *Accounts, stop: *const std.atomic.Value(bool)) void {
        for (&self.dashboards.values) |*dashboard| {
            if (!dashboard.awaitFetchUnless(stop)) {
                self.cancelFetches();
                break;
            }
        }
        for (&self.dashboards.values) |*dashboard| dashboard.waitForFetchUnless(stop);
    }

    /// Cancels every fetch at once, so they all end together rather than one
    /// after another (RULES.md R2.4, R2.5).
    fn cancelFetches(self: *Accounts) void {
        for (&self.dashboards.values) |*dashboard| dashboard.cancelFetch();
    }

    /// Changes whenever the overview may differ; redraw when it moves.
    pub fn generationCount(self: *const Accounts) u64 {
        var sum: u64 = 0;
        for (&self.dashboards.values) |*dashboard| sum +%= dashboard.generationCount();
        return sum;
    }

    pub fn snapshot(self: *Accounts, gpa: Allocator) Allocator.Error!Overview {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const rows = try arena.allocator().alloc(Row, self.connected.count() + self.configured.len);
        var built: usize = 0;
        errdefer for (rows[0..built]) |*row| if (row.report) |*r| r.deinit();
        var it = self.connected.iterator();
        while (it.next()) |provider| {
            const account_id = if (self.account_ids.get(provider)) |id| try arena.allocator().dupe(u8, id) else null;
            const report = try self.dashboards.getPtr(provider).snapshot(gpa);
            rows[built] = .{
                .account = .{ .built_in = provider },
                .status = report.status,
                .fetched_at_ms = report.fetchedAtMs(),
                .report = report,
                .account_id = account_id,
            };
            built += 1;
        }
        for (self.configured) |name| {
            rows[built] = .{
                .account = .{ .configured = try arena.allocator().dupe(u8, name) },
                .status = configured_status,
                .fetched_at_ms = null,
                .report = null,
            };
            built += 1;
        }
        return .{ .arena = arena, .rows = rows, .now_ms = self.host.now_fn(self.host.ctx) };
    }

    fn freeConfigured(self: *Accounts) void {
        for (self.configured) |name| self.gpa.free(name);
        self.gpa.free(self.configured);
        self.configured = &.{};
    }
};

/// Caller owns each non-null entry and frees the array with `freeAccountIdArray`.
fn copyAccountIds(gpa: Allocator, connections: Connections) Allocator.Error!std.EnumArray(Provider, ?[]u8) {
    var copies: std.EnumArray(Provider, ?[]u8) = .initFill(null);
    errdefer freeAccountIdArray(gpa, &copies);
    for (std.enums.values(Provider)) |provider| {
        switch (connections.built_in.get(provider)) {
            .credential => |credential| if (credential.account_id) |id| if (id.len > 0) {
                copies.set(provider, try gpa.dupe(u8, id));
            },
            .not_connected, .unavailable => {},
        }
    }
    return copies;
}

fn freeAccountIdArray(gpa: Allocator, ids: *std.EnumArray(Provider, ?[]u8)) void {
    for (&ids.values) |*slot| {
        if (slot.*) |id| gpa.free(id);
        slot.* = null;
    }
}

/// Caller owns the result and each name.
fn copyNames(gpa: Allocator, names: []const []const u8) Allocator.Error![][]u8 {
    const copies = try gpa.alloc([]u8, names.len);
    var copied: usize = 0;
    errdefer {
        for (copies[0..copied]) |name| gpa.free(name);
        gpa.free(copies);
    }
    for (names) |name| {
        copies[copied] = try gpa.dupe(u8, name);
        copied += 1;
    }
    return copies;
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;
const Service = usage.Service;

/// One fake provider per service, which a test can hold, so a fetch stays in
/// flight until it lets go or the account cancels it, or make answer with a
/// report fx cannot read.
const FakeProviders = struct {
    mutex: std.Io.Mutex = .init,
    now_ms: std.atomic.Value(i64) = .init(20737 * std.time.ms_per_day + 3 * std.time.ms_per_hour),
    requests: std.EnumArray(Service, usize) = .initFill(0),
    held: std.EnumArray(Service, std.atomic.Value(bool)) = .initFill(.init(false)),
    entered: std.EnumArray(Service, std.atomic.Value(bool)) = .initFill(.init(false)),
    unreadable: std.EnumArray(Service, std.atomic.Value(bool)) = .initFill(.init(false)),
    /// A sign-in's token that no request should carry, and how many did.
    stale_bearer: ?[]const u8 = null,
    stale_requests: usize = 0,
    /// Each service's request in flight's cancel flag.
    cancels: std.EnumArray(Service, ?*std.atomic.Value(bool)) = .initFill(null),
    /// A held request saw its cancel while another held request had none yet.
    cancelled_alone: std.atomic.Value(bool) = .init(false),

    const gateway_body = "{\"results\":[{\"model\":\"anthropic/claude-opus-5.5\",\"request_count\":10,\"input_tokens\":5,\"total_cost\":2.5}]}";
    const codex_body = "{\"plan_type\":\"plus\",\"rate_limit\":{\"allowed\":true,\"limit_reached\":false,\"primary_window\":{\"used_percent\":18,\"limit_window_seconds\":18000,\"reset_after_seconds\":7200,\"reset_at\":null},\"secondary_window\":{\"used_percent\":37,\"limit_window_seconds\":604800,\"reset_after_seconds\":345600,\"reset_at\":null}},\"credits\":{\"has_credits\":false,\"unlimited\":false,\"balance\":null}}";
    const grok_billing_body = "{\"config\":{\"creditUsagePercent\":36,\"currentPeriod\":{\"type\":\"USAGE_PERIOD_TYPE_WEEKLY\",\"end\":\"2026-10-15T00:00:00Z\"},\"productUsage\":[],\"prepaidBalance\":{\"val\":1250},\"onDemandCap\":{\"val\":10000},\"onDemandUsed\":{}}}";
    const grok_settings_body = "{\"subscription_tier_display\":\"SuperGrok\",\"on_demand_enabled\":true}";
    const google_body = "{\"remainingPercentage\":91,\"resetTime\":\"2026-11-01T00:00:00Z\",\"modelUsages\":[]}";

    fn host(self: *FakeProviders, home: []const u8) Host {
        return .{ .ctx = self, .fetch_fn = fetch, .now_fn = now, .io_fn = testIo, .home = home };
    }

    fn now(ctx: ?*anyopaque) i64 {
        const self: *FakeProviders = @ptrCast(@alignCast(ctx.?));
        return self.nowMs();
    }

    fn nowMs(self: *const FakeProviders) i64 {
        return self.now_ms.load(.acquire);
    }

    fn advance(self: *FakeProviders, ms: i64) void {
        _ = self.now_ms.fetchAdd(ms, .acq_rel);
    }

    fn setUnreadable(self: *FakeProviders, service: Service, unreadable: bool) void {
        self.unreadable.getPtr(service).store(unreadable, .release);
    }

    fn testIo(_: ?*anyopaque) std.Io {
        return testing.io;
    }

    fn fetch(ctx: ?*anyopaque, alloc: Allocator, request: usage.Request, cancel: *std.atomic.Value(bool)) usage.FetchError!usage.Response {
        const self: *FakeProviders = @ptrCast(@alignCast(ctx.?));
        {
            self.mutex.lockUncancelable(testing.io);
            defer self.mutex.unlock(testing.io);
            self.requests.getPtr(request.service).* += 1;
            if (self.stale_bearer) |stale| {
                if (std.mem.eql(u8, stale, request.bearer)) self.stale_requests += 1;
            }
            self.cancels.set(request.service, cancel);
        }
        defer {
            self.mutex.lockUncancelable(testing.io);
            defer self.mutex.unlock(testing.io);
            self.cancels.set(request.service, null);
        }
        self.entered.getPtr(request.service).store(true, .release);
        while (self.held.getPtr(request.service).load(.acquire)) {
            if (cancel.load(.acquire)) {
                self.noteCancelled(request.service);
                return error.Cancelled;
            }
            std.atomic.spinLoopHint();
        }
        if (cancel.load(.acquire)) return error.Cancelled;
        if (self.unreadable.getPtr(request.service).load(.acquire)) return .{ .status = 200, .body = try alloc.dupe(u8, "<html>") };
        const body = switch (request.service) {
            .gateway => gateway_body,
            .vercel_api => "{\"users\":[]}",
            .chatgpt => if (std.mem.eql(u8, request.path, usage.codex.path)) codex_body else "{}",
            .grok => if (std.mem.eql(u8, request.path, usage.grok.settings_path)) grok_settings_body else grok_billing_body,
            .google => google_body,
        };
        return .{ .status = 200, .body = try alloc.dupe(u8, body) };
    }

    fn noteCancelled(self: *FakeProviders, cancelled: Service) void {
        self.mutex.lockUncancelable(testing.io);
        defer self.mutex.unlock(testing.io);
        for (std.enums.values(Service)) |service| {
            if (service == cancelled or !self.held.getPtr(service).load(.acquire)) continue;
            const other = self.cancels.get(service) orelse continue;
            if (!other.load(.acquire)) self.cancelled_alone.store(true, .release);
        }
    }

    fn count(self: *FakeProviders, service: Service) usize {
        self.mutex.lockUncancelable(testing.io);
        defer self.mutex.unlock(testing.io);
        return self.requests.get(service);
    }

    fn hold(self: *FakeProviders, service: Service) void {
        self.entered.getPtr(service).store(false, .release);
        self.held.getPtr(service).store(true, .release);
    }

    fn release(self: *FakeProviders, service: Service) void {
        self.held.getPtr(service).store(false, .release);
    }

    fn waitEntered(self: *FakeProviders, service: Service) void {
        while (!self.entered.getPtr(service).load(.acquire)) std.atomic.spinLoopHint();
    }
};

const gateway_key: Credential = .{ .scope = .api_key, .bearer = "vck_key", .team = null, .subject = "vck_key", .label = "API key (stored)" };
const codex_plan: Credential = .{ .scope = .codex, .bearer = "codex-token", .team = null, .subject = "acct_codex", .account_id = "acct_codex", .label = "codex (ChatGPT)" };
const grok_plan: Credential = .{ .scope = .grok, .bearer = "grok-token", .team = null, .subject = "acct_grok", .account_id = "acct_grok", .label = "grok (xAI)" };
const other_grok_plan: Credential = .{ .scope = .grok, .bearer = "grok-token-2", .team = null, .subject = "acct_grok_2", .account_id = "acct_grok_2", .label = "grok (xAI)" };
const google_plan: Credential = .{ .scope = .google, .bearer = "ya29.token", .team = null, .subject = "google-sub-1", .account_id = "google-sub-1", .label = "Google AI Ultra plan" };

const never_stop: std.atomic.Value(bool) = .init(false);

fn allFour() Connections {
    var connections: Connections = .{};
    connections.built_in.set(.gateway, .{ .credential = gateway_key });
    connections.built_in.set(.codex, .{ .credential = codex_plan });
    connections.built_in.set(.grok, .{ .credential = grok_plan });
    connections.built_in.set(.google, .{ .credential = google_plan });
    return connections;
}

fn testHome(tmp: *std.testing.TmpDir) ![:0]u8 {
    try tmp.dir.createDir(testing.io, ".fx", .fromMode(0o700));
    return tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
}

fn waitFor(accounts: *Accounts, provider: Provider) void {
    accounts.dashboards.getPtr(provider).waitForFetchUnless(&never_stop);
}

fn rowOf(overview: *const Overview, provider: Provider) ?*const Row {
    for (overview.rows) |*row| switch (row.account) {
        .built_in => |p| if (p == provider) return row,
        .configured => {},
    };
    return null;
}

test "nothing is read or fetched before the first open, and the timer waits while closed" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var providers: FakeProviders = .{};
    var accounts = Accounts.init(testing.allocator, providers.host(home));
    defer accounts.deinit();

    accounts.tick();
    accounts.refresh();
    var empty = try accounts.snapshot(testing.allocator);
    defer empty.deinit();
    try testing.expectEqual(@as(usize, 0), empty.rows.len);
    for (std.enums.values(Service)) |service| try testing.expectEqual(@as(usize, 0), providers.count(service));

    var connections: Connections = .{};
    connections.built_in.set(.grok, .{ .credential = grok_plan });
    try accounts.open(connections);
    accounts.waitForFetchesUnless(&never_stop);
    const after_open = providers.count(.grok);
    try testing.expect(after_open > 0);
    accounts.close();
    providers.advance(usage.policy.timer_ms);
    accounts.tick();
    accounts.waitForFetchesUnless(&never_stop);
    try testing.expectEqual(after_open, providers.count(.grok));
}

test "each account's 15-minute timer fires on its own while open, and a stalled one holds only itself" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var providers: FakeProviders = .{};
    var accounts = Accounts.init(testing.allocator, providers.host(home));
    defer accounts.deinit();

    var connections: Connections = .{};
    connections.built_in.set(.grok, .{ .credential = grok_plan });
    connections.built_in.set(.google, .{ .credential = google_plan });
    try accounts.open(connections);
    accounts.waitForFetchesUnless(&never_stop);
    try testing.expectEqual(@as(usize, 1), providers.count(.google));

    providers.advance(usage.policy.timer_ms - 1);
    accounts.tick();
    accounts.waitForFetchesUnless(&never_stop);
    try testing.expectEqual(@as(usize, 1), providers.count(.google));

    providers.hold(.grok);
    providers.advance(1);
    accounts.tick();
    providers.waitEntered(.grok);
    waitFor(&accounts, .google);
    try testing.expectEqual(@as(usize, 2), providers.count(.google));
    try testing.expectEqual(@as(usize, 3), providers.count(.grok));

    // Grok's next timer waits for its stalled fetch; Google's does not.
    providers.advance(usage.policy.timer_ms);
    accounts.tick();
    waitFor(&accounts, .google);
    try testing.expectEqual(@as(usize, 3), providers.count(.google));
    try testing.expectEqual(@as(usize, 3), providers.count(.grok));
    providers.release(.grok);
    waitFor(&accounts, .grok);
}

test "one open reads Gateway, Codex, Grok and Google and lists 32 configured connections without a fetch" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var providers: FakeProviders = .{};
    var accounts = Accounts.init(testing.allocator, providers.host(home));
    defer accounts.deinit();

    var names: [32][]const u8 = undefined;
    var name_bufs: [32][16]u8 = undefined;
    for (&names, &name_bufs, 0..) |*name, *buf, i| name.* = try std.mem.print(buf, "local-{d}", .{i});
    var connections = allFour();
    connections.configured = &names;
    try accounts.open(connections);
    accounts.waitForFetchesUnless(&never_stop);

    var overview = try accounts.snapshot(testing.allocator);
    defer overview.deinit();
    try testing.expectEqual(@as(usize, 36), overview.rows.len);
    for (std.enums.values(Provider), overview.rows[0..4]) |provider, row| {
        try testing.expectEqual(Account{ .built_in = provider }, row.account);
        try testing.expect(row.status == .ready);
        try testing.expectEqual(@as(?i64, providers.nowMs()), row.fetched_at_ms);
    }
    try testing.expectApproxEqAbs(@as(f64, 2.5), overview.rows[0].report.?.of(.today).totals.total_cost, 1e-9);
    try testing.expect(overview.rows[1].report.?.codex_usage != null);
    try testing.expect(overview.rows[2].report.?.grok_usage != null);
    try testing.expect(overview.rows[3].report.?.google_usage != null);
    for (overview.rows[4..], names) |row, name| {
        try testing.expectEqualStrings(name, row.account.configured);
        try testing.expectEqual(configured_status, row.status);
        try testing.expect(row.report == null and row.fetched_at_ms == null);
    }
    // Each built-in account was read with its own sign-in, and nothing else.
    try testing.expect(providers.count(.gateway) > 0);
    try testing.expect(providers.count(.chatgpt) > 0);
    try testing.expectEqual(@as(usize, 2), providers.count(.grok));
    try testing.expectEqual(@as(usize, 1), providers.count(.google));
    try testing.expectEqual(@as(usize, 0), providers.count(.vercel_api));
}

test "a stalled Grok report leaves the other three usable, and Ctrl+R never overlaps it" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var providers: FakeProviders = .{};
    var accounts = Accounts.init(testing.allocator, providers.host(home));
    defer accounts.deinit();

    providers.hold(.grok);
    try accounts.open(allFour());
    providers.waitEntered(.grok);
    for ([_]Provider{ .gateway, .codex, .google }) |provider| waitFor(&accounts, provider);
    {
        var overview = try accounts.snapshot(testing.allocator);
        defer overview.deinit();
        try testing.expect(rowOf(&overview, .grok).?.status == .fetching);
        for ([_]Provider{ .gateway, .codex, .google }) |provider| {
            try testing.expect(rowOf(&overview, provider).?.status == .ready);
            try testing.expect(rowOf(&overview, provider).?.fetched_at_ms != null);
        }
    }
    const google_before = providers.count(.google);
    accounts.refresh();
    for ([_]Provider{ .gateway, .codex, .google }) |provider| waitFor(&accounts, provider);
    try testing.expectEqual(google_before + 1, providers.count(.google));
    try testing.expectEqual(@as(usize, 1), providers.count(.grok));

    // The stalled request ends with a report fx cannot read: only Grok fails.
    providers.setUnreadable(.grok, true);
    providers.release(.grok);
    waitFor(&accounts, .grok);
    {
        var overview = try accounts.snapshot(testing.allocator);
        defer overview.deinit();
        try testing.expectEqual(Status{ .failed = .bad_response }, rowOf(&overview, .grok).?.status);
        try testing.expectEqual(@as(?i64, null), rowOf(&overview, .grok).?.fetched_at_ms);
        try testing.expect(rowOf(&overview, .google).?.status == .ready);
    }

    // A later good report, then a failing one: the row keeps the good
    // report's age.
    providers.setUnreadable(.grok, false);
    const good_at = providers.nowMs();
    accounts.refresh();
    accounts.waitForFetchesUnless(&never_stop);
    providers.advance(10 * std.time.ms_per_min);
    providers.setUnreadable(.grok, true);
    accounts.refresh();
    accounts.waitForFetchesUnless(&never_stop);
    var overview = try accounts.snapshot(testing.allocator);
    defer overview.deinit();
    try testing.expectEqual(Status{ .failed = .bad_response }, rowOf(&overview, .grok).?.status);
    try testing.expectEqual(@as(?i64, good_at), rowOf(&overview, .grok).?.fetched_at_ms);
}

test "a switched sign-in shows only its own reports, and the old one's late reply is cached for it alone" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var providers: FakeProviders = .{};
    var accounts = Accounts.init(testing.allocator, providers.host(home));
    defer accounts.deinit();

    var first: Connections = .{};
    first.built_in.set(.grok, .{ .credential = grok_plan });
    var second: Connections = .{};
    second.built_in.set(.grok, .{ .credential = other_grok_plan });

    providers.hold(.grok);
    try accounts.open(first);
    providers.waitEntered(.grok);
    const first_at = providers.nowMs();
    providers.advance(5 * std.time.ms_per_min);
    try accounts.open(second);
    providers.release(.grok);
    waitFor(&accounts, .grok);
    {
        var overview = try accounts.snapshot(testing.allocator);
        defer overview.deinit();
        try testing.expectEqual(@as(?i64, null), rowOf(&overview, .grok).?.fetched_at_ms);
        try testing.expectEqualStrings("grok (xAI)", rowOf(&overview, .grok).?.report.?.label);
    }
    // The new sign-in's first fetch was owed while the old one ran.
    accounts.tick();
    waitFor(&accounts, .grok);
    const second_at = providers.nowMs();
    {
        var overview = try accounts.snapshot(testing.allocator);
        defer overview.deinit();
        try testing.expectEqual(@as(?i64, second_at), rowOf(&overview, .grok).?.fetched_at_ms);
    }
    // Back to the first sign-in: its own report, with its own age.
    providers.hold(.grok);
    try accounts.open(first);
    var overview = try accounts.snapshot(testing.allocator);
    defer overview.deinit();
    try testing.expectEqual(@as(?i64, first_at), rowOf(&overview, .grok).?.fetched_at_ms);
    providers.release(.grok);
}

test "a dropped sign-in cancels its fetch, stores nothing, and loses its row" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var providers: FakeProviders = .{};
    var accounts = Accounts.init(testing.allocator, providers.host(home));
    defer accounts.deinit();

    var connected: Connections = .{};
    connected.built_in.set(.grok, .{ .credential = grok_plan });
    connected.built_in.set(.google, .{ .credential = google_plan });
    providers.hold(.grok);
    try accounts.open(connected);
    providers.waitEntered(.grok);
    var signed_out = connected;
    signed_out.built_in.set(.grok, .not_connected);
    try accounts.open(signed_out);
    waitFor(&accounts, .grok);
    waitFor(&accounts, .google);
    {
        var overview = try accounts.snapshot(testing.allocator);
        defer overview.deinit();
        try testing.expectEqual(@as(usize, 1), overview.rows.len);
        try testing.expect(rowOf(&overview, .grok) == null);
    }
    // Signed in again: nothing was cached, and its first fetch starts at once.
    try accounts.open(connected);
    providers.waitEntered(.grok);
    var overview = try accounts.snapshot(testing.allocator);
    defer overview.deinit();
    try testing.expectEqual(@as(?i64, null), rowOf(&overview, .grok).?.fetched_at_ms);
    providers.release(.grok);
    waitFor(&accounts, .grok);
    try testing.expectEqual(@as(usize, 3), providers.count(.grok));
}

test "two processes share each sign-in's cache and never another's" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var first_providers: FakeProviders = .{};
    var first = Accounts.init(testing.allocator, first_providers.host(home));
    defer first.deinit();
    var second_providers: FakeProviders = .{ .now_ms = .init(first_providers.nowMs() + std.time.ms_per_min) };
    var second = Accounts.init(testing.allocator, second_providers.host(home));
    defer second.deinit();

    var grok_one: Connections = .{};
    grok_one.built_in.set(.grok, .{ .credential = grok_plan });
    var grok_two: Connections = .{};
    grok_two.built_in.set(.grok, .{ .credential = other_grok_plan });
    try first.open(grok_one);
    first.waitForFetchesUnless(&never_stop);

    second_providers.hold(.grok);
    try second.open(grok_two);
    {
        var overview = try second.snapshot(testing.allocator);
        defer overview.deinit();
        try testing.expectEqual(@as(?i64, null), rowOf(&overview, .grok).?.fetched_at_ms);
    }
    second_providers.release(.grok);
    second.waitForFetchesUnless(&never_stop);
    second_providers.hold(.grok);
    second_providers.advance(5 * std.time.ms_per_min);
    try second.open(grok_one);
    var overview = try second.snapshot(testing.allocator);
    defer overview.deinit();
    try testing.expectEqual(@as(?i64, first_providers.nowMs()), rowOf(&overview, .grok).?.fetched_at_ms);
    second_providers.release(.grok);
}

test "an unusable sign-in shows why and fetches nothing" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var providers: FakeProviders = .{};
    var accounts = Accounts.init(testing.allocator, providers.host(home));
    defer accounts.deinit();

    var connections: Connections = .{};
    connections.built_in.set(.google, .{ .unavailable = .google_api_key });
    try accounts.open(connections);
    accounts.refresh();
    accounts.waitForFetchesUnless(&never_stop);
    var overview = try accounts.snapshot(testing.allocator);
    defer overview.deinit();
    try testing.expectEqual(Status{ .unavailable = .google_api_key }, rowOf(&overview, .google).?.status);
    try testing.expectEqual(@as(usize, 0), providers.count(.google));
}

test "a sign-in dropped before its queued fetch ran frees the fetch" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var providers: FakeProviders = .{};
    var accounts = Accounts.init(testing.allocator, providers.host(home));
    defer accounts.deinit();
    accounts.dashboards.getPtr(.grok).inline_fetches = true;

    var connections: Connections = .{};
    connections.built_in.set(.grok, .{ .credential = grok_plan });
    try accounts.open(connections);
    try accounts.open(.{});
    accounts.tick();
    try testing.expectEqual(@as(usize, 0), providers.count(.grok));
}

fn openHeldGrokAndGoogle(accounts: *Accounts, providers: *FakeProviders) !void {
    var connections: Connections = .{};
    connections.built_in.set(.grok, .{ .credential = grok_plan });
    connections.built_in.set(.google, .{ .credential = google_plan });
    providers.hold(.grok);
    providers.hold(.google);
    try accounts.open(connections);
    providers.waitEntered(.grok);
    providers.waitEntered(.google);
}

test "a stop cancels every account's fetch before it waits for any" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var providers: FakeProviders = .{};
    var accounts = Accounts.init(testing.allocator, providers.host(home));
    defer accounts.deinit();

    try openHeldGrokAndGoogle(&accounts, &providers);
    const stop: std.atomic.Value(bool) = .init(true);
    accounts.waitForFetchesUnless(&stop);
    try testing.expect(!providers.cancelled_alone.load(.acquire));
    var overview = try accounts.snapshot(testing.allocator);
    defer overview.deinit();
    try testing.expect(rowOf(&overview, .grok).?.status != .fetching);
    try testing.expect(rowOf(&overview, .google).?.status != .fetching);
}

test "deinit cancels every account's fetch before it waits for any" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var providers: FakeProviders = .{};
    var accounts = Accounts.init(testing.allocator, providers.host(home));

    try openHeldGrokAndGoogle(&accounts, &providers);
    accounts.deinit();
    try testing.expect(!providers.cancelled_alone.load(.acquire));
}

test "a sign-in that turns unusable before its queued fetch ran never sends it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var providers: FakeProviders = .{ .stale_bearer = grok_plan.bearer };
    var accounts = Accounts.init(testing.allocator, providers.host(home));
    defer accounts.deinit();
    accounts.dashboards.getPtr(.grok).inline_fetches = true;

    var usable: Connections = .{};
    usable.built_in.set(.grok, .{ .credential = grok_plan });
    var expired: Connections = .{};
    expired.built_in.set(.grok, .{ .unavailable = .refresh_needed });
    try accounts.open(usable);
    try accounts.open(expired);
    accounts.tick();
    try testing.expectEqual(@as(usize, 0), providers.count(.grok));
    {
        var overview = try accounts.snapshot(testing.allocator);
        defer overview.deinit();
        try testing.expectEqual(Status{ .unavailable = .refresh_needed }, rowOf(&overview, .grok).?.status);
    }

    // The next sign-in fetches with its own token at once.
    var other: Connections = .{};
    other.built_in.set(.grok, .{ .credential = other_grok_plan });
    try accounts.open(other);
    accounts.tick();
    try testing.expect(providers.count(.grok) > 0);
    try testing.expectEqual(@as(usize, 0), providers.stale_requests);
    var overview = try accounts.snapshot(testing.allocator);
    defer overview.deinit();
    try testing.expect(rowOf(&overview, .grok).?.status == .ready);
}

test "distinct fx login accounts on the same team do not collide and retain account_id" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var providers: FakeProviders = .{};
    var accounts = Accounts.init(testing.allocator, providers.host(home));
    defer accounts.deinit();
    accounts.dashboards.getPtr(.gateway).inline_fetches = true;

    const first_member: Credential = .{
        .scope = .member,
        .bearer = "vca_tok_1",
        .team = "team_1",
        .subject = "team_1",
        .account_id = "acct_test_1",
        .label = "team-one (fx login)",
    };
    const second_member: Credential = .{
        .scope = .member,
        .bearer = "vca_tok_2",
        .team = "team_1",
        .subject = "team_1",
        .account_id = "acct_test_2",
        .label = "team-one (fx login)",
    };

    var first: Connections = .{};
    first.built_in.set(.gateway, .{ .credential = first_member });
    try accounts.open(first);
    accounts.tick();
    const first_at = providers.nowMs();
    const after_first = providers.count(.gateway);
    try testing.expect(after_first > 0);
    {
        var overview = try accounts.snapshot(testing.allocator);
        defer overview.deinit();
        const row = rowOf(&overview, .gateway).?;
        try testing.expectEqual(@as(?i64, first_at), row.fetched_at_ms);
        try testing.expectEqualStrings("acct_test_1", row.account_id.?);
    }

    providers.advance(5 * std.time.ms_per_s);
    var second: Connections = .{};
    second.built_in.set(.gateway, .{ .credential = second_member });
    try accounts.open(second);
    {
        var overview = try accounts.snapshot(testing.allocator);
        defer overview.deinit();
        const row = rowOf(&overview, .gateway).?;
        try testing.expectEqual(@as(?i64, null), row.fetched_at_ms);
        try testing.expectEqualStrings("acct_test_2", row.account_id.?);
    }
    accounts.tick();
    const second_at = providers.nowMs();
    try testing.expect(providers.count(.gateway) > after_first);
    {
        var overview = try accounts.snapshot(testing.allocator);
        defer overview.deinit();
        const row = rowOf(&overview, .gateway).?;
        try testing.expectEqual(@as(?i64, second_at), row.fetched_at_ms);
        try testing.expectEqualStrings("acct_test_2", row.account_id.?);
    }

    try accounts.open(first);
    var overview = try accounts.snapshot(testing.allocator);
    defer overview.deinit();
    const row = rowOf(&overview, .gateway).?;
    try testing.expectEqual(@as(?i64, first_at), row.fetched_at_ms);
    try testing.expectEqualStrings("acct_test_1", row.account_id.?);
}
