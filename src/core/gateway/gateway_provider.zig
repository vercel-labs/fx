const std = @import("std");
const builtin = @import("builtin");
const credentials = @import("../auth/credentials.zig");
const oauth_transport = @import("../auth/oauth_transport.zig");
const secret = @import("../auth/secret.zig");
const model_capabilities = @import("../../libfx/model/model.zig").model_capabilities;
const model_provider = @import("../../libfx/model/model.zig").model_provider;
const debug_trace = @import("shared").debug_trace;
const io_mod = @import("shared").io;
const output_contracts = @import("../output/output_contracts.zig");
const model_catalog = @import("model_catalog.zig");
const model_catalog_metadata = @import("model_catalog_metadata.zig");
const token_pass_team = @import("token_pass_team.zig");

const Allocator = std.mem.Allocator;

pub const ResolveChatUrlFn = *const fn (?*anyopaque, []const u8) []const u8;

pub const ChatUrlProvider = struct {
    /// When set, context must remain valid until every in-flight `resolve` returns.
    context: ?*anyopaque = null,
    resolve_fn: ResolveChatUrlFn,

    pub fn resolve(self: ChatUrlProvider, fallback: []const u8) []const u8 {
        return self.resolve_fn(self.context, fallback);
    }
};

pub const CliModelCatalogInput = struct {
    access: credentials.CatalogAccess = .{ .public_only = .no_credential },
    endpoint: []const u8,
    cancel_flag: ?*std.atomic.Value(bool) = null,
};

pub const CliModelCatalogResult = union(enum) {
    loaded: struct {
        /// Owned model id strings; the caller frees them with `collections.freeStringList`.
        ids: std.ArrayList([]u8),
        /// Owned catalog entries behind `ids`, from a provider whose catalog carries model
        /// metadata; empty otherwise. The caller frees them with `model_catalog.freeModelCatalog`.
        entries: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty,
        provenance: model_catalog.Provenance,
        /// Owned text for one line on stderr, such as why part of the list is
        /// missing, or null. The caller frees it.
        notice: ?[]u8 = null,
    },
    failure: model_catalog.FailedOutcome,
};

pub const FetchCliModelCatalogFn = *const fn (
    ?*anyopaque,
    Allocator,
    CliModelCatalogInput,
) CliModelCatalogResult;

pub const CliModelCatalogProvider = struct {
    /// When set, context must remain valid until every in-flight `fetch` returns.
    context: ?*anyopaque = null,
    fetch_fn: FetchCliModelCatalogFn,

    pub fn fetch(
        self: CliModelCatalogProvider,
        alloc: Allocator,
        input: CliModelCatalogInput,
    ) CliModelCatalogResult {
        return self.fetch_fn(self.context, alloc, input);
    }
};

pub const CreditsLookupInput = struct {
    credential: ?[]const u8,
    credential_source: ?credentials.Source = null,
    tenant: ?[]const u8,
    /// Setting it ends an in-flight lookup early with an error snapshot.
    cancel_flag: ?*std.atomic.Value(bool) = null,
};

/// What a credits lookup answers. libfx hosts name it here, since the
/// output contracts it comes from are host code.
pub const CreditsSnapshot = output_contracts.CreditsSnapshot;

pub const FetchCreditsFn = *const fn (
    ?*anyopaque,
    Allocator,
    CreditsLookupInput,
) output_contracts.CreditsSnapshot;

pub const CreditsProvider = struct {
    /// When set, context must remain valid until every in-flight `fetch` returns.
    context: ?*anyopaque = null,
    fetch_fn: FetchCreditsFn,

    /// The returned snapshot owns its populated provider fields. The caller
    /// must call `CreditsSnapshot.deinit`.
    pub fn fetch(
        self: CreditsProvider,
        alloc: Allocator,
        input: CreditsLookupInput,
    ) output_contracts.CreditsSnapshot {
        return self.fetch_fn(self.context, alloc, input);
    }
};

fn fetchCreditsUnavailable(
    _: ?*anyopaque,
    alloc: Allocator,
    _: CreditsLookupInput,
) output_contracts.CreditsSnapshot {
    return .{
        .err_message = alloc.dupe(u8, "Credits are unavailable for the selected provider.") catch null,
    };
}

pub const unavailable_credits_provider = CreditsProvider{
    .fetch_fn = fetchCreditsUnavailable,
};

pub const Provider = struct {
    oauth_transport: oauth_transport.Provider,
    chat_url: ChatUrlProvider,
};

test "credits lookup dispatches through the injected provider" {
    const Fake = struct {
        calls: usize = 0,
        saw_expected_input: bool = false,

        fn fetch(
            raw: ?*anyopaque,
            alloc: Allocator,
            input: CreditsLookupInput,
        ) output_contracts.CreditsSnapshot {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            self.saw_expected_input =
                std.mem.eql(u8, input.credential orelse "", "credential") and
                std.mem.eql(u8, input.tenant orelse "", "tenant");
            return .{
                .balance = alloc.dupe(u8, "10") catch null,
            };
        }
    };

    var fake: Fake = .{};
    const provider = CreditsProvider{
        .context = &fake,
        .fetch_fn = Fake.fetch,
    };
    var snapshot = provider.fetch(std.testing.allocator, .{
        .credential = "credential",
        .tenant = "tenant",
    });
    defer snapshot.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expect(fake.saw_expected_input);
    try std.testing.expectEqualStrings("10", snapshot.balance.?);
}

const CapabilityResolverState = enum {
    idle,
    ready,
    failed,
};

pub const CapabilityResolver = struct {
    catalog: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty,
    state: CapabilityResolverState = .idle,
    last_attempt_ms: i64 = 0,
    requested_access: ?model_catalog.AccessMetadata = null,
    provider_id: ?model_provider.ProviderId = null,
    /// A load `resolveWithin` or `refreshWithin` started whose wait was
    /// cancelled, kept for the next call to wait on.
    pending_load: ?*CatalogLoad = null,
    /// Loads given up on before they connected. Each runs until its own
    /// deadline; a later load frees the ones that ended, and `deinit` waits
    /// for the rest.
    abandoned_loads: ?*CatalogLoad = null,
    /// Why the last refresh failed, until one loads.
    last_failure: ?model_catalog.FailureCategory = null,
    /// Counts each change of the catalog's owner: a load starts, is abandoned,
    /// or an adopted list replaces the catalog. It only grows, so a result
    /// from an older generation never installs.
    generation: u64 = 0,

    pub fn deinit(self: *CapabilityResolver, alloc: Allocator) void {
        if (self.pending_load) |load| load.discard(alloc);
        self.pending_load = null;
        while (self.abandoned_loads) |load| {
            self.abandoned_loads = load.next;
            load.discard(alloc);
        }
        model_catalog.freeModelCatalog(alloc, &self.catalog);
    }

    /// A copy of this resolver that a reader owns: it shares no memory with
    /// this one, so an adoption or refresh here leaves the copy as it was.
    /// A load in flight is not copied. The copy loads for itself if it is
    /// asked before anything loaded. Free it with `deinit`.
    pub fn snapshot(self: *const CapabilityResolver, alloc: Allocator) Allocator.Error!CapabilityResolver {
        return .{
            .catalog = try model_catalog.cloneModelCatalog(alloc, self.catalog.items),
            .state = self.state,
            .last_attempt_ms = self.last_attempt_ms,
            .requested_access = self.requested_access,
            .provider_id = self.provider_id,
            .last_failure = self.last_failure,
        };
    }

    /// Why the catalog is down, or null while it has entries or has not been
    /// asked yet.
    pub fn downFailure(self: *const CapabilityResolver) ?model_catalog.FailureCategory {
        if (self.state != .failed) return null;
        return self.last_failure orelse .runtime;
    }

    /// The owner must exclude capability readers during refresh. Borrowed
    /// catalog entries stay valid until the next exclusive refresh or adoption.
    pub fn refreshIfDue(
        self: *CapabilityResolver,
        alloc: Allocator,
        provider: model_catalog.Provider,
        input: model_catalog.FetchInput,
    ) model_capabilities.ResolveError!void {
        const now = model_catalog.clockMs();
        const requested = model_catalog.AccessMetadata.init(input.access);
        if (!self.loadDue(provider, requested, now)) return;
        self.leaveLoadForOtherAccess(provider, input.access);

        try self.adopt(alloc, provider, requested, now, model_catalog.fetchWithPublicFallback(provider, alloc, input));
    }

    /// Whether the catalog needs a load for `requested` access at `now`: it
    /// never loaded, its access changed, or its refresh interval passed.
    fn loadDue(
        self: *const CapabilityResolver,
        provider: model_catalog.Provider,
        requested: model_catalog.AccessMetadata,
        now: i64,
    ) bool {
        const expired = if (provider.refresh_interval_ms) |interval|
            now < self.last_attempt_ms or now - self.last_attempt_ms >= interval
        else
            false;
        return self.state == .idle or self.accessChanged(provider, requested) or expired;
    }

    fn accessChanged(
        self: *const CapabilityResolver,
        provider: model_catalog.Provider,
        requested: model_catalog.AccessMetadata,
    ) bool {
        return !std.meta.eql(self.provider_id, provider.provider_id) or
            self.requested_access == null or !std.meta.eql(self.requested_access.?, requested);
    }

    /// Whether the catalog loaded, or its load failed, for `provider` and
    /// `access`, so a request for them has its answer without a first load.
    pub fn holdsCatalogFor(self: *const CapabilityResolver, provider: model_catalog.Provider, access: credentials.CatalogAccess) bool {
        return self.state != .idle and !self.accessChanged(provider, .init(access));
    }

    /// Takes ownership of `result`, a fetch for `requested` access that
    /// started at `attempt_ms`.
    fn adopt(
        self: *CapabilityResolver,
        alloc: Allocator,
        provider: model_catalog.Provider,
        requested: model_catalog.AccessMetadata,
        attempt_ms: i64,
        result: model_catalog.FetchResult,
    ) model_capabilities.ResolveError!void {
        self.generation += 1;
        const access_changed = self.accessChanged(provider, requested);
        const loaded = switch (result) {
            .loaded => |loaded| loaded,
            .failed => |failed| {
                if (failed.failure.category == .cancellation) return error.Cancelled;
                self.last_attempt_ms = attempt_ms;
                self.requested_access = requested;
                self.provider_id = provider.provider_id;
                self.last_failure = failed.failure.category;
                if (access_changed) {
                    if (self.catalog.items.len > 0) debug_trace.logf("gateway", "dropping model catalog after access changed entries={d}", .{self.catalog.items.len});
                    model_catalog.freeModelCatalog(alloc, &self.catalog);
                    self.catalog = .empty;
                    publishTokenPassModels(provider, self.catalog.items);
                }
                if (self.catalog.items.len == 0) self.state = .failed;
                debug_trace.logf("gateway", "model catalog refresh failed category={t} retained={}", .{ failed.failure.category, self.state == .ready });
                return;
            },
        };
        model_catalog.freeModelCatalog(alloc, &self.catalog);
        self.catalog = loaded.catalog;
        publishTokenPassModels(provider, self.catalog.items);
        self.state = .ready;
        self.last_attempt_ms = attempt_ms;
        self.requested_access = requested;
        self.provider_id = provider.provider_id;
        self.last_failure = null;
    }

    /// `resolve` for a caller that must not wait out a first load that cannot
    /// reach the catalog. The load runs as `completeRefresh` describes; when it is
    /// given up on, the catalog counts as failed and `fallback` answers, as
    /// after any failed load.
    pub fn resolveWithin(
        self: *CapabilityResolver,
        alloc: Allocator,
        provider: model_catalog.Provider,
        input: model_catalog.FetchInput,
        model: []const u8,
        fallback: model_capabilities.Capabilities,
        wait_ms: i64,
    ) model_capabilities.ResolveError!model_capabilities.Capabilities {
        return self.resolveWithinLocked(alloc, null, provider, input, model, fallback, wait_ms);
    }

    /// Starts the load that `resolveWithin` or `refreshWithin` would run, on
    /// its own thread, and returns at once. Their next call waits on it, from
    /// its start, as `completeRefresh` describes. It starts nothing when the
    /// catalog needs no load, a load already runs, or the provider loads only
    /// on the caller's thread; the next call then loads as before.
    pub fn startLoad(
        self: *CapabilityResolver,
        alloc: Allocator,
        provider: model_catalog.Provider,
        input: model_catalog.FetchInput,
    ) void {
        if (comptime builtin.single_threaded) return;
        if (!provider.reports_connection or self.pending_load != null) return;
        if (!self.loadDue(provider, .init(input.access), model_catalog.clockMs())) return;
        self.generation += 1;
        const load = CatalogLoad.start(alloc, provider, input, self.generation) catch |err| {
            debug_trace.logf("gateway", "model catalog load not started early err={s}", .{@errorName(err)});
            return;
        };
        // Nothing runs a load whose thread could not start, so it is not left pending.
        if (load.spawn_failure != null) return load.discard(alloc);
        self.pending_load = load;
    }

    /// Whether the first load runs, from `startLoad` or a wait that was
    /// cancelled, and nothing has loaded yet.
    fn firstLoadRunning(self: *const CapabilityResolver) bool {
        return self.state == .idle and self.pending_load != null;
    }

    /// `refreshIfDue` for a caller that must not wait out a refresh that
    /// cannot reach the catalog. A due load runs as `completeRefresh` describes;
    /// one given up on fails as any failed refresh does, so the catalog
    /// already loaded for the same access stays in use until the next
    /// refresh is due.
    pub fn refreshWithin(
        self: *CapabilityResolver,
        alloc: Allocator,
        provider: model_catalog.Provider,
        input: model_catalog.FetchInput,
        wait_ms: i64,
    ) model_capabilities.ResolveError!void {
        return self.refreshWithinLocked(alloc, null, provider, input, wait_ms);
    }

    /// `refreshWithin` for a caller that holds no lock, or the catalog lock
    /// `lock`. The lock is held only to read and change the catalog. A load's
    /// wait runs with no lock held, so a request that waits for the network
    /// never holds up another request.
    pub fn refreshWithinLocked(
        self: *CapabilityResolver,
        alloc: Allocator,
        lock: ?*std.Io.Mutex,
        provider: model_catalog.Provider,
        input: model_catalog.FetchInput,
        wait_ms: i64,
    ) model_capabilities.ResolveError!void {
        if (comptime builtin.single_threaded) {
            lockOptional(lock);
            defer unlockOptional(lock);
            return self.refreshIfDue(alloc, provider, input);
        }
        var ticket = (try self.beginRefresh(alloc, lock, provider, input, wait_ms, true)) orelse return;
        return self.completeRefresh(alloc, lock, &ticket);
    }

    /// `resolveWithin` for a caller that holds no lock, or the catalog lock `lock`.
    pub fn resolveWithinLocked(
        self: *CapabilityResolver,
        alloc: Allocator,
        lock: ?*std.Io.Mutex,
        provider: model_catalog.Provider,
        input: model_catalog.FetchInput,
        model: []const u8,
        fallback: model_capabilities.Capabilities,
        wait_ms: i64,
    ) model_capabilities.ResolveError!model_capabilities.Capabilities {
        lockOptional(lock);
        const idle = self.state == .idle;
        unlockOptional(lock);
        if (idle) try self.refreshWithinLocked(alloc, lock, provider, input, wait_ms);
        lockOptional(lock);
        defer unlockOptional(lock);
        return self.resolveLoaded(model, fallback);
    }

    /// Starts the due refresh and does not wait for it. The caller holds the
    /// catalog lock. A request that answers from the catalog as it stands uses this:
    /// the load runs on its own thread, and a later request that needs it waits.
    pub fn startDueRefresh(
        self: *CapabilityResolver,
        alloc: Allocator,
        provider: model_catalog.Provider,
        input: model_catalog.FetchInput,
    ) model_capabilities.ResolveError!void {
        if (comptime builtin.single_threaded) return self.refreshIfDue(alloc, provider, input);
        var ticket = (try self.beginRefresh(alloc, null, provider, input, 0, false)) orelse return;
        self.forgetRefresh(&ticket);
    }

    /// One caller's share of a load: the load it joined or started, and how long to wait.
    pub const RefreshTicket = struct {
        load: ?*CatalogLoad,
        provider: model_catalog.Provider,
        requested: model_catalog.AccessMetadata,
        wait_ms: i64,
        cancel_flag: ?*std.atomic.Value(bool),
        /// "first load" or "refresh", read under the catalog lock when the ticket is made.
        kind: []const u8 = "refresh",
        /// The generation the ticket was made in. A result installs only while it is current.
        generation: u64 = 0,
        /// The caller's request, borrowed until `completeRefresh` returns. It is
        /// set only when no load object exists, so the caller runs the fetch itself.
        input: ?model_catalog.FetchInput = null,
        /// True for the request that made a load whose thread could not start: it
        /// runs the load's fetch, and the requests that join the load wait for it
        /// (`tests/tla/acp/AcpCatalogLoad.tla` AtMostOneFetch).
        runs_fetch: bool = false,
    };

    /// Starts the due refresh, or joins the first load in flight for the same
    /// provider and access, and returns the caller's ticket. Null when nothing is
    /// due, when a refresh is in flight and the list is loaded (the caller answers
    /// from the list it has), or when `run_inline` is false and the load's thread
    /// cannot start (nothing would run it). The caller holds `lock` only while this
    /// runs (null when it holds it already). A load whose thread cannot start is
    /// run by its requester in `completeRefresh`, on the requester's thread, with
    /// no lock held.
    pub fn beginRefresh(
        self: *CapabilityResolver,
        alloc: Allocator,
        lock: ?*std.Io.Mutex,
        provider: model_catalog.Provider,
        input: model_catalog.FetchInput,
        wait_ms: i64,
        run_inline: bool,
    ) model_capabilities.ResolveError!?RefreshTicket {
        lockOptional(lock);
        defer unlockOptional(lock);
        const requested = model_catalog.AccessMetadata.init(input.access);
        if (!self.loadDue(provider, requested, model_catalog.clockMs())) {
            if (self.pending_load == null or !self.pending_load.?.serves(provider, input.access)) return null;
        }
        self.leaveLoadForOtherAccess(provider, input.access);
        self.freeEndedAbandonedLoads(alloc);
        const kind: []const u8 = if (self.state == .idle) "first load" else "refresh";
        if (self.pending_load) |load| {
            // A refresh in flight answers at once a request that finds its own
            // key's list loaded. A load for a key whose list the catalog does not
            // hold, even while it holds another key's, is joined: that key's list
            // does not exist yet (`tests/tla/acp/AcpCatalogLoad.tla` NoEarlyCold).
            if (self.holdsCatalogFor(provider, input.access)) return null;
            load.waiters += 1;
            return .{ .load = load, .provider = provider, .requested = requested, .wait_ms = wait_ms, .cancel_flag = input.cancel_flag, .kind = kind, .generation = load.generation };
        }
        self.generation += 1;
        const started = CatalogLoad.start(alloc, provider, input, self.generation);
        const failure: ?anyerror = if (started) |made| made.spawn_failure else |err| err;
        if (failure) |err| {
            if (!run_inline) {
                if (started) |made| made.discard(alloc) else |_| {}
                return null;
            }
            debug_trace.logf("gateway", "model catalog {s} runs inline err={s}", .{ kind, @errorName(err) });
        }
        const load = started catch return .{ .load = null, .provider = provider, .requested = requested, .wait_ms = wait_ms, .cancel_flag = input.cancel_flag, .kind = kind, .generation = self.generation, .input = input };
        load.waiters = 1;
        self.pending_load = load;
        return .{ .load = load, .provider = provider, .requested = requested, .wait_ms = wait_ms, .cancel_flag = input.cancel_flag, .kind = kind, .generation = load.generation, .runs_fetch = load.thread == null };
    }

    /// Waits for the ticket's load with no lock held, then installs its result
    /// under `lock`, unless a newer generation has started since the ticket was
    /// made. A load whose thread could not start is run here, on the thread of
    /// the request that made it, as that request's own fetch; a request that
    /// joined it waits for that fetch. A cancelled wait leaves the load
    /// running for the next call, unless its provider does not report its
    /// connection and no other request waits on it: then the load is left
    /// (`tests/tla/acp/AcpCatalogLoad.tla` NoInheritedCancel).
    pub fn completeRefresh(
        self: *CapabilityResolver,
        alloc: Allocator,
        lock: ?*std.Io.Mutex,
        ticket: *RefreshTicket,
    ) model_capabilities.ResolveError!void {
        var left: LeftLoad = undefined;
        if (try self.completeTicket(alloc, lock, ticket, &left) == .done) return;
        defer left.deinit(alloc);
        // Another request's cancel ended the load this request waited on, so
        // it starts or joins a fresh load for its key, once; a fresh load that
        // ends the same way leaves the request with the catalog as it stands.
        var fresh = (try self.beginRefresh(alloc, lock, ticket.provider, left.input(ticket.cancel_flag), ticket.wait_ms, true)) orelse return;
        var again: LeftLoad = undefined;
        if (try self.completeTicket(alloc, lock, &fresh, &again) == .left) again.deinit(alloc);
    }

    /// How `completeTicket` ended: done, or it left a load that another
    /// request's cancel ended, with its own copy of that load's key in `left`.
    const Completion = enum { done, left };

    fn completeTicket(
        self: *CapabilityResolver,
        alloc: Allocator,
        lock: ?*std.Io.Mutex,
        ticket: *RefreshTicket,
        left: *LeftLoad,
    ) model_capabilities.ResolveError!Completion {
        const load = ticket.load orelse {
            const result = model_catalog.fetchWithPublicFallback(ticket.provider, alloc, ticket.input.?);
            lockOptional(lock);
            defer unlockOptional(lock);
            if (ticket.generation != self.generation) {
                discardFetchResult(alloc, result);
                return .done;
            }
            try self.adopt(alloc, ticket.provider, ticket.requested, model_catalog.clockMs(), result);
            return .done;
        };
        if (load.thread == null and ticket.runs_fetch) {
            load.fetch(alloc, ticket.cancel_flag orelse &load.cancel_requested);
            if (builtin.is_test) if (test_hold_after_inline_fetch) |hold| hold.waitUncancelable(io_mod.getIo());
        }
        var cancelled = false;
        var timed_out = false;
        if (!load.finished.load(.acquire)) debug_trace.logf("gateway", "model catalog {s} wait started", .{ticket.kind});
        while (!load.finished.load(.acquire)) {
            if (ticket.cancel_flag) |flag| if (flag.load(.seq_cst)) {
                cancelled = true;
                break;
            };
            const waited_ms = model_catalog.clockMs() - load.started_ms;
            if (ticket.provider.reports_connection and waited_ms >= ticket.wait_ms and !load.connected.load(.acquire)) {
                timed_out = true;
                load.cancel_requested.store(true, .seq_cst);
                break;
            }
            if (builtin.is_test) _ = test_load_waits_while_running.fetchAdd(1, .monotonic);
            waitLoadPoll(load);
        }
        lockOptional(lock);
        defer unlockOptional(lock);
        load.waiters -= 1;
        // A request whose own cancel ended the fetch it ran is cancelled too.
        if (!cancelled and !timed_out) if (ticket.cancel_flag) |flag| {
            if (flag.load(.seq_cst) and fetchEndedCancelled(load.result)) cancelled = true;
        };
        if (cancelled) {
            // A provider that does not report its connection, such as a host's
            // fetch, has its request aborted along with the cancelled turn, so the
            // load can only end cancelled. Its last waiter leaves it rather than
            // keep it for the next request, as when such a load ran on the
            // caller's thread.
            if (!ticket.provider.reports_connection and load.waiters == 0 and self.pending_load == load) self.abandonPendingLoad();
            return error.Cancelled;
        }
        if (timed_out) {
            if (load.generation != self.generation) return .done;
            const waited_ms = model_catalog.clockMs() - load.started_ms;
            self.abandonPendingLoad();
            debug_trace.logf("gateway", "model catalog {s} abandoned before it connected waited_ms={d}", .{ ticket.kind, waited_ms });
            try self.adopt(alloc, ticket.provider, ticket.requested, load.started_ms, failedTransport(ticket.requested));
            return .done;
        }
        // The fetch ended cancelled, but not by this request: another waiter's
        // cancel ended it, the starter's of a load whose thread did not start or
        // the turn that a host aborted its fetch with. Only a request that was
        // itself cancelled ends cancelled, so this one leaves the load and loads
        // its key again (`tests/tla/acp/AcpCatalogLoad.tla` NoInheritedCancel).
        // A load fx left itself has its cancel requested, and is not marked.
        if (load.cancelled_by_waiter or (!load.cancel_requested.load(.seq_cst) and fetchEndedCancelled(load.result))) {
            load.cancelled_by_waiter = true;
            if (self.pending_load == load) self.abandonPendingLoad();
            debug_trace.logf("gateway", "model catalog {s} left: another request's cancel ended it", .{ticket.kind});
            // With no memory to copy its key, the request answers from the
            // catalog as it stands, which is not a cancellation either.
            left.* = LeftLoad.copy(alloc, load.input) catch return .done;
            return .left;
        }
        if (load.generation != self.generation) return .done;
        self.pending_load = null;
        load.next = self.abandoned_loads;
        self.abandoned_loads = load;
        const result = load.takeResult(ticket.requested);
        try self.adopt(alloc, ticket.provider, ticket.requested, load.started_ms, result);
        return .done;
    }

    /// Gives up a ticket without waiting. The caller holds the catalog lock.
    fn forgetRefresh(self: *CapabilityResolver, ticket: *RefreshTicket) void {
        _ = self;
        if (ticket.load) |load| load.waiters -= 1;
    }

    /// Leaves a pending load started for another provider or access, such as
    /// by `startLoad`: it would answer for the wrong catalog. Every call that
    /// loads or adopts a catalog leaves it first, also for a provider that
    /// loads on the caller's thread.
    fn leaveLoadForOtherAccess(self: *CapabilityResolver, provider: model_catalog.Provider, access: credentials.CatalogAccess) void {
        const pending = self.pending_load orelse return;
        if (pending.serves(provider, access)) return;
        const kind: []const u8 = if (self.state == .idle) "first load" else "refresh";
        debug_trace.logf("gateway", "model catalog {s} left: started for another provider or access", .{kind});
        self.abandonPendingLoad();
    }

    /// Cancels the pending load and keeps it until it ends, unadopted.
    fn abandonPendingLoad(self: *CapabilityResolver) void {
        self.generation += 1;
        const load = self.pending_load orelse return;
        // A connected load runs to its own end: only one that has not connected is cancelled.
        if (!load.connected.load(.acquire)) load.cancel_requested.store(true, .seq_cst);
        self.pending_load = null;
        load.next = self.abandoned_loads;
        self.abandoned_loads = load;
    }

    /// Waits up to one load poll for `load` to finish. A cancelled task gets
    /// `Canceled` at once, so that case sleeps the poll as before instead of
    /// looping without a wait.
    fn waitLoadPoll(load: *CatalogLoad) void {
        const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromNanoseconds(@intCast(loadPollNs())), .clock = .awake } };
        load.done.waitTimeout(io_mod.getIo(), timeout) catch |err| {
            if (builtin.is_test and err == error.Canceled) test_load_wait_cancelled.set(io_mod.getIo());
            switch (err) {
                error.Timeout => {},
                error.Canceled => io_mod.sleep(loadPollNs()),
            }
        };
    }

    fn freeEndedAbandonedLoads(self: *CapabilityResolver, alloc: Allocator) void {
        var link = &self.abandoned_loads;
        while (link.*) |load| {
            if (load.finished.load(.acquire) and load.waiters == 0) {
                link.* = load.next;
                load.discard(alloc);
            } else {
                link = &load.next;
            }
        }
    }

    pub fn resolve(
        self: *CapabilityResolver,
        alloc: Allocator,
        provider: model_catalog.Provider,
        input: model_catalog.FetchInput,
        model: []const u8,
        fallback: model_capabilities.Capabilities,
    ) model_capabilities.ResolveError!model_capabilities.Capabilities {
        if (self.state == .idle) {
            try self.refreshIfDue(alloc, provider, input);
        }
        return self.resolveLoaded(model, fallback);
    }

    /// The lookup `resolve` does on a catalog it has, with no refresh.
    fn resolveLoaded(self: *CapabilityResolver, model: []const u8, fallback: model_capabilities.Capabilities) model_capabilities.Capabilities {
        if (self.state == .failed) {
            debug_trace.logf(
                "gateway",
                "model catalog lookup outcome=cache_failed model={s}",
                .{model},
            );
            return fallback;
        }
        for (self.catalog.items) |entry| {
            if (std.mem.eql(u8, entry.id, model)) {
                debug_trace.logf(
                    "gateway",
                    "model catalog lookup outcome=ready_hit model={s}",
                    .{model},
                );
                return model_capabilities.mergeCapabilities(
                    fallback,
                    model_catalog_metadata.fromCatalogEntry(entry),
                );
            }
        }
        debug_trace.logf(
            "gateway",
            "model catalog lookup outcome=missing_entry model={s}",
            .{model},
        );
        return fallback;
    }

    pub fn available(
        self: *const CapabilityResolver,
        model: []const u8,
        fallback: model_capabilities.Capabilities,
    ) model_capabilities.Capabilities {
        if (self.state == .ready) {
            for (self.catalog.items) |entry| {
                if (std.mem.eql(u8, entry.id, model)) {
                    return model_capabilities.mergeCapabilities(
                        fallback,
                        model_catalog_metadata.fromCatalogEntry(entry),
                    );
                }
            }
        }
        return fallback;
    }

    pub fn catalogEntries(self: *const CapabilityResolver) ?[]const model_catalog.ModelCatalogEntry {
        if (self.state != .ready) return null;
        return self.catalog.items;
    }

    pub fn adoptOwnedCatalog(
        self: *CapabilityResolver,
        alloc: Allocator,
        provider: model_catalog.Provider,
        access: credentials.CatalogAccess,
        owned_catalog: *std.ArrayList(model_catalog.ModelCatalogEntry),
    ) void {
        // The adopted list replaces the catalog whole, so a load in flight is
        // stale even for the same key: it is left, unadopted.
        self.abandonPendingLoad();
        model_catalog.freeModelCatalog(alloc, &self.catalog);
        self.catalog = owned_catalog.*;
        owned_catalog.* = .empty;
        publishTokenPassModels(provider, self.catalog.items);
        self.state = .ready;
        self.last_attempt_ms = model_catalog.clockMs();
        self.requested_access = .init(access);
        self.provider_id = provider.provider_id;
    }
};

/// Hands an AI Gateway catalog's Token Pass marks to `token_pass_team`, for
/// `fx ask` and ACP, which resolve models through this catalog. Another
/// provider's catalog says nothing about the AI Gateway team.
fn publishTokenPassModels(provider: model_catalog.Provider, entries: []const model_catalog.ModelCatalogEntry) void {
    if (provider.provider_id != .gateway) return;
    token_pass_team.publishCatalog(entries);
}

fn lockOptional(lock: ?*std.Io.Mutex) void {
    if (lock) |mutex| mutex.lockUncancelable(io_mod.getIo());
}

fn unlockOptional(lock: ?*std.Io.Mutex) void {
    if (lock) |mutex| mutex.unlock(io_mod.getIo());
}

/// A load that did not produce a catalog: the request sees a transport failure.
fn failedTransport(requested: model_catalog.AccessMetadata) model_catalog.FetchResult {
    return .{ .failed = .{
        .access = requested,
        .anonymous_fallback_used = false,
        .failure = .{ .category = .transport },
    } };
}

/// How long a request waits for a model catalog load to connect, for
/// `CapabilityResolver.resolveWithin` and `refreshWithin`. A healthy network
/// connects well within this, and a connected load is waited for until it
/// ends. On a dead network the load would hold the request until its DNS
/// lookup or connect timed out, 20 to 30 seconds, before the request could
/// go on.
pub const catalog_connect_wait_ms: i64 = 2_000;

/// How often `CapabilityResolver.completeRefresh` checks its cancel flag and connect
/// wait while a load runs.
const load_poll_ns = 2 * std.time.ns_per_ms;
var test_load_poll_ns: ?u64 = null;
/// Makes `CatalogLoad.start` fail as a thread that cannot start does (tests only).
pub var test_load_spawn_fails: bool = false;
/// Test seam: a request that ran the fetch of a load whose thread could not
/// start waits on this event before it reads the load's end, so a test can let
/// the load's other waiters read it first.
pub var test_hold_after_inline_fetch: ?*std.Io.Event = null;
/// Makes `CatalogLoad.start` fail as an allocation does (tests only).
var test_load_start_fails: bool = false;
/// Waits `CapabilityResolver.completeRefresh` began while its load still ran.
var test_load_waits_while_running: std.atomic.Value(u32) = .init(0);
/// Set when a wait in `CapabilityResolver.waitLoadPoll` returned `Canceled`.
var test_load_wait_cancelled: std.Io.Event = .unset;
/// How long a test waits for `CapabilityResolver.completeRefresh` to wait, or for
/// its wait to be cancelled, before it fails.
const test_load_wait_limit_ms: i64 = 3_000;
/// How long a `GatedCatalog` fetch waits for its release before it fails.
/// Longer than every test wait, so the test's own check fails first; it only
/// keeps a catalog that is never released from hanging the thread that joins
/// its load.
const gated_catalog_hold_limit_ms: i64 = 2 * test_load_wait_limit_ms;

/// Waits until `load` ended, for at most `test_load_wait_limit_ms`. Returns
/// whether it ended.
fn loadEndedForTest(load: *CatalogLoad) bool {
    const limit: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(test_load_wait_limit_ms), .clock = .awake } };
    // A plain test thread is never cancelled, and a timeout leaves the
    // caller's check to fail.
    load.done.waitTimeout(io_mod.getIo(), limit) catch {};
    return load.finished.load(.acquire);
}

/// Yields until `CapabilityResolver.completeRefresh` began a wait, for at most
/// `test_load_wait_limit_ms`. Returns whether it began one.
fn loadWaitBeganForTest() bool {
    const zio = io_mod.getIo();
    const started = std.Io.Clock.Timestamp.now(zio, .awake);
    while (test_load_waits_while_running.load(.monotonic) == 0) {
        if (started.durationTo(std.Io.Clock.Timestamp.now(zio, .awake)).raw.toMilliseconds() >= test_load_wait_limit_ms) return false;
        // A failed yield only checks the count once more.
        std.Thread.yield() catch {};
    }
    return true;
}

fn loadPollNs() u64 {
    if (builtin.is_test) {
        if (test_load_poll_ns) |ns| return ns;
    }
    return load_poll_ns;
}

/// Frees the catalog a fetch loaded when its result is not installed.
fn discardFetchResult(alloc: Allocator, result: model_catalog.FetchResult) void {
    switch (result) {
        .loaded => |loaded| {
            var catalog = loaded.catalog;
            debug_trace.logf("gateway", "model catalog load discarded entries={d}", .{catalog.items.len});
            model_catalog.freeModelCatalog(alloc, &catalog);
        },
        .failed => {},
    }
}

/// A catalog load on a thread of its own. It owns copies of the access and
/// endpoint, because the caller's credential can be replaced while the load
/// runs, and its own cancel and connection flags.
const CatalogLoad = struct {
    provider: model_catalog.Provider,
    input: model_catalog.FetchInput,
    started_ms: i64,
    /// The catalog generation the load starts in: it installs only while current.
    generation: u64,
    cancel_requested: std.atomic.Value(bool) = .init(false),
    /// Set by the provider once the load's request has a connection.
    connected: std.atomic.Value(bool) = .init(false),
    finished: std.atomic.Value(bool) = .init(false),
    /// Set after `finished`, to wake `CapabilityResolver.completeRefresh`.
    done: std.Io.Event = .unset,
    /// Set before `finished`; owns any loaded catalog.
    result: model_catalog.FetchResult = undefined,
    /// Null when the thread could not start: the requester runs the fetch itself.
    thread: ?std.Thread = null,
    spawn_failure: ?anyerror = null,
    /// The next load in `CapabilityResolver.abandoned_loads`.
    next: ?*CatalogLoad = null,
    /// Callers waiting on this load, counted under the catalog lock. A load is
    /// not freed while one waits.
    waiters: u32 = 0,
    /// Set under the catalog lock by the first waiter that finds the fetch
    /// ended by another request's cancel, so every waiter leaves it.
    cancelled_by_waiter: bool = false,

    /// Makes a load for `input` and starts its thread. A thread that cannot start
    /// leaves the load unstarted, with `spawn_failure` set; only a failed
    /// allocation is an error.
    fn start(alloc: Allocator, provider: model_catalog.Provider, input: model_catalog.FetchInput, generation: u64) !*CatalogLoad {
        if (builtin.is_test and test_load_start_fails) return error.OutOfMemory;
        const load = try alloc.create(CatalogLoad);
        errdefer alloc.destroy(load);
        const endpoint = try alloc.dupe(u8, input.endpoint);
        errdefer alloc.free(endpoint);
        const access = try dupeCatalogAccess(alloc, input.access);
        errdefer freeCatalogAccess(alloc, access);
        load.* = .{
            .provider = provider,
            .input = .{
                .access = access,
                .endpoint = endpoint,
                .cancel_flag = &load.cancel_requested,
                .view = input.view,
                .connected = &load.connected,
            },
            .started_ms = model_catalog.clockMs(),
            .generation = generation,
        };
        if (builtin.is_test and test_load_spawn_fails) {
            load.spawn_failure = error.SystemResources;
            return load;
        }
        load.thread = std.Thread.spawn(.{}, run, .{ load, alloc }) catch |err| {
            load.spawn_failure = err;
            return load;
        };
        return load;
    }

    fn run(self: *CatalogLoad, alloc: Allocator) void {
        self.fetch(alloc, self.input.cancel_flag);
    }

    /// Runs the fetch on the calling thread and publishes its result. A run by
    /// the requester takes the requester's cancel flag, so a cancel reaches it.
    fn fetch(self: *CatalogLoad, alloc: Allocator, cancel_flag: ?*std.atomic.Value(bool)) void {
        var input = self.input;
        input.cancel_flag = cancel_flag;
        self.result = model_catalog.fetchWithPublicFallback(self.provider, alloc, input);
        self.finished.store(true, .release);
        // Safe: the waiter frees the load only after joining this thread.
        self.done.set(io_mod.getIo());
    }

    fn serves(self: *const CatalogLoad, provider: model_catalog.Provider, access: credentials.CatalogAccess) bool {
        return std.meta.eql(self.provider.provider_id, provider.provider_id) and
            std.meta.eql(model_catalog.AccessMetadata.init(self.input.access), model_catalog.AccessMetadata.init(access));
    }

    /// Cancels the load, waits for it, and frees it with anything it loaded.
    fn discard(self: *CatalogLoad, alloc: Allocator) void {
        self.cancel_requested.store(true, .seq_cst);
        if (self.thread) |thread| thread.join();
        if (self.finished.load(.acquire)) discardFetchResult(alloc, self.result);
        self.destroy(alloc);
    }

    /// Moves the result out once the load has finished. The load keeps a
    /// transport failure in its place, so freeing it frees nothing twice.
    fn takeResult(self: *CatalogLoad, requested: model_catalog.AccessMetadata) model_catalog.FetchResult {
        const result = self.result;
        self.result = failedTransport(requested);
        return result;
    }

    fn destroy(self: *CatalogLoad, alloc: Allocator) void {
        freeCatalogAccess(alloc, self.input.access);
        alloc.free(self.input.endpoint);
        alloc.destroy(self);
    }
};

/// Whether a fetch ended cancelled.
fn fetchEndedCancelled(result: model_catalog.FetchResult) bool {
    return switch (result) {
        .failed => |failed| failed.failure.category == .cancellation,
        else => false,
    };
}

/// A request's own copy of the key of a load it left, so it can load that key
/// again after the load is freed.
const LeftLoad = struct {
    access: credentials.CatalogAccess,
    endpoint: []u8,
    view: @FieldType(model_catalog.FetchInput, "view"),

    fn copy(alloc: Allocator, of: model_catalog.FetchInput) Allocator.Error!LeftLoad {
        const endpoint = try alloc.dupe(u8, of.endpoint);
        errdefer alloc.free(endpoint);
        return .{ .access = try dupeCatalogAccess(alloc, of.access), .endpoint = endpoint, .view = of.view };
    }

    fn input(self: *const LeftLoad, cancel_flag: ?*std.atomic.Value(bool)) model_catalog.FetchInput {
        return .{ .access = self.access, .endpoint = self.endpoint, .cancel_flag = cancel_flag, .view = self.view };
    }

    fn deinit(self: *LeftLoad, alloc: Allocator) void {
        freeCatalogAccess(alloc, self.access);
        alloc.free(self.endpoint);
    }
};

/// Returns `access` with its credential, team, and account copied; free it
/// with `freeCatalogAccess`.
fn dupeCatalogAccess(alloc: Allocator, access: credentials.CatalogAccess) Allocator.Error!credentials.CatalogAccess {
    var owned = switch (access) {
        .public_only, .host_managed => return access,
        .authenticated => |borrowed| borrowed,
    };
    const credential = try alloc.dupe(u8, owned.credential);
    errdefer secret.zeroAndFree(alloc, credential);
    const team_context = if (owned.team_context) |team| try alloc.dupe(u8, team) else null;
    errdefer if (team_context) |team| alloc.free(team);
    const account_id = if (owned.account_id) |account| try alloc.dupe(u8, account) else null;
    owned.credential = credential;
    owned.team_context = team_context;
    owned.account_id = account_id;
    return .{ .authenticated = owned };
}

fn freeCatalogAccess(alloc: Allocator, access: credentials.CatalogAccess) void {
    switch (access) {
        .public_only, .host_managed => {},
        .authenticated => |owned| {
            secret.zeroAndFree(alloc, @constCast(owned.credential));
            if (owned.team_context) |team| alloc.free(team);
            if (owned.account_id) |account| alloc.free(account);
        },
    }
}

inline fn failCapabilities(err: anytype) @TypeOf(err)!model_capabilities.Capabilities {
    return @errorCast(failCapabilitiesDynamic(err));
}

noinline fn failCapabilitiesDynamic(err: anyerror) anyerror!model_capabilities.Capabilities {
    return err;
}

test "capability failure writer preserves exact error type and identity" {
    const failure = failCapabilities(error.Cancelled);
    try std.testing.expect(
        @TypeOf(failure) == error{Cancelled}!model_capabilities.Capabilities,
    );
    try std.testing.expectError(error.Cancelled, failure);
}

const FakeCatalog = struct {
    outcome: enum {
        cancelled,
        unavailable,
        authenticated_rejected_then_ready,
        ready,
    },
    calls: usize = 0,
    saw_authenticated_access: bool = false,
    saw_public_retry: bool = false,

    fn fetch(
        raw: ?*anyopaque,
        alloc: Allocator,
        input: model_catalog.FetchInput,
    ) Allocator.Error!model_catalog.ProviderResult {
        const self: *FakeCatalog = @ptrCast(@alignCast(raw.?));
        self.calls += 1;
        if (self.outcome == .authenticated_rejected_then_ready) {
            if (self.calls == 1) {
                self.saw_authenticated_access =
                    std.mem.eql(u8, input.access.authorizationCredential() orelse "", "test-key") and
                    std.mem.eql(u8, input.access.teamContext() orelse "", "team_123");
                return .{ .failure = .{ .category = .authentication, .http_status = .unauthorized } };
            }
            self.saw_public_retry =
                input.access.authorizationCredential() == null and
                input.access.teamContext() == null and
                input.access.publicOnlyReason() == .authenticated_credential_rejected;
            self.outcome = .ready;
        }
        switch (self.outcome) {
            .cancelled => return .{ .failure = .{ .category = .cancellation } },
            .unavailable => return .{ .failure = .{ .category = .transport } },
            .authenticated_rejected_then_ready => unreachable,
            .ready => {
                var entries: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
                errdefer model_catalog.freeModelCatalog(alloc, &entries);
                const id = try alloc.dupe(u8, "provider/model");
                errdefer alloc.free(id);
                const model_type = try alloc.dupe(u8, "language");
                errdefer alloc.free(model_type);
                const entry = model_catalog.ModelCatalogEntry{
                    .id = id,
                    .model_type = model_type,
                    .has_vision = true,
                    .has_file_input = true,
                    .context_window = 256_000,
                    .max_tokens = 32_000,
                };
                try entries.append(alloc, entry);
                return .{ .catalog = entries };
            },
        }
    }

    fn provider(self: *FakeCatalog) model_catalog.Provider {
        return .{
            .context = self,
            .fetch_fn = fetch,
        };
    }
};

fn testCatalogOf(alloc: Allocator, ids: []const []const u8) !std.ArrayList(model_catalog.ModelCatalogEntry) {
    var entries: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
    errdefer model_catalog.freeModelCatalog(alloc, &entries);
    for (ids) |id| {
        const owned_id = try alloc.dupe(u8, id);
        errdefer alloc.free(owned_id);
        const model_type = try alloc.dupe(u8, "language");
        errdefer alloc.free(model_type);
        try entries.append(alloc, .{ .id = owned_id, .model_type = model_type, .has_vision = true, .context_window = 1000 });
    }
    return entries;
}

test "a snapshot of the capability resolver keeps its catalog when the resolver adopts another" {
    const alloc = std.testing.allocator;
    var fake = FakeCatalog{ .outcome = .ready };
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);
    var first = try testCatalogOf(alloc, &.{ "provider/old", "provider/other" });
    resolver.adoptOwnedCatalog(alloc, fake.provider(), .host_managed, &first);

    var copy = try resolver.snapshot(alloc);
    defer copy.deinit(alloc);
    // A switch of the provider adopts another catalog and frees the old entries.
    var second = try testCatalogOf(alloc, &.{"provider/new"});
    resolver.adoptOwnedCatalog(alloc, fake.provider(), .host_managed, &second);
    try std.testing.expectEqual(@as(usize, 1), resolver.catalogEntries().?.len);

    // The copy has what the resolver held when it was taken, in memory of its own.
    const entries = copy.catalogEntries().?;
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("provider/old", entries[0].id);
    try std.testing.expectEqualStrings("provider/other", entries[1].id);
    try std.testing.expect(copy.available("provider/old", .{}).supports_vision);
    try std.testing.expect(!copy.available("provider/new", .{}).supports_vision);
    try std.testing.expect(copy.downFailure() == null);
    // A snapshot of a resolver that never loaded has nothing, and is as idle as the resolver.
    var idle: CapabilityResolver = .{};
    var idle_copy = try idle.snapshot(alloc);
    defer idle_copy.deinit(alloc);
    try std.testing.expectEqual(CapabilityResolverState.idle, idle_copy.state);
}

test "capability resolver refreshes expired snapshots at the owner boundary and retains a usable catalog" {
    const alloc = std.testing.allocator;
    var fake = FakeCatalog{ .outcome = .unavailable };
    var provider = fake.provider();
    provider.refresh_interval_ms = 60_000;
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);
    const input = model_catalog.FetchInput{ .endpoint = "https://example.invalid" };
    try std.testing.expect(resolver.downFailure() == null);
    try resolver.refreshIfDue(alloc, provider, input);
    try std.testing.expect(resolver.catalogEntries() == null);
    try std.testing.expectEqual(model_catalog.FailureCategory.transport, resolver.downFailure().?);
    fake.outcome = .ready;
    try resolver.refreshIfDue(alloc, provider, input);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    resolver.last_attempt_ms -= 60_000;
    // Worker capability reads keep the established snapshot until its owner refreshes.
    _ = try resolver.resolve(alloc, provider, input, "provider/model", .{});
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try resolver.refreshIfDue(alloc, provider, input);
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
    try std.testing.expectEqual(@as(usize, 1), resolver.catalogEntries().?.len);
    try std.testing.expect(resolver.downFailure() == null);
    fake.outcome = .unavailable;
    resolver.last_attempt_ms -= 60_000;
    try resolver.refreshIfDue(alloc, provider, input);
    try std.testing.expectEqual(@as(usize, 3), fake.calls);
    try std.testing.expectEqualStrings("provider/model", resolver.catalogEntries().?[0].id);
    // A failed refresh that keeps the earlier catalog leaves it up.
    try std.testing.expect(resolver.downFailure() == null);
}

test "capability refresh does not retain a catalog for changed access" {
    const alloc = std.testing.allocator;
    var fake = FakeCatalog{ .outcome = .ready };
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);
    try resolver.refreshIfDue(alloc, fake.provider(), .{ .endpoint = "https://example.invalid" });
    fake.outcome = .unavailable;
    try resolver.refreshIfDue(alloc, fake.provider(), .{
        .endpoint = "https://example.invalid",
        .access = .host_managed,
    });
    try std.testing.expect(resolver.catalogEntries() == null);
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
}

test "capability refresh keys host-managed catalogs by provider" {
    const alloc = std.testing.allocator;
    var fake = FakeCatalog{ .outcome = .ready };
    var provider = fake.provider();
    provider.refresh_interval_ms = 60_000;
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);
    const input = model_catalog.FetchInput{ .endpoint = "https://example.invalid", .access = .host_managed };
    try resolver.refreshIfDue(alloc, provider, input);
    provider.provider_id = .codex;
    try resolver.refreshIfDue(alloc, provider, input);
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
    fake.outcome = .unavailable;
    provider.provider_id = .grok;
    try resolver.refreshIfDue(alloc, provider, input);
    try std.testing.expectEqual(@as(usize, 3), fake.calls);
    try std.testing.expect(resolver.catalogEntries() == null);
}

test "available capabilities never fetch and use a completed catalog snapshot" {
    const alloc = std.testing.allocator;
    var fake = FakeCatalog{ .outcome = .ready };
    const provider = model_catalog.Provider{ .context = &fake, .fetch_fn = FakeCatalog.fetch };
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);

    const cold = resolver.available("provider/model", .{});
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try std.testing.expectEqual(@as(?u32, null), cold.context_window);
    try std.testing.expectEqual(@as(?u32, null), cold.max_output_tokens);

    _ = try resolver.resolve(
        alloc,
        provider,
        .{ .endpoint = "https://example.invalid" },
        "provider/model",
        .{},
    );
    const warm = resolver.available("provider/model", .{});
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqual(@as(?u32, 256_000), warm.context_window);
    try std.testing.expectEqual(@as(?u32, 32_000), warm.max_output_tokens);
}

const FakeChatUrl = struct {
    resolved: []const u8,

    fn resolve(raw: ?*anyopaque, fallback: []const u8) []const u8 {
        const self: *FakeChatUrl = @ptrCast(@alignCast(raw.?));
        _ = fallback;
        return self.resolved;
    }
};

test "gateway provider resolves chat url through the injected policy" {
    var fake = FakeChatUrl{ .resolved = "http://127.0.0.1:43123/chat" };
    const provider = ChatUrlProvider{
        .context = &fake,
        .resolve_fn = FakeChatUrl.resolve,
    };

    try std.testing.expectEqualStrings(
        fake.resolved,
        provider.resolve("https://fallback.test/chat"),
    );
}

test "capability resolver leaves a cancelled catalog fetch retryable" {
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(std.testing.allocator);
    var fake = FakeCatalog{ .outcome = .cancelled };
    var cancel_flag = std.atomic.Value(bool).init(true);

    try std.testing.expectError(
        error.Cancelled,
        resolver.resolve(
            std.testing.allocator,
            fake.provider(),
            .{
                .endpoint = "http://127.0.0.1:1/v1/models",
                .cancel_flag = &cancel_flag,
            },
            "provider/model",
            .{},
        ),
    );
    try std.testing.expectEqual(CapabilityResolverState.idle, resolver.state);

    fake.outcome = .ready;
    cancel_flag.store(false, .seq_cst);
    const capabilities = try resolver.resolve(
        std.testing.allocator,
        fake.provider(),
        .{
            .endpoint = "http://127.0.0.1:1/v1/models",
            .cancel_flag = &cancel_flag,
        },
        "provider/model",
        .{},
    );
    try std.testing.expect(capabilities.supports_vision);
}

test "capability resolver uses provider catalog metadata" {
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(std.testing.allocator);
    var fake = FakeCatalog{ .outcome = .ready };
    var cancel_flag = std.atomic.Value(bool).init(false);

    const capabilities = try resolver.resolve(
        std.testing.allocator,
        fake.provider(),
        .{
            .access = credentials.catalogAccessForCredential(.ai_gateway_api_key, "test-key", "team_123"),
            .endpoint = "/v1/models",
            .cancel_flag = &cancel_flag,
        },
        "provider/model",
        .{},
    );

    try std.testing.expect(capabilities.supports_vision);
    try std.testing.expect(capabilities.supports_file_input);
    try std.testing.expectEqual(model_capabilities.ImageInputSupport.native, capabilities.image_input_support);
    try std.testing.expectEqual(@as(?u32, 256_000), capabilities.context_window);
    try std.testing.expectEqual(@as(?u32, 32_000), capabilities.max_output_tokens);

    const missing = try resolver.resolve(
        std.testing.allocator,
        fake.provider(),
        .{
            .endpoint = "/v1/models",
            .cancel_flag = &cancel_flag,
        },
        "zai/glm-4.6",
        .{},
    );
    try std.testing.expect(!missing.supports_fast_mode);
    try std.testing.expect(!missing.supports_vision);
    try std.testing.expectEqual(model_capabilities.ImageInputSupport.unknown, missing.image_input_support);
}

test "capability resolver retries rejected authenticated catalog access anonymously" {
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(std.testing.allocator);
    var fake = FakeCatalog{ .outcome = .authenticated_rejected_then_ready };

    const capabilities = try resolver.resolve(
        std.testing.allocator,
        fake.provider(),
        .{
            .access = credentials.catalogAccessForCredential(.ai_gateway_api_key, "test-key", "team_123"),
            .endpoint = "/v1/models",
        },
        "provider/model",
        .{},
    );

    try std.testing.expectEqual(@as(usize, 2), fake.calls);
    try std.testing.expect(fake.saw_authenticated_access);
    try std.testing.expect(fake.saw_public_retry);
    try std.testing.expect(capabilities.supports_vision);
}

test "capability resolver degrades terminal catalog failures to local capabilities" {
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(std.testing.allocator);
    var fake = FakeCatalog{ .outcome = .unavailable };
    var cancel_flag = std.atomic.Value(bool).init(false);

    const capabilities = try resolver.resolve(
        std.testing.allocator,
        fake.provider(),
        .{
            .endpoint = "/v1/models",
            .cancel_flag = &cancel_flag,
        },
        "zai/glm-4.6",
        .{},
    );
    try std.testing.expect(!capabilities.supports_fast_mode);
    try std.testing.expectEqual(model_capabilities.ImageInputSupport.unknown, capabilities.image_input_support);

    fake.outcome = .ready;
    const cached_failure = try resolver.resolve(
        std.testing.allocator,
        fake.provider(),
        .{
            .endpoint = "/v1/models",
            .cancel_flag = &cancel_flag,
        },
        "provider/model",
        .{},
    );
    try std.testing.expect(!cached_failure.supports_vision);
    try std.testing.expectEqual(model_capabilities.ImageInputSupport.unknown, cached_failure.image_input_support);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
}

/// A catalog that answers like `FakeCatalog.ready` once released, and fails
/// as cancelled once its fetch is cancelled, like a lookup on a dead network.
/// It reports its connection, at once when `connects` is set.
const GatedCatalog = struct {
    connects: bool = false,
    /// False for a fetch that cannot be cut short, which answers only once
    /// released.
    honors_cancel: bool = true,
    reports_connection: bool = true,
    released: std.atomic.Value(bool) = .init(false),
    calls: std.atomic.Value(usize) = .init(0),
    /// Set once the fetch saw its cancel; a test waits on it.
    saw_cancel: std.Io.Event = .unset,
    saw_credential: std.atomic.Value(bool) = .init(false),

    fn fetch(
        raw: ?*anyopaque,
        alloc: Allocator,
        input: model_catalog.FetchInput,
    ) Allocator.Error!model_catalog.ProviderResult {
        const self: *GatedCatalog = @ptrCast(@alignCast(raw.?));
        _ = self.calls.fetchAdd(1, .seq_cst);
        if (self.connects) input.connected.?.store(true, .release);
        if (std.mem.eql(u8, input.access.authorizationCredential() orelse "", "test-key")) {
            self.saw_credential.store(true, .seq_cst);
        }
        const zio = io_mod.getIo();
        const started = std.Io.Clock.Timestamp.now(zio, .awake);
        while (!self.released.load(.seq_cst)) {
            if (self.honors_cancel) if (input.cancel_flag) |flag| if (flag.load(.seq_cst)) {
                self.saw_cancel.set(zio);
                return .{ .failure = .{ .category = .cancellation } };
            };
            if (started.durationTo(std.Io.Clock.Timestamp.now(zio, .awake)).raw.toMilliseconds() >= gated_catalog_hold_limit_ms) {
                return .{ .failure = .{ .category = .runtime } };
            }
            io_mod.sleep(std.time.ns_per_ms);
        }
        var ready = FakeCatalog{ .outcome = .ready };
        return FakeCatalog.fetch(&ready, alloc, input);
    }

    fn provider(self: *GatedCatalog) model_catalog.Provider {
        return .{ .context = self, .fetch_fn = fetch, .reports_connection = self.reports_connection };
    }

    /// Releases the catalog after `delay_ms` from a thread of its own.
    fn releaseAfter(self: *GatedCatalog, delay_ms: u64) !std.Thread {
        const Release = struct {
            fn run(gated: *GatedCatalog, ms: u64) void {
                io_mod.sleep(ms * std.time.ns_per_ms);
                gated.released.store(true, .seq_cst);
            }
        };
        return std.Thread.spawn(.{}, Release.run, .{ self, delay_ms });
    }
};

fn reportingProvider(fake: *FakeCatalog) model_catalog.Provider {
    var provider = fake.provider();
    provider.reports_connection = true;
    return provider;
}

/// A catalog read through a host's fetch, which reports no connection: its
/// request ends cancelled once the host aborts it, as the SDK does when the
/// request's turn is cancelled, and answers a catalog once released.
const HostAbortedCatalog = struct {
    aborted: std.atomic.Value(bool) = .init(false),
    /// The abort ends only the request in flight, as a host's abort does: the
    /// fetch that sees it clears it.
    abort_once: bool = false,
    released: std.atomic.Value(bool) = .init(false),
    calls: std.atomic.Value(usize) = .init(0),

    fn fetch(
        raw: ?*anyopaque,
        alloc: Allocator,
        input: model_catalog.FetchInput,
    ) Allocator.Error!model_catalog.ProviderResult {
        const self: *HostAbortedCatalog = @ptrCast(@alignCast(raw.?));
        _ = self.calls.fetchAdd(1, .seq_cst);
        const zio = io_mod.getIo();
        const started = std.Io.Clock.Timestamp.now(zio, .awake);
        while (!self.released.load(.seq_cst)) {
            if (self.aborted.load(.seq_cst)) {
                if (self.abort_once) self.aborted.store(false, .seq_cst);
                return .{ .failure = .{ .category = .cancellation } };
            }
            if (started.durationTo(std.Io.Clock.Timestamp.now(zio, .awake)).raw.toMilliseconds() >= gated_catalog_hold_limit_ms) {
                return .{ .failure = .{ .category = .runtime } };
            }
            io_mod.sleep(std.time.ns_per_ms);
        }
        var ready = FakeCatalog{ .outcome = .ready };
        return FakeCatalog.fetch(&ready, alloc, input);
    }

    fn provider(self: *HostAbortedCatalog) model_catalog.Provider {
        return .{ .context = self, .fetch_fn = fetch };
    }
};

test "a load that a cancelled request leaves on a host's fetch does not answer the next request" {
    const alloc = std.testing.allocator;
    var host: HostAbortedCatalog = .{};
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);

    // The first request's turn is cancelled while it waits for the first load.
    var first_cancel = std.atomic.Value(bool).init(false);
    const Cancel = struct {
        fn run(catalog: *HostAbortedCatalog, flag: *std.atomic.Value(bool)) void {
            while (catalog.calls.load(.seq_cst) == 0) io_mod.sleep(std.time.ns_per_ms);
            flag.store(true, .seq_cst);
        }
    };
    const canceller = try std.Thread.spawn(.{}, Cancel.run, .{ &host, &first_cancel });
    try std.testing.expectError(error.Cancelled, resolver.refreshWithin(alloc, host.provider(), .{ .endpoint = "/v1/models", .cancel_flag = &first_cancel }, 60_000));
    canceller.join();

    // The host then aborts that turn's request, so the load it left ends cancelled,
    // whether it is still pending or already left.
    host.aborted.store(true, .seq_cst);
    try std.testing.expect(loadEndedForTest(resolver.pending_load orelse resolver.abandoned_loads.?));

    // The next request, which nobody cancels, loads the catalog itself.
    host.aborted.store(false, .seq_cst);
    host.released.store(true, .seq_cst);
    var second_cancel = std.atomic.Value(bool).init(false);
    try resolver.refreshWithin(alloc, host.provider(), .{ .endpoint = "/v1/models", .cancel_flag = &second_cancel }, 60_000);
    try std.testing.expectEqual(CapabilityResolverState.ready, resolver.state);
    try std.testing.expectEqual(@as(usize, 2), host.calls.load(.seq_cst));
}

/// One request for a catalog, on its own thread, with its own cancel flag.
const CatalogRequestForTest = struct {
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    err: ?anyerror = null,

    fn run(self: *CatalogRequestForTest, r: *CapabilityResolver, m: *std.Io.Mutex, provider: model_catalog.Provider) void {
        defer self.done.store(true, .seq_cst);
        r.refreshWithinLocked(std.testing.allocator, m, provider, .{ .endpoint = "/v1/models", .cancel_flag = &self.cancel }, 60_000) catch |err| {
            self.err = err;
        };
    }
};

/// Polls `ready` for up to 5 s, so a test that never sees it fails by name.
fn awaitForTest(ready: anytype, args: anytype) bool {
    const started = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    while (!@call(.auto, ready, args)) {
        if (started.durationTo(std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake)).raw.toMilliseconds() >= 5_000) return false;
        io_mod.sleep(std.time.ns_per_ms);
    }
    return true;
}

/// Whether the pending load has `count` waiters, read under the catalog lock.
fn pendingWaitersForTest(r: *CapabilityResolver, m: *std.Io.Mutex, count: u32) bool {
    m.lockUncancelable(io_mod.getIo());
    defer m.unlock(io_mod.getIo());
    const load = r.pending_load orelse return false;
    return load.waiters == count;
}

fn callsAtLeastForTest(calls: *const std.atomic.Value(usize), count: usize) bool {
    return calls.load(.seq_cst) >= count;
}

fn calledOrDoneForTest(calls: *const std.atomic.Value(usize), count: usize, done: *const std.atomic.Value(bool)) bool {
    return calls.load(.seq_cst) >= count or done.load(.seq_cst);
}

test "a request that nobody cancelled does not end cancelled when its starter's cancel ends a load whose thread could not start" {
    const alloc = std.testing.allocator;
    test_load_spawn_fails = true;
    defer test_load_spawn_fails = false;
    var hold: std.Io.Event = .unset;
    test_hold_after_inline_fetch = &hold;
    defer test_hold_after_inline_fetch = null;
    var gated: GatedCatalog = .{ .connects = true };
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);
    var mutex: std.Io.Mutex = .init;

    // The starter makes the load, whose thread cannot start, and runs its fetch.
    var starter: CatalogRequestForTest = .{};
    const starter_thread = try std.Thread.spawn(.{}, CatalogRequestForTest.run, .{ &starter, &resolver, &mutex, gated.provider() });
    const fetching = awaitForTest(callsAtLeastForTest, .{ &gated.calls, 1 });
    // A request for the same key, which nobody cancels, joins that cold load.
    var waiter: CatalogRequestForTest = .{};
    const waiter_thread = if (fetching) try std.Thread.spawn(.{}, CatalogRequestForTest.run, .{ &waiter, &resolver, &mutex, gated.provider() }) else null;
    const joined = fetching and awaitForTest(pendingWaitersForTest, .{ &resolver, &mutex, 2 });

    // The starter's turn is cancelled: its flag ends the fetch it runs. The seam
    // holds the starter after its fetch, so the waiter reads the load's end first.
    starter.cancel.store(true, .seq_cst);
    // The waiter loads its key again: the gate opens once its own fetch runs.
    const refetched = joined and awaitForTest(calledOrDoneForTest, .{ &gated.calls, 2, &waiter.done });
    gated.released.store(true, .seq_cst);
    hold.set(io_mod.getIo());
    starter_thread.join();
    if (waiter_thread) |thread| thread.join();
    if (!fetching) return error.StarterNeverFetched;
    if (!joined) return error.WaiterNeverJoined;
    if (waiter.err) |err| return if (err == error.Cancelled) error.WaiterEndedCancelled else err;
    try std.testing.expect(refetched);
    try std.testing.expectEqual(@as(?anyerror, error.Cancelled), starter.err);
    try std.testing.expectEqual(@as(usize, 2), gated.calls.load(.seq_cst));
    try std.testing.expectEqual(CapabilityResolverState.ready, resolver.state);
}

test "a request that nobody cancelled does not end cancelled when the host aborts the fetch it waits on with another request's turn" {
    const alloc = std.testing.allocator;
    var host: HostAbortedCatalog = .{ .abort_once = true };
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);
    var mutex: std.Io.Mutex = .init;

    // The first request starts the host's load, and a second request for the same
    // key, which nobody cancels, joins it.
    var first: CatalogRequestForTest = .{};
    const first_thread = try std.Thread.spawn(.{}, CatalogRequestForTest.run, .{ &first, &resolver, &mutex, host.provider() });
    const fetching = awaitForTest(callsAtLeastForTest, .{ &host.calls, 1 });
    var second: CatalogRequestForTest = .{};
    const second_thread = if (fetching) try std.Thread.spawn(.{}, CatalogRequestForTest.run, .{ &second, &resolver, &mutex, host.provider() }) else null;
    const joined = fetching and awaitForTest(pendingWaitersForTest, .{ &resolver, &mutex, 2 });

    // The first request's turn is cancelled, and it ends; then the host aborts the
    // fetch in flight with that turn, so the load ends cancelled while the second waits.
    first.cancel.store(true, .seq_cst);
    first_thread.join();
    host.aborted.store(true, .seq_cst);
    // The second request loads its key again: the host answers once its own fetch runs.
    const refetched = joined and awaitForTest(calledOrDoneForTest, .{ &host.calls, 2, &second.done });
    host.released.store(true, .seq_cst);
    if (second_thread) |thread| thread.join();
    if (!fetching) return error.FirstRequestNeverFetched;
    if (!joined) return error.SecondRequestNeverJoined;
    try std.testing.expectEqual(@as(?anyerror, error.Cancelled), first.err);
    if (second.err) |err| return if (err == error.Cancelled) error.WaiterEndedCancelled else err;
    try std.testing.expect(refetched);
    try std.testing.expectEqual(@as(usize, 2), host.calls.load(.seq_cst));
    try std.testing.expectEqual(CapabilityResolverState.ready, resolver.state);
}

test "a joiner of a load whose thread could not start waits for its starter's fetch and does not fetch it again" {
    const alloc = std.testing.allocator;
    test_load_spawn_fails = true;
    defer test_load_spawn_fails = false;
    var gated: GatedCatalog = .{ .connects = true };
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);
    var mutex: std.Io.Mutex = .init;
    const Request = struct {
        done: std.atomic.Value(bool) = .init(false),
        failed: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This(), r: *CapabilityResolver, m: *std.Io.Mutex, g: *GatedCatalog) void {
            defer self.done.store(true, .seq_cst);
            r.refreshWithinLocked(std.testing.allocator, m, g.provider(), .{ .endpoint = "/v1/models" }, 60_000) catch self.failed.store(true, .seq_cst);
        }
    };
    const Wait = struct {
        /// Polls `ready` for up to 5 s; a test that never sees it fails by name.
        fn until(ready: anytype, args: anytype) bool {
            const started = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
            while (!@call(.auto, ready, args)) {
                if (started.durationTo(std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake)).raw.toMilliseconds() >= 5_000) return false;
                io_mod.sleep(std.time.ns_per_ms);
            }
            return true;
        }
        fn fetched(g: *GatedCatalog) bool {
            return g.calls.load(.seq_cst) > 0;
        }
        fn joined(r: *CapabilityResolver, m: *std.Io.Mutex) bool {
            m.lockUncancelable(io_mod.getIo());
            defer m.unlock(io_mod.getIo());
            const load = r.pending_load orelse return false;
            return load.waiters == 2;
        }
    };

    // The first request makes the load, whose thread cannot start, and fetches it itself.
    var first: Request = .{};
    const first_thread = try std.Thread.spawn(.{}, Request.run, .{ &first, &resolver, &mutex, &gated });
    const first_fetching = Wait.until(Wait.fetched, .{&gated});
    // A second request for the same key joins that cold load while its fetch waits.
    var second: Request = .{};
    const second_thread = if (first_fetching) try std.Thread.spawn(.{}, Request.run, .{ &second, &resolver, &mutex, &gated }) else null;
    const second_joined = first_fetching and Wait.until(Wait.joined, .{ &resolver, &mutex });
    // A joiner that fetches the load too reaches the fetch whatever the timing, so
    // the count at the end shows it.
    gated.released.store(true, .seq_cst);
    first_thread.join();
    if (second_thread) |thread| thread.join();
    if (!first_fetching) return error.FirstRequestNeverFetched;
    if (!second_joined) return error.SecondRequestNeverJoined;
    try std.testing.expect(!first.failed.load(.seq_cst));
    try std.testing.expect(!second.failed.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), gated.calls.load(.seq_cst));
    try std.testing.expectEqual(CapabilityResolverState.ready, resolver.state);
}

test "a request for a key whose list the resolver does not hold joins that key's load in flight, not the list it holds" {
    const alloc = std.testing.allocator;
    var held = FakeCatalog{ .outcome = .ready };
    const held_provider = otherInlineProvider(&held);
    var gated: GatedCatalog = .{ .connects = true };
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);
    var mutex: std.Io.Mutex = .init;
    const input = model_catalog.FetchInput{ .endpoint = "/v1/models" };

    // The resolver holds another provider's list, as after a session switches to it.
    try resolver.refreshWithinLocked(alloc, &mutex, held_provider, input, 60_000);
    try std.testing.expectEqual(CapabilityResolverState.ready, resolver.state);
    try std.testing.expectEqual(model_provider.ProviderId.codex, resolver.provider_id);

    // A request for the Gateway's key starts that key's load, which waits on the gate.
    const First = struct {
        done: std.atomic.Value(bool) = .init(false),
        failed: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This(), r: *CapabilityResolver, m: *std.Io.Mutex, g: *GatedCatalog) void {
            defer self.done.store(true, .seq_cst);
            r.refreshWithinLocked(std.testing.allocator, m, g.provider(), .{ .endpoint = "/v1/models" }, 60_000) catch self.failed.store(true, .seq_cst);
        }
    };
    var first: First = .{};
    const first_thread = try std.Thread.spawn(.{}, First.run, .{ &first, &resolver, &mutex, &gated });
    const started = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    while (gated.calls.load(.seq_cst) == 0 and started.durationTo(std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake)).raw.toMilliseconds() < 5_000) {
        io_mod.sleep(std.time.ns_per_ms);
    }
    const first_fetching = gated.calls.load(.seq_cst) > 0;

    // A second request for the Gateway's key, while that load runs, has no list
    // of its key to answer from: it joins the load.
    var ticket = if (first_fetching) try resolver.beginRefresh(alloc, &mutex, gated.provider(), input, 60_000, true) else null;
    const joined = ticket != null and ticket.?.load == resolver.pending_load and ticket.?.load != null;
    gated.released.store(true, .seq_cst);
    if (ticket) |*joined_ticket| try resolver.completeRefresh(alloc, &mutex, joined_ticket);
    first_thread.join();
    if (!first_fetching) return error.FirstRequestNeverFetched;
    if (!joined) return error.AnsweredFromAnotherKeysList;
    try std.testing.expect(!first.failed.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), gated.calls.load(.seq_cst));
    try std.testing.expectEqual(model_provider.ProviderId.gateway, resolver.provider_id);
}

test "a request for another key during a load leaves that load and starts its own" {
    const alloc = std.testing.allocator;
    var gated: GatedCatalog = .{ .connects = true };
    var other = FakeCatalog{ .outcome = .ready };
    const other_provider = otherInlineProvider(&other);
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);
    var mutex: std.Io.Mutex = .init;
    const input = model_catalog.FetchInput{ .endpoint = "/v1/models" };

    // A load for the Gateway's key is in flight, and nothing is loaded yet.
    resolver.startLoad(alloc, gated.provider(), input);
    try std.testing.expect(resolver.pending_load != null);
    try std.testing.expectEqual(CapabilityResolverState.idle, resolver.state);

    // A request for another provider's key does not take that load, or answer
    // from a list: it starts and runs its own load.
    var ticket = (try resolver.beginRefresh(alloc, &mutex, other_provider, input, 60_000, true)) orelse return error.AnsweredWithoutItsOwnLoad;
    try std.testing.expect(ticket.load == null or ticket.load.?.serves(other_provider, input.access));
    try resolver.completeRefresh(alloc, &mutex, &ticket);
    try std.testing.expectEqual(model_provider.ProviderId.codex, resolver.provider_id);
    try std.testing.expectEqual(@as(usize, 1), other.calls);
    gated.released.store(true, .seq_cst);
}

test "a first catalog load that never connects answers from the fallback after its wait and is never adopted" {
    const alloc = std.testing.allocator;
    var gated: GatedCatalog = .{};
    var resolver: CapabilityResolver = .{};
    // Frees the resolver, and joins its load, when a check fails before the
    // test frees it below. `deinit` may run only once.
    var resolver_freed = false;
    errdefer if (!resolver_freed) resolver.deinit(alloc);
    const input = model_catalog.FetchInput{
        .access = credentials.catalogAccessForCredential(.ai_gateway_api_key, "test-key", "team_123"),
        .endpoint = "/v1/models",
    };

    // The catalog's request never connects, so the lookup returns the fallback.
    const capabilities = try resolver.resolveWithin(alloc, gated.provider(), input, "provider/model", .{ .context_window = 1_000 }, 20);
    try std.testing.expectEqual(@as(?u32, 1_000), capabilities.context_window);
    try std.testing.expectEqual(CapabilityResolverState.failed, resolver.state);
    // A load given up on before it connected is down for a connection fx
    // could not make.
    try std.testing.expectEqual(model_catalog.FailureCategory.transport, resolver.downFailure().?);

    // A later lookup neither waits nor fetches again.
    const later = try resolver.resolveWithin(alloc, gated.provider(), input, "provider/model", .{}, 60_000);
    try std.testing.expectEqual(@as(?u32, null), later.context_window);
    try std.testing.expect(resolver.catalogEntries() == null);

    resolver.deinit(alloc);
    resolver_freed = true;
    try std.testing.expectEqual(@as(usize, 1), gated.calls.load(.seq_cst));
    try std.testing.expect(gated.saw_credential.load(.seq_cst));
    try std.testing.expect(gated.saw_cancel.isSet());
}

test "a first catalog load that connected is waited for past the wait and adopted" {
    const alloc = std.testing.allocator;
    var gated: GatedCatalog = .{ .connects = true };
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);

    // The request connects at once and the catalog answers well after the wait.
    const releaser = try gated.releaseAfter(600);
    defer releaser.join();
    const capabilities = try resolver.resolveWithin(alloc, gated.provider(), .{ .endpoint = "/v1/models" }, "provider/model", .{ .context_window = 1_000 }, 150);
    try std.testing.expectEqual(@as(?u32, 256_000), capabilities.context_window);
    try std.testing.expectEqual(CapabilityResolverState.ready, resolver.state);
    try std.testing.expect(!gated.saw_cancel.isSet());
    try std.testing.expectEqual(@as(usize, 1), gated.calls.load(.seq_cst));
}

test "a first catalog load from a provider that does not report its connection is waited for" {
    const alloc = std.testing.allocator;
    var gated: GatedCatalog = .{ .reports_connection = false };
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);

    const releaser = try gated.releaseAfter(200);
    defer releaser.join();
    const capabilities = try resolver.resolveWithin(alloc, gated.provider(), .{ .endpoint = "/v1/models" }, "provider/model", .{}, 20);
    try std.testing.expectEqual(@as(?u32, 256_000), capabilities.context_window);
    try std.testing.expectEqual(CapabilityResolverState.ready, resolver.state);
    // It loads on the caller's thread, as `resolve` does.
    try std.testing.expect(resolver.pending_load == null);
}

test "a catalog that answers after its wait ended is freed, not adopted" {
    const alloc = std.testing.allocator;
    var gated: GatedCatalog = .{ .honors_cancel = false };
    var resolver: CapabilityResolver = .{};
    // Frees the resolver, and joins its load, when a check fails before the
    // test frees it below. `deinit` may run only once.
    var resolver_freed = false;
    errdefer if (!resolver_freed) resolver.deinit(alloc);
    const input = model_catalog.FetchInput{ .endpoint = "/v1/models" };

    _ = try resolver.resolveWithin(alloc, gated.provider(), input, "provider/model", .{}, 20);
    try std.testing.expectEqual(CapabilityResolverState.failed, resolver.state);
    gated.released.store(true, .seq_cst);
    try std.testing.expect(loadEndedForTest(resolver.abandoned_loads.?));

    const later = try resolver.resolveWithin(alloc, gated.provider(), input, "provider/model", .{}, 60_000);
    try std.testing.expectEqual(@as(?u32, null), later.context_window);
    try std.testing.expect(resolver.catalogEntries() == null);
    // The testing allocator fails the test if the late catalog leaks.
    resolver.deinit(alloc);
    resolver_freed = true;
    try std.testing.expectEqual(@as(usize, 1), gated.calls.load(.seq_cst));
}

test "a catalog load started before the first lookup returns at once, and the lookup waits on it" {
    const alloc = std.testing.allocator;
    var gated: GatedCatalog = .{ .connects = true };
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);
    const input = model_catalog.FetchInput{ .endpoint = "/v1/models" };

    // The catalog is held, yet the start returns with the load running.
    resolver.startLoad(alloc, gated.provider(), input);
    try std.testing.expect(resolver.firstLoadRunning());
    // A second start leaves the one load running.
    resolver.startLoad(alloc, gated.provider(), input);

    gated.released.store(true, .seq_cst);
    const capabilities = try resolver.resolveWithin(alloc, gated.provider(), input, "provider/model", .{}, 60_000);
    try std.testing.expectEqual(@as(?u32, 256_000), capabilities.context_window);
    try std.testing.expect(!resolver.firstLoadRunning());
    try std.testing.expectEqual(@as(usize, 1), gated.calls.load(.seq_cst));

    // A catalog that loaded and is not due starts nothing.
    resolver.startLoad(alloc, gated.provider(), input);
    try std.testing.expect(resolver.pending_load == null);
}

/// Waits until `gated`'s fetch saw its cancel. Fails with
/// `error.CatalogLoadNotCancelled` when it has not after
/// `test_load_wait_limit_ms`.
fn expectCancelSeen(gated: *GatedCatalog) !void {
    const zio = io_mod.getIo();
    const started = std.Io.Clock.Timestamp.now(zio, .awake);
    const limit: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(test_load_wait_limit_ms), .clock = .awake } };
    const deadline = limit.toDeadline(zio);
    while (!gated.saw_cancel.isSet()) {
        gated.saw_cancel.waitTimeout(zio, deadline) catch |err| switch (err) {
            // A spurious wakeup also ends the wait, before the deadline.
            error.Timeout => if (started.durationTo(std.Io.Clock.Timestamp.now(zio, .awake)).raw.toMilliseconds() >= test_load_wait_limit_ms) {
                return error.CatalogLoadNotCancelled;
            },
            error.Canceled => return err,
        };
    }
}

/// A provider other than the one an early load started for. Like every
/// provider but AI Gateway's, it reports no connection, so it loads on the
/// caller's thread.
fn otherInlineProvider(fake: *FakeCatalog) model_catalog.Provider {
    var provider = fake.provider();
    provider.provider_id = .codex;
    return provider;
}

/// Checks that `early`'s load was cancelled and never adopted: the next
/// refresh for its provider fetches again.
fn expectEarlyLoadLeft(alloc: Allocator, resolver: *CapabilityResolver, early: *GatedCatalog, input: model_catalog.FetchInput) !void {
    // A connected load the lookup left runs to its own end; it is not cancelled (X153).
    early.released.store(true, .seq_cst);
    try resolver.refreshWithin(alloc, early.provider(), input, 60_000);
    try std.testing.expectEqual(@as(usize, 2), early.calls.load(.seq_cst));
}

test "a catalog load started early for another provider is left, and the lookup loads its own" {
    const alloc = std.testing.allocator;
    var early: GatedCatalog = .{ .connects = true };
    var own = FakeCatalog{ .outcome = .ready };
    const own_provider = otherInlineProvider(&own);
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);
    const input = model_catalog.FetchInput{ .endpoint = "/v1/models" };

    resolver.startLoad(alloc, early.provider(), input);
    const capabilities = try resolver.resolveWithin(alloc, own_provider, input, "provider/model", .{}, 60_000);
    try std.testing.expectEqual(@as(?u32, 256_000), capabilities.context_window);
    try std.testing.expectEqual(@as(usize, 1), own.calls);
    try std.testing.expect(std.meta.eql(resolver.provider_id, own_provider.provider_id));
    try expectEarlyLoadLeft(alloc, &resolver, &early, input);
}

test "a catalog load started early for another provider is left by that provider's refresh" {
    const alloc = std.testing.allocator;
    var early: GatedCatalog = .{ .connects = true };
    var own = FakeCatalog{ .outcome = .ready };
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);
    const input = model_catalog.FetchInput{ .endpoint = "/v1/models" };

    resolver.startLoad(alloc, early.provider(), input);
    try resolver.refreshIfDue(alloc, otherInlineProvider(&own), input);
    try std.testing.expectEqual(@as(usize, 1), own.calls);
    try expectEarlyLoadLeft(alloc, &resolver, &early, input);
}

test "a catalog load that cannot be made is fetched by the request that needs it" {
    const alloc = std.testing.allocator;
    var fake = FakeCatalog{ .outcome = .ready };
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);
    const input = model_catalog.FetchInput{ .endpoint = "/v1/models" };
    test_load_start_fails = true;
    defer test_load_start_fails = false;
    var ticket = (try resolver.beginRefresh(alloc, null, otherInlineProvider(&fake), input, 60_000, true)).?;
    try resolver.completeRefresh(alloc, null, &ticket);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqual(@as(usize, 1), resolver.catalogEntries().?.len);
}

test "a catalog load from an older generation installs nothing" {
    const alloc = std.testing.allocator;
    var gated: GatedCatalog = .{ .connects = true };
    var own = FakeCatalog{ .outcome = .ready };
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);
    const input = model_catalog.FetchInput{ .endpoint = "/v1/models" };

    var ticket = (try resolver.beginRefresh(alloc, null, gated.provider(), input, 60_000, true)).?;
    // An adopted list starts a newer generation while the load is in flight.
    var owned = try testCatalogOf(alloc, &.{"provider/adopted"});
    resolver.adoptOwnedCatalog(alloc, otherInlineProvider(&own), .host_managed, &owned);
    gated.released.store(true, .seq_cst);
    try resolver.completeRefresh(alloc, null, &ticket);
    try std.testing.expectEqualStrings("provider/adopted", resolver.catalogEntries().?[0].id);
}

test "a catalog load started early for another provider is left when that provider's catalog is adopted" {
    const alloc = std.testing.allocator;
    var early: GatedCatalog = .{ .connects = true };
    var own = FakeCatalog{ .outcome = .ready };
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);
    const input = model_catalog.FetchInput{ .endpoint = "/v1/models" };

    resolver.startLoad(alloc, early.provider(), input);
    var owned = try testCatalogOf(alloc, &.{"provider/model"});
    resolver.adoptOwnedCatalog(alloc, otherInlineProvider(&own), .host_managed, &owned);
    try std.testing.expectEqual(@as(usize, 1), resolver.catalogEntries().?.len);
    try expectEarlyLoadLeft(alloc, &resolver, &early, input);
}

test "a provider that does not report its connection starts no early catalog load" {
    const alloc = std.testing.allocator;
    var gated: GatedCatalog = .{ .reports_connection = false, .released = .init(true) };
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);

    // Its first lookup loads on the caller's thread, as `resolve` does.
    resolver.startLoad(alloc, gated.provider(), .{ .endpoint = "/v1/models" });
    try std.testing.expect(!resolver.firstLoadRunning());
    try std.testing.expectEqual(@as(usize, 0), gated.calls.load(.seq_cst));
}

test "a first catalog load that finishes within its wait is adopted" {
    const alloc = std.testing.allocator;
    var fake = FakeCatalog{ .outcome = .ready };
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);

    const capabilities = try resolver.resolveWithin(alloc, reportingProvider(&fake), .{ .endpoint = "/v1/models" }, "provider/model", .{}, 60_000);
    try std.testing.expectEqual(@as(?u32, 256_000), capabilities.context_window);
    try std.testing.expectEqual(CapabilityResolverState.ready, resolver.state);
    try std.testing.expect(resolver.pending_load == null);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
}

test "a first catalog load keeps the public retry after a rejected credential" {
    const alloc = std.testing.allocator;
    var fake = FakeCatalog{ .outcome = .authenticated_rejected_then_ready };
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);

    const capabilities = try resolver.resolveWithin(alloc, reportingProvider(&fake), .{
        .access = credentials.catalogAccessForCredential(.ai_gateway_api_key, "test-key", "team_123"),
        .endpoint = "/v1/models",
    }, "provider/model", .{}, 60_000);
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
    try std.testing.expect(fake.saw_authenticated_access);
    try std.testing.expect(fake.saw_public_retry);
    try std.testing.expect(capabilities.supports_vision);
}

test "a cancelled wait for a first catalog load leaves the load for the next lookup" {
    const alloc = std.testing.allocator;
    var gated: GatedCatalog = .{};
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);
    var cancel_flag = std.atomic.Value(bool).init(true);
    const input = model_catalog.FetchInput{ .endpoint = "/v1/models", .cancel_flag = &cancel_flag };

    try std.testing.expectError(error.Cancelled, resolver.resolveWithin(alloc, gated.provider(), input, "provider/model", .{}, 60_000));
    try std.testing.expectEqual(CapabilityResolverState.idle, resolver.state);

    cancel_flag.store(false, .seq_cst);
    gated.released.store(true, .seq_cst);
    const capabilities = try resolver.resolveWithin(alloc, gated.provider(), input, "provider/model", .{}, 60_000);
    try std.testing.expectEqual(@as(?u32, 256_000), capabilities.context_window);
    try std.testing.expectEqual(@as(usize, 1), gated.calls.load(.seq_cst));
    try std.testing.expect(!gated.saw_cancel.isSet());
}

test "completeRefresh returns when the catalog load finishes, not at the next poll" {
    const alloc = std.testing.allocator;
    const zio = io_mod.getIo();
    test_load_poll_ns = 60 * std.time.ns_per_s;
    defer test_load_poll_ns = null;
    test_load_waits_while_running.store(0, .monotonic);
    var gated: GatedCatalog = .{ .connects = true };
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);

    // Holds the load 50 ms. A loop that sleeps the old fixed 2 ms wakes about 25
    // times in it; a wait the finished load wakes begins once.
    const releaser = try gated.releaseAfter(50);
    defer releaser.join();
    const started = std.Io.Clock.Timestamp.now(zio, .awake);
    const capabilities = try resolver.resolveWithin(alloc, gated.provider(), .{ .endpoint = "/v1/models" }, "provider/model", .{}, 60_000);
    const elapsed_ms = started.durationTo(std.Io.Clock.Timestamp.now(zio, .awake)).raw.toMilliseconds();
    // Fails a wait that sleeps out the whole 60 s poll.
    try std.testing.expect(elapsed_ms < 5_000);
    // Fails the old loop, which slept a fixed 2 ms and never read the poll hook.
    try std.testing.expect(test_load_waits_while_running.load(.monotonic) <= 3);
    try std.testing.expectEqual(@as(?u32, 256_000), capabilities.context_window);
    try std.testing.expectEqual(CapabilityResolverState.ready, resolver.state);
}

test "completeRefresh in a cancelled task sleeps one poll, then adopts the load" {
    const alloc = std.testing.allocator;
    const zio = io_mod.getIo();
    const poll_ms = 300;
    test_load_poll_ns = poll_ms * std.time.ns_per_ms;
    defer test_load_poll_ns = null;
    test_load_waits_while_running.store(0, .monotonic);
    test_load_wait_cancelled.reset();
    var gated: GatedCatalog = .{ .connects = true };
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);

    const Task = struct {
        fn run(task_resolver: *CapabilityResolver, task_alloc: Allocator, catalog: *GatedCatalog) model_capabilities.ResolveError!model_capabilities.Capabilities {
            return task_resolver.resolveWithin(task_alloc, catalog.provider(), .{ .endpoint = "/v1/models" }, "provider/model", .{}, 60_000);
        }
    };
    const Releaser = struct {
        fn run(catalog: *GatedCatalog) void {
            const missed_cancel: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(test_load_wait_limit_ms), .clock = .awake } };
            // Released only once the cancelled wait returned, so the load
            // finishes during the branch's sleep. A plain thread is never
            // cancelled, and a missed cancel times out and still releases, so
            // the isSet check fails instead of hanging.
            test_load_wait_cancelled.waitTimeout(io_mod.getIo(), missed_cancel) catch {};
            catalog.released.store(true, .seq_cst);
        }
    };
    // Spawned before the task, so a failed spawn cannot free the resolver
    // while the task still uses it.
    const releaser = try std.Thread.spawn(.{}, Releaser.run, .{&gated});
    defer releaser.join();
    var task = try zio.concurrent(Task.run, .{ &resolver, alloc, &gated });
    const wait_began = loadWaitBeganForTest();
    const started = std.Io.Clock.Timestamp.now(zio, .awake);
    // std.Io answers only the task's first wait with `Canceled`, at once; the
    // branch then sleeps the whole poll, and the load finishes inside it.
    // Awaited before any check, so a failed check leaves no task running.
    const capabilities = try task.cancel(zio);
    const elapsed_ms = started.durationTo(std.Io.Clock.Timestamp.now(zio, .awake)).raw.toMilliseconds();
    try std.testing.expect(wait_began);
    try std.testing.expect(test_load_wait_cancelled.isSet());
    // Fails a branch that loops again without sleeping: it waits a second
    // round, which the load released at the cancel wakes.
    try std.testing.expectEqual(@as(u32, 1), test_load_waits_while_running.load(.monotonic));
    // Half a poll: the sleep runs on another clock than this measure.
    try std.testing.expect(elapsed_ms >= poll_ms / 2);
    try std.testing.expectEqual(@as(?u32, 256_000), capabilities.context_window);
    try std.testing.expectEqual(CapabilityResolverState.ready, resolver.state);
    try std.testing.expect(resolver.pending_load == null);
    // The adopted load waits in `abandoned_loads` to be joined outside the catalog lock.
    if (resolver.abandoned_loads) |load| try std.testing.expect(loadEndedForTest(load));
}

/// Loads `gated`'s catalog once through a provider with a refresh interval,
/// then lets the interval pass, so the next `refreshWithin` is due.
fn loadRefreshableCatalogForTest(
    alloc: Allocator,
    resolver: *CapabilityResolver,
    gated: *GatedCatalog,
) !model_catalog.Provider {
    var provider = gated.provider();
    provider.refresh_interval_ms = 60_000;
    gated.connects = true;
    gated.released.store(true, .seq_cst);
    try resolver.refreshWithin(alloc, provider, .{ .endpoint = "/v1/models" }, 60_000);
    try std.testing.expectEqual(CapabilityResolverState.ready, resolver.state);
    gated.released.store(false, .seq_cst);
    resolver.last_attempt_ms -= 60_000;
    return provider;
}

test "a due catalog refresh that never connects keeps the catalog after its wait" {
    const alloc = std.testing.allocator;
    var gated: GatedCatalog = .{};
    var resolver: CapabilityResolver = .{};
    // Frees the resolver, and joins its load, when a check fails before the
    // test frees it below. `deinit` may run only once.
    var resolver_freed = false;
    errdefer if (!resolver_freed) resolver.deinit(alloc);
    const provider = try loadRefreshableCatalogForTest(alloc, &resolver, &gated);
    gated.connects = false;

    try resolver.refreshWithin(alloc, provider, .{ .endpoint = "/v1/models" }, 20);
    try std.testing.expectEqual(CapabilityResolverState.ready, resolver.state);
    try std.testing.expectEqualStrings("provider/model", resolver.catalogEntries().?[0].id);
    try std.testing.expect(resolver.downFailure() == null);

    // The refresh given up on counts as this interval's attempt.
    try resolver.refreshWithin(alloc, provider, .{ .endpoint = "/v1/models" }, 60_000);
    resolver.deinit(alloc);
    resolver_freed = true;
    try std.testing.expectEqual(@as(usize, 2), gated.calls.load(.seq_cst));
    try std.testing.expect(gated.saw_cancel.isSet());
}

test "a due catalog refresh that connected is waited for past the wait and adopted" {
    const alloc = std.testing.allocator;
    var gated: GatedCatalog = .{};
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);
    const provider = try loadRefreshableCatalogForTest(alloc, &resolver, &gated);
    const due_since_ms = resolver.last_attempt_ms;

    // The request connects at once and the catalog answers well after the wait.
    const releaser = try gated.releaseAfter(300);
    defer releaser.join();
    try resolver.refreshWithin(alloc, provider, .{ .endpoint = "/v1/models" }, 50);
    try std.testing.expectEqual(CapabilityResolverState.ready, resolver.state);
    try std.testing.expect(resolver.last_attempt_ms > due_since_ms);
    try std.testing.expect(!gated.saw_cancel.isSet());
    try std.testing.expectEqual(@as(usize, 2), gated.calls.load(.seq_cst));
}

test "a catalog refresh after one given up on starts its own load and frees the one that ended" {
    const alloc = std.testing.allocator;
    var gated: GatedCatalog = .{};
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);
    const provider = try loadRefreshableCatalogForTest(alloc, &resolver, &gated);
    gated.connects = false;

    try resolver.refreshWithin(alloc, provider, .{ .endpoint = "/v1/models" }, 20);
    try std.testing.expect(loadEndedForTest(resolver.abandoned_loads.?));

    resolver.last_attempt_ms -= 60_000;
    try resolver.refreshWithin(alloc, provider, .{ .endpoint = "/v1/models" }, 20);
    // Only the second load is left; the testing allocator fails the test if
    // the first leaks.
    try std.testing.expect(resolver.abandoned_loads.?.next == null);
    try std.testing.expectEqual(@as(usize, 3), gated.calls.load(.seq_cst));
    try std.testing.expectEqualStrings("provider/model", resolver.catalogEntries().?[0].id);
}
