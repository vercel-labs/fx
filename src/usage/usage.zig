//! `/usage`: the module's front door. fx hands in a `Host` (HTTP, clock,
//! home directory) and a `Credential` for the provider in use; the TUI and
//! CLI call the `Dashboard` and render its `Snapshot`. AI Gateway sign-ins
//! read usage reports and the team's Token Pass; a ChatGPT plan through Codex
//! reads its limits, and a Grok plan its allowance and credits. All usage
//! logic lives here.
//!
//! `Accounts` reads every connected account at once, without switching
//! providers: one `Dashboard` for each built-in provider fx is signed in to,
//! and a row for each configured connection, which is never fetched.
//!
//! Each account's report has one of four states (`Status`):
//!   ready        the last fetch stored its report, or none has run yet
//!   fetching     a fetch for the account is in flight
//!   failed       the last fetch failed; the last report stays, with its age
//!   unavailable  nothing to fetch with: no usable sign-in, or a provider
//!                whose usage fx cannot read, such as a configured connection
//! A report carries the time its fetch started (`fetchedAtMs`), and an
//! account shows only reports of the sign-in it holds now.
//!
//! Refresh rules, for each account on its own (`policy.zig`): at most one
//! fetch in flight; opening and the timer wait for the 60-second floor after
//! a fetch starts or fails; the 15-minute timer runs only while open; Ctrl+R
//! (`refresh`) skips the floor but never starts a second fetch. Nothing
//! fetches before the first open. A switched sign-in starts over with its own
//! floor, and a dropped one cancels its fetch. A reply that arrives after a
//! switch, a sign-out, or a close is cached for its own sign-in and never
//! shown for another. `tests/tla/usage/ConnectedAccounts.tla` models these
//! rules, and `tests/tla/usage/LeanUsage.tla` the floor, timer and days.
//!
//! An AI Gateway fetch first asks for the team's Token Pass
//! (`/coding-agent/v1/credits`), so a refused report, as a Hobby team gets,
//! cannot stop it, and its failure keeps the rest of the fetch. The answer
//! stays in memory only, for the sign-in that asked, until a newer one
//! replaces it (`tests/tla/usage/TokenPassUsage.tla`).

const std = @import("std");
const builtin = @import("builtin");
pub const report = @import("report.zig");
pub const policy = @import("policy.zig");
pub const cache = @import("cache.zig");
pub const view = @import("view.zig");
pub const codex = @import("codex.zig");
pub const grok = @import("grok.zig");
pub const google = @import("google.zig");
pub const token_pass = @import("token_pass.zig");
const accounts = @import("accounts.zig");
const secret = @import("../core/auth/secret.zig");
const testing_allocator = @import("../core/shared/testing_allocator.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Period = view.Period;
pub const View = view.View;
pub const Scope = report.Scope;
pub const Accounts = accounts.Accounts;
pub const Connections = accounts.Connections;
pub const SignIn = accounts.SignIn;
pub const Provider = accounts.Provider;
pub const Account = accounts.Account;
pub const Row = accounts.Row;
pub const Overview = accounts.Overview;

/// Which service a request goes to; fx resolves the origin.
pub const Service = enum {
    /// `ai-gateway.vercel.sh` (`/v1/report`).
    gateway,
    /// `api.vercel.com` (`/ai-gateway/usage-report`).
    vercel_api,
    /// `chatgpt.com` (`/backend-api/wham/usage`).
    chatgpt,
    /// The Grok CLI proxy, `cli-chat-proxy.grok.com/v1` (`/billing`).
    grok,
    /// Google Gemini API, `generativelanguage.googleapis.com`
    /// (`/v1alpha:getUsagePerUserQuota`).
    google,
};

pub const Request = struct {
    service: Service,
    path: []const u8,
    bearer: []const u8,
    /// Sent as `x-vercel-ai-gateway-team` when set.
    team: ?[]const u8,
    /// The provider account: `chatgpt-account-id` for ChatGPT, `x-userid`
    /// for Grok.
    account_id: ?[]const u8 = null,
};

pub const Response = struct {
    status: u16,
    body: []u8,
};

/// `Unavailable` means no usable answer arrived. `BadResponse` means an answer
/// arrived but cannot be used.
pub const FetchError = error{ Cancelled, Unavailable, BadResponse, OutOfMemory };

pub const Host = struct {
    ctx: ?*anyopaque = null,
    /// Performs one GET. The body is allocated with `alloc`; caller frees it.
    fetch_fn: *const fn (ctx: ?*anyopaque, alloc: Allocator, request: Request, cancel: *std.atomic.Value(bool)) FetchError!Response,
    /// Milliseconds since the Unix epoch.
    now_fn: *const fn (ctx: ?*anyopaque) i64,
    /// The I/O implementation for files, locks and the worker.
    io_fn: *const fn (ctx: ?*anyopaque) Io,
    /// The folder that holds fx's folder: the user's home directory, or the
    /// parent of `$FX_HOME`. The cache lives in `<home>/<fx_dir_name>`.
    home: []const u8,
    /// The name of fx's folder inside `home`.
    fx_dir_name: []const u8 = ".fx",
    /// After the provider refuses a sign-in, a newer token for the same
    /// sign-in that another fx process saved since, or null. Allocated with
    /// `alloc`. Runs where the fetch runs, never under the dashboard's lock.
    /// Null when the host cannot renew sign-ins.
    renew_fn: ?*const fn (ctx: ?*anyopaque, alloc: Allocator, renewal: Renewal) ?[]u8 = null,
};

/// The sign-in a refused fetch sent, for `Host.renew_fn`. Borrowed.
pub const Renewal = struct {
    scope: Scope,
    rejected: []const u8,
    team: ?[]const u8,
    account_id: ?[]const u8,
};

/// The sign-in `/usage` reads with. The bearer is borrowed only for the call
/// that receives it; the dashboard keeps its own copy.
pub const Credential = struct {
    scope: Scope,
    bearer: []const u8,
    /// Required for `.member`.
    team: ?[]const u8,
    /// Stable per person: the fx login account, the ChatGPT account, or the
    /// API key itself.
    subject: []const u8,
    /// For `.codex` and `.grok`: the provider account the plan belongs to.
    account_id: ?[]const u8 = null,
    /// Who the numbers belong to, shown in the heading, e.g.
    /// `acme-design-tools-platform (fx login)`. Never a secret.
    label: []const u8 = "",
};

/// Why usage cannot be shown at all.
pub const Unavailable = enum {
    /// Not signed in to AI Gateway (a subscription provider, or no sign-in).
    no_gateway_sign_in,
    /// fx login without a team.
    no_team,
    /// Signed in to a provider whose usage `/usage` cannot show yet.
    unsupported_provider,
    /// The provider's sign-in has expired; it renews on the next message.
    refresh_needed,
    /// A Google Gemini API key: key mode has no Google AI Ultra plan allowance.
    google_api_key,
    /// The Google AI Ultra sign-in has expired; it renews on the next message.
    google_refresh_needed,
};

/// Why the last refresh failed. Cached numbers stay on screen.
pub const Failure = enum {
    network,
    /// 401, or a plan provider's 403: the provider refused this sign-in.
    refused,
    /// 402/404, or AI Gateway's 403: the team or plan cannot use usage
    /// reports.
    not_available,
    rate_limited,
    server,
    bad_response,
    cache,
};

pub const Status = union(enum) {
    ready,
    fetching,
    failed: Failure,
    unavailable: Unavailable,
};

/// Everything `/usage` shows at one moment: a view per period, the status,
/// and who the numbers belong to. Caller owns it.
pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    /// Indexed by `@intFromEnum(Period)`.
    views: [Period.all.len]View,
    status: Status,
    label: []const u8,
    /// When the snapshot was taken, for "updated Nm ago".
    now_ms: i64,
    /// Whose usage this is; null when there is no usable sign-in.
    scope: ?Scope = null,
    /// For `.codex`: the ChatGPT plan's limits, when fetched.
    codex_usage: ?codex.Usage = null,
    codex_at_ms: ?i64 = null,
    /// For `.grok`: the Grok plan's allowance and credits, when fetched.
    grok_usage: ?grok.Usage = null,
    grok_at_ms: ?i64 = null,
    /// For `.google`: the Google AI Ultra plan's monthly allowance, when fetched.
    google_usage: ?google.Usage = null,
    google_at_ms: ?i64 = null,
    /// For an AI Gateway sign-in: the last Token Pass answer, once AI Gateway
    /// answered for this sign-in in this process.
    token_pass: ?TokenPassShown = null,

    pub fn of(self: *const Snapshot, period: Period) *const View {
        return &self.views[@backingInt(period)];
    }

    /// The member's budget, when AI Gateway reported one.
    pub fn budget(self: *const Snapshot) ?report.Budget {
        return self.views[0].budget;
    }

    /// The UTC day the budget next resets, when known.
    pub fn budgetResetDay(self: *const Snapshot) ?i64 {
        const b = self.budget() orelse return null;
        return report.budgetResetDay(b.period, report.utcDay(self.now_ms));
    }

    /// Codex tokens for `period` from ChatGPT's daily activity, when known.
    pub fn codexTokens(self: *const Snapshot, period: Period) ?u64 {
        const u = self.codex_usage orelse return null;
        const profile = u.profile orelse return null;
        const range = self.days(period);
        return profile.tokensBetween(range[0], range[1]);
    }

    /// Each Codex model and speed's share of `period`, largest first.
    pub fn codexModelShares(self: *const Snapshot, period: Period, out: *[codex.max_shares]codex.Share) []codex.Share {
        const b = self.codexBreakdown() orelse return out[0..0];
        const range = self.days(period);
        return b.modelShares(range[0], range[1], out);
    }

    /// Each surface's share of `period` (cli, desktop app, ...), largest first.
    pub fn codexSurfaceShares(self: *const Snapshot, period: Period, out: *[codex.max_shares]codex.Share) []codex.Share {
        const b = self.codexBreakdown() orelse return out[0..0];
        const range = self.days(period);
        return b.surfaceShares(range[0], range[1], out);
    }

    /// Every Codex model and speed over all the breakdown's days: the names
    /// the model table makes room for in every period.
    pub fn codexModelsAll(self: *const Snapshot, out: *[codex.max_shares]codex.Share) []codex.Share {
        const b = self.codexBreakdown() orelse return out[0..0];
        return b.modelShares(std.math.minInt(i64), std.math.maxInt(i64), out);
    }

    /// Every surface over all the breakdown's days, largest first: the
    /// surface table's columns in every period.
    pub fn codexSurfacesAll(self: *const Snapshot, out: *[codex.max_shares]codex.Share) []codex.Share {
        const b = self.codexBreakdown() orelse return out[0..0];
        return b.surfaceShares(std.math.minInt(i64), std.math.maxInt(i64), out);
    }

    pub fn codexBreakdown(self: *const Snapshot) ?codex.Breakdown {
        const u = self.codex_usage orelse return null;
        return u.breakdown;
    }

    /// The first and last UTC day of `period`, ending today.
    fn days(self: *const Snapshot, period: Period) [2]i64 {
        const today = report.utcDay(self.now_ms);
        return .{ switch (period) {
            .today => today,
            .days_7 => today - 6,
            .month => report.monthStart(today),
        }, today };
    }

    /// When the numbers on screen were fetched, if any are shown.
    pub fn fetchedAtMs(self: *const Snapshot) ?i64 {
        return self.fetchedAtMsFor(.today);
    }

    /// When the numbers shown for `period` were fetched, if today's numbers are included.
    pub fn fetchedAtMsFor(self: *const Snapshot, period: Period) ?i64 {
        if (self.scope == .codex) return self.codex_at_ms;
        if (self.scope == .grok) return self.grok_at_ms;
        if (self.scope == .google) return self.google_at_ms;
        return self.of(period).fetched_at_ms;
    }

    pub fn deinit(self: *Snapshot) void {
        for (&self.views) |*v| v.deinit();
        self.arena.deinit();
    }
};

/// What AI Gateway last said about the team's Token Pass.
const TokenPassShown = struct {
    /// When the fetch that asked started.
    at_ms: i64,
    /// Null when the team has no Token Pass.
    usage: ?token_pass.Usage,
};

const Session = struct {
    identity: cache.Identity,
    scope: Scope,
    bearer: []u8,
    team: ?[]u8,
    label: []u8,
    account_id: ?[]u8 = null,

    fn deinit(self: *Session, gpa: Allocator) void {
        secret.zeroAndFree(gpa, self.bearer);
        if (self.team) |t| gpa.free(t);
        gpa.free(self.label);
        if (self.account_id) |a| gpa.free(a);
    }
};

pub const Dashboard = struct {
    gpa: Allocator,
    host: Host,

    mutex: Io.Mutex = .init,
    is_open: bool = false,
    fetch_state: policy.State = .{},
    /// A new sign-in that has not had a fetch of its own finish or start yet,
    /// because the previous sign-in's fetch was still running when it arrived.
    fetch_owed: bool = false,
    session: ?Session = null,
    unavailable: ?Unavailable = null,
    entry: ?cache.Owned = null,
    /// In-memory partial result for the fetch in flight (or retained after a
    /// later request fails); never written to the shared cache file.
    partial: ?Partial = null,
    /// The last Token Pass answer for this sign-in, in memory only.
    token_pass: ?HeldTokenPass = null,
    failure: ?Failure = null,
    /// Bumps on every change the UI should redraw for. `usize` keeps it
    /// atomic on wasm32; readers only compare it, so wrapping is harmless.
    generation: std.atomic.Value(usize) = .init(0),
    worker: ?std.Thread = null,
    fetch_done: Io.Event = .unset,
    /// Runs each fetch inside `tick` and `waitForFetch` instead of on a worker
    /// thread: always in single-threaded builds (wasm), and in tests of that
    /// path.
    inline_fetches: bool = builtin.single_threaded,
    /// A fetch `inline_fetches` started, waiting for `tick` or `waitForFetch`
    /// to run it outside the lock.
    queued_job: ?Job = null,
    cancel: std.atomic.Value(bool) = .init(false),

    /// Comptime-callable, so an owner can hold a default dashboard.
    pub fn init(gpa: Allocator, host: Host) Dashboard {
        return .{ .gpa = gpa, .host = host };
    }

    fn io(self: *const Dashboard) Io {
        return self.host.io_fn(self.host.ctx);
    }

    /// Cancels the fetch in flight and frees everything. Safe to call twice.
    pub fn deinit(self: *Dashboard) void {
        self.cancelFetch();
        self.joinWorker();
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        if (self.queued_job) |*job| job.deinit(self.gpa);
        self.queued_job = null;
        if (self.session) |*s| s.deinit(self.gpa);
        self.session = null;
        if (self.partial) |*p| p.owned.deinit();
        self.partial = null;
        self.dropTokenPassLocked();
        if (self.entry) |*e| e.deinit();
        self.entry = null;
        self.is_open = false;
    }

    /// Enter on `/usage`: show what is cached for this sign-in at once, and
    /// fetch when the floor allows. Never waits on the network.
    pub fn open(self: *Dashboard, credential: ?Credential) void {
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        self.is_open = true;
        self.installCredentialLocked(credential);
        _ = self.maybeStartLocked(.open);
        self.bump();
    }

    /// Enter on `/usage` when there is nothing to fetch with: shows why.
    pub fn openUnavailable(self: *Dashboard, reason: Unavailable) void {
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        self.is_open = true;
        self.dropSessionLocked(reason);
        self.bump();
    }

    pub fn close(self: *Dashboard) void {
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        self.is_open = false;
    }

    /// The sign-in is gone: drops it and its numbers, and cancels its fetch,
    /// whose answer then stores nothing. Never waits on the fetch. A later
    /// `open` starts over, with a floor of its own.
    pub fn forget(self: *Dashboard) void {
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        self.is_open = false;
        self.dropSessionLocked(.no_gateway_sign_in);
        if (self.fetch_state.in_flight) self.cancel.store(true, .release);
        self.failure = null;
        self.fetch_owed = false;
        self.bump();
    }

    /// `Ctrl+R`. Returns whether a fetch started.
    pub fn refresh(self: *Dashboard) bool {
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        const started = self.maybeStartLocked(.manual);
        if (started) self.bump();
        return started;
    }

    /// Call from the event loop; starts the 15-minute refresh when due, and a
    /// new sign-in's first fetch once the previous sign-in's has finished.
    /// With `inline_fetches`, it also runs the fetch `open`, `refresh` or this
    /// call started, so call it only where the host's fetch may pulse the
    /// event loop.
    pub fn tick(self: *Dashboard) void {
        {
            self.mutex.lockUncancelable(self.io());
            defer self.mutex.unlock(self.io());
            if (self.maybeStartLocked(if (self.fetch_owed) .open else .timer)) self.bump();
        }
        self.runQueuedFetch();
    }

    /// The host's clock, which snapshots are taken by.
    pub fn nowMs(self: *const Dashboard) i64 {
        return self.host.now_fn(self.host.ctx);
    }

    /// Changes whenever the snapshot may differ; redraw when it moves.
    pub fn generationCount(self: *const Dashboard) u64 {
        return self.generation.load(.acquire);
    }

    const PartialState = struct {
        entry: ?cache.Entry,
        days_7_entry: ?cache.Entry,
        month_entry: ?cache.Entry,
        available: view.Availability,
    };

    fn resolveSnapshotPartialLocked(
        self: *const Dashboard,
        gpa: Allocator,
        now: i64,
        merged_partial: *?cache.Owned,
    ) PartialState {
        const base: ?cache.Entry = if (self.entry) |e| e.entry else null;
        const fallback: PartialState = .{
            .entry = base,
            .days_7_entry = base,
            .month_entry = base,
            .available = .{},
        };
        const s = self.session orelse return fallback;
        const p = self.partial orelse return fallback;
        if (!std.mem.eql(u8, &s.identity, &p.identity)) return fallback;
        const today = report.utcDay(now);
        const base_fin = if (base) |b| cache.finishedBy(b.finished, now) else null;
        const base_finished_today = if (base_fin) |f| f.day == today else false;
        const base_has_finished = base_fin != null;
        var incoming = p.owned.entry;
        if (base_finished_today and !p.available.month) incoming.finished = null;
        const combined = cache.merge(base orelse .{}, incoming, now);
        merged_partial.* = cache.own(gpa, p.identity, combined) catch return fallback;
        const merged = merged_partial.*.?.entry;
        return .{
            .entry = merged,
            .days_7_entry = if (p.available.days_7 or base_finished_today or !base_has_finished) merged else base,
            .month_entry = if (p.available.month or base_finished_today or !base_has_finished) merged else base,
            .available = .{
                .days_7 = base_has_finished or p.available.days_7,
                .month = base_has_finished or p.available.month,
            },
        };
    }

    pub fn snapshot(self: *Dashboard, gpa: Allocator) Allocator.Error!Snapshot {
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        self.reloadEntryLocked();
        const now = self.host.now_fn(self.host.ctx);
        var merged_partial: ?cache.Owned = null;
        defer if (merged_partial) |*m| m.deinit();
        const state = self.resolveSnapshotPartialLocked(gpa, now, &merged_partial);
        const entry = state.entry;
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const label = try arena.allocator().dupe(u8, if (self.session) |s| s.label else "");
        var views: [Period.all.len]View = undefined;
        var built: usize = 0;
        errdefer for (views[0..built]) |*v| v.deinit();
        for (Period.all, 0..) |period, i| {
            const period_entry = switch (period) {
                .today => state.entry,
                .days_7 => state.days_7_entry,
                .month => state.month_entry,
            };
            views[i] = try view.buildParts(gpa, period_entry, period, now, state.available);
            built += 1;
        }
        const status: Status = if (self.unavailable) |u|
            .{ .unavailable = u }
        else if (self.fetch_state.in_flight)
            .fetching
        else if (self.failure) |f|
            .{ .failed = f }
        else
            .ready;
        const codex_entry: ?cache.Codex = if (entry) |e| e.codex else null;
        // Allocate before the arena is copied into the result.
        const codex_usage: ?codex.Usage = if (codex_entry) |c| try c.value.clone(arena.allocator()) else null;
        const grok_entry: ?cache.Grok = if (entry) |e| e.grok else null;
        const grok_usage: ?grok.Usage = if (grok_entry) |g| try g.value.clone(arena.allocator()) else null;
        const google_entry: ?cache.Google = if (entry) |e| e.google else null;
        const google_usage: ?google.Usage = if (google_entry) |g| try g.value.clone(arena.allocator()) else null;
        const token_pass_shown: ?TokenPassShown = if (self.token_pass) |held| .{
            .at_ms = held.at_ms,
            .usage = if (held.owned.usage) |u| try u.clone(arena.allocator()) else null,
        } else null;
        const scope: ?Scope = if (self.session) |s|
            s.scope
        else if (self.unavailable) |u| switch (u) {
            .google_api_key, .google_refresh_needed => .google,
            else => null,
        } else null;
        return .{
            .arena = arena,
            .views = views,
            .status = status,
            .label = label,
            .now_ms = now,
            .scope = scope,
            .codex_usage = codex_usage,
            .codex_at_ms = if (codex_entry) |c| c.at_ms else null,
            .grok_usage = grok_usage,
            .grok_at_ms = if (grok_entry) |g| g.at_ms else null,
            .google_usage = google_usage,
            .google_at_ms = if (google_entry) |g| g.at_ms else null,
            .token_pass = token_pass_shown,
        };
    }

    /// Waits for the fetch in flight, if any. Only this file's tests call it:
    /// `fx usage` waits with `waitForFetchUnless`, which stops at a hang-up.
    fn waitForFetch(self: *Dashboard) void {
        self.runQueuedFetch();
        self.joinWorker();
    }

    /// `waitForFetch` that stops waiting once `stop` is set: it then cancels
    /// the fetch in flight, which ends at its next look at the cancel, and
    /// joins it. For `fx usage`, which stops when its terminal hangs up. A
    /// fetch that runs inline, with no worker, runs to its end.
    pub fn waitForFetchUnless(self: *Dashboard, stop: *const std.atomic.Value(bool)) void {
        if (!self.awaitFetchUnless(stop)) self.cancelFetch();
        self.joinWorker();
    }

    /// Waits for the fetch in flight, if any, until `stop` is set or the
    /// wait is cancelled. Returns whether the fetch ended. Neither cancels
    /// the fetch nor joins its worker, so an owner of several dashboards can
    /// cancel every fetch before it joins any (RULES.md R2.4).
    pub fn awaitFetchUnless(self: *Dashboard, stop: *const std.atomic.Value(bool)) bool {
        self.runQueuedFetch();
        while (self.fetchInFlight()) {
            if (stop.load(.seq_cst)) return false;
            // Completion wakes the caller. Only the external stop flag needs polling.
            self.fetch_done.waitTimeout(self.io(), .{ .duration = .{
                .raw = .fromMilliseconds(stop_poll_ms),
                .clock = .awake,
            } }) catch |err| switch (err) {
                error.Timeout => continue,
                error.Canceled => return false,
            };
        }
        return true;
    }

    /// Asks the fetch in flight to end at its next look at the cancel.
    /// Never waits.
    pub fn cancelFetch(self: *Dashboard) void {
        self.cancel.store(true, .release);
    }

    /// How often `waitForFetchUnless` looks at its stop flag.
    const stop_poll_ms = 10;

    fn fetchInFlight(self: *Dashboard) bool {
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        return self.fetch_state.in_flight;
    }

    /// Runs a fetch `inline_fetches` queued, without the lock: while a request
    /// waits, the host's fetch may pulse the event loop, which calls back into
    /// the dashboard to redraw.
    fn runQueuedFetch(self: *Dashboard) void {
        const job = blk: {
            self.mutex.lockUncancelable(self.io());
            defer self.mutex.unlock(self.io());
            const queued = self.queued_job orelse return;
            self.queued_job = null;
            break :blk queued;
        };
        runJob(self, job);
    }

    fn bump(self: *Dashboard) void {
        _ = self.generation.fetchAdd(1, .acq_rel);
    }

    fn joinWorker(self: *Dashboard) void {
        const thread = blk: {
            self.mutex.lockUncancelable(self.io());
            defer self.mutex.unlock(self.io());
            const t = self.worker orelse return;
            self.worker = null;
            break :blk t;
        };
        thread.join();
    }

    fn installCredentialLocked(self: *Dashboard, credential: ?Credential) void {
        const c = credential orelse {
            self.dropSessionLocked(.no_gateway_sign_in);
            return;
        };
        const team = c.team orelse "";
        if (c.scope == .member and team.len == 0) {
            self.dropSessionLocked(.no_team);
            return;
        }
        const identity = cache.identityOf(c.scope, c.subject, team);
        if (self.session) |*s| {
            if (std.mem.eql(u8, &s.identity, &identity)) {
                // Same person; take the fresher token.
                const bearer = self.gpa.dupe(u8, c.bearer) catch return;
                secret.zeroAndFree(self.gpa, s.bearer);
                s.bearer = bearer;
                return;
            }
        }
        const bearer = self.gpa.dupe(u8, c.bearer) catch return self.dropSessionLocked(.no_gateway_sign_in);
        const team_copy: ?[]u8 = if (c.team) |t| (self.gpa.dupe(u8, t) catch {
            secret.zeroAndFree(self.gpa, bearer);
            return self.dropSessionLocked(.no_gateway_sign_in);
        }) else null;
        const label = self.gpa.dupe(u8, c.label) catch {
            secret.zeroAndFree(self.gpa, bearer);
            if (team_copy) |t| self.gpa.free(t);
            return self.dropSessionLocked(.no_gateway_sign_in);
        };
        const account_copy: ?[]u8 = if (c.account_id) |a| (self.gpa.dupe(u8, a) catch {
            secret.zeroAndFree(self.gpa, bearer);
            if (team_copy) |t| self.gpa.free(t);
            self.gpa.free(label);
            return self.dropSessionLocked(.no_gateway_sign_in);
        }) else null;
        if (self.session) |*s| s.deinit(self.gpa);
        self.session = .{
            .identity = identity,
            .scope = c.scope,
            .bearer = bearer,
            .team = team_copy,
            .label = label,
            .account_id = account_copy,
        };
        self.unavailable = null;
        self.failure = null;
        // The floor is per sign-in: another sign-in's fetch says nothing about
        // how fresh these numbers are. A fetch still running for it finishes
        // first, so the first fetch for this one may be owed to `tick`.
        self.fetch_state.last_start_ms = null;
        self.fetch_state.failed_at_ms = null;
        self.fetch_owed = true;
        // Another identity's numbers never stay on screen (ShowsOwnIdentity).
        if (self.partial) |*p| p.owned.deinit();
        self.partial = null;
        self.dropTokenPassLocked();
        if (self.entry) |*e| e.deinit();
        self.entry = null;
        self.reloadEntryLocked();
    }

    /// A fetch `inline_fetches` queued has sent nothing yet, so it leaves
    /// with its sign-in and never sends the token that sign-in dropped.
    fn dropSessionLocked(self: *Dashboard, reason: Unavailable) void {
        if (self.queued_job) |*job| {
            job.deinit(self.gpa);
            self.queued_job = null;
            self.fetch_state.in_flight = false;
        }
        if (self.session) |*s| s.deinit(self.gpa);
        self.session = null;
        if (self.partial) |*p| p.owned.deinit();
        self.partial = null;
        self.dropTokenPassLocked();
        if (self.entry) |*e| e.deinit();
        self.entry = null;
        self.unavailable = reason;
    }

    fn dropTokenPassLocked(self: *Dashboard) void {
        if (self.token_pass) |*held| held.owned.deinit();
        self.token_pass = null;
    }

    /// Re-reads this sign-in's entry from the shared cache, which other fx
    /// processes may have written since, keeping the newer of each part. The
    /// file normally holds at least what is in memory, but after it was
    /// unreadable a store may have started over from less. A missing or
    /// unreadable file keeps what is in memory.
    fn reloadEntryLocked(self: *Dashboard) void {
        const s = self.session orelse return;
        var fresh = self.readCache(s.identity) orelse return;
        const now = self.host.now_fn(self.host.ctx);
        const base: cache.Entry = if (self.entry) |*e| e.entry else .{};
        const merged = cache.own(self.gpa, s.identity, cache.merge(base, fresh.entry, now)) catch {
            // Keep the existing in-memory entry (or null) on OOM so an unfiltered future-day cache never enters self.entry.
            fresh.deinit();
            return;
        };
        fresh.deinit();
        if (self.entry) |*e| e.deinit();
        self.entry = merged;
    }

    /// A copy of the entry the dashboard holds, when it is for `identity`.
    /// Called by the worker; the copy outlives the lock.
    fn ownedEntryFor(self: *Dashboard, identity: cache.Identity) ?cache.Owned {
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        const s = self.session orelse return null;
        if (!std.mem.eql(u8, &s.identity, &identity)) return null;
        const e = self.entry orelse return null;
        return cache.own(self.gpa, identity, e.entry) catch null;
    }

    fn readCache(self: *Dashboard, identity: cache.Identity) ?cache.Owned {
        var fx_dir = self.openFxDir() orelse return null;
        defer fx_dir.close(self.io());
        return cache.read(self.gpa, self.io(), fx_dir, identity);
    }

    /// The home directory, if the host gave an absolute one. An empty or
    /// relative `$HOME` counts as none, as everywhere else in fx.
    fn openHome(self: *Dashboard) ?Io.Dir {
        if (!Io.Dir.path.isAbsolute(self.host.home)) return null;
        return Io.Dir.openDirAbsolute(self.io(), self.host.home, .{}) catch null;
    }

    fn openFxDir(self: *Dashboard) ?Io.Dir {
        var home = self.openHome() orelse return null;
        defer home.close(self.io());
        return home.openDir(self.io(), self.host.fx_dir_name, .{}) catch null;
    }

    /// `~/.fx`, created private when missing: `fx usage` with only an API
    /// key may run before anything else made it.
    fn openOrCreateFxDir(self: *Dashboard) ?Io.Dir {
        var home = self.openHome() orelse return null;
        defer home.close(self.io());
        home.createDir(self.io(), self.host.fx_dir_name, .fromMode(0o700)) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return null,
        };
        return home.openDir(self.io(), self.host.fx_dir_name, .{}) catch null;
    }

    fn maybeStartLocked(self: *Dashboard, trigger: policy.Trigger) bool {
        const s = self.session orelse return false;
        const now = self.host.now_fn(self.host.ctx);
        if (!policy.due(trigger, self.is_open, self.fetch_state, now)) return false;
        // Another process may already hold today's finished days.
        self.reloadEntryLocked();
        const finished_day: ?i64 = if (self.entry) |e| (if (e.entry.finished) |f| f.day else null) else null;
        const job = Job.init(self.gpa, s, policy.plan(s.scope, finished_day, now), now) catch return false;
        if (builtin.single_threaded or self.inline_fetches) {
            // `open` and `refresh` only queue it, because a key read during
            // a model turn can call them; `tick` or `waitForFetch` runs it
            // once the lock is free.
            self.cancel.store(false, .release);
            self.queued_job = job;
        } else {
            // The previous worker has finished (in_flight is false); reap it.
            if (self.worker) |t| {
                t.join();
                self.worker = null;
            }
            self.cancel.store(false, .release);
            self.fetch_done.reset();
            self.worker = std.Thread.spawn(.{}, runJob, .{ self, job }) catch {
                var j = job;
                j.deinit(self.gpa);
                return false;
            };
        }
        self.fetch_state.in_flight = true;
        self.fetch_state.last_start_ms = now;
        self.fetch_owed = false;
        return true;
    }

    fn finishJob(self: *Dashboard, job: *const Job, outcome: Outcome) void {
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        self.fetch_state.in_flight = false;
        defer self.fetch_done.set(self.io());
        switch (outcome) {
            .stored => |owned| {
                self.fetch_state.failed_at_ms = null;
                self.installOwnedLocked(job, owned);
            },
            .failed => |failure| {
                // Only this sign-in's own failures hold its floor.
                const current = if (self.session) |s| std.mem.eql(u8, &s.identity, &job.identity) else false;
                if (current) {
                    self.fetch_owed = false;
                    self.fetch_state.failed_at_ms = self.host.now_fn(self.host.ctx);
                    self.failure = failure;
                }
            },
            .cancelled => {},
        }
        self.bump();
    }

    fn installOwnedLocked(self: *Dashboard, job: *const Job, owned: cache.Owned) void {
        const current = if (self.session) |s| std.mem.eql(u8, &s.identity, &job.identity) else false;
        if (current) {
            // This sign-in has had its fetch.
            self.fetch_owed = false;
            self.failure = null;
            if (self.partial) |*p| p.owned.deinit();
            self.partial = null;
            if (self.entry) |*e| e.deinit();
            self.entry = owned;
            self.adoptRenewedBearerLocked(job);
        } else {
            // The sign-in changed mid-fetch: the answer is cached
            // for its own identity but not shown.
            var o = owned;
            o.deinit();
        }
    }

    fn publishPartial(self: *Dashboard, job: *const Job, fetched: cache.Entry, available: view.Availability) void {
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        const s = self.session orelse return;
        if (!std.mem.eql(u8, &s.identity, &job.identity)) return;
        const now = self.host.now_fn(self.host.ctx);
        const existing: ?Partial = if (self.partial) |p| (if (std.mem.eql(u8, &p.identity, &job.identity)) p else null) else null;
        const base: ?cache.Entry = if (existing) |p| p.owned.entry else if (self.entry) |e| e.entry else null;
        const base_fin = if (base) |b| cache.finishedBy(b.finished, now) else null;
        const base_days_7 = if (existing) |p| p.available.days_7 else base_fin != null;
        const base_month = if (existing) |p| p.available.month else base_fin != null;
        var incoming = fetched;
        var inc_fin = cache.finishedBy(incoming.finished, now);
        if (base_month and base_fin != null and inc_fin != null and base_fin.?.day == inc_fin.?.day and !available.month) {
            incoming.finished = null;
            inc_fin = null;
        }
        const merged = cache.merge(base orelse .{}, incoming, now);
        const owned = cache.own(self.gpa, job.identity, merged) catch return;
        if (self.partial) |*p| p.owned.deinit();
        const took_incoming = inc_fin != null and (base_fin == null or inc_fin.?.day >= base_fin.?.day);
        self.partial = .{
            .identity = job.identity,
            .owned = owned,
            .available = if (took_incoming)
                available
            else if (base_fin != null)
                .{ .days_7 = base_days_7, .month = base_month }
            else
                .{ .days_7 = false, .month = false },
        };
        self.failure = null;
        self.adoptRenewedBearerLocked(job);
        self.bump();
    }

    /// Keeps a Token Pass answer for the sign-in that asked, unless the one
    /// held came from a later fetch (`tests/tla/usage/TokenPassUsage.tla`
    /// StampOwnIdentity, KeepLastAnswer). Takes `owned`.
    fn publishTokenPass(self: *Dashboard, job: *const Job, owned: token_pass.Owned) void {
        var answer = owned;
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        const current = if (self.session) |s| std.mem.eql(u8, &s.identity, &job.identity) else false;
        const newer = if (self.token_pass) |held| held.at_ms <= job.started_ms else true;
        if (!current or !newer) return answer.deinit();
        self.dropTokenPassLocked();
        self.token_pass = .{ .identity = job.identity, .at_ms = job.started_ms, .owned = answer };
        self.adoptRenewedBearerLocked(job);
        self.bump();
    }

    /// Later fetches send the token a refused fetch renewed to, unless the
    /// session took a fresher one from fx while the fetch ran.
    fn adoptRenewedBearerLocked(self: *Dashboard, job: *const Job) void {
        const rejected = job.rejected orelse return;
        const s = if (self.session) |*session| session else return;
        if (!std.mem.eql(u8, s.bearer, rejected)) return;
        const bearer = self.gpa.dupe(u8, job.bearer) catch return;
        secret.zeroAndFree(self.gpa, s.bearer);
        s.bearer = bearer;
    }
};

const Partial = struct {
    identity: cache.Identity,
    owned: cache.Owned,
    available: view.Availability,
};

const HeldTokenPass = struct {
    identity: cache.Identity,
    /// When the fetch that asked started.
    at_ms: i64,
    owned: token_pass.Owned,
};

const Outcome = union(enum) {
    stored: cache.Owned,
    failed: Failure,
    cancelled,
};

const Job = struct {
    identity: cache.Identity,
    scope: Scope,
    bearer: []u8,
    team: ?[]u8,
    account_id: ?[]u8,
    plan: policy.Plan,
    started_ms: i64,
    /// The token the provider refused, once `bearer` holds its renewal.
    rejected: ?[]u8 = null,

    fn init(gpa: Allocator, s: Session, plan: policy.Plan, now: i64) !Job {
        const bearer = try gpa.dupe(u8, s.bearer);
        errdefer secret.zeroAndFree(gpa, bearer);
        const team = if (s.team) |t| try gpa.dupe(u8, t) else null;
        errdefer if (team) |t| gpa.free(t);
        return .{
            .identity = s.identity,
            .scope = s.scope,
            .bearer = bearer,
            .team = team,
            .account_id = if (s.account_id) |a| try gpa.dupe(u8, a) else null,
            .plan = plan,
            .started_ms = now,
        };
    }

    fn deinit(self: *Job, gpa: Allocator) void {
        secret.zeroAndFree(gpa, self.bearer);
        if (self.rejected) |r| secret.zeroAndFree(gpa, r);
        if (self.team) |t| gpa.free(t);
        if (self.account_id) |a| gpa.free(a);
    }

    /// Swaps in a newer token for the refused one: once, when the host has
    /// one. Returns whether the fetch can run again.
    fn renew(self: *Job, dashboard: *Dashboard) bool {
        if (self.rejected != null) return false;
        const renew_fn = dashboard.host.renew_fn orelse return false;
        if (dashboard.cancel.load(.acquire)) return false;
        const fresh = renew_fn(dashboard.host.ctx, dashboard.gpa, .{
            .scope = self.scope,
            .rejected = self.bearer,
            .team = self.team,
            .account_id = self.account_id,
        }) orelse return false;
        if (fresh.len == 0 or std.mem.eql(u8, fresh, self.bearer)) {
            secret.zeroAndFree(dashboard.gpa, fresh);
            return false;
        }
        self.rejected = self.bearer;
        self.bearer = fresh;
        return true;
    }
};

fn runJob(dashboard: *Dashboard, job_value: Job) void {
    var job = job_value;
    defer job.deinit(dashboard.gpa);
    var credits_refused = false;
    var outcome = fetchAll(dashboard, &job, &credits_refused);
    // Another fx process may have renewed the sign-in since fx read it, and
    // the provider then refuses the old token: one more fetch with the new one.
    const report_refused = outcome == .failed and outcome.failed == .refused;
    if (report_refused) {
        if (job.renew(dashboard)) {
            credits_refused = false;
            outcome = fetchAll(dashboard, &job, &credits_refused);
        }
    } else if (outcome != .cancelled and credits_refused and job.renew(dashboard)) {
        // `/credits` is fetched before `/v1/report` so a 403 report refusal
        // (for example on a Hobby team) cannot mask a 401 from `/credits`.
        // Reload and retry `/credits` once even when `/v1/report` did not fail
        // with 401.
        var retry_run: Run = .{ .dashboard = dashboard, .job = &job };
        defer retry_run.deinit();
        if (fetchTokenPass(&retry_run)) |answer| {
            dashboard.publishTokenPass(&job, answer);
        } else |_| if (retry_run.stop == .cancelled) {
            switch (outcome) {
                .stored => |*owned| owned.deinit(),
                else => {},
            }
            outcome = .cancelled;
        }
    }
    dashboard.finishJob(&job, outcome);
}

/// The failure that stopped a fetch, carried beside `error.Stop`.
const Run = struct {
    dashboard: *Dashboard,
    job: *const Job,
    stop: Outcome = .cancelled,
    credits_refused: bool = false,
    parts: std.ArrayList(report.Rows) = .empty,
    codex_part: ?codex.Owned = null,
    profile_part: ?codex.ProfileOwned = null,
    breakdown_part: ?codex.BreakdownOwned = null,
    grok_part: ?grok.Owned = null,
    settings_part: ?grok.SettingsOwned = null,
    google_part: ?google.Owned = null,

    fn deinit(self: *Run) void {
        for (self.parts.items) |*p| p.deinit();
        self.parts.deinit(self.dashboard.gpa);
        if (self.codex_part) |*c| c.deinit();
        if (self.profile_part) |*p| p.deinit();
        if (self.breakdown_part) |*b| b.deinit();
        if (self.grok_part) |*g| g.deinit();
        if (self.settings_part) |*s| s.deinit();
        if (self.google_part) |*g| g.deinit();
    }

    fn fail(self: *Run, outcome: Outcome) error{Stop} {
        self.stop = outcome;
        return error.Stop;
    }

    /// For an extra part, such as the budget line, that stopped: a failure
    /// keeps the rest of the fetch, but a cancel stops the whole fetch, which
    /// then stores nothing.
    fn keepGoingUnlessCancelled(self: *Run) error{Stop}!void {
        if (self.stop == .cancelled) return error.Stop;
    }
};

fn fetchAll(dashboard: *Dashboard, job: *const Job, credits_refused_out: *bool) Outcome {
    var run: Run = .{ .dashboard = dashboard, .job = job };
    defer {
        credits_refused_out.* = run.credits_refused;
        run.deinit();
    }
    const fetched = collect(&run) catch return run.stop;
    // A cancel that came after the last request still stores nothing, as
    // `deinit` and `waitForFetchUnless` expect.
    if (dashboard.cancel.load(.acquire)) return .cancelled;

    const now = dashboard.host.now_fn(dashboard.host.ctx);
    // What the dashboard holds now counts too: the plan may have skipped
    // parts it already had, and the file may hold less after it was unreadable.
    var latest = dashboard.ownedEntryFor(job.identity);
    defer if (latest) |*l| l.deinit();
    const held: ?cache.Entry = if (latest) |l| l.entry else null;
    var fx_dir = dashboard.openOrCreateFxDir() orelse return unsaved(dashboard, job, fetched, now, held);
    defer fx_dir.close(dashboard.io());
    const stored = cache.store(dashboard.gpa, dashboard.io(), fx_dir, job.identity, fetched, now, held) catch |err| switch (err) {
        // The fetch itself is unfit to keep.
        error.InvalidCache => return .{ .failed = .cache },
        else => return unsaved(dashboard, job, fetched, now, held),
    };
    return .{ .stored = stored };
}

fn publishProgress(run: *Run, fetched: cache.Entry, available: view.Availability) void {
    run.dashboard.publishPartial(run.job, fetched, available);
}

/// What a fetch shows when the cache cannot be written (a read-only or
/// misplaced `~/.fx/usage-cache`): the fetch merged with whatever can still
/// be read, or else with what the dashboard holds, kept in memory only.
fn unsaved(dashboard: *Dashboard, job: *const Job, fetched: cache.Entry, now: i64, held: ?cache.Entry) Outcome {
    var on_disk = dashboard.readCache(job.identity);
    defer if (on_disk) |*d| d.deinit();
    const base: cache.Entry = if (on_disk) |d| (if (held) |h| cache.merge(h, d.entry, now) else d.entry) else held orelse .{};
    const merged = cache.merge(base, fetched, now);
    const owned = cache.own(dashboard.gpa, job.identity, merged) catch return .{ .failed = .cache };
    return .{ .stored = owned };
}

fn collect(run: *Run) error{Stop}!cache.Entry {
    const job = run.job;
    if (job.scope == .codex) return .{ .codex = .{ .at_ms = job.started_ms, .value = try fetchCodex(run) } };
    if (job.scope == .grok) return .{ .grok = .{ .at_ms = job.started_ms, .value = try fetchGrok(run) } };
    if (job.scope == .google) return .{ .google = .{ .at_ms = job.started_ms, .value = try fetchGoogle(run) } };
    // The Token Pass is extra, and comes first so that a refused report (a
    // Hobby team) cannot stop it: a failure here keeps the rest of the fetch
    // (`tests/tla/usage/TokenPassUsage.tla` CreditsSurviveReportRefusal).
    if (fetchTokenPass(run)) |answer| {
        run.dashboard.publishTokenPass(job, answer);
    } else |_| {
        if (run.stop == .failed and run.stop.failed == .refused) run.credits_refused = true;
        try run.keepGoingUnlessCancelled();
    }
    var fetched: cache.Entry = .{
        .today = .{ .day = job.plan.day, .at_ms = job.started_ms, .models = try fetchRows(run, job.plan.todayRange()) },
    };
    if (job.plan.finished or job.plan.budget) publishProgress(run, fetched, .{ .days_7 = false, .month = false });
    if (job.plan.finished) {
        const week_rows = try fetchRows(run, job.plan.weekRange());
        const month_range = job.plan.monthRange();
        fetched.finished = .{
            .day = job.plan.day,
            .at_ms = job.started_ms,
            .days_7 = week_rows,
            .month = &.{},
        };
        if (month_range != null or job.plan.budget) publishProgress(run, fetched, .{ .days_7 = true, .month = month_range == null });
        if (month_range) |range| {
            fetched.finished = .{
                .day = job.plan.day,
                .at_ms = job.started_ms,
                .days_7 = week_rows,
                .month = try fetchRows(run, range),
            };
            if (job.plan.budget) publishProgress(run, fetched, .{ .days_7 = true, .month = true });
        }
    }
    if (job.plan.budget) {
        // The budget line is extra: a failure here keeps the usage numbers.
        if (fetchBudget(run)) |budget| {
            if (budget) |value| fetched.budget = .{ .at_ms = job.started_ms, .value = value };
        } else |_| try run.keepGoingUnlessCancelled();
    }
    return fetched;
}

fn fetchRows(run: *Run, range: [2]i64) error{Stop}![]const report.ModelRow {
    const job = run.job;
    const gpa = run.dashboard.gpa;
    var path_buf: [256]u8 = undefined;
    const path = report.reportPath(&path_buf, job.scope, range[0], range[1]) catch return run.fail(.{ .failed = .bad_response });
    const body = try get(run, .{
        .service = .gateway,
        .path = path,
        .bearer = job.bearer,
        .team = if (job.scope == .member) job.team else null,
    });
    defer secret.zeroAndFree(gpa, body);
    var rows = report.parseModelRows(gpa, body) catch return run.fail(.{ .failed = .bad_response });
    run.parts.append(gpa, rows) catch {
        rows.deinit();
        return run.fail(.{ .failed = .bad_response });
    };
    return rows.models;
}

/// A ChatGPT plan's limits, then its token activity and its usage by model
/// and surface. Borrows from `run`.
fn fetchCodex(run: *Run) error{Stop}!codex.Usage {
    const job = run.job;
    const dashboard = run.dashboard;
    const body = try get(run, .{
        .service = .chatgpt,
        .path = codex.path,
        .bearer = job.bearer,
        .team = null,
        .account_id = job.account_id,
    });
    defer secret.zeroAndFree(dashboard.gpa, body);
    const owned = codex.parse(dashboard.gpa, body, dashboard.host.now_fn(dashboard.host.ctx)) catch return run.fail(.{ .failed = .bad_response });
    run.codex_part = owned;
    var value = owned.usage;
    publishProgress(run, .{ .codex = .{ .at_ms = job.started_ms, .value = value } }, .{ .days_7 = false, .month = false });
    // The activity and breakdown are extra: a failure keeps the limits, and
    // the cache keeps what it already has.
    if (fetchProfile(run)) |profile| {
        value.profile = profile;
        publishProgress(run, .{ .codex = .{ .at_ms = job.started_ms, .value = value } }, .{ .days_7 = false, .month = false });
    } else |_| try run.keepGoingUnlessCancelled();
    if (fetchBreakdown(run)) |breakdown| value.breakdown = breakdown else |_| try run.keepGoingUnlessCancelled();
    return value;
}

/// From the earlier of the month's first day and six days ago, so one
/// request covers today, 7d and the month.
fn fetchBreakdown(run: *Run) error{Stop}!codex.Breakdown {
    const job = run.job;
    const gpa = run.dashboard.gpa;
    const today = report.utcDay(job.started_ms);
    var path_buf: [160]u8 = undefined;
    const path = codex.breakdownPath(&path_buf, @min(report.monthStart(today), today - 6)) catch return run.fail(.{ .failed = .bad_response });
    const body = try get(run, .{
        .service = .chatgpt,
        .path = path,
        .bearer = job.bearer,
        .team = null,
        .account_id = job.account_id,
    });
    defer secret.zeroAndFree(gpa, body);
    const owned = codex.parseBreakdown(gpa, body) catch return run.fail(.{ .failed = .bad_response });
    run.breakdown_part = owned;
    return owned.breakdown;
}

fn fetchProfile(run: *Run) error{Stop}!codex.Profile {
    const job = run.job;
    const gpa = run.dashboard.gpa;
    const body = try get(run, .{
        .service = .chatgpt,
        .path = codex.profile_path,
        .bearer = job.bearer,
        .team = null,
        .account_id = job.account_id,
    });
    defer secret.zeroAndFree(gpa, body);
    const owned = codex.parseProfile(gpa, body) catch return run.fail(.{ .failed = .bad_response });
    run.profile_part = owned;
    return owned.profile;
}

/// A Grok plan's billing, then its settings for the plan's name. Borrows
/// from `run`.
fn fetchGrok(run: *Run) error{Stop}!grok.Usage {
    const job = run.job;
    const gpa = run.dashboard.gpa;
    const body = try get(run, .{
        .service = .grok,
        .path = grok.billing_path,
        .bearer = job.bearer,
        .team = null,
        .account_id = job.account_id,
    });
    defer secret.zeroAndFree(gpa, body);
    const owned = grok.parseBilling(gpa, body) catch return run.fail(.{ .failed = .bad_response });
    run.grok_part = owned;
    var value = owned.usage;
    publishProgress(run, .{ .grok = .{ .at_ms = job.started_ms, .value = value } }, .{ .days_7 = false, .month = false });
    // The plan's name is extra: a failure keeps the billing, and the cache
    // keeps the name it already has.
    if (fetchGrokSettings(run)) |settings| value.settings = settings else |_| try run.keepGoingUnlessCancelled();
    return value;
}

fn fetchGrokSettings(run: *Run) error{Stop}!grok.Settings {
    const job = run.job;
    const gpa = run.dashboard.gpa;
    const body = try get(run, .{
        .service = .grok,
        .path = grok.settings_path,
        .bearer = job.bearer,
        .team = null,
        .account_id = job.account_id,
    });
    defer secret.zeroAndFree(gpa, body);
    const owned = grok.parseSettings(gpa, body) catch return run.fail(.{ .failed = .bad_response });
    run.settings_part = owned;
    return owned.settings;
}

/// A Google AI Ultra plan's monthly allowance and per-model usage shares.
/// Borrows from `run`.
fn fetchGoogle(run: *Run) error{Stop}!google.Usage {
    const job = run.job;
    const gpa = run.dashboard.gpa;
    const body = try get(run, .{
        .service = .google,
        .path = google.path,
        .bearer = job.bearer,
        .team = null,
        .account_id = job.account_id,
    });
    defer secret.zeroAndFree(gpa, body);
    const owned = google.parse(gpa, body) catch return run.fail(.{ .failed = .bad_response });
    run.google_part = owned;
    return owned.usage;
}

/// The team's Token Pass from AI Gateway's credits reply. The caller owns
/// the result.
fn fetchTokenPass(run: *Run) error{Stop}!token_pass.Owned {
    const job = run.job;
    const gpa = run.dashboard.gpa;
    var path_buf: [256]u8 = undefined;
    // The endpoint reads an fx login's team from `teamId`, not the header.
    const path = token_pass.creditsPath(&path_buf, if (job.scope == .member) job.team else null) catch return run.fail(.{ .failed = .bad_response });
    const body = try get(run, .{ .service = .gateway, .path = path, .bearer = job.bearer, .team = null });
    defer secret.zeroAndFree(gpa, body);
    return token_pass.parse(gpa, body) catch run.fail(.{ .failed = .bad_response });
}

fn fetchBudget(run: *Run) error{Stop}!?report.Budget {
    const job = run.job;
    const team = job.team orelse return null;
    var path_buf: [256]u8 = undefined;
    const path = report.budgetPath(&path_buf, team, job.plan.day) catch return null;
    const body = try get(run, .{ .service = .vercel_api, .path = path, .bearer = job.bearer, .team = null });
    defer secret.zeroAndFree(run.dashboard.gpa, body);
    return report.parseBudget(run.dashboard.gpa, body) catch run.fail(.{ .failed = .bad_response });
}

/// One GET; returns the body of a 200, or stops with the failure it maps to.
/// The caller frees the body with `secret.zeroAndFree`: a 200 can be a
/// proxy's error page that quotes the bearer.
fn get(run: *Run, request: Request) error{Stop}![]u8 {
    const dashboard = run.dashboard;
    const response = dashboard.host.fetch_fn(dashboard.host.ctx, dashboard.gpa, request, &dashboard.cancel) catch |err| return run.fail(switch (err) {
        error.Cancelled => .cancelled,
        error.BadResponse => .{ .failed = .bad_response },
        error.Unavailable, error.OutOfMemory => .{ .failed = .network },
    });
    if (response.status == 200) return response.body;
    // A refusal can quote the bearer it refused.
    secret.zeroAndFree(dashboard.gpa, response.body);
    return run.fail(.{ .failed = statusFailure(request.service, response.status) });
}

test "a refused usage answer that quotes the key is wiped before it is freed" {
    // Safe build modes overwrite every block `free` gives back, so this test
    // tells a wipe from that overwrite only in ReleaseFast and ReleaseSmall builds.
    const canary = "usage-canary-3276";
    const Refusing = struct {
        // `dupe`, not `print`, so the fake itself gives back no block that holds the canary.
        fn fetch(_: ?*anyopaque, alloc: Allocator, _: Request, _: *std.atomic.Value(bool)) FetchError!Response {
            return .{ .status = 401, .body = try alloc.dupe(u8, "{\"error\":{\"message\":\"invalid token " ++ canary ++ "\"}}") };
        }
        fn now(_: ?*anyopaque) i64 {
            return 0;
        }
        fn io(_: ?*anyopaque) Io {
            return testing.io;
        }
    };
    var scan: testing_allocator.ReleaseScan = .{ .needle = canary };
    var dashboard = Dashboard.init(scan.allocator(), .{ .fetch_fn = Refusing.fetch, .now_fn = Refusing.now, .io_fn = Refusing.io, .home = "" });
    // `get` reads only the dashboard's host, allocator and cancel flag.
    const job: Job = undefined;
    var run: Run = .{ .dashboard = &dashboard, .job = &job };
    try testing.expectError(error.Stop, get(&run, .{ .service = .gateway, .path = "/v1/report", .bearer = canary, .team = null }));
    try testing.expect(run.stop == .failed and run.stop.failed == .refused);
    try scan.expectWiped();
}

test "a 200 usage answer that quotes the key is wiped before it is freed, by every part's fetch" {
    // Safe build modes overwrite every block `free` gives back, so this test
    // tells a wipe from that overwrite only in ReleaseFast and ReleaseSmall builds.
    const canary = "usage-canary-3406";
    const Quoting = struct {
        // A proxy's page, not JSON, so the parse stops before it copies the canary.
        fn fetch(_: ?*anyopaque, alloc: Allocator, _: Request, _: *std.atomic.Value(bool)) FetchError!Response {
            return .{ .status = 200, .body = try alloc.dupe(u8, "upstream refused token " ++ canary) };
        }
        fn now(_: ?*anyopaque) i64 {
            return 0;
        }
        fn io(_: ?*anyopaque) Io {
            return testing.io;
        }
    };
    var bearer = canary.*;
    var team = "team_1".*;
    var job: Job = undefined;
    job.scope = .member;
    job.bearer = &bearer;
    job.team = &team;
    job.account_id = null;
    job.rejected = null;
    job.plan = .{ .day = 20737, .finished = false, .budget = true };
    job.started_ms = 20737 * std.time.ms_per_day;
    const Fetch = enum { rows, codex, breakdown, profile, grok, grok_settings, google, budget, token_pass };
    for (std.enums.values(Fetch)) |part| {
        var scan: testing_allocator.ReleaseScan = .{ .needle = canary };
        var dashboard = Dashboard.init(scan.allocator(), .{ .fetch_fn = Quoting.fetch, .now_fn = Quoting.now, .io_fn = Quoting.io, .home = "" });
        var run: Run = .{ .dashboard = &dashboard, .job = &job };
        defer run.deinit();
        const stopped = switch (part) {
            .rows => if (fetchRows(&run, .{ 20737, 20737 })) |_| false else |_| true,
            .codex => if (fetchCodex(&run)) |_| false else |_| true,
            .breakdown => if (fetchBreakdown(&run)) |_| false else |_| true,
            .profile => if (fetchProfile(&run)) |_| false else |_| true,
            .grok => if (fetchGrok(&run)) |_| false else |_| true,
            .grok_settings => if (fetchGrokSettings(&run)) |_| false else |_| true,
            .google => if (fetchGoogle(&run)) |_| false else |_| true,
            .budget => if (fetchBudget(&run)) |_| false else |_| true,
            .token_pass => if (fetchTokenPass(&run)) |_| false else |_| true,
        };
        try testing.expect(stopped and run.stop == .failed and run.stop.failed == .bad_response);
        try scan.expectWiped();
    }
}

test "every /usage parse gives back wiped every block that held a quoted secret" {
    // Safe build modes overwrite every block `free` gives back, so this test
    // tells a wipe from that overwrite only in ReleaseFast and ReleaseSmall
    // builds. Escaped, the secret is only in the copies each parse decodes.
    const Part = enum { rows, budget, codex, profile, breakdown, grok, grok_settings };
    for (std.enums.values(Part)) |part| {
        errdefer std.debug.print("failed part: {s}\n", .{@tagName(part)});
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        const a = scan.allocator();
        switch (part) {
            .rows => {
                var rows = try report.parseModelRows(a,
                    \\{"note":"refused SECRET\u005fMARK","results":[{"model":"openai/gpt-5","request_count":2,"total_cost":1.5}]}
                );
                defer rows.deinit();
                try testing.expectEqualStrings("openai/gpt-5", rows.models[0].model);
            },
            .budget => {
                const budget = try report.parseBudget(a,
                    \\{"note":"refused SECRET\u005fMARK","users":[{"budget":{"refreshPeriod":"monthly","limitAmount":10,"currentSpend":1}}]}
                ) orelse return error.TestExpectedBudget;
                try testing.expectEqual(@as(f64, 10), budget.limit);
            },
            .codex => {
                var owned = try codex.parse(a,
                    \\{"note":"refused SECRET\u005fMARK","plan_type":"plus"}
                , 0);
                defer owned.deinit();
                try testing.expectEqualStrings("plus", owned.usage.plan);
            },
            .profile => {
                var owned = try codex.parseProfile(a,
                    \\{"note":"refused SECRET\u005fMARK","stats":{"lifetime_tokens":5},"profile":{"display_name":"Ada"}}
                );
                defer owned.deinit();
                try testing.expectEqualStrings("Ada", owned.profile.name orelse "");
            },
            .breakdown => {
                var owned = try codex.parseBreakdown(a,
                    \\{"note":"refused SECRET\u005fMARK","data":[{"date":"2026-10-11","models":[{"model":"gpt-5","credits":3}]}]}
                );
                defer owned.deinit();
                try testing.expectEqualStrings("gpt-5", owned.breakdown.days[0].models[0].model);
            },
            .grok => {
                var owned = try grok.parseBilling(a,
                    \\{"note":"refused SECRET\u005fMARK","config":{"creditUsagePercent":12,"productUsage":[{"product":"PRODUCT_GROK_BUILD","usagePercent":5}]}}
                );
                defer owned.deinit();
                try testing.expectEqualStrings("grok build", owned.usage.products[0].name);
            },
            .grok_settings => {
                var owned = try grok.parseSettings(a,
                    \\{"note":"refused SECRET\u005fMARK","subscription_tier":"SuperGrok"}
                );
                defer owned.deinit();
                try testing.expectEqualStrings("SuperGrok", owned.settings.plan orelse "");
            },
        }
        try scan.expectWiped();
    }
}

test "a sign-in or a fetch whose copy fails part way gives back its bearer wiped" {
    // Safe build modes overwrite every block `free` gives back, so this test
    // tells a wipe from that overwrite only in ReleaseFast and ReleaseSmall builds.
    const canary = "usage-canary-4281";
    const Offline = struct {
        fn fetch(_: ?*anyopaque, _: Allocator, _: Request, _: *std.atomic.Value(bool)) FetchError!Response {
            return error.Unavailable;
        }
        fn now(_: ?*anyopaque) i64 {
            return 0;
        }
        fn io(_: ?*anyopaque) Io {
            return testing.io;
        }
    };
    // The bearer is the first copy; each later index fails a copy after it.
    for ([_]usize{ 1, 2, 3 }) |fail_index| {
        errdefer std.debug.print("failed sign-in copy: {d}\n", .{fail_index});
        var scan: testing_allocator.ReleaseScan = .{ .needle = canary };
        var failing = std.testing.FailingAllocator.init(scan.allocator(), .{ .fail_index = fail_index });
        var dashboard = Dashboard.init(failing.allocator(), .{ .fetch_fn = Offline.fetch, .now_fn = Offline.now, .io_fn = Offline.io, .home = "" });
        defer dashboard.deinit();
        dashboard.installCredentialLocked(.{ .scope = .codex, .bearer = canary, .team = "team_1", .subject = "acct_9", .account_id = "acct_9", .label = "codex (ChatGPT)" });
        try testing.expect(dashboard.session == null);
        try scan.expectWiped();
    }
    var bearer = canary.*;
    var team = "team_1".*;
    var label = "codex (ChatGPT)".*;
    var account = "acct_9".*;
    const session: Session = .{ .identity = cache.identityOf(.codex, "acct_9", "team_1"), .scope = .codex, .bearer = &bearer, .team = &team, .label = &label, .account_id = &account };
    for ([_]usize{ 1, 2 }) |fail_index| {
        errdefer std.debug.print("failed fetch copy: {d}\n", .{fail_index});
        var scan: testing_allocator.ReleaseScan = .{ .needle = canary };
        var failing = std.testing.FailingAllocator.init(scan.allocator(), .{ .fail_index = fail_index });
        try testing.expectError(error.OutOfMemory, Job.init(failing.allocator(), session, .{ .day = 20737, .finished = false, .budget = true }, 0));
        try scan.expectWiped();
    }
}

/// AI Gateway answers `/v1/report` with 403 when the team's plan cannot read
/// usage reports and with 401 when it refuses the sign-in
/// (https://vercel.com/docs/ai-gateway/sdks-and-apis/rest-api).
fn statusFailure(service: Service, status: u16) Failure {
    return switch (status) {
        401 => .refused,
        403 => if (service == .gateway) .not_available else .refused,
        402, 404 => .not_available,
        429 => .rate_limited,
        else => if (status >= 500) .server else .bad_response,
    };
}

test {
    _ = report;
    _ = policy;
    _ = cache;
    _ = codex;
    _ = view;
    _ = grok;
    _ = google;
    _ = token_pass;
}

// ---------------------------------------------------------------------------
// Dashboard tests

const testing = std.testing;

const FakeGateway = struct {
    mutex: Io.Mutex = .init,
    now_ms: i64 = 20737 * std.time.ms_per_day + 3 * std.time.ms_per_hour,
    status: u16 = 200,
    /// For `wham/profiles/me` only.
    profile_status: u16 = 200,
    /// For Grok's `/settings` only.
    settings_status: u16 = 200,
    paths: [16][160]u8 = undefined,
    path_lens: [16]usize = undefined,
    teams: [16]bool = undefined,
    accounts: [16]bool = undefined,
    count: usize = 0,
    /// While set, every request waits, so a test can keep a fetch in flight.
    held: std.atomic.Value(bool) = .init(false),
    /// When set, every request waits until the dashboard cancels it, as a
    /// provider that never answers does.
    held_until_cancel: bool = false,
    /// Ends a `held_until_cancel` wait with no cancel, so a test that finds
    /// none can still join the fetch.
    escape: std.atomic.Value(bool) = .init(false),
    /// Requests whose path contains `cancel_match` signal `slow_entered` and
    /// wait until the dashboard cancels them.
    cancel_match: ?[]const u8 = null,
    /// While set, requests whose path contains `slow_match` signal `slow_entered`
    /// and wait until `slow_release` is set.
    slow_match: ?[]const u8 = null,
    slow_entered: std.atomic.Value(bool) = .init(false),
    slow_release: std.atomic.Value(bool) = .init(true),
    /// Status returned for requests whose path contains `fail_match`.
    fail_match: ?[]const u8 = null,
    fail_status: u16 = 500,
    /// When set, every request first redraws and ticks this dashboard, as the
    /// WebAssembly terminal's pulse does while a request waits.
    reenter: ?*Dashboard = null,
    reentries: usize = 0,
    /// A token the provider refuses with 401, as after another fx process
    /// renewed the sign-in.
    refused_bearer: ?[]const u8 = null,
    refusals: usize = 0,
    /// What `renew_fn` offers for the refused token; null offers nothing.
    renewed_bearer: ?[]const u8 = null,
    renewals: usize = 0,
    /// When set, every request fails with this error, as the host's send does.
    fail_with: ?FetchError = null,
    /// Optional override for `/v1/report` response bodies in tests.
    gateway_body_fn: ?*const fn ([]const u8) []const u8 = null,
    /// Optional override for Google allowance response bodies in tests.
    google_body_override: ?[]const u8 = null,
    /// The Token Pass credits requests, counted apart from `count` and
    /// `paths`, which hold every other request.
    credits_count: usize = 0,
    credits_path: [160]u8 = undefined,
    credits_path_len: usize = 0,
    credits_status: u16 = 200,
    credits_body: []const u8 = "{\"balance\":\"0\",\"token_pass\":null}",

    const today_body = "{\"results\":[{\"model\":\"anthropic/claude-opus-5.5\",\"request_count\":10,\"input_tokens\":5,\"total_cost\":2.5}]}";
    const window_body = "{\"results\":[{\"model\":\"anthropic/claude-opus-5.5\",\"request_count\":90,\"total_cost\":40},{\"model\":\"openai/gpt-5.6-luna\",\"request_count\":7,\"total_cost\":0.5}]}";
    const budget_body = "{\"users\":[{\"budget\":{\"limitAmount\":31600,\"currentSpend\":6596.55,\"refreshPeriod\":\"monthly\"}}]}";
    const codex_body = "{\"plan_type\":\"plus\",\"rate_limit\":{\"allowed\":true,\"limit_reached\":false,\"primary_window\":{\"used_percent\":42,\"limit_window_seconds\":18000,\"reset_after_seconds\":600,\"reset_at\":null}},\"credits\":{\"has_credits\":false,\"unlimited\":false,\"balance\":null}}";

    const profile_body = "{\"profile\":{\"display_name\":\"samdoe\"},\"stats\":{\"lifetime_tokens\":1000," ++
        "\"daily_usage_buckets\":[{\"start_date\":\"2026-10-11\",\"tokens\":40},{\"start_date\":\"2026-10-06\",\"tokens\":2}]," ++
        "\"top_invocations\":[{\"type\":\"skill\",\"skill_name\":\"fx-review\",\"usage_count\":3}]}," ++
        "\"metadata\":{\"stats_as_of\":\"2026-10-11\"}}";
    const breakdown_body = "{\"data\":[" ++
        "{\"date\":\"2026-10-05\",\"product_surface_usage_values\":{\"desktop_app\":4},\"models\":[{\"model\":\"gpt-6-astra\",\"speed\":\"fast\",\"credits\":4}]}," ++
        "{\"date\":\"2026-10-11\",\"product_surface_usage_values\":{\"cli\":4},\"models\":[{\"model\":\"gpt-6.1-sol\",\"speed\":\"fast\",\"credits\":3},{\"model\":\"gpt-6.1-sol\",\"speed\":\"standard\",\"credits\":1}]}]," ++
        "\"units\":\"percent\",\"group_by\":\"day\"}";

    const grok_billing_body = "{\"config\":{\"creditUsagePercent\":42.5,\"currentPeriod\":{\"type\":\"USAGE_PERIOD_TYPE_WEEKLY\",\"end\":\"2026-10-15T00:00:00Z\"}," ++
        "\"productUsage\":[{\"product\":\"PRODUCT_GROK_BUILD\",\"usagePercent\":61.2}],\"prepaidBalance\":{\"val\":1250},\"onDemandCap\":{\"val\":10000},\"onDemandUsed\":{}}}";
    const grok_settings_body = "{\"subscription_tier_display\":\"SuperGrok\",\"on_demand_enabled\":true}";
    const google_usage_body = "{\"remainingPercentage\":94.9,\"resetTime\":\"2027-01-01T08:00:00Z\"," ++
        "\"modelUsages\":[{\"modelId\":\"gemini-4-hydrogen\",\"usedPercentage\":30.0},{\"modelId\":\"gemini-4-neon\",\"usedPercentage\":70.0}]}";

    fn host(self: *FakeGateway, home: []const u8) Host {
        return .{ .ctx = self, .fetch_fn = fetch, .now_fn = now, .io_fn = testIo, .home = home, .renew_fn = renew };
    }

    fn renew(ctx: ?*anyopaque, alloc: Allocator, renewal: Renewal) ?[]u8 {
        const self: *FakeGateway = @ptrCast(@alignCast(ctx.?));
        self.renewals += 1;
        const refused = self.refused_bearer orelse return null;
        std.debug.assert(std.mem.eql(u8, renewal.rejected, refused));
        const renewed = self.renewed_bearer orelse return null;
        return alloc.dupe(u8, renewed) catch null;
    }

    fn now(ctx: ?*anyopaque) i64 {
        const self: *FakeGateway = @ptrCast(@alignCast(ctx.?));
        return self.now_ms;
    }

    fn testIo(_: ?*anyopaque) Io {
        return testing.io;
    }

    fn fetch(ctx: ?*anyopaque, alloc: Allocator, request: Request, cancel: *std.atomic.Value(bool)) FetchError!Response {
        const self: *FakeGateway = @ptrCast(@alignCast(ctx.?));
        if (self.held_until_cancel) {
            while (!cancel.load(.acquire) and !self.escape.load(.acquire)) std.atomic.spinLoopHint();
            return error.Cancelled;
        }
        if (self.cancel_match) |needle| if (std.mem.find(u8, request.path, needle) != null) {
            self.slow_entered.store(true, .release);
            while (!cancel.load(.acquire)) std.atomic.spinLoopHint();
            return error.Cancelled;
        };
        if (self.reenter) |dashboard| {
            var redraw = try dashboard.snapshot(alloc);
            redraw.deinit();
            dashboard.tick();
            self.reentries += 1;
        }
        while (self.held.load(.acquire)) std.atomic.spinLoopHint();
        if (std.mem.startsWith(u8, request.path, token_pass.credits_path)) return self.credits(alloc, request);
        if (self.slow_match) |needle| if (std.mem.find(u8, request.path, needle) != null) {
            self.slow_entered.store(true, .release);
            while (!self.slow_release.load(.acquire)) std.atomic.spinLoopHint();
        };
        self.mutex.lockUncancelable(testing.io);
        defer self.mutex.unlock(testing.io);
        if (self.fail_with) |err| return err;
        const i = self.count;
        self.count += 1;
        @memcpy(self.paths[i][0..request.path.len], request.path);
        self.path_lens[i] = request.path.len;
        self.teams[i] = request.team != null;
        self.accounts[i] = request.account_id != null;
        if (self.fail_match) |needle| if (std.mem.find(u8, request.path, needle) != null) {
            return .{ .status = self.fail_status, .body = try alloc.dupe(u8, "{}") };
        };
        if (self.refused_bearer) |refused| if (std.mem.eql(u8, request.bearer, refused)) {
            self.refusals += 1;
            return .{ .status = 401, .body = try alloc.dupe(u8, "{}") };
        };
        if (std.mem.eql(u8, request.path, codex.profile_path))
            return .{ .status = self.profile_status, .body = try alloc.dupe(u8, profile_body) };
        if (std.mem.startsWith(u8, request.path, codex.breakdown_path))
            return .{ .status = 200, .body = try alloc.dupe(u8, breakdown_body) };
        if (request.service == .grok) return if (std.mem.eql(u8, request.path, grok.settings_path))
            .{ .status = self.settings_status, .body = try alloc.dupe(u8, grok_settings_body) }
        else
            .{ .status = self.status, .body = try alloc.dupe(u8, grok_billing_body) };
        if (request.service == .google)
            return .{ .status = self.status, .body = try alloc.dupe(u8, self.google_body_override orelse google_usage_body) };
        const body = if (request.service == .chatgpt)
            codex_body
        else if (request.service == .vercel_api)
            budget_body
        else if (self.gateway_body_fn) |f|
            f(request.path)
        else if (std.mem.find(u8, request.path, "start_date=2026-10-11") != null)
            today_body
        else
            window_body;
        return .{ .status = self.status, .body = try alloc.dupe(u8, body) };
    }

    fn path(self: *FakeGateway, i: usize) []const u8 {
        return self.paths[i][0..self.path_lens[i]];
    }

    fn credits(self: *FakeGateway, alloc: Allocator, request: Request) FetchError!Response {
        self.mutex.lockUncancelable(testing.io);
        defer self.mutex.unlock(testing.io);
        if (self.fail_with) |err| return err;
        std.debug.assert(request.service == .gateway and request.team == null);
        self.credits_count += 1;
        @memcpy(self.credits_path[0..request.path.len], request.path);
        self.credits_path_len = request.path.len;
        if (self.refused_bearer) |refused| if (std.mem.eql(u8, request.bearer, refused))
            return .{ .status = 401, .body = try alloc.dupe(u8, "{}") };
        return .{ .status = self.credits_status, .body = try alloc.dupe(u8, self.credits_body) };
    }

    fn lastCreditsPath(self: *FakeGateway) []const u8 {
        return self.credits_path[0..self.credits_path_len];
    }
};

const member: Credential = .{ .scope = .member, .bearer = "vca_token", .team = "team_1", .subject = "acct_1", .label = "team-one (fx login)" };
const api_key: Credential = .{ .scope = .api_key, .bearer = "vck_key", .team = null, .subject = "vck_key" };

fn testHome(tmp: *std.testing.TmpDir) ![:0]u8 {
    try tmp.dir.createDir(testing.io, ".fx", .fromMode(0o700));
    return tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
}

test "opening shows the cache at once and fills it from AI Gateway in the background" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var gateway: FakeGateway = .{};
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer dashboard.deinit();

    dashboard.open(member);
    dashboard.waitForFetch();
    // First fetch: today, the finished week and month, and the budget.
    try testing.expectEqual(@as(usize, 4), gateway.count);
    try testing.expectEqualStrings("/v1/report?start_date=2026-10-11&end_date=2026-10-11&group_by=model&metered_scope=user", gateway.path(0));
    try testing.expect(gateway.teams[0]);
    try testing.expectEqualStrings("/ai-gateway/usage-report?teamId=team_1&scope=user&start=2026-10-11&end=2026-10-11", gateway.path(3));

    var snap = try dashboard.snapshot(testing.allocator);
    defer snap.deinit();
    try testing.expect(snap.status == .ready);
    try testing.expectEqualStrings("team-one (fx login)", snap.label);
    try testing.expectApproxEqAbs(@as(f64, 2.5), snap.of(.today).totals.total_cost, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 43), snap.of(.days_7).totals.total_cost, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 43), snap.of(.month).totals.total_cost, 1e-9);
    try testing.expectEqual(@as(usize, 2), snap.of(.days_7).models.len);
    try testing.expectApproxEqAbs(@as(f64, 6596.55), snap.budget().?.spent, 1e-9);
    // 2026-10-11: a monthly budget resets on Nov 1.
    try testing.expectEqual(report.MonthDay{ .year = 2026, .month = 11, .day = 1 }, report.monthDay(snap.budgetResetDay().?));

    // A second process opening later reads the shared cache immediately.
    var other_gateway: FakeGateway = .{ .now_ms = gateway.now_ms + 1000 };
    var other = Dashboard.init(testing.allocator, other_gateway.host(home));
    defer other.deinit();
    other.open(member);
    var instant = try other.snapshot(testing.allocator);
    defer instant.deinit();
    try testing.expectApproxEqAbs(@as(f64, 2.5), instant.of(.today).totals.total_cost, 1e-9);
    other.waitForFetch();
    // It already has today's finished days: only today and the budget.
    try testing.expectEqual(@as(usize, 2), other_gateway.count);
}

test "a wait for the fetch that its caller stops cancels the fetch and stores nothing" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    // A provider that never answers: only the cancel ends the wait below.
    var gateway: FakeGateway = .{ .held_until_cancel = true };
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer dashboard.deinit();

    dashboard.open(member);
    var stop = std.atomic.Value(bool).init(true);
    dashboard.waitForFetchUnless(&stop);
    try testing.expectEqual(@as(usize, 0), gateway.count);
    var snap = try dashboard.snapshot(testing.allocator);
    defer snap.deinit();
    try testing.expect(snap.status != .fetching);

    // Nothing was cached: a second process opening later has no numbers.
    var other_gateway: FakeGateway = .{ .held_until_cancel = true };
    var other = Dashboard.init(testing.allocator, other_gateway.host(home));
    defer other.deinit();
    other.open(member);
    var instant = try other.snapshot(testing.allocator);
    defer instant.deinit();
    try testing.expectEqual(@as(f64, 0), instant.of(.today).totals.total_cost);
}

test "a Google allowance reply wakes the command before its next stop check" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const Clock = @import("../core/shared/awake_clock_testing.zig").FakeAwakeClock;
    var clock = Clock.install();
    defer clock.deinit();
    var gateway: FakeGateway = .{ .slow_match = google.path, .slow_release = .init(false) };
    var host = gateway.host("");
    host.io_fn = struct {
        fn io(_: ?*anyopaque) Io {
            return @import("../core/shared/io.zig").getIo();
        }
    }.io;
    var dashboard = Dashboard.init(testing.allocator, host);
    defer dashboard.deinit();
    defer gateway.slow_release.store(true, .release);
    const plan: Credential = .{ .scope = .google, .bearer = "test", .team = null, .subject = "test" };
    var stop = std.atomic.Value(bool).init(false);
    dashboard.open(plan);
    Clock.releaseAt(3, &gateway.slow_release);
    dashboard.waitForFetchUnless(&stop);
    try testing.expectEqual(@as(i64, 3), Clock.elapsedMs());
    var snapshot = try dashboard.snapshot(testing.allocator);
    defer snapshot.deinit();
    try testing.expect(snapshot.status == .ready);
    try testing.expectEqual(@as(f64, 94.9), snapshot.google_usage.?.remaining_percent);
}

test "a wait for the fetch whose stop stays unset waits for the whole fetch" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var gateway: FakeGateway = .{};
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer dashboard.deinit();

    dashboard.open(member);
    var stop = std.atomic.Value(bool).init(false);
    dashboard.waitForFetchUnless(&stop);
    // Today, the finished week and month, and the budget, as `waitForFetch`.
    try testing.expectEqual(@as(usize, 4), gateway.count);
    var snap = try dashboard.snapshot(testing.allocator);
    defer snap.deinit();
    try testing.expect(snap.status == .ready);
}

/// What a cancelled fetch leaves: no `~/.fx/usage-cache` and no entry.
fn expectNothingStored(tmp: *std.testing.TmpDir, dashboard: *const Dashboard) !void {
    try testing.expect(dashboard.entry == null);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, ".fx/" ++ cache.dir_name, .{}));
}

/// Opens `credential`, waits until the request that `gateway.cancel_match`
/// holds has started, then stops the wait as a hang-up does.
fn stopDuringHeldRequest(gateway: *FakeGateway, dashboard: *Dashboard, credential: Credential) void {
    dashboard.open(credential);
    while (!gateway.slow_entered.load(.acquire)) std.atomic.spinLoopHint();
    var stop = std.atomic.Value(bool).init(true);
    dashboard.waitForFetchUnless(&stop);
}

test "a stop during the budget request cancels the fetch, which stores nothing" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var gateway: FakeGateway = .{ .cancel_match = "/ai-gateway/usage-report" };
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer dashboard.deinit();

    stopDuringHeldRequest(&gateway, &dashboard, member);
    // Today, the finished week and month answered; the budget was cancelled.
    try testing.expectEqual(@as(usize, 3), gateway.count);
    try expectNothingStored(&tmp, &dashboard);
    try testing.expect(dashboard.failure == null);
}

test "a stop during a Codex activity or breakdown request cancels the fetch, which stores nothing" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const chatgpt: Credential = .{ .scope = .codex, .bearer = "chatgpt_token", .team = null, .subject = "acct_9", .account_id = "acct_9" };
    // The limits answered before each; the activity answered before the breakdown.
    const cases = [_]struct { held: []const u8, answered: usize }{
        .{ .held = codex.profile_path, .answered = 1 },
        .{ .held = codex.breakdown_path, .answered = 2 },
    };
    for (cases) |case| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try testHome(&tmp);
        defer testing.allocator.free(home);
        var gateway: FakeGateway = .{ .cancel_match = case.held };
        var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
        defer dashboard.deinit();

        stopDuringHeldRequest(&gateway, &dashboard, chatgpt);
        // No request after the cancelled one.
        try testing.expectEqual(case.answered, gateway.count);
        try expectNothingStored(&tmp, &dashboard);
    }
}

test "a stop during the Grok settings request cancels the fetch, which stores nothing" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var gateway: FakeGateway = .{ .cancel_match = grok.settings_path };
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer dashboard.deinit();
    const xai: Credential = .{ .scope = .grok, .bearer = "grok_token", .team = null, .subject = "user_7", .account_id = "user_7" };

    stopDuringHeldRequest(&gateway, &dashboard, xai);
    // The billing answered; the settings were cancelled.
    try testing.expectEqual(@as(usize, 1), gateway.count);
    try expectNothingStored(&tmp, &dashboard);
}

test "an extra request that fails with no cancel keeps the rest of the fetch and stores it" {
    const chatgpt: Credential = .{ .scope = .codex, .bearer = "chatgpt_token", .team = null, .subject = "acct_9", .account_id = "acct_9" };
    const xai: Credential = .{ .scope = .grok, .bearer = "grok_token", .team = null, .subject = "user_7", .account_id = "user_7" };
    const cases = [_]struct { credential: Credential, failing: []const u8, requests: usize }{
        .{ .credential = member, .failing = "/ai-gateway/usage-report", .requests = 4 },
        .{ .credential = chatgpt, .failing = codex.profile_path, .requests = 3 },
        .{ .credential = chatgpt, .failing = codex.breakdown_path, .requests = 3 },
        .{ .credential = xai, .failing = grok.settings_path, .requests = 2 },
    };
    for (cases) |case| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try testHome(&tmp);
        defer testing.allocator.free(home);
        var gateway: FakeGateway = .{ .fail_match = case.failing };
        var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
        defer dashboard.deinit();

        dashboard.open(case.credential);
        var stop = std.atomic.Value(bool).init(false);
        dashboard.waitForFetchUnless(&stop);
        try testing.expectEqual(case.requests, gateway.count);
        try testing.expect(dashboard.entry != null);
        try testing.expect(dashboard.failure == null);
        try tmp.dir.access(testing.io, ".fx/" ++ cache.dir_name, .{});
    }
}

test "a wait for the fetch whose own task is cancelled cancels the fetch before it joins" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    // A provider that never answers: only the cancel, or the escape below,
    // ends the request.
    var gateway: FakeGateway = .{ .held_until_cancel = true };
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer dashboard.deinit();
    dashboard.open(member);

    const Joining = struct {
        /// Waits until the wait has left its polling for the join, which
        /// takes the worker, then records whether it cancelled the fetch
        /// and lets the request end either way.
        fn watch(d: *Dashboard, g: *FakeGateway, cancelled: *bool) void {
            while (true) {
                d.mutex.lockUncancelable(testing.io);
                const joining = d.worker == null;
                d.mutex.unlock(testing.io);
                if (joining) break;
                std.atomic.spinLoopHint();
            }
            cancelled.* = d.cancel.load(.acquire);
            g.escape.store(true, .release);
        }
    };
    // The stop never comes: cancelling the task interrupts the wait.
    var stop = std.atomic.Value(bool).init(false);
    // Without a spare thread, `deinit` cancels the held request and joins it.
    var waiting = testing.io.concurrent(Dashboard.waitForFetchUnless, .{ &dashboard, &stop }) catch return error.SkipZigTest;
    var cancelled = false;
    const watcher = std.Thread.spawn(.{}, Joining.watch, .{ &dashboard, &gateway, &cancelled }) catch |err| {
        gateway.escape.store(true, .release);
        waiting.cancel(testing.io);
        return err;
    };
    waiting.cancel(testing.io);
    watcher.join();
    try testing.expect(cancelled);
    try expectNothingStored(&tmp, &dashboard);
}

test "without a worker thread, tick runs the fetch open started, outside the lock" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var gateway: FakeGateway = .{};
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    dashboard.inline_fetches = true;
    defer dashboard.deinit();
    gateway.reenter = &dashboard;

    dashboard.open(api_key);
    // Opening only queues the fetch.
    try testing.expectEqual(@as(usize, 0), gateway.count);
    {
        var queued = try dashboard.snapshot(testing.allocator);
        defer queued.deinit();
        try testing.expect(queued.status == .fetching);
    }

    dashboard.tick();
    // The Token Pass, then today and the finished week and month, each
    // redrawing and ticking the dashboard while it waited, without starting
    // another fetch.
    try testing.expectEqual(@as(usize, 1), gateway.credits_count);
    try testing.expectEqual(@as(usize, 3), gateway.count);
    try testing.expectEqual(@as(usize, 4), gateway.reentries);
    var snap = try dashboard.snapshot(testing.allocator);
    defer snap.deinit();
    try testing.expect(snap.status == .ready);
    try testing.expectApproxEqAbs(@as(f64, 2.5), snap.of(.today).totals.total_cost, 1e-9);

    // `Ctrl+R` queues the next fetch, and `fx usage` runs one by waiting for it.
    try testing.expect(dashboard.refresh());
    try testing.expectEqual(@as(usize, 3), gateway.count);
    dashboard.waitForFetch();
    try testing.expectEqual(@as(usize, 4), gateway.count);
}

test "a fetch queued without a worker thread is freed if it never runs" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var gateway: FakeGateway = .{};
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    dashboard.inline_fetches = true;

    dashboard.open(member);
    dashboard.deinit();
    try testing.expectEqual(@as(usize, 0), gateway.count);
    // A second deinit finds nothing left to free.
    dashboard.deinit();
}

test "a dashboard reads what another fx process stored since" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);

    // The first process fetches on Oct 10, finished days included.
    var first_gateway: FakeGateway = .{ .now_ms = 20736 * std.time.ms_per_day + 23 * std.time.ms_per_hour };
    var first = Dashboard.init(testing.allocator, first_gateway.host(home));
    defer first.deinit();
    first.open(api_key);
    first.waitForFetch();
    try testing.expectEqual(@as(usize, 3), first_gateway.count);
    first.close();

    // On Oct 11 a second process stores today and today's finished days.
    var second_gateway: FakeGateway = .{};
    var second = Dashboard.init(testing.allocator, second_gateway.host(home));
    defer second.deinit();
    second.open(api_key);
    second.waitForFetch();
    try testing.expectEqual(@as(usize, 3), second_gateway.count);

    // The first reopens and its own fetch fails: it shows the second's today.
    first_gateway.now_ms = second_gateway.now_ms + 30 * std.time.ms_per_s;
    first_gateway.status = 500;
    first.open(api_key);
    first.waitForFetch();
    try testing.expectEqual(@as(usize, 4), first_gateway.count);
    {
        var shown = try first.snapshot(testing.allocator);
        defer shown.deinit();
        try testing.expectEqual(@as(?i64, second_gateway.now_ms), shown.of(.today).fetched_at_ms);
    }

    // While the first stays open, the second stores Oct 12: the first's
    // next redraw shows it.
    second_gateway.now_ms += std.time.ms_per_day;
    try testing.expect(second.refresh());
    second.waitForFetch();
    first_gateway.now_ms = second_gateway.now_ms + 30 * std.time.ms_per_s;
    first_gateway.status = 200;
    {
        var shown = try first.snapshot(testing.allocator);
        defer shown.deinit();
        try testing.expectEqual(@as(?i64, second_gateway.now_ms), shown.of(.today).fetched_at_ms);
    }

    // On Oct 13 the second stores the finished days first; the first's
    // refresh then reads only today.
    second_gateway.now_ms += std.time.ms_per_day;
    try testing.expect(second.refresh());
    second.waitForFetch();
    first_gateway.now_ms = second_gateway.now_ms + 30 * std.time.ms_per_s;
    try testing.expect(first.refresh());
    first.waitForFetch();
    try testing.expectEqual(@as(usize, 5), first_gateway.count);
}

test "a first fetch creates a private ~/.fx for its cache" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(home);
    var gateway: FakeGateway = .{};
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer dashboard.deinit();

    dashboard.open(api_key);
    dashboard.waitForFetch();
    var snap = try dashboard.snapshot(testing.allocator);
    defer snap.deinit();
    try testing.expect(snap.status == .ready);
    const stat = try tmp.dir.statFile(testing.io, ".fx", .{});
    try testing.expectEqual(std.Io.File.Kind.directory, stat.kind);
    try testing.expectEqual(@as(u32, 0o700), @as(u32, @intCast(stat.permissions.toMode() & 0o777)));
}

test "a Codex sign-in reads its plan's limits from ChatGPT" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var gateway: FakeGateway = .{};
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer dashboard.deinit();
    const chatgpt: Credential = .{ .scope = .codex, .bearer = "chatgpt_token", .team = null, .subject = "acct_9", .account_id = "acct_9", .label = "codex (ChatGPT)" };

    dashboard.open(chatgpt);
    dashboard.waitForFetch();
    // Limits, activity and the breakdown from the month's first day, all to
    // ChatGPT with the account and no team.
    try testing.expectEqual(@as(usize, 3), gateway.count);
    try testing.expectEqualStrings("/backend-api/wham/usage", gateway.path(0));
    try testing.expectEqualStrings("/backend-api/wham/profiles/me", gateway.path(1));
    try testing.expectEqualStrings("/backend-api/wham/usage/daily-token-usage-breakdown?start_date=2026-10-01", gateway.path(2));
    for (0..3) |i| try testing.expect(gateway.accounts[i] and !gateway.teams[i]);

    var snap = try dashboard.snapshot(testing.allocator);
    defer snap.deinit();
    try testing.expectEqual(@as(?Scope, .codex), snap.scope);
    try testing.expect(snap.status == .ready);
    const limits = snap.codex_usage.?;
    try testing.expectEqualStrings("plus", limits.plan);
    try testing.expectEqual(@as(f64, 42), limits.limits[0].primary.?.used_percent);
    try testing.expectEqual(@as(?i64, gateway.now_ms + 600_000), limits.limits[0].primary.?.resets_at_ms);
    try testing.expectEqual(snap.codex_at_ms, snap.fetchedAtMs());
    try testing.expectEqual(@as(usize, 0), snap.of(.month).models.len);
    const profile = limits.profile.?;
    try testing.expectEqualStrings("samdoe", profile.name.?);
    try testing.expectEqual(@as(?u64, 1000), profile.lifetime_tokens);
    try testing.expectEqual(@as(?u64, 40), snap.codexTokens(.today));
    try testing.expectEqual(@as(?u64, 42), snap.codexTokens(.days_7));
    try testing.expectEqual(@as(?u64, 42), snap.codexTokens(.month));
    var shares_buf: [codex.max_shares]codex.Share = undefined;
    const today_models = snap.codexModelShares(.today, &shares_buf);
    try testing.expectEqual(@as(usize, 2), today_models.len);
    try testing.expectApproxEqAbs(@as(f64, 75), today_models[0].percent, 1e-9);
    const week_models = snap.codexModelShares(.days_7, &shares_buf);
    try testing.expectEqualStrings("gpt-6-astra", week_models[0].name);
    try testing.expectApproxEqAbs(@as(f64, 50), week_models[0].percent, 1e-9);
    const surfaces = snap.codexSurfaceShares(.month, &shares_buf);
    try testing.expectEqualStrings("cli", surfaces[0].name);
    try testing.expectEqualStrings("desktop app", surfaces[1].name);

    // Another process opens instantly from the shared cache.
    var other_gateway: FakeGateway = .{ .now_ms = gateway.now_ms + 1000 };
    var other = Dashboard.init(testing.allocator, other_gateway.host(home));
    defer other.deinit();
    other.open(chatgpt);
    var instant = try other.snapshot(testing.allocator);
    defer instant.deinit();
    try testing.expectEqualStrings("plus", instant.codex_usage.?.plan);
    other.waitForFetch();

    // The AI Gateway sign-in never sees the Codex numbers, and back.
    dashboard.close();
    dashboard.open(member);
    var gateway_snap = try dashboard.snapshot(testing.allocator);
    defer gateway_snap.deinit();
    try testing.expect(gateway_snap.codex_usage == null);
    try testing.expectEqual(@as(?Scope, .member), gateway_snap.scope);
    dashboard.waitForFetch();
}

test "a failed Codex activity request keeps the limits and the stored activity" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var gateway: FakeGateway = .{};
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer dashboard.deinit();
    const chatgpt: Credential = .{ .scope = .codex, .bearer = "chatgpt_token", .team = null, .subject = "acct_9", .account_id = "acct_9" };

    dashboard.open(chatgpt);
    dashboard.waitForFetch();
    gateway.profile_status = 500;
    gateway.now_ms += policy.floor_ms;
    try testing.expect(dashboard.refresh());
    dashboard.waitForFetch();
    try testing.expectEqual(@as(usize, 6), gateway.count);

    var snap = try dashboard.snapshot(testing.allocator);
    defer snap.deinit();
    // The refresh counts as fresh: the limits came back.
    try testing.expect(snap.status == .ready);
    try testing.expectEqual(@as(?i64, gateway.now_ms), snap.codex_at_ms);
    try testing.expectEqual(@as(?u64, 1000), snap.codex_usage.?.profile.?.lifetime_tokens);
}

test "a Grok sign-in reads its plan's billing and name from the Grok proxy" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var gateway: FakeGateway = .{};
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer dashboard.deinit();
    const xai: Credential = .{ .scope = .grok, .bearer = "grok_token", .team = null, .subject = "user_7", .account_id = "user_7", .label = "grok (xAI)" };

    dashboard.open(xai);
    dashboard.waitForFetch();
    // Billing, then settings, both with the user and no team.
    try testing.expectEqual(@as(usize, 2), gateway.count);
    try testing.expectEqualStrings("/billing?format=credits", gateway.path(0));
    try testing.expectEqualStrings("/settings", gateway.path(1));
    for (0..2) |i| try testing.expect(gateway.accounts[i] and !gateway.teams[i]);

    var snap = try dashboard.snapshot(testing.allocator);
    defer snap.deinit();
    try testing.expectEqual(@as(?Scope, .grok), snap.scope);
    try testing.expect(snap.status == .ready);
    const u = snap.grok_usage.?;
    try testing.expectEqual(@as(?f64, 42.5), u.used_percent);
    try testing.expectEqual(@as(?grok.PeriodKind, .weekly), u.period);
    try testing.expectEqual(@as(?i64, 20741 * std.time.ms_per_day), u.resets_at_ms);
    try testing.expectEqualStrings("grok build", u.products[0].name);
    try testing.expectEqual(@as(?i64, 0), u.on_demand_used_cents);
    try testing.expectEqualStrings("SuperGrok", u.plan().?);
    try testing.expectEqual(snap.grok_at_ms, snap.fetchedAtMs());
    try testing.expect(snap.codex_usage == null);
    try testing.expectEqual(@as(usize, 0), snap.of(.month).models.len);

    // A failed settings request keeps the new billing and the stored name.
    gateway.settings_status = 500;
    gateway.now_ms += policy.floor_ms;
    try testing.expect(dashboard.refresh());
    dashboard.waitForFetch();
    try testing.expectEqual(@as(usize, 4), gateway.count);
    var again = try dashboard.snapshot(testing.allocator);
    defer again.deinit();
    try testing.expect(again.status == .ready);
    try testing.expectEqual(@as(?i64, gateway.now_ms), again.grok_at_ms);
    try testing.expectEqualStrings("SuperGrok", again.grok_usage.?.plan().?);

    // A refused sign-in fails the refresh and keeps the numbers on screen.
    gateway.status = 401;
    gateway.now_ms += policy.floor_ms;
    try testing.expect(dashboard.refresh());
    dashboard.waitForFetch();
    var refused = try dashboard.snapshot(testing.allocator);
    defer refused.deinit();
    try testing.expectEqual(Status{ .failed = .refused }, refused.status);
    try testing.expectEqual(@as(?f64, 42.5), refused.grok_usage.?.used_percent);
}

test "a Google plan sign-in fetches monthly allowance with account isolation and rejects empty replies" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var gateway: FakeGateway = .{};
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer dashboard.deinit();
    const acct_a: Credential = .{ .scope = .google, .bearer = "google_token_a", .team = null, .subject = "google_sub_a", .account_id = "google_sub_a", .label = "Google AI Ultra plan" };
    const acct_b: Credential = .{ .scope = .google, .bearer = "google_token_b", .team = null, .subject = "google_sub_b", .account_id = "google_sub_b", .label = "Google AI Ultra plan" };

    dashboard.open(acct_a);
    dashboard.waitForFetch();
    try testing.expectEqual(@as(usize, 1), gateway.count);
    try testing.expectEqualStrings(google.path, gateway.path(0));
    try testing.expect(!gateway.teams[0]);

    var snap_a = try dashboard.snapshot(testing.allocator);
    defer snap_a.deinit();
    try testing.expectEqual(@as(?Scope, .google), snap_a.scope);
    try testing.expect(snap_a.status == .ready);
    const u = snap_a.google_usage.?;
    try testing.expectEqual(@as(f64, 94.9), u.remaining_percent);
    try testing.expectEqual(@as(f64, 5.1), u.used_percent);
    try testing.expectEqualStrings("2027-01-01T08:00:00Z", u.reset_time.?);
    try testing.expectEqual(@as(usize, 2), u.models.len);
    try testing.expectEqualStrings("gemini-4-neon", u.models[0].model_id);
    try testing.expectEqual(snap_a.google_at_ms, snap_a.fetchedAtMs());
    try testing.expect(snap_a.codex_usage == null and snap_a.grok_usage == null);

    // Switching to another Google account whose response is empty fails closed and never leaks account A.
    gateway.google_body_override = "{}";
    dashboard.open(acct_b);
    dashboard.waitForFetch();
    var snap_b = try dashboard.snapshot(testing.allocator);
    defer snap_b.deinit();
    try testing.expectEqual(@as(?Scope, .google), snap_b.scope);
    try testing.expectEqual(Status{ .failed = .bad_response }, snap_b.status);
    try testing.expect(snap_b.google_usage == null);
    try testing.expect(snap_b.fetchedAtMs() == null);

    // A refused 401 renews from the store once and keeps working.
    gateway.google_body_override = null;
    gateway.refused_bearer = "google_token_b";
    gateway.renewed_bearer = "google_token_b_fresh";
    gateway.now_ms += policy.floor_ms;
    try testing.expect(dashboard.refresh());
    dashboard.waitForFetch();
    var renewed = try dashboard.snapshot(testing.allocator);
    defer renewed.deinit();
    try testing.expect(renewed.status == .ready);
    try testing.expectEqual(@as(usize, 1), gateway.refusals);
    try testing.expectEqual(@as(usize, 1), gateway.renewals);
    try testing.expectEqual(@as(f64, 94.9), renewed.google_usage.?.remaining_percent);

    // Google key-mode unavailable keeps scope .google with no network calls and no cached balance.
    const requests_before = gateway.count;
    dashboard.openUnavailable(.google_api_key);
    var key_snap = try dashboard.snapshot(testing.allocator);
    defer key_snap.deinit();
    try testing.expectEqual(@as(?Scope, .google), key_snap.scope);
    try testing.expectEqual(Status{ .unavailable = .google_api_key }, key_snap.status);
    try testing.expect(key_snap.google_usage == null);
    try testing.expectEqual(requests_before, gateway.count);
}

test "the floor holds open and the 15-minute timer, never r" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var gateway: FakeGateway = .{};
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer dashboard.deinit();

    dashboard.open(api_key);
    dashboard.waitForFetch();
    try testing.expectEqual(@as(usize, 3), gateway.count); // no budget for an API key
    try testing.expect(!gateway.teams[0]);
    try testing.expect(std.mem.endsWith(u8, gateway.path(0), "&api_key_id=self"));

    gateway.now_ms += 30 * std.time.ms_per_s;
    dashboard.tick();
    try testing.expectEqual(@as(usize, 3), gateway.count);
    // r fetches at once, inside the floor or not, and again after that.
    try testing.expect(dashboard.refresh());
    dashboard.waitForFetch();
    try testing.expectEqual(@as(usize, 4), gateway.count);
    try testing.expect(dashboard.refresh());
    dashboard.waitForFetch();
    try testing.expectEqual(@as(usize, 5), gateway.count);
    // Reopening inside the floor shows the cache without fetching.
    dashboard.close();
    dashboard.open(api_key);
    try testing.expectEqual(@as(usize, 5), gateway.count);

    gateway.now_ms += policy.timer_ms - 1;
    dashboard.tick();
    try testing.expectEqual(@as(usize, 5), gateway.count);
    gateway.now_ms += 1;
    dashboard.tick();
    dashboard.waitForFetch();
    try testing.expectEqual(@as(usize, 6), gateway.count);

    dashboard.close();
    gateway.now_ms += policy.timer_ms;
    dashboard.tick();
    try testing.expectEqual(@as(usize, 6), gateway.count);
}

test "a refused refresh keeps the cached numbers and says why" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var gateway: FakeGateway = .{};
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer dashboard.deinit();
    dashboard.open(member);
    dashboard.waitForFetch();

    gateway.status = 401;
    gateway.now_ms += policy.floor_ms;
    try testing.expect(dashboard.refresh());
    dashboard.waitForFetch();
    var today = try dashboard.snapshot(testing.allocator);
    defer today.deinit();
    try testing.expectEqual(Status{ .failed = .refused }, today.status);
    try testing.expectApproxEqAbs(@as(f64, 2.5), today.of(.today).totals.total_cost, 1e-9);
}

// AI Gateway answers `/v1/report` with 403 for a team whose plan cannot read
// usage reports, such as a Hobby team with Token Pass, while the same sign-in
// still runs models. Only a 401 says the sign-in itself was refused.
test "AI Gateway's 403 to a usage report says the team cannot read reports, not that the sign-in was refused" {
    for ([_]Credential{ member, api_key }) |credential| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try testHome(&tmp);
        defer testing.allocator.free(home);
        var gateway: FakeGateway = .{ .status = 403 };
        var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
        defer dashboard.deinit();
        dashboard.open(credential);
        dashboard.waitForFetch();
        var snap = try dashboard.snapshot(testing.allocator);
        defer snap.deinit();
        try testing.expectEqual(Status{ .failed = .not_available }, snap.status);
        // A newer token cannot change what the team's plan allows.
        try testing.expectEqual(@as(usize, 0), gateway.renewals);
        try testing.expectEqual(@as(usize, 1), gateway.count);
    }
}

test "a ChatGPT or Grok 403 to a usage read still says the sign-in was refused and asks for a newer token" {
    const chatgpt: Credential = .{ .scope = .codex, .bearer = "chatgpt_token", .team = null, .subject = "acct_9", .account_id = "acct_9" };
    const xai: Credential = .{ .scope = .grok, .bearer = "grok_token", .team = null, .subject = "user_7", .account_id = "user_7" };
    for ([_]Credential{ chatgpt, xai }) |credential| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try testHome(&tmp);
        defer testing.allocator.free(home);
        var gateway: FakeGateway = .{ .status = 403 };
        var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
        defer dashboard.deinit();
        dashboard.open(credential);
        dashboard.waitForFetch();
        var snap = try dashboard.snapshot(testing.allocator);
        defer snap.deinit();
        try testing.expectEqual(Status{ .failed = .refused }, snap.status);
        try testing.expectEqual(@as(usize, 1), gateway.renewals);
    }
}

test "an answer that arrived but cannot be read shows as a bad response, not a network failure" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var gateway: FakeGateway = .{ .fail_with = error.BadResponse };
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer dashboard.deinit();
    dashboard.open(member);
    dashboard.waitForFetch();
    var snapshot = try dashboard.snapshot(testing.allocator);
    defer snapshot.deinit();
    try testing.expectEqual(Status{ .failed = .bad_response }, snapshot.status);
}

test "a fetch that cannot connect still shows as a network failure" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var gateway: FakeGateway = .{ .fail_with = error.Unavailable };
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer dashboard.deinit();
    dashboard.open(member);
    dashboard.waitForFetch();
    var snapshot = try dashboard.snapshot(testing.allocator);
    defer snapshot.deinit();
    try testing.expectEqual(Status{ .failed = .network }, snapshot.status);
}

test "a sign-in another fx renewed is refused once, then fetched with the new token from then on" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var gateway: FakeGateway = .{ .refused_bearer = member.bearer, .renewed_bearer = "vca_renewed" };
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer dashboard.deinit();

    dashboard.open(member);
    dashboard.waitForFetch();
    var first = try dashboard.snapshot(testing.allocator);
    defer first.deinit();
    try testing.expect(first.status == .ready);
    try testing.expectApproxEqAbs(@as(f64, 2.5), first.of(.today).totals.total_cost, 1e-9);
    // One refused request, then the whole fetch again with the new token.
    try testing.expectEqual(@as(usize, 1), gateway.refusals);
    try testing.expectEqual(@as(usize, 1), gateway.renewals);
    try testing.expectEqual(@as(usize, 5), gateway.count);

    // Later fetches send the new token at once.
    gateway.now_ms += policy.floor_ms;
    try testing.expect(dashboard.refresh());
    dashboard.waitForFetch();
    try testing.expectEqual(@as(usize, 1), gateway.refusals);
    try testing.expectEqual(@as(usize, 1), gateway.renewals);
}

test "a refused sign-in with no newer token stays refused after one request" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var gateway: FakeGateway = .{ .refused_bearer = member.bearer };
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer dashboard.deinit();

    dashboard.open(member);
    dashboard.waitForFetch();
    var snap = try dashboard.snapshot(testing.allocator);
    defer snap.deinit();
    try testing.expectEqual(Status{ .failed = .refused }, snap.status);
    try testing.expectEqual(@as(usize, 1), gateway.count);
    try testing.expectEqual(@as(usize, 1), gateway.renewals);
}

test "another sign-in never shows the previous one's numbers" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var gateway: FakeGateway = .{};
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer dashboard.deinit();
    dashboard.open(member);
    dashboard.waitForFetch();

    dashboard.close();
    dashboard.open(.{ .scope = .member, .bearer = "vca_other", .team = "team_1", .subject = "acct_2" });
    var other = try dashboard.snapshot(testing.allocator);
    defer other.deinit();
    try testing.expectEqual(@as(usize, 0), other.of(.today).models.len);
    try testing.expectEqualStrings("", other.label);
    dashboard.waitForFetch();

    dashboard.open(null);
    var none = try dashboard.snapshot(testing.allocator);
    defer none.deinit();
    try testing.expectEqual(Status{ .unavailable = .no_gateway_sign_in }, none.status);
    try testing.expectEqual(@as(usize, 0), none.of(.month).models.len);

    dashboard.open(.{ .scope = .member, .bearer = "vca_token", .team = null, .subject = "acct_1" });
    var no_team = try dashboard.snapshot(testing.allocator);
    defer no_team.deinit();
    try testing.expectEqual(Status{ .unavailable = .no_team }, no_team.status);

    dashboard.openUnavailable(.unsupported_provider);
    var elsewhere = try dashboard.snapshot(testing.allocator);
    defer elsewhere.deinit();
    try testing.expectEqual(Status{ .unavailable = .unsupported_provider }, elsewhere.status);
    try testing.expectEqual(@as(usize, 0), elsewhere.of(.month).models.len);
}

test "a clock corrected backward does not freeze /usage" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var gateway: FakeGateway = .{};
    const real = gateway.now_ms;
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer dashboard.deinit();

    // The clock ran a day ahead when this was fetched and stored.
    gateway.now_ms = real + std.time.ms_per_day;
    dashboard.open(api_key);
    dashboard.waitForFetch();
    dashboard.close();

    // Corrected: reopening fetches at once, and the result is shown and kept.
    gateway.now_ms = real;
    const before = gateway.count;
    dashboard.open(api_key);
    dashboard.waitForFetch();
    // Today plus the finished days, which were stored for tomorrow.
    try testing.expectEqual(@as(usize, 3), gateway.count - before);
    {
        var shown = try dashboard.snapshot(testing.allocator);
        defer shown.deinit();
        try testing.expectEqual(Status.ready, shown.status);
        try testing.expect(shown.of(.today).today_current);
        try testing.expectEqual(real, shown.of(.today).fetched_at_ms.?);
        try testing.expect(shown.of(.days_7).finished_current);
    }

    // The next refresh reads only today again.
    gateway.now_ms = real + 2 * std.time.ms_per_min;
    const again = gateway.count;
    try testing.expect(dashboard.refresh());
    dashboard.waitForFetch();
    try testing.expectEqual(@as(usize, 1), gateway.count - again);
}

test "an unreadable cache file keeps the finished days on screen and in the file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var gateway: FakeGateway = .{};
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer dashboard.deinit();

    dashboard.open(api_key);
    dashboard.waitForFetch();

    // Something else (garbage, or another fx version's schema) replaces the file.
    const identity = cache.identityOf(.api_key, api_key.subject, "");
    var name_buf: [128]u8 = undefined;
    const name = try std.mem.print(&name_buf, ".fx/{s}/{s}.json", .{ cache.dir_name, &identity });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = "{\"schema_version\":3}" });

    gateway.now_ms += 2 * std.time.ms_per_min;
    const before = gateway.count;
    try testing.expect(dashboard.refresh());
    dashboard.waitForFetch();
    // Only today is read; the finished days come from what the fetch was planned from.
    try testing.expectEqual(@as(usize, 1), gateway.count - before);
    {
        var shown = try dashboard.snapshot(testing.allocator);
        defer shown.deinit();
        try testing.expect(shown.of(.days_7).finished_current);
        try testing.expect(shown.of(.days_7).totals.total_cost > 40);
    }
    // The file has them again for every other fx process.
    var other = Dashboard.init(testing.allocator, gateway.host(home));
    defer other.deinit();
    other.open(api_key);
    var seen = try other.snapshot(testing.allocator);
    defer seen.deinit();
    try testing.expect(seen.of(.days_7).finished_current);
}

test "a cache that cannot be written still shows what was fetched" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    // `usage-cache` is a file, so nothing can be stored.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".fx/" ++ cache.dir_name, .data = "not a directory" });
    var gateway: FakeGateway = .{};
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer dashboard.deinit();

    dashboard.open(api_key);
    dashboard.waitForFetch();
    var shown = try dashboard.snapshot(testing.allocator);
    defer shown.deinit();
    try testing.expectEqual(Status.ready, shown.status);
    try testing.expect(shown.of(.today).today_current);
    try testing.expect(shown.of(.days_7).finished_current);
}

test "a dashboard never shows less than it had when the file goes back" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var gateway: FakeGateway = .{};
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer dashboard.deinit();
    dashboard.open(api_key);
    dashboard.waitForFetch();

    // A store that started over from an unreadable file left an older entry.
    const identity = cache.identityOf(.api_key, api_key.subject, "");
    const older = try cache.encode(testing.allocator, identity, .{
        .today = .{ .day = report.utcDay(gateway.now_ms), .at_ms = gateway.now_ms - std.time.ms_per_hour, .models = &.{} },
    });
    defer testing.allocator.free(older);
    var name_buf: [128]u8 = undefined;
    const name = try std.mem.print(&name_buf, ".fx/{s}/{s}.json", .{ cache.dir_name, &identity });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = older });

    var shown = try dashboard.snapshot(testing.allocator);
    defer shown.deinit();
    try testing.expectEqual(gateway.now_ms, shown.of(.today).fetched_at_ms.?);
    try testing.expect(shown.of(.days_7).finished_current);
}

test "a provider switch fetches the new sign-in at once, and r works for it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var gateway: FakeGateway = .{};
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer dashboard.deinit();
    dashboard.open(member);
    dashboard.waitForFetch();

    // Seconds later the provider changes and /usage opens again.
    dashboard.close();
    gateway.now_ms += 5 * std.time.ms_per_s;
    const chatgpt: Credential = .{ .scope = .codex, .bearer = "chatgpt_token", .team = null, .subject = "acct_9", .account_id = "acct_9", .label = "codex (ChatGPT)" };
    const before_switch = gateway.count;
    dashboard.open(chatgpt);
    dashboard.waitForFetch();
    try testing.expect(gateway.count > before_switch);
    var shown = try dashboard.snapshot(testing.allocator);
    defer shown.deinit();
    try testing.expectEqual(@as(?i64, gateway.now_ms), shown.codex_at_ms);

    // r fetches for it at once too.
    gateway.now_ms += 5 * std.time.ms_per_s;
    const before_r = gateway.count;
    try testing.expect(dashboard.refresh());
    dashboard.waitForFetch();
    try testing.expect(gateway.count > before_r);
}

test "a sign-in that arrives during another's fetch gets its fetch when that one ends" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var gateway: FakeGateway = .{};
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer dashboard.deinit();
    gateway.held.store(true, .release);
    dashboard.open(member);

    const chatgpt: Credential = .{ .scope = .codex, .bearer = "chatgpt_token", .team = null, .subject = "acct_9", .account_id = "acct_9", .label = "codex (ChatGPT)" };
    dashboard.close();
    dashboard.open(chatgpt);
    gateway.held.store(false, .release);
    dashboard.waitForFetch();
    var before = try dashboard.snapshot(testing.allocator);
    defer before.deinit();
    try testing.expect(before.codex_at_ms == null);

    // The next event-loop pass starts it, without waiting out any floor.
    dashboard.tick();
    dashboard.waitForFetch();
    var after = try dashboard.snapshot(testing.allocator);
    defer after.deinit();
    try testing.expectEqual(@as(?i64, gateway.now_ms), after.codex_at_ms);
    // Owed once: later passes wait for the 15-minute timer.
    const fetched = gateway.count;
    dashboard.tick();
    dashboard.waitForFetch();
    try testing.expectEqual(fetched, gateway.count);
}

test "an empty or relative home is no home, and a fetch still shows" {
    for ([_][]const u8{ "", "relative/home" }) |home| {
        var gateway: FakeGateway = .{};
        var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
        defer dashboard.deinit();
        dashboard.open(api_key);
        dashboard.waitForFetch();
        var shown = try dashboard.snapshot(testing.allocator);
        defer shown.deinit();
        try testing.expectEqual(@as(?i64, gateway.now_ms), shown.of(.today).fetched_at_ms);
    }
}

test "today's numbers show while 7d is slow, and a later month failure keeps today and 7d" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var gateway: FakeGateway = .{
        .slow_match = "start_date=2026-10-05",
        .slow_release = .init(false),
        .fail_match = "start_date=2026-10-01",
        .fail_status = 500,
    };
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer {
        gateway.slow_release.store(true, .release);
        dashboard.deinit();
    }

    dashboard.open(api_key);
    while (!gateway.slow_entered.load(.acquire)) std.atomic.spinLoopHint();

    {
        var while_slow = try dashboard.snapshot(testing.allocator);
        defer while_slow.deinit();
        try testing.expect(while_slow.status == .fetching);
        try testing.expect(while_slow.of(.today).today_current);
        try testing.expectApproxEqAbs(@as(f64, 2.5), while_slow.of(.today).totals.total_cost, 1e-9);
        try testing.expectEqual(@as(usize, 1), while_slow.of(.today).models.len);
    }

    gateway.slow_release.store(true, .release);
    dashboard.waitForFetch();

    var after_fail = try dashboard.snapshot(testing.allocator);
    defer after_fail.deinit();
    try testing.expectEqual(Status{ .failed = .server }, after_fail.status);
    try testing.expect(after_fail.of(.today).today_current);
    try testing.expectApproxEqAbs(@as(f64, 2.5), after_fail.of(.today).totals.total_cost, 1e-9);
    try testing.expect(after_fail.of(.days_7).finished_current);
    try testing.expect(!after_fail.of(.month).finished_current);
    try testing.expect(!after_fail.of(.month).today_current);
    try testing.expectEqual(@as(f64, 0), after_fail.of(.month).totals.total_cost);
    try testing.expectEqual(@as(usize, 0), after_fail.of(.month).models.len);
    try testing.expectApproxEqAbs(@as(f64, 43), after_fail.of(.days_7).totals.total_cost, 1e-9);
    try testing.expectEqual(@as(usize, 2), after_fail.of(.days_7).models.len);
}

test "only today arrived while 7d is held leaves 7d and month empty with no numbers" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var gateway: FakeGateway = .{
        .slow_match = "start_date=2026-10-05",
        .slow_release = .init(false),
    };
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer {
        gateway.slow_release.store(true, .release);
        dashboard.deinit();
    }

    dashboard.open(api_key);
    while (!gateway.slow_entered.load(.acquire)) std.atomic.spinLoopHint();

    var while_slow = try dashboard.snapshot(testing.allocator);
    defer while_slow.deinit();
    try testing.expect(while_slow.status == .fetching);
    try testing.expect(while_slow.of(.today).today_current);
    try testing.expectApproxEqAbs(@as(f64, 2.5), while_slow.of(.today).totals.total_cost, 1e-9);
    try testing.expect(while_slow.of(.days_7).empty());
    try testing.expectEqual(@as(f64, 0), while_slow.of(.days_7).totals.total_cost);
    try testing.expectEqual(@as(usize, 0), while_slow.of(.days_7).models.len);
    try testing.expect(while_slow.of(.month).empty());
    try testing.expectEqual(@as(f64, 0), while_slow.of(.month).totals.total_cost);
    try testing.expectEqual(@as(usize, 0), while_slow.of(.month).models.len);

    gateway.slow_release.store(true, .release);
    dashboard.waitForFetch();
}

test "a partial result stays in memory only and is not written to the cache file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var gateway: FakeGateway = .{
        .slow_match = "start_date=2026-10-05",
        .slow_release = .init(false),
        .fail_match = "start_date=2026-10-01",
        .fail_status = 500,
    };
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer {
        gateway.slow_release.store(true, .release);
        dashboard.deinit();
    }

    dashboard.open(api_key);
    while (!gateway.slow_entered.load(.acquire)) std.atomic.spinLoopHint();

    const identity = cache.identityOf(.api_key, api_key.subject, "");
    // While 7d is pending, today is in memory only: nothing is stored on disk yet.
    if (cache.read(testing.allocator, testing.io, tmp.dir, identity)) |*on_disk| {
        var owned = on_disk.*;
        owned.deinit();
        return error.UnexpectedPartialCacheWrite;
    }
    var fx_dir = try tmp.dir.openDir(testing.io, ".fx", .{});
    defer fx_dir.close(testing.io);
    if (cache.read(testing.allocator, testing.io, fx_dir, identity)) |*on_disk| {
        var owned = on_disk.*;
        owned.deinit();
        return error.UnexpectedPartialCacheWrite;
    }

    gateway.slow_release.store(true, .release);
    dashboard.waitForFetch();
    // Month failed: still no partial cache file written on disk.
    if (cache.read(testing.allocator, testing.io, fx_dir, identity)) |*on_disk| {
        var owned = on_disk.*;
        owned.deinit();
        return error.UnexpectedPartialCacheWrite;
    }
}

fn cachedDaysBody(path: []const u8) []const u8 {
    if (std.mem.find(u8, path, "start_date=2026-10-10") != null) {
        return "{\"results\":[{\"model\":\"provider/yday\",\"request_count\":1,\"total_cost\":1}]}";
    }
    if (std.mem.find(u8, path, "start_date=2026-10-04") != null) {
        return "{\"results\":[{\"model\":\"provider/week-cached\",\"request_count\":5,\"total_cost\":10}]}";
    }
    if (std.mem.find(u8, path, "start_date=2026-10-11") != null) {
        return "{\"results\":[{\"model\":\"provider/today\",\"request_count\":2,\"total_cost\":2.5}]}";
    }
    if (std.mem.find(u8, path, "start_date=2026-10-05") != null) {
        return "{\"results\":[{\"model\":\"provider/week-fresh\",\"request_count\":6,\"total_cost\":12.5}]}";
    }
    if (std.mem.find(u8, path, "start_date=2026-10-01") != null) {
        return "{\"results\":[{\"model\":\"provider/month-cached\",\"request_count\":15,\"total_cost\":30}]}";
    }
    return FakeGateway.window_body;
}

fn seedCachedDaysEntry(home: []const u8, day1_ms: i64) void {
    var seed_gw: FakeGateway = .{ .now_ms = day1_ms, .gateway_body_fn = cachedDaysBody };
    var seed = Dashboard.init(testing.allocator, seed_gw.host(home));
    defer seed.deinit();
    seed.open(api_key);
    seed.waitForFetch();
}

test "1874_U1: earlier UTC day cached 7d and month stay visible when today's partial arrives" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    const day_ms = std.time.ms_per_day;
    const day1_ms = 20736 * day_ms + 3 * std.time.ms_per_hour;
    const day2_ms = day1_ms + day_ms;

    seedCachedDaysEntry(home, day1_ms);

    var gateway: FakeGateway = .{
        .now_ms = day2_ms,
        .gateway_body_fn = cachedDaysBody,
        .slow_match = "start_date=2026-10-05",
        .slow_release = .init(false),
    };
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer {
        gateway.slow_release.store(true, .release);
        dashboard.deinit();
    }

    dashboard.open(api_key);
    while (!gateway.slow_entered.load(.acquire)) std.atomic.spinLoopHint();

    var snap = try dashboard.snapshot(testing.allocator);
    defer snap.deinit();
    try testing.expect(snap.status == .fetching);
    try testing.expect(snap.of(.today).today_current);
    try testing.expectApproxEqAbs(@as(f64, 2.5), snap.of(.today).totals.total_cost, 1e-9);
    try testing.expect(!snap.of(.days_7).empty());
    try testing.expect(!snap.of(.days_7).today_current);
    try testing.expect(!snap.of(.days_7).finished_current);
    try testing.expectApproxEqAbs(@as(f64, 10), snap.of(.days_7).totals.total_cost, 1e-9);
    try testing.expectEqualStrings("provider/week-cached", snap.of(.days_7).models[0].model);
    try testing.expect(!snap.of(.month).empty());
    try testing.expect(!snap.of(.month).today_current);
    try testing.expect(!snap.of(.month).finished_current);
    try testing.expectApproxEqAbs(@as(f64, 30), snap.of(.month).totals.total_cost, 1e-9);
    try testing.expectEqualStrings("provider/month-cached", snap.of(.month).models[0].model);

    gateway.slow_release.store(true, .release);
    dashboard.waitForFetch();
}

test "1874_U2: earlier UTC day cached 7d and month stay visible when 7d or month fails" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    const day_ms = std.time.ms_per_day;
    const day1_ms = 20736 * day_ms + 3 * std.time.ms_per_hour;
    const day2_ms = day1_ms + day_ms;

    seedCachedDaysEntry(home, day1_ms);

    {
        var fail_week_gw: FakeGateway = .{
            .now_ms = day2_ms,
            .gateway_body_fn = cachedDaysBody,
            .fail_match = "start_date=2026-10-05",
            .fail_status = 500,
        };
        var dashboard = Dashboard.init(testing.allocator, fail_week_gw.host(home));
        defer dashboard.deinit();
        dashboard.open(api_key);
        dashboard.waitForFetch();

        var snap = try dashboard.snapshot(testing.allocator);
        defer snap.deinit();
        try testing.expectEqual(Status{ .failed = .server }, snap.status);
        try testing.expectApproxEqAbs(@as(f64, 2.5), snap.of(.today).totals.total_cost, 1e-9);
        try testing.expectApproxEqAbs(@as(f64, 10), snap.of(.days_7).totals.total_cost, 1e-9);
        try testing.expectEqualStrings("provider/week-cached", snap.of(.days_7).models[0].model);
        try testing.expectApproxEqAbs(@as(f64, 30), snap.of(.month).totals.total_cost, 1e-9);
        try testing.expectEqualStrings("provider/month-cached", snap.of(.month).models[0].model);
    }

    {
        var fail_month_gw: FakeGateway = .{
            .now_ms = day2_ms,
            .gateway_body_fn = cachedDaysBody,
            .fail_match = "start_date=2026-10-01",
            .fail_status = 500,
        };
        var dashboard = Dashboard.init(testing.allocator, fail_month_gw.host(home));
        defer dashboard.deinit();
        dashboard.open(api_key);
        dashboard.waitForFetch();

        var snap = try dashboard.snapshot(testing.allocator);
        defer snap.deinit();
        try testing.expectEqual(Status{ .failed = .server }, snap.status);
        try testing.expect(snap.of(.days_7).finished_current);
        try testing.expectApproxEqAbs(@as(f64, 15), snap.of(.days_7).totals.total_cost, 1e-9);
        try testing.expect(!snap.of(.month).finished_current);
        try testing.expectApproxEqAbs(@as(f64, 30), snap.of(.month).totals.total_cost, 1e-9);
        try testing.expectEqualStrings("provider/month-cached", snap.of(.month).models[0].model);
    }
}

test "1874_U5: OOM in cache.own falls back to base with base availability" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    const day_ms = std.time.ms_per_day;
    const day1_ms = 20736 * day_ms + 3 * std.time.ms_per_hour;
    const day2_ms = day1_ms + day_ms;

    seedCachedDaysEntry(home, day1_ms);

    var gateway: FakeGateway = .{
        .now_ms = day2_ms,
        .gateway_body_fn = cachedDaysBody,
        .slow_match = "start_date=2026-10-05",
        .slow_release = .init(false),
    };
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer {
        gateway.slow_release.store(true, .release);
        dashboard.deinit();
    }

    dashboard.open(api_key);
    while (!gateway.slow_entered.load(.acquire)) std.atomic.spinLoopHint();

    const FailFirst = struct {
        backing: Allocator,
        alloc_calls: usize = 0,

        fn allocator(self: *@This()) Allocator {
            return .{ .ptr = self, .vtable = &.{
                .alloc = allocFn,
                .resize = resizeFn,
                .remap = remapFn,
                .free = freeFn,
            } };
        }

        fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const index = self.alloc_calls;
            self.alloc_calls += 1;
            if (index == 0) return null;
            return self.backing.rawAlloc(len, alignment, ret_addr);
        }

        fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.backing.rawResize(memory, alignment, new_len, ret_addr);
        }

        fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
        }

        fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.backing.rawFree(memory, alignment, ret_addr);
        }
    };

    var fail_first = FailFirst{ .backing = testing.allocator };
    var snap = try dashboard.snapshot(fail_first.allocator());
    defer snap.deinit();
    try testing.expect(snap.of(.today).empty());
    try testing.expectApproxEqAbs(@as(f64, 10), snap.of(.days_7).totals.total_cost, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 30), snap.of(.month).totals.total_cost, 1e-9);

    gateway.slow_release.store(true, .release);
    dashboard.waitForFetch();
}

test "1875_U1: uncached in-memory 7d from yesterday stays visible across UTC midnight when today arrives" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    const day_ms = std.time.ms_per_day;
    const day1_ms = 20736 * day_ms + 3 * std.time.ms_per_hour;
    const day2_ms = day1_ms + day_ms;

    // Day 1 with no disk cache: today and 7d succeed, month fails -> partial in memory only.
    var day1_gw: FakeGateway = .{
        .now_ms = day1_ms,
        .gateway_body_fn = cachedDaysBody,
        .fail_match = "start_date=2026-10-01",
        .fail_status = 500,
    };
    var dashboard = Dashboard.init(testing.allocator, day1_gw.host(home));
    defer dashboard.deinit();
    dashboard.open(api_key);
    dashboard.waitForFetch();

    {
        var day1_snap = try dashboard.snapshot(testing.allocator);
        defer day1_snap.deinit();
        try testing.expectEqual(Status{ .failed = .server }, day1_snap.status);
        try testing.expectApproxEqAbs(@as(f64, 11), day1_snap.of(.days_7).totals.total_cost, 1e-9);
        try testing.expect(day1_snap.of(.month).empty());
    }

    // Advance past UTC midnight to Day 2 in the same process; hold 7d after Day 2 today arrives.
    var day2_gw: FakeGateway = .{
        .now_ms = day2_ms,
        .gateway_body_fn = cachedDaysBody,
        .slow_match = "start_date=2026-10-05",
        .slow_release = .init(false),
    };
    dashboard.host = day2_gw.host(home);
    defer day2_gw.slow_release.store(true, .release);

    try testing.expect(dashboard.refresh());
    while (!day2_gw.slow_entered.load(.acquire)) std.atomic.spinLoopHint();

    var day2_snap = try dashboard.snapshot(testing.allocator);
    defer day2_snap.deinit();
    try testing.expect(day2_snap.status == .fetching);
    try testing.expect(day2_snap.of(.today).today_current);
    try testing.expectApproxEqAbs(@as(f64, 2.5), day2_snap.of(.today).totals.total_cost, 1e-9);
    try testing.expect(!day2_snap.of(.days_7).empty());
    try testing.expect(!day2_snap.of(.days_7).today_current);
    try testing.expect(!day2_snap.of(.days_7).finished_current);
    try testing.expectApproxEqAbs(@as(f64, 10), day2_snap.of(.days_7).totals.total_cost, 1e-9);
    try testing.expectEqualStrings("provider/week-cached", day2_snap.of(.days_7).models[0].model);
    try testing.expect(day2_snap.of(.month).empty());

    day2_gw.slow_release.store(true, .release);
    dashboard.waitForFetch();
}

test "1875_U2: Codex shows limits while profile waits, then profile while breakdown waits" {
    const codex_cred: Credential = .{ .scope = .codex, .bearer = "cgpt_tok", .team = null, .subject = "acct_1", .account_id = "acct_1" };

    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try testHome(&tmp);
        defer testing.allocator.free(home);
        var gateway: FakeGateway = .{
            .slow_match = codex.profile_path,
            .slow_release = .init(false),
        };
        var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
        defer {
            gateway.slow_release.store(true, .release);
            dashboard.deinit();
        }
        dashboard.open(codex_cred);
        while (!gateway.slow_entered.load(.acquire)) std.atomic.spinLoopHint();

        var snap = try dashboard.snapshot(testing.allocator);
        defer snap.deinit();
        try testing.expect(snap.status == .fetching);
        const u = snap.codex_usage orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings("plus", u.plan);
        try testing.expect(u.profile == null);
        try testing.expect(u.breakdown == null);

        gateway.slow_release.store(true, .release);
        dashboard.waitForFetch();
    }

    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try testHome(&tmp);
        defer testing.allocator.free(home);
        var gateway: FakeGateway = .{
            .slow_match = codex.breakdown_path,
            .slow_release = .init(false),
        };
        var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
        defer {
            gateway.slow_release.store(true, .release);
            dashboard.deinit();
        }
        dashboard.open(codex_cred);
        while (!gateway.slow_entered.load(.acquire)) std.atomic.spinLoopHint();

        var snap = try dashboard.snapshot(testing.allocator);
        defer snap.deinit();
        try testing.expect(snap.status == .fetching);
        const u = snap.codex_usage orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings("samdoe", u.profile.?.name.?);
        try testing.expect(u.breakdown == null);

        gateway.slow_release.store(true, .release);
        dashboard.waitForFetch();

        var final_snap = try dashboard.snapshot(testing.allocator);
        defer final_snap.deinit();
        try testing.expect(final_snap.status == .ready);
        try testing.expect(final_snap.codex_usage.?.breakdown != null);
    }
}

test "1875_U3: Grok shows billing while settings waits" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var gateway: FakeGateway = .{
        .slow_match = grok.settings_path,
        .slow_release = .init(false),
    };
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer {
        gateway.slow_release.store(true, .release);
        dashboard.deinit();
    }

    const grok_cred: Credential = .{ .scope = .grok, .bearer = "grok_tok", .team = null, .subject = "grok_1", .account_id = "grok_1" };
    dashboard.open(grok_cred);
    while (!gateway.slow_entered.load(.acquire)) std.atomic.spinLoopHint();

    {
        var snap = try dashboard.snapshot(testing.allocator);
        defer snap.deinit();
        try testing.expect(snap.status == .fetching);
        const u = snap.grok_usage orelse return error.TestUnexpectedResult;
        try testing.expectEqual(@as(?f64, 42.5), u.used_percent);
        try testing.expect(u.settings == null);
    }

    gateway.slow_release.store(true, .release);
    dashboard.waitForFetch();

    var final_snap = try dashboard.snapshot(testing.allocator);
    defer final_snap.deinit();
    try testing.expect(final_snap.status == .ready);
    try testing.expectEqualStrings("SuperGrok", final_snap.grok_usage.?.settings.?.plan.?);
}

test "1875_U4: first day of month skips month range request and marks month current when 7d arrives" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    // 2026-10-01 is UTC day 20727.
    const oct1_ms: i64 = 20727 * std.time.ms_per_day + 3 * std.time.ms_per_hour;
    try testing.expect(policy.plan(.member, null, oct1_ms).monthRange() == null);

    var gateway: FakeGateway = .{
        .now_ms = oct1_ms,
        .slow_match = "/ai-gateway/usage-report",
        .slow_release = .init(false),
    };
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer {
        gateway.slow_release.store(true, .release);
        dashboard.deinit();
    }

    dashboard.open(member);
    while (!gateway.slow_entered.load(.acquire)) std.atomic.spinLoopHint();

    {
        var snap = try dashboard.snapshot(testing.allocator);
        defer snap.deinit();
        try testing.expect(snap.status == .fetching);
        try testing.expect(snap.of(.days_7).finished_current);
        try testing.expect(snap.of(.month).finished_current);
        try testing.expect(snap.of(.month).today_current);
        try testing.expectApproxEqAbs(@as(f64, 40.5), snap.of(.month).totals.total_cost, 1e-9);
    }

    gateway.slow_release.store(true, .release);
    dashboard.waitForFetch();
    // Only today, 7d, and budget (no month report call).
    try testing.expectEqual(@as(usize, 3), gateway.count);
}

test "2026_U1: straddling Day 1 7d arriving after UTC midnight keeps days_7 available" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    const day_ms = std.time.ms_per_day;
    const day1_ms = 20736 * day_ms + (23 * 60 + 59) * std.time.ms_per_min;
    const day2_ms = 20737 * day_ms + 1_000;

    // Uncached Day 1 fetch starts at 23:59, crosses UTC midnight to Day 2 00:00:01
    // before 7d returns, and month fails.
    var gateway: FakeGateway = .{
        .now_ms = day1_ms,
        .gateway_body_fn = cachedDaysBody,
        .slow_match = "start_date=2026-10-04",
        .slow_release = .init(false),
        .fail_match = "start_date=2026-10-01",
        .fail_status = 500,
    };
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer {
        gateway.slow_release.store(true, .release);
        dashboard.deinit();
    }

    dashboard.open(api_key);
    while (!gateway.slow_entered.load(.acquire)) std.atomic.spinLoopHint();

    gateway.now_ms = day2_ms;
    gateway.slow_release.store(true, .release);
    dashboard.waitForFetch();

    var snap = try dashboard.snapshot(testing.allocator);
    defer snap.deinit();
    try testing.expectEqual(Status{ .failed = .server }, snap.status);
    try testing.expect(!snap.of(.days_7).empty());
    try testing.expectApproxEqAbs(@as(f64, 10), snap.of(.days_7).totals.total_cost, 1e-9);
    try testing.expectEqualStrings("provider/week-cached", snap.of(.days_7).models[0].model);
}

test "2026_U2: backward wall-clock jump keeps Day 1 7d when Day 2 7d arrives" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    const day_ms = std.time.ms_per_day;
    const day1_ms = 20736 * day_ms + 23 * std.time.ms_per_hour;
    const day2_ms = 20737 * day_ms + 1_000;

    // Day 1 with no disk cache: today + 7d succeed, month fails -> Day 1 7d in memory.
    var day1_gw: FakeGateway = .{
        .now_ms = day1_ms,
        .gateway_body_fn = cachedDaysBody,
        .fail_match = "start_date=2026-10-01",
        .fail_status = 500,
    };
    var dashboard = Dashboard.init(testing.allocator, day1_gw.host(home));
    defer dashboard.deinit();
    dashboard.open(api_key);
    dashboard.waitForFetch();

    // Advance to Day 2, hold Day 2 7d after Day 2 today arrives, then step clock back to Day 1.
    var day2_gw: FakeGateway = .{
        .now_ms = day2_ms,
        .gateway_body_fn = cachedDaysBody,
        .slow_match = "start_date=2026-10-05",
        .slow_release = .init(false),
        .fail_match = "start_date=2026-10-01",
        .fail_status = 500,
    };
    dashboard.host = day2_gw.host(home);
    defer day2_gw.slow_release.store(true, .release);

    try testing.expect(dashboard.refresh());
    while (!day2_gw.slow_entered.load(.acquire)) std.atomic.spinLoopHint();

    day2_gw.now_ms = day1_ms;
    day2_gw.slow_release.store(true, .release);
    dashboard.waitForFetch();

    var snap = try dashboard.snapshot(testing.allocator);
    defer snap.deinit();
    try testing.expectEqual(Status{ .failed = .server }, snap.status);
    try testing.expect(!snap.of(.days_7).empty());
    try testing.expectApproxEqAbs(@as(f64, 10), snap.of(.days_7).totals.total_cost, 1e-9);
    try testing.expectEqualStrings("provider/week-cached", snap.of(.days_7).models[0].model);

    // Future-day partial on a Day 1 partial with month available must also keep Day 1 month.
    var tmp2 = testing.tmpDir(.{});
    defer tmp2.cleanup();
    const home2 = try testHome(&tmp2);
    defer testing.allocator.free(home2);
    var day1_full_gw: FakeGateway = .{
        .now_ms = day1_ms,
        .gateway_body_fn = cachedDaysBody,
        .slow_match = "/ai-gateway/usage-report",
        .slow_release = .init(false),
    };
    var full_dash = Dashboard.init(testing.allocator, day1_full_gw.host(home2));
    defer {
        day1_full_gw.slow_release.store(true, .release);
        full_dash.deinit();
    }
    full_dash.open(member);
    while (!day1_full_gw.slow_entered.load(.acquire)) std.atomic.spinLoopHint();

    const session = blk: {
        full_dash.mutex.lockUncancelable(testing.io);
        defer full_dash.mutex.unlock(testing.io);
        break :blk full_dash.session.?;
    };
    var job = try Job.init(testing.allocator, session, policy.plan(.member, null, day2_ms), day2_ms);
    defer job.deinit(testing.allocator);
    const future_week = [_]report.ModelRow{.{ .model = "provider/week-future", .totals = .{ .request_count = 6, .total_cost = 12.5 } }};
    full_dash.publishPartial(&job, .{
        .finished = .{
            .day = report.utcDay(day2_ms),
            .at_ms = day2_ms,
            .days_7 = &future_week,
            .month = &.{},
        },
    }, .{ .days_7 = true, .month = false });

    var full_snap = try full_dash.snapshot(testing.allocator);
    defer full_snap.deinit();
    try testing.expect(!full_snap.of(.month).empty());
    try testing.expectApproxEqAbs(@as(f64, 31), full_snap.of(.month).totals.total_cost, 1e-9);
    try testing.expectEqualStrings("provider/month-cached", full_snap.of(.month).models[0].model);
}

test "2026_U3: straddling Day 1 7d does not overwrite Day 1 month on Day 2" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    const day_ms = std.time.ms_per_day;
    const day1_ms = 20736 * day_ms + (23 * 60 + 59) * std.time.ms_per_min;
    const day2_ms = 20737 * day_ms + 1_000;

    // Seed Day 1 7d + month in memory (self.partial) without disk cache.
    var gateway: FakeGateway = .{
        .now_ms = day1_ms,
        .gateway_body_fn = cachedDaysBody,
        .slow_match = "/ai-gateway/usage-report",
        .slow_release = .init(false),
    };
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer {
        gateway.slow_release.store(true, .release);
        dashboard.deinit();
    }

    dashboard.open(member);
    while (!gateway.slow_entered.load(.acquire)) std.atomic.spinLoopHint();

    // Straddling Day 1 fetch's 7d arrives on Day 2 with month failing.
    gateway.now_ms = day2_ms;
    const session = blk: {
        dashboard.mutex.lockUncancelable(testing.io);
        defer dashboard.mutex.unlock(testing.io);
        break :blk dashboard.session.?;
    };
    var job = try Job.init(testing.allocator, session, policy.plan(.member, null, day1_ms), day1_ms);
    defer job.deinit(testing.allocator);
    const week_models = [_]report.ModelRow{.{ .model = "provider/week-fresh", .totals = .{ .request_count = 6, .total_cost = 12.5 } }};
    dashboard.publishPartial(&job, .{
        .finished = .{
            .day = report.utcDay(day1_ms),
            .at_ms = day1_ms,
            .days_7 = &week_models,
            .month = &.{},
        },
    }, .{ .days_7 = true, .month = false });

    var snap = try dashboard.snapshot(testing.allocator);
    defer snap.deinit();
    try testing.expect(!snap.of(.month).empty());
    try testing.expectApproxEqAbs(@as(f64, 30), snap.of(.month).totals.total_cost, 1e-9);
    try testing.expectEqualStrings("provider/month-cached", snap.of(.month).models[0].model);

    gateway.slow_release.store(true, .release);
    dashboard.waitForFetch();
}

test "2065_U1: resolveSnapshotPartialLocked drops future-day finished month after backward clock jump with unwritable cache" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);

    // Block ~/.fx/usage-cache with a regular file so Day 2 lives only in self.entry.
    const dot_fx = try std.Io.Dir.path.join(testing.allocator, &.{ home, ".fx" });
    defer testing.allocator.free(dot_fx);
    try std.Io.Dir.cwd().createDirPath(testing.io, dot_fx);
    var dot_fx_dir = try std.Io.Dir.cwd().openDir(testing.io, dot_fx, .{});
    defer dot_fx_dir.close(testing.io);
    const blocker = try dot_fx_dir.createFile(testing.io, cache.dir_name, .{});
    blocker.close(testing.io);

    const day_ms = std.time.ms_per_day;
    const day1_ms = 20736 * day_ms + 23 * std.time.ms_per_hour;
    const day2_ms = 20737 * day_ms + 3 * std.time.ms_per_hour;

    var day2_gw: FakeGateway = .{
        .now_ms = day2_ms,
        .gateway_body_fn = cachedDaysBody,
    };
    var dashboard = Dashboard.init(testing.allocator, day2_gw.host(home));
    defer dashboard.deinit();
    dashboard.open(api_key);
    dashboard.waitForFetch();

    // Clock steps back to Day 1; Day 1 today + 7d succeed while month fails (500).
    var day1_gw: FakeGateway = .{
        .now_ms = day1_ms,
        .gateway_body_fn = cachedDaysBody,
        .fail_match = "start_date=2026-10-01",
        .fail_status = 500,
    };
    dashboard.host = day1_gw.host(home);
    try testing.expect(dashboard.refresh());
    dashboard.waitForFetch();

    var snap = try dashboard.snapshot(testing.allocator);
    defer snap.deinit();
    try testing.expectEqual(Status{ .failed = .server }, snap.status);
    try testing.expect(!snap.of(.days_7).empty());
    try testing.expectApproxEqAbs(@as(f64, 11), snap.of(.days_7).totals.total_cost, 1e-9);
    try testing.expectEqualStrings("provider/week-cached", snap.of(.days_7).models[0].model);
    try testing.expect(!snap.of(.month).finished_current);
    for (snap.of(.month).models) |row| {
        try testing.expect(!std.mem.eql(u8, row.model, "provider/month-cached"));
    }
}

test "2065_U2: publishPartial filters future-day incoming finished when base is null" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    const day_ms = std.time.ms_per_day;
    const day1_ms = 20736 * day_ms + 23 * std.time.ms_per_hour;
    const day2_ms = 20737 * day_ms + 1_000;

    var gateway: FakeGateway = .{
        .now_ms = day1_ms,
        .gateway_body_fn = cachedDaysBody,
        .slow_match = "start_date=2026-10-10",
        .slow_release = .init(false),
    };
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer {
        gateway.slow_release.store(true, .release);
        dashboard.deinit();
    }

    dashboard.open(api_key);
    while (!gateway.slow_entered.load(.acquire)) std.atomic.spinLoopHint();

    const session = blk: {
        dashboard.mutex.lockUncancelable(testing.io);
        defer dashboard.mutex.unlock(testing.io);
        break :blk dashboard.session.?;
    };
    var job = try Job.init(testing.allocator, session, policy.plan(.api_key, null, day2_ms), day2_ms);
    defer job.deinit(testing.allocator);
    const future_week = [_]report.ModelRow{.{ .model = "provider/week-future", .totals = .{ .request_count = 6, .total_cost = 12.5 } }};
    dashboard.publishPartial(&job, .{
        .finished = .{
            .day = report.utcDay(day2_ms),
            .at_ms = day2_ms,
            .days_7 = &future_week,
            .month = &.{},
        },
    }, .{ .days_7 = true, .month = false });

    {
        dashboard.mutex.lockUncancelable(testing.io);
        defer dashboard.mutex.unlock(testing.io);
        try testing.expect(dashboard.entry == null);
        try testing.expect(dashboard.partial != null);
        try testing.expect(dashboard.partial.?.owned.entry.finished == null);
        try testing.expect(!dashboard.partial.?.available.days_7);
    }

    var snap = try dashboard.snapshot(testing.allocator);
    defer snap.deinit();
    try testing.expect(snap.of(.days_7).empty());
}

test "2125_U1: reloadEntryLocked filters future-day disk cache when self.entry is null" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);

    const day_ms = std.time.ms_per_day;
    const day1_ms = 20736 * day_ms + 23 * std.time.ms_per_hour;
    const day2_ms = 20737 * day_ms + 3 * std.time.ms_per_hour;

    var day1_gw: FakeGateway = .{
        .now_ms = day1_ms,
        .status = 500,
    };
    var dashboard = Dashboard.init(testing.allocator, day1_gw.host(home));
    defer dashboard.deinit();
    // Open while no cache exists so self.entry starts null.
    dashboard.open(api_key);
    dashboard.waitForFetch();

    // Another fx process writes a Day 2 cache entry while its clock is ahead.
    const dot_fx = try std.Io.Dir.path.join(testing.allocator, &.{ home, ".fx" });
    defer testing.allocator.free(dot_fx);
    try std.Io.Dir.cwd().createDirPath(testing.io, dot_fx);
    var dot_fx_dir = try std.Io.Dir.cwd().openDir(testing.io, dot_fx, .{});
    defer dot_fx_dir.close(testing.io);
    const identity = cache.identityOf(.api_key, api_key.bearer, "");
    const future_week = [_]report.ModelRow{.{ .model = "provider/week-future", .totals = .{ .request_count = 4, .total_cost = 12.5 } }};
    const future_month = [_]report.ModelRow{.{ .model = "provider/month-future", .totals = .{ .request_count = 15, .total_cost = 50.0 } }};
    var stored = try cache.store(testing.allocator, testing.io, dot_fx_dir, identity, .{
        .finished = .{
            .day = report.utcDay(day2_ms),
            .at_ms = day2_ms,
            .days_7 = &future_week,
            .month = &future_month,
        },
    }, day2_ms, null);
    stored.deinit();

    // First reopen/snapshot while clock is Day 1 must drop the future Day 2 finished entry.
    var snap = try dashboard.snapshot(testing.allocator);
    defer snap.deinit();
    try testing.expect(snap.of(.days_7).empty());
    try testing.expect(snap.of(.month).empty());
    try testing.expect(!snap.of(.month).finished_current);
    for (snap.of(.month).models) |row| {
        try testing.expect(!std.mem.eql(u8, row.model, "provider/month-future"));
    }
}

test "2125_U2: reloadEntryLocked out-of-memory fallback never stores unfiltered future-day cache" {
    const base_alloc = testing_allocator.no_resize;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);

    const day_ms = std.time.ms_per_day;
    const day1_ms = 20736 * day_ms + 23 * std.time.ms_per_hour;
    const day2_ms = 20737 * day_ms + 3 * std.time.ms_per_hour;

    // Seed self.entry with Day 1 data (full Day 1 fetch succeeds so self.entry is populated).
    var day1_gw: FakeGateway = .{
        .now_ms = day1_ms,
        .gateway_body_fn = cachedDaysBody,
    };
    var dashboard = Dashboard.init(base_alloc, day1_gw.host(home));
    defer dashboard.deinit();
    dashboard.open(api_key);
    dashboard.waitForFetch();
    try testing.expect(dashboard.entry != null);

    // Overwrite the shared cache with a Day 2 entry containing a future month.
    const dot_fx = try std.Io.Dir.path.join(base_alloc, &.{ home, ".fx" });
    defer base_alloc.free(dot_fx);
    var dot_fx_dir = try std.Io.Dir.cwd().openDir(testing.io, dot_fx, .{});
    defer dot_fx_dir.close(testing.io);
    const identity = cache.identityOf(.api_key, api_key.bearer, "");
    const future_week = [_]report.ModelRow{.{ .model = "provider/week-future", .totals = .{ .request_count = 6, .total_cost = 22.5 } }};
    const future_month = [_]report.ModelRow{.{ .model = "provider/month-future", .totals = .{ .request_count = 15, .total_cost = 50.0 } }};
    var stored = try cache.store(base_alloc, testing.io, dot_fx_dir, identity, .{
        .finished = .{
            .day = report.utcDay(day2_ms),
            .at_ms = day2_ms,
            .days_7 = &future_week,
            .month = &future_month,
        },
    }, day2_ms, null);
    stored.deinit();

    // Count exact allocations made by readCache so FailingAllocator fails inside cache.own.
    var probe = std.testing.FailingAllocator.init(base_alloc, .{});
    dashboard.gpa = probe.allocator();
    if (dashboard.readCache(identity)) |p| {
        var owned = p;
        owned.deinit();
    }
    const read_allocs = probe.alloc_index;
    try testing.expect(read_allocs > 0);

    var failing = std.testing.FailingAllocator.init(base_alloc, .{ .fail_index = read_allocs });
    dashboard.gpa = failing.allocator();
    {
        dashboard.mutex.lockUncancelable(testing.io);
        defer dashboard.mutex.unlock(testing.io);
        dashboard.reloadEntryLocked();
    }
    dashboard.gpa = base_alloc;
    try testing.expect(failing.has_induced_failure);

    {
        dashboard.mutex.lockUncancelable(testing.io);
        defer dashboard.mutex.unlock(testing.io);
        const fin = dashboard.entry.?.entry.finished.?;
        try testing.expectEqual(report.utcDay(day1_ms), fin.day);
        for (fin.month) |row| {
            try testing.expect(!std.mem.eql(u8, row.model, "provider/month-future"));
        }
    }

    // Null-entry reload under OOM also keeps self.entry null rather than storing unfiltered disk data.
    var null_dash = Dashboard.init(base_alloc, day1_gw.host(home));
    defer null_dash.deinit();
    var null_day1_gw: FakeGateway = .{ .now_ms = day1_ms, .status = 500 };
    null_dash.host = null_day1_gw.host(home);
    null_dash.session = .{
        .identity = identity,
        .scope = .api_key,
        .bearer = try base_alloc.dupe(u8, api_key.bearer),
        .team = null,
        .label = try base_alloc.dupe(u8, "test"),
        .account_id = null,
    };
    var null_failing = std.testing.FailingAllocator.init(base_alloc, .{ .fail_index = read_allocs });
    null_dash.gpa = null_failing.allocator();
    {
        null_dash.mutex.lockUncancelable(testing.io);
        defer null_dash.mutex.unlock(testing.io);
        null_dash.reloadEntryLocked();
    }
    null_dash.gpa = base_alloc;
    try testing.expect(null_failing.has_induced_failure);
    try testing.expect(null_dash.entry == null);
}

test "2236_U1: view.buildParts drops future-day finished entry when unwritable cache and Day 1 today HTTP 500 leave Day 2 in self.entry" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);

    // Block ~/.fx/usage-cache with a regular file so Day 2 lives only in self.entry.
    const dot_fx = try std.Io.Dir.path.join(testing.allocator, &.{ home, ".fx" });
    defer testing.allocator.free(dot_fx);
    try std.Io.Dir.cwd().createDirPath(testing.io, dot_fx);
    var dot_fx_dir = try std.Io.Dir.cwd().openDir(testing.io, dot_fx, .{});
    defer dot_fx_dir.close(testing.io);
    const blocker = try dot_fx_dir.createFile(testing.io, cache.dir_name, .{});
    blocker.close(testing.io);

    const day_ms = std.time.ms_per_day;
    const day1_ms = 20736 * day_ms + 23 * std.time.ms_per_hour;
    const day2_ms = 20737 * day_ms + 3 * std.time.ms_per_hour;

    var day2_gw: FakeGateway = .{
        .now_ms = day2_ms,
        .gateway_body_fn = cachedDaysBody,
    };
    var dashboard = Dashboard.init(testing.allocator, day2_gw.host(home));
    defer dashboard.deinit();
    dashboard.open(api_key);
    dashboard.waitForFetch();

    // Clock moves back to Day 1 and today fails with HTTP 500 so reloadEntryLocked returns early with Day 2 in self.entry.
    var day1_gw: FakeGateway = .{
        .now_ms = day1_ms,
        .gateway_body_fn = cachedDaysBody,
        .fail_match = "start_date=2026-10-10",
        .fail_status = 500,
    };
    dashboard.host = day1_gw.host(home);
    try testing.expect(dashboard.refresh());
    dashboard.waitForFetch();

    var snap = try dashboard.snapshot(testing.allocator);
    defer snap.deinit();
    try testing.expectEqual(Status{ .failed = .server }, snap.status);
    try testing.expect(snap.of(.days_7).empty());
    try testing.expect(snap.of(.month).empty());
    try testing.expect(!snap.of(.month).finished_current);
    for (snap.of(.month).models) |row| {
        try testing.expect(!std.mem.eql(u8, row.model, "provider/month-cached"));
    }
}

// ---------------------------------------------------------------------------
// Token Pass tests (`tests/tla/usage/TokenPassUsage.tla`)

const base_pass_body = "{\"balance\":\"0\",\"token_pass\":{\"granted\":\"5\",\"remaining\":\"3.75\",\"resets_at\":\"2026-11-01T00:00:00.000Z\"," ++
    "\"window\":{\"limit\":\"1\",\"used\":\"0.25\",\"started_at\":\"2026-10-11T01:00:00.000Z\",\"resets_at\":\"2026-10-11T06:00:00.000Z\"}}}";

test "token pass usage: an AI Gateway fetch asks for the team's Token Pass first and shows its window" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var gateway: FakeGateway = .{ .credits_body = base_pass_body };
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer dashboard.deinit();

    // Nothing is asked before /usage opens (NoFetchBeforeOpen).
    try testing.expectEqual(@as(usize, 0), gateway.credits_count);
    dashboard.open(member);
    dashboard.waitForFetch();
    try testing.expectEqual(@as(usize, 1), gateway.credits_count);
    // An fx login names its team in the query, which the endpoint reads.
    try testing.expectEqualStrings("/coding-agent/v1/credits?teamId=team_1", gateway.lastCreditsPath());
    // The report and budget requests are as before.
    try testing.expectEqual(@as(usize, 4), gateway.count);

    var snap = try dashboard.snapshot(testing.allocator);
    defer snap.deinit();
    try testing.expect(snap.status == .ready);
    const shown = snap.token_pass.?;
    try testing.expectEqual(gateway.now_ms, shown.at_ms);
    const u = shown.usage.?;
    try testing.expectEqualStrings("3.75", u.remaining.?);
    try testing.expectEqual(@as(?u8, 25), u.window.?.usedPercent());
    try testing.expect(u.showsWindow());

    // An API key names its own team.
    var key_gateway: FakeGateway = .{ .credits_body = base_pass_body };
    var keyed = Dashboard.init(testing.allocator, key_gateway.host(home));
    defer keyed.deinit();
    keyed.open(api_key);
    keyed.waitForFetch();
    try testing.expectEqualStrings("/coding-agent/v1/credits", key_gateway.lastCreditsPath());
}

test "token pass usage: a team whose usage report is refused still sees its Token Pass" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    // AI Gateway's 403 for a team that cannot read usage reports.
    var gateway: FakeGateway = .{ .credits_body = base_pass_body, .status = 403 };
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer dashboard.deinit();

    dashboard.open(api_key);
    dashboard.waitForFetch();
    var snap = try dashboard.snapshot(testing.allocator);
    defer snap.deinit();
    try testing.expectEqual(Status{ .failed = .not_available }, snap.status);
    try testing.expectEqualStrings("5", snap.token_pass.?.usage.?.granted.?);
    // The refusal stopped the fetch at its first report request.
    try testing.expectEqual(@as(usize, 1), gateway.count);
}

test "token pass usage: a failed Token Pass request keeps the report and the last answer" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var gateway: FakeGateway = .{};
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer dashboard.deinit();

    // No answer yet, and the first request fails: the report still shows.
    gateway.credits_status = 503;
    dashboard.open(api_key);
    dashboard.waitForFetch();
    {
        var snap = try dashboard.snapshot(testing.allocator);
        defer snap.deinit();
        try testing.expect(snap.status == .ready);
        try testing.expect(snap.token_pass == null);
        try testing.expectApproxEqAbs(@as(f64, 2.5), snap.of(.today).totals.total_cost, 1e-9);
    }

    // An answer, then two failures of other kinds: the answer stays, with
    // the time of the fetch that got it, and the report never fails for it.
    gateway.credits_status = 200;
    gateway.credits_body = base_pass_body;
    try testing.expect(dashboard.refresh());
    dashboard.waitForFetch();
    const answered_at = gateway.now_ms;
    for ([_]struct { status: u16, body: []const u8 }{
        .{ .status = 500, .body = base_pass_body },
        .{ .status = 200, .body = "<html>proxy</html>" },
        .{ .status = 200, .body = "{\"token_pass\":\"active\"}" },
    }) |case| {
        gateway.now_ms += 5 * std.time.ms_per_min;
        gateway.credits_status = case.status;
        gateway.credits_body = case.body;
        try testing.expect(dashboard.refresh());
        dashboard.waitForFetch();
        var snap = try dashboard.snapshot(testing.allocator);
        defer snap.deinit();
        try testing.expect(snap.status == .ready);
        try testing.expectEqual(answered_at, snap.token_pass.?.at_ms);
        try testing.expectEqualStrings("3.75", snap.token_pass.?.usage.?.remaining.?);
    }

    // A team whose pass ended: the next answer says so.
    gateway.credits_status = 200;
    gateway.credits_body = "{\"token_pass\":null}";
    try testing.expect(dashboard.refresh());
    dashboard.waitForFetch();
    var snap = try dashboard.snapshot(testing.allocator);
    defer snap.deinit();
    try testing.expect(snap.token_pass.?.usage == null);
}

test "token pass usage: an answer never shows for another sign-in, and a sign-out drops it" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var gateway: FakeGateway = .{ .credits_body = base_pass_body };
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer dashboard.deinit();

    dashboard.open(member);
    dashboard.waitForFetch();
    {
        var snap = try dashboard.snapshot(testing.allocator);
        defer snap.deinit();
        try testing.expect(snap.token_pass != null);
    }

    // Another team's fetch is out when the sign-in changes back: its answer
    // is not shown for the new sign-in (StampOwnIdentity).
    const other_team: Credential = .{ .scope = .member, .bearer = "vca_token", .team = "team_2", .subject = "acct_1", .label = "team-two (fx login)" };
    gateway.held.store(true, .release);
    dashboard.open(other_team);
    {
        var snap = try dashboard.snapshot(testing.allocator);
        defer snap.deinit();
        try testing.expect(snap.token_pass == null);
    }
    dashboard.open(member);
    gateway.held.store(false, .release);
    dashboard.waitForFetch();
    {
        var snap = try dashboard.snapshot(testing.allocator);
        defer snap.deinit();
        try testing.expect(snap.token_pass == null);
    }
    try testing.expectEqualStrings("/coding-agent/v1/credits?teamId=team_2", gateway.lastCreditsPath());

    // The owed fetch of this sign-in answers for it.
    dashboard.tick();
    dashboard.waitForFetch();
    {
        var snap = try dashboard.snapshot(testing.allocator);
        defer snap.deinit();
        try testing.expect(snap.token_pass != null);
    }
    try testing.expectEqualStrings("/coding-agent/v1/credits?teamId=team_1", gateway.lastCreditsPath());

    dashboard.forget();
    var gone = try dashboard.snapshot(testing.allocator);
    defer gone.deinit();
    try testing.expect(gone.token_pass == null);
}

test "token pass usage: a cancel during the Token Pass request stops the fetch, which stores nothing" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var gateway: FakeGateway = .{ .held_until_cancel = true };
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer dashboard.deinit();

    dashboard.open(api_key);
    var stop = std.atomic.Value(bool).init(true);
    dashboard.waitForFetchUnless(&stop);
    try testing.expectEqual(@as(usize, 0), gateway.count);
    var snap = try dashboard.snapshot(testing.allocator);
    defer snap.deinit();
    try testing.expect(snap.token_pass == null);
    try testing.expect(snap.status != .fetching);
    try expectNothingStored(&tmp, &dashboard);
}

test "token pass usage: a login team that is not safe in a URL fails only the Token Pass part" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var gateway: FakeGateway = .{ .credits_body = base_pass_body };
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer dashboard.deinit();

    dashboard.open(.{ .scope = .member, .bearer = "vca_token", .team = "team 1&x=y", .subject = "acct_1" });
    dashboard.waitForFetch();
    try testing.expectEqual(@as(usize, 0), gateway.credits_count);
    var snap = try dashboard.snapshot(testing.allocator);
    defer snap.deinit();
    try testing.expect(snap.status == .ready);
    try testing.expect(snap.token_pass == null);
}

test "token pass usage: a ChatGPT, Grok or Google plan never asks AI Gateway for Token Pass" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    for ([_]Credential{
        .{ .scope = .codex, .bearer = "chatgpt_token", .team = null, .subject = "acct_9", .account_id = "acct_9" },
        .{ .scope = .grok, .bearer = "grok_token", .team = null, .subject = "user_7", .account_id = "user_7" },
        .{ .scope = .google, .bearer = "test", .team = null, .subject = "test" },
    }) |plan| {
        var gateway: FakeGateway = .{ .credits_body = base_pass_body };
        var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
        defer dashboard.deinit();
        dashboard.open(plan);
        dashboard.waitForFetch();
        try testing.expectEqual(@as(usize, 0), gateway.credits_count);
        var snap = try dashboard.snapshot(testing.allocator);
        defer snap.deinit();
        try testing.expect(snap.token_pass == null);
    }
}

test "token pass usage: an answer is kept in memory only, never in the usage cache file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var gateway: FakeGateway = .{ .credits_body = base_pass_body };
    var first = Dashboard.init(testing.allocator, gateway.host(home));
    defer first.deinit();
    first.open(api_key);
    first.waitForFetch();

    // A second process reads the shared cache at once, without the answer.
    var other_gateway: FakeGateway = .{ .now_ms = gateway.now_ms + 1000, .held = .init(true) };
    var other = Dashboard.init(testing.allocator, other_gateway.host(home));
    defer other.deinit();
    other.open(api_key);
    {
        var instant = try other.snapshot(testing.allocator);
        defer instant.deinit();
        try testing.expectApproxEqAbs(@as(f64, 2.5), instant.of(.today).totals.total_cost, 1e-9);
        try testing.expect(instant.token_pass == null);
    }
    other_gateway.held.store(false, .release);
    other.waitForFetch();
}

test "token pass usage: /credits 401 still reloads and retries once when /v1/report returns 403" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    var gateway: FakeGateway = .{
        .refused_bearer = member.bearer,
        .renewed_bearer = "vca_renewed",
        .fail_match = "/v1/report",
        .fail_status = 403,
        .credits_body = base_pass_body,
    };
    var dashboard = Dashboard.init(testing.allocator, gateway.host(home));
    defer dashboard.deinit();

    dashboard.open(member);
    dashboard.waitForFetch();
    var snap = try dashboard.snapshot(testing.allocator);
    defer snap.deinit();
    try testing.expectEqual(Status{ .failed = .not_available }, snap.status);
    try testing.expectEqual(@as(usize, 1), gateway.renewals);
    try testing.expectEqual(@as(usize, 2), gateway.credits_count);
    try testing.expectEqual(@as(usize, 1), gateway.count);
    try testing.expectEqualStrings("3.75", snap.token_pass.?.usage.?.remaining.?);
}
