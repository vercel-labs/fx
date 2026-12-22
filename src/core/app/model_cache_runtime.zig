const std = @import("std");
const input_loop_guard = @import("../shared/input_loop_guard.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const stored_login_testing = @import("../auth/stored_login_testing.zig");
const credentials = @import("../auth/credentials.zig");
const secret = @import("../auth/secret.zig");
const collections = @import("../shared/collections.zig");
const model_catalog = @import("../gateway/model_catalog.zig");
const model_catalog_metadata = @import("../gateway/model_catalog_metadata.zig");
const model_catalog_cache = @import("../model_catalog_cache/model_catalog_cache.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const model_provider = @import("../config/model_provider.zig");
const token_pass_mod = @import("../gateway/token_pass.zig");
const token_pass_team = @import("../gateway/token_pass_team.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const diagnostics = @import("../workspace/diagnostics.zig");
const io_mod = @import("../shared/io.zig");
const list_window = @import("../shared/list_window.zig");
const fuzzy_match = @import("../shared/fuzzy_match.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");
const test_builtin_gateway = if (@import("builtin").is_test)
    @import("../../builtins/gateway.zig")
else
    struct {};
const test_gateway_client = if (@import("builtin").is_test)
    @import("../../gateway/client.zig")
else
    struct {};

const Allocator = std.mem.Allocator;
const e2e_gateway_models_url_env = "FX_TEST_GATEWAY_MODELS_URL";

/// What asked for a catalog load. Every trigger is user activity, so an idle
/// session never polls the models endpoint.
pub const LoadTrigger = enum {
    /// Refetches a loaded catalog only after the provider's refresh interval.
    activity,
    /// The model picker opened. Revalidates unless a fetch is in flight or
    /// one started less than `picker_revalidate_floor_ms` ago.
    picker_open,
};

/// Reopening the picker within this window reuses the catalog it just fetched.
const picker_revalidate_floor_ms: i64 = 5_000;

/// After consecutive failures no trigger fetches again for 5 s, then 10 s,
/// 20 s, and so on, up to five minutes, so an outage is never hammered.
const failure_backoff_base_ms: i64 = 5_000;
const failure_backoff_cap_ms: i64 = 5 * std.time.ms_per_min;

/// How long a request waits for a catalog fetch in flight, the first load or
/// a failed catalog's retry, before it goes out with fx's own limits for the
/// model. A slow link can take far longer to load the catalog than a turn
/// should wait for its first request.
const catalog_fetch_wait_ms: i64 = 2_000;

/// How long a turn that starts with a launch `--effort` waits for the model
/// catalog, so the effort is checked against the model's levels before the
/// turn's first request. It waits for a load that is due, too, such as one
/// that starts after the first frame or once the credential is there. A
/// catalog that does not load in this time cannot name the levels, and the
/// effort stands.
pub const launch_effort_catalog_wait_ms: i64 = 10_000;

fn failureBackoffMs(failure_streak: u32) i64 {
    var delay = failure_backoff_base_ms;
    var step: u32 = 1;
    while (step < failure_streak and delay < failure_backoff_cap_ms) : (step += 1) delay *= 2;
    return @min(delay, failure_backoff_cap_ms);
}

const ModelCacheState = enum {
    idle,
    loading,
    ready,
    failed,
};

/// Where the catalog readers see came from.
const CatalogSource = enum {
    network,
    /// The copy the last launch saved. It answers until this launch's own
    /// fetch lands, and stays when that fetch fails.
    disk_copy,
};

/// What the list readers see can say of a model (`Runtime.copyAnswerFor`).
const CopyAnswer = enum {
    /// Readers see a list this launch fetched, or a saved copy that lists the
    /// model: that list answers.
    list_answers,
    /// The saved copy does not list the model, and this launch's fetch is
    /// out, or landed a list that waits for `pollLoadTransition`.
    fetch_pending,
    /// The saved copy does not list the model, and this launch's fetch
    /// failed or listed no model: no list can say.
    unknown,
};

/// A load `beginLoad` started.
const BegunLoad = struct {
    generation: u64,
    /// No catalog was loaded before it, so a saved copy may answer first.
    first_load: bool,
};

const CatalogOutcome = struct {
    loaded: ?model_catalog.Provenance = null,
    last_failure: ?model_catalog.FailedOutcome = null,
};

/// What publishing one fetch result did, for the /trace report.
const AppliedFetch = union(enum) {
    ready: struct {
        entries: usize,
        reused_previous: bool,
        provenance: model_catalog.Provenance,
    },
    failed: struct {
        outcome: model_catalog.FailedOutcome,
        kept_previous: bool,
    },

    fn record(self: AppliedFetch) void {
        switch (self) {
            .ready => |ready| diagnostics.recordModelCatalogEvent(false, .load, "outcome=ready entries={d} reused_previous={s} anonymous_fallback={s} fallback_failure={s}", .{
                ready.entries,
                boolLabel(ready.reused_previous),
                boolLabel(ready.provenance.anonymous_fallback_used),
                boolLabel(ready.provenance.fallback_failure != null),
            }),
            .failed => |failed| diagnostics.recordModelCatalogEvent(true, .load, "outcome=failed category={s} status={d} retryable={s} anonymous_fallback={s} kept_previous_catalog={s}{s}{s}", .{
                @tagName(failed.outcome.failure.category),
                if (failed.outcome.failure.http_status) |status| @backingInt(status) else 0,
                boolLabel(failed.outcome.failure.retryable),
                boolLabel(failed.outcome.anonymous_fallback_used),
                boolLabel(failed.kept_previous),
                if (failed.outcome.failure.cause != null) " err=" else "",
                if (failed.outcome.failure.cause) |err| @errorName(err) else "",
            }),
        }
    }
};

const OwnedCatalogAccess = struct {
    access: credentials.CatalogAccess,

    fn init(alloc: Allocator, access: credentials.CatalogAccess) !OwnedCatalogAccess {
        return switch (access) {
            .public_only, .host_managed => .{ .access = access },
            .authenticated => |authenticated| blk: {
                const credential = try alloc.dupe(u8, authenticated.credential);
                errdefer secret.zeroAndFree(alloc, credential);

                const team_context = if (access.teamContext()) |team|
                    try alloc.dupe(u8, team)
                else
                    null;
                errdefer if (team_context) |team| alloc.free(team);

                const account_id = if (access.accountId()) |account|
                    try alloc.dupe(u8, account)
                else
                    null;
                errdefer if (account_id) |account| alloc.free(account);

                break :blk .{
                    .access = .{
                        .authenticated = .{
                            .source = authenticated.source,
                            .credential = credential,
                            .team_context = team_context,
                            .account_id = account_id,
                        },
                    },
                };
            },
        };
    }

    fn deinit(self: *OwnedCatalogAccess, alloc: Allocator) void {
        switch (self.access) {
            .public_only, .host_managed => {},
            .authenticated => |access| {
                secret.zeroAndFree(alloc, @constCast(access.credential));
                if (access.team_context) |team| alloc.free(@constCast(team));
                if (access.account_id) |account| alloc.free(@constCast(account));
            },
        }
        self.* = undefined;
    }
};

/// A warmup's copy of the shared sign-in it fetches with; it owns the account
/// and team bytes.
const OwnedSignIn = struct {
    sign_in: auth_runtime.SharedSignIn,

    fn init(alloc: Allocator, sign_in: auth_runtime.SharedSignIn) !OwnedSignIn {
        var owned = sign_in;
        owned.account_id = if (sign_in.account_id) |account| try alloc.dupe(u8, account) else null;
        errdefer if (owned.account_id) |account| alloc.free(account);
        owned.team = if (sign_in.team) |team| try alloc.dupe(u8, team) else null;
        return .{ .sign_in = owned };
    }

    fn deinit(self: *OwnedSignIn, alloc: Allocator) void {
        if (self.sign_in.account_id) |account| alloc.free(account);
        if (self.sign_in.team) |team| alloc.free(team);
        self.* = undefined;
    }
};

/// Gives the model list's fetch the stored token of its shared sign-in, which
/// another fx process may have refreshed since the app read it. It never
/// refreshes the sign-in, and it owns every token it hands to the fetch until
/// the fetch returns.
const CatalogSignIn = struct {
    alloc: Allocator,
    sign_in: auth_runtime.SharedSignIn,
    stored: ?credentials.Credential = null,
    replacement: ?credentials.Credential = null,

    /// The stored token when it differs from `current`
    /// (tests/tla/session_title/SessionTitle.tla CatalogFirstSendUsesStore).
    fn storedToken(self: *CatalogSignIn, current: []const u8) ?[]const u8 {
        var credential = (auth_runtime.readStoredCredential(self.alloc, self.sign_in) catch |err| {
            debug_trace.logf("catalog", "model catalog keeps its credential reason=stored_read_failed err={s}", .{@errorName(err)});
            return null;
        }) orelse return null;
        if (std.mem.eql(u8, credential.token, current)) {
            credential.deinit(self.alloc);
            return null;
        }
        if (self.stored) |*old| old.deinit(self.alloc);
        self.stored = credential;
        return credential.token;
    }

    fn hook(self: *CatalogSignIn) model_catalog.RenewAfterRejection {
        return .{ .context = self, .renew_fn = replace };
    }

    /// The stored token that replaced `rejected`, or null to fall back.
    fn replace(context: *anyopaque, rejected: []const u8) ?[]const u8 {
        const self: *CatalogSignIn = @ptrCast(@alignCast(context));
        const credential = (auth_runtime.storedReplacement(self.alloc, self.sign_in, rejected) catch |err| {
            debug_trace.logf("catalog", "model catalog falls back reason=stored_read_failed err={s}", .{@errorName(err)});
            return null;
        }) orelse return null;
        if (self.replacement) |*old| old.deinit(self.alloc);
        self.replacement = credential;
        return credential.token;
    }

    fn deinit(self: *CatalogSignIn) void {
        if (self.stored) |*credential| credential.deinit(self.alloc);
        if (self.replacement) |*credential| credential.deinit(self.alloc);
        self.* = undefined;
    }
};

pub const ModelMenuLoadState = enum {
    loading,
    ready,
    failed,
};

pub const ModelMenuCatalogState = struct {
    access_level: ?model_catalog.AccessLevel = null,
    source: ?credentials.Source = null,
    public_only_reason: ?credentials.CatalogPublicOnlyReason = null,
    private_models_hidden: bool = false,
    from_profile_settings: bool = false,
    failure: ?Failure = null,

    pub const Failure = struct {
        category: model_catalog.FailureCategory,
        retryable: bool,
    };
};

pub const ModelProviderFilter = enum {
    all,
    anthropic,
    openai,
    xai,
    zai,
    others,
};

pub const model_provider_filter_count = @typeInfo(ModelProviderFilter).@"enum".field_names.len;

pub const ModelMenuItem = struct {
    id: []u8,
    name: ?[]u8 = null,
    provider: []const u8,
    capabilities: model_capabilities.Capabilities,
    /// Whether the catalog marks this model as paid by the team's Token Pass.
    token_pass: bool = false,

    pub fn displayName(self: ModelMenuItem, shows_display_names: bool) []const u8 {
        return if (shows_display_names) self.name orelse self.id else self.id;
    }

    fn deinit(self: ModelMenuItem, alloc: Allocator) void {
        alloc.free(self.id);
        if (self.name) |name| alloc.free(name);
    }
};

/// The `/model` catalog menu. Its search is the composer text, which every
/// reader passes in as `query`; the menu keeps no copy of it.
const ModelMenu = struct {
    active: bool = false,
    load_state: ModelMenuLoadState = .loading,
    catalog_state: ModelMenuCatalogState = .{},
    items: std.ArrayList(ModelMenuItem) = .empty,
    shows_display_names: bool = false,
    provider_index: usize = 0,
    selected_index: usize = 0,
    window_start: usize = 0,

    pub fn deinit(self: *ModelMenu, alloc: Allocator) void {
        self.clearSnapshot(alloc);
        self.* = .{};
    }

    /// The search changed, so the highlight goes back to the first match.
    pub fn resetForQuery(self: *ModelMenu) void {
        self.selected_index = 0;
        self.window_start = 0;
    }

    pub fn providerFilter(self: *const ModelMenu) ModelProviderFilter {
        return @fromBackingInt(@intCast(@min(self.provider_index, model_provider_filter_count - 1)));
    }

    pub fn filteredItemCount(self: *const ModelMenu, query: []const u8) usize {
        return modelMenuFilteredItemCount(self.items.items, self.providerFilter(), query, self.shows_display_names);
    }

    pub fn itemAt(self: *const ModelMenu, query: []const u8, display_index: usize) ?*const ModelMenuItem {
        return modelMenuItemAt(self.items.items, self.providerFilter(), query, self.shows_display_names, display_index);
    }

    pub fn moveVisibleItems(self: *ModelMenu, query: []const u8, delta: i32, visible_items: u16) bool {
        const item_count = self.filteredItemCount(query);
        if (!self.active or self.load_state != .ready or item_count == 0) return false;
        list_window.advanceSelectionWithin(&self.selected_index, &self.window_start, item_count, delta, @max(visible_items, 1));
        return true;
    }

    pub fn moveProvider(self: *ModelMenu, delta: i32) bool {
        if (!self.active or self.load_state != .ready or delta == 0) return false;
        const filter_count = model_provider_filter_count;
        if (filter_count <= 1) return false;

        const available = modelProviderAvailableMask(self.items.items);
        const current = @min(self.provider_index, filter_count - 1);
        const direction: i32 = if (delta < 0) -1 else 1;
        var next: i32 = @intCast(current);
        for (0..filter_count) |_| {
            next += direction;
            if (next < 0) next = @as(i32, @intCast(filter_count)) - 1;
            if (next >= @as(i32, @intCast(filter_count))) next = 0;
            if (!available[@intCast(next)]) continue;
            if (next == current) return false;
            self.provider_index = @intCast(next);
            self.selected_index = 0;
            self.window_start = 0;
            return true;
        }
        return false;
    }

    pub fn selectedModelAlloc(self: *const ModelMenu, alloc: Allocator, query: []const u8) !?[]u8 {
        if (!self.active or self.load_state != .ready) return null;
        const item = self.itemAt(query, self.selected_index) orelse return null;
        return try alloc.dupe(u8, item.id);
    }

    fn clearSnapshot(self: *ModelMenu, alloc: Allocator) void {
        for (self.items.items) |item| item.deinit(alloc);
        self.items.deinit(alloc);
        self.items = .empty;
        self.shows_display_names = false;
        self.provider_index = 0;
        self.selected_index = 0;
        self.window_start = 0;
    }
};

pub fn modelMenuFilteredItemCount(
    items: []const ModelMenuItem,
    provider_filter: ModelProviderFilter,
    query: []const u8,
    shows_display_names: bool,
) usize {
    if (fuzzy_match.isEmptyQuery(query)) {
        if (provider_filter == .all) return items.len;
        var total: usize = 0;
        for (items) |item| total += @intFromBool(providerMatchesFilter(item.provider, provider_filter));
        return total;
    }
    return modelMenuRanking(items, provider_filter, query, shows_display_names).count();
}

/// Returns the row at `display_index`. Better matches list first, and rows
/// that match equally well keep catalog order.
pub fn modelMenuItemAt(
    items: []const ModelMenuItem,
    provider_filter: ModelProviderFilter,
    query: []const u8,
    shows_display_names: bool,
    display_index: usize,
) ?*const ModelMenuItem {
    if (fuzzy_match.isEmptyQuery(query)) {
        if (provider_filter == .all) return if (display_index < items.len) &items[display_index] else null;
        var remaining = display_index;
        for (items) |*item| {
            if (!providerMatchesFilter(item.provider, provider_filter)) continue;
            if (remaining == 0) return item;
            remaining -= 1;
        }
        return null;
    }
    const position = modelMenuRanking(items, provider_filter, query, shows_display_names).at(display_index) orelse return null;
    return &items[position];
}

/// Result of one pass over a model list: the total match count, the first
/// `len` ranked base positions (ranks `0..len`), and the bucket histogram
/// needed to collect a scrolled window without recomputing counts.
fn ModelMenuScan(comptime max_top: usize) type {
    return struct {
        total: usize = 0,
        positions: [max_top]usize = undefined,
        len: usize = 0,
        ranking_counts: ?[fuzzy_match.rank_bucket_count]usize = null,
    };
}

/// Counts every matching model and captures up to `max_top` leading ranked
/// base indices in a single pass (or O(1) when the query is empty on `.all`).
pub fn modelMenuScanTop(
    comptime max_top: usize,
    items: []const ModelMenuItem,
    provider_filter: ModelProviderFilter,
    query: []const u8,
    shows_display_names: bool,
) ModelMenuScan(max_top) {
    var result: ModelMenuScan(max_top) = .{};
    if (fuzzy_match.isEmptyQuery(query)) {
        if (provider_filter == .all) {
            result.total = items.len;
            result.len = @min(items.len, max_top);
            for (0..result.len) |i| result.positions[i] = i;
            return result;
        }
        for (items, 0..) |item, i| {
            if (!providerMatchesFilter(item.provider, provider_filter)) continue;
            if (result.len < max_top) {
                result.positions[result.len] = i;
                result.len += 1;
            }
            result.total += 1;
        }
        return result;
    }
    const scan = modelMenuRanking(items, provider_filter, query, shows_display_names).scanTop(max_top);
    result.total = scan.total;
    result.len = scan.len;
    @memcpy(result.positions[0..scan.len], scan.positions[0..scan.len]);
    result.ranking_counts = scan.counts;
    return result;
}

/// Writes up to `out.len` ranked base indices starting at `start`, reusing
/// `scan.positions` when the window lies inside the captured top slice and
/// otherwise scanning at most once.
pub fn modelMenuCollectWindow(
    comptime max_top: usize,
    items: []const ModelMenuItem,
    provider_filter: ModelProviderFilter,
    query: []const u8,
    shows_display_names: bool,
    scan: *const ModelMenuScan(max_top),
    start: usize,
    out: []usize,
) usize {
    if (out.len == 0 or start >= scan.total) return 0;
    const want = @min(out.len, scan.total - start);
    if (start + want <= scan.len) {
        @memcpy(out[0..want], scan.positions[start .. start + want]);
        return want;
    }
    if (scan.ranking_counts) |*counts| {
        return modelMenuRanking(items, provider_filter, query, shows_display_names).collectRange(counts, start, out[0..want]);
    }
    if (provider_filter == .all) {
        for (0..want) |offset| out[offset] = start + offset;
        return want;
    }
    var skipped: usize = 0;
    var written: usize = 0;
    for (items, 0..) |item, i| {
        if (!providerMatchesFilter(item.provider, provider_filter)) continue;
        if (skipped < start) {
            skipped += 1;
            continue;
        }
        out[written] = i;
        written += 1;
        if (written == want) break;
    }
    return written;
}

/// The inverse of `modelMenuItemAt` for the first item with `id`.
fn modelMenuDisplayIndex(
    items: []const ModelMenuItem,
    provider_filter: ModelProviderFilter,
    query: []const u8,
    shows_display_names: bool,
    id: []const u8,
) ?usize {
    const position = for (items, 0..) |item, position| {
        if (std.mem.eql(u8, item.id, id)) break position;
    } else return null;
    if (fuzzy_match.isEmptyQuery(query)) {
        if (provider_filter == .all) return position;
        if (!providerMatchesFilter(items[position].provider, provider_filter)) return null;
        var rank: usize = 0;
        for (items[0..position]) |item| rank += @intFromBool(providerMatchesFilter(item.provider, provider_filter));
        return rank;
    }
    return modelMenuRanking(items, provider_filter, query, shows_display_names).rankOf(position);
}

/// Matches a model on its full id, provider prefix included, so one query
/// can name both the provider and the model, and on the model's own name
/// after the last `/`, so typing that name exactly lists it first:
/// `gpt-4o` finds `openai/gpt-4o` before `openai/gpt-4o-mini`.
pub fn modelIdMatch(query: []const u8, id: []const u8) ?fuzzy_match.Match {
    const slash = std.mem.findScalarLast(u8, id, '/') orelse return fuzzy_match.match(query, &.{.{ .text = id }});
    return fuzzy_match.match(query, &.{ .{ .text = id }, .{ .text = id[slash + 1 ..] } });
}

/// The Models menu in catalog order, without the rows outside the provider
/// tab.
const ModelMenuMatches = struct {
    items: []const ModelMenuItem,
    provider_filter: ModelProviderFilter,
    query: []const u8,
    shows_display_names: bool = false,

    pub fn matchAt(self: ModelMenuMatches, position: usize) ?fuzzy_match.Match {
        const item = self.items[position];
        if (!providerMatchesFilter(item.provider, self.provider_filter)) return null;
        if (self.shows_display_names) if (item.name) |name| {
            if (std.mem.findScalarLast(u8, item.id, '/')) |slash| {
                return fuzzy_match.match(self.query, &.{
                    .{ .text = name },
                    .{ .text = item.id },
                    .{ .text = item.id[slash + 1 ..] },
                });
            }
            return fuzzy_match.match(self.query, &.{
                .{ .text = name },
                .{ .text = item.id },
            });
        };
        return modelIdMatch(self.query, item.id);
    }
};

fn modelMenuRanking(
    items: []const ModelMenuItem,
    provider_filter: ModelProviderFilter,
    query: []const u8,
    shows_display_names: bool,
) fuzzy_match.Ranking(ModelMenuMatches) {
    return .{
        .context = .{
            .items = items,
            .provider_filter = provider_filter,
            .query = query,
            .shows_display_names = shows_display_names,
        },
        .len = items.len,
    };
}

/// The catalog's ids matched the same way, for inline `/model` suggestions.
const CatalogIdMatches = struct {
    entries: []const model_catalog.ModelCatalogEntry,
    query: []const u8,

    pub fn matchAt(self: CatalogIdMatches, position: usize) ?fuzzy_match.Match {
        return modelIdMatch(self.query, self.entries[position].id);
    }
};

fn providerFilter(provider: []const u8) ModelProviderFilter {
    return if (std.ascii.eqlIgnoreCase(provider, "anthropic"))
        .anthropic
    else if (std.ascii.eqlIgnoreCase(provider, "openai"))
        .openai
    else if (std.ascii.eqlIgnoreCase(provider, "xai"))
        .xai
    else if (std.ascii.eqlIgnoreCase(provider, "zai"))
        .zai
    else
        .others;
}

/// Which provider tabs are available for `items`, computed in one pass with
/// early exit once every specific provider bucket is seen.
pub fn modelProviderAvailableMask(items: []const ModelMenuItem) [model_provider_filter_count]bool {
    var seen: [model_provider_filter_count]bool = @splat(false);
    var specific_count: usize = 0;
    for (items) |item| {
        const idx = @backingInt(providerFilter(item.provider));
        if (!seen[idx]) {
            seen[idx] = true;
            specific_count += 1;
            if (specific_count == model_provider_filter_count - 1) break;
        }
    }
    if (specific_count <= 1) seen = @splat(false);
    seen[@backingInt(ModelProviderFilter.all)] = true;
    return seen;
}

fn modelProviderFilterAvailable(items: []const ModelMenuItem, filter: ModelProviderFilter) bool {
    if (filter == .all) return true;
    return modelProviderAvailableMask(items)[@backingInt(filter)];
}

fn providerMatchesFilter(provider: []const u8, filter: ModelProviderFilter) bool {
    return filter == .all or providerFilter(provider) == filter;
}

/// Whether the provider tab `filter` lists `item`, whatever is typed.
pub fn modelProviderFilterKeeps(item: ModelMenuItem, filter: ModelProviderFilter) bool {
    return providerMatchesFilter(item.provider, filter);
}

/// One catalog fetch, an owned `std.Io` task. Its worker reads only its own
/// copies and its own cancel flag, and reaches the runtime only through
/// `completeFetch`, which drops the result of a fetch a cancel retired, so a
/// late fetch never lands in a newer catalog.
const Fetch = struct {
    /// The runtime's `fetch_generation` when the fetch started.
    generation: u64,
    first_load: bool,
    cancel: std.atomic.Value(bool) = .init(false),
    /// Set as the task's last step, so the await that frees it finds it done.
    done: std.atomic.Value(bool) = .init(false),
    future: std.Io.Future(void) = undefined,
    /// The next fetch on `Runtime.retired_fetches`.
    next: ?*Fetch = null,
};

pub const Runtime = struct {
    const Self = @This();

    /// Thread-safe: each fetch's task allocates its catalog with it, and any
    /// thread that reads the cache may free an ended fetch (`reapFetches`).
    alloc: Allocator,
    models_path: []const u8,
    catalog: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty,
    mutex: std.Io.Mutex = .init,
    /// The running fetch. Guarded by `mutex`, like the two fields below.
    fetch: ?*Fetch = null,
    /// Fetches a cancel stopped, which may still run. Each is freed once it
    /// ended (`reapFetches`), and `deinit` awaits the rest.
    retired_fetches: ?*Fetch = null,
    /// Changes on every cancel, so `completeFetch` drops a result from a
    /// fetch that started before it.
    fetch_generation: u64 = 0,
    state: ModelCacheState = .idle,
    catalog_source: CatalogSource = .network,
    /// The home folder whose fx folder keeps the catalog copies, or null to
    /// keep none. Set once before the first fetch; borrowed, it outlives the
    /// runtime, as an environment string does.
    copy_home: ?[]const u8 = null,
    /// A fetch is running. The first load sets `.loading`. A retry keeps
    /// `.failed`, so a request waits only `catalog_fetch_wait_ms` for
    /// it; `isLoading` reports the retry to the picker. A revalidation of a
    /// ready catalog leaves the state alone.
    fetch_in_flight: bool = false,
    /// Consecutive failed fetches. A success or reset clears it.
    failure_streak: u32 = 0,
    /// After a failure, no fetch starts before this time, whatever the trigger.
    retry_not_before_ms: i64 = 0,
    /// A finished revalidation waiting for `pollLoadTransition` to adopt it.
    /// Owns any loaded catalog.
    staged: ?model_catalog.FetchResult = null,
    completion_pending: bool = false,
    last_attempt_ms: i64 = 0,
    requested_access: ?model_catalog.AccessMetadata = null,
    outcome: CatalogOutcome = .{},
    from_profile_settings: bool = false,
    shows_display_names: bool = false,
    /// The provider whose catalog this is. The menu's Ultrafast badge follows its route.
    catalog_provider: model_provider.ProviderId = .gateway,
    menu: ModelMenu = .{},
    /// Whether this credential's team has Token Pass: the answer fx saved
    /// for the team, then the credits check, the provider that served its
    /// requests, and Token Pass denials. It resets with the catalog, since
    /// both belong to one credential and team, and every change is published
    /// to `token_pass_team`. Main thread only, so the mutex does not guard
    /// it.
    token_pass: token_pass_mod.Tracker = .{},
    /// Counts credential changes, so a credits reply that started for an
    /// earlier credential does not speak for this one.
    token_pass_epoch: u32 = 0,
    first_frame_painted: bool = false,
    deferred_trigger: ?LoadTrigger = null,
    /// A `/model <name>` typed before a loaded catalog could resolve it. It
    /// waits here for the load, so the input loop never fetches the list
    /// (RULES.md R2.1). Owned; main thread only.
    held_model_query: ?[]u8 = null,
    /// Set when the catalog is reset or replaced, or the chat changes, after
    /// the query was held: the list it waits for is not the one it named a
    /// model of, so the query is dropped, never applied.
    held_model_query_stale: bool = false,
    /// Active missing-model wait generation captured when `held_model_query`
    /// was submitted (0 means no wait existed at submission).
    held_model_query_wait_gen: u64 = 0,

    pub fn init(alloc: Allocator, models_path: []const u8) Self {
        return .{
            .alloc = alloc,
            .models_path = models_path,
        };
    }

    pub fn deinit(self: *Self) void {
        self.dropHeldModelQuery("shutdown");
        self.retireFetch();
        // The app's end, off the input loop: the fetches read through `self`.
        while (self.retired_fetches) |fetch| {
            self.retired_fetches = fetch.next;
            fetch.future.await(io_mod.getIo());
            self.alloc.destroy(fetch);
        }
        self.discardStagedLocked();
        self.menu.deinit(self.alloc);
        model_catalog.freeModelCatalog(self.alloc, &self.catalog);
    }

    /// Keeps a copy of each catalog this runtime fetches under `home`'s fx
    /// folder, and starts a launch's first load from it. `home` must outlive
    /// the runtime.
    pub fn keepCopiesUnder(self: *Self, home: []const u8) void {
        self.copy_home = home;
    }

    pub fn noteFirstFramePainted(self: *Self) ?LoadTrigger {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.first_frame_painted = true;
        const trigger = self.deferred_trigger;
        self.deferred_trigger = null;
        return trigger;
    }

    fn startWarmup(
        self: *Self,
        provider: model_catalog.Provider,
        access: credentials.CatalogAccess,
        trigger: LoadTrigger,
    ) void {
        self.startWarmupWithSharedSignIn(provider, access, trigger, null);
    }

    /// Starts a warmup for `access`. With a shared sign-in, the warmup fetches
    /// with its stored token, and after a 401 tries once more with a stored
    /// token that replaced the rejected one before it falls back to the public
    /// list.
    pub fn startWarmupWithSharedSignIn(
        self: *Self,
        provider: model_catalog.Provider,
        access: credentials.CatalogAccess,
        trigger: LoadTrigger,
        shared_sign_in: ?auth_runtime.SharedSignIn,
    ) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        const wait_for_first_frame = provider.fetch_starts_helper and !self.first_frame_painted;
        if (wait_for_first_frame) {
            self.deferred_trigger = trigger;
        }
        self.mutex.unlock(io_mod.getIo());
        if (wait_for_first_frame) {
            debug_trace.logf("catalog", "model_cache_warmup_deferred reason=helper_waits_for_first_frame", .{});
            return;
        }

        self.from_profile_settings = provider.provider_id == .configured;
        self.shows_display_names = provider.shows_display_names;
        self.catalog_provider = provider.provider_id;
        const load = self.beginLoad(access, provider.refresh_interval_ms, trigger) orelse return;
        const generation = load.generation;

        const failed_to_copy: model_catalog.FetchResult = .{ .failed = .{
            .access = .init(access),
            .anonymous_fallback_used = false,
            .failure = .{ .category = .resource_exhausted },
        } };
        var owned_access = OwnedCatalogAccess.init(self.alloc, access) catch {
            _ = self.completeFetch(generation, failed_to_copy);
            return;
        };
        const owned_sign_in: ?OwnedSignIn = if (shared_sign_in) |value| OwnedSignIn.init(self.alloc, value) catch {
            owned_access.deinit(self.alloc);
            _ = self.completeFetch(generation, failed_to_copy);
            return;
        } else null;

        const fetch = self.startFetch(load, provider, owned_access, owned_sign_in) orelse {
            var failed_access = owned_access;
            const failure = model_catalog.FailedOutcome{
                .access = .init(failed_access.access),
                .anonymous_fallback_used = false,
                .failure = .{ .category = .runtime, .retryable = true },
            };
            failed_access.deinit(self.alloc);
            if (owned_sign_in) |value| {
                var failed_sign_in = value;
                failed_sign_in.deinit(self.alloc);
            }
            _ = self.completeFetch(generation, .{ .failed = failure });
            return;
        };
        self.mutex.lockUncancelable(io_mod.getIo());
        self.fetch = fetch;
        self.mutex.unlock(io_mod.getIo());
    }

    /// Starts `fetchTask`, which takes the copies. Null when it could not
    /// start; the copies are still the caller's then.
    fn startFetch(
        self: *Self,
        load: BegunLoad,
        provider: model_catalog.Provider,
        owned_access: OwnedCatalogAccess,
        owned_sign_in: ?OwnedSignIn,
    ) ?*Fetch {
        const fetch = self.alloc.create(Fetch) catch return null;
        fetch.* = .{ .generation = load.generation, .first_load = load.first_load };
        fetch.future = io_mod.getIo().concurrent(fetchTask, .{ self, fetch, provider, owned_access, owned_sign_in }) catch {
            self.alloc.destroy(fetch);
            return null;
        };
        return fetch;
    }

    /// Loads the catalog inline for cooperative single-threaded hosts.
    pub fn loadCooperative(
        self: *Self,
        provider: model_catalog.Provider,
        access: credentials.CatalogAccess,
    ) void {
        self.from_profile_settings = provider.provider_id == .configured;
        self.shows_display_names = provider.shows_display_names;
        self.catalog_provider = provider.provider_id;
        const load = self.beginLoad(access, provider.refresh_interval_ms, .activity) orelse return;

        var cancel: std.atomic.Value(bool) = .init(false);
        _ = self.completeFetch(load.generation, model_catalog.fetchWithPublicFallback(provider, self.alloc, .{
            .access = access,
            .endpoint = self.models_path,
            .cancel_flag = &cancel,
            .view = .picker,
        }));
    }

    /// Returns the load that starts, or null when none should start.
    fn beginLoad(
        self: *Self,
        access: credentials.CatalogAccess,
        refresh_interval_ms: ?i64,
        trigger: LoadTrigger,
    ) ?BegunLoad {
        self.reapFetches();

        const requested_access = model_catalog.AccessMetadata.init(access);
        self.mutex.lockUncancelable(io_mod.getIo());
        const access_changed = self.state != .idle and
            (self.requested_access == null or
                !std.meta.eql(self.requested_access.?, requested_access));
        var reused_public_catalog = false;
        // A fetch started or staged under the old access would overwrite the
        // reused provenance, so only an idle ready catalog is reused; anything
        // else resets below.
        if (access_changed and
            self.state == .ready and
            !self.fetch_in_flight and
            self.staged == null and
            requested_access.level == .public_only)
        {
            if (self.outcome.loaded) |*loaded| {
                if (loaded.access.level == .public_only) {
                    self.requested_access = requested_access;
                    loaded.* = .{ .access = requested_access };
                    self.outcome.last_failure = null;
                    if (self.menu.active) {
                        self.menu.catalog_state = modelMenuCatalogState(self.outcome, self.from_profile_settings);
                    }
                    reused_public_catalog = true;
                }
            }
        }
        self.mutex.unlock(io_mod.getIo());
        if (reused_public_catalog) return null;
        if (access_changed) self.reset();

        const now = model_catalog.clockMs();
        self.mutex.lockUncancelable(io_mod.getIo());
        // A clock that moved backwards makes every elapsed check due.
        const elapsed = if (now < self.last_attempt_ms) std.math.maxInt(i64) else now - self.last_attempt_ms;
        const expired = if (refresh_interval_ms) |interval| elapsed >= interval else false;
        const picker_due = trigger == .picker_open and elapsed >= picker_revalidate_floor_ms;
        // A retained catalog whose refresh failed retries once its backoff ends.
        const retry_due = if (self.outcome.last_failure) |failed| failed.failure.retryable else false;
        const backoff_over = now < self.last_attempt_ms or now >= self.retry_not_before_ms;
        // A staged revalidation is newer than anything a fetch would start now.
        // A fetch that finished after the reap above is still held; the next
        // trigger frees it before starting another.
        const should_load = !self.fetch_in_flight and self.staged == null and self.fetch == null and backoff_over and switch (self.state) {
            .idle, .failed => true,
            .ready => expired or picker_due or retry_due,
            .loading => false,
        };
        if (!should_load) {
            self.mutex.unlock(io_mod.getIo());
            return null;
        }
        // A first load, and a failed catalog's retry, holds request
        // resolution for at most `catalog_fetch_wait_ms`. A revalidation
        // runs behind the state readers already see.
        const first_load = self.state == .idle;
        if (first_load) self.state = .loading;
        self.fetch_in_flight = true;
        self.last_attempt_ms = now;
        self.requested_access = requested_access;
        const failure_streak = self.failure_streak;
        const generation = self.fetch_generation;
        self.mutex.unlock(io_mod.getIo());
        debug_trace.logf("catalog", "model catalog load begin trigger={s} first_load={s} expired={s} failure_streak={d}", .{
            @tagName(trigger),
            boolLabel(first_load),
            boolLabel(expired),
            failure_streak,
        });
        return .{ .generation = generation, .first_load = first_load };
    }

    pub fn reset(self: *Self) void {
        self.markHeldModelQueryStale();
        self.retireFetch();

        self.mutex.lockUncancelable(io_mod.getIo());
        self.discardStagedLocked();
        self.menu.deinit(self.alloc);
        const preserve_public = if (self.outcome.loaded) |loaded|
            loaded.access.level == .public_only
        else
            false;
        if (!preserve_public) {
            model_catalog.freeModelCatalog(self.alloc, &self.catalog);
            self.catalog = .empty;
            self.outcome = .{};
            self.catalog_source = .network;
        }
        self.state = .idle;
        self.completion_pending = false;
        self.last_attempt_ms = 0;
        // A new credential or provider deserves an immediate load.
        self.failure_streak = 0;
        self.retry_not_before_ms = 0;
        self.requested_access = null;
        self.mutex.unlock(io_mod.getIo());
        if (self.token_pass.status != .unknown) {
            debug_trace.logf("catalog", "token pass status reset reason=credential_changed", .{});
        }
        self.token_pass = .{};
        token_pass_team.clear();
        self.token_pass_epoch +%= 1;
    }

    /// Starts this credential's status from the answer fx saved for its
    /// team, before the credits check answers.
    pub fn adoptSavedTokenPass(self: *Self, saved: ?token_pass_mod.Answer) void {
        self.token_pass = token_pass_mod.Tracker.fromSaved(saved);
        if (saved != null) debug_trace.logf("catalog", "token pass status={t} source=saved", .{self.token_pass.status});
        token_pass_team.publishAnswer(saved, false);
    }

    /// Records what AI Gateway said about this team; `source` names how,
    /// for the trace.
    pub fn observeTokenPassAnswer(self: *Self, answer: token_pass_mod.Answer, source: []const u8) void {
        // Published even when the status stays: an answer AI Gateway gives
        // in this run outranks the catalog's marks from then on.
        token_pass_team.publishAnswer(answer, !std.mem.eql(u8, source, token_pass_team.catalog_source));
        const changed = switch (answer) {
            .has_pass => self.token_pass.observeCredit(),
            .no_pass => self.token_pass.observeNoPass(),
        };
        if (!changed) return;
        debug_trace.logf("catalog", "token pass status={t} source={s}", .{ self.token_pass.status, source });
    }

    pub fn tokenPassStatus(self: *const Self) token_pass_mod.Status {
        return self.token_pass.status;
    }

    pub fn resetForProviderChange(self: *Self) void {
        debug_trace.logf("catalog", "model catalog reset reason=provider_changed", .{});
        self.reset();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        model_catalog.freeModelCatalog(self.alloc, &self.catalog);
        self.catalog = .empty;
        self.outcome = .{};
        self.catalog_source = .network;
        self.from_profile_settings = false;
        self.shows_display_names = false;
        self.catalog_provider = .gateway;
    }

    /// Installs a catalog that was completely fetched and validated before the
    /// caller's publication boundary. Ownership transfers without allocation.
    pub fn adoptOwnedCatalog(
        self: *Self,
        access: credentials.CatalogAccess,
        owned_catalog: *std.ArrayList(model_catalog.ModelCatalogEntry),
        shows_display_names: bool,
        provider_id: model_provider.ProviderId,
    ) void {
        self.markHeldModelQueryStale();
        self.retireFetch();

        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.discardStagedLocked();
        self.menu.deinit(self.alloc);
        model_catalog.freeModelCatalog(self.alloc, &self.catalog);
        self.catalog = owned_catalog.*;
        owned_catalog.* = .empty;
        self.catalog_source = .network;
        token_pass_team.publishCatalog(self.catalog.items);
        self.outcome = .{ .loaded = .{
            .access = model_catalog.AccessMetadata.init(access),
        } };
        self.from_profile_settings = false;
        self.shows_display_names = shows_display_names;
        self.catalog_provider = provider_id;
        self.state = .ready;
        self.completion_pending = true;
        self.last_attempt_ms = model_catalog.clockMs();
        self.failure_streak = 0;
        self.retry_not_before_ms = 0;
        self.requested_access = model_catalog.AccessMetadata.init(access);
        const entries = self.catalog.items.len;
        diagnostics.recordModelCatalogEvent(false, .load, "outcome=adopted entries={d}", .{entries});
    }

    /// True while a fetch runs and no catalog is ready to show: the first load,
    /// or a retry of a failed catalog. A revalidation of a ready catalog is not
    /// loading, so readers keep showing the models they have.
    pub fn isLoading(self: *Self) bool {
        self.reapFetches();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return switch (self.state) {
            .loading => true,
            .failed => self.fetch_in_flight,
            .idle, .ready => false,
        };
    }

    pub fn openMenu(self: *Self) !void {
        self.reapFetches();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());

        var next: ModelMenu = .{ .active = true };
        errdefer next.deinit(self.alloc);
        try self.refreshMenuLocked(&next, "");
        self.menu.deinit(self.alloc);
        self.menu = next;
    }

    pub fn closeMenu(self: *Self) void {
        self.menu.deinit(self.alloc);
    }

    /// The owner's publication boundary: adopts a staged revalidation and
    /// refreshes an open menu, whose highlight stays on its model among the
    /// models `menu_query`, the composer text, lists. Call it where no
    /// borrowed catalog id is held.
    pub fn pollLoadTransition(self: *Self, menu_query: []const u8) !bool {
        self.reapFetches();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.staged) |staged| {
            self.staged = null;
            self.applyFetchLocked(staged).record();
        }
        if (!self.completion_pending) return false;

        if (self.menu.active) try self.refreshMenuLocked(&self.menu, menu_query);
        self.completion_pending = false;
        return true;
    }

    /// Whether a catalog has loaded, so it names each listed model's levels.
    pub fn isReady(self: *Self) bool {
        self.reapFetches();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.state == .ready;
    }

    pub fn isFailed(self: *Self) bool {
        self.reapFetches();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.state == .failed;
    }

    /// Why the catalog is down, or null while it loads, after it loaded, or
    /// when a failed refresh kept the earlier catalog.
    pub fn downFailure(self: *Self) ?model_catalog.FailureCategory {
        self.reapFetches();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.state != .failed) return null;
        const failed = self.outcome.last_failure orelse return .runtime;
        return failed.failure.category;
    }

    /// Keeps `query` until the catalog load ends, in place of any query held
    /// before it: the newest `/model <name>` wins.
    pub fn holdModelQuery(self: *Self, query: []const u8) !void {
        return self.holdModelQueryWithWaitGen(query, 0);
    }

    pub fn holdModelQueryWithWaitGen(self: *Self, query: []const u8, wait_gen: u64) !void {
        const copy = try self.alloc.dupe(u8, query);
        self.dropHeldModelQuery("replaced");
        self.held_model_query = copy;
        self.held_model_query_stale = false;
        self.held_model_query_wait_gen = wait_gen;
    }

    /// Frees a held query, if any, and says why in the trace.
    pub fn dropHeldModelQuery(self: *Self, reason: []const u8) void {
        const query = self.held_model_query orelse return;
        debug_trace.logf("catalog", "held model query dropped reason={s} bytes={d}", .{ reason, query.len });
        self.alloc.free(query);
        self.held_model_query = null;
        self.held_model_query_stale = false;
        self.held_model_query_wait_gen = 0;
    }

    /// Marks a held query as one to drop: its catalog was reset or replaced,
    /// or its chat closed.
    pub fn markHeldModelQueryStale(self: *Self) void {
        if (self.held_model_query != null) self.held_model_query_stale = true;
    }

    pub fn heldModelQueryIsStale(self: *const Self) bool {
        return self.held_model_query != null and self.held_model_query_stale;
    }

    pub fn holdsModelQuery(self: *const Self) bool {
        return self.held_model_query != null;
    }

    pub fn heldModelQueryWaitGen(self: *const Self) u64 {
        return if (self.held_model_query != null) self.held_model_query_wait_gen else 0;
    }

    /// The held query, which the caller then owns, or null.
    pub fn takeHeldModelQuery(self: *Self) ?[]u8 {
        const query = self.held_model_query orelse return null;
        self.held_model_query = null;
        self.held_model_query_stale = false;
        self.held_model_query_wait_gen = 0;
        return query;
    }

    pub fn snapshotCachedModelIds(self: *Self, alloc: Allocator) !?std.ArrayList([]u8) {
        self.reapFetches();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.state != .ready or self.catalog.items.len == 0) return null;

        return try model_catalog.projectModelIds(alloc, self.catalog.items);
    }

    /// The ids of the list that answers for `model` (`answeringListLocked`),
    /// or null when no list can say. The caller owns the list and each id.
    pub fn snapshotModelIdsAnswering(self: *Self, alloc: Allocator, model: []const u8) !?std.ArrayList([]u8) {
        self.reapFetches();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const list = self.answeringListLocked(model) orelse return null;
        if (list.len == 0) return null;
        return try model_catalog.projectModelIds(alloc, list);
    }

    /// Whether a list that answers for `model` was read, so the levels it
    /// names for it are the model's own. It never waits: while only this
    /// launch's fetch can say, no list answers.
    pub fn catalogAnswersFor(self: *Self, model: []const u8) bool {
        self.reapFetches();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.answeringListLocked(model) != null;
    }

    /// `model`'s entry as `resolveForRequest` reads it: from the catalog
    /// readers see or, while that is the saved copy, from the fetched list
    /// waiting for `pollLoadTransition`.
    pub fn metadataForModel(self: *Self, model: []const u8) ?model_capabilities.GatewayMetadata {
        self.reapFetches();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.state != .ready) return null;
        return self.newestMetadataLocked(model);
    }

    pub const TraceSnapshot = struct {
        state: []const u8,
        entries: usize,
        /// Null before the first fetch for the current access.
        last_attempt_age_ms: ?i64,
        failure_category: ?[]const u8,
        failure_http_status: ?std.http.Status,
        failure_retryable: bool,
        anonymous_fallback: bool,
    };

    /// Point-in-time catalog state for the /trace report; the returned struct
    /// owns no memory and stays valid after the lock is released.
    pub fn snapshotForTrace(self: *Self) TraceSnapshot {
        self.reapFetches();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const failure = self.outcome.last_failure;
        return .{
            .state = @tagName(self.state),
            .entries = self.catalog.items.len,
            .last_attempt_age_ms = if (self.last_attempt_ms > 0) model_catalog.clockMs() - self.last_attempt_ms else null,
            .failure_category = if (failure) |failed| @tagName(failed.failure.category) else null,
            .failure_http_status = if (failure) |failed| failed.failure.http_status else null,
            .failure_retryable = if (failure) |failed| failed.failure.retryable else false,
            .anonymous_fallback = if (failure) |failed| failed.anonymous_fallback_used else false,
        };
    }

    /// Waits up to `bound_ms`, `launch_effort_catalog_wait_ms` for the app,
    /// for the catalog, for a turn that checks a launch effort on `model`,
    /// and says whether the catalog can name the model's levels. It waits
    /// while a load is due or running, and while only this launch's fetch
    /// can say whether the saved copy's list has the model; a failed load
    /// that is not fetching again ends the wait at once.
    pub fn waitForLaunchEffort(self: *Self, model: []const u8, cancel_flag: *std.atomic.Value(bool), bound_ms: i64) model_capabilities.ResolveError!bool {
        const started_ms = model_catalog.clockMs();
        var began = false;
        // It polls, as `resolveForRequest` does: the wait also ends on the
        // turn's cancel flag, which nothing signals.
        while (true) {
            self.reapFetches();
            self.mutex.lockUncancelable(io_mod.getIo());
            const state = self.state;
            const waits = self.launchEffortWaitsLocked(model);
            const answers = self.answeringListLocked(model) != null;
            self.mutex.unlock(io_mod.getIo());
            const waited_ms = model_catalog.clockMs() - started_ms;
            const settled: ?[]const u8 = if (waits)
                null
            else if (state == .ready)
                "ready"
            else
                "failed";
            const too_slow: ?[]const u8 = if (waited_ms >= bound_ms) "too_slow" else null;
            const outcome = settled orelse too_slow;
            if (outcome) |name| {
                debug_trace.logf("catalog", "launch effort catalog wait outcome={s} waited_ms={d}", .{ name, waited_ms });
                return !waits and answers;
            }
            if (!began) {
                began = true;
                debug_trace.logf("catalog", "launch effort catalog wait begin state={t}", .{state});
            }
            if (cancel_flag.load(.seq_cst)) return error.Cancelled;
            io_mod.sleep(std.time.ns_per_ms);
        }
    }

    /// A request waits a moment for a fetch in flight, the first load or a
    /// failed catalog's retry such as the one a submitted prompt starts, so
    /// a fetch that lands quickly gives it its limits. So does a request for
    /// a model the saved copy does not list, which may be newer than the
    /// copy.
    fn requestWaitsLocked(self: *const Self, model: []const u8) bool {
        return switch (self.state) {
            .loading => true,
            .failed => self.fetch_in_flight,
            .ready => self.fetch_in_flight and self.copyAnswerLocked(model) == .fetch_pending,
            .idle => false,
        };
    }

    /// Whether `waitForLaunchEffort` waits for the catalog: a load is due or
    /// running, or only the running fetch can name `model`. A request's read
    /// does not wait for a load that has not started (`requestWaitsLocked`).
    fn launchEffortWaitsLocked(self: *const Self, model: []const u8) bool {
        return self.state == .idle or self.requestWaitsLocked(model);
    }

    /// What the list readers see can say of `model`. Only a list this
    /// launch fetched refuses a model: one newer than the saved copy is
    /// never refused for missing from it.
    pub fn copyAnswerFor(self: *Self, model: []const u8) CopyAnswer {
        self.reapFetches();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.copyAnswerLocked(model);
    }

    fn copyAnswerLocked(self: *const Self, model: []const u8) CopyAnswer {
        if (self.state != .ready or self.catalog_source != .disk_copy) return .list_answers;
        if (model_catalog.findEntry(self.catalog.items, model) != null) return .list_answers;
        if (self.fetch_in_flight or self.fetchedListLocked() != null) return .fetch_pending;
        return .unknown;
    }

    /// The list that answers for `model`: the catalog readers see, unless
    /// that is the saved copy and does not list `model`; then this launch's
    /// fetched list once it landed. Null while no catalog is ready, or while
    /// no list this launch fetched can say.
    fn answeringListLocked(self: *const Self, model: []const u8) ?[]const model_catalog.ModelCatalogEntry {
        if (self.state != .ready) return null;
        if (self.catalog_source != .disk_copy) return self.catalog.items;
        if (model_catalog.findEntry(self.catalog.items, model) != null) return self.catalog.items;
        return self.fetchedListLocked();
    }

    /// This launch's fetched list, waiting for `pollLoadTransition` while
    /// readers see the saved copy, or null. An empty list is none:
    /// `applyFetchLocked` keeps the copy over it.
    fn fetchedListLocked(self: *const Self) ?[]const model_catalog.ModelCatalogEntry {
        if (self.catalog_source != .disk_copy) return null;
        const staged = self.staged orelse return null;
        const loaded = switch (staged) {
            .loaded => |loaded| loaded,
            .failed => return null,
        };
        if (loaded.catalog.items.len == 0) return null;
        return loaded.catalog.items;
    }

    pub fn resolveForRequest(
        self: *Self,
        model: []const u8,
        cancel_flag: *std.atomic.Value(bool),
    ) model_capabilities.ResolveError!model_capabilities.Capabilities {
        var wait_until_ms: ?i64 = null;
        while (true) {
            self.reapFetches();
            self.mutex.lockUncancelable(io_mod.getIo());
            const state = self.state;
            const metadata = if (state == .ready) self.newestMetadataLocked(model) else null;
            // A slow fetch, as on a slow link, never holds it longer than
            // `catalog_fetch_wait_ms`.
            const waits_for_fetch = self.requestWaitsLocked(model);
            self.mutex.unlock(io_mod.getIo());
            if (waits_for_fetch) {
                if (cancel_flag.load(.seq_cst)) {
                    debug_trace.logf(
                        "gateway",
                        "interactive model catalog lookup outcome=cancelled model={s}",
                        .{model},
                    );
                    diagnostics.recordModelCatalogEvent(false, .lookup, "outcome=cancelled model={s}", .{model});
                    return error.Cancelled;
                }
                const now = model_catalog.clockMs();
                const until = wait_until_ms orelse now + catalog_fetch_wait_ms;
                wait_until_ms = until;
                if (now < until) {
                    io_mod.sleep(std.time.ns_per_ms);
                    continue;
                }
            }
            if (state == .ready) {
                debug_trace.logf(
                    "gateway",
                    "interactive model catalog lookup outcome={s} model={s}",
                    .{ if (metadata != null) "ready_hit" else "missing_entry", model },
                );
                if (metadata == null) {
                    diagnostics.recordModelCatalogEvent(false, .lookup, "outcome=missing_entry model={s}", .{model});
                }
                return model_capabilities.resolveCapabilities(model, metadata);
            }
            const outcome: []const u8 = switch (state) {
                .loading => "first_load_too_slow",
                .failed => "cache_failed",
                .idle => "cache_unavailable",
                .ready => unreachable,
            };
            debug_trace.logf("gateway", "interactive model catalog lookup outcome={s} model={s}", .{ outcome, model });
            diagnostics.recordModelCatalogEvent(true, .lookup, "outcome={s} model={s}", .{ outcome, model });
            return model_capabilities.capabilitiesForModel(model);
        }
    }

    /// `model`'s entry in the list that answers for it (`answeringListLocked`).
    fn newestMetadataLocked(self: *const Self, model: []const u8) ?model_capabilities.GatewayMetadata {
        const list = self.answeringListLocked(model) orelse return null;
        const entry = model_catalog.findEntry(list, model) orelse return null;
        return model_catalog_metadata.fromCatalogEntry(entry.*);
    }

    pub fn catalogModelCompletion(self: *Self, model: []const u8) ?[]const u8 {
        self.reapFetches();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.state != .ready) return null;

        const entry = model_catalog.findEntry(self.catalog.items, model) orelse return null;
        return entry.id;
    }

    /// Fills `out` with catalog ids that match `query`, ranked like the model
    /// menu, and returns how many it wrote. The ids borrow catalog storage.
    pub fn modelCompletions(self: *Self, query: []const u8, out: [][]const u8) usize {
        self.reapFetches();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.state != .ready or out.len == 0) return 0;

        if (fuzzy_match.isEmptyQuery(query)) {
            const count = @min(out.len, self.catalog.items.len);
            for (0..count) |i| out[i] = self.catalog.items[i].id;
            return count;
        }

        const ranking: fuzzy_match.Ranking(CatalogIdMatches) = .{
            .context = .{ .entries = self.catalog.items, .query = query },
            .len = self.catalog.items.len,
        };
        const single_pass_limit = 32;
        if (out.len <= single_pass_limit) {
            const scan = ranking.scanTop(single_pass_limit);
            const count = @min(out.len, scan.len);
            for (0..count) |i| out[i] = self.catalog.items[scan.positions[i]].id;
            return count;
        }
        var matches = ranking.iterator();
        var count: usize = 0;
        while (count < out.len) : (count += 1) {
            const position = matches.next() orelse break;
            out[count] = self.catalog.items[position].id;
        }
        return count;
    }

    fn fetchTask(
        self: *Self,
        fetch: *Fetch,
        provider: model_catalog.Provider,
        owned_access: OwnedCatalogAccess,
        owned_sign_in: ?OwnedSignIn,
    ) void {
        // Runs last, after the copies below are freed.
        defer if (comptime @import("builtin").is_test) FetchesEnded.note();
        defer fetch.done.store(true, .release);
        var access = owned_access;
        defer access.deinit(self.alloc);
        var sign_in = owned_sign_in;
        defer if (sign_in) |*value| value.deinit(self.alloc);

        var fetch_access = access.access;
        var stored: ?CatalogSignIn = null;
        defer if (stored) |*active| active.deinit();
        if (sign_in) |value| {
            if (fetch_access.authorizationCredential()) |current| {
                if (fetch_access.credentialSource() == value.sign_in.source) {
                    stored = .{ .alloc = self.alloc, .sign_in = value.sign_in };
                    if (stored) |*active| {
                        if (active.storedToken(current)) |token| {
                            debug_trace.logf("catalog", "model catalog uses the stored credential reason=newer", .{});
                            fetch_access = fetch_access.withCredential(token);
                        }
                    }
                }
            }
        }

        const copy = self.copyFile(provider, access.access);
        if (fetch.first_load) if (copy) |file| self.adoptCopy(fetch.generation, file, access.access);

        const result = model_catalog.fetchWithPublicFallback(provider, self.alloc, .{
            .access = fetch_access,
            .endpoint = self.models_path,
            .cancel_flag = &fetch.cancel,
            .view = .picker,
            .renew_after_rejection = if (stored) |*active| active.hook() else null,
        });
        // The bytes are taken before the result lands, which may free its
        // catalog, and written after, so no request waits on the disk.
        const copy_bytes = if (copy != null) copyBytes(self.alloc, &result, access.access) else null;
        defer if (copy_bytes) |bytes| self.alloc.free(bytes);
        // A fetch a cancel retired read a catalog readers no longer see, so
        // it saves nothing, and a shutdown does not wait on its disk write.
        if (!self.completeFetch(fetch.generation, result)) return;
        if (copy) |file| if (copy_bytes) |bytes| {
            model_catalog_cache.writeBytes(self.alloc, file.home, &file.name, bytes) catch |err| {
                debug_trace.logf("catalog", "model catalog copy not saved err={s}", .{@errorName(err)});
            };
        };
    }

    const CopyFile = struct {
        /// Borrowed from `copy_home`.
        home: []const u8,
        name: model_catalog_cache.FileName,
    };

    /// The file that keeps this provider's catalog for `access`, or null when
    /// the runtime or the provider keeps no copy.
    fn copyFile(self: *Self, provider: model_catalog.Provider, access: credentials.CatalogAccess) ?CopyFile {
        const home = self.copy_home orelse return null;
        const scope = (provider.copyScope(self.alloc, self.models_path, access) catch return null) orelse return null;
        defer self.alloc.free(scope);
        return .{ .home = home, .name = model_catalog_cache.fileName(scope, .init(access)) };
    }

    /// Shows the saved copy while the first load's fetch is out, so a request
    /// and the picker never wait on the network for a catalog fx has seen.
    /// The fetch's own result replaces it as any revalidation does.
    fn adoptCopy(self: *Self, generation: u64, file: CopyFile, access: credentials.CatalogAccess) void {
        var copy = (model_catalog_cache.read(self.alloc, file.home, &file.name) catch |err| {
            debug_trace.logf("catalog", "model catalog copy not read err={s}", .{@errorName(err)});
            return;
        }) orelse return;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        // A reset, or a fetch that landed first, makes the copy stale. Until
        // the state is ready no reader borrows the catalog it replaces.
        if (generation != self.fetch_generation or self.state != .loading or copy.items.len == 0) {
            model_catalog.freeModelCatalog(self.alloc, &copy);
            return;
        }
        model_catalog.freeModelCatalog(self.alloc, &self.catalog);
        self.catalog = copy;
        self.outcome = .{ .loaded = .{ .access = .init(access) } };
        self.catalog_source = .disk_copy;
        self.state = .ready;
        self.completion_pending = true;
        // An earlier run's marks name the models but do not answer for the
        // team over the answer saved for it; this run's fetch does.
        token_pass_team.publishSavedCatalog(self.catalog.items);
        debug_trace.logf("catalog", "model catalog copy adopted entries={d}", .{self.catalog.items.len});
    }

    /// Publishes a finished fetch and takes ownership of its catalog. A first
    /// load lands at once: readers return nothing until the cache is ready, so
    /// none holds catalog memory. A revalidation waits in `staged` for
    /// `pollLoadTransition`, because UI readers borrow entry ids across calls
    /// within one frame. Returns false when a cancel retired the fetch, and
    /// the result was dropped.
    fn completeFetch(self: *Self, generation: u64, result: model_catalog.FetchResult) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (generation != self.fetch_generation) {
            // A cancel retired this fetch: a reset, a provider change, an
            // adopted catalog, or shutdown. The catalog it read is not the
            // one readers now see.
            debug_trace.logf("catalog", "model catalog dropped late fetch outcome={t}", .{std.meta.activeTag(result)});
            switch (result) {
                .loaded => |loaded| {
                    var catalog = loaded.catalog;
                    model_catalog.freeModelCatalog(self.alloc, &catalog);
                },
                .failed => {},
            }
            return false;
        }
        self.fetch_in_flight = false;
        self.completion_pending = true;
        debug_trace.logf("catalog", "model catalog load end outcome={t} elapsed_ms={d}", .{ std.meta.activeTag(result), model_catalog.clockMs() - self.last_attempt_ms });
        switch (result) {
            .loaded => {
                self.failure_streak = 0;
                self.retry_not_before_ms = 0;
            },
            // Cancellation comes only from a reset or shutdown, which
            // discards this result, so it is not a failure to back off from.
            .failed => |failed| if (failed.failure.category != .cancellation) {
                self.failure_streak +|= 1;
                const delay_ms = failureBackoffMs(self.failure_streak);
                self.retry_not_before_ms = model_catalog.clockMs() + delay_ms;
                debug_trace.logf("catalog", "model catalog fetch failed category={s} failure_streak={d} retry_in_ms={d}", .{
                    @tagName(failed.failure.category),
                    self.failure_streak,
                    delay_ms,
                });
            },
        }
        if (self.state == .ready) {
            std.debug.assert(self.staged == null);
            self.staged = result;
            return true;
        }
        self.applyFetchLocked(result).record();
        return true;
    }

    /// Installs a fetch result, keeping the previous catalog when the new one
    /// failed or came back empty. Takes ownership of a loaded catalog.
    fn applyFetchLocked(self: *Self, result: model_catalog.FetchResult) AppliedFetch {
        switch (result) {
            .failed => |failure| {
                self.outcome.last_failure = failure;
                self.state = if (self.outcome.loaded != null and self.catalog.items.len > 0) .ready else .failed;
                return .{ .failed = .{ .outcome = failure, .kept_previous = self.state == .ready } };
            },
            .loaded => |loaded| {
                var catalog = loaded.catalog;
                const reuse_previous = catalog.items.len == 0 and self.outcome.loaded != null and self.catalog.items.len > 0;
                if (reuse_previous) {
                    model_catalog.freeModelCatalog(self.alloc, &catalog);
                    self.outcome.last_failure = if (loaded.provenance.fallback_failure) |failure| .{
                        .access = loaded.provenance.access,
                        .anonymous_fallback_used = loaded.provenance.anonymous_fallback_used,
                        .failure = failure,
                    } else null;
                } else {
                    model_catalog.freeModelCatalog(self.alloc, &self.catalog);
                    self.catalog = catalog;
                    self.outcome = .{ .loaded = loaded.provenance };
                    self.catalog_source = .network;
                    token_pass_team.publishCatalog(self.catalog.items);
                }
                self.state = .ready;
                return .{ .ready = .{
                    .entries = self.catalog.items.len,
                    .reused_previous = reuse_previous,
                    .provenance = loaded.provenance,
                } };
            },
        }
    }

    fn discardStagedLocked(self: *Self) void {
        const staged = self.staged orelse return;
        self.staged = null;
        switch (staged) {
            .loaded => |loaded| {
                var catalog = loaded.catalog;
                debug_trace.logf("catalog", "model catalog dropped staged revalidation reason=superseded entries={d}", .{catalog.items.len});
                model_catalog.freeModelCatalog(self.alloc, &catalog);
            },
            .failed => {},
        }
    }

    /// Asks the running fetch to stop and returns at once, so the input loop
    /// never waits for it (R2.1). A new generation starts, so whatever the
    /// fetch read is dropped when it ends (`completeFetch`), and the fetch
    /// waits on `retired_fetches` until `reapFetches` frees it.
    fn retireFetch(self: *Self) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.fetch_generation +%= 1;
        self.fetch_in_flight = false;
        const fetch = self.fetch orelse return;
        self.fetch = null;
        fetch.cancel.store(true, .seq_cst);
        fetch.next = self.retired_fetches;
        self.retired_fetches = fetch;
    }

    /// Frees each fetch that ended: the running one once it published its
    /// result, and each retired one. Their awaits find them done. Any thread
    /// that reads the cache may call it.
    fn reapFetches(self: *Self) void {
        var ended: ?*Fetch = null;
        self.mutex.lockUncancelable(io_mod.getIo());
        if (self.fetch) |fetch| if (fetch.done.load(.acquire)) {
            self.fetch = null;
            fetch.next = ended;
            ended = fetch;
            self.completion_pending = true;
        };
        var link = &self.retired_fetches;
        while (link.*) |fetch| {
            if (!fetch.done.load(.acquire)) {
                link = &fetch.next;
                continue;
            }
            link.* = fetch.next;
            fetch.next = ended;
            ended = fetch;
        }
        self.mutex.unlock(io_mod.getIo());
        while (ended) |fetch| {
            ended = fetch.next;
            const finished_wait = input_loop_guard.beginFinishedWait(true);
            fetch.future.await(io_mod.getIo());
            finished_wait.end();
            self.alloc.destroy(fetch);
        }
    }

    fn refreshMenuLocked(self: *Self, menu: *ModelMenu, query: []const u8) !void {
        if (!menu.active) return;
        switch (self.state) {
            .idle, .loading => {
                menu.clearSnapshot(self.alloc);
                menu.load_state = .loading;
            },
            .failed => {
                menu.clearSnapshot(self.alloc);
                // A retry runs behind the failed state; the picker shows it.
                menu.load_state = if (self.fetch_in_flight) .loading else .failed;
            },
            .ready => try hydrateMenuSnapshot(self.alloc, menu, query, self.catalog.items, self.token_pass.hasPass(), self.shows_display_names, self.catalog_provider),
        }
        menu.catalog_state = modelMenuCatalogState(self.outcome, self.from_profile_settings);
    }
};

/// The copy of a catalog the fetch read for `access` itself, owned by the
/// caller, or null. A public list that answered for a rejected credential is
/// not that credential's catalog.
fn copyBytes(alloc: Allocator, result: *const model_catalog.FetchResult, access: credentials.CatalogAccess) ?[]u8 {
    const loaded = switch (result.*) {
        .loaded => |loaded| loaded,
        .failed => return null,
    };
    if (loaded.provenance.anonymous_fallback_used or loaded.catalog.items.len == 0) return null;
    if (!std.meta.eql(loaded.provenance.access, model_catalog.AccessMetadata.init(access))) return null;
    return model_catalog_cache.encodeAlloc(alloc, loaded.catalog.items) catch |err| {
        debug_trace.logf("catalog", "model catalog copy not saved err={s}", .{@errorName(err)});
        return null;
    };
}

fn boolLabel(value: bool) []const u8 {
    return if (value) "true" else "false";
}

fn modelMenuCatalogState(outcome: CatalogOutcome, from_profile_settings: bool) ModelMenuCatalogState {
    const access = if (outcome.last_failure) |failed|
        if (outcome.loaded == null or failed.anonymous_fallback_used)
            failed.access
        else
            outcome.loaded.?.access
    else if (outcome.loaded) |loaded|
        loaded.access
    else
        return .{};
    const failure = if (outcome.last_failure) |failed|
        failed.failure
    else if (outcome.loaded) |loaded|
        loaded.fallback_failure
    else
        null;
    return .{
        .access_level = access.level,
        .source = access.source,
        .public_only_reason = access.public_only_reason,
        .private_models_hidden = access.private_models_may_be_hidden,
        .from_profile_settings = from_profile_settings,
        .failure = if (failure) |failed| .{
            .category = failed.category,
            .retryable = failed.retryable,
        } else null,
    };
}

fn appendMenuItem(alloc: Allocator, items: *std.ArrayList(ModelMenuItem), entry: model_catalog.ModelCatalogEntry, provider: model_provider.ProviderId) !void {
    const id = try alloc.dupe(u8, entry.id);
    errdefer alloc.free(id);
    const name = if (entry.name) |raw_name| blk: {
        var encoded = try text_utils.encodeTerminalSafeInline(alloc, raw_name, 512);
        defer encoded.deinit(alloc);
        if (encoded.bytes.len == 0) break :blk null;
        break :blk try alloc.dupe(u8, encoded.bytes);
    } else null;
    errdefer if (name) |value| alloc.free(value);
    const item: ModelMenuItem = .{
        .id = id,
        .name = name,
        .provider = modelProvider(id),
        .capabilities = model_capabilities.withUltrafastRule(
            model_capabilities.resolveCapabilities(id, model_catalog_metadata.fromCatalogEntry(entry)),
            provider,
            id,
        ),
        .token_pass = entry.token_pass,
    };
    try items.append(alloc, item);
}

/// Fills `menu` from `catalog`, in catalog order. With `token_pass_first`,
/// for a team that has Token Pass, the models the catalog marks as paid by
/// its Token Pass lead the list, in catalog order. A model that Fast mode on
/// another listed model runs gets no row; see `model_catalog.foldsIntoFastMode`.
fn hydrateMenuSnapshot(
    alloc: Allocator,
    menu: *ModelMenu,
    query: []const u8,
    catalog: []const model_catalog.ModelCatalogEntry,
    token_pass_first: bool,
    shows_display_names: bool,
    provider: model_provider.ProviderId,
) !void {
    var items: std.ArrayList(ModelMenuItem) = .empty;
    errdefer {
        for (items.items) |item| item.deinit(alloc);
        items.deinit(alloc);
    }
    try items.ensureTotalCapacity(alloc, catalog.len);

    if (token_pass_first) {
        for (catalog) |entry| {
            if (entry.token_pass and !model_catalog.foldsIntoFastMode(entry, catalog)) try appendMenuItem(alloc, &items, entry, provider);
        }
    }
    for (catalog) |entry| {
        if (token_pass_first and entry.token_pass) continue;
        // Fast mode on the base model's row already selects this model.
        if (model_catalog.foldsIntoFastMode(entry, catalog)) continue;
        try appendMenuItem(alloc, &items, entry, provider);
    }

    // A revalidated catalog replaces rows under an open menu; keep the
    // provider tab and the selected model so the cursor does not jump.
    const previous_ready = menu.load_state == .ready;
    const filter = if (previous_ready and modelProviderFilterAvailable(items.items, menu.providerFilter()))
        menu.providerFilter()
    else
        .all;
    const selected_index = if (!previous_ready) 0 else selected: {
        const previous = menu.itemAt(query, menu.selected_index) orelse break :selected 0;
        if (modelMenuDisplayIndex(items.items, filter, query, shows_display_names, previous.id)) |index| break :selected index;
        const match_count = modelMenuFilteredItemCount(items.items, filter, query, shows_display_names);
        break :selected @min(menu.selected_index, match_count -| 1);
    };
    // Shift the window with the selection so its row stays put on screen.
    const window_start = if (previous_ready)
        (menu.window_start + selected_index) -| menu.selected_index
    else
        0;

    menu.clearSnapshot(alloc);
    menu.items = items;
    menu.shows_display_names = shows_display_names;
    menu.load_state = .ready;
    menu.provider_index = @backingInt(filter);
    menu.selected_index = selected_index;
    menu.window_start = window_start;
}

fn modelProvider(model: []const u8) []const u8 {
    const slash = std.mem.findScalar(u8, model, '/') orelse return "";
    if (slash == 0) return "";
    return model[0..slash];
}

const TestEnv = struct {
    alloc: Allocator,
    map: std.process.Environ.Map,

    fn install(alloc: Allocator, models_url: []const u8) !*TestEnv {
        const self = try alloc.create(TestEnv);
        errdefer alloc.destroy(self);
        self.* = .{
            .alloc = alloc,
            .map = std.process.Environ.Map.init(alloc),
        };
        errdefer self.map.deinit();
        try self.map.put(e2e_gateway_models_url_env, models_url);
        io_mod.setEnvironMap(&self.map);
        return self;
    }

    fn deinit(self: *TestEnv) void {
        io_mod.resetEnvironForTest();
        self.map.deinit();
        const alloc = self.alloc;
        alloc.destroy(self);
    }
};

fn waitForFetchToSettle(runtime: *Runtime) !void {
    var remaining_ms: u64 = 5000;
    while (fetchInFlight(runtime) and remaining_ms > 0) : (remaining_ms -= 1) {
        io_mod.sleep(std.time.ns_per_ms);
    }
    try std.testing.expect(!fetchInFlight(runtime));
}

/// Waits for the running fetch, then crosses the publication boundary the UI
/// tick crosses, so a staged revalidation lands too.
fn waitForWarmup(runtime: *Runtime) !void {
    try waitForFetchToSettle(runtime);
    _ = try runtime.pollLoadTransition("");
    try std.testing.expect(!runtime.isLoading());
    try std.testing.expect(!runtime.isFailed());
}

fn fetchInFlight(runtime: *Runtime) bool {
    runtime.mutex.lockUncancelable(io_mod.getIo());
    defer runtime.mutex.unlock(io_mod.getIo());
    return runtime.fetch_in_flight;
}

fn modelIdListContains(ids: []const []u8, needle: []const u8) bool {
    for (ids) |id| {
        if (std.mem.eql(u8, id, needle)) return true;
    }
    return false;
}

fn authenticatedCatalogAccess(credential: []const u8, team_context: ?[]const u8) credentials.CatalogAccess {
    return credentials.catalogAccessForCredential(.ai_gateway_api_key, credential, team_context);
}

fn testCatalog(alloc: Allocator, model_id: []const u8) !std.ArrayList(model_catalog.ModelCatalogEntry) {
    var entries: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
    errdefer model_catalog.freeModelCatalog(alloc, &entries);
    const id = try alloc.dupe(u8, model_id);
    errdefer alloc.free(id);
    const model_type = try alloc.dupe(u8, "language");
    errdefer alloc.free(model_type);
    try entries.append(alloc, .{ .id = id, .model_type = model_type });
    return entries;
}

const RefreshCatalog = struct {
    first_failure: ?model_catalog.Failure = null,
    fallback_model: ?[]const u8 = null,
    calls: usize = 0,

    fn fetch(raw: ?*anyopaque, alloc: Allocator, _: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
        const self: *RefreshCatalog = @ptrCast(@alignCast(raw.?));
        self.calls += 1;
        if (self.calls == 1) {
            if (self.first_failure) |failure| return .{ .failure = failure };
        }
        if (self.fallback_model) |model| return .{ .catalog = try testCatalog(alloc, model) };
        return .{ .catalog = .empty };
    }

    fn provider(self: *RefreshCatalog) model_catalog.Provider {
        return .{ .context = self, .fetch_fn = fetch };
    }
};

const AuthChangeCatalog = struct {
    model_id: []const u8 = "",
    calls: usize = 0,
    credential_present: bool = false,
    team: [32]u8 = undefined,
    team_len: usize = 0,

    fn fetch(raw: ?*anyopaque, alloc: Allocator, input: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
        const self: *AuthChangeCatalog = @ptrCast(@alignCast(raw.?));
        self.calls += 1;
        self.credential_present = input.access.authorizationCredential() != null;
        const team = input.access.teamContext() orelse "";
        std.debug.assert(team.len <= self.team.len);
        @memcpy(self.team[0..team.len], team);
        self.team_len = team.len;
        return .{ .catalog = try testCatalog(alloc, self.model_id) };
    }

    fn provider(self: *AuthChangeCatalog) model_catalog.Provider {
        return .{ .context = self, .fetch_fn = fetch };
    }
};

const StaleCatalog = struct {
    started: std.atomic.Value(bool) = .init(false),
    observed_cancel: std.atomic.Value(bool) = .init(false),

    fn fetch(raw: ?*anyopaque, alloc: Allocator, input: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
        const self: *StaleCatalog = @ptrCast(@alignCast(raw.?));
        const cancel_flag = input.cancel_flag orelse return .{ .failure = .{ .category = .runtime } };
        self.started.store(true, .seq_cst);
        // Bounded, so a load that is never cancelled fails its test instead
        // of hanging it.
        const deadline_ms = io_mod.awakeMilliTimestamp() + 5_000;
        while (!cancel_flag.load(.seq_cst) and io_mod.awakeMilliTimestamp() < deadline_ms) io_mod.sleep(std.time.ns_per_ms);
        self.observed_cancel.store(cancel_flag.load(.seq_cst), .seq_cst);
        return .{ .catalog = try testCatalog(alloc, "public/stale") };
    }

    fn provider(self: *StaleCatalog) model_catalog.Provider {
        return .{ .context = self, .fetch_fn = fetch };
    }
};

/// A catalog whose fetch can be held until the test releases it, and whose
/// provider keeps a copy on disk.
const CopyCatalog = struct {
    model_id: []const u8 = "network/model",
    context_window: u32 = 0,
    reasoning_effort: ?types.ReasoningEffort = null,
    token_pass: bool = false,
    fail: bool = false,
    /// The fetch lists no model, as a gateway that answers with an empty list.
    empty: bool = false,
    hold: bool = false,
    started: std.Io.Event = .unset,
    release: std.Io.Event = .unset,

    fn fetch(raw: ?*anyopaque, alloc: Allocator, _: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
        const self: *CopyCatalog = @ptrCast(@alignCast(raw.?));
        self.started.set(io_mod.getIo());
        // Bounded, so a fetch that is never released fails its test instead of hanging it.
        if (self.hold) self.release.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } }) catch {};
        if (self.fail) return .{ .failure = .{ .category = .transport, .retryable = true } };
        if (self.empty) return .{ .catalog = .empty };
        var catalog = try testCatalog(alloc, self.model_id);
        errdefer model_catalog.freeModelCatalog(alloc, &catalog);
        catalog.items[0].context_window = self.context_window;
        catalog.items[0].token_pass = self.token_pass;
        if (self.reasoning_effort) |effort| {
            catalog.items[0].has_reasoning = true;
            try catalog.items[0].reasoning_efforts.append(alloc, effort);
        }
        return .{ .catalog = catalog };
    }

    fn scope(alloc: Allocator, _: []const u8, _: credentials.CatalogAccess) Allocator.Error!?[]u8 {
        return try alloc.dupe(u8, "test-scope");
    }

    fn provider(self: *CopyCatalog) model_catalog.Provider {
        return .{ .context = self, .fetch_fn = fetch, .copy_scope_fn = scope };
    }
};

const no_credential_access: credentials.CatalogAccess = .{ .public_only = .no_credential };

/// A home folder under the test's temp folder, holding a saved copy that
/// lists `model_id` with a context window of `saved_context_window`.
const SavedCopyHome = struct {
    tmp: std.testing.TmpDir,
    home: []u8,

    const saved_context_window: u32 = 777_000;

    fn init(alloc: Allocator, access: credentials.CatalogAccess, model_id: []const u8) !SavedCopyHome {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        errdefer alloc.free(home);
        var saved = try testCatalog(alloc, model_id);
        defer model_catalog.freeModelCatalog(alloc, &saved);
        saved.items[0].context_window = saved_context_window;
        const name = model_catalog_cache.fileName("test-scope", .init(access));
        try model_catalog_cache.write(alloc, home, &name, saved.items);
        return .{ .tmp = tmp, .home = home };
    }

    fn copyIds(self: *const SavedCopyHome, alloc: Allocator, access: credentials.CatalogAccess) !?std.ArrayList([]u8) {
        const name = model_catalog_cache.fileName("test-scope", .init(access));
        var copy = (try model_catalog_cache.read(alloc, self.home, &name)) orelse return null;
        defer model_catalog.freeModelCatalog(alloc, &copy);
        return try model_catalog.projectModelIds(alloc, copy.items);
    }

    fn deinit(self: *SavedCopyHome, alloc: Allocator) void {
        alloc.free(self.home);
        self.tmp.cleanup();
    }
};

test "a launch's first request reads the saved catalog copy while its fetch is still out" {
    const alloc = std.testing.allocator;
    var saved = try SavedCopyHome.init(alloc, no_credential_access, "saved/model");
    defer saved.deinit(alloc);
    var runtime = Runtime.init(alloc, "/v1/models");
    defer runtime.deinit();
    runtime.keepCopiesUnder(saved.home);
    var source = CopyCatalog{ .hold = true };
    const ended_before = FetchesEnded.count.load(.seq_cst);
    runtime.startWarmup(source.provider(), no_credential_access, .activity);
    try source.started.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });

    // The fetch is held, so only the saved copy can name this window.
    var cancel: std.atomic.Value(bool) = .init(false);
    const capabilities = try runtime.resolveForRequest("saved/model", &cancel);
    try std.testing.expectEqual(@as(?u32, SavedCopyHome.saved_context_window), capabilities.context_window);
    try std.testing.expect(runtime.isReady());

    source.release.set(io_mod.getIo());
    try waitForWarmup(&runtime);
    try std.testing.expectEqualStrings("network/model", runtime.catalog.items[0].id);
    try std.testing.expectEqual(CatalogSource.network, runtime.catalog_source);
    // The fetched catalog is the next launch's copy, written once the fetch landed.
    try FetchesEnded.waitFor(ended_before + 1);
    var ids = (try saved.copyIds(alloc, no_credential_access)).?;
    defer collections.freeStringList(alloc, &ids);
    try std.testing.expectEqualStrings("network/model", ids.items[0]);
}

test "a model the saved copy does not list waits for the launch's fetch" {
    const alloc = std.testing.allocator;
    var saved = try SavedCopyHome.init(alloc, no_credential_access, "saved/model");
    defer saved.deinit(alloc);
    var runtime = Runtime.init(alloc, "/v1/models");
    defer runtime.deinit();
    runtime.keepCopiesUnder(saved.home);
    var source = CopyCatalog{ .hold = true, .model_id = "new/model", .context_window = 555_000 };
    runtime.startWarmup(source.provider(), no_credential_access, .activity);
    try source.started.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });

    // A cancelled request in that wait ends at once.
    var cancelled: std.atomic.Value(bool) = .init(true);
    try std.testing.expectError(error.Cancelled, runtime.resolveForRequest("new/model", &cancelled));

    // Once the fetch lands, its list answers before the UI adopts it.
    source.release.set(io_mod.getIo());
    try waitForFetchToSettle(&runtime);
    var cancel: std.atomic.Value(bool) = .init(false);
    const capabilities = try runtime.resolveForRequest("new/model", &cancel);
    try std.testing.expectEqual(@as(?u32, 555_000), capabilities.context_window);
    try std.testing.expectEqualStrings("saved/model", runtime.catalog.items[0].id);
    _ = try runtime.pollLoadTransition("");
    try std.testing.expectEqualStrings("new/model", runtime.catalog.items[0].id);
}

/// What a request's read and a launch effort's wait would do now, read under
/// the lock while a test's fetch runs.
fn requestWaits(runtime: *Runtime, model: []const u8) bool {
    runtime.mutex.lockUncancelable(io_mod.getIo());
    defer runtime.mutex.unlock(io_mod.getIo());
    return runtime.requestWaitsLocked(model);
}

fn launchEffortWaits(runtime: *Runtime, model: []const u8) bool {
    runtime.mutex.lockUncancelable(io_mod.getIo());
    defer runtime.mutex.unlock(io_mod.getIo());
    return runtime.launchEffortWaitsLocked(model);
}

test "a model the saved copy does not list reads the fetched list before the UI adopts it" {
    const alloc = std.testing.allocator;
    var saved = try SavedCopyHome.init(alloc, no_credential_access, "saved/model");
    defer saved.deinit(alloc);
    var runtime = Runtime.init(alloc, "/v1/models");
    defer runtime.deinit();
    runtime.keepCopiesUnder(saved.home);
    var source = CopyCatalog{ .hold = true, .model_id = "new/model", .context_window = 555_000 };
    runtime.startWarmup(source.provider(), no_credential_access, .activity);
    try source.started.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    source.release.set(io_mod.getIo());
    try waitForFetchToSettle(&runtime);

    // The UI has not crossed its publication boundary, so the saved copy is
    // what it shows, but a request's capabilities read the fetched list.
    try std.testing.expectEqualStrings("saved/model", runtime.catalog.items[0].id);
    try std.testing.expectEqual(@as(?u32, 555_000), runtime.metadataForModel("new/model").?.context_window);
}

test "a launch effort, a request, and a launch's model wait for the launch's fetch for a model the saved copy does not list" {
    const alloc = std.testing.allocator;
    var saved = try SavedCopyHome.init(alloc, no_credential_access, "saved/model");
    defer saved.deinit(alloc);
    var runtime = Runtime.init(alloc, "/v1/models");
    defer runtime.deinit();
    runtime.keepCopiesUnder(saved.home);
    var source = CopyCatalog{ .hold = true, .model_id = "new/model", .reasoning_effort = types.ReasoningEffort.literal("high") };
    runtime.startWarmup(source.provider(), no_credential_access, .activity);
    try source.started.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    try std.testing.expect(runtime.isReady());

    // The saved copy names its own model at once.
    var cancel: std.atomic.Value(bool) = .init(false);
    try std.testing.expect(!requestWaits(&runtime, "saved/model"));
    try std.testing.expect(!launchEffortWaits(&runtime, "saved/model"));
    try std.testing.expectEqual(CopyAnswer.list_answers, runtime.copyAnswerFor("saved/model"));
    try std.testing.expect(try runtime.waitForLaunchEffort("saved/model", &cancel, launch_effort_catalog_wait_ms));

    // A model it does not list waits, shows the wait, and cannot be judged:
    // a wait the fetch does not end in time leaves the launch effort as it is.
    try std.testing.expect(requestWaits(&runtime, "new/model"));
    try std.testing.expect(launchEffortWaits(&runtime, "new/model"));
    try std.testing.expectEqual(CopyAnswer.fetch_pending, runtime.copyAnswerFor("new/model"));
    try std.testing.expect(!try runtime.waitForLaunchEffort("new/model", &cancel, 0));

    source.release.set(io_mod.getIo());
    try std.testing.expect(try runtime.waitForLaunchEffort("new/model", &cancel, launch_effort_catalog_wait_ms));
    const levels = runtime.metadataForModel("new/model").?.reasoning_efforts;
    try std.testing.expectEqual(@as(usize, 1), levels.len);
    // The launch's model waits until the fetched list is the one readers see.
    try std.testing.expectEqual(CopyAnswer.fetch_pending, runtime.copyAnswerFor("new/model"));
    _ = try runtime.pollLoadTransition("");
    try std.testing.expectEqual(CopyAnswer.list_answers, runtime.copyAnswerFor("new/model"));
    try std.testing.expect(!requestWaits(&runtime, "new/model"));
}

test "a fetch a cancel retired saves no catalog copy" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var runtime = Runtime.init(alloc, "/v1/models");
    defer runtime.deinit();
    runtime.keepCopiesUnder(home);
    var source = CopyCatalog{ .hold = true, .model_id = "late/model" };
    const ended_before = FetchesEnded.count.load(.seq_cst);
    runtime.startWarmup(source.provider(), no_credential_access, .activity);
    try source.started.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    runtime.reset();
    source.release.set(io_mod.getIo());
    try FetchesEnded.waitFor(ended_before + 1);
    const name = model_catalog_cache.fileName("test-scope", .init(no_credential_access));
    try std.testing.expect((try model_catalog_cache.read(alloc, home, &name)) == null);
}

test "a saved catalog copy's Token Pass marks do not answer for the team before this launch's fetch" {
    const alloc = std.testing.allocator;
    defer token_pass_team.clear();
    var saved = try SavedCopyHome.init(alloc, no_credential_access, "saved/model");
    defer saved.deinit(alloc);
    {
        var marked = try testCatalog(alloc, "pass/model");
        defer model_catalog.freeModelCatalog(alloc, &marked);
        marked.items[0].token_pass = true;
        const name = model_catalog_cache.fileName("test-scope", .init(no_credential_access));
        try model_catalog_cache.write(alloc, saved.home, &name, marked.items);
    }
    var runtime = Runtime.init(alloc, "/v1/models");
    defer runtime.deinit();
    runtime.keepCopiesUnder(saved.home);
    runtime.adoptSavedTokenPass(.no_pass);
    var source = CopyCatalog{ .hold = true, .model_id = "pass/model", .token_pass = true };
    runtime.startWarmup(source.provider(), no_credential_access, .activity);
    try source.started.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    try std.testing.expect(runtime.isReady());
    try std.testing.expect(!token_pass_team.catalogAnswers());
    try std.testing.expect(!token_pass_team.snapshot().has_pass);

    source.release.set(io_mod.getIo());
    try waitForWarmup(&runtime);
    try std.testing.expect(token_pass_team.catalogAnswers());
}

test "a failed fetch keeps the saved catalog copy" {
    const alloc = std.testing.allocator;
    var saved = try SavedCopyHome.init(alloc, no_credential_access, "saved/model");
    defer saved.deinit(alloc);
    var runtime = Runtime.init(alloc, "/v1/models");
    defer runtime.deinit();
    runtime.keepCopiesUnder(saved.home);
    var source = CopyCatalog{ .fail = true };
    runtime.startWarmup(source.provider(), no_credential_access, .activity);
    try waitForWarmup(&runtime);
    try std.testing.expect(runtime.isReady());
    try std.testing.expectEqualStrings("saved/model", runtime.catalog.items[0].id);
    try std.testing.expectEqual(CatalogSource.disk_copy, runtime.catalog_source);
    // The copy alone cannot refuse a model newer than it, nor name its
    // levels, so a launch effort for it stands.
    try std.testing.expectEqual(CopyAnswer.unknown, runtime.copyAnswerFor("new/model"));
    try std.testing.expectEqual(CopyAnswer.list_answers, runtime.copyAnswerFor("saved/model"));
    var cancel: std.atomic.Value(bool) = .init(false);
    try std.testing.expect(!try runtime.waitForLaunchEffort("new/model", &cancel, launch_effort_catalog_wait_ms));
    try std.testing.expect(try runtime.waitForLaunchEffort("saved/model", &cancel, launch_effort_catalog_wait_ms));
    // Nor can it name the model's levels to a typed `/model`, or refuse a
    // subagent's model.
    try std.testing.expect(!runtime.catalogAnswersFor("new/model"));
    try std.testing.expect(runtime.catalogAnswersFor("saved/model"));
    try std.testing.expect((try runtime.snapshotModelIdsAnswering(alloc, "new/model")) == null);
    var ids = (try runtime.snapshotModelIdsAnswering(alloc, "saved/model")).?;
    defer collections.freeStringList(alloc, &ids);
    try std.testing.expect(modelIdListContains(ids.items, "saved/model"));
}

test "an empty fetched list over the saved catalog copy answers for no model the copy does not list" {
    const alloc = std.testing.allocator;
    var saved = try SavedCopyHome.init(alloc, no_credential_access, "saved/model");
    defer saved.deinit(alloc);
    var runtime = Runtime.init(alloc, "/v1/models");
    defer runtime.deinit();
    runtime.keepCopiesUnder(saved.home);
    var source = CopyCatalog{ .empty = true };
    runtime.startWarmup(source.provider(), no_credential_access, .activity);
    try waitForFetchToSettle(&runtime);
    // The empty list waits for the UI's publication boundary, which keeps
    // the copy over it, so it answers neither before that boundary nor after.
    try std.testing.expect(runtime.staged != null);
    var cancel: std.atomic.Value(bool) = .init(false);
    for ([_][]const u8{ "before", "after" }) |boundary| {
        errdefer std.debug.print("publication boundary: {s}\n", .{boundary});
        try std.testing.expectEqual(CopyAnswer.unknown, runtime.copyAnswerFor("new/model"));
        try std.testing.expect(!try runtime.waitForLaunchEffort("new/model", &cancel, launch_effort_catalog_wait_ms));
        try std.testing.expect(!runtime.catalogAnswersFor("new/model"));
        try std.testing.expect((try runtime.snapshotModelIdsAnswering(alloc, "new/model")) == null);
        try std.testing.expect(try runtime.waitForLaunchEffort("saved/model", &cancel, launch_effort_catalog_wait_ms));
        _ = try runtime.pollLoadTransition("");
        try std.testing.expectEqual(CatalogSource.disk_copy, runtime.catalog_source);
    }
}

test "a subagent's model and a typed /model the saved copy does not list read only this launch's fetched list" {
    const alloc = std.testing.allocator;
    var saved = try SavedCopyHome.init(alloc, no_credential_access, "saved/model");
    defer saved.deinit(alloc);
    var runtime = Runtime.init(alloc, "/v1/models");
    defer runtime.deinit();
    runtime.keepCopiesUnder(saved.home);
    var source = CopyCatalog{ .hold = true, .model_id = "new/model" };
    runtime.startWarmup(source.provider(), no_credential_access, .activity);
    try source.started.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    try std.testing.expect(runtime.isReady());

    // While the fetch is out, the copy answers for its own model only.
    {
        var ids = (try runtime.snapshotModelIdsAnswering(alloc, "saved/model")).?;
        defer collections.freeStringList(alloc, &ids);
        try std.testing.expect(modelIdListContains(ids.items, "saved/model"));
    }
    try std.testing.expect(runtime.catalogAnswersFor("saved/model"));
    try std.testing.expect((try runtime.snapshotModelIdsAnswering(alloc, "new/model")) == null);
    try std.testing.expect(!runtime.catalogAnswersFor("new/model"));

    // Once the fetch lands, its list answers before the UI adopts it, and after.
    source.release.set(io_mod.getIo());
    try waitForFetchToSettle(&runtime);
    for ([_][]const u8{ "before", "after" }) |boundary| {
        errdefer std.debug.print("publication boundary: {s}\n", .{boundary});
        var ids = (try runtime.snapshotModelIdsAnswering(alloc, "new/model")).?;
        defer collections.freeStringList(alloc, &ids);
        try std.testing.expect(modelIdListContains(ids.items, "new/model"));
        try std.testing.expect(runtime.catalogAnswersFor("new/model"));
        _ = try runtime.pollLoadTransition("");
    }
}

test "a catalog copy saved for another access is not read" {
    const alloc = std.testing.allocator;
    const key_access = authenticatedCatalogAccess("key", null);
    var saved = try SavedCopyHome.init(alloc, key_access, "private/model");
    defer saved.deinit(alloc);
    var runtime = Runtime.init(alloc, "/v1/models");
    defer runtime.deinit();
    runtime.keepCopiesUnder(saved.home);
    var source = CopyCatalog{ .hold = true };
    runtime.startWarmup(source.provider(), no_credential_access, .activity);
    try source.started.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    try std.testing.expect(!runtime.isReady());
    try std.testing.expect(runtime.isLoading());
    source.release.set(io_mod.getIo());
    try waitForWarmup(&runtime);
    try std.testing.expectEqualStrings("network/model", runtime.catalog.items[0].id);
}

test "a public list that answered for a rejected credential is not saved as its copy" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var runtime = Runtime.init(alloc, "/v1/models");
    defer runtime.deinit();
    runtime.keepCopiesUnder(home);
    var source = RefreshCatalog{ .first_failure = .{ .category = .authentication, .http_status = .unauthorized }, .fallback_model = "public/model" };
    var provider = source.provider();
    provider.copy_scope_fn = CopyCatalog.scope;
    const key_access = authenticatedCatalogAccess("key", null);
    const ended_before = FetchesEnded.count.load(.seq_cst);
    runtime.startWarmup(provider, key_access, .activity);
    try waitForWarmup(&runtime);
    try FetchesEnded.waitFor(ended_before + 1);
    try std.testing.expectEqualStrings("public/model", runtime.catalog.items[0].id);
    const name = model_catalog_cache.fileName("test-scope", .init(key_access));
    try std.testing.expect((try model_catalog_cache.read(alloc, home, &name)) == null);
}

test "a held model query keeps the newest one and goes stale when its catalog resets" {
    var runtime = Runtime.init(std.testing.allocator, "/v1/models");
    defer runtime.deinit();
    try std.testing.expect(!runtime.holdsModelQuery());
    try runtime.holdModelQuery("carbon");
    try runtime.holdModelQuery("neon");
    try std.testing.expect(!runtime.heldModelQueryIsStale());
    const taken = runtime.takeHeldModelQuery().?;
    defer std.testing.allocator.free(taken);
    try std.testing.expectEqualStrings("neon", taken);
    try std.testing.expect(runtime.takeHeldModelQuery() == null);

    // A provider change, a new credential, and a chat change each leave the
    // query stale; a newer query is not.
    try runtime.holdModelQuery("carbon");
    runtime.resetForProviderChange();
    try std.testing.expect(runtime.heldModelQueryIsStale());
    try runtime.holdModelQuery("hydrogen");
    try std.testing.expect(!runtime.heldModelQueryIsStale());
    runtime.reset();
    try std.testing.expect(runtime.heldModelQueryIsStale());
    runtime.dropHeldModelQuery("model_chosen");
    try std.testing.expect(!runtime.holdsModelQuery());
    runtime.markHeldModelQueryStale();
    try std.testing.expect(!runtime.heldModelQueryIsStale());

    // deinit frees a query still held.
    try runtime.holdModelQuery("hydrogen");
}

test "model cache expires successful catalogs only when the provider requests refresh" {
    for ([_]bool{ false, true }) |expires| {
        var runtime = Runtime.init(std.testing.allocator, "/v1/models");
        defer runtime.deinit();
        var source = AuthChangeCatalog{ .model_id = "first" };
        var provider = source.provider();
        provider.refresh_interval_ms = if (expires) 60_000 else null;
        runtime.loadCooperative(provider, .{ .public_only = .no_credential });
        source.model_id = "new-release";
        runtime.loadCooperative(provider, .{ .public_only = .no_credential });
        try std.testing.expectEqual(@as(usize, 1), source.calls);
        runtime.last_attempt_ms -= 60_000;
        runtime.loadCooperative(provider, .{ .public_only = .no_credential });
        try std.testing.expectEqual(@as(usize, if (expires) 2 else 1), source.calls);
        // The refreshed catalog lands at the owner's publication boundary.
        try std.testing.expectEqualStrings("first", runtime.catalog.items[0].id);
        _ = try runtime.pollLoadTransition("");
        try std.testing.expectEqualStrings(if (expires) "new-release" else "first", runtime.catalog.items[0].id);
    }
}

test "model cache clears an old failure after a clean empty refresh" {
    var runtime = Runtime.init(std.testing.allocator, "/v1/models");
    defer runtime.deinit();
    runtime.catalog = try testCatalog(std.testing.allocator, "public/original");
    runtime.outcome = .{
        .loaded = .{ .access = .init(.{ .public_only = .no_credential }) },
        .last_failure = .{
            .access = .init(.{ .public_only = .no_credential }),
            .anonymous_fallback_used = false,
            .failure = .{ .category = .transport, .retryable = true },
        },
    };
    runtime.state = .ready;
    runtime.reset();

    var provider = RefreshCatalog{};
    runtime.startWarmup(provider.provider(), .{ .public_only = .no_credential }, .activity);
    try waitForWarmup(&runtime);

    try std.testing.expectEqual(@as(usize, 1), provider.calls);
    try std.testing.expect(runtime.outcome.last_failure == null);
    var snapshot = (try runtime.snapshotCachedModelIds(std.testing.allocator)).?;
    defer collections.freeStringList(std.testing.allocator, &snapshot);
    try std.testing.expectEqualStrings("public/original", snapshot.items[0]);
}

test "cooperative model cache retries a ready catalog after a retryable fallback failure" {
    var runtime = Runtime.init(std.testing.allocator, "/v1/models");
    defer runtime.deinit();
    runtime.catalog = try testCatalog(std.testing.allocator, "public/original");
    runtime.outcome = .{
        .loaded = .{ .access = .init(.{ .public_only = .no_credential }) },
        .last_failure = .{
            .access = .init(.{ .public_only = .no_credential }),
            .anonymous_fallback_used = false,
            .failure = .{ .category = .transport, .retryable = true },
        },
    };
    runtime.state = .ready;
    runtime.requested_access = .init(.{ .public_only = .no_credential });
    runtime.last_attempt_ms = model_catalog.clockMs() - 1000;

    var provider = AuthChangeCatalog{ .model_id = "public/refreshed" };
    runtime.loadCooperative(provider.provider(), .{ .public_only = .no_credential });
    try std.testing.expect(try runtime.pollLoadTransition(""));

    try std.testing.expectEqual(@as(usize, 1), provider.calls);
    try std.testing.expect(runtime.outcome.last_failure == null);
    try std.testing.expectEqualStrings("public/refreshed", runtime.catalog.items[0].id);
}

fn testCatalogIds(alloc: Allocator, ids: []const []const u8) !std.ArrayList(model_catalog.ModelCatalogEntry) {
    var entries: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
    errdefer model_catalog.freeModelCatalog(alloc, &entries);
    for (ids) |model_id| {
        var one = try testCatalog(alloc, model_id);
        defer one.deinit(alloc);
        entries.append(alloc, one.items[0]) catch |err| {
            model_catalog.freeModelCatalogEntry(alloc, one.items[0]);
            return err;
        };
    }
    return entries;
}

/// Holds each fetch until released so a test can observe a revalidation in flight.
const GatedCatalog = struct {
    model_id: []const u8 = "first",
    fail: bool = false,
    refresh_interval_ms: ?i64 = 60_000,
    calls: std.atomic.Value(usize) = .init(0),
    open: std.atomic.Value(bool) = .init(true),

    fn fetch(raw: ?*anyopaque, alloc: Allocator, input: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
        const self: *GatedCatalog = @ptrCast(@alignCast(raw.?));
        _ = self.calls.fetchAdd(1, .seq_cst);
        while (!self.open.load(.seq_cst)) {
            if (input.cancel_flag) |flag| {
                if (flag.load(.seq_cst)) return .{ .failure = .{ .category = .cancellation } };
            }
            io_mod.sleep(std.time.ns_per_ms);
        }
        if (self.fail) return .{ .failure = .{
            .category = .gateway_unavailable,
            .http_status = .service_unavailable,
            .retryable = true,
        } };
        return .{ .catalog = try testCatalog(alloc, self.model_id) };
    }

    fn provider(self: *GatedCatalog) model_catalog.Provider {
        return .{ .context = self, .fetch_fn = fetch, .refresh_interval_ms = self.refresh_interval_ms };
    }
};

/// Tests only: counts the fetch tasks that ended, after each one's `done`.
const FetchesEnded = struct {
    var count: std.atomic.Value(u32) = .init(0);

    fn note() void {
        _ = count.fetchAdd(1, .seq_cst);
        io_mod.getIo().futexWake(u32, &count.raw, std.math.maxInt(u32));
    }

    /// Returns once `target` fetches ended in all, or after 5 s.
    fn waitFor(target: u32) !void {
        const io = io_mod.getIo();
        const until = io_mod.awakeMilliTimestamp() + 5_000;
        while (true) {
            const now = count.load(.seq_cst);
            if (now >= target) return;
            const left_ms = until - io_mod.awakeMilliTimestamp();
            if (left_ms <= 0) return error.TestFetchNeverEnded;
            io.futexWaitTimeout(u32, &count.raw, now, .{ .duration = .{ .raw = .fromMilliseconds(left_ms), .clock = .awake } }) catch |err| switch (err) {
                // The loop looks again either way.
                error.Canceled => {},
            };
        }
    }
};

/// Answers only once released, however the fetch is cancelled, as an
/// endpoint that stalls does.
const HeldCatalog = struct {
    model_id: []const u8,
    calls: std.atomic.Value(usize) = .init(0),
    released: std.atomic.Value(bool) = .init(false),

    fn fetch(raw: ?*anyopaque, alloc: Allocator, _: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
        const self: *HeldCatalog = @ptrCast(@alignCast(raw.?));
        _ = self.calls.fetchAdd(1, .seq_cst);
        // A failed yield only spins once more.
        while (!self.released.load(.seq_cst)) std.Thread.yield() catch {};
        return .{ .catalog = try testCatalog(alloc, self.model_id) };
    }

    fn provider(self: *HeldCatalog) model_catalog.Provider {
        return .{ .context = self, .fetch_fn = fetch };
    }

    fn waitCalled(self: *HeldCatalog) void {
        // A failed yield only spins once more.
        while (self.calls.load(.seq_cst) == 0) std.Thread.yield() catch {};
    }

    /// Releases the fetch after `give_up_ms`, or once `stop` is set, so a
    /// build whose cancel waits for the fetch returns, late. For a thread of
    /// its own.
    fn releaseLater(self: *HeldCatalog, stop: *const std.atomic.Value(bool), give_up_ms: i64) void {
        const deadline_ms = io_mod.awakeMilliTimestamp() + give_up_ms;
        // A failed yield only spins once more.
        while (!stop.load(.seq_cst) and io_mod.awakeMilliTimestamp() < deadline_ms) std.Thread.yield() catch {};
        self.released.store(true, .seq_cst);
    }
};

test "model cache: a provider change on the input loop retires a held catalog fetch without waiting for it" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const public: credentials.CatalogAccess = .{ .public_only = .no_credential };
    var runtime = Runtime.init(std.testing.allocator, "/v1/models");
    defer runtime.deinit();
    var held = HeldCatalog{ .model_id = "old" };
    var stop = std.atomic.Value(bool).init(false);
    const releaser = try std.Thread.spawn(.{}, HeldCatalog.releaseLater, .{ &held, &stop, 2_000 });
    defer releaser.join();
    defer stop.store(true, .seq_cst);

    runtime.startWarmup(held.provider(), public, .activity);
    held.waitCalled();
    const reports = input_loop_guard.reportCountForTest();
    input_loop_guard.enter();
    runtime.resetForProviderChange();
    input_loop_guard.leave();
    try std.testing.expect(!held.released.load(.seq_cst));
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
    try std.testing.expect(!fetchInFlight(&runtime));
    try std.testing.expect(!runtime.isLoading());
}

test "model cache: a catalog fetch that ends after a cancel never lands in the newer catalog" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const public: credentials.CatalogAccess = .{ .public_only = .no_credential };
    var runtime = Runtime.init(alloc, "/v1/models");
    defer runtime.deinit();
    var held = HeldCatalog{ .model_id = "old" };
    var stop = std.atomic.Value(bool).init(false);
    const releaser = try std.Thread.spawn(.{}, HeldCatalog.releaseLater, .{ &held, &stop, 2_000 });
    defer releaser.join();
    defer stop.store(true, .seq_cst);
    const ended_before = FetchesEnded.count.load(.seq_cst);

    runtime.startWarmup(held.provider(), public, .activity);
    held.waitCalled();
    // Team preparation hands over a catalog it already fetched.
    var newer = try testCatalog(alloc, "new");
    defer model_catalog.freeModelCatalog(alloc, &newer);
    const reports = input_loop_guard.reportCountForTest();
    input_loop_guard.enter();
    runtime.adoptOwnedCatalog(public, &newer, false, .gateway);
    input_loop_guard.leave();
    try std.testing.expect(!held.released.load(.seq_cst));
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());

    // The old fetch ends with its catalog; the loop frees it and keeps the
    // newer one.
    stop.store(true, .seq_cst);
    try FetchesEnded.waitFor(ended_before + 1);
    input_loop_guard.enter();
    const loading = runtime.isLoading();
    const transitioned = runtime.pollLoadTransition("");
    input_loop_guard.leave();
    try std.testing.expect(!loading);
    _ = try transitioned;
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
    try std.testing.expect(runtime.retired_fetches == null);
    try std.testing.expect(runtime.isReady());
    try std.testing.expectEqual(@as(usize, 1), runtime.catalog.items.len);
    try std.testing.expectEqualStrings("new", runtime.catalog.items[0].id);
}

test "model cache serves the cached catalog while it revalidates and adopts the refresh at the next poll" {
    const public: credentials.CatalogAccess = .{ .public_only = .no_credential };
    var runtime = Runtime.init(std.testing.allocator, "/v1/models");
    defer runtime.deinit();
    var source = GatedCatalog{};
    runtime.startWarmup(source.provider(), public, .activity);
    try waitForWarmup(&runtime);

    source.model_id = "second";
    source.open.store(false, .seq_cst);
    runtime.last_attempt_ms -= 60_000;
    runtime.startWarmup(source.provider(), public, .activity);
    try std.testing.expect(fetchInFlight(&runtime));

    // Readers keep answering from the cached catalog without waiting.
    try std.testing.expect(!runtime.isLoading());
    var completions: [1][]const u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), runtime.modelCompletions("", &completions));
    try std.testing.expectEqualStrings("first", completions[0]);
    var cancel_flag = std.atomic.Value(bool).init(false);
    _ = try runtime.resolveForRequest("first", &cancel_flag);

    // Another trigger joins the running fetch instead of starting one.
    runtime.last_attempt_ms -= picker_revalidate_floor_ms;
    runtime.startWarmup(source.provider(), public, .picker_open);
    source.open.store(true, .seq_cst);
    try waitForFetchToSettle(&runtime);
    try std.testing.expectEqual(@as(usize, 2), source.calls.load(.seq_cst));

    // Ids borrowed before the fetch finished stay valid until the owner polls.
    try std.testing.expectEqualStrings("first", completions[0]);
    try std.testing.expectEqualStrings("first", runtime.catalogModelCompletion("first").?);
    try std.testing.expect(try runtime.pollLoadTransition(""));
    try std.testing.expectEqualStrings("second", runtime.catalogModelCompletion("second").?);
    try std.testing.expect(runtime.catalogModelCompletion("first") == null);
}

test "model cache keeps the cached catalog when a revalidation fails" {
    const public: credentials.CatalogAccess = .{ .public_only = .no_credential };
    var runtime = Runtime.init(std.testing.allocator, "/v1/models");
    defer runtime.deinit();
    var source = GatedCatalog{};
    runtime.startWarmup(source.provider(), public, .activity);
    try waitForWarmup(&runtime);

    source.fail = true;
    runtime.last_attempt_ms -= 60_000;
    runtime.startWarmup(source.provider(), public, .activity);
    try waitForWarmup(&runtime);

    try std.testing.expectEqual(@as(usize, 2), source.calls.load(.seq_cst));
    try std.testing.expectEqualStrings("first", runtime.catalogModelCompletion("first").?);
    try std.testing.expectEqual(model_catalog.FailureCategory.gateway_unavailable, runtime.outcome.last_failure.?.failure.category);
    try runtime.openMenu();
    try std.testing.expectEqual(ModelMenuLoadState.ready, runtime.menu.load_state);
    try std.testing.expectEqual(@as(usize, 1), runtime.menu.items.items.len);
    try std.testing.expect(runtime.menu.catalog_state.failure.?.retryable);
}

test "model picker revalidates past the reopen floor while activity waits for the refresh interval" {
    const public: credentials.CatalogAccess = .{ .public_only = .no_credential };
    for ([_]?i64{ 60_000, null }) |interval| {
        var runtime = Runtime.init(std.testing.allocator, "/v1/models");
        defer runtime.deinit();
        var source = GatedCatalog{ .refresh_interval_ms = interval };
        runtime.startWarmup(source.provider(), public, .activity);
        try waitForWarmup(&runtime);

        runtime.startWarmup(source.provider(), public, .activity);
        runtime.startWarmup(source.provider(), public, .picker_open);
        try std.testing.expect(!fetchInFlight(&runtime));
        try std.testing.expectEqual(@as(usize, 1), source.calls.load(.seq_cst));

        runtime.last_attempt_ms -= picker_revalidate_floor_ms;
        runtime.startWarmup(source.provider(), public, .activity);
        try std.testing.expect(!fetchInFlight(&runtime));
        runtime.startWarmup(source.provider(), public, .picker_open);
        try waitForWarmup(&runtime);
        try std.testing.expectEqual(@as(usize, 2), source.calls.load(.seq_cst));
    }
}

test "model cache retries a failed catalog behind the failed state so requests wait on it only briefly" {
    const public: credentials.CatalogAccess = .{ .public_only = .no_credential };
    var runtime = Runtime.init(std.testing.allocator, "/v1/models");
    defer runtime.deinit();
    var source = GatedCatalog{ .fail = true };
    runtime.startWarmup(source.provider(), public, .activity);
    try waitForFetchToSettle(&runtime);
    _ = try runtime.pollLoadTransition("");
    try std.testing.expect(runtime.isFailed());

    source.fail = false;
    source.open.store(false, .seq_cst);
    runtime.retry_not_before_ms = model_catalog.clockMs();
    runtime.startWarmup(source.provider(), public, .activity);
    try std.testing.expect(fetchInFlight(&runtime));
    try std.testing.expect(runtime.isFailed());
    try std.testing.expect(runtime.isLoading());

    // A set cancel flag fails any wait at once, so the error proves the
    // request waits on the retry.
    var cancelled = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.Cancelled, runtime.resolveForRequest("first", &cancelled));
    // A retry that has not landed holds a request only for the bound.
    var live = std.atomic.Value(bool).init(false);
    const started_ms = model_catalog.clockMs();
    const unresolved = try runtime.resolveForRequest("first", &live);
    try std.testing.expect(model_catalog.clockMs() - started_ms >= catalog_fetch_wait_ms);
    try std.testing.expectEqual(@as(?u32, null), unresolved.max_output_tokens);
    try std.testing.expect(fetchInFlight(&runtime));
    try runtime.openMenu();
    try std.testing.expectEqual(ModelMenuLoadState.loading, runtime.menu.load_state);

    source.open.store(true, .seq_cst);
    try waitForFetchToSettle(&runtime);
    try std.testing.expect(try runtime.pollLoadTransition(""));
    try std.testing.expectEqual(ModelMenuLoadState.ready, runtime.menu.load_state);
    try std.testing.expectEqualStrings("first", runtime.catalogModelCompletion("first").?);
    try std.testing.expectEqual(@as(u32, 0), runtime.failure_streak);
}

test "a slow first catalog load holds a request only for the bound, then the catalog lands for later requests" {
    const public: credentials.CatalogAccess = .{ .public_only = .no_credential };
    var runtime = Runtime.init(std.testing.allocator, "/v1/models");
    defer runtime.deinit();
    var source = GatedCatalog{};
    source.open.store(false, .seq_cst);
    runtime.startWarmup(source.provider(), public, .activity);
    try std.testing.expectEqual(ModelCacheState.loading, runtime.state);

    // A set cancel flag fails any wait at once, so the error proves the
    // request waits on the first load.
    var cancelled = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.Cancelled, runtime.resolveForRequest("first", &cancelled));
    // On a slow link the first load can take longer than the turn should
    // wait; the request goes with fx's own limits after the bound.
    var live = std.atomic.Value(bool).init(false);
    const started_ms = model_catalog.clockMs();
    const unresolved = try runtime.resolveForRequest("first", &live);
    const waited_ms = model_catalog.clockMs() - started_ms;
    try std.testing.expect(waited_ms >= catalog_fetch_wait_ms);
    try std.testing.expect(waited_ms < 10 * catalog_fetch_wait_ms);
    try std.testing.expect(!unresolved.catalog_listed);
    try std.testing.expect(fetchInFlight(&runtime));
    try std.testing.expect(runtime.isLoading());

    source.open.store(true, .seq_cst);
    try waitForFetchToSettle(&runtime);
    _ = try runtime.pollLoadTransition("");
    try std.testing.expectEqual(ModelCacheState.ready, runtime.state);
    const resolved = try runtime.resolveForRequest("first", &live);
    try std.testing.expect(resolved.catalog_listed);
}

test "model catalog loading follows each fetch: first load, failed retry, and background refresh" {
    const public: credentials.CatalogAccess = .{ .public_only = .no_credential };
    var runtime = Runtime.init(std.testing.allocator, "/v1/models");
    defer runtime.deinit();
    var source = GatedCatalog{ .fail = true };

    // The first load is loading while it runs, then fails with no retry in flight.
    source.open.store(false, .seq_cst);
    runtime.startWarmup(source.provider(), public, .activity);
    try std.testing.expectEqual(ModelCacheState.loading, runtime.state);
    try std.testing.expect(runtime.isLoading());
    try std.testing.expect(!runtime.isFailed());
    source.open.store(true, .seq_cst);
    try waitForFetchToSettle(&runtime);
    _ = try runtime.pollLoadTransition("");
    try std.testing.expectEqual(ModelCacheState.failed, runtime.state);
    try std.testing.expect(!runtime.isLoading());
    try std.testing.expect(runtime.isFailed());

    // A retry from failed keeps the failed state, so requests keep their bounded
    // wait, and the picker shows loading while it runs. The retry fails again.
    source.open.store(false, .seq_cst);
    runtime.retry_not_before_ms = model_catalog.clockMs();
    runtime.startWarmup(source.provider(), public, .activity);
    try std.testing.expect(fetchInFlight(&runtime));
    try std.testing.expectEqual(ModelCacheState.failed, runtime.state);
    try std.testing.expect(runtime.isLoading());
    try std.testing.expect(runtime.isFailed());
    source.open.store(true, .seq_cst);
    try waitForFetchToSettle(&runtime);
    _ = try runtime.pollLoadTransition("");
    try std.testing.expectEqual(ModelCacheState.failed, runtime.state);
    try std.testing.expect(!runtime.isLoading());
    try std.testing.expect(runtime.isFailed());
    try std.testing.expectEqual(@as(u32, 2), runtime.failure_streak);

    // The next retry succeeds: the catalog lands and the picker stops loading.
    source.fail = false;
    source.open.store(false, .seq_cst);
    runtime.retry_not_before_ms = model_catalog.clockMs();
    runtime.startWarmup(source.provider(), public, .activity);
    try std.testing.expect(runtime.isLoading());
    source.open.store(true, .seq_cst);
    try waitForFetchToSettle(&runtime);
    try std.testing.expect(try runtime.pollLoadTransition(""));
    try std.testing.expectEqual(ModelCacheState.ready, runtime.state);
    try std.testing.expect(!runtime.isLoading());
    try std.testing.expect(!runtime.isFailed());
    try std.testing.expectEqualStrings("first", runtime.catalogModelCompletion("first").?);

    // A background refresh of the ready catalog is not loading: the loaded models
    // stay on screen until the refresh lands.
    source.model_id = "second";
    source.open.store(false, .seq_cst);
    runtime.last_attempt_ms -= picker_revalidate_floor_ms;
    runtime.startWarmup(source.provider(), public, .picker_open);
    try std.testing.expect(fetchInFlight(&runtime));
    try std.testing.expectEqual(ModelCacheState.ready, runtime.state);
    try std.testing.expect(!runtime.isLoading());
    try std.testing.expectEqualStrings("first", runtime.catalogModelCompletion("first").?);
    source.open.store(true, .seq_cst);
    try waitForFetchToSettle(&runtime);
    try std.testing.expect(try runtime.pollLoadTransition(""));
    try std.testing.expectEqualStrings("second", runtime.catalogModelCompletion("second").?);
}

test "model catalog failures back off every trigger until a success or access change" {
    try std.testing.expectEqual(@as(i64, 5_000), failureBackoffMs(1));
    try std.testing.expectEqual(@as(i64, 10_000), failureBackoffMs(2));
    try std.testing.expectEqual(@as(i64, 160_000), failureBackoffMs(6));
    try std.testing.expectEqual(failure_backoff_cap_ms, failureBackoffMs(7));
    try std.testing.expectEqual(failure_backoff_cap_ms, failureBackoffMs(std.math.maxInt(u32)));

    const public: credentials.CatalogAccess = .{ .public_only = .no_credential };
    var runtime = Runtime.init(std.testing.allocator, "/v1/models");
    defer runtime.deinit();
    var source = GatedCatalog{ .fail = true };
    runtime.startWarmup(source.provider(), public, .activity);
    try waitForFetchToSettle(&runtime);
    try std.testing.expectEqual(@as(u32, 1), runtime.failure_streak);

    // Neither activity nor the picker fetches during the backoff.
    runtime.last_attempt_ms -= picker_revalidate_floor_ms;
    runtime.startWarmup(source.provider(), public, .activity);
    runtime.startWarmup(source.provider(), public, .picker_open);
    try std.testing.expectEqual(@as(usize, 1), source.calls.load(.seq_cst));

    runtime.retry_not_before_ms = model_catalog.clockMs();
    const before_second_failure = model_catalog.clockMs();
    runtime.startWarmup(source.provider(), public, .picker_open);
    try waitForFetchToSettle(&runtime);
    try std.testing.expectEqual(@as(usize, 2), source.calls.load(.seq_cst));
    try std.testing.expectEqual(@as(u32, 2), runtime.failure_streak);
    try std.testing.expect(runtime.retry_not_before_ms >= before_second_failure + failureBackoffMs(2));

    // An access change starts over with an immediate load.
    runtime.reset();
    try std.testing.expectEqual(@as(u32, 0), runtime.failure_streak);
    runtime.startWarmup(source.provider(), public, .activity);
    try waitForFetchToSettle(&runtime);
    try std.testing.expectEqual(@as(usize, 3), source.calls.load(.seq_cst));

    // A success clears the backoff.
    source.fail = false;
    runtime.retry_not_before_ms = model_catalog.clockMs();
    runtime.startWarmup(source.provider(), public, .activity);
    try waitForWarmup(&runtime);
    try std.testing.expectEqual(@as(usize, 4), source.calls.load(.seq_cst));
    try std.testing.expectEqual(@as(u32, 0), runtime.failure_streak);
    try std.testing.expectEqual(@as(i64, 0), runtime.retry_not_before_ms);
}

test "model cache reloads a public catalog whose public reason changes while a refresh runs" {
    var runtime = Runtime.init(std.testing.allocator, "/v1/models");
    defer runtime.deinit();
    var source = GatedCatalog{};
    runtime.startWarmup(source.provider(), .{ .public_only = .fx_login_refresh_required }, .activity);
    try waitForWarmup(&runtime);

    source.open.store(false, .seq_cst);
    runtime.last_attempt_ms -= picker_revalidate_floor_ms;
    runtime.startWarmup(source.provider(), .{ .public_only = .fx_login_refresh_required }, .picker_open);
    try std.testing.expect(fetchInFlight(&runtime));

    // The refresh started under the old reason must not land over the new one.
    runtime.startWarmup(source.provider(), credentials.catalogAccessAfterRefreshFailure(.fx_login), .activity);
    source.open.store(true, .seq_cst);
    try waitForWarmup(&runtime);
    try std.testing.expectEqual(@as(usize, 3), source.calls.load(.seq_cst));
    try std.testing.expectEqual(
        credentials.CatalogPublicOnlyReason.credential_refresh_failed,
        runtime.outcome.loaded.?.access.public_only_reason.?,
    );
}

test "open model menu keeps its provider tab and selection when a revalidated catalog lands" {
    const alloc = std.testing.allocator;
    const access = model_catalog.AccessMetadata.init(.{ .public_only = .no_credential });
    var runtime = Runtime.init(alloc, "/v1/models");
    defer runtime.deinit();
    runtime.catalog = try testCatalogIds(alloc, &.{ "openai/a", "openai/b", "anthropic/c" });
    runtime.outcome = .{ .loaded = .{ .access = access } };
    runtime.state = .ready;
    try runtime.openMenu();
    runtime.menu.provider_index = @backingInt(ModelProviderFilter.openai);
    runtime.menu.selected_index = 1;
    try std.testing.expectEqualStrings("openai/b", runtime.menu.itemAt("", runtime.menu.selected_index).?.id);

    runtime.staged = .{ .loaded = .{
        .catalog = try testCatalogIds(alloc, &.{ "xai/new", "openai/new", "openai/a", "openai/b", "anthropic/c" }),
        .provenance = .{ .access = access },
    } };
    runtime.completion_pending = true;
    try std.testing.expect(try runtime.pollLoadTransition(""));
    try std.testing.expectEqual(ModelProviderFilter.openai, runtime.menu.providerFilter());
    try std.testing.expectEqual(@as(usize, 2), runtime.menu.selected_index);
    try std.testing.expectEqualStrings("openai/b", runtime.menu.itemAt("", runtime.menu.selected_index).?.id);
    try std.testing.expectEqual(@as(usize, 1), runtime.menu.window_start);

    // A removed selection and provider fall back to the same position in All.
    runtime.staged = .{ .loaded = .{
        .catalog = try testCatalogIds(alloc, &.{ "xai/new", "anthropic/c" }),
        .provenance = .{ .access = access },
    } };
    runtime.completion_pending = true;
    try std.testing.expect(try runtime.pollLoadTransition(""));
    try std.testing.expectEqual(ModelProviderFilter.all, runtime.menu.providerFilter());
    try std.testing.expectEqualStrings("anthropic/c", runtime.menu.itemAt("", runtime.menu.selected_index).?.id);
    try std.testing.expectEqual(@as(usize, 0), runtime.menu.window_start);
}

/// Lists `private/model` only for `accepted`, and `public/model` without a
/// token. When `rotate_to` is set, the first authenticated fetch finds the
/// login renewed by another fx process: the store gets that token, and the
/// provider rejects the one sent.
const SharedLoginCatalog = struct {
    home: *stored_login_testing.StoredLoginHome,
    accepted: []const u8,
    rotate_to: ?[]const u8 = null,
    sent: [3][32]u8 = undefined,
    sent_len: [3]usize = .{ 0, 0, 0 },
    calls: usize = 0,

    fn fetch(raw: ?*anyopaque, alloc: Allocator, input: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
        const self: *SharedLoginCatalog = @ptrCast(@alignCast(raw.?));
        const token = input.access.authorizationCredential() orelse "";
        std.debug.assert(self.calls < self.sent.len and token.len <= self.sent[0].len);
        @memcpy(self.sent[self.calls][0..token.len], token);
        self.sent_len[self.calls] = token.len;
        self.calls += 1;
        if (token.len == 0) return .{ .catalog = try testCatalog(alloc, "public/model") };
        if (self.calls == 1) if (self.rotate_to) |rotated| self.home.store(rotated, "team-a", stored_login_testing.far_future_ms) catch unreachable;
        if (std.mem.eql(u8, token, self.accepted)) return .{ .catalog = try testCatalog(alloc, "private/model") };
        return .{ .failure = model_catalog.failureForHttpStatus(.unauthorized) };
    }

    fn provider(self: *SharedLoginCatalog) model_catalog.Provider {
        return .{ .context = self, .fetch_fn = fetch };
    }

    fn sentToken(self: *const SharedLoginCatalog, index: usize) []const u8 {
        return self.sent[index][0..self.sent_len[index]];
    }
};

test "model cache fetches with the stored token of a shared sign-in and never refreshes it" {
    const alloc = std.testing.allocator;
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    const access = credentials.catalogAccessForCredential(.fx_login, "launch-token", "team-a");
    const sign_in: auth_runtime.SharedSignIn = .{ .source = .fx_login, .team = "team-a" };

    // Another fx process refreshed the login after this one read it.
    {
        try home.store("other-fx-token", "team-a", stored_login_testing.far_future_ms);
        var runtime = Runtime.init(alloc, "/v1/models");
        defer runtime.deinit();
        var catalog = SharedLoginCatalog{ .home = &home, .accepted = "other-fx-token" };
        runtime.startWarmupWithSharedSignIn(catalog.provider(), access, .activity, sign_in);
        try waitForWarmup(&runtime);
        try std.testing.expectEqual(@as(usize, 1), catalog.calls);
        try std.testing.expectEqualStrings("other-fx-token", catalog.sentToken(0));
        try std.testing.expect(!runtime.outcome.loaded.?.anonymous_fallback_used);
    }
    // ...or between the read and the fetch: one more fetch with its token.
    {
        try home.store("read-token", "team-a", stored_login_testing.far_future_ms);
        var runtime = Runtime.init(alloc, "/v1/models");
        defer runtime.deinit();
        var catalog = SharedLoginCatalog{ .home = &home, .accepted = "rotated-token", .rotate_to = "rotated-token" };
        runtime.startWarmupWithSharedSignIn(catalog.provider(), access, .activity, sign_in);
        try waitForWarmup(&runtime);
        try std.testing.expectEqual(@as(usize, 2), catalog.calls);
        try std.testing.expectEqualStrings("read-token", catalog.sentToken(0));
        try std.testing.expectEqualStrings("rotated-token", catalog.sentToken(1));
        try std.testing.expect(!runtime.outcome.loaded.?.anonymous_fallback_used);
    }
    // The store still holds the rejected token: the public list, with no
    // refresh and no second authenticated fetch.
    {
        try home.store("revoked-token", "team-a", stored_login_testing.far_future_ms);
        var runtime = Runtime.init(alloc, "/v1/models");
        defer runtime.deinit();
        var catalog = SharedLoginCatalog{ .home = &home, .accepted = "never" };
        runtime.startWarmupWithSharedSignIn(catalog.provider(), access, .activity, sign_in);
        try waitForWarmup(&runtime);
        try std.testing.expectEqual(@as(usize, 2), catalog.calls);
        try std.testing.expectEqualStrings("revoked-token", catalog.sentToken(0));
        try std.testing.expectEqualStrings("", catalog.sentToken(1));
        try std.testing.expect(runtime.outcome.loaded.?.anonymous_fallback_used);
    }
    // Another team's sign-in is kept beside this team's login, which the
    // fetch still reads: the other team's token is never sent.
    {
        try home.store("team-b-token", "team-b", stored_login_testing.far_future_ms);
        var runtime = Runtime.init(alloc, "/v1/models");
        defer runtime.deinit();
        var catalog = SharedLoginCatalog{ .home = &home, .accepted = "revoked-token" };
        runtime.startWarmupWithSharedSignIn(catalog.provider(), access, .activity, sign_in);
        try waitForWarmup(&runtime);
        try std.testing.expectEqual(@as(usize, 1), catalog.calls);
        try std.testing.expectEqualStrings("revoked-token", catalog.sentToken(0));
    }
}

test "model cache projects anonymous fallback provenance for 401 and 403" {
    for ([_]std.http.Status{ .unauthorized, .forbidden }) |status| {
        var runtime = Runtime.init(std.testing.allocator, "/v1/models");
        defer runtime.deinit();
        var provider = RefreshCatalog{
            .first_failure = .{ .category = .authentication, .http_status = status },
            .fallback_model = "public/fallback",
        };

        runtime.startWarmup(provider.provider(), authenticatedCatalogAccess("rejected-key", "team_123"), .activity);
        try waitForWarmup(&runtime);

        const provenance = runtime.outcome.loaded.?;
        try std.testing.expectEqual(model_catalog.AccessLevel.public_only, provenance.access.level);
        try std.testing.expectEqual(credentials.Source.ai_gateway_api_key, provenance.access.source.?);
        try std.testing.expectEqual(credentials.CatalogPublicOnlyReason.authenticated_credential_rejected, provenance.access.public_only_reason.?);
        try std.testing.expect(provenance.access.private_models_may_be_hidden);
        try std.testing.expect(provenance.anonymous_fallback_used);
        try std.testing.expectEqual(model_catalog.FailureCategory.authentication, provenance.fallback_failure.?.category);
        try std.testing.expectEqual(status, provenance.fallback_failure.?.http_status.?);
        try std.testing.expect(runtime.outcome.last_failure == null);

        try runtime.openMenu();
        try std.testing.expectEqual(model_catalog.AccessLevel.public_only, runtime.menu.catalog_state.access_level.?);
        try std.testing.expectEqual(credentials.CatalogPublicOnlyReason.authenticated_credential_rejected, runtime.menu.catalog_state.public_only_reason.?);
        try std.testing.expect(runtime.menu.catalog_state.private_models_hidden);
        try std.testing.expectEqual(model_catalog.FailureCategory.authentication, runtime.menu.catalog_state.failure.?.category);
        try std.testing.expect(!runtime.menu.catalog_state.failure.?.retryable);

        runtime.startWarmup(provider.provider(), authenticatedCatalogAccess("rejected-key", "team_123"), .activity);
        try std.testing.expectEqual(@as(usize, 2), provider.calls);
    }
}

test "model cache catalog auth refresh preserves the last public catalog" {
    var runtime = Runtime.init(std.testing.allocator, "/v1/models");
    defer runtime.deinit();
    runtime.catalog = try testCatalog(std.testing.allocator, "public/original");
    runtime.outcome.loaded = .{
        .access = .init(.{ .public_only = .no_credential }),
    };
    runtime.state = .ready;
    runtime.reset();

    var refresh_provider = RefreshCatalog{ .first_failure = .{
        .category = .authentication,
        .http_status = .forbidden,
    } };
    runtime.startWarmup(refresh_provider.provider(), authenticatedCatalogAccess("rejected-key", "team_123"), .activity);
    try waitForWarmup(&runtime);

    try std.testing.expectEqual(@as(usize, 2), refresh_provider.calls);
    try std.testing.expectEqual(model_catalog.FailureCategory.authentication, runtime.outcome.last_failure.?.failure.category);
    try std.testing.expectEqual(std.http.Status.forbidden, runtime.outcome.last_failure.?.failure.http_status.?);
    try std.testing.expect(runtime.outcome.last_failure.?.anonymous_fallback_used);
    try runtime.openMenu();
    try std.testing.expectEqual(
        credentials.CatalogPublicOnlyReason.authenticated_credential_rejected,
        runtime.menu.catalog_state.public_only_reason.?,
    );
    runtime.closeMenu();
    runtime.reset();
    var failed_provider = RefreshCatalog{ .first_failure = .{
        .category = .transport,
        .retryable = true,
    } };
    runtime.startWarmup(failed_provider.provider(), authenticatedCatalogAccess("test-key", "team_123"), .activity);
    try waitForWarmup(&runtime);
    try std.testing.expectEqual(@as(usize, 1), failed_provider.calls);
    try std.testing.expectEqual(model_catalog.AccessLevel.public_only, runtime.outcome.loaded.?.access.level);
    try std.testing.expect(runtime.outcome.loaded.?.access.source == null);
    try std.testing.expectEqual(credentials.CatalogPublicOnlyReason.no_credential, runtime.outcome.loaded.?.access.public_only_reason.?);
    try std.testing.expect(runtime.outcome.loaded.?.access.private_models_may_be_hidden);
    try std.testing.expectEqual(model_catalog.FailureCategory.transport, runtime.outcome.last_failure.?.failure.category);
    try std.testing.expect(runtime.outcome.last_failure.?.failure.retryable);
    try runtime.openMenu();
    try std.testing.expectEqual(credentials.CatalogPublicOnlyReason.no_credential, runtime.menu.catalog_state.public_only_reason.?);
    try std.testing.expectEqual(model_catalog.FailureCategory.transport, runtime.menu.catalog_state.failure.?.category);
    try std.testing.expect(runtime.menu.catalog_state.failure.?.retryable);
    runtime.closeMenu();
    // The retained catalog retries once the failure backoff runs out.
    runtime.startWarmup(failed_provider.provider(), authenticatedCatalogAccess("test-key", "team_123"), .activity);
    try std.testing.expectEqual(@as(usize, 1), failed_provider.calls);
    runtime.retry_not_before_ms = model_catalog.clockMs();
    runtime.startWarmup(failed_provider.provider(), authenticatedCatalogAccess("test-key", "team_123"), .activity);
    try waitForWarmup(&runtime);
    try std.testing.expectEqual(@as(usize, 2), failed_provider.calls);
    try std.testing.expect(runtime.outcome.last_failure == null);
    var snapshot = (try runtime.snapshotCachedModelIds(std.testing.allocator)).?;
    defer collections.freeStringList(std.testing.allocator, &snapshot);
    try std.testing.expectEqualStrings("public/original", snapshot.items[0]);
}

test "model cache refetches effective access across auth and team changes" {
    const public_access: credentials.CatalogAccess = .{ .public_only = .no_credential };
    const team_a_access = authenticatedCatalogAccess("team-key", "team_a");
    const team_b_access = authenticatedCatalogAccess("team-key", "team_b");
    const fx_login_access = credentials.catalogAccessForCredential(.fx_login, "login-token", "ignored-team");
    const cases = [_]struct { access: credentials.CatalogAccess, model_id: []const u8 }{
        .{ .access = public_access, .model_id = "public/original" },
        .{ .access = team_a_access, .model_id = "private/team-a" },
        .{ .access = team_b_access, .model_id = "private/team-b" },
        .{ .access = fx_login_access, .model_id = "public/login" },
    };

    var provider = AuthChangeCatalog{};
    var runtime = Runtime.init(std.testing.allocator, "/v1/models");
    defer runtime.deinit();

    for (cases, 0..) |case, index| {
        if (index > 0) runtime.reset();
        provider.model_id = case.model_id;
        runtime.startWarmup(provider.provider(), case.access, .activity);
        try waitForWarmup(&runtime);

        const expected_access = model_catalog.AccessMetadata.init(case.access);
        try std.testing.expectEqual(expected_access.level, runtime.outcome.loaded.?.access.level);
        try std.testing.expectEqual(expected_access.public_only_reason, runtime.outcome.loaded.?.access.public_only_reason);
        try std.testing.expectEqualStrings(case.access.teamContext() orelse "", provider.team[0..provider.team_len]);
        var snapshot = (try runtime.snapshotCachedModelIds(std.testing.allocator)).?;
        defer collections.freeStringList(std.testing.allocator, &snapshot);
        try std.testing.expectEqualStrings(case.model_id, snapshot.items[0]);
    }

    try std.testing.expectEqual(@as(usize, cases.len), provider.calls);
}

test "model cache reloads a ready authenticated catalog after fx login access downgrades" {
    const cases = [_]struct {
        access: credentials.CatalogAccess,
        reason: credentials.CatalogPublicOnlyReason,
    }{
        .{
            .access = .{ .public_only = .fx_login_refresh_required },
            .reason = .fx_login_refresh_required,
        },
        .{
            .access = credentials.catalogAccessAfterRefreshFailure(.fx_login),
            .reason = .credential_refresh_failed,
        },
    };

    for (cases) |case| {
        var runtime = Runtime.init(std.testing.allocator, "/v1/models");
        defer runtime.deinit();
        var private_provider = AuthChangeCatalog{ .model_id = "private/team-model" };
        runtime.startWarmup(
            private_provider.provider(),
            credentials.catalogAccessForCredential(.fx_login, "login-token", "team_123"),
            .activity,
        );
        try waitForWarmup(&runtime);

        var public_provider = AuthChangeCatalog{ .model_id = "public/base-model" };
        runtime.startWarmup(public_provider.provider(), case.access, .activity);
        try waitForWarmup(&runtime);

        try std.testing.expectEqual(@as(usize, 1), public_provider.calls);
        try std.testing.expect(!public_provider.credential_present);
        try std.testing.expectEqual(@as(usize, 0), public_provider.team_len);
        try std.testing.expectEqual(case.reason, runtime.outcome.loaded.?.access.public_only_reason.?);
        try std.testing.expect(runtime.catalogModelCompletion("private/team-model") == null);
        try std.testing.expectEqualStrings("public/base-model", runtime.catalogModelCompletion("public/base-model").?);
    }
}

test "model cache reuses a ready public catalog when only its public reason changes" {
    var runtime = Runtime.init(std.testing.allocator, "/v1/models");
    defer runtime.deinit();
    var initial_provider = AuthChangeCatalog{ .model_id = "public/base-model" };
    runtime.startWarmup(initial_provider.provider(), .{ .public_only = .fx_login_refresh_required }, .activity);
    try waitForWarmup(&runtime);

    var unused_provider = AuthChangeCatalog{ .model_id = "public/redundant-model" };
    runtime.startWarmup(
        unused_provider.provider(),
        credentials.catalogAccessAfterRefreshFailure(.fx_login),
        .activity,
    );

    try std.testing.expectEqual(@as(usize, 0), unused_provider.calls);
    try std.testing.expectEqual(
        credentials.CatalogPublicOnlyReason.credential_refresh_failed,
        runtime.outcome.loaded.?.access.public_only_reason.?,
    );
    try std.testing.expectEqualStrings("public/base-model", runtime.catalogModelCompletion("public/base-model").?);
    try std.testing.expect(runtime.catalogModelCompletion("public/redundant-model") == null);
}

test "model cache auth change prevents a stale load from replacing the newer catalog" {
    var runtime = Runtime.init(std.testing.allocator, "/v1/models");
    defer runtime.deinit();
    var stale = StaleCatalog{};
    runtime.startWarmup(stale.provider(), .{ .public_only = .no_credential }, .activity);

    var remaining_ms: u64 = 5000;
    while (!stale.started.load(.seq_cst) and remaining_ms > 0) : (remaining_ms -= 1) {
        io_mod.sleep(std.time.ns_per_ms);
    }
    try std.testing.expect(stale.started.load(.seq_cst));

    const ended_before = FetchesEnded.count.load(.seq_cst);
    runtime.reset();

    var current = RefreshCatalog{ .fallback_model = "private/current" };
    runtime.startWarmup(current.provider(), authenticatedCatalogAccess("current-key", "team_current"), .activity);
    try waitForWarmup(&runtime);
    // The stale load ends after the reset returned; its catalog is dropped.
    try FetchesEnded.waitFor(ended_before + 2);
    _ = try runtime.pollLoadTransition("");
    try std.testing.expect(stale.observed_cancel.load(.seq_cst));

    try std.testing.expectEqual(model_catalog.AccessLevel.authenticated, runtime.outcome.loaded.?.access.level);
    var snapshot = (try runtime.snapshotCachedModelIds(std.testing.allocator)).?;
    defer collections.freeStringList(std.testing.allocator, &snapshot);
    try std.testing.expectEqualStrings("private/current", snapshot.items[0]);
}

test "model cache access copies clean up every induced allocation failure" {
    const access = authenticatedCatalogAccess("copied-secret", "copied-team");
    for (0..2) |fail_index| {
        var failing = std.testing.FailingAllocator.init(
            testing_allocator.no_resize,
            .{ .fail_index = fail_index },
        );

        try std.testing.expectError(
            error.OutOfMemory,
            OwnedCatalogAccess.init(failing.allocator(), access),
        );
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "model cache access owns Grok account identity with its credential" {
    const access = credentials.catalogAccessForCredentialAndAccount(
        .grok_subscription,
        "copied-secret",
        null,
        "acct_grok",
    );
    for (0..2) |fail_index| {
        var failing = std.testing.FailingAllocator.init(
            testing_allocator.no_resize,
            .{ .fail_index = fail_index },
        );
        try std.testing.expectError(
            error.OutOfMemory,
            OwnedCatalogAccess.init(failing.allocator(), access),
        );
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }

    var owned = try OwnedCatalogAccess.init(std.testing.allocator, access);
    defer owned.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("acct_grok", owned.access.accountId().?);
}

/// Fails each allocation a warmup makes from the runtime's allocator, up to
/// and including its fetch record, and checks that no fetch runs and that
/// every copy is freed.
fn expectWarmupCleansEachAllocationFailure(
    access: credentials.CatalogAccess,
    shared_sign_in: ?auth_runtime.SharedSignIn,
) !void {
    const max_allocations_before_fetch = 8;
    for (0..max_allocations_before_fetch) |fail_index| {
        var failing = std.testing.FailingAllocator.init(
            testing_allocator.no_resize,
            .{ .fail_index = fail_index },
        );
        var catalog = GatedCatalog{};
        const failure = blk: {
            var runtime = Runtime.init(failing.allocator(), "/v1/models");
            defer runtime.deinit();
            runtime.startWarmupWithSharedSignIn(catalog.provider(), access, .activity, shared_sign_in);
            break :blk runtime.downFailure();
        };

        try std.testing.expectEqual(@as(usize, 0), catalog.calls.load(.seq_cst));
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        const category = failure orelse return error.TestWarmupDidNotFail;
        // The fetch record is the last allocation before the task starts.
        if (category == .runtime) return;
        try std.testing.expectEqual(model_catalog.FailureCategory.resource_exhausted, category);
    }
    return error.TestFetchRecordNeverFailed;
}

test "model cache warmup that cannot allocate its fetch never fetches and frees its copies" {
    try expectWarmupCleansEachAllocationFailure(.{ .public_only = .no_credential }, null);
    try expectWarmupCleansEachAllocationFailure(
        credentials.catalogAccessForCredentialAndAccount(.grok_subscription, "copied-secret", "team_grok", "acct_grok"),
        .{ .source = .grok_subscription, .account_id = "acct_grok", .team = "team_grok" },
    );
}

fn runRepeatedAuthChangeCycle(iteration: usize) !void {
    var runtime = Runtime.init(std.testing.allocator, "/v1/models");
    defer runtime.deinit();

    var stale = StaleCatalog{};
    runtime.startWarmup(stale.provider(), .{ .public_only = .no_credential }, .activity);
    var remaining_ms: u64 = 5000;
    while (!stale.started.load(.seq_cst) and remaining_ms > 0) : (remaining_ms -= 1) {
        io_mod.sleep(std.time.ns_per_ms);
    }
    try std.testing.expect(stale.started.load(.seq_cst));

    const ended_before = FetchesEnded.count.load(.seq_cst);
    runtime.reset();

    const model_id = if (iteration % 2 == 0) "private/repeated-a" else "private/repeated-b";
    const team = if (iteration % 2 == 0) "team_a" else "team_b";
    var current = RefreshCatalog{ .fallback_model = model_id };
    runtime.startWarmup(current.provider(), authenticatedCatalogAccess("current-key", team), .activity);
    try waitForWarmup(&runtime);
    // The stale load ends after the reset returned; its catalog is dropped.
    try FetchesEnded.waitFor(ended_before + 2);
    _ = try runtime.pollLoadTransition("");
    try std.testing.expect(stale.observed_cancel.load(.seq_cst));

    try std.testing.expectEqual(@as(usize, 1), current.calls);
    try std.testing.expectEqual(model_catalog.AccessLevel.authenticated, runtime.outcome.loaded.?.access.level);
    var snapshot = (try runtime.snapshotCachedModelIds(std.testing.allocator)).?;
    defer collections.freeStringList(std.testing.allocator, &snapshot);
    try std.testing.expectEqual(@as(usize, 1), snapshot.items.len);
    try std.testing.expectEqualStrings(model_id, snapshot.items[0]);
}

test "model cache repeated auth changes drop stale loads before publication" {
    for (0..128) |iteration| try runRepeatedAuthChangeCycle(iteration);
}

test "model cache warmup publishes a snapshot and filtered completion" {
    var fixture = try test_gateway_client.TestModelCatalogFixture.initPrivate();
    defer fixture.deinit();
    try fixture.start();
    try std.testing.expect(fixture.waitForAcceptStart(5000));

    const models_url = try std.testing.allocator.print(
        "http://127.0.0.1:{d}/v1/models",
        .{fixture.port()},
    );
    defer std.testing.allocator.free(models_url);
    const env = try TestEnv.install(std.testing.allocator, models_url);
    defer env.deinit();

    var runtime = Runtime.init(std.testing.allocator, "/v1/models");
    defer runtime.deinit();
    runtime.startWarmup(test_builtin_gateway.model_catalog_provider, authenticatedCatalogAccess("test-key", "team_123"), .activity);
    try waitForWarmup(&runtime);

    const provenance = runtime.outcome.loaded.?;
    try std.testing.expectEqual(model_catalog.AccessLevel.authenticated, provenance.access.level);
    try std.testing.expectEqual(credentials.Source.ai_gateway_api_key, provenance.access.source.?);
    try std.testing.expect(!provenance.access.private_models_may_be_hidden);
    try std.testing.expect(!provenance.anonymous_fallback_used);
    try std.testing.expect(provenance.fallback_failure == null);
    try std.testing.expect(runtime.outcome.last_failure == null);

    var snapshot = (try runtime.snapshotCachedModelIds(std.testing.allocator)).?;
    defer collections.freeStringList(std.testing.allocator, &snapshot);
    try std.testing.expectEqual(@as(usize, 4), snapshot.items.len);
    try std.testing.expectEqualStrings("openai/gpt-5", snapshot.items[0]);
    try std.testing.expectEqualStrings("anthropic/claude-opus-4", snapshot.items[1]);
    try std.testing.expect(modelIdListContains(snapshot.items, "anthropic/claude-sonnet-4"));
    try std.testing.expect(modelIdListContains(snapshot.items, "private/blue-hornbill"));

    const metadata = runtime.metadataForModel("openai/gpt-5").?;
    try std.testing.expect(metadata.supports_tool_use);
    try std.testing.expect(metadata.supports_reasoning);
    try std.testing.expect(metadata.supports_vision);
    try std.testing.expect(metadata.supports_file_input);
    try std.testing.expect(metadata.supports_web_search);
    try std.testing.expect(metadata.supports_explicit_caching);
    try std.testing.expect(metadata.supports_implicit_caching);
    try std.testing.expectEqual(@as(?u32, 256_000), metadata.context_window);
    try std.testing.expectEqual(@as(?u32, 32_000), metadata.max_output_tokens);

    var completions: [2][]const u8 = undefined;
    const count = runtime.modelCompletions("OPUS", completions[0..]);
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqualStrings("anthropic/claude-opus-4", completions[0]);

    var private_completions: [1][]const u8 = undefined;
    const private_count = runtime.modelCompletions("blue", private_completions[0..]);
    try std.testing.expectEqual(@as(usize, 1), private_count);
    try std.testing.expectEqualStrings("private/blue-hornbill", private_completions[0]);
    try std.testing.expectEqualStrings("private/blue-hornbill", runtime.catalogModelCompletion("private/blue-hornbill").?);
    try std.testing.expect(runtime.catalogModelCompletion("private/blue") == null);

    try std.testing.expectEqualStrings("team_123", fixture.capturedHeaderValue(test_gateway_client.vercel_ai_gateway_team_header).?);
    if (fixture.failure()) |err| return err;
}

test "model menu shows Ultrafast only on an openai/ Gateway model" {
    const alloc = std.testing.allocator;
    // The catalog marks both models with the tier. Only the openai/ model on the Gateway route keeps the badge.
    const entries = [_]model_catalog.ModelCatalogEntry{
        .{
            .id = @constCast("openai/gpt-6-astra"),
            .model_type = @constCast("language"),
            .supports_ultrafast_mode = true,
        },
        .{
            .id = @constCast("partner/gpt-6-astra"),
            .model_type = @constCast("language"),
            .supports_ultrafast_mode = true,
        },
    };

    var gateway_menu: ModelMenu = .{};
    defer gateway_menu.deinit(alloc);
    try hydrateMenuSnapshot(alloc, &gateway_menu, "", &entries, false, false, .gateway);
    gateway_menu.active = true;
    try std.testing.expect(gateway_menu.itemAt("", 0).?.capabilities.supports_ultrafast_mode);
    try std.testing.expect(!gateway_menu.itemAt("", 1).?.capabilities.supports_ultrafast_mode);

    // Under another provider no model on the list has the Gateway route.
    var codex_menu: ModelMenu = .{};
    defer codex_menu.deinit(alloc);
    try hydrateMenuSnapshot(alloc, &codex_menu, "", &entries, false, false, .codex);
    codex_menu.active = true;
    try std.testing.expect(!codex_menu.itemAt("", 0).?.capabilities.supports_ultrafast_mode);
}

test "model menu owns resolved catalog state and filters without changing catalog order" {
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc, "/v1/models");
    defer runtime.deinit();

    const entries = [_]model_catalog.ModelCatalogEntry{
        .{
            .id = @constCast("openai/gpt-5"),
            .model_type = @constCast("language"),
            .has_reasoning = true,
            .has_tool_use = true,
            .has_vision = true,
            .context_window = 256_000,
            .max_tokens = 32_000,
        },
        .{
            .id = @constCast("anthropic/claude-opus-4.8"),
            .model_type = @constCast("language"),
            .has_tool_use = true,
            .has_file_input = true,
            .has_web_search = true,
            .supports_fast_mode = true,
            .supports_ultrafast_mode = true,
        },
        .{
            .id = @constCast("private/blue-hornbill"),
            .model_type = @constCast("language"),
        },
        .{
            .id = @constCast("standalone"),
            .model_type = @constCast("language"),
        },
    };
    runtime.state = .ready;
    try hydrateMenuSnapshot(alloc, &runtime.menu, "", &entries, false, false, .gateway);
    runtime.menu.active = true;

    try std.testing.expectEqual(ModelMenuLoadState.ready, runtime.menu.load_state);
    try std.testing.expectEqual(@as(usize, 4), runtime.menu.filteredItemCount(""));
    try std.testing.expectEqualStrings("openai/gpt-5", runtime.menu.itemAt("", 0).?.id);
    try std.testing.expectEqualStrings("private/blue-hornbill", runtime.menu.itemAt("", 2).?.id);
    try std.testing.expect(runtime.menu.itemAt("", 0).?.capabilities.supports_reasoning);
    try std.testing.expect(runtime.menu.itemAt("", 0).?.capabilities.supports_vision);
    try std.testing.expectEqual(@as(?u32, 256_000), runtime.menu.itemAt("", 0).?.capabilities.context_window);
    try std.testing.expect(runtime.menu.itemAt("", 1).?.capabilities.supports_fast_mode);
    // The catalog claims the tier, but the model is off the openai/ route, so the menu shows no Ultrafast badge.
    try std.testing.expect(!runtime.menu.itemAt("", 1).?.capabilities.supports_ultrafast_mode);
    try std.testing.expect(runtime.menu.itemAt("", 1).?.capabilities.supports_file_input);
    try std.testing.expect(runtime.menu.itemAt("", 1).?.capabilities.supports_web_search);

    runtime.menu.resetForQuery();
    try std.testing.expectEqual(@as(usize, 1), runtime.menu.filteredItemCount("BLUE"));
    try std.testing.expectEqualStrings("private/blue-hornbill", runtime.menu.itemAt("BLUE", 0).?.id);

    runtime.menu.resetForQuery();
    try std.testing.expect(runtime.menu.moveProvider(1));
    try std.testing.expectEqual(ModelProviderFilter.anthropic, runtime.menu.providerFilter());
    try std.testing.expectEqual(@as(usize, 1), runtime.menu.filteredItemCount(""));
    try std.testing.expect(runtime.menu.moveProvider(-1));
    try std.testing.expectEqual(ModelProviderFilter.all, runtime.menu.providerFilter());

    runtime.menu.provider_index = @backingInt(ModelProviderFilter.others);
    try std.testing.expectEqual(@as(usize, 2), runtime.menu.filteredItemCount(""));
    try std.testing.expectEqualStrings("private/blue-hornbill", runtime.menu.itemAt("", 0).?.id);
    try std.testing.expectEqualStrings("standalone", runtime.menu.itemAt("", 1).?.id);
    runtime.menu.provider_index = @backingInt(ModelProviderFilter.all);

    try std.testing.expect(runtime.menu.moveVisibleItems("", -1, 2));
    try std.testing.expectEqual(@as(usize, 3), runtime.menu.selected_index);
    try std.testing.expectEqual(@as(usize, 2), runtime.menu.window_start);
    const selected = (try runtime.menu.selectedModelAlloc(alloc, "")).?;
    defer alloc.free(selected);
    try std.testing.expectEqualStrings("standalone", selected);
}

test "model menu leaves out a fast variant that Fast mode on a listed model runs" {
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc, "/v1/models");
    defer runtime.deinit();

    const entries = [_]model_catalog.ModelCatalogEntry{
        .{ .id = @constCast("anthropic/claude-opus-5"), .model_type = @constCast("language"), .supports_fast_mode = true },
        .{
            .id = @constCast("anthropic/claude-opus-5-fast"),
            .model_type = @constCast("language"),
            .fast_variant_of = @constCast("anthropic/claude-opus-5"),
        },
        .{ .id = @constCast("provider/plain"), .model_type = @constCast("language") },
        .{
            .id = @constCast("provider/plain-fast"),
            .model_type = @constCast("language"),
            .fast_variant_of = @constCast("provider/plain"),
        },
    };
    runtime.state = .ready;
    try hydrateMenuSnapshot(alloc, &runtime.menu, "", &entries, false, false, .gateway);
    runtime.menu.active = true;

    // `provider/plain` has no Fast mode, so its variant is the only way to run fast.
    try std.testing.expectEqual(@as(usize, 3), runtime.menu.filteredItemCount(""));
    try std.testing.expectEqualStrings("anthropic/claude-opus-5", runtime.menu.itemAt("", 0).?.id);
    try std.testing.expectEqualStrings("provider/plain", runtime.menu.itemAt("", 1).?.id);
    try std.testing.expectEqualStrings("provider/plain-fast", runtime.menu.itemAt("", 2).?.id);

    // A session that names the left-out model still finds it in the catalog.
    try std.testing.expect(model_catalog.findEntry(&entries, "anthropic/claude-opus-5-fast") != null);

    // For a team with Token Pass, a variant the catalog marks as Token Pass
    // stays out too, while its base keeps the Fast mode row.
    var marked = entries;
    marked[1].token_pass = true;
    try hydrateMenuSnapshot(alloc, &runtime.menu, "", &marked, true, false, .gateway);
    try std.testing.expectEqual(@as(usize, 3), runtime.menu.filteredItemCount(""));
    for (runtime.menu.items.items) |item| {
        try std.testing.expect(!std.mem.eql(u8, item.id, "anthropic/claude-opus-5-fast"));
    }
}

test "model menu leads with the models the catalog marks as Token Pass, for a team with Token Pass" {
    const alloc = std.testing.allocator;
    const entries = [_]model_catalog.ModelCatalogEntry{
        .{ .id = @constCast("openai/gpt-6-sol"), .model_type = @constCast("language") },
        .{ .id = @constCast("acme/new-pass-model"), .model_type = @constCast("language"), .token_pass = true },
        .{ .id = @constCast("deepseek/deepseek-v4.1-flash"), .model_type = @constCast("language") },
        .{ .id = @constCast("zai/glm-5.3"), .model_type = @constCast("language"), .token_pass = true },
    };
    var menu: ModelMenu = .{};
    defer menu.deinit(alloc);

    // The marks, not a list in fx, pick the models, in catalog order.
    try hydrateMenuSnapshot(alloc, &menu, "", &entries, true, false, .gateway);
    const led = [_][]const u8{ "acme/new-pass-model", "zai/glm-5.3", "openai/gpt-6-sol", "deepseek/deepseek-v4.1-flash" };
    for (led, menu.items.items) |id, item| {
        try std.testing.expectEqualStrings(id, item.id);
        try std.testing.expectEqual(std.mem.eql(u8, id, "acme/new-pass-model") or std.mem.eql(u8, id, "zai/glm-5.3"), item.token_pass);
    }

    // Without Token Pass the catalog order stands.
    try hydrateMenuSnapshot(alloc, &menu, "", &entries, false, false, .gateway);
    for (entries, menu.items.items) |entry, item| try std.testing.expectEqualStrings(entry.id, item.id);
}

test "model menu ranks fuzzy matches below verbatim ones and keeps the selection" {
    const alloc = std.testing.allocator;
    const entries = [_]model_catalog.ModelCatalogEntry{
        .{ .id = @constCast("openai/gpt-4.5-preview"), .model_type = @constCast("language") },
        .{ .id = @constCast("openai/gpt-5"), .model_type = @constCast("language") },
        .{ .id = @constCast("anthropic/claude-opus-4.8"), .model_type = @constCast("language") },
        .{ .id = @constCast("acme/gpt5-lite"), .model_type = @constCast("language") },
    };
    var menu: ModelMenu = .{};
    defer menu.deinit(alloc);
    try hydrateMenuSnapshot(alloc, &menu, "", &entries, false, false, .gateway);
    menu.active = true;

    menu.resetForQuery();
    try std.testing.expectEqual(@as(usize, 3), menu.filteredItemCount("gpt5"));
    try std.testing.expectEqualStrings("acme/gpt5-lite", menu.itemAt("gpt5", 0).?.id);
    try std.testing.expectEqualStrings("openai/gpt-5", menu.itemAt("gpt5", 1).?.id);
    try std.testing.expectEqualStrings("openai/gpt-4.5-preview", menu.itemAt("gpt5", 2).?.id);
    try std.testing.expect(menu.itemAt("gpt5", 3) == null);

    menu.provider_index = @backingInt(ModelProviderFilter.openai);
    try std.testing.expectEqual(@as(usize, 2), menu.filteredItemCount("gpt5"));
    try std.testing.expectEqualStrings("openai/gpt-5", menu.itemAt("gpt5", 0).?.id);
    try std.testing.expectEqualStrings("openai/gpt-4.5-preview", menu.itemAt("gpt5", 1).?.id);
    menu.provider_index = @backingInt(ModelProviderFilter.all);

    try std.testing.expect(menu.moveVisibleItems("gpt5", 1, 3));
    try std.testing.expectEqualStrings("openai/gpt-5", menu.itemAt("gpt5", menu.selected_index).?.id);

    // A revalidated catalog that adds a better match keeps the cursor on the
    // same model even though its row moves down.
    const revalidated = [_]model_catalog.ModelCatalogEntry{
        .{ .id = @constCast("acme/gpt5-pro"), .model_type = @constCast("language") },
    } ++ entries;
    try hydrateMenuSnapshot(alloc, &menu, "gpt5", &revalidated, false, false, .gateway);
    try std.testing.expectEqual(@as(usize, 2), menu.selected_index);
    try std.testing.expectEqualStrings("openai/gpt-5", menu.itemAt("gpt5", menu.selected_index).?.id);
}

test "a model menu move starts from the rows a short terminal draws" {
    const alloc = std.testing.allocator;
    const ids = [_][]const u8{ "acme/m0", "acme/m1", "acme/m2", "acme/m3", "acme/m4", "acme/m5", "acme/m6", "acme/m7", "acme/m8", "acme/m9" };
    var entries: [ids.len]model_catalog.ModelCatalogEntry = undefined;
    for (&entries, ids) |*entry, id| entry.* = .{ .id = @constCast(id), .model_type = @constCast("language") };
    var menu: ModelMenu = .{};
    defer menu.deinit(alloc);
    try hydrateMenuSnapshot(alloc, &menu, "", &entries, false, false, .gateway);
    menu.active = true;
    try std.testing.expectEqual(@as(usize, ids.len), menu.filteredItemCount(""));

    // Opened on the fifth model with six rows, the window starts at 0; three
    // rows draw it from the third. Up stays inside the drawn rows.
    menu.selected_index = 4;
    menu.window_start = 0;
    try std.testing.expect(menu.moveVisibleItems("", -1, 3));
    try std.testing.expectEqual(@as(usize, 3), menu.selected_index);
    try std.testing.expectEqual(@as(usize, 2), menu.window_start);
}

test "a model's own name ranks it above longer ids that contain it" {
    const alloc = std.testing.allocator;
    const entries = [_]model_catalog.ModelCatalogEntry{
        .{ .id = @constCast("openai/gpt-4o-mini"), .model_type = @constCast("language") },
        .{ .id = @constCast("azure/gpt-4o-mini-tts"), .model_type = @constCast("language") },
        .{ .id = @constCast("openai/gpt-4o"), .model_type = @constCast("language") },
        .{ .id = @constCast("standalone"), .model_type = @constCast("language") },
    };
    var menu: ModelMenu = .{};
    defer menu.deinit(alloc);
    try hydrateMenuSnapshot(alloc, &menu, "", &entries, false, false, .gateway);
    menu.active = true;

    menu.resetForQuery();
    try std.testing.expectEqual(@as(usize, 3), menu.filteredItemCount("GPT-4o"));
    try std.testing.expectEqualStrings("openai/gpt-4o", menu.itemAt("GPT-4o", 0).?.id);
    try std.testing.expectEqualStrings("openai/gpt-4o-mini", menu.itemAt("GPT-4o", 1).?.id);
    try std.testing.expectEqualStrings("azure/gpt-4o-mini-tts", menu.itemAt("GPT-4o", 2).?.id);

    menu.resetForQuery();
    try std.testing.expectEqualStrings("standalone", menu.itemAt("stand", 0).?.id);
    try std.testing.expectEqual(@as(?fuzzy_match.Match, .{ .tier = .prefix, .field = 0 }), modelIdMatch("stand", "standalone"));
    try std.testing.expectEqual(@as(?fuzzy_match.Match, .{ .tier = .exact, .field = 1 }), modelIdMatch("gpt-4o", "openai/gpt-4o"));
    try std.testing.expectEqual(@as(?fuzzy_match.Match, .{ .tier = .substring, .field = 0 }), modelIdMatch("ai/gpt", "openai/gpt-4o"));
}

test "model completions rank fuzzy matches below verbatim ones" {
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc, "/v1/models");
    defer runtime.deinit();
    for ([_][]const u8{
        "openai/gpt-4.5-preview",
        "openai/gpt-5",
        "anthropic/claude-opus-4.8",
        "acme/gpt5-lite",
    }) |model| {
        const id = try alloc.dupe(u8, model);
        errdefer alloc.free(id);
        const model_type = try alloc.dupe(u8, "language");
        errdefer alloc.free(model_type);
        try runtime.catalog.append(alloc, .{ .id = id, .model_type = model_type });
    }
    runtime.state = .ready;

    var completions: [4][]const u8 = undefined;
    try std.testing.expectEqual(@as(usize, 3), runtime.modelCompletions("gpt5", &completions));
    try std.testing.expectEqualStrings("acme/gpt5-lite", completions[0]);
    try std.testing.expectEqualStrings("openai/gpt-5", completions[1]);
    try std.testing.expectEqualStrings("openai/gpt-4.5-preview", completions[2]);

    try std.testing.expectEqual(@as(usize, 2), runtime.modelCompletions("gpt5", completions[0..2]));
    try std.testing.expectEqualStrings("openai/gpt-5", completions[1]);

    try std.testing.expectEqual(@as(usize, 1), runtime.modelCompletions("anthropic opus", &completions));
    try std.testing.expectEqualStrings("anthropic/claude-opus-4.8", completions[0]);
    try std.testing.expectEqual(@as(usize, 4), runtime.modelCompletions("", &completions));
    try std.testing.expectEqualStrings("openai/gpt-4.5-preview", completions[0]);
}

test "model menu provider navigation skips absent and redundant filters" {
    const alloc = std.testing.allocator;
    const mixed_entries = [_]model_catalog.ModelCatalogEntry{
        .{ .id = @constCast("openai/gpt-5"), .model_type = @constCast("language") },
        .{ .id = @constCast("xai/grok-4"), .model_type = @constCast("language") },
    };
    var mixed: ModelMenu = .{};
    defer mixed.deinit(alloc);
    try hydrateMenuSnapshot(alloc, &mixed, "", &mixed_entries, false, false, .gateway);
    mixed.active = true;

    try std.testing.expect(mixed.moveProvider(1));
    try std.testing.expectEqual(ModelProviderFilter.openai, mixed.providerFilter());
    try std.testing.expect(mixed.moveProvider(1));
    try std.testing.expectEqual(ModelProviderFilter.xai, mixed.providerFilter());
    try std.testing.expect(mixed.moveProvider(1));
    try std.testing.expectEqual(ModelProviderFilter.all, mixed.providerFilter());

    const codex_entries = [_]model_catalog.ModelCatalogEntry{
        .{ .id = @constCast("gpt-5.6-sol"), .model_type = @constCast("language") },
        .{ .id = @constCast("gpt-5.4-mini"), .model_type = @constCast("language") },
    };
    var codex: ModelMenu = .{};
    defer codex.deinit(alloc);
    try hydrateMenuSnapshot(alloc, &codex, "", &codex_entries, false, false, .gateway);
    codex.active = true;

    try std.testing.expect(!codex.moveProvider(1));
    try std.testing.expectEqual(ModelProviderFilter.all, codex.providerFilter());
}

test "model menu snapshot construction cleans every allocation failure" {
    const backing = testing_allocator.no_resize;
    const entries = [_]model_catalog.ModelCatalogEntry{
        .{ .id = @constCast("openai/gpt-5"), .model_type = @constCast("language") },
        .{ .id = @constCast("anthropic/claude-opus-4.8"), .model_type = @constCast("language") },
    };

    var probe = std.testing.FailingAllocator.init(backing, .{});
    var menu: ModelMenu = .{};
    try hydrateMenuSnapshot(probe.allocator(), &menu, "", &entries, false, false, .gateway);
    menu.deinit(probe.allocator());
    try std.testing.expectEqual(probe.allocated_bytes, probe.freed_bytes);

    for (0..probe.alloc_index) |fail_index| {
        var failing = std.testing.FailingAllocator.init(backing, .{ .fail_index = fail_index });
        var failed_menu: ModelMenu = .{};
        if (hydrateMenuSnapshot(failing.allocator(), &failed_menu, "", &entries, false, false, .gateway)) {
            failed_menu.deinit(failing.allocator());
        } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "model cache completion hydrates an open menu and reports once" {
    var fixture = try test_gateway_client.TestModelCatalogFixture.initPrivate();
    defer fixture.deinit();
    try fixture.start();
    try std.testing.expect(fixture.waitForAcceptStart(5000));

    const models_url = try std.testing.allocator.print(
        "http://127.0.0.1:{d}/v1/models",
        .{fixture.port()},
    );
    defer std.testing.allocator.free(models_url);
    const env = try TestEnv.install(std.testing.allocator, models_url);
    defer env.deinit();

    var runtime = Runtime.init(std.testing.allocator, "/v1/models");
    defer runtime.deinit();
    runtime.startWarmup(test_builtin_gateway.model_catalog_provider, authenticatedCatalogAccess("test-key", "team_123"), .activity);
    try runtime.openMenu();
    try std.testing.expectEqual(ModelMenuLoadState.loading, runtime.menu.load_state);

    var changed = false;
    var remaining_ms: u64 = 5000;
    while (!changed and remaining_ms > 0) : (remaining_ms -= 1) {
        changed = try runtime.pollLoadTransition("");
        if (!changed) io_mod.sleep(std.time.ns_per_ms);
    }
    try std.testing.expect(changed);
    try std.testing.expectEqual(ModelMenuLoadState.ready, runtime.menu.load_state);
    try std.testing.expectEqual(model_catalog.AccessLevel.authenticated, runtime.menu.catalog_state.access_level.?);
    try std.testing.expect(runtime.menu.catalog_state.public_only_reason == null);
    try std.testing.expect(!runtime.menu.catalog_state.private_models_hidden);
    try std.testing.expect(runtime.menu.catalog_state.failure == null);
    try std.testing.expectEqual(@as(usize, 4), runtime.menu.items.items.len);
    try std.testing.expect(!(try runtime.pollLoadTransition("")));

    runtime.reset();
    try std.testing.expect(!runtime.menu.active);
    try std.testing.expectEqual(ModelCacheState.idle, runtime.state);
    if (fixture.failure()) |err| return err;
}

test "provider changes discard public catalog fallback without changing ordinary reset" {
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc, "/v1/models");
    defer runtime.deinit();
    {
        const id = try alloc.dupe(u8, "gateway-model");
        errdefer alloc.free(id);
        const model_type = try alloc.dupe(u8, "language");
        errdefer alloc.free(model_type);
        try runtime.catalog.append(alloc, .{ .id = id, .model_type = model_type });
    }
    runtime.outcome = .{ .loaded = .{
        .access = model_catalog.AccessMetadata.init(.{ .public_only = .no_credential }),
    } };
    runtime.state = .ready;

    runtime.reset();
    try std.testing.expectEqual(@as(usize, 1), runtime.catalog.items.len);
    try std.testing.expect(runtime.outcome.loaded != null);
    runtime.resetForProviderChange();
    try std.testing.expectEqual(@as(usize, 0), runtime.catalog.items.len);
    try std.testing.expect(runtime.outcome.loaded == null);
    try std.testing.expectEqual(ModelCacheState.idle, runtime.state);
}

test "model cache reset replaces ready public catalog with team catalog" {
    var runtime = Runtime.init(std.testing.allocator, "/v1/models");
    defer runtime.deinit();

    {
        var fixture = try test_gateway_client.TestModelCatalogFixture.init();
        defer fixture.deinit();
        try fixture.start();
        try std.testing.expect(fixture.waitForAcceptStart(5000));

        const models_url = try std.testing.allocator.print(
            "http://127.0.0.1:{d}/v1/models",
            .{fixture.port()},
        );
        defer std.testing.allocator.free(models_url);
        const env = try TestEnv.install(std.testing.allocator, models_url);
        defer env.deinit();

        runtime.startWarmup(test_builtin_gateway.model_catalog_provider, .{ .public_only = .no_credential }, .activity);
        try waitForWarmup(&runtime);

        var snapshot = (try runtime.snapshotCachedModelIds(std.testing.allocator)).?;
        defer collections.freeStringList(std.testing.allocator, &snapshot);
        try std.testing.expect(!modelIdListContains(snapshot.items, "private/blue-hornbill"));
        try std.testing.expect(fixture.capturedHeaderValue("authorization") == null);
        try std.testing.expect(fixture.capturedHeaderValue(test_gateway_client.vercel_ai_gateway_team_header) == null);
        if (fixture.failure()) |err| return err;
    }

    runtime.reset();

    {
        var fixture = try test_gateway_client.TestModelCatalogFixture.initPrivate();
        defer fixture.deinit();
        try fixture.start();
        try std.testing.expect(fixture.waitForAcceptStart(5000));

        const models_url = try std.testing.allocator.print(
            "http://127.0.0.1:{d}/v1/models",
            .{fixture.port()},
        );
        defer std.testing.allocator.free(models_url);
        const env = try TestEnv.install(std.testing.allocator, models_url);
        defer env.deinit();

        runtime.startWarmup(test_builtin_gateway.model_catalog_provider, authenticatedCatalogAccess("team-key", "team_123"), .activity);
        try waitForWarmup(&runtime);

        var snapshot = (try runtime.snapshotCachedModelIds(std.testing.allocator)).?;
        defer collections.freeStringList(std.testing.allocator, &snapshot);
        try std.testing.expect(modelIdListContains(snapshot.items, "private/blue-hornbill"));
        try std.testing.expectEqualStrings("team_123", fixture.capturedHeaderValue(test_gateway_client.vercel_ai_gateway_team_header).?);
        if (fixture.failure()) |err| return err;
    }
}

test "model cache request resolution distinguishes readiness miss failure idle and cancellation" {
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc, "/v1/models");
    defer runtime.deinit();

    {
        const id = try alloc.dupe(u8, "provider/new-reasoning-model");
        errdefer alloc.free(id);
        const model_type = try alloc.dupe(u8, "language");
        errdefer alloc.free(model_type);
        var efforts: std.ArrayList(types.ReasoningEffort) = .empty;
        errdefer efforts.deinit(alloc);
        try efforts.append(alloc, types.ReasoningEffort.literal("future-tier"));
        try runtime.catalog.append(alloc, .{
            .id = id,
            .model_type = model_type,
            .has_reasoning = true,
            .reasoning_efforts = efforts,
        });
    }
    runtime.state = .ready;

    var cancel_flag = std.atomic.Value(bool).init(false);
    const ready = try runtime.resolveForRequest("provider/new-reasoning-model", &cancel_flag);
    try std.testing.expect(model_capabilities.reasoningEffortSupported(ready, types.ReasoningEffort.literal("future-tier")));
    try std.testing.expect(!model_capabilities.reasoningEffortSupported(ready, types.ReasoningEffort.literal("max")));

    const missing = try runtime.resolveForRequest("zai/glm-5.2", &cancel_flag);
    try std.testing.expect(!missing.supports_fast_mode);
    try std.testing.expectEqual(@as(usize, 0), missing.reasoning_efforts.len);

    runtime.state = .idle;
    const idle = try runtime.resolveForRequest("zai/glm-5.2", &cancel_flag);
    try std.testing.expect(!idle.supports_fast_mode);
    try std.testing.expectEqual(@as(usize, 0), idle.reasoning_efforts.len);

    runtime.state = .failed;
    const failed = try runtime.resolveForRequest("zai/glm-5.2", &cancel_flag);
    try std.testing.expect(!failed.supports_fast_mode);

    const ReadyTransition = struct {
        fn run(cache: *Runtime) void {
            io_mod.sleep(5 * std.time.ns_per_ms);
            cache.mutex.lockUncancelable(io_mod.getIo());
            cache.state = .ready;
            cache.mutex.unlock(io_mod.getIo());
        }
    };
    runtime.state = .loading;
    const transition_thread = try std.Thread.spawn(.{}, ReadyTransition.run, .{&runtime});
    defer transition_thread.join();
    const warmed = try runtime.resolveForRequest("provider/new-reasoning-model", &cancel_flag);
    try std.testing.expect(model_capabilities.reasoningEffortSupported(warmed, types.ReasoningEffort.literal("future-tier")));

    runtime.state = .loading;
    cancel_flag.store(true, .seq_cst);
    try std.testing.expectError(
        error.Cancelled,
        runtime.resolveForRequest("provider/new-reasoning-model", &cancel_flag),
    );
    runtime.state = .ready;
}

test "a launch effort's catalog wait ends when the catalog is ready, failed, or too slow, or the turn is cancelled" {
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc, "/v1/models");
    defer runtime.deinit();
    var cancel_flag = std.atomic.Value(bool).init(false);

    runtime.state = .ready;
    try std.testing.expect(try runtime.waitForLaunchEffort("test/model", &cancel_flag, launch_effort_catalog_wait_ms));
    // A failed load that is not fetching again ends the wait at once, and the
    // launch effort stands.
    runtime.state = .failed;
    try std.testing.expect(!try runtime.waitForLaunchEffort("test/model", &cancel_flag, launch_effort_catalog_wait_ms));
    // A failed load that fetches again, a load still running, and one not
    // started yet hold the turn only for the bound.
    runtime.fetch_in_flight = true;
    try std.testing.expect(!try runtime.waitForLaunchEffort("test/model", &cancel_flag, 0));
    runtime.fetch_in_flight = false;
    for ([_]ModelCacheState{ .loading, .idle }) |state| {
        runtime.state = state;
        try std.testing.expect(!try runtime.waitForLaunchEffort("test/model", &cancel_flag, 0));
    }
    // The turn's cancel ends a wait the bound has not ended.
    runtime.state = .loading;
    cancel_flag.store(true, .seq_cst);
    try std.testing.expectError(error.Cancelled, runtime.waitForLaunchEffort("test/model", &cancel_flag, launch_effort_catalog_wait_ms));
    runtime.state = .idle;
}

test "a launch effort waits for a catalog whose load is due or runs, and a request's read only for a load that runs" {
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc, "/v1/models");
    defer runtime.deinit();
    const cases = [_]struct { state: ModelCacheState, fetching: bool, source: CatalogSource = .network, launch_effort: bool, request: bool }{
        .{ .state = .idle, .fetching = false, .launch_effort = true, .request = false },
        .{ .state = .loading, .fetching = true, .launch_effort = true, .request = true },
        .{ .state = .failed, .fetching = true, .launch_effort = true, .request = true },
        .{ .state = .failed, .fetching = false, .launch_effort = false, .request = false },
        .{ .state = .ready, .fetching = false, .launch_effort = false, .request = false },
        .{ .state = .ready, .fetching = true, .launch_effort = false, .request = false },
        // A saved copy that does not list the model, while the fetch runs.
        .{ .state = .ready, .fetching = true, .source = .disk_copy, .launch_effort = true, .request = true },
        .{ .state = .ready, .fetching = false, .source = .disk_copy, .launch_effort = false, .request = false },
    };
    for (cases) |case| {
        runtime.state = case.state;
        runtime.fetch_in_flight = case.fetching;
        runtime.catalog_source = case.source;
        try std.testing.expectEqual(case.launch_effort, runtime.launchEffortWaitsLocked("test/model"));
        try std.testing.expectEqual(case.request, runtime.requestWaitsLocked("test/model"));
    }
    runtime.state = .idle;
    runtime.fetch_in_flight = false;
    runtime.catalog_source = .network;
}

test "trace keeps the DNS error and category for a failed Gateway catalog load" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    const alloc = std.testing.allocator;
    const env = try TestEnv.install(alloc, "http://localhost:8080/private-path");
    defer env.deinit();
    var lookup = @import("../../gateway/stuck_lookup_testing.zig").StuckLookups.install();
    defer lookup.deinit();
    lookup.release();

    var runtime = Runtime.init(alloc, "/v1/models");
    defer runtime.deinit();
    const result = model_catalog.fetchWithPublicFallback(test_builtin_gateway.model_catalog_provider, alloc, .{
        .access = authenticatedCatalogAccess("private-key", "team_private"),
        .endpoint = "/v1/models",
    });
    try std.testing.expect(runtime.completeFetch(runtime.fetch_generation, result));

    var events: [1]diagnostics.ModelCatalogEvent = undefined;
    try std.testing.expectEqual(@as(usize, 1), diagnostics.snapshotFailedModelCatalogEvents(&events));
    try std.testing.expectEqualStrings("load", events[0].name());
    try std.testing.expectEqualStrings("outcome=failed category=transport status=0 retryable=false anonymous_fallback=false kept_previous_catalog=false err=UnknownHostName", events[0].detail());
}

test "model cache request resolution records lookup misses for the trace report" {
    const alloc = std.testing.allocator;
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();

    var runtime = Runtime.init(alloc, "/v1/models");
    defer runtime.deinit();
    runtime.state = .ready;

    var cancel_flag = std.atomic.Value(bool).init(false);
    _ = try runtime.resolveForRequest("zai/glm-5.2", &cancel_flag);
    _ = try runtime.resolveForRequest("zai/glm-5.2", &cancel_flag);

    runtime.state = .failed;
    _ = try runtime.resolveForRequest("zai/glm-5.2", &cancel_flag);
    runtime.state = .idle;
    _ = try runtime.resolveForRequest("zai/glm-5.2", &cancel_flag);

    var events: [diagnostics.model_catalog_ring_capacity]diagnostics.ModelCatalogEvent = undefined;
    const count = diagnostics.snapshotModelCatalogEvents(&events);
    try std.testing.expectEqual(@as(usize, 3), count);
    try std.testing.expectEqualStrings("lookup", events[0].name());
    try std.testing.expect(!events[0].failed);
    try std.testing.expectEqualStrings("outcome=missing_entry model=zai/glm-5.2", events[0].detail());
    try std.testing.expect(events[1].failed);
    try std.testing.expect(events[2].failed);
    try std.testing.expectEqualStrings("outcome=cache_failed model=zai/glm-5.2", events[1].detail());
    try std.testing.expectEqualStrings("outcome=cache_unavailable model=zai/glm-5.2", events[2].detail());
}

test "model menu keeps sanitized display name while selecting raw model id" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
    errdefer model_catalog.freeModelCatalog(alloc, &entries);
    try entries.append(alloc, .{
        .id = try alloc.dupe(u8, "gemini-4-hydrogen"),
        .name = try alloc.dupe(u8, "Gemini 4 Hydrogen"),
        .model_type = try alloc.dupe(u8, "language"),
    });
    try entries.append(alloc, .{
        .id = try alloc.dupe(u8, "gemini-3.5-flash-lite"),
        .name = try alloc.dupe(u8, "Gemini\x1b[31m 3.5 Flash-Lite"),
        .model_type = try alloc.dupe(u8, "language"),
    });

    var runtime = Runtime.init(alloc, "/v1/models");
    defer runtime.deinit();
    runtime.adoptOwnedCatalog(credentials.catalogAccessForCredential(.gemini_api_key, "AIza-key", null), &entries, true, .google);
    try runtime.openMenu();

    try std.testing.expect(runtime.menu.shows_display_names);
    try std.testing.expectEqual(@as(usize, 2), runtime.menu.filteredItemCount(""));
    try std.testing.expectEqualStrings("Gemini 4 Hydrogen", runtime.menu.itemAt("", 0).?.displayName(true));
    try std.testing.expect(std.mem.findScalar(u8, runtime.menu.itemAt("", 1).?.displayName(true), '\x1b') == null);

    runtime.menu.resetForQuery();
    try std.testing.expectEqual(@as(usize, 1), runtime.menu.filteredItemCount("Hydrogen"));
    const selected = (try runtime.menu.selectedModelAlloc(alloc, "Hydrogen")).?;
    defer alloc.free(selected);
    try std.testing.expectEqualStrings("gemini-4-hydrogen", selected);
}

test "model menu shows no Ultrafast badge for a catalog entry adopted under a non-Gateway provider" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
    errdefer model_catalog.freeModelCatalog(alloc, &entries);
    try entries.append(alloc, .{
        .id = try alloc.dupe(u8, "openai/gpt-6-astra"),
        .model_type = try alloc.dupe(u8, "language"),
        .supports_ultrafast_mode = true,
    });

    var runtime = Runtime.init(alloc, "/v1/models");
    defer runtime.deinit();
    runtime.adoptOwnedCatalog(credentials.catalogAccessForCredential(.gemini_api_key, "AIza-key", null), &entries, false, .google);
    try runtime.openMenu();

    try std.testing.expectEqual(@as(usize, 1), runtime.menu.filteredItemCount(""));
    try std.testing.expect(!runtime.menu.itemAt("", 0).?.capabilities.supports_ultrafast_mode);
}

test "model menu hides catalog display names and searches only ids when shows_display_names is false" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
    errdefer model_catalog.freeModelCatalog(alloc, &entries);
    try entries.append(alloc, .{
        .id = try alloc.dupe(u8, "openai/gpt-6-astra"),
        .name = try alloc.dupe(u8, "Astra Flagship"),
        .model_type = try alloc.dupe(u8, "language"),
    });

    var runtime = Runtime.init(alloc, "/v1/models");
    defer runtime.deinit();
    runtime.adoptOwnedCatalog(credentials.catalogAccessForCredential(.ai_gateway_api_key, "gw-key", null), &entries, false, .gateway);
    try runtime.openMenu();

    try std.testing.expect(!runtime.menu.shows_display_names);
    try std.testing.expectEqualStrings("openai/gpt-6-astra", runtime.menu.itemAt("", 0).?.displayName(false));

    runtime.menu.resetForQuery();
    try std.testing.expectEqual(@as(usize, 0), runtime.menu.filteredItemCount("Flagship"));

    runtime.menu.resetForQuery();
    try std.testing.expectEqual(@as(usize, 1), runtime.menu.filteredItemCount("gpt-6"));
}

test "model cache defers helper-backed warmup until first frame and runs non-helper warmups immediately" {
    const alloc = std.testing.allocator;
    const access: credentials.CatalogAccess = .{ .public_only = .no_credential };

    // A provider that starts a helper waits for noteFirstFramePainted, then runs once.
    {
        var runtime = Runtime.init(alloc, "/v1/models");
        defer runtime.deinit();
        var source = AuthChangeCatalog{ .model_id = "helper/m1" };
        var provider = source.provider();
        provider.fetch_starts_helper = true;

        runtime.startWarmupWithSharedSignIn(provider, access, .activity, null);
        try std.testing.expectEqual(@as(usize, 0), source.calls);
        try std.testing.expectEqual(@as(?LoadTrigger, .activity), runtime.noteFirstFramePainted());
        try std.testing.expectEqual(@as(?LoadTrigger, null), runtime.noteFirstFramePainted());

        runtime.startWarmupWithSharedSignIn(provider, access, .activity, null);
        try waitForWarmup(&runtime);
        try std.testing.expectEqual(@as(usize, 1), source.calls);
    }

    // A provider without fetch_starts_helper starts warming up before the first frame.
    {
        var runtime = Runtime.init(alloc, "/v1/models");
        defer runtime.deinit();
        var source = AuthChangeCatalog{ .model_id = "plain/m1" };
        runtime.startWarmupWithSharedSignIn(source.provider(), access, .activity, null);
        try waitForWarmup(&runtime);
        try std.testing.expectEqual(@as(usize, 1), source.calls);
        try std.testing.expectEqual(@as(?LoadTrigger, null), runtime.noteFirstFramePainted());
    }
}

test "modelMenuScanTop and modelMenuCollectWindow match modelMenuRanking across filters and queries" {
    const alloc = std.testing.allocator;
    const providers = [_][]const u8{ "anthropic", "openai", "xai", "zai", "other" };
    const words = [_][]const u8{ "alpha", "bravo", "delta", "echo" };
    var items: std.ArrayList(ModelMenuItem) = .empty;
    defer {
        for (items.items) |item| item.deinit(alloc);
        items.deinit(alloc);
    }
    for (0..90) |i| {
        const provider = providers[i % providers.len];
        try items.append(alloc, .{
            .id = try alloc.print("{s}/model-{d:0>3}-{s}", .{ provider, i, words[i % words.len] }),
            .name = try alloc.print("Name {d:0>3} {s}", .{ i, words[i % words.len] }),
            .provider = provider,
            .capabilities = .{},
        });
    }

    const mask = modelProviderAvailableMask(items.items);
    for (0..model_provider_filter_count) |idx| {
        const filter: ModelProviderFilter = @fromBackingInt(@intCast(idx));
        try std.testing.expectEqual(modelProviderFilterAvailable(items.items, filter), mask[idx]);
    }

    for ([_]ModelProviderFilter{ .all, .anthropic, .openai, .others }) |filter| {
        for ([_][]const u8{ "", "   \t ", "model", "042", "delta", "Name 01", "none" }) |query| {
            for ([_]bool{ false, true }) |shows_names| {
                const ranking = modelMenuRanking(items.items, filter, query, shows_names);
                const expected_count = ranking.count();
                try std.testing.expectEqual(expected_count, modelMenuFilteredItemCount(items.items, filter, query, shows_names));

                const scan = modelMenuScanTop(12, items.items, filter, query, shows_names);
                try std.testing.expectEqual(expected_count, scan.total);
                try std.testing.expectEqual(@min(expected_count, 12), scan.len);

                var out: [12]usize = undefined;
                var start: usize = 0;
                while (start <= expected_count + 1) : (start += 5) {
                    const got = modelMenuCollectWindow(12, items.items, filter, query, shows_names, &scan, start, &out);
                    try std.testing.expectEqual(@min(out.len, expected_count -| start), got);
                    for (out[0..got], 0..) |pos, offset| {
                        const expected_pos = ranking.at(start + offset).?;
                        try std.testing.expectEqual(expected_pos, pos);
                        try std.testing.expectEqual(&items.items[expected_pos], modelMenuItemAt(items.items, filter, query, shows_names, start + offset).?);
                    }
                }
                if (expected_count > 0) {
                    const first = modelMenuItemAt(items.items, filter, query, shows_names, 0).?;
                    try std.testing.expectEqual(@as(?usize, 0), modelMenuDisplayIndex(items.items, filter, query, shows_names, first.id));
                }
            }
        }
    }
}
