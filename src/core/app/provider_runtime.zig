const std = @import("std");
const agents = @import("../agents/agents.zig");
const session_codec = @import("../session/session_codec.zig");
const builtin = @import("builtin");
const model_provider = @import("../config/model_provider.zig");
const http_pool = @import("../shared/http_pool.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");

const Allocator = std.mem.Allocator;
var trace_gen: std.atomic.Value(u32) = .init(0);

pub const Runtime = struct {
    const Self = @This();

    alloc: Allocator,
    mutex: std.Io.Mutex = .init, // Copy by value only while unlocked and unshared (before worker threads start); main thread is sole writer.
    active_provider: model_provider.ProviderId = .gateway,
    model: std.ArrayList(u8) = .empty,
    definitions: @import("../config/configured_provider.zig").Registry = .{},
    model_requests_blocked: bool = false,
    /// Counts the person's provider choices, so work a choice started can
    /// tell when a later one replaced it. A change fx makes on its own, such
    /// as Token Pass's start model, is no choice.
    choice_generation: u64 = 0,
    /// Process-long paired HTTP pools for gateway traffic (`foreground` and
    /// `side_call`). Heap-allocated so the pointer stays stable when this
    /// Runtime is copied by value; null when allocation failed (requests then
    /// dial per attempt, as before).
    gateway_http_pool: ?*http_pool.PoolPair = null,

    pub fn init(alloc: Allocator) Self {
        return .{ .alloc = alloc };
    }

    /// Creates the gateway pool pair once. Safe to call repeatedly. Allocation
    /// failure leaves the pools absent rather than failing the caller.
    pub fn ensureGatewayHttpPool(self: *Self) void {
        if (self.gateway_http_pool != null) return;
        const pool = self.alloc.create(http_pool.PoolPair) catch return;
        pool.init(self.alloc);
        self.gateway_http_pool = pool;
    }

    pub fn deinit(self: *Self) void {
        if (self.gateway_http_pool) |pool| {
            if (pool.deinit() == .destroyed) self.alloc.destroy(pool);
        }
        self.model.deinit(self.alloc);
        self.definitions.deinit(self.alloc);
        self.* = undefined;
    }

    /// The returned model slice is borrowed until the next mutation or deinit.
    pub fn selection(self: *const Self) model_provider.ProviderSelection {
        return .{
            .provider = self.active_provider,
            .model = self.model.items,
        };
    }

    pub fn replaceModel(self: *Self, value: []const u8) !void {
        var owned = try self.alloc.dupe(u8, value);
        self.adoptOwned(self.active_provider, &owned);
    }

    pub fn replaceSelection(
        self: *Self,
        target_provider: model_provider.ProviderId,
        model_value: []const u8,
    ) !void {
        const bound = try target_provider.bind(self.definitions);
        var owned = try self.alloc.dupe(u8, model_value);
        self.adoptOwned(bound, &owned);
    }

    /// Transfers `owned_model` into the runtime. All fallible preparation must
    /// finish before this no-fail publication boundary.
    pub fn adoptOwned(
        self: *Self,
        target_provider: model_provider.ProviderId,
        owned_model: *[]u8,
    ) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        const old = self.model.allocatedSlice();
        self.model = .fromOwnedSlice(owned_model.*);
        owned_model.* = &.{};
        self.active_provider = target_provider;
        self.mutex.unlock(io_mod.getIo());
        self.alloc.free(old);
        tracePublish(.app, true, old.len > 0);
    }

    /// A provider choice counts even when it leaves the selection as it was,
    /// such as one fx refuses or a pick of the provider already in use.
    pub fn noteChoice(self: *Self) void {
        self.choice_generation +%= 1;
    }
};

pub fn supported(comptime App: type) bool {
    return @hasField(App, "provider_selection") or
        (builtin.is_test and @hasField(App, "selected_model"));
}

/// The model of the agent on screen, for main-loop screen code.
pub fn model(app: anytype) []const u8 {
    return modelOf(app, screenAgentIfTracked(app));
}

/// `agent`'s model: a subagent's own choice, else the app's selection.
pub fn modelOf(app: anytype, agent: anytype) []const u8 {
    const App = @TypeOf(app.*);
    if (subagentPreferences(app, agent)) |preferences| return preferences.model;
    if (comptime @hasField(App, "provider_selection")) {
        return app.provider_selection.selection().model;
    }
    if (comptime builtin.is_test and @hasField(App, "selected_model")) {
        return app.selected_model.items;
    }
    @compileError("app must own provider_selection");
}

/// Whether `agent` runs the model `--model`, `--provider`, or `FX_MODEL`
/// chose for this run, not one picked since with `/model`.
pub fn runsProcessModel(app: anytype, agent: anytype) bool {
    const App = @TypeOf(app.*);
    if (comptime !agents.hasAgentField(App, "session_persistence")) return false;
    if (comptime !@hasField(@FieldType(@FieldType(App, "main_agent"), "session_persistence"), "process_model_override")) return false;
    const override = agent.session_persistence.process_model_override orelse return false;
    return std.mem.eql(u8, modelOf(app, agent), override);
}

/// Whether `App` runs subagents whose model choice is their own.
fn tracksSubagentPreferences(comptime App: type) bool {
    if (!@hasField(App, "main_agent") or !@hasField(App, "screen_owner")) return false;
    const Agent = @FieldType(App, "main_agent");
    if (!@hasField(Agent, "session_persistence")) return false;
    return @hasField(@FieldType(Agent, "session_persistence"), "session_preferences");
}

/// The agent on screen when `app` runs subagents with their own model
/// choices, else nothing to ask about.
fn screenAgentIfTracked(app: anytype) if (tracksSubagentPreferences(@TypeOf(app.*))) @TypeOf(&app.main_agent) else void {
    if (comptime !tracksSubagentPreferences(@TypeOf(app.*))) return {};
    return agents.screenAgentOf(app);
}

/// A subagent's own model choice, kept in its own session's preferences:
/// set when `agent` is a subagent with its session attached. Main's
/// is the app's selection.
fn subagentPreferences(app: anytype, agent: anytype) ?*const session_codec.DurableSessionPreferences {
    if (comptime !tracksSubagentPreferences(@TypeOf(app.*))) return null;
    if (agent == &app.main_agent) return null;
    if (agent.session_persistence.session_preferences) |*preferences| return preferences;
    return null;
}

/// The provider of the agent on screen, for main-loop screen code.
pub fn provider(app: anytype) model_provider.ProviderId {
    return providerOf(app, screenAgentIfTracked(app));
}

/// `agent`'s provider: a subagent's own choice, else the app's.
pub fn providerOf(app: anytype, agent: anytype) model_provider.ProviderId {
    const App = @TypeOf(app.*);
    if (subagentPreferences(app, agent)) |preferences| return preferences.provider;
    if (comptime @hasField(App, "provider_selection")) {
        return app.provider_selection.selection().provider;
    }
    if (comptime builtin.is_test and @hasField(App, "selected_provider")) {
        return app.selected_provider;
    }
    if (comptime builtin.is_test and @hasField(App, "selected_model")) {
        return .gateway;
    }
    @compileError("app must own provider_selection");
}

fn selectionMutex(app: anytype) ?*std.Io.Mutex {
    return if (comptime @typeInfo(@TypeOf(app)) == .pointer and @hasField(@TypeOf(app.*), "provider_selection") and @hasField(@FieldType(@TypeOf(app.*), "provider_selection"), "mutex")) &app.provider_selection.mutex else null;
}
pub fn providerCopy(app: anytype, agent: anytype) model_provider.ProviderId {
    if (selectionMutex(app)) |mu| mu.lockUncancelable(io_mod.getIo());
    const p = providerOf(app, agent);
    if (selectionMutex(app)) |mu| mu.unlock(io_mod.getIo());
    debug_trace.eventf("provider", "selection.snapshot", .{}, "v=1 source=live locked={} owned=true reads=1", .{selectionMutex(app) != null});
    return p;
}
/// Copies `agent`'s provider and model under the selection lock; `alloc` owns `model`.
pub fn selectionCopy(app: anytype, agent: anytype, alloc: Allocator) Allocator.Error!model_provider.ProviderSelection {
    if (selectionMutex(app)) |mu| mu.lockUncancelable(io_mod.getIo());
    const res: Allocator.Error!model_provider.ProviderSelection = if (alloc.dupe(u8, modelOf(app, agent))) |model_copy| .{ .provider = providerOf(app, agent), .model = model_copy } else |err| err;
    if (selectionMutex(app)) |mu| mu.unlock(io_mod.getIo());
    const copy = try res;
    debug_trace.eventf("provider", "selection.snapshot", .{}, "v=1 source=live locked={} owned=true reads=1", .{selectionMutex(app) != null});
    return copy;
}
pub fn publishPreferences(app: anytype, alloc: Allocator, slot: *?session_codec.DurableSessionPreferences, next: session_codec.DurableSessionPreferences) void {
    if (selectionMutex(app)) |mu| mu.lockUncancelable(io_mod.getIo());
    const prev = slot.*;
    slot.* = next;
    if (selectionMutex(app)) |mu| mu.unlock(io_mod.getIo());
    const old: []const u8 = if (prev) |p| if (p.model.len > 0 and p.model.ptr != next.model.ptr) p.model else &.{} else &.{};
    alloc.free(old);
    if (comptime @typeInfo(@TypeOf(app)) == .pointer) if (if (prev) |p| p.model.ptr != next.model.ptr or p.model.len != next.model.len or !p.provider.same_authority(next.provider) else true) tracePublish(.preferences, selectionMutex(app) != null, old.len > 0);
}
pub fn replacePreferencesModel(app: anytype, slot: *?session_codec.DurableSessionPreferences, next_provider: ?model_provider.ProviderId, value: []const u8) !void {
    var next = slot.* orelse return;
    next.model = try app.alloc.dupe(u8, value);
    if (next_provider) |p| next.provider = p;
    publishPreferences(app, app.alloc, slot, next);
}
noinline fn tracePublish(target: enum { app, preferences }, synced: bool, freed: bool) void {
    if (!debug_trace.isScopeEnabled("provider")) return;
    const gen = trace_gen.fetchAdd(1, .monotonic) +% 1;
    debug_trace.eventf("provider", "selection.swap", .{}, "v=1 target={t} gen={d} synced={} atomic=true", .{ target, gen, synced });
    if (freed) debug_trace.eventf("provider", "selection.free", .{}, "v=1 target={t} gen={d} synced={} after_swap=true", .{ target, gen, synced });
}

/// `agent`'s model: its own session's preference when it keeps one, else the
/// app's selection. A view changes a waiting subagent's model with this, so
/// the choice never reaches the agent on screen (`RULES A7`). An agent that keeps
/// its own choice but has none yet changes nothing.
pub fn replaceModelFor(app: anytype, agent: anytype, value: []const u8) !void {
    const App = @TypeOf(app.*);
    if (comptime tracksSubagentPreferences(App) and @hasField(App, "main_agent")) {
        if (agent != &app.main_agent) return replacePreferencesModel(app, &agent.session_persistence.session_preferences, null, value);
    }
    return replaceAppModel(app, value);
}

pub fn replaceSelectionFor(
    app: anytype,
    agent: anytype,
    selected_provider: model_provider.ProviderId,
    value: []const u8,
) !void {
    const App = @TypeOf(app.*);
    if (comptime tracksSubagentPreferences(App) and @hasField(App, "main_agent")) {
        if (agent != &app.main_agent) return replacePreferencesModel(app, &agent.session_persistence.session_preferences, selected_provider, value);
    }
    return replaceAppSelection(app, selected_provider, value);
}

pub fn replaceModel(app: anytype, value: []const u8) !void {
    if (comptime tracksSubagentPreferences(@TypeOf(app.*))) if (screenAgentIfTracked(app) != &app.main_agent and screenAgentIfTracked(app).session_persistence.session_preferences != null) return replacePreferencesModel(app, &screenAgentIfTracked(app).session_persistence.session_preferences, null, value);
    return replaceAppModel(app, value);
}

/// The app's own model: the main chat's selection, which every agent without
/// its own choice runs. It changes no agent on screen.
fn replaceAppModel(app: anytype, value: []const u8) !void {
    const App = @TypeOf(app.*);
    if (comptime @hasField(App, "provider_selection")) {
        return app.provider_selection.replaceModel(value);
    }
    if (comptime builtin.is_test and @hasField(App, "selected_model")) {
        const stable = try app.alloc.dupe(u8, value);
        defer app.alloc.free(stable);
        try app.selected_model.ensureTotalCapacity(app.alloc, stable.len);
        app.selected_model.clearRetainingCapacity();
        app.selected_model.appendSliceAssumeCapacity(stable);
        return;
    }
    @compileError("app must own provider_selection");
}

pub fn replaceSelection(
    app: anytype,
    selected_provider: model_provider.ProviderId,
    value: []const u8,
) !void {
    if (comptime tracksSubagentPreferences(@TypeOf(app.*))) if (screenAgentIfTracked(app) != &app.main_agent and screenAgentIfTracked(app).session_persistence.session_preferences != null) return replacePreferencesModel(app, &screenAgentIfTracked(app).session_persistence.session_preferences, selected_provider, value);
    return replaceAppSelection(app, selected_provider, value);
}

/// The app's own selection: the main chat's model and provider. It changes
/// no agent on screen.
fn replaceAppSelection(
    app: anytype,
    selected_provider: model_provider.ProviderId,
    value: []const u8,
) !void {
    const App = @TypeOf(app.*);
    if (comptime @hasField(App, "provider_selection")) {
        return app.provider_selection.replaceSelection(selected_provider, value);
    }
    if (comptime builtin.is_test and @hasField(App, "selected_model")) {
        if (@hasField(App, "selected_provider")) app.selected_provider = selected_provider;
        return replaceAppModel(app, value);
    }
    @compileError("app must own provider_selection");
}

test "runsProcessModel holds only while the agent runs the run's model" {
    const alloc = std.testing.allocator;
    const TestAgent = struct {
        session_persistence: struct { process_model_override: ?[]u8 = null } = .{},
    };
    const TestApp = struct {
        main_agent: TestAgent = .{},
        selected_model: std.ArrayList(u8) = .empty,
    };
    var app = TestApp{};
    defer app.selected_model.deinit(alloc);
    try app.selected_model.appendSlice(alloc, "run/model");
    try std.testing.expect(!runsProcessModel(&app, &app.main_agent));

    var override = "run/model".*;
    app.main_agent.session_persistence.process_model_override = &override;
    try std.testing.expect(runsProcessModel(&app, &app.main_agent));

    // A model picked since with /model is the user's own.
    app.selected_model.clearRetainingCapacity();
    try app.selected_model.appendSlice(alloc, "chosen/model");
    try std.testing.expect(!runsProcessModel(&app, &app.main_agent));
}

test "provider runtime adopts an owned selection without a fallible publication" {
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();

    var gateway_model = try alloc.dupe(u8, "gateway/model");
    runtime.adoptOwned(.gateway, &gateway_model);
    try std.testing.expectEqual(@as(usize, 0), gateway_model.len);
    try std.testing.expectEqual(model_provider.ProviderId.gateway, runtime.selection().provider);
    try std.testing.expectEqualStrings("gateway/model", runtime.selection().model);

    var codex_model = try alloc.dupe(u8, "gpt-model");
    runtime.adoptOwned(.codex, &codex_model);
    try std.testing.expectEqual(@as(usize, 0), codex_model.len);
    try std.testing.expectEqual(model_provider.ProviderId.codex, runtime.selection().provider);
    try std.testing.expectEqualStrings("gpt-model", runtime.selection().model);
}

/// A model selection per agent: the app's for the agent on screen, and the
/// agent's own preferences for a subagent.
const ModelForTestApp = struct {
    alloc: std.mem.Allocator,
    main_agent: agents.Agent = .{},
    screen_owner: ?*agents.Agent = null,
    selected_model: std.ArrayList(u8) = .empty,
    selected_provider: model_provider.ProviderId = .gateway,
};

fn testPreferences(alloc: std.mem.Allocator, model_id: []const u8) !session_codec.DurableSessionPreferences {
    return .{
        .provider = .gateway,
        .model = try alloc.dupe(u8, model_id),
        .effort = .auto,
        .fast_mode = false,
    };
}

test "wait card: a model change for a subagent keeps to that subagent" {
    const alloc = std.testing.allocator;
    var app = ModelForTestApp{ .alloc = alloc };
    defer app.selected_model.deinit(alloc);
    try app.selected_model.appendSlice(alloc, "main/model");
    var child: agents.Agent = .{};
    child.session_persistence.session_preferences = try testPreferences(alloc, "child/model");
    defer alloc.free(child.session_persistence.session_preferences.?.model);

    // The child's own choice moves; the screen's does not.
    try replaceModelFor(&app, &child, "child/next");
    try std.testing.expectEqualStrings("child/next", child.session_persistence.session_preferences.?.model);
    try std.testing.expectEqualStrings("main/model", app.selected_model.items);
    try replaceSelectionFor(&app, &child, .grok, "child/other");
    try std.testing.expectEqualStrings("child/other", child.session_persistence.session_preferences.?.model);
    try std.testing.expect(child.session_persistence.session_preferences.?.provider.eql(.grok));
    try std.testing.expectEqualStrings("main/model", app.selected_model.items);
    try std.testing.expect(app.selected_provider.eql(.gateway));

    // The agent on screen keeps the app's selection.
    try replaceModelFor(&app, &app.main_agent, "main/next");
    try std.testing.expectEqualStrings("main/next", app.selected_model.items);
}

test "wait card: a change for the first instance never reaches the subagent on screen" {
    const alloc = std.testing.allocator;
    var app = ModelForTestApp{ .alloc = alloc };
    defer app.selected_model.deinit(alloc);
    try app.selected_model.appendSlice(alloc, "main/model");
    var shown: agents.Agent = .{};
    shown.session_persistence.session_preferences = try testPreferences(alloc, "shown/model");
    defer alloc.free(shown.session_persistence.session_preferences.?.model);
    app.screen_owner = &shown;

    // The first instance's choice moves; the subagent on screen keeps its own.
    try replaceModelFor(&app, &app.main_agent, "main/next");
    try replaceSelectionFor(&app, &app.main_agent, .grok, "main/other");
    try std.testing.expectEqualStrings("main/other", app.selected_model.items);
    try std.testing.expect(app.selected_provider.eql(.grok));
    try std.testing.expectEqualStrings("shown/model", shown.session_persistence.session_preferences.?.model);
    try std.testing.expect(shown.session_persistence.session_preferences.?.provider.eql(.gateway));
}

test "ensureGatewayHttpPool allocates one PoolPair once and frees it on deinit" {
    var runtime = Runtime.init(std.testing.allocator);
    defer runtime.deinit();
    try std.testing.expect(runtime.gateway_http_pool == null);
    runtime.ensureGatewayHttpPool();
    const first = runtime.gateway_http_pool orelse return error.TestExpectedPoolPair;
    try std.testing.expectEqual(@as(usize, 0), first.foreground.freeConnectionCount());
    try std.testing.expectEqual(@as(usize, 0), first.side_call.freeConnectionCount());
    runtime.ensureGatewayHttpPool();
    try std.testing.expectEqual(first, runtime.gateway_http_pool.?);
}

pub const TestLockAllocator = if (builtin.is_test) struct {
    s: struct { child: Allocator, mutex: *std.Io.Mutex, live_ptr: ?*const [*]u8 = null, alloc_locked: bool = false, free_unlocked: bool = false },
    c: struct { a: usize = 0, f: usize = 0, au: usize = 0, fl: usize = 0, lv: usize = 0 } = .{},
    pub fn allocator(self: *@This()) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = a, .resize = Allocator.noResize, .remap = Allocator.noRemap, .free = f } };
    }
    fn note(self: *@This(), on: bool, len: usize, want_lock: bool, ptr: ?[*]u8) void {
        if (!on or len == 0) return;
        const u = self.s.mutex.tryLock();
        if (u) self.s.mutex.unlock(io_mod.getIo());
        self.c = .{ .a = self.c.a + @intFromBool(want_lock), .f = self.c.f + @intFromBool(!want_lock), .au = self.c.au + @intFromBool(want_lock and u), .fl = self.c.fl + @intFromBool(!want_lock and !u), .lv = self.c.lv + @intFromBool(ptr != null and self.s.live_ptr != null and self.s.live_ptr.?.* == ptr.?) };
    }
    fn a(ctx: *anyopaque, n: usize, al: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.note(self.s.alloc_locked, n, true, null);
        return self.s.child.rawAlloc(n, al, ra);
    }
    fn f(ctx: *anyopaque, b: []u8, al: std.mem.Alignment, ra: usize) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.note(self.s.free_unlocked, b.len, false, b.ptr);
        self.s.child.rawFree(b, al, ra);
    }
} else void;
pub const TestProviderTrace = if (builtin.is_test) struct {
    s: struct { tmp: std.testing.TmpDir, path: []u8 },
    pub fn start(alloc: Allocator) !@This() {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(dir);
        const path = try std.Io.Dir.path.join(alloc, &.{ dir, "p.log" });
        errdefer alloc.free(path);
        debug_trace.resetForTest();
        try debug_trace.configureForTestWithScopes(alloc, path, "provider");
        return .{ .s = .{ .tmp = tmp, .path = path } };
    }
    pub fn finish(self: *const @This(), alloc: Allocator, max_bytes: usize) ![]u8 {
        debug_trace.shutdown();
        var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), self.s.path, .{});
        defer file.close(io_mod.getIo());
        return io_mod.readFileToEnd(alloc, &file, max_bytes);
    }
    pub fn deinit(self: *@This(), alloc: Allocator) void {
        debug_trace.resetForTest();
        alloc.free(self.s.path);
        self.s.tmp.cleanup();
    }
} else void;
const SyncTestApp = struct { alloc: Allocator, main_agent: agents.Agent = .{}, screen_owner: ?*agents.Agent = null, provider_selection: Runtime };
pub fn expectTestSelectionTrace(alloc: Allocator, log: []const u8, want_swaps: usize, want_frees: usize, min_snaps: usize, forbid: []const []const u8) !void {
    if (comptime !builtin.is_test) @compileError("test only");
    const find = std.mem.find;
    for (forbid) |needle| try std.testing.expect(find(u8, log, needle) == null);
    var seen: std.AutoHashMapUnmanaged(u128, void) = .empty;
    defer seen.deinit(alloc);
    var st: struct { n: [3]usize = .{ 0, 0, 0 }, it: std.mem.SplitIterator(u8, .scalar) } = .{ .it = std.mem.splitScalar(u8, log, '\n') };
    while (st.it.next()) |line| {
        if (find(u8, line, "[provider] event=selection.") == null) continue;
        const is_swap = find(u8, line, "[provider] event=selection.swap v=1 ") != null;
        if (is_swap or find(u8, line, "[provider] event=selection.free v=1 ") != null) {
            const gp = (find(u8, line, " gen=") orelse return error.TestExpectedTraceField) + 5;
            const key = (@as(u128, @intFromBool(find(u8, line, " target=app ") != null)) << 64) | try std.fmt.parseInt(u64, line[gp .. gp + (std.mem.findScalar(u8, line[gp..], ' ') orelse return error.TestExpectedTraceField)], 10);
            try std.testing.expect((find(u8, line, " target=app ") != null or find(u8, line, " target=preferences ") != null) and if (is_swap) std.mem.endsWith(u8, line, " synced=true atomic=true") and (try seen.fetchPut(alloc, key, {})) == null else std.mem.endsWith(u8, line, " synced=true after_swap=true") and seen.remove(key));
            st.n[@intFromBool(!is_swap)] += 1;
        } else if (std.mem.endsWith(u8, line, "[provider] event=selection.snapshot v=1 source=live locked=true owned=true reads=1")) st.n[2] += 1 else return error.TestUnexpectedResult;
    }
    try std.testing.expect(st.n[0] == want_swaps and st.n[1] == want_frees and st.n[2] >= min_snaps);
}
pub fn expectMutexBlocks(mutex: *std.Io.Mutex, comptime run_fn: anytype, args: anytype) !void {
    if (comptime !builtin.is_test) @compileError("test only");
    const ev = @import("../shared/testing_event.zig");
    var st: struct { s: std.Io.Event = .unset, d: std.Io.Event = .unset, u: bool = false, th: @import("../shared/testing_threads.zig").Starter = .{} } = .{};
    const W = struct {
        fn run(p: @TypeOf(&st), a: @TypeOf(args)) void {
            p.s.set(io_mod.getIo());
            const R = @TypeOf(@call(.auto, run_fn, a));
            if (comptime @typeInfo(R) == .error_union) _ = @as(?@typeInfo(R).error_union.payload, @call(.auto, run_fn, a) catch null) else if (comptime R == void) @call(.auto, run_fn, a) else _ = @call(.auto, run_fn, a);
            p.d.set(io_mod.getIo());
        }
    };
    mutex.lockUncancelable(io_mod.getIo());
    const t = st.th.spawn(W.run, .{ &st, args }) catch |err| {
        mutex.unlock(io_mod.getIo());
        return err;
    };
    defer t.join();
    defer if (!st.u) mutex.unlock(io_mod.getIo());
    try std.testing.expect(ev.setInTime(&st.s));
    const early = ev.setWithin(&st.d, 10);
    mutex.unlock(io_mod.getIo());
    st.u = true;
    try std.testing.expect(!early and ev.setInTime(&st.d));
}
fn expectAllProbes(app: *SyncTestApp, child: *agents.Agent) !void {
    var st: struct { ar: std.heap.ArenaAllocator, b: []u8 } = .{ .ar = .init(app.alloc), .b = try app.alloc.dupe(u8, "probe/next") };
    defer st.ar.deinit();
    defer if (st.b.len > 0) app.alloc.free(st.b);
    try expectMutexBlocks(&app.provider_selection.mutex, Runtime.adoptOwned, .{ &app.provider_selection, model_provider.ProviderId.google, &st.b });
    try expectMutexBlocks(&app.provider_selection.mutex, selectionCopy, .{ app, &app.main_agent, st.ar.allocator() });
    try expectMutexBlocks(&app.provider_selection.mutex, providerCopy, .{ app, &app.main_agent });
    try expectMutexBlocks(&app.provider_selection.mutex, replaceModelFor, .{ app, child, @as([]const u8, "probe/child") });
}
fn finishTraceCheck(trace: *const TestProviderTrace, alloc: Allocator, max: usize, sw: usize, fr: usize, sn: usize, forbid: []const []const u8) !void {
    const log = try trace.finish(alloc, max);
    defer alloc.free(log);
    try expectTestSelectionTrace(alloc, log, sw, fr, sn, forbid);
}
test "provider selection sync: replaces after swap and unlock and snapshots own copies" {
    const base = std.testing.allocator;
    var s: struct { app: SyncTestApp, child: agents.Agent = .{}, trace: TestProviderTrace } = .{ .app = .{ .alloc = base, .provider_selection = .init(base) }, .trace = try .start(base) };
    defer s.app.provider_selection.deinit();
    defer s.trace.deinit(base);
    try replaceSelectionFor(&s.app, &s.app.main_agent, .gateway, "gw/init");
    s.child.session_persistence.session_preferences = try testPreferences(base, "gw/child");
    defer base.free(s.child.session_persistence.session_preferences.?.model);
    var chk: TestLockAllocator = .{ .s = .{ .child = base, .mutex = &s.app.provider_selection.mutex, .alloc_locked = true } };
    var a: [2]std.heap.ArenaAllocator = .{ .init(chk.allocator()), .init(chk.allocator()) };
    defer for (&a) |*x| x.deinit();
    const rs = try selectionCopy(&s.app, &s.app.main_agent, a[0].allocator());
    const cs = try selectionCopy(&s.app, &s.child, a[1].allocator());
    try std.testing.expect(rs.model.ptr != s.app.provider_selection.model.items.ptr and cs.model.ptr != s.child.session_persistence.session_preferences.?.model.ptr and chk.c.a >= 2 and chk.c.au == 0);
    chk = .{ .s = .{ .child = base, .mutex = &s.app.provider_selection.mutex, .live_ptr = &s.app.provider_selection.model.items.ptr, .free_unlocked = true } };
    s.app.provider_selection.alloc = chk.allocator();
    defer s.app.provider_selection.alloc = base;
    try replaceModelFor(&s.app, &s.app.main_agent, "gw/root-replacement-longer");
    try replaceSelectionFor(&s.app, &s.app.main_agent, .codex, "cx/root-final-longer");
    chk.s.live_ptr = &s.child.session_persistence.session_preferences.?.model.ptr;
    s.app.alloc = chk.allocator();
    defer s.app.alloc = base;
    try replaceSelectionFor(&s.app, &s.child, .grok, "gk/child-replacement-longer");
    chk.s.free_unlocked = false;
    try std.testing.expect(chk.c.f == 3 and chk.c.lv == 0 and chk.c.fl == 0 and std.mem.eql(u8, "gw/init", rs.model) and std.mem.eql(u8, "gw/child", cs.model) and providerCopy(&s.app, &s.app.main_agent).eql(.codex) and providerCopy(&s.app, &s.child).eql(.grok));
    try finishTraceCheck(&s.trace, base, 64 * 1024, 4, 3, 4, &.{ "gw/", "cx/", "gk/" });
    try expectAllProbes(&s.app, &s.child);
}
test "provider selection sync: fixed-seed concurrent updates stay valid and leak-free" {
    const base = std.testing.allocator;
    var s: struct { app: SyncTestApp, child: agents.Agent = .{}, cfg_b: model_provider.ProviderId = .{ .configured = .{ .bytes = @splat(0), .len = 37, .binding = @as([32]u8, @splat(0x22)) } } } = .{ .app = .{ .alloc = base, .provider_selection = .init(base) } };
    defer s.app.provider_selection.deinit();
    @memset(s.cfg_b.configured.bytes[0..37], 'b');
    const pairs = [_]model_provider.ProviderSelection{ .{ .provider = .gateway, .model = "gw/a" }, .{ .provider = .gateway, .model = "gw/long-0123456789" }, .{ .provider = .codex, .model = "cx/a" }, .{ .provider = .codex, .model = "cx/long-0123456789" }, .{ .provider = .{ .configured = .{ .bytes = @splat('a'), .len = 64, .binding = @as([32]u8, @splat(0x11)) } }, .model = "ca/alpha-0123456789" }, .{ .provider = s.cfg_b, .model = "cb/beta" } };
    s.child.session_persistence.session_preferences = try testPreferences(base, pairs[0].model);
    defer base.free(s.child.session_persistence.session_preferences.?.model);
    try expectAllProbes(&s.app, &s.child);
    inline for (.{ &s.app.main_agent, &s.child }) |tgt| try replaceSelectionFor(&s.app, tgt, pairs[0].provider, pairs[0].model);
    const R = struct {
        fn run(a: *SyncTestApp, c: *agents.Agent, tbl: []const model_provider.ProviderSelection, done: *std.atomic.Value(bool), bad: *std.atomic.Value(bool), cap: usize) void {
            var ar: std.heap.ArenaAllocator = .init(a.alloc);
            defer ar.deinit();
            var k: usize = 0;
            while (true) : (k += 1) {
                const tgt = if (k & 1 == 0) &a.main_agent else c;
                const snap = selectionCopy(a, tgt, ar.allocator()) catch return bad.store(true, .release);
                const pr = providerCopy(a, tgt);
                var ok: [2]bool = .{ false, false };
                for (tbl) |p| ok = .{ ok[0] or (snap.provider.same_authority(p.provider) and std.mem.eql(u8, snap.model, p.model)), ok[1] or pr.same_authority(p.provider) };
                if (!ok[0] or !ok[1]) return bad.store(true, .release);
                _ = ar.reset(.retain_capacity);
                if (done.load(.acquire) or (cap > 0 and k + 1 >= cap)) return;
            }
        }
    };
    var w: struct { prng: std.Random.DefaultPrng = .init(0x4b1d8f23), cur: [2]usize = .{ 0, 0 } } = .{};
    inline for (.{ .{ 64, true }, .{ 2000, false } }) |ph| {
        var trace: TestProviderTrace = if (ph[1]) try .start(base) else undefined;
        defer if (ph[1]) trace.deinit(base);
        var fl: struct { done: std.atomic.Value(bool) = .init(false), bad: std.atomic.Value(bool) = .init(false) } = .{};
        {
            var ts: [2]?std.Thread = .{ null, null };
            defer for (ts) |mt| if (mt) |t| t.join();
            defer fl.done.store(true, .release);
            for (&ts) |*mt| mt.* = try std.Thread.spawn(.{}, R.run, .{ &s.app, &s.child, &pairs, &fl.done, &fl.bad, if (ph[1]) @as(usize, 64) else 0 });
            for (0..ph[0]) |_| {
                const sl: usize = @intFromBool(w.prng.random().boolean());
                const idx = if (w.cur[sl] < 4 and w.prng.random().boolean()) w.cur[sl] ^ 1 else w.prng.random().uintLessThan(usize, pairs.len);
                if (w.cur[sl] < 4 and idx == w.cur[sl] ^ 1) try replaceModelFor(&s.app, if (sl == 0) &s.app.main_agent else &s.child, pairs[idx].model) else if (sl == 0 and idx >= 4) {
                    var owned = try base.dupe(u8, pairs[idx].model);
                    s.app.provider_selection.adoptOwned(pairs[idx].provider, &owned);
                } else try replaceSelectionFor(&s.app, if (sl == 0) &s.app.main_agent else &s.child, pairs[idx].provider, pairs[idx].model);
                w.cur[sl] = idx;
            }
        }
        try std.testing.expect(!fl.bad.load(.acquire));
        if (ph[1]) try finishTraceCheck(&trace, base, 512 * 1024, ph[0], ph[0], 4, &.{ "gw/", "cx/", "ca/", "cb/" });
    }
}
