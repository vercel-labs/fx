//! The TUI as a session leader: the leader socket of the store its sessions use.
//! It starts once the store is open and before the first session, and stops
//! after the session is released at quit. A connection is served by
//! `tui_leader_connection.zig`: `initialize` and `session/load` of the first
//! instance's session, and `-32601` for every other request.
const std = @import("std");
const leader_mod = @import("../../acp/leader.zig");
const leader_start = @import("../../acp/leader_start.zig");
const process_host = @import("../../acp/process_host/process_host.zig");
const libfx = @import("../../libfx/lib.zig");
const io_mod = @import("shared").io;
const debug_trace = @import("shared").debug_trace;
const agent_prompts = @import("agent_prompts.zig");
const tui_served_session = @import("tui_served_session.zig");
const tui_leader_connection = @import("tui_leader_connection.zig");
const model_cache_runtime = @import("model_cache_runtime.zig");
const builtin_modes = @import("../../builtins/modes.zig");
const provider_runtime = @import("provider_runtime.zig");
const app_agents_runtime = @import("app_agents_runtime.zig");
const app_permission_runtime = @import("app_permission_runtime.zig");
const model_capabilities = @import("../../libfx/model/model.zig").model_capabilities;

/// The TUI's leader where this target has leader sockets. Elsewhere the TUI has
/// no leader, and both calls do nothing.
pub const Runtime = if (process_host.leader_supported) LeaderRuntime else UnsupportedRuntime;

const UnsupportedRuntime = struct {
    pub fn start(_: *UnsupportedRuntime, _: *libfx.Store, _: *model_cache_runtime.Runtime) void {}

    pub fn stop(_: *UnsupportedRuntime) void {}

    pub fn publishSession(_: *UnsupportedRuntime, _: *libfx.session_adapter.Session, _: []const u8) void {}

    pub fn retireSession(_: *UnsupportedRuntime, _: *libfx.session_adapter.Session) Retire {
        return .close_now;
    }

    pub fn publishSettings(_: *UnsupportedRuntime, _: tui_served_session.Settings) void {}

    pub fn holdForCommit(_: *UnsupportedRuntime, _: *libfx.session_adapter.Session) CommitHold {
        return .{};
    }

    pub fn servedSession(_: *UnsupportedRuntime) ?*ServedSession {
        return null;
    }
};

/// The audience hold around a save of the TUI's turn; see `ServedSession.CommitHold`.
pub const CommitHold = struct {
    hold: ?ServedSession.CommitHold = null,

    pub fn finish(self: CommitHold, saved: bool) void {
        if (self.hold) |hold| hold.finish(saved);
    }
};

const ServedSession = tui_served_session.ServedSession;

/// What a session swap does with the handle it retires; see `LeaderRuntime.retireSession`.
pub const Retire = ServedSession.Retire;

const LeaderRuntime = struct {
    leader: ?*leader_mod.Leader = null,
    /// What the socket serves. Owned here: made at `start`, freed at `stop` after the socket.
    served: ?*tui_leader_connection.Served = null,

    /// Starts the leader for `store`, whose answers read `model_cache`. A socket that cannot start
    /// leaves the TUI without one, as fx acp runs without one, and the reason is traced.
    pub fn start(self: *LeaderRuntime, store: *libfx.Store, model_cache: *model_cache_runtime.Runtime) void {
        const alloc = std.heap.c_allocator;
        const served = alloc.create(tui_leader_connection.Served) catch |err| return notStarted(err);
        const session = ServedSession.create(alloc) catch |err| {
            alloc.destroy(served);
            return notStarted(err);
        };
        served.* = .{ .session = session, .model_cache = model_cache, .leader_info = leader_start.info(store) };
        self.leader = leader_start.start(alloc, io_mod.getIo(), io_mod.getenv("TMPDIR"), store, served.runner());
        if (self.leader == null) return destroyServed(served);
        self.served = served;
    }

    pub fn stop(self: *LeaderRuntime) void {
        const leader = self.leader orelse return;
        self.leader = null;
        leader.stop(io_mod.getIo());
        // The socket has stopped, so no connection reads it now.
        if (self.served) |served| destroyServed(served);
        self.served = null;
    }

    fn notStarted(err: anyerror) void {
        debug_trace.logf("acp", "event=leader_not_started err={s}", .{@errorName(err)});
    }

    fn destroyServed(served: *tui_leader_connection.Served) void {
        served.session.destroy();
        std.heap.c_allocator.destroy(served);
    }

    /// Serves `v2`, the session the TUI just opened, in `folder`. A session that cannot be served
    /// stays the TUI's: a joiner then gets the answer for an id that is not served.
    pub fn publishSession(self: *LeaderRuntime, v2: *libfx.session_adapter.Session, folder: []const u8) void {
        const served = self.served orelse return;
        served.session.publishSession(v2, v2.id(), folder) catch |err| {
            debug_trace.logf("acp", "event=served_session_not_published session={s} err={s}", .{ v2.id(), @errorName(err) });
        };
    }

    /// Takes `v2` off the socket before the TUI closes it. `.kept` means a join holds it, and the
    /// last join closes it, so the caller must not.
    pub fn retireSession(self: *LeaderRuntime, v2: *libfx.session_adapter.Session) Retire {
        const served = self.served orelse return .close_now;
        return served.session.retireSession(v2);
    }

    /// Starts the audience hold of a save of `v2`'s turn. The caller holds the session's write lock.
    pub fn holdForCommit(self: *LeaderRuntime, v2: *libfx.session_adapter.Session) CommitHold {
        const served = self.served orelse return .{};
        return .{ .hold = served.session.holdForCommit(v2) };
    }

    /// Shows `settings` in the next joiner's answer.
    /// The served session that the TUI's turn sends its messages to (`tui_messages.zig`). It is
    /// made before the first session opens and freed after the last turn ended.
    pub fn servedSession(self: *LeaderRuntime) ?*ServedSession {
        const served = self.served orelse return null;
        return served.session;
    }

    pub fn publishSettings(self: *LeaderRuntime, settings: tui_served_session.Settings) void {
        const served = self.served orelse return;
        _ = served.session.publishSettings(settings) catch |err| {
            // The answer keeps the settings published before; the next tick tries again.
            debug_trace.logf("acp", "event=served_settings_not_published err={s}", .{@errorName(err)});
        };
    }
};

/// The first instance's answer settings, as the TUI shows them, published on each tick of the UI
/// loop. The tick follows every input and collects the catalog's refresh, so one call covers each
/// way the settings change: a session open, `/model`, the provider, effort, fast, ultrafast, the
/// mode, and a catalog refresh that changes what the model offers.
pub fn SettingsSync(comptime App: type) type {
    return struct {
        pub fn publish(app: *App) void {
            app.session_leader.publishSettings(settingsOf(app));
        }

        pub fn settingsOf(app: *App) tui_served_session.Settings {
            const agent = &app.main_agent;
            const model = provider_runtime.modelOf(app, agent);
            const provider = provider_runtime.providerOf(app, agent);
            const capabilities = app.resolvedModelCapabilitiesOf(agent, model);
            const permission_mode = app_permission_runtime.Runtime(App).modeOf(app, agent);
            return .{
                .provider = provider,
                .model = model,
                .mode_id = builtin_modes.registry.startingModeId(permission_mode),
                .effort = if (capabilities.reasoning_efforts.len == 0) null else .{
                    .efforts = capabilities.reasoning_efforts,
                    .current = agent.effort,
                },
                .fast = if (capabilities.supports_fast_mode) app_agents_runtime.Runtime(App).fastModeOf(app, agent) else null,
                .ultrafast = if (model_capabilities.ultrafastSupported(capabilities, provider, model))
                    agent.worker.agent_turn_settings.ultrafast_mode
                else
                    null,
                .state = if (agent_prompts.of(app, agent).approval.isActive() or agent_prompts.of(app, agent).question.isActive())
                    .requires_action
                else if (agent.stream.active) .running else .idle,
            };
        }
    };
}
