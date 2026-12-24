const std = @import("std");
const builtin = @import("builtin");
const credentials = @import("../auth/credentials.zig");
const oauth_transport = @import("../auth/oauth_transport.zig");
const secret = @import("../auth/secret.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const model_provider = @import("../config/model_provider.zig");
const model_catalog_cache = @import("../model_catalog_cache/model_catalog_cache.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const output_contracts = @import("../output/output_contracts.zig");
const model_catalog = @import("model_catalog.zig");
const model_catalog_metadata = @import("model_catalog_metadata.zig");
const token_pass_team = @import("token_pass_team.zig");
const disk_copies_supported = !@import("build_options").libfx_kernel and builtin.target.os.tag != .wasi and builtin.target.os.tag != .freestanding;

const Allocator = std.mem.Allocator;

const ResolveChatUrlFn = *const fn (?*anyopaque, []const u8) []const u8;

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
        /// A built-in list cannot confirm the credential or live model access.
        built_in: bool = false,
        /// Owned text for one line on stderr, such as why part of the list is
        /// missing, or null. The caller frees it.
        notice: ?[]u8 = null,
    },
    failure: model_catalog.FailedOutcome,
};

const FetchCliModelCatalogFn = *const fn (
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
    account_id: ?[]const u8 = null,
    previous_credential: ?[]const u8 = null,
    tenant: ?[]const u8,
    /// Setting it ends an in-flight lookup early with an error snapshot.
    cancel_flag: ?*std.atomic.Value(bool) = null,
};

const FetchCreditsFn = *const fn (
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

const CatalogSource = enum { none, disk_copy, live };

/// Ref-counted generation + leaf write mutex shared with disk-saving loads so
/// loads abandoned past `discardForExit` never UAF and stale loads never overwrite disk.
const CopyGeneration = struct {
    refs: std.atomic.Value(u32) = .init(1),
    /// Latest resolver generation; plain `u64` guarded by `save_mutex` because
    /// wasm32 lacks 64-bit atomics.
    value: u64 = 0,
    save_mutex: std.Io.Mutex = .init,
    /// Highest generation durably written to disk; guarded by `save_mutex`.
    last_written: u64 = 0,

    fn load(self: *CopyGeneration) u64 {
        const io = io_mod.getIo();
        self.save_mutex.lockUncancelable(io);
        defer self.save_mutex.unlock(io);
        return self.value;
    }

    fn store(self: *CopyGeneration, value: u64) void {
        const io = io_mod.getIo();
        self.save_mutex.lockUncancelable(io);
        defer self.save_mutex.unlock(io);
        self.value = value;
    }

    fn release(self: *CopyGeneration, alloc: Allocator) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) alloc.destroy(self);
    }
};

pub const CapabilityResolver = struct {
    catalog: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty,
    state: CapabilityResolverState = .idle,
    catalog_source: CatalogSource = .none,
    live_attempted: bool = false,
    last_attempt_ms: i64 = 0,
    requested_access: ?model_catalog.AccessMetadata = null,
    provider_id: ?model_provider.ProviderId = null,
    copy_home: ?[]const u8 = null,
    copy_generation: ?*CopyGeneration = null,
    /// A load `resolveWithin` or `refreshWithin` started whose wait was
    /// cancelled, kept for the next call to wait on.
    pending_load: ?*CatalogLoad = null,
    /// Loads given up on before they connected. Each runs until its own
    /// deadline; a later load frees the ones that ended, and `deinit` waits
    /// for the rest.
    abandoned_loads: ?*CatalogLoad = null,
    /// Why the last refresh failed, until one loads.
    last_failure: ?model_catalog.FailureCategory = null,
    /// Each load this resolver starts on its own thread writes one byte here
    /// when it ends, so an owner that waits for other input too, such as the
    /// ACP reader, wakes for it. The owner keeps the file open until `deinit`
    /// has joined every load; `snapshot` leaves it out.
    load_ended_fd: ?std.posix.fd_t = null,
    /// Held by `adopt` while it replaces the catalog, and by a reader on
    /// another thread for as long as it reads, such as ACP's reply to a mode
    /// change while a turn runs (`lockAdoption`). The thread that adopts
    /// reads without it.
    adoption_mutex: std.Io.Mutex = .init,
    /// Monotonic generation stamped on every started load, abandoned load,
    /// inline refresh, and owned-catalog adoption under `load_mutex` so a stale
    /// load whose `finishClaimedLoad` or `refreshIfDue` finishes late cannot
    /// overwrite a newer load or adoption.
    latest_generation: u64 = 0,
    /// Guards `pending_load`, `abandoned_loads`, `latest_generation`,
    /// `copy_generation`, `CatalogLoad.waiters`, and `CatalogLoad.claiming`.
    /// Strict lock order: `load_mutex -> adoption_mutex` and
    /// `load_mutex -> CopyGeneration.save_mutex` (`save_mutex` is a strict leaf
    /// lock, never nested with `adoption_mutex` or acquired before `load_mutex`).
    /// Never held across `waitLoadPoll`, `thread.join`, or network I/O.
    load_mutex: std.Io.Mutex = .init,

    pub fn deinit(self: *CapabilityResolver, alloc: Allocator) void {
        var copy_gen: ?*CopyGeneration = null;
        const to_free = blk: {
            self.load_mutex.lockUncancelable(io_mod.getIo());
            defer self.load_mutex.unlock(io_mod.getIo());
            if (self.pending_load) |load| {
                self.pending_load = null;
                if (!load.claiming) {
                    load.next = self.abandoned_loads;
                    self.abandoned_loads = load;
                }
            }
            const head = self.abandoned_loads;
            self.abandoned_loads = null;
            copy_gen = self.copy_generation;
            self.copy_generation = null;
            break :blk head;
        };
        discardLoadList(alloc, to_free);
        if (copy_gen) |gen| gen.release(alloc);
        model_catalog.freeModelCatalog(alloc, &self.catalog);
        self.catalog = .empty;
    }

    /// Cancels pending and abandoned catalog loads and waits up to
    /// `exit_discard_budget_ms` for them to end before returning. Any load
    /// still running (for example blocked in DNS) stays on `abandoned_loads`
    /// unjoined and unfreed so process exit never stalls or UAFs it (`RULES.md` R2.5).
    pub fn discardForExit(self: *CapabilityResolver, alloc: Allocator) void {
        self.discardWithin(alloc, exit_discard_budget_ms);
    }

    fn discardWithin(self: *CapabilityResolver, alloc: Allocator, budget_ms: i64) void {
        const io = io_mod.getIo();
        var copy_gen: ?*CopyGeneration = null;
        var remaining = blk: {
            self.load_mutex.lockUncancelable(io);
            defer self.load_mutex.unlock(io);
            copy_gen = self.copy_generation;
            self.copy_generation = null;
            if (self.pending_load) |load| {
                self.pending_load = null;
                if (!load.claiming) {
                    load.next = self.abandoned_loads;
                    self.abandoned_loads = load;
                }
            }
            var cursor = self.abandoned_loads;
            while (cursor) |load| : (cursor = load.next) {
                load.cancel_requested.store(true, .seq_cst);
            }
            const head = self.abandoned_loads;
            self.abandoned_loads = null;
            break :blk head;
        };
        const deadline_ms = io_mod.awakeMilliTimestamp() +| budget_ms;
        while (remaining != null) {
            var ended: ?*CatalogLoad = null;
            {
                self.load_mutex.lockUncancelable(io);
                defer self.load_mutex.unlock(io);
                var link = &remaining;
                while (link.*) |load| {
                    if (load.finished.load(.acquire) and load.waiters == 0) {
                        link.* = load.next;
                        load.next = ended;
                        ended = load;
                    } else {
                        link = &load.next;
                    }
                }
            }
            discardLoadList(alloc, ended);
            const head = remaining orelse break;
            const left_ms = deadline_ms - io_mod.awakeMilliTimestamp();
            if (left_ms <= 0) break;
            const step_ms = @min(left_ms, 10);
            head.done.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(step_ms), .clock = .awake } }) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => io_mod.sleep(@as(u64, @intCast(step_ms)) * std.time.ns_per_ms),
            };
        }
        if (remaining) |left| {
            self.load_mutex.lockUncancelable(io);
            defer self.load_mutex.unlock(io);
            var tail = left;
            while (tail.next) |next| tail = next;
            tail.next = self.abandoned_loads;
            self.abandoned_loads = left;
            debug_trace.logf("gateway", "model catalog load left running reason=process_exit", .{});
        }
        if (copy_gen) |gen| gen.release(alloc);
        model_catalog.freeModelCatalog(alloc, &self.catalog);
        self.catalog = .empty;
    }

    /// Keeps a copy of each fetched catalog under `home` (must outlive resolver).
    pub fn keepCopiesUnder(self: *CapabilityResolver, home: []const u8) void {
        self.copy_home = home;
    }

    /// Read-only adopt of a fresh saved copy while idle; never bumps `latest_generation`.
    pub fn adoptSavedCatalog(self: *CapabilityResolver, alloc: Allocator, home: []const u8, provider: model_catalog.Provider, endpoint: []const u8, access: credentials.CatalogAccess) bool {
        if (comptime !disk_copies_supported) return false;
        if (!self.isIdle()) return false;
        const requested = model_catalog.AccessMetadata.init(access);
        const scope = (provider.copyScope(alloc, endpoint, access) catch return false) orelse return false;
        defer alloc.free(scope);
        const name = model_catalog_cache.fileName(scope, requested);
        var copy = (model_catalog_cache.read(alloc, home, &name) catch return false) orelse return false;
        self.lockAdoption();
        defer self.unlockAdoption();
        if (self.state != .idle or copy.items.len == 0) {
            model_catalog.freeModelCatalog(alloc, &copy);
            return false;
        }
        self.catalog = copy;
        self.state = .ready;
        self.catalog_source = .disk_copy;
        self.requested_access = requested;
        self.provider_id = provider.provider_id;
        if (provider.provider_id == .gateway) token_pass_team.publishSavedCatalog(self.catalog.items);
        return true;
    }

    /// A copy of this resolver that a reader owns: it shares no memory with
    /// this one, so an adoption or refresh here leaves the copy as it was.
    /// A load in flight is not copied. The copy loads for itself if it is
    /// asked before anything loaded. Free it with `deinit`. A subagent's
    /// thread takes it while its parent's turn may adopt, so it copies under
    /// `lockAdoption`.
    pub fn snapshot(self: *CapabilityResolver, alloc: Allocator) Allocator.Error!CapabilityResolver {
        self.lockAdoption();
        defer self.unlockAdoption();
        return .{
            .catalog = try model_catalog.cloneModelCatalog(alloc, self.catalog.items),
            .state = self.state,
            .catalog_source = self.catalog_source,
            .live_attempted = self.live_attempted,
            .last_attempt_ms = self.last_attempt_ms,
            .requested_access = self.requested_access,
            .provider_id = self.provider_id,
            .last_failure = self.last_failure,
        };
    }

    /// Holds off `adopt` while the caller, on a thread other than the one
    /// that loads, reads the catalog and what it borrows from it. Call
    /// `unlockAdoption` when the reads end. Never hold it across a load.
    pub fn lockAdoption(self: *CapabilityResolver) void {
        self.adoption_mutex.lockUncancelable(io_mod.getIo());
    }

    pub fn unlockAdoption(self: *CapabilityResolver) void {
        self.adoption_mutex.unlock(io_mod.getIo());
    }

    fn isIdle(self: *const CapabilityResolver) bool {
        const mutex = @constCast(&self.adoption_mutex);
        mutex.lockUncancelable(io_mod.getIo());
        defer mutex.unlock(io_mod.getIo());
        return self.state == .idle;
    }

    /// Why the catalog is down, or null while it has entries or has not been
    /// asked yet.
    pub fn downFailure(self: *const CapabilityResolver) ?model_catalog.FailureCategory {
        const mutex = @constCast(&self.adoption_mutex);
        mutex.lockUncancelable(io_mod.getIo());
        defer mutex.unlock(io_mod.getIo());
        if (self.state != .failed) return null;
        return self.last_failure orelse .runtime;
    }

    fn retainCopyGenerationLocked(self: *CapabilityResolver, alloc: Allocator) Allocator.Error!*CopyGeneration {
        const gen = self.copy_generation orelse blk: {
            const created = try alloc.create(CopyGeneration);
            created.* = .{ .value = self.latest_generation };
            self.copy_generation = created;
            break :blk created;
        };
        _ = gen.refs.fetchAdd(1, .monotonic);
        return gen;
    }

    fn nextGenerationLocked(self: *CapabilityResolver) u64 {
        self.latest_generation += 1;
        if (self.copy_generation) |gen| gen.store(self.latest_generation);
        return self.latest_generation;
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
        const io = io_mod.getIo();
        const generation = blk: {
            var to_free: ?*CatalogLoad = null;
            defer discardLoadList(alloc, to_free);
            self.load_mutex.lockUncancelable(io);
            defer self.load_mutex.unlock(io);
            self.leaveLoadForOtherAccessLocked(provider, input.access, &to_free);
            break :blk self.latest_generation;
        };

        var result = model_catalog.fetchWithPublicFallback(provider, alloc, input);
        switch (result) {
            .failed => |failed| if (failed.failure.category == .cancellation) return error.Cancelled,
            .loaded => {},
        }
        var adopted = false;
        defer if (!adopted) freeFetchResult(alloc, &result);
        var locked = true;
        self.load_mutex.lockUncancelable(io);
        defer if (locked) self.load_mutex.unlock(io);
        if (generation != self.latest_generation) return;
        self.abandonPendingLoadLocked();
        const saved_gen = self.nextGenerationLocked();
        const copy_home: ?[]const u8 = if (comptime disk_copies_supported) self.copy_home else null;
        const encoded = if (copy_home != null) encodeCatalogCopy(alloc, provider, input.endpoint, input.access, &result) else null;
        defer if (encoded) |copy| alloc.free(copy.bytes);
        const copy_gen = if (encoded != null) self.retainCopyGenerationLocked(alloc) catch null else null;
        defer if (copy_gen) |g| g.release(alloc);
        adopted = true;
        try self.adopt(alloc, provider, requested, now, result);
        locked = false;
        self.load_mutex.unlock(io);
        if (copy_gen) |g| writeCatalogCopy(alloc, copy_home.?, &encoded.?, saved_gen, g, input.cancel_flag);
    }

    /// Whether the catalog needs a load for `requested` access at `now`: it
    /// never loaded, its access changed, or its refresh interval passed.
    fn loadDue(
        self: *const CapabilityResolver,
        provider: model_catalog.Provider,
        requested: model_catalog.AccessMetadata,
        now: i64,
    ) bool {
        const mutex = @constCast(&self.adoption_mutex);
        mutex.lockUncancelable(io_mod.getIo());
        defer mutex.unlock(io_mod.getIo());
        return self.loadDueLocked(provider, requested, now);
    }

    fn loadDueLocked(
        self: *const CapabilityResolver,
        provider: model_catalog.Provider,
        requested: model_catalog.AccessMetadata,
        now: i64,
    ) bool {
        if (self.catalog_source == .disk_copy and !self.live_attempted) return true;
        const expired = if (provider.refresh_interval_ms) |interval|
            now < self.last_attempt_ms or now - self.last_attempt_ms >= interval
        else
            false;
        return self.state == .idle or self.accessChangedLocked(provider, requested) or expired;
    }

    fn accessChangedLocked(
        self: *const CapabilityResolver,
        provider: model_catalog.Provider,
        requested: model_catalog.AccessMetadata,
    ) bool {
        return !std.meta.eql(self.provider_id, provider.provider_id) or
            self.requested_access == null or !std.meta.eql(self.requested_access.?, requested);
    }

    pub const CatalogHold = enum { any, live };

    /// Whether the catalog loaded, or its load failed, for `provider` and
    /// `access`, so a request for them has its answer without a first load.
    /// `.any` includes an unverified saved disk copy; `.live` requires a live
    /// load attempt.
    pub fn holdsCatalogFor(
        self: *const CapabilityResolver,
        provider: model_catalog.Provider,
        access: credentials.CatalogAccess,
        kind: CatalogHold,
    ) bool {
        const mutex = @constCast(&self.adoption_mutex);
        mutex.lockUncancelable(io_mod.getIo());
        defer mutex.unlock(io_mod.getIo());
        const base = self.state != .idle and !self.accessChangedLocked(provider, .init(access));
        return switch (kind) {
            .any => base,
            .live => base and self.live_attempted,
        };
    }

    /// Whether `refreshWithin` for `provider` and `access` loads the catalog
    /// now, rather than returning at once.
    pub fn refreshDue(self: *const CapabilityResolver, provider: model_catalog.Provider, access: credentials.CatalogAccess) bool {
        return self.loadDue(provider, .init(access), model_catalog.clockMs());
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
        self.lockAdoption();
        defer self.unlockAdoption();
        const access_changed = self.accessChangedLocked(provider, requested);
        const loaded = switch (result) {
            .loaded => |loaded| loaded,
            .failed => |failed| {
                if (failed.failure.category == .cancellation) return error.Cancelled;
                self.live_attempted = true;
                self.last_attempt_ms = attempt_ms;
                self.requested_access = requested;
                self.provider_id = provider.provider_id;
                self.last_failure = failed.failure.category;
                if (access_changed) {
                    if (self.catalog.items.len > 0) debug_trace.logf("gateway", "dropping model catalog after access changed entries={d}", .{self.catalog.items.len});
                    model_catalog.freeModelCatalog(alloc, &self.catalog);
                    self.catalog = .empty;
                    self.catalog_source = .none;
                    publishTokenPassModels(provider, self.catalog.items);
                }
                if (self.catalog.items.len == 0) {
                    self.state = .failed;
                    self.catalog_source = .none;
                }
                debug_trace.logf("gateway", "model catalog refresh failed category={t} retained={}", .{ failed.failure.category, self.state == .ready });
                return;
            },
        };
        model_catalog.freeModelCatalog(alloc, &self.catalog);
        self.catalog = loaded.catalog;
        publishTokenPassModels(provider, self.catalog.items);
        self.state = .ready;
        self.catalog_source = .live;
        self.live_attempted = true;
        self.last_attempt_ms = attempt_ms;
        self.requested_access = requested;
        self.provider_id = provider.provider_id;
        self.last_failure = null;
    }

    /// `resolve` for a caller that must not wait out a first load that cannot
    /// reach the catalog. The load runs as `loadWithin` describes; when it is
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
        // A load for other access, such as one before sign-in that failed for
        // want of a credential, is not the answer for this access.
        if (!self.holdsCatalogFor(provider, input.access, .live)) try self.loadWithin(alloc, provider, input, wait_ms, .first_load);
        return self.resolve(alloc, provider, input, model, fallback);
    }

    fn startPendingLoadLocked(self: *CapabilityResolver, alloc: Allocator, provider: model_catalog.Provider, input: model_catalog.FetchInput) !*CatalogLoad {
        const home: ?[]const u8 = if (comptime disk_copies_supported) self.copy_home else null;
        const copy_gen = if (home != null) try self.retainCopyGenerationLocked(alloc) else null;
        errdefer if (copy_gen) |gen| gen.release(alloc);
        const started = try CatalogLoad.start(alloc, provider, input, self.load_ended_fd, self.latest_generation + 1, home, copy_gen);
        _ = self.nextGenerationLocked();
        return started;
    }

    /// Starts the load that `resolveWithin` or `refreshWithin` would run, on
    /// its own thread, and returns at once. Their next call waits on it, from
    /// its start, as `loadWithin` describes. It starts nothing when the
    /// catalog needs no load, a load for the same access already runs, or the
    /// provider loads only on the caller's thread; the next call then loads
    /// as before. A load for another provider or access is left first.
    pub fn startLoad(
        self: *CapabilityResolver,
        alloc: Allocator,
        provider: model_catalog.Provider,
        input: model_catalog.FetchInput,
    ) void {
        if (comptime builtin.single_threaded) return;
        if (!provider.reports_connection) return;
        if (!self.loadDue(provider, .init(input.access), model_catalog.clockMs())) return;
        var to_free: ?*CatalogLoad = null;
        defer discardLoadList(alloc, to_free);
        self.load_mutex.lockUncancelable(io_mod.getIo());
        defer self.load_mutex.unlock(io_mod.getIo());
        self.leaveLoadForOtherAccessLocked(provider, input.access, &to_free);
        if (self.pending_load != null) return;
        if (!self.loadDue(provider, .init(input.access), model_catalog.clockMs())) return;
        self.pending_load = self.startPendingLoadLocked(alloc, provider, input) catch |err| {
            debug_trace.logf("gateway", "model catalog load not started early err={s}", .{@errorName(err)});
            return;
        };
    }

    /// Whether the first load runs, from `startLoad` or a wait that was
    /// cancelled, and nothing has loaded yet.
    fn firstLoadRunning(self: *const CapabilityResolver) bool {
        const mutex = @constCast(&self.load_mutex);
        mutex.lockUncancelable(io_mod.getIo());
        defer mutex.unlock(io_mod.getIo());
        if (self.pending_load == null) return false;
        return self.isIdle();
    }

    /// Whether a load started on its own thread still runs.
    pub fn loadRunning(self: *const CapabilityResolver) bool {
        const mutex = @constCast(&self.load_mutex);
        mutex.lockUncancelable(io_mod.getIo());
        defer mutex.unlock(io_mod.getIo());
        const load = self.pending_load orelse return false;
        return !load.finished.load(.acquire);
    }

    /// Whether a load ended that nothing has taken yet (`adoptEndedLoad`).
    pub fn loadEnded(self: *const CapabilityResolver) bool {
        const mutex = @constCast(&self.load_mutex);
        mutex.lockUncancelable(io_mod.getIo());
        defer mutex.unlock(io_mod.getIo());
        const load = self.pending_load orelse return false;
        return load.finished.load(.acquire);
    }

    /// Joins and adopts a `load` already marked `claiming = true` (with
    /// `load.waiters == 0`), keeping `self.pending_load == load` until `adopt`
    /// completes so concurrent `loadWithin` waiters do not return before the
    /// adopted state is visible under `adoption_mutex`. Never holds `load_mutex`
    /// across `thread.join`; re-acquires `load_mutex` before `adopt` (lock order
    /// `load_mutex -> adoption_mutex`). Returns `false` after discarding the
    /// result if a newer generation has superseded `load`, or `true` when `load`
    /// is adopted.
    fn finishClaimedLoad(
        self: *CapabilityResolver,
        alloc: Allocator,
        provider: model_catalog.Provider,
        load: *CatalogLoad,
        requested: model_catalog.AccessMetadata,
        started_ms: i64,
    ) model_capabilities.ResolveError!bool {
        defer load.destroy(alloc);
        var result = load.joinAndTake();
        var adopted = false;
        defer if (!adopted) freeFetchResult(alloc, &result);
        const io = io_mod.getIo();
        self.load_mutex.lockUncancelable(io);
        defer {
            if (self.pending_load == load) self.pending_load = null;
            self.load_mutex.unlock(io);
        }
        if (load.generation < self.latest_generation) return false;
        adopted = true;
        try self.adopt(alloc, provider, requested, started_ms, result);
        return true;
    }

    /// Takes the result of a load for `provider` and `access` that has
    /// ended, without waiting and without starting one. Returns whether it
    /// took one (false when none ended or the load was superseded by a newer
    /// generation). A cancelled load counts as failed.
    pub fn adoptEndedLoad(
        self: *CapabilityResolver,
        alloc: Allocator,
        provider: model_catalog.Provider,
        access: credentials.CatalogAccess,
    ) bool {
        const Claimed = struct {
            load: *CatalogLoad,
            requested: model_catalog.AccessMetadata,
            started_ms: i64,
        };
        const io = io_mod.getIo();
        var to_free: ?*CatalogLoad = null;
        const taken: ?Claimed = blk: {
            self.load_mutex.lockUncancelable(io);
            var locked = true;
            defer if (locked) self.load_mutex.unlock(io);
            while (true) {
                self.collectEndedAbandonedLocked(&to_free);
                const pending = self.pending_load orelse break :blk null;
                if (!pending.finished.load(.acquire) or !pending.serves(provider, access)) break :blk null;
                if (pending.claiming) {
                    self.load_mutex.unlock(io);
                    locked = false;
                    discardLoadList(alloc, to_free);
                    to_free = null;
                    // Another caller already claimed this finished load and is
                    // completing `adopt`; yield until it clears `pending_load`
                    // so a subsequent `available()` read observes the adoption.
                    std.Thread.yield() catch {};
                    self.load_mutex.lockUncancelable(io);
                    locked = true;
                    continue;
                }
                if (pending.waiters > 0) break :blk null;
                pending.claiming = true;
                break :blk .{
                    .load = pending,
                    .requested = model_catalog.AccessMetadata.init(pending.input.access),
                    .started_ms = pending.started_ms,
                };
            }
        };
        discardLoadList(alloc, to_free);
        const claimed = taken orelse return false;
        // A load that ended cancelled is not adopted, as after any wait.
        return self.finishClaimedLoad(alloc, provider, claimed.load, claimed.requested, claimed.started_ms) catch blk: {
            debug_trace.logf("gateway", "model catalog load ended cancelled", .{});
            break :blk true;
        };
    }

    /// The loaded catalog when it is `provider`'s, else null: a catalog
    /// loaded for another provider does not list this one's models.
    pub fn catalogEntriesFor(self: *const CapabilityResolver, provider: model_provider.ProviderId) ?[]const model_catalog.ModelCatalogEntry {
        const held = self.provider_id orelse return null;
        if (!std.meta.eql(held, provider)) return null;
        return self.catalogEntries();
    }

    /// `refreshIfDue` for a caller that must not wait out a refresh that
    /// cannot reach the catalog. A due load runs as `loadWithin` describes;
    /// one given up on fails as any failed refresh does, so the catalog
    /// already loaded for the same access stays in use until the next
    /// refresh is due.
    const LoadTrigger = enum {
        first_load,
        refresh,
    };

    pub fn refreshWithin(
        self: *CapabilityResolver,
        alloc: Allocator,
        provider: model_catalog.Provider,
        input: model_catalog.FetchInput,
        wait_ms: i64,
    ) model_capabilities.ResolveError!void {
        if (!self.loadDue(provider, .init(input.access), model_catalog.clockMs())) return;
        try self.loadWithin(alloc, provider, input, wait_ms, .refresh);
    }

    /// Loads the catalog on a thread of its own, because on a dead network
    /// the load can sit in a DNS lookup that std.Io cannot cut short until
    /// the system resolver gives up. When its request still has no
    /// connection `wait_ms` after the load started, the load counts as a
    /// transport failure; it is cancelled, never adopted, and freed once it
    /// ends. A load whose request has connected is waited for until it ends,
    /// within its own deadline, so a slow link still gets the catalog. A
    /// provider that does not report its connection loads inline, as
    /// `refreshIfDue` does. A cancelled wait leaves the load running for the
    /// next call. A cancelled load's request walks away from a lookup that
    /// still hangs (`gateway_client.openRequestOnJob`), so freeing the load
    /// at shutdown does not wait the lookup out.
    fn loadWithin(
        self: *CapabilityResolver,
        alloc: Allocator,
        provider: model_catalog.Provider,
        input: model_catalog.FetchInput,
        wait_ms: i64,
        trigger: LoadTrigger,
    ) model_capabilities.ResolveError!void {
        if (comptime builtin.single_threaded) return self.refreshIfDue(alloc, provider, input);
        if (!provider.reports_connection) {
            self.leaveLoadForOtherAccess(alloc, provider, input.access);
            return self.refreshIfDue(alloc, provider, input);
        }
        const io = io_mod.getIo();
        const kind: []const u8 = if (self.isIdle()) "first load" else "refresh";
        var to_free: ?*CatalogLoad = null;
        defer discardLoadList(alloc, to_free);
        var locked = true;
        self.load_mutex.lockUncancelable(io);
        defer if (locked) self.load_mutex.unlock(io);
        self.leaveLoadForOtherAccessLocked(provider, input.access, &to_free);
        const load = self.pending_load orelse started: {
            const needed = switch (trigger) {
                .first_load => !self.holdsCatalogFor(provider, input.access, .live),
                .refresh => self.loadDue(provider, .init(input.access), model_catalog.clockMs()),
            };
            if (!needed) return;
            const started = self.startPendingLoadLocked(alloc, provider, input) catch |err| {
                self.load_mutex.unlock(io);
                locked = false;
                debug_trace.logf("gateway", "model catalog {s} runs inline err={s}", .{ kind, @errorName(err) });
                return self.refreshIfDue(alloc, provider, input);
            };
            self.pending_load = started;
            break :started started;
        };
        const started_ms = load.started_ms;
        const requested = model_catalog.AccessMetadata.init(load.input.access);
        if (!load.finished.load(.acquire)) debug_trace.logf("gateway", "model catalog {s} wait started", .{kind});
        while (true) {
            if (self.pending_load != load) return;
            if (load.finished.load(.acquire)) {
                if (load.waiters > 0 or load.claiming) {
                    self.load_mutex.unlock(io);
                    locked = false;
                    discardLoadList(alloc, to_free);
                    to_free = null;
                    // A failed yield only re-checks `waiters`/`claiming` on the next iteration.
                    std.Thread.yield() catch {};
                    self.load_mutex.lockUncancelable(io);
                    locked = true;
                    continue;
                }
                load.claiming = true;
                self.load_mutex.unlock(io);
                locked = false;
                _ = try self.finishClaimedLoad(alloc, provider, load, requested, started_ms);
                return;
            }
            if (input.cancel_flag) |flag| {
                if (flag.load(.seq_cst)) return error.Cancelled;
            }
            const waited_ms = model_catalog.clockMs() - started_ms;
            if (waited_ms >= wait_ms and !load.connected.load(.acquire)) {
                if (load.generation == self.latest_generation) {
                    // Adopt the transport failure before clearing `pending_load`
                    // (lock order `load_mutex -> adoption_mutex`) so concurrent
                    // waiters observe `.failed` instead of triggering a duplicate load.
                    // `.transport` is never `.cancellation`, so `adopt` cannot return `Cancelled`.
                    self.adopt(alloc, provider, requested, started_ms, .{ .failed = .{
                        .access = requested,
                        .anonymous_fallback_used = false,
                        .failure = .{ .category = .transport },
                    } }) catch unreachable;
                }
                self.abandonPendingLoadLocked();
                self.load_mutex.unlock(io);
                locked = false;
                debug_trace.logf("gateway", "model catalog {s} abandoned before it connected waited_ms={d}", .{ kind, waited_ms });
                return;
            }
            load.waiters += 1;
            self.load_mutex.unlock(io);
            locked = false;
            discardLoadList(alloc, to_free);
            to_free = null;
            if (builtin.is_test) _ = test_load_waits_while_running.fetchAdd(1, .monotonic);
            waitLoadPoll(load);
            self.load_mutex.lockUncancelable(io);
            locked = true;
            load.waiters -= 1;
            self.collectEndedAbandonedLocked(&to_free);
        }
    }

    /// Leaves a pending load started for another provider or access, such as
    /// by `startLoad`: it would answer for the wrong catalog. Every call that
    /// loads or adopts a catalog leaves it first, also for a provider that
    /// loads on the caller's thread. It also frees the loads left before that
    /// have ended, so a long-lived server does not keep each until `deinit`.
    fn leaveLoadForOtherAccess(self: *CapabilityResolver, alloc: Allocator, provider: model_catalog.Provider, access: credentials.CatalogAccess) void {
        var to_free: ?*CatalogLoad = null;
        {
            self.load_mutex.lockUncancelable(io_mod.getIo());
            defer self.load_mutex.unlock(io_mod.getIo());
            self.leaveLoadForOtherAccessLocked(provider, access, &to_free);
        }
        discardLoadList(alloc, to_free);
    }

    fn leaveLoadForOtherAccessLocked(self: *CapabilityResolver, provider: model_catalog.Provider, access: credentials.CatalogAccess, to_free: *?*CatalogLoad) void {
        self.collectEndedAbandonedLocked(to_free);
        const pending = self.pending_load orelse return;
        if (pending.serves(provider, access)) return;
        const kind: []const u8 = if (self.isIdle()) "first load" else "refresh";
        debug_trace.logf("gateway", "model catalog {s} left: started for another provider or access", .{kind});
        self.abandonPendingLoadLocked();
    }

    /// Cancels the pending load and keeps it until it ends, unadopted.
    fn abandonPendingLoadLocked(self: *CapabilityResolver) void {
        const load = self.pending_load orelse return;
        load.cancel_requested.store(true, .seq_cst);
        self.pending_load = null;
        _ = self.nextGenerationLocked();
        // A claimed load is exclusively owned by `finishClaimedLoad`, which
        // joins and destroys it once `adopt` finishes.
        if (load.claiming) return;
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

    fn collectEndedAbandonedLocked(self: *CapabilityResolver, to_free: *?*CatalogLoad) void {
        var link = &self.abandoned_loads;
        while (link.*) |load| {
            if (load.finished.load(.acquire) and load.waiters == 0) {
                link.* = load.next;
                load.next = to_free.*;
                to_free.* = load;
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
        if (!self.holdsCatalogFor(provider, input.access, .live)) {
            try self.refreshIfDue(alloc, provider, input);
        }

        self.lockAdoption();
        defer self.unlockAdoption();
        if (self.state == .failed) {
            debug_trace.logf(
                "gateway",
                "model catalog lookup outcome=cache_failed model={s}",
                .{model},
            );
            return fallback;
        }
        if (model_catalog.findEntry(self.catalog.items, model)) |entry| {
            debug_trace.logf(
                "gateway",
                "model catalog lookup outcome=ready_hit model={s}",
                .{model},
            );
            return model_capabilities.mergeCapabilities(
                fallback,
                model_catalog_metadata.fromCatalogEntry(entry.*),
            );
        }
        debug_trace.logf(
            "gateway",
            "model catalog lookup outcome=missing_entry model={s}",
            .{model},
        );
        return fallback;
    }

    /// Callers reading concurrently with `adopt` on another thread must hold
    /// `lockAdoption` (this method does not lock `adoption_mutex` because ACP's
    /// `writeConfigOptions` calls it while already holding `lockAdoption`).
    pub fn available(
        self: *const CapabilityResolver,
        model: []const u8,
        fallback: model_capabilities.Capabilities,
    ) model_capabilities.Capabilities {
        if (self.state == .ready) {
            if (model_catalog.findEntry(self.catalog.items, model)) |entry| {
                return model_capabilities.mergeCapabilities(
                    fallback,
                    model_catalog_metadata.fromCatalogEntry(entry.*),
                );
            }
        }
        return fallback;
    }

    pub fn catalogEntries(self: *const CapabilityResolver) ?[]const model_catalog.ModelCatalogEntry {
        if (self.state != .ready or self.catalog_source != .live) return null;
        return self.catalog.items;
    }

    /// Borrows the listed id that represents this selection, including aliases.
    pub fn listedModelId(self: *const CapabilityResolver, model: []const u8) ?[]const u8 {
        const entries = self.catalogEntries() orelse return null;
        const entry = model_catalog.findEntry(entries, model) orelse return null;
        return entry.id;
    }

    /// Whether the catalog answered, so it can name the models it lists and
    /// what each supports: the one rule for every check that depends on it.
    /// An idle, failed or given-up catalog did not answer.
    pub fn answered(self: *const CapabilityResolver) bool {
        return self.catalogEntries() != null;
    }

    pub fn adoptOwnedCatalog(
        self: *CapabilityResolver,
        alloc: Allocator,
        provider: model_catalog.Provider,
        access: credentials.CatalogAccess,
        owned_catalog: *std.ArrayList(model_catalog.ModelCatalogEntry),
    ) void {
        var to_free: ?*CatalogLoad = null;
        defer discardLoadList(alloc, to_free);
        const io = io_mod.getIo();
        self.load_mutex.lockUncancelable(io);
        defer self.load_mutex.unlock(io);
        self.leaveLoadForOtherAccessLocked(provider, access, &to_free);
        self.abandonPendingLoadLocked();
        _ = self.nextGenerationLocked();
        self.lockAdoption();
        defer self.unlockAdoption();
        model_catalog.freeModelCatalog(alloc, &self.catalog);
        self.catalog = owned_catalog.*;
        owned_catalog.* = .empty;
        publishTokenPassModels(provider, self.catalog.items);
        self.state = .ready;
        self.catalog_source = .live;
        self.live_attempted = true;
        self.last_attempt_ms = model_catalog.clockMs();
        self.requested_access = .init(access);
        self.provider_id = provider.provider_id;
        self.last_failure = null;
    }
};

/// Hands an AI Gateway catalog's Token Pass marks to `token_pass_team`, for
/// `fx ask` and ACP, which resolve models through this catalog. Another
/// provider's catalog says nothing about the AI Gateway team.
fn publishTokenPassModels(provider: model_catalog.Provider, entries: []const model_catalog.ModelCatalogEntry) void {
    if (provider.provider_id != .gateway) return;
    token_pass_team.publishCatalog(entries);
}

/// How long a request waits for a model catalog load to connect, for
/// `CapabilityResolver.resolveWithin` and `refreshWithin`. A healthy network
/// connects well within this, and a connected load is waited for until it
/// ends. On a dead network the load would hold the request until its DNS
/// lookup or connect timed out, 20 to 30 seconds, before the request could
/// go on.
pub const catalog_connect_wait_ms: i64 = 2_000;
/// Maximum time `CapabilityResolver.discardForExit` waits for cancelled
/// catalog loads before leaving any still-running thread to end with the
/// process (`RULES.md` R2.5).
const exit_discard_budget_ms: i64 = 500;

/// How often `CapabilityResolver.loadWithin` checks its cancel flag and connect
/// wait while a load runs.
const load_poll_ns = 2 * std.time.ns_per_ms;
var test_load_poll_ns: ?u64 = null;
/// Waits `CapabilityResolver.loadWithin` began while its load still ran.
var test_load_waits_while_running: std.atomic.Value(u32) = .init(0);
/// Set when a wait in `CapabilityResolver.waitLoadPoll` returned `Canceled`.
var test_load_wait_cancelled: std.Io.Event = .unset;
/// How long a test waits for `CapabilityResolver.loadWithin` to wait, or for
/// its wait to be cancelled, before it fails.
const test_load_wait_limit_ms: i64 = 3_000;
/// How long a `GatedCatalog` fetch waits for its release before it fails.
/// Longer than every test wait, so the test's own check fails first; it only
/// keeps a catalog that is never released from hanging the thread that joins
/// its load.
const gated_catalog_hold_limit_ms: i64 = 2 * test_load_wait_limit_ms;

/// Whether `load` is still on `resolver`'s list of loads left for other
/// access. Compares addresses only, so `load` may be freed.
fn abandonedHoldsForTest(resolver: *const CapabilityResolver, load: *const CatalogLoad) bool {
    const mutex = @constCast(&resolver.load_mutex);
    mutex.lockUncancelable(io_mod.getIo());
    defer mutex.unlock(io_mod.getIo());
    var link = resolver.abandoned_loads;
    while (link) |left| : (link = left.next) {
        if (left == load) return true;
    }
    return false;
}

/// Waits until `load` ended, for at most `test_load_wait_limit_ms`. Returns
/// whether it ended.
fn loadEndedForTest(load: *CatalogLoad) bool {
    const limit: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(test_load_wait_limit_ms), .clock = .awake } };
    // A plain test thread is never cancelled, and a timeout leaves the
    // caller's check to fail.
    load.done.waitTimeout(io_mod.getIo(), limit) catch {};
    return load.finished.load(.acquire);
}

/// Yields until `CapabilityResolver.loadWithin` began a wait, for at most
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

/// A catalog load on a thread of its own. It owns copies of the access and
/// endpoint, because the caller's credential can be replaced while the load
/// runs, and its own cancel and connection flags.
const CatalogLoad = struct {
    provider: model_catalog.Provider,
    input: model_catalog.FetchInput,
    started_ms: i64,
    /// Monotonic generation assigned under `CapabilityResolver.load_mutex` when started.
    generation: u64,
    cancel_requested: std.atomic.Value(bool) = .init(false),
    /// Set by the provider once the load's request has a connection.
    connected: std.atomic.Value(bool) = .init(false),
    finished: std.atomic.Value(bool) = .init(false),
    /// Set after `finished`, to wake `CapabilityResolver.loadWithin`.
    done: std.Io.Event = .unset,
    /// Set before `finished`; owns any loaded catalog.
    result: model_catalog.FetchResult = undefined,
    thread: std.Thread = undefined,
    /// The next load in `CapabilityResolver.abandoned_loads`.
    next: ?*CatalogLoad = null,
    /// Threads currently waiting in `waitLoadPoll`, guarded by `load_mutex`.
    waiters: u32 = 0,
    /// True once one caller took exclusive ownership to join and adopt this
    /// load via `finishClaimedLoad`, guarded by `load_mutex`.
    claiming: bool = false,
    /// `CapabilityResolver.load_ended_fd` when the load started.
    ended_fd: ?std.posix.fd_t,
    /// Owned duplicate of `copy_home` and retained generation (safe past `discardForExit`).
    copy_home: ?[]u8 = null,
    copy_generation: ?*CopyGeneration = null,

    fn start(alloc: Allocator, provider: model_catalog.Provider, input: model_catalog.FetchInput, ended_fd: ?std.posix.fd_t, generation: u64, copy_home: ?[]const u8, copy_generation: ?*CopyGeneration) !*CatalogLoad {
        const load = try alloc.create(CatalogLoad);
        errdefer alloc.destroy(load);
        const endpoint = try alloc.dupe(u8, input.endpoint);
        errdefer alloc.free(endpoint);
        const access = try dupeCatalogAccess(alloc, input.access);
        errdefer freeCatalogAccess(alloc, access);
        const owned_home = if (copy_home) |home| try alloc.dupe(u8, home) else null;
        errdefer if (owned_home) |home| alloc.free(home);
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
            .ended_fd = ended_fd,
            .copy_home = owned_home,
            .copy_generation = copy_generation,
        };
        load.thread = try std.Thread.spawn(.{}, run, .{ load, alloc });
        return load;
    }

    fn run(self: *CatalogLoad, alloc: Allocator) void {
        self.result = model_catalog.fetchWithPublicFallback(self.provider, alloc, self.input);
        if (self.copy_home) |home| {
            if (!self.cancel_requested.load(.seq_cst) and self.copy_generation.?.load() <= self.generation) {
                if (encodeCatalogCopy(alloc, self.provider, self.input.endpoint, self.input.access, &self.result)) |copy| {
                    defer alloc.free(copy.bytes);
                    writeCatalogCopy(alloc, home, &copy, self.generation, self.copy_generation.?, &self.cancel_requested);
                }
            }
        }
        const ended_fd = self.ended_fd;
        self.finished.store(true, .release);
        // Safe: the waiter frees the load only after joining this thread.
        self.done.set(io_mod.getIo());
        // The owner keeps the file open until it joined this thread. A write
        // that fails finds the pipe full, which already holds a wake.
        if (ended_fd) |fd| _ = std.c.write(fd, &[1]u8{0}, 1);
    }

    fn serves(self: *const CatalogLoad, provider: model_catalog.Provider, access: credentials.CatalogAccess) bool {
        return std.meta.eql(self.provider.provider_id, provider.provider_id) and
            std.meta.eql(model_catalog.AccessMetadata.init(self.input.access), model_catalog.AccessMetadata.init(access));
    }

    /// Joins a finished load and returns its result without freeing `self`.
    fn joinAndTake(self: *CatalogLoad) model_catalog.FetchResult {
        self.thread.join();
        return self.result;
    }

    /// Cancels the load, waits for it, and frees it with anything it loaded.
    fn discard(self: *CatalogLoad, alloc: Allocator) void {
        self.cancel_requested.store(true, .seq_cst);
        self.thread.join();
        freeFetchResult(alloc, &self.result);
        self.destroy(alloc);
    }

    fn destroy(self: *CatalogLoad, alloc: Allocator) void {
        if (self.copy_home) |home| alloc.free(home);
        if (self.copy_generation) |gen| gen.release(alloc);
        freeCatalogAccess(alloc, self.input.access);
        alloc.free(self.input.endpoint);
        alloc.destroy(self);
    }
};

const EncodedCopy = struct { name: model_catalog_cache.FileName, bytes: []u8 };

fn encodeCatalogCopy(alloc: Allocator, provider: model_catalog.Provider, endpoint: []const u8, access: credentials.CatalogAccess, result: *const model_catalog.FetchResult) ?EncodedCopy {
    if (comptime !disk_copies_supported) return null;
    if (result.* != .loaded) return null;
    const loaded = result.loaded;
    const requested = model_catalog.AccessMetadata.init(access);
    if (loaded.provenance.anonymous_fallback_used or loaded.catalog.items.len == 0 or !std.meta.eql(loaded.provenance.access, requested)) return null;
    const scope = (provider.copyScope(alloc, endpoint, access) catch return null) orelse return null;
    defer alloc.free(scope);
    const bytes = model_catalog_cache.encodeAlloc(alloc, loaded.catalog.items) catch return null;
    return .{ .name = model_catalog_cache.fileName(scope, requested), .bytes = bytes };
}

fn writeCatalogCopy(alloc: Allocator, home: []const u8, copy: *const EncodedCopy, generation: u64, copy_gen: *CopyGeneration, cancel_requested: ?*const std.atomic.Value(bool)) void {
    if (comptime !disk_copies_supported) return;
    if (cancel_requested) |flag| if (flag.load(.seq_cst)) return;
    const io = io_mod.getIo();
    copy_gen.save_mutex.lockUncancelable(io);
    defer copy_gen.save_mutex.unlock(io);
    if (copy_gen.value > generation or copy_gen.last_written >= generation) return;
    if (cancel_requested) |flag| if (flag.load(.seq_cst)) return;
    model_catalog_cache.writeBytes(alloc, home, &copy.name, copy.bytes) catch |err| {
        debug_trace.logf("gateway", "model catalog copy not saved err={s}", .{@errorName(err)});
        return;
    };
    copy_gen.last_written = generation;
}

fn freeFetchResult(alloc: Allocator, result: *model_catalog.FetchResult) void {
    switch (result.*) {
        .loaded => |*loaded| {
            debug_trace.logf("gateway", "model catalog load discarded entries={d}", .{loaded.catalog.items.len});
            model_catalog.freeModelCatalog(alloc, &loaded.catalog);
        },
        .failed => {},
    }
}

fn discardLoadList(alloc: Allocator, list: ?*CatalogLoad) void {
    var cursor = list;
    while (cursor) |load| {
        cursor = load.next;
        load.discard(alloc);
    }
}

/// Returns `access` with its credential, team, and account copied; free it
/// with `freeCatalogAccess`.
pub fn dupeCatalogAccess(alloc: Allocator, access: credentials.CatalogAccess) Allocator.Error!credentials.CatalogAccess {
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

pub fn freeCatalogAccess(alloc: Allocator, access: credentials.CatalogAccess) void {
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
        /// Fails as an authentication error without a credential, as Codex,
        /// Grok and an auth-required Gateway catalog do, and is ready with one.
        needs_credential,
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
        if (self.outcome == .needs_credential and input.access.authorizationCredential() == null) {
            return .{ .failure = .{ .category = .authentication, .http_status = .unauthorized } };
        }
        switch (self.outcome) {
            .cancelled => return .{ .failure = .{ .category = .cancellation } },
            .unavailable => return .{ .failure = .{ .category = .transport } },
            .authenticated_rejected_then_ready => unreachable,
            .ready, .needs_credential => {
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

test "capability refresh reloads and drops stale catalog when account, team, or static key changes" {
    const alloc = std.testing.allocator;
    const acct_1 = credentials.catalogAccessForCredentialAndAccount(.fx_login, "token-a", "team_1", "acct_test_1");
    const acct_2 = credentials.catalogAccessForCredentialAndAccount(.fx_login, "token-a", "team_1", "acct_test_2");
    const team_2 = credentials.catalogAccessForCredentialAndAccount(.fx_login, "token-a", "team_2", "acct_test_1");
    const refreshed_token = credentials.catalogAccessForCredentialAndAccount(.fx_login, "token-b", "team_1", "acct_test_1");
    const api_key_a = credentials.catalogAccessForCredentialAndAccount(.ai_gateway_api_key, "key-a", null, null);
    const api_key_b = credentials.catalogAccessForCredentialAndAccount(.ai_gateway_api_key, "key-b", null, null);

    var fake = FakeCatalog{ .outcome = .ready };
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);

    try resolver.refreshIfDue(alloc, fake.provider(), .{ .endpoint = "https://example.invalid", .access = acct_1 });
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    // Identical access and rotated tokens for the same account-scoped OAuth login reuse the cache.
    try resolver.refreshIfDue(alloc, fake.provider(), .{ .endpoint = "https://example.invalid", .access = acct_1 });
    try resolver.refreshIfDue(alloc, fake.provider(), .{ .endpoint = "https://example.invalid", .access = refreshed_token });
    try std.testing.expectEqual(@as(usize, 1), fake.calls);

    for ([_]credentials.CatalogAccess{ acct_2, team_2, api_key_a, api_key_b }, 0..) |next_access, index| {
        fake.outcome = .ready;
        try resolver.refreshIfDue(alloc, fake.provider(), .{ .endpoint = "https://example.invalid", .access = next_access });
        try std.testing.expectEqual(@as(usize, 2 + index * 2), fake.calls);
        try std.testing.expect(resolver.catalogEntries() != null);
        fake.outcome = .unavailable;
        try resolver.refreshIfDue(alloc, fake.provider(), .{ .endpoint = "https://example.invalid", .access = acct_1 });
        try std.testing.expectEqual(@as(usize, 3 + index * 2), fake.calls);
        try std.testing.expect(resolver.catalogEntries() == null);
    }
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

test "a catalog that failed before sign-in loads again once the credential is there" {
    const alloc = std.testing.allocator;
    var fake = FakeCatalog{ .outcome = .needs_credential };
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);
    const before = try resolver.resolveWithin(alloc, fake.provider(), .{ .endpoint = "https://example.invalid" }, "provider/model", .{}, 1_000);
    try std.testing.expectEqual(@as(?u32, null), before.context_window);
    try std.testing.expectEqual(CapabilityResolverState.failed, resolver.state);
    // The failure came from the missing credential, so it is not the answer
    // once the run has one.
    const signed_in: model_catalog.FetchInput = .{
        .endpoint = "https://example.invalid",
        .access = credentials.catalogAccessForCredential(.ai_gateway_api_key, "test-key", null),
    };
    const after = try resolver.resolveWithin(alloc, fake.provider(), signed_in, "provider/model", .{}, 1_000);
    try std.testing.expectEqual(@as(?u32, 256_000), after.context_window);
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
    // The same access asks no second time.
    _ = try resolver.resolveWithin(alloc, fake.provider(), signed_in, "provider/model", .{}, 1_000);
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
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
    try expectCancelSeen(early);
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

test "a catalog load writes to its owner's wake file when it ends, and is taken without a wait" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const wake = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    // Closed after `deinit` joined the load that writes to it.
    defer _ = std.c.close(wake[0]);
    defer _ = std.c.close(wake[1]);
    var gated: GatedCatalog = .{ .connects = true };
    var resolver: CapabilityResolver = .{ .load_ended_fd = wake[1] };
    defer resolver.deinit(alloc);
    const provider = gated.provider();
    const input = model_catalog.FetchInput{ .endpoint = "/v1/models" };

    resolver.startLoad(alloc, provider, input);
    try std.testing.expect(resolver.loadRunning());
    // Nothing is taken, and nothing listed, while the load runs.
    try std.testing.expect(!resolver.adoptEndedLoad(alloc, provider, input.access));
    try std.testing.expect(resolver.catalogEntriesFor(.gateway) == null);

    gated.released.store(true, .seq_cst);
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), try std.posix.read(wake[0], &byte));
    try std.testing.expect(!resolver.loadRunning());
    try std.testing.expect(resolver.adoptEndedLoad(alloc, provider, input.access));
    try std.testing.expectEqual(@as(usize, 1), gated.calls.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), resolver.catalogEntriesFor(.gateway).?.len);
    // Another provider's options do not list this catalog.
    try std.testing.expect(resolver.catalogEntriesFor(.codex) == null);
    // A snapshot's loads wake nobody.
    var copy = try resolver.snapshot(alloc);
    defer copy.deinit(alloc);
    try std.testing.expect(copy.load_ended_fd == null);
}

test "early catalog loads left for other access are freed once they end, not kept until deinit" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var gated: GatedCatalog = .{ .connects = true };
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);
    const inputs = [_]model_catalog.FetchInput{
        .{ .endpoint = "/v1/models" },
        .{ .endpoint = "/v1/models", .access = .host_managed },
    };

    // Each early load for the other access leaves the one before it, which
    // ends at its cancel.
    for (0..6) |round| {
        resolver.startLoad(alloc, gated.provider(), inputs[round % 2]);
        if (resolver.abandoned_loads) |left| try std.testing.expect(loadEndedForTest(left));
    }
    // Taking a load frees the ended ones too.
    _ = resolver.adoptEndedLoad(alloc, gated.provider(), inputs[1].access);
    var ended: usize = 0;
    var link = resolver.abandoned_loads;
    while (link) |load| : (link = load.next) {
        if (load.finished.load(.acquire)) ended += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), ended);
    gated.released.store(true, .seq_cst);
}

test "a catalog that loads on the caller's thread, or one the owner hands in, frees the early loads left before that ended" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var gated: GatedCatalog = .{ .connects = true };
    defer gated.released.store(true, .seq_cst);
    var ready = FakeCatalog{ .outcome = .ready };
    const inline_provider: model_catalog.Provider = .{ .context = &ready, .fetch_fn = FakeCatalog.fetch };
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);
    const inputs = [_]model_catalog.FetchInput{
        .{ .endpoint = "/v1/models" },
        .{ .endpoint = "/v1/models", .access = .host_managed },
    };

    // The second early load leaves the first, which ends at its cancel.
    resolver.startLoad(alloc, gated.provider(), inputs[0]);
    resolver.startLoad(alloc, gated.provider(), inputs[1]);
    const first = resolver.abandoned_loads.?;
    try std.testing.expect(loadEndedForTest(first));
    // A load on the caller's thread leaves the second and frees the first.
    try resolver.refreshIfDue(alloc, inline_provider, inputs[0]);
    try std.testing.expect(!abandonedHoldsForTest(&resolver, first));
    const second = resolver.abandoned_loads.?;
    try std.testing.expect(loadEndedForTest(second));
    // A catalog the owner hands in frees the second.
    var owned: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
    resolver.adoptOwnedCatalog(alloc, inline_provider, inputs[1].access, &owned);
    try std.testing.expect(resolver.abandoned_loads == null);
}

test "refreshIfDue and startLoad keep a just-left finished load until the next call frees it" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var gated: GatedCatalog = .{ .connects = true, .released = .init(true) };
    var ready = FakeCatalog{ .outcome = .ready };
    const inline_provider: model_catalog.Provider = .{ .context = &ready, .fetch_fn = FakeCatalog.fetch };
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);
    const inputs = [_]model_catalog.FetchInput{
        .{ .endpoint = "/v1/models" },
        .{ .endpoint = "/v1/models", .access = .host_managed },
    };

    resolver.startLoad(alloc, gated.provider(), inputs[0]);
    const first = resolver.pending_load.?;
    try std.testing.expect(loadEndedForTest(first));
    resolver.startLoad(alloc, gated.provider(), inputs[1]);
    try std.testing.expect(resolver.abandoned_loads == first);
    const second = resolver.pending_load.?;
    try std.testing.expect(loadEndedForTest(second));
    try resolver.refreshIfDue(alloc, inline_provider, inputs[0]);
    try std.testing.expect(!abandonedHoldsForTest(&resolver, first));
    try std.testing.expect(resolver.abandoned_loads == second);
    var owned: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
    resolver.adoptOwnedCatalog(alloc, inline_provider, inputs[1].access, &owned);
    try std.testing.expect(resolver.abandoned_loads == null);
}

test "an early catalog load for other access is left by the next early load, which starts its own" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var gated: GatedCatalog = .{ .connects = true };
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);
    const public = model_catalog.FetchInput{ .endpoint = "/v1/models" };
    const host_managed = model_catalog.FetchInput{ .endpoint = "/v1/models", .access = .host_managed };

    resolver.startLoad(alloc, gated.provider(), public);
    resolver.startLoad(alloc, gated.provider(), host_managed);
    try expectCancelSeen(&gated);
    try std.testing.expect(resolver.loadRunning());
    gated.released.store(true, .seq_cst);
    try resolver.refreshWithin(alloc, gated.provider(), host_managed, 60_000);
    try std.testing.expectEqual(@as(usize, 2), gated.calls.load(.seq_cst));
    try std.testing.expect(resolver.holdsCatalogFor(gated.provider(), .host_managed, .any));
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

test "loadWithin returns when the catalog load finishes, not at the next poll" {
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

test "loadWithin in a cancelled task sleeps one poll, then adopts the load" {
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
    try std.testing.expect(resolver.abandoned_loads == null);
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

test "CapabilityResolver matches provider-owned model aliases across resolve, available, listedModelId, and snapshot" {
    const types = @import("../shared/types.zig");
    const alloc = std.testing.allocator;
    const Fake = struct {
        fn fetch(_: ?*anyopaque, a: Allocator, _: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
            var entries: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
            errdefer model_catalog.freeModelCatalog(a, &entries);
            const id = try a.dupe(u8, "canonical-lite");
            errdefer a.free(id);
            const model_type = try a.dupe(u8, "language");
            errdefer a.free(model_type);
            var efforts: std.ArrayList(types.ReasoningEffort) = .empty;
            errdefer efforts.deinit(a);
            try efforts.append(a, types.ReasoningEffort.literal("minimal"));
            try entries.append(a, .{
                .id = id,
                .alternate_id = "lite-latest",
                .model_type = model_type,
                .has_reasoning = true,
                .reasoning_efforts = efforts,
                .context_window = 1_048_576,
            });
            return .{ .catalog = entries };
        }
    };

    const provider = model_catalog.Provider{
        .fetch_fn = Fake.fetch,
        .provider_id = .google,
    };

    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);

    const resolved = try resolver.resolve(alloc, provider, .{ .endpoint = "" }, "lite-latest", .{});
    try std.testing.expectEqual(@as(?u32, 1_048_576), resolved.context_window);
    try std.testing.expectEqual(@as(usize, 1), resolved.reasoning_efforts.len);
    try std.testing.expectEqualStrings("canonical-lite", resolver.listedModelId("canonical-lite").?);
    try std.testing.expectEqualStrings("canonical-lite", resolver.listedModelId("lite-latest").?);
    try std.testing.expect(resolver.listedModelId("unlisted-model") == null);

    const available_caps = resolver.available("lite-latest", .{});
    try std.testing.expectEqual(@as(?u32, 1_048_576), available_caps.context_window);

    var snap = try resolver.snapshot(alloc);
    defer snap.deinit(alloc);
    try std.testing.expectEqualStrings("canonical-lite", snap.listedModelId("lite-latest").?);
    try std.testing.expect(snap.listedModelId("unlisted-model") == null);
    try std.testing.expectEqual(@as(?u32, 1_048_576), snap.available("lite-latest", .{}).context_window);
}

test "CapabilityResolver.discardWithin stops within budget on an uninterruptible load and joins a cancellable load" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const input = model_catalog.FetchInput{ .endpoint = "/v1/models" };

    var cancellable: GatedCatalog = .{ .connects = true, .honors_cancel = true };
    var fast_resolver: CapabilityResolver = .{};
    fast_resolver.startLoad(alloc, cancellable.provider(), input);
    try std.testing.expect(fast_resolver.loadRunning());
    fast_resolver.discardWithin(alloc, exit_discard_budget_ms);
    try std.testing.expect(!fast_resolver.loadRunning());
    try std.testing.expect(!fast_resolver.loadEnded());
    fast_resolver.deinit(alloc);

    var stuck: GatedCatalog = .{ .connects = true, .honors_cancel = false };
    var stuck_resolver: CapabilityResolver = .{};
    defer {
        stuck.released.store(true, .seq_cst);
        stuck_resolver.deinit(alloc);
    }
    stuck_resolver.startLoad(alloc, stuck.provider(), input);
    const started_ms = io_mod.awakeMilliTimestamp();
    stuck_resolver.discardWithin(alloc, 25);
    const elapsed_ms = io_mod.awakeMilliTimestamp() - started_ms;
    try std.testing.expect(elapsed_ms < exit_discard_budget_ms);
    try std.testing.expect(!stuck_resolver.loadRunning());
}

test "CapabilityResolver.resolveWithin serializes adoption across concurrent waiters with one fetch" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var gated: GatedCatalog = .{ .connects = true, .honors_cancel = true };
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);
    const provider = gated.provider();
    const input = model_catalog.FetchInput{ .endpoint = "/v1/models" };

    const Worker = struct {
        resolver: *CapabilityResolver,
        provider: model_catalog.Provider,
        input: model_catalog.FetchInput,
        alloc: Allocator,
        ready: std.atomic.Value(bool) = .init(false),
        go: *std.Io.Event,
        listed: bool = false,
        failed: bool = false,

        fn run(self: *@This()) void {
            self.ready.store(true, .release);
            // Wait until both threads are spawned before entering `resolveWithin`.
            self.go.waitTimeout(io_mod.getIo(), .{ .duration = .{ .raw = .fromMilliseconds(5_000), .clock = .awake } }) catch {};
            const caps = self.resolver.resolveWithin(self.alloc, self.provider, self.input, "provider/model", .{}, 5_000) catch {
                self.failed = true;
                return;
            };
            self.listed = caps.catalog_listed;
        }
    };

    var go: std.Io.Event = .unset;
    var w1: Worker = .{ .resolver = &resolver, .provider = provider, .input = input, .alloc = alloc, .go = &go };
    var w2: Worker = .{ .resolver = &resolver, .provider = provider, .input = input, .alloc = alloc, .go = &go };
    test_load_waits_while_running.store(0, .monotonic);
    const t1 = try std.Thread.spawn(.{}, Worker.run, .{&w1});
    var t1_joined = false;
    defer if (!t1_joined) {
        gated.released.store(true, .seq_cst);
        go.set(io_mod.getIo());
        t1.join();
    };
    const t2 = try std.Thread.spawn(.{}, Worker.run, .{&w2});
    var t2_joined = false;
    defer if (!t2_joined) {
        gated.released.store(true, .seq_cst);
        go.set(io_mod.getIo());
        t2.join();
    };
    // A failed yield only re-checks worker readiness on the next iteration.
    while (!w1.ready.load(.acquire) or !w2.ready.load(.acquire)) std.Thread.yield() catch {};
    go.set(io_mod.getIo());
    try std.testing.expect(loadWaitBeganForTest());
    gated.released.store(true, .seq_cst);
    t1.join();
    t1_joined = true;
    t2.join();
    t2_joined = true;

    try std.testing.expect(!w1.failed and !w2.failed);
    try std.testing.expect(w1.listed and w2.listed);
    try std.testing.expectEqual(@as(usize, 1), gated.calls.load(.seq_cst));
}

test "CapabilityResolver.loadWithin skips a duplicate fetch when another caller already adopted the catalog" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var gated: GatedCatalog = .{ .connects = true, .honors_cancel = true };
    gated.released.store(true, .seq_cst);
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);
    var provider = gated.provider();
    provider.refresh_interval_ms = 60_000;
    const input = model_catalog.FetchInput{ .endpoint = "/v1/models" };

    var empty_owned: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
    resolver.adoptOwnedCatalog(alloc, provider, input.access, &empty_owned);

    // Simulates a caller that passed the unlocked `holdsCatalogFor` / `loadDue`
    // check before another caller adopted the catalog and cleared `pending_load`.
    try resolver.loadWithin(alloc, provider, input, 5_000, .first_load);
    try resolver.loadWithin(alloc, provider, input, 5_000, .refresh);
    try std.testing.expectEqual(@as(usize, 0), gated.calls.load(.seq_cst));

    // Once the refresh interval expires, `.refresh` still starts a new load.
    resolver.lockAdoption();
    resolver.last_attempt_ms -= 60_001;
    resolver.unlockAdoption();
    try resolver.loadWithin(alloc, provider, input, 5_000, .refresh);
    try std.testing.expectEqual(@as(usize, 1), gated.calls.load(.seq_cst));
}

test "CapabilityResolver.adoptEndedLoad publishes adoption to all concurrent callers once finished" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var gated: GatedCatalog = .{ .connects = true, .honors_cancel = true };
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);
    const provider = gated.provider();
    const input = model_catalog.FetchInput{ .endpoint = "/v1/models" };

    resolver.startLoad(alloc, provider, input);
    try std.testing.expect(!resolver.adoptEndedLoad(alloc, provider, input.access));
    gated.released.store(true, .seq_cst);
    try std.testing.expect(loadEndedForTest(resolver.pending_load.?));

    const Worker = struct {
        resolver: *CapabilityResolver,
        provider: model_catalog.Provider,
        access: credentials.CatalogAccess,
        alloc: Allocator,
        ready: std.atomic.Value(bool) = .init(false),
        go: *std.Io.Event,
        adopted: bool = false,
        listed: bool = false,

        fn run(self: *@This()) void {
            self.ready.store(true, .release);
            // Wait until both threads are spawned before calling `adoptEndedLoad`.
            self.go.waitTimeout(io_mod.getIo(), .{ .duration = .{ .raw = .fromMilliseconds(5_000), .clock = .awake } }) catch {};
            self.adopted = self.resolver.adoptEndedLoad(self.alloc, self.provider, self.access);
            self.resolver.lockAdoption();
            defer self.resolver.unlockAdoption();
            self.listed = self.resolver.available("provider/model", .{}).catalog_listed;
        }
    };

    var go: std.Io.Event = .unset;
    var w1: Worker = .{ .resolver = &resolver, .provider = provider, .access = input.access, .alloc = alloc, .go = &go };
    var w2: Worker = .{ .resolver = &resolver, .provider = provider, .access = input.access, .alloc = alloc, .go = &go };
    const t1 = try std.Thread.spawn(.{}, Worker.run, .{&w1});
    var t1_joined = false;
    defer if (!t1_joined) {
        go.set(io_mod.getIo());
        t1.join();
    };
    const t2 = try std.Thread.spawn(.{}, Worker.run, .{&w2});
    // A failed yield only re-checks worker readiness on the next iteration.
    while (!w1.ready.load(.acquire) or !w2.ready.load(.acquire)) std.Thread.yield() catch {};
    go.set(io_mod.getIo());
    t1.join();
    t1_joined = true;
    t2.join();

    try std.testing.expect(w1.adopted != w2.adopted);
    try std.testing.expect(w1.listed and w2.listed);
    try std.testing.expect(!resolver.loadEnded());
    try std.testing.expectEqual(@as(usize, 1), gated.calls.load(.seq_cst));
}

test "CapabilityResolver.finishClaimedLoad ignores stale load after newer load or owned catalog adopts" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const NamedCatalog = struct {
        model_id: []const u8,
        provider_id: model_provider.ProviderId = .gateway,

        fn fetch(raw: ?*anyopaque, fetch_alloc: Allocator, input: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (input.connected) |flag| flag.store(true, .release);
            const catalog = try testCatalogOf(fetch_alloc, &.{self.model_id});
            return .{ .catalog = catalog };
        }

        fn provider(self: *@This()) model_catalog.Provider {
            return .{
                .provider_id = self.provider_id,
                .context = self,
                .fetch_fn = fetch,
                .reports_connection = true,
            };
        }
    };

    const input = model_catalog.FetchInput{ .endpoint = "/v1/models" };
    var stale_cat: NamedCatalog = .{ .model_id = "provider/stale", .provider_id = .gateway };
    var fresh_cat: NamedCatalog = .{ .model_id = "provider/fresh", .provider_id = .codex };
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);

    // L1 starts and finishes, and is claimed (paused between unlocking load_mutex and adopt).
    resolver.startLoad(alloc, stale_cat.provider(), input);
    const l1 = resolver.pending_load.?;
    try std.testing.expect(loadEndedForTest(l1));
    resolver.load_mutex.lockUncancelable(io_mod.getIo());
    try std.testing.expectEqual(@as(u32, 0), l1.waiters);
    l1.claiming = true;
    const l1_started_ms = l1.started_ms;
    const l1_requested = model_catalog.AccessMetadata.init(l1.input.access);
    resolver.load_mutex.unlock(io_mod.getIo());
    var l1_finished = false;
    errdefer if (!l1_finished) l1.discard(alloc);

    // L2 starts for another provider, abandons L1, and adopts before L1 reaches finishClaimedLoad.
    const caps2 = try resolver.resolveWithin(alloc, fresh_cat.provider(), input, "provider/fresh", .{}, 5_000);
    try std.testing.expect(caps2.catalog_listed);
    try std.testing.expectEqualStrings("provider/fresh", resolver.catalogEntries().?[0].id);

    // Stale L1 now finishes; it must be discarded and freed without overwriting L2.
    l1_finished = true;
    try std.testing.expect(!(try resolver.finishClaimedLoad(alloc, stale_cat.provider(), l1, l1_requested, l1_started_ms)));
    try std.testing.expectEqual(CapabilityResolverState.ready, resolver.state);
    try std.testing.expect(std.meta.eql(resolver.provider_id, fresh_cat.provider().provider_id));
    try std.testing.expectEqual(@as(usize, 1), resolver.catalogEntries().?.len);
    try std.testing.expectEqualStrings("provider/fresh", resolver.catalogEntries().?[0].id);
    try std.testing.expect(resolver.available("provider/fresh", .{}).catalog_listed);
    try std.testing.expect(!resolver.available("provider/stale", .{}).catalog_listed);

    // A claimed load superseded by adoptOwnedCatalog is also ignored.
    var older_cat: NamedCatalog = .{ .model_id = "provider/older", .provider_id = .gateway };
    resolver.startLoad(alloc, older_cat.provider(), input);
    const l3 = resolver.pending_load.?;
    try std.testing.expect(loadEndedForTest(l3));
    resolver.load_mutex.lockUncancelable(io_mod.getIo());
    l3.claiming = true;
    const l3_started_ms = l3.started_ms;
    const l3_requested = model_catalog.AccessMetadata.init(l3.input.access);
    resolver.load_mutex.unlock(io_mod.getIo());
    var l3_finished = false;
    errdefer if (!l3_finished) l3.discard(alloc);

    var owned = try testCatalogOf(alloc, &.{"provider/owned"});
    resolver.adoptOwnedCatalog(alloc, fresh_cat.provider(), .host_managed, &owned);
    l3_finished = true;
    try std.testing.expect(!(try resolver.finishClaimedLoad(alloc, older_cat.provider(), l3, l3_requested, l3_started_ms)));
    try std.testing.expectEqualStrings("provider/owned", resolver.catalogEntries().?[0].id);
}

test "CapabilityResolver stale same-access load cannot overwrite newer adoption on connect timeout or cancel" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const input = model_catalog.FetchInput{ .endpoint = "/v1/models" };

    // 1. Same-access adoptOwnedCatalog (empty catalog) detaches an unconnected pending load
    //    while a waiter is blocked on it, leaving state, last_failure, and last_attempt_ms intact.
    {
        var gated: GatedCatalog = .{ .connects = false, .honors_cancel = true };
        const provider = gated.provider();
        var resolver: CapabilityResolver = .{};
        defer resolver.deinit(alloc);

        const Waiter = struct {
            resolver: *CapabilityResolver,
            provider: model_catalog.Provider,
            input: model_catalog.FetchInput,
            alloc: Allocator,
            failed: bool = false,

            fn run(self: *@This()) void {
                self.resolver.loadWithin(self.alloc, self.provider, self.input, 5_000, .first_load) catch {
                    self.failed = true;
                };
            }
        };
        var waiter: Waiter = .{ .resolver = &resolver, .provider = provider, .input = input, .alloc = alloc };
        test_load_waits_while_running.store(0, .monotonic);
        const t = try std.Thread.spawn(.{}, Waiter.run, .{&waiter});
        var joined = false;
        defer if (!joined) {
            gated.released.store(true, .seq_cst);
            t.join();
        };
        try std.testing.expect(loadWaitBeganForTest());
        var empty_owned: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
        const before_adopt_ms = model_catalog.clockMs();
        resolver.adoptOwnedCatalog(alloc, provider, input.access, &empty_owned);
        t.join();
        joined = true;

        try std.testing.expect(!waiter.failed);
        try expectCancelSeen(&gated);
        try std.testing.expect(resolver.pending_load == null);
        try std.testing.expectEqual(CapabilityResolverState.ready, resolver.state);
        try std.testing.expect(resolver.last_failure == null);
        try std.testing.expect(resolver.last_attempt_ms >= before_adopt_ms);
        try std.testing.expect(!resolver.adoptEndedLoad(alloc, provider, input.access));
    }

    // 2. Direct connect-timeout on a stale pending_load leaves a newer empty adoption untouched.
    {
        var gated: GatedCatalog = .{ .connects = false, .honors_cancel = false };
        const provider = gated.provider();
        var resolver: CapabilityResolver = .{};
        defer {
            gated.released.store(true, .seq_cst);
            resolver.deinit(alloc);
        }
        resolver.startLoad(alloc, provider, input);
        const expected_ms = blk: {
            resolver.load_mutex.lockUncancelable(io_mod.getIo());
            defer resolver.load_mutex.unlock(io_mod.getIo());
            const stale = resolver.pending_load.?;
            stale.started_ms -= 100;
            resolver.latest_generation += 1;
            break :blk stale.started_ms + 10_000;
        };
        resolver.lockAdoption();
        resolver.state = .ready;
        resolver.last_failure = null;
        resolver.last_attempt_ms = expected_ms;
        resolver.requested_access = .init(input.access);
        resolver.provider_id = provider.provider_id;
        resolver.unlockAdoption();

        try resolver.loadWithin(alloc, provider, input, 0, .first_load);
        try std.testing.expect(resolver.pending_load == null);
        try std.testing.expectEqual(CapabilityResolverState.ready, resolver.state);
        try std.testing.expect(resolver.last_failure == null);
        try std.testing.expectEqual(expected_ms, resolver.last_attempt_ms);
    }

    // 3. Failed spawn (OOM) and cancelled same-access refreshIfDue do not bump generation or
    //    abandon a valid pending load; a succeeding same-access refreshIfDue detaches it.
    {
        var gated: GatedCatalog = .{ .connects = true, .honors_cancel = true };
        var resolver: CapabilityResolver = .{};
        defer resolver.deinit(alloc);

        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
        resolver.startLoad(failing.allocator(), gated.provider(), input);
        try std.testing.expectEqual(@as(u64, 0), resolver.latest_generation);
        try std.testing.expect(resolver.pending_load == null);

        resolver.startLoad(alloc, gated.provider(), input);
        const gen_before = resolver.latest_generation;
        var cancelled_fake: FakeCatalog = .{ .outcome = .cancelled };
        try std.testing.expectError(error.Cancelled, resolver.refreshIfDue(alloc, cancelled_fake.provider(), input));
        try std.testing.expectEqual(gen_before, resolver.latest_generation);
        try std.testing.expect(resolver.pending_load != null);
        try std.testing.expect(!gated.saw_cancel.isSet());

        var ready_fake: FakeCatalog = .{ .outcome = .ready };
        try resolver.refreshIfDue(alloc, ready_fake.provider(), input);
        try std.testing.expect(resolver.pending_load == null);
        try std.testing.expect(resolver.latest_generation > gen_before);
        try expectCancelSeen(&gated);
        try std.testing.expectEqual(CapabilityResolverState.ready, resolver.state);
    }

    // 4. adoptEndedLoad returns false when discarding a stale ended load.
    {
        var gated: GatedCatalog = .{ .connects = true, .released = .init(true) };
        var resolver: CapabilityResolver = .{};
        defer resolver.deinit(alloc);
        resolver.startLoad(alloc, gated.provider(), input);
        try std.testing.expect(loadEndedForTest(resolver.pending_load.?));
        resolver.load_mutex.lockUncancelable(io_mod.getIo());
        resolver.latest_generation += 1;
        resolver.load_mutex.unlock(io_mod.getIo());
        try std.testing.expect(!resolver.adoptEndedLoad(alloc, gated.provider(), input.access));
        try std.testing.expect(resolver.pending_load == null);
        try std.testing.expectEqual(CapabilityResolverState.idle, resolver.state);
    }
}

fn testCopyScope(alloc: Allocator, _: []const u8, access: credentials.CatalogAccess) Allocator.Error!?[]u8 {
    if (access == .host_managed) return null;
    return try alloc.dupe(u8, "test-scope");
}

test "CapabilityResolver.adoptSavedCatalog keeps catalogEntries live-only and leaves generation unchanged" {
    if (comptime !disk_copies_supported or builtin.target.os.tag == .windows) return error.SkipZigTest;
    defer token_pass_team.clear();
    token_pass_team.clear();
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    const access: credentials.CatalogAccess = .{ .public_only = .no_credential };
    const requested = model_catalog.AccessMetadata.init(access);
    const name = model_catalog_cache.fileName("test-scope", requested);
    var saved = try testCatalogOf(alloc, &.{"provider/saved"});
    defer model_catalog.freeModelCatalog(alloc, &saved);
    saved.items[0].context_window = 123_000;
    saved.items[0].token_pass = true;
    try model_catalog_cache.write(alloc, home, &name, saved.items);

    var fake: FakeCatalog = .{ .outcome = .ready };
    var provider = fake.provider();
    provider.copy_scope_fn = testCopyScope;

    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);
    resolver.keepCopiesUnder(home);
    try std.testing.expect(resolver.adoptSavedCatalog(alloc, home, provider, "/v1/models", access));
    try std.testing.expectEqual(CapabilityResolverState.ready, resolver.state);
    try std.testing.expectEqual(CatalogSource.disk_copy, resolver.catalog_source);
    try std.testing.expect(!resolver.live_attempted);
    try std.testing.expectEqual(@as(u64, 0), resolver.latest_generation);
    try std.testing.expect(resolver.catalogEntries() == null);
    try std.testing.expect(!resolver.answered());
    try std.testing.expect(resolver.listedModelId("provider/saved") == null);
    try std.testing.expect(resolver.catalogEntriesFor(.gateway) == null);
    try std.testing.expect(!token_pass_team.catalogAnswers());
    try std.testing.expect(token_pass_team.snapshot().models.contains("provider/saved"));
    try std.testing.expect(resolver.loadDueLocked(provider, requested, 0));
    try std.testing.expect(resolver.holdsCatalogFor(provider, access, .any));
    try std.testing.expect(!resolver.holdsCatalogFor(provider, access, .live));

    const caps = resolver.available("provider/saved", .{});
    try std.testing.expect(caps.catalog_listed);
    try std.testing.expect(caps.supports_vision);
    try std.testing.expectEqual(@as(?u32, 123_000), caps.context_window);

    var snap = try resolver.snapshot(alloc);
    defer snap.deinit(alloc);
    try std.testing.expect(snap.copy_home == null);
    try std.testing.expect(snap.copy_generation == null);
    try std.testing.expect(!snap.answered());
    try std.testing.expect(snap.available("provider/saved", .{}).catalog_listed);

    // Not idle: a second adoptSavedCatalog is ignored.
    try std.testing.expect(!resolver.adoptSavedCatalog(alloc, home, provider, "/v1/models", access));

    // `.host_managed`, null scope, empty, expired, future-skew, and corrupt copies are ignored.
    var other: CapabilityResolver = .{};
    defer other.deinit(alloc);
    try std.testing.expect(!other.adoptSavedCatalog(alloc, home, provider, "/v1/models", .host_managed));
    try std.testing.expect(!other.adoptSavedCatalog(alloc, home, fake.provider(), "/v1/models", access));

    const rel = try alloc.print(".fx/model-catalog/{s}", .{&name});
    defer alloc.free(rel);
    const now_ns = std.Io.Clock.real.now(io).nanoseconds;
    const expired_ns = now_ns - @as(i96, model_catalog_cache.default_ttl_ms + 60_000) * std.time.ns_per_ms;
    try tmp.dir.setTimestamps(io, rel, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = expired_ns } } });
    try std.testing.expect(!other.adoptSavedCatalog(alloc, home, provider, "/v1/models", access));

    const future_ns = now_ns + @as(i96, 120_000) * std.time.ns_per_ms;
    try tmp.dir.setTimestamps(io, rel, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = future_ns } } });
    try std.testing.expect(!other.adoptSavedCatalog(alloc, home, provider, "/v1/models", access));

    try model_catalog_cache.writeBytes(alloc, home, &name, "{\"version\":1,\"models\":[]}");
    try std.testing.expect(!other.adoptSavedCatalog(alloc, home, provider, "/v1/models", access));
    try model_catalog_cache.writeBytes(alloc, home, &name, "{bad");
    try std.testing.expect(!other.adoptSavedCatalog(alloc, home, provider, "/v1/models", access));
    try std.testing.expectEqual(CapabilityResolverState.idle, other.state);
}

test "CapabilityResolver tracks live_attempted at clockMs 0 and clears last_failure on adoptOwnedCatalog" {
    if (comptime !disk_copies_supported or builtin.target.os.tag == .windows) return error.SkipZigTest;
    defer token_pass_team.clear();
    token_pass_team.clear();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    const access: credentials.CatalogAccess = .{ .public_only = .no_credential };
    const requested = model_catalog.AccessMetadata.init(access);
    const name = model_catalog_cache.fileName("test-scope", requested);
    var saved = try testCatalogOf(alloc, &.{"provider/saved"});
    defer model_catalog.freeModelCatalog(alloc, &saved);
    try model_catalog_cache.write(alloc, home, &name, saved.items);

    var fake: FakeCatalog = .{ .outcome = .unavailable };
    var provider = fake.provider();
    provider.copy_scope_fn = testCopyScope;
    provider.refresh_interval_ms = 60_000;

    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);
    try std.testing.expect(resolver.adoptSavedCatalog(alloc, home, provider, "/v1/models", access));
    try std.testing.expect(resolver.loadDueLocked(provider, requested, 0));

    // A live failure at clockMs == 0 sets live_attempted, stops looping at 0,
    // and keeps the disk_copy without promoting it to live.
    try resolver.adopt(alloc, provider, requested, 0, .{ .failed = .{
        .access = requested,
        .anonymous_fallback_used = false,
        .failure = .{ .category = .transport },
    } });
    try std.testing.expect(resolver.live_attempted);
    try std.testing.expectEqual(@as(i64, 0), resolver.last_attempt_ms);
    try std.testing.expectEqual(CatalogSource.disk_copy, resolver.catalog_source);
    try std.testing.expect(!resolver.answered());
    try std.testing.expect(resolver.available("provider/saved", .{}).catalog_listed);
    try std.testing.expect(!resolver.loadDueLocked(provider, requested, 0));
    try std.testing.expect(resolver.loadDueLocked(provider, requested, 60_000));
    try std.testing.expect(resolver.holdsCatalogFor(provider, access, .live));
    try std.testing.expect(!resolver.holdsCatalogFor(provider, .host_managed, .live));

    // A failure after access changed drops the disk_copy; adoptOwnedCatalog clears last_failure.
    try resolver.adopt(alloc, provider, .init(.host_managed), 0, .{ .failed = .{
        .access = .init(.host_managed),
        .anonymous_fallback_used = false,
        .failure = .{ .category = .transport },
    } });
    try std.testing.expectEqual(CapabilityResolverState.failed, resolver.state);
    try std.testing.expectEqual(CatalogSource.none, resolver.catalog_source);
    try std.testing.expectEqual(model_catalog.FailureCategory.transport, resolver.last_failure.?);

    var owned = try testCatalogOf(alloc, &.{"provider/owned"});
    resolver.adoptOwnedCatalog(alloc, provider, .host_managed, &owned);
    try std.testing.expect(resolver.last_failure == null);
    try std.testing.expectEqual(CatalogSource.live, resolver.catalog_source);
    try std.testing.expect(resolver.live_attempted);
    try std.testing.expect(resolver.answered());
}

test "CapabilityResolver waits live over disk_copy and skips saving invalid, cancelled, or stale generations" {
    if (comptime !disk_copies_supported or builtin.single_threaded or builtin.target.os.tag == .windows) return error.SkipZigTest;
    defer token_pass_team.clear();
    token_pass_team.clear();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    const access = credentials.catalogAccessForCredential(.ai_gateway_api_key, "test-key", null);
    const requested = model_catalog.AccessMetadata.init(access);
    const name = model_catalog_cache.fileName("test-scope", requested);
    var fake: FakeCatalog = .{ .outcome = .ready };
    var provider = fake.provider();
    provider.copy_scope_fn = testCopyScope;

    // encodeCatalogCopy skips anonymous fallback, empty, mismatched access, and alternate_id.
    var one = try testCatalogOf(alloc, &.{"provider/one"});
    defer model_catalog.freeModelCatalog(alloc, &one);
    const anon_res: model_catalog.FetchResult = .{ .loaded = .{ .catalog = one, .provenance = .{ .access = requested, .anonymous_fallback_used = true } } };
    try std.testing.expect(encodeCatalogCopy(alloc, provider, "/v1/models", access, &anon_res) == null);
    const mismatch_res: model_catalog.FetchResult = .{ .loaded = .{ .catalog = one, .provenance = .{ .access = .init(.host_managed) } } };
    try std.testing.expect(encodeCatalogCopy(alloc, provider, "/v1/models", access, &mismatch_res) == null);
    const empty_res: model_catalog.FetchResult = .{ .loaded = .{ .catalog = .empty, .provenance = .{ .access = requested } } };
    try std.testing.expect(encodeCatalogCopy(alloc, provider, "/v1/models", access, &empty_res) == null);
    one.items[0].alternate_id = "alias";
    const alt_res: model_catalog.FetchResult = .{ .loaded = .{ .catalog = one, .provenance = .{ .access = requested } } };
    try std.testing.expect(encodeCatalogCopy(alloc, provider, "/v1/models", access, &alt_res) == null);
    one.items[0].alternate_id = null;

    // writeCatalogCopy skips cancelled writes and stale L1 writes over newer L2.
    var two = try testCatalogOf(alloc, &.{"provider/two"});
    defer model_catalog.freeModelCatalog(alloc, &two);
    const res1: model_catalog.FetchResult = .{ .loaded = .{ .catalog = one, .provenance = .{ .access = requested } } };
    const res2: model_catalog.FetchResult = .{ .loaded = .{ .catalog = two, .provenance = .{ .access = requested } } };
    const enc1 = encodeCatalogCopy(alloc, provider, "/v1/models", access, &res1).?;
    defer alloc.free(enc1.bytes);
    const enc2 = encodeCatalogCopy(alloc, provider, "/v1/models", access, &res2).?;
    defer alloc.free(enc2.bytes);

    var copy_gen: CopyGeneration = .{ .value = 2 };
    var cancelled = std.atomic.Value(bool).init(true);
    writeCatalogCopy(alloc, home, &enc2, 2, &copy_gen, &cancelled);
    try std.testing.expect((try model_catalog_cache.read(alloc, home, &name)) == null);

    var not_cancelled = std.atomic.Value(bool).init(false);
    writeCatalogCopy(alloc, home, &enc2, 2, &copy_gen, &not_cancelled);
    // Stale L1 (gen 1) must not overwrite L2 (gen 2) even when cancel_requested is false.
    writeCatalogCopy(alloc, home, &enc1, 1, &copy_gen, &not_cancelled);
    var on_disk = (try model_catalog_cache.read(alloc, home, &name)).?;
    defer model_catalog.freeModelCatalog(alloc, &on_disk);
    try std.testing.expectEqualStrings("provider/two", on_disk.items[0].id);

    // Even while copy_gen.value is still 1 (e.g. L2 spawned before nextGenerationLocked),
    // once gen=2 is written, last_written blocks stale gen=1 from overwriting it.
    try model_catalog_cache.writeBytes(alloc, home, &name, enc1.bytes);
    var race_gen: CopyGeneration = .{ .value = 1 };
    writeCatalogCopy(alloc, home, &enc2, 2, &race_gen, null);
    try std.testing.expectEqual(@as(u64, 2), race_gen.last_written);
    writeCatalogCopy(alloc, home, &enc1, 1, &race_gen, null);
    var still_two = (try model_catalog_cache.read(alloc, home, &name)).?;
    defer model_catalog.freeModelCatalog(alloc, &still_two);
    try std.testing.expectEqualStrings("provider/two", still_two.items[0].id);

    // resolveWithin waits live over disk_copy, promotes to live, and updates disk.
    var resolver: CapabilityResolver = .{};
    defer resolver.deinit(alloc);
    resolver.keepCopiesUnder(home);
    try std.testing.expect(resolver.adoptSavedCatalog(alloc, home, provider, "/v1/models", access));
    var gated: GatedCatalog = .{ .connects = true, .released = .init(true) };
    var live_provider = gated.provider();
    live_provider.copy_scope_fn = testCopyScope;
    const caps = try resolver.resolveWithin(alloc, live_provider, .{ .endpoint = "/v1/models", .access = access }, "provider/model", .{}, 5_000);
    try std.testing.expect(caps.catalog_listed);
    try std.testing.expect(resolver.answered());
    try std.testing.expectEqual(CatalogSource.live, resolver.catalog_source);
    var updated = (try model_catalog_cache.read(alloc, home, &name)).?;
    defer model_catalog.freeModelCatalog(alloc, &updated);
    try std.testing.expectEqualStrings("provider/model", updated.items[0].id);
}

test "CapabilityResolver.discardWithin dupes copy_home so abandoned loads outlive caller home" {
    if (comptime !disk_copies_supported or builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const home_buf = try alloc.dupe(u8, "/tmp/fx-b2-ephemeral-home");
    var stuck: GatedCatalog = .{ .connects = true, .honors_cancel = false };
    var resolver: CapabilityResolver = .{};
    defer {
        stuck.released.store(true, .seq_cst);
        resolver.deinit(alloc);
    }
    resolver.keepCopiesUnder(home_buf);
    resolver.startLoad(alloc, stuck.provider(), .{ .endpoint = "/v1/models" });
    const load = resolver.pending_load.?;
    try std.testing.expect(load.copy_home != null);
    try std.testing.expect(load.copy_home.?.ptr != home_buf.ptr);
    try std.testing.expectEqualStrings(home_buf, load.copy_home.?);
    @memset(home_buf, 'X');
    alloc.free(home_buf);

    resolver.discardWithin(alloc, 10);
    try std.testing.expect(resolver.copy_generation == null);
    try std.testing.expect(load.cancel_requested.load(.seq_cst));
    try std.testing.expectEqualStrings("/tmp/fx-b2-ephemeral-home", load.copy_home.?);
}

test "CapabilityResolver.adoptSavedCatalog handles seeded fuzz inputs, timestamps, and scope isolation" {
    if (comptime !disk_copies_supported or builtin.target.os.tag == .windows) return error.SkipZigTest;
    defer token_pass_team.clear();
    token_pass_team.clear();
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    const Scoped = struct {
        fn gatewayScope(s_alloc: Allocator, endpoint: []const u8, acc: credentials.CatalogAccess) Allocator.Error!?[]u8 {
            return switch (acc) {
                .host_managed => null,
                .public_only => try s_alloc.print("gw:{s}:pub", .{endpoint}),
                .authenticated => |auth| try s_alloc.print("gw:{s}:{s}", .{ endpoint, auth.team_context orelse "none" }),
            };
        }

        fn otherScope(s_alloc: Allocator, endpoint: []const u8, _: credentials.CatalogAccess) Allocator.Error!?[]u8 {
            return try s_alloc.print("other:{s}", .{endpoint});
        }

        fn writeRaw(dir: std.Io.Dir, zio: std.Io, sub_path: []const u8, bytes: []const u8) !void {
            var file = try dir.createFile(zio, sub_path, .{ .truncate = true, .permissions = .fromMode(0o600) });
            defer file.close(zio);
            try file.writeStreamingAll(zio, bytes);
        }

        fn expectAdopted(resolver: *const CapabilityResolver, prov: model_catalog.Provider, acc: credentials.CatalogAccess) !void {
            try std.testing.expectEqual(CapabilityResolverState.ready, resolver.state);
            try std.testing.expectEqual(CatalogSource.disk_copy, resolver.catalog_source);
            try std.testing.expect(!resolver.live_attempted);
            try std.testing.expect(!resolver.answered());
            try std.testing.expect(resolver.catalogEntries() == null);
            try std.testing.expectEqual(@as(u64, 0), resolver.latest_generation);
            try std.testing.expect(resolver.holdsCatalogFor(prov, acc, .any));
            try std.testing.expect(!resolver.holdsCatalogFor(prov, acc, .live));
        }

        fn expectIdle(resolver: *const CapabilityResolver) !void {
            try std.testing.expectEqual(CapabilityResolverState.idle, resolver.state);
            try std.testing.expectEqual(CatalogSource.none, resolver.catalog_source);
            try std.testing.expect(!resolver.live_attempted);
            try std.testing.expect(!resolver.answered());
            try std.testing.expect(resolver.catalogEntries() == null);
            try std.testing.expectEqual(@as(u64, 0), resolver.latest_generation);
        }

        const Outcome = enum { reject, accept, either };

        fn checkAdopt(
            a: Allocator,
            h: []const u8,
            prov: model_catalog.Provider,
            endpoint: []const u8,
            acc: credentials.CatalogAccess,
            want: Outcome,
        ) !void {
            var resolver: CapabilityResolver = .{};
            defer resolver.deinit(a);
            const ok = resolver.adoptSavedCatalog(a, h, prov, endpoint, acc);
            switch (want) {
                .reject => try std.testing.expect(!ok),
                .accept => try std.testing.expect(ok),
                .either => {},
            }
            if (ok) try expectAdopted(&resolver, prov, acc) else try expectIdle(&resolver);
        }

        fn mutate(rng: std.Random, seed: []const u8, out: []u8) []const u8 {
            const seed_len = @min(seed.len, out.len);
            switch (rng.uintLessThan(u8, 5)) {
                0 => {
                    const len = rng.uintAtMost(usize, out.len);
                    rng.bytes(out[0..len]);
                    return out[0..len];
                },
                1 => {
                    const cut = if (seed_len == 0) 0 else rng.uintLessThan(usize, seed_len);
                    @memcpy(out[0..cut], seed[0..cut]);
                    return out[0..cut];
                },
                2 => {
                    @memcpy(out[0..seed_len], seed[0..seed_len]);
                    const flips = 1 + rng.uintLessThan(usize, 8);
                    for (0..flips) |_| {
                        if (seed_len == 0) break;
                        const pos = rng.uintLessThan(usize, seed_len);
                        out[pos] ^= @as(u8, 1) << rng.int(u3);
                    }
                    return out[0..seed_len];
                },
                3 => {
                    @memcpy(out[0..seed_len], seed[0..seed_len]);
                    const edits = 1 + rng.uintLessThan(usize, 8);
                    for (0..edits) |_| {
                        if (seed_len == 0) break;
                        out[rng.uintLessThan(usize, seed_len)] = rng.int(u8);
                    }
                    return out[0..seed_len];
                },
                else => {
                    @memcpy(out[0..seed_len], seed[0..seed_len]);
                    if (rng.boolean() and seed_len > 1) {
                        const start = rng.uintLessThan(usize, seed_len);
                        const drop = 1 + rng.uintLessThan(usize, seed_len - start);
                        @memmove(out[start .. seed_len - drop], out[start + drop .. seed_len]);
                        return out[0 .. seed_len - drop];
                    }
                    const extra = 1 + rng.uintLessThan(usize, @min(@as(usize, 32), out.len - seed_len + 1));
                    const actual_extra = @min(extra, out.len - seed_len);
                    rng.bytes(out[seed_len .. seed_len + actual_extra]);
                    return out[0 .. seed_len + actual_extra];
                },
            }
        }
    };

    const access = credentials.catalogAccessForCredential(.ai_gateway_api_key, "test-key", "team-a");
    const requested = model_catalog.AccessMetadata.init(access);
    const scope = (try Scoped.gatewayScope(alloc, "/v1/models", access)).?;
    defer alloc.free(scope);
    const name = model_catalog_cache.fileName(scope, requested);
    const rel = try alloc.print(".fx/model-catalog/{s}", .{&name});
    defer alloc.free(rel);

    var fake: FakeCatalog = .{ .outcome = .ready };
    var provider = fake.provider();
    provider.copy_scope_fn = Scoped.gatewayScope;

    const valid_seed =
        "{\"version\":1,\"models\":[" ++
        "{\"id\":\"provider/alpha\",\"model_type\":\"language\",\"has_reasoning\":true," ++
        "\"reasoning_efforts\":[\"low\",\"high\"],\"context_window\":128000,\"token_pass\":true}," ++
        "{\"id\":\"provider/beta\",\"model_type\":\"language\",\"has_vision\":true,\"max_tokens\":8192}" ++
        "]}";

    // Create the private directory layout and seed file once, then overwrite directly to avoid per-iteration fsyncs.
    try model_catalog_cache.writeBytes(alloc, home, &name, valid_seed);
    try Scoped.checkAdopt(alloc, home, provider, "/v1/models", access, .accept);

    // Wrong endpoint, wrong provider scope, and wrong access must not adopt this copy.
    try Scoped.checkAdopt(alloc, home, provider, "/v1/other", access, .reject);
    var other_provider = fake.provider();
    other_provider.provider_id = .codex;
    other_provider.copy_scope_fn = Scoped.otherScope;
    try Scoped.checkAdopt(alloc, home, other_provider, "/v1/models", access, .reject);
    try Scoped.checkAdopt(alloc, home, provider, "/v1/models", .{ .public_only = .no_credential }, .reject);
    try Scoped.checkAdopt(alloc, home, provider, "/v1/models", .host_managed, .reject);
    try Scoped.checkAdopt(alloc, home, provider, "/v1/models", credentials.catalogAccessForCredential(.ai_gateway_api_key, "test-key", "team-b"), .reject);
    try Scoped.checkAdopt(alloc, home, provider, "/v1/models", credentials.catalogAccessForCredential(.fx_login, "test-token", "team-a"), .reject);

    // Every strict prefix truncation (including empty) is refused.
    for (0..valid_seed.len) |cut| {
        try Scoped.writeRaw(tmp.dir, io, rel, valid_seed[0..cut]);
        try Scoped.checkAdopt(alloc, home, provider, "/v1/models", access, .reject);
    }

    // Broken JSON, wrong version/schema, invalid UTF-8, unsafe control text, and duplicate object keys.
    const invalid_cases = [_][]const u8{
        "{}",
        "[]",
        "null",
        "{\"version\":0,\"models\":[]}",
        "{\"version\":2,\"models\":[{\"id\":\"a/b\",\"model_type\":\"language\"}]}",
        "{\"version\":\"bad\",\"models\":[{\"id\":\"a/b\",\"model_type\":\"language\"}]}",
        "{\"version\":true,\"models\":[{\"id\":\"a/b\",\"model_type\":\"language\"}]}",
        "{\"version\":1.5,\"models\":[{\"id\":\"a/b\",\"model_type\":\"language\"}]}",
        "{\"version\":1,\"models\":[]}",
        "{\"version\":1,\"models\":{}}",
        "{\"version\":1,\"models\":[{\"id\":\"\",\"model_type\":\"language\"}]}",
        "{\"version\":1,\"models\":[{\"id\":\"a/b\",\"model_type\":\"\"}]}",
        "{\"version\":1,\"models\":[{\"id\":\"a/b\",\"model_type\":\"language\",\"extra\":1}]}",
        "{\"version\":1,\"models\":[{\"id\":\"a/b\",\"model_type\":\"language\",\"id\":\"c/d\"}]}",
        "{\"version\":1,\"models\":[{\"id\":[97],\"model_type\":\"language\"}]}",
        "{\"version\":1,\"models\":[{\"id\":\"a\\u001b[2J\",\"model_type\":\"language\"}]}",
        "{\"version\":1,\"models\":[{\"id\":\"a/b\",\"model_type\":\"language\",\"reasoning_efforts\":[\"x y\"]}]}",
        "{\"version\":1,\"models\":[{\"id\":\"a/b\",\"model_type\":\"language\"}]}trailing",
        "{\"version\":1,\"models\":[{\"id\":\"\xff\xfe\",\"model_type\":\"language\"}]}",
        "\x80\xbf\xc0\xaf\xed\xa0\x80\xf4\x90\x80\x80",
    };
    for (invalid_cases) |raw| {
        try Scoped.writeRaw(tmp.dir, io, rel, raw);
        try Scoped.checkAdopt(alloc, home, provider, "/v1/models", access, .reject);
    }

    // Oversized file past max_file_bytes is refused without reading it into memory.
    {
        try Scoped.writeRaw(tmp.dir, io, rel, valid_seed);
        var file = try tmp.dir.openFile(io, rel, .{ .mode = .read_write });
        defer file.close(io);
        try file.setLength(io, model_catalog_cache.max_file_bytes + 1);
    }
    try Scoped.checkAdopt(alloc, home, provider, "/v1/models", access, .reject);

    // Duplicate model IDs keep disk-copy invariants and resolve to the first entry without leaking.
    const dup_seed =
        "{\"version\":1,\"models\":[" ++
        "{\"id\":\"provider/dup\",\"model_type\":\"language\",\"context_window\":1000}," ++
        "{\"id\":\"provider/dup\",\"model_type\":\"language\",\"context_window\":2000}" ++
        "]}";
    try Scoped.writeRaw(tmp.dir, io, rel, dup_seed);
    {
        var dup_resolver: CapabilityResolver = .{};
        defer dup_resolver.deinit(alloc);
        try std.testing.expect(dup_resolver.adoptSavedCatalog(alloc, home, provider, "/v1/models", access));
        try Scoped.expectAdopted(&dup_resolver, provider, access);
        try std.testing.expectEqual(@as(?u32, 1000), dup_resolver.available("provider/dup", .{}).context_window);
    }

    // Deterministic fixed-seed mutations: in-memory decode sweep and end-to-end adoptSavedCatalog sweep.
    var prng = std.Random.DefaultPrng.init(0x7346_c0de_2026);
    const rng = prng.random();
    var scratch: [512]u8 = undefined;
    for (0..512) |_| {
        const sample = Scoped.mutate(rng, valid_seed, &scratch);
        if (model_catalog_cache.decode(alloc, sample)) |decoded| {
            var owned = decoded;
            model_catalog.freeModelCatalog(alloc, &owned);
        } else |err| switch (err) {
            error.InvalidCopy => {},
            error.OutOfMemory => return err,
        }
    }
    for (0..128) |_| {
        const sample = Scoped.mutate(rng, valid_seed, &scratch);
        try Scoped.writeRaw(tmp.dir, io, rel, sample);
        try Scoped.checkAdopt(alloc, home, provider, "/v1/models", access, .either);
    }

    // Timestamp checks before and after the 24 h TTL boundary, plus zero, negative, and far-future mtimes.
    try Scoped.writeRaw(tmp.dir, io, rel, valid_seed);
    const now_ns = std.Io.Clock.real.now(io).nanoseconds;
    const ttl_ns: i96 = @as(i96, model_catalog_cache.default_ttl_ms) * std.time.ns_per_ms;
    const fresh_times = [_]i96{
        now_ns - ttl_ns + @as(i96, 60_000) * std.time.ns_per_ms,
        now_ns,
        now_ns + @as(i96, 10_000) * std.time.ns_per_ms,
    };
    for (fresh_times) |ts| {
        try tmp.dir.setTimestamps(io, rel, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = ts } } });
        try Scoped.checkAdopt(alloc, home, provider, "/v1/models", access, .accept);
    }
    const stale_times = [_]i96{
        now_ns - ttl_ns - @as(i96, 1_000) * std.time.ns_per_ms,
        now_ns - ttl_ns * 7,
        0,
        now_ns + @as(i96, 120_000) * std.time.ns_per_ms,
    };
    for (stale_times) |ts| {
        try tmp.dir.setTimestamps(io, rel, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = ts } } });
        try Scoped.checkAdopt(alloc, home, provider, "/v1/models", access, .reject);
    }
    const clamped_stale_times = [_]i96{
        now_ns + @as(i96, 365 * 50) * 86_400 * std.time.ns_per_s,
        -@as(i96, std.time.ns_per_s),
        -@as(i96, 86_400) * std.time.ns_per_s,
        -@as(i96, 365 * 10) * 86_400 * std.time.ns_per_s,
    };
    for (clamped_stale_times) |ts| {
        if (tmp.dir.setTimestamps(io, rel, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = ts } } })) |_| {
            try Scoped.checkAdopt(alloc, home, provider, "/v1/models", access, .reject);
        } else |_| {}
    }
}

test "CapabilityResolver.loadWithin and startLoad still fetch live over a saved disk copy" {
    if (comptime !disk_copies_supported or builtin.single_threaded or builtin.target.os.tag == .windows) return error.SkipZigTest;
    defer token_pass_team.clear();
    token_pass_team.clear();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    const access = credentials.catalogAccessForCredential(.ai_gateway_api_key, "test-key", "team-a");
    const requested = model_catalog.AccessMetadata.init(access);
    const name = model_catalog_cache.fileName("test-scope", requested);
    var saved = try testCatalogOf(alloc, &.{"provider/saved"});
    defer model_catalog.freeModelCatalog(alloc, &saved);
    try model_catalog_cache.write(alloc, home, &name, saved.items);
    const input = model_catalog.FetchInput{ .endpoint = "/v1/models", .access = access };

    // loadWithin(.first_load) must still fetch live over a disk_copy, then skip once live is adopted.
    {
        var gated: GatedCatalog = .{ .connects = true, .released = .init(true) };
        var provider = gated.provider();
        provider.copy_scope_fn = testCopyScope;
        provider.refresh_interval_ms = 60_000;
        var resolver: CapabilityResolver = .{};
        defer resolver.deinit(alloc);

        try std.testing.expect(resolver.adoptSavedCatalog(alloc, home, provider, "/v1/models", access));
        try std.testing.expect(resolver.holdsCatalogFor(provider, access, .any));
        try std.testing.expect(!resolver.holdsCatalogFor(provider, access, .live));
        try std.testing.expect(!resolver.live_attempted);

        try resolver.loadWithin(alloc, provider, input, 5_000, .first_load);
        try std.testing.expectEqual(@as(usize, 1), gated.calls.load(.seq_cst));
        try std.testing.expect(resolver.live_attempted);
        try std.testing.expectEqual(CatalogSource.live, resolver.catalog_source);
        try std.testing.expect(resolver.answered());
        try std.testing.expect(resolver.holdsCatalogFor(provider, access, .live));

        try resolver.loadWithin(alloc, provider, input, 5_000, .first_load);
        try std.testing.expectEqual(@as(usize, 1), gated.calls.load(.seq_cst));
    }

    // startLoad must kick off a background live load over a disk_copy, and skip after live adoption.
    {
        var gated: GatedCatalog = .{ .connects = true, .released = .init(false) };
        var provider = gated.provider();
        provider.copy_scope_fn = testCopyScope;
        provider.refresh_interval_ms = 60_000;
        var resolver: CapabilityResolver = .{};
        defer {
            gated.released.store(true, .seq_cst);
            resolver.deinit(alloc);
        }

        try std.testing.expect(resolver.adoptSavedCatalog(alloc, home, provider, "/v1/models", access));
        resolver.startLoad(alloc, provider, input);
        try std.testing.expect(resolver.loadRunning());
        gated.released.store(true, .seq_cst);
        try resolver.loadWithin(alloc, provider, input, 5_000, .first_load);
        try std.testing.expectEqual(@as(usize, 1), gated.calls.load(.seq_cst));
        try std.testing.expect(resolver.live_attempted);
        try std.testing.expect(resolver.answered());

        resolver.startLoad(alloc, provider, input);
        try std.testing.expect(!resolver.loadRunning());
        try std.testing.expect(!resolver.loadEnded());
        try std.testing.expectEqual(@as(usize, 1), gated.calls.load(.seq_cst));
    }

    // Once a live attempt fails and retains disk_copy, loadWithin(.first_load) skips another fetch.
    {
        var gated: GatedCatalog = .{ .connects = true, .released = .init(true) };
        var provider = gated.provider();
        provider.copy_scope_fn = testCopyScope;
        provider.refresh_interval_ms = 60_000;
        var resolver: CapabilityResolver = .{};
        defer resolver.deinit(alloc);

        try std.testing.expect(resolver.adoptSavedCatalog(alloc, home, provider, "/v1/models", access));
        try resolver.adopt(alloc, provider, requested, model_catalog.clockMs(), .{ .failed = .{
            .access = requested,
            .anonymous_fallback_used = false,
            .failure = .{ .category = .transport },
        } });
        try std.testing.expect(resolver.holdsCatalogFor(provider, access, .any));
        try std.testing.expect(resolver.holdsCatalogFor(provider, access, .live));
        try resolver.loadWithin(alloc, provider, input, 5_000, .first_load);
        try std.testing.expectEqual(@as(usize, 0), gated.calls.load(.seq_cst));
    }
}
