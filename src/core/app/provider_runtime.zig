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
