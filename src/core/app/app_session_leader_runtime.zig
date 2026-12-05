//! The TUI as a session leader: the leader socket of the store its sessions use.
//! It starts once the store is open and before the first session, and stops
//! after the session is released at quit. The socket answers every request with
//! `-32601`, so no client can reach a TUI session through it yet.
const std = @import("std");
const jsonrpc = @import("../../protocol/jsonrpc.zig");
const frame_writer = @import("../../protocol/libfx/writer.zig");
const frame_loop = @import("../../acp/frame_loop.zig");
const leader_mod = @import("../../acp/leader.zig");
const leader_start = @import("../../acp/leader_start.zig");
const process_host = @import("../../acp/process_host/process_host.zig");
const transport = @import("../../acp/transport.zig");
const libfx = @import("../../libfx/lib.zig");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const tui_served_session = @import("tui_served_session.zig");
const provider_runtime = @import("provider_runtime.zig");
const app_agents_runtime = @import("app_agents_runtime.zig");
const app_permission_runtime = @import("app_permission_runtime.zig");
const mode_registry = @import("../modes/mode_registry.zig");
const model_capabilities = @import("../config/model_capabilities.zig");

const Allocator = std.mem.Allocator;

/// The TUI's leader where this target has leader sockets. Elsewhere the TUI has
/// no leader, and both calls do nothing.
pub const Runtime = if (process_host.leader_supported) LeaderRuntime else UnsupportedRuntime;

const UnsupportedRuntime = struct {
    pub fn start(_: *UnsupportedRuntime, _: *libfx.Store) void {}

    pub fn stop(_: *UnsupportedRuntime) void {}

    pub fn publishSession(_: *UnsupportedRuntime, _: *libfx.session_adapter.Session, _: []const u8) void {}

    pub fn retireSession(_: *UnsupportedRuntime, _: *libfx.session_adapter.Session) Retire {
        return .close_now;
    }

    pub fn publishSettings(_: *UnsupportedRuntime, _: tui_served_session.Settings) void {}
};

const ServedSession = tui_served_session.ServedSession;

/// What a session swap does with the handle it retires; see `LeaderRuntime.retireSession`.
pub const Retire = ServedSession.Retire;

const LeaderRuntime = struct {
    leader: ?*leader_mod.Leader = null,
    /// What the socket serves. Owned here: made at `start`, freed at `stop` after the socket.
    served: ?*tui_served_session.ServedSession = null,

    /// Starts the leader for `store`. A socket that cannot start leaves the TUI
    /// without one, as fx acp runs without one, and the reason is traced.
    pub fn start(self: *LeaderRuntime, store: *libfx.Store) void {
        const served = tui_served_session.ServedSession.create(std.heap.c_allocator) catch |err| {
            debug_trace.logf("acp", "event=leader_not_started err={s}", .{@errorName(err)});
            return;
        };
        self.leader = leader_start.start(std.heap.c_allocator, io_mod.getIo(), io_mod.getenv("TMPDIR"), store, refusal);
        if (self.leader == null) return served.destroy();
        self.served = served;
    }

    pub fn stop(self: *LeaderRuntime) void {
        const leader = self.leader orelse return;
        self.leader = null;
        leader.stop(io_mod.getIo());
        // The socket has stopped, so no connection reads it now.
        if (self.served) |served| served.destroy();
        self.served = null;
    }

    /// Serves `v2`, the session the TUI just opened, in `folder`. A session that cannot be served
    /// stays the TUI's: a joiner then gets the answer for an id that is not served.
    pub fn publishSession(self: *LeaderRuntime, v2: *libfx.session_adapter.Session, folder: []const u8) void {
        const served = self.served orelse return;
        served.publishSession(v2, v2.id(), folder) catch |err| {
            debug_trace.logf("acp", "event=served_session_not_published session={s} err={s}", .{ v2.id(), @errorName(err) });
        };
    }

    /// Takes `v2` off the socket before the TUI closes it. `.kept` means a join holds it, and the
    /// last join closes it, so the caller must not.
    pub fn retireSession(self: *LeaderRuntime, v2: *libfx.session_adapter.Session) Retire {
        const served = self.served orelse return .close_now;
        return served.retireSession(v2);
    }

    /// Shows `settings` in the next joiner's answer.
    pub fn publishSettings(self: *LeaderRuntime, settings: tui_served_session.Settings) void {
        const served = self.served orelse return;
        _ = served.publishSettings(settings) catch |err| {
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
        pub fn publish(app: *App, modes: mode_registry.Registry) void {
            app.session_leader.publishSettings(settingsOf(app, modes));
        }

        pub fn settingsOf(app: *App, modes: mode_registry.Registry) tui_served_session.Settings {
            const agent = &app.main_agent;
            const model = provider_runtime.modelOf(app, agent);
            const provider = provider_runtime.providerOf(app, agent);
            const capabilities = app.resolvedModelCapabilitiesOf(agent, model);
            const permission_mode = app_permission_runtime.Runtime(App).modeOf(app, agent);
            return .{
                .provider = provider,
                .model = model,
                .mode_id = modes.startingModeId(permission_mode),
                .effort = if (capabilities.reasoning_efforts.len == 0) null else .{
                    .efforts = capabilities.reasoning_efforts,
                    .current = agent.effort,
                },
                .fast = if (capabilities.supports_fast_mode) app_agents_runtime.Runtime(App).fastModeOf(app, agent) else null,
                .ultrafast = if (model_capabilities.ultrafastSupported(capabilities, provider, model))
                    agent.worker.agent_turn_settings.ultrafast_mode
                else
                    null,
            };
        }
    };
}

const refusal = leader_mod.ConnectionRunner{ .context = null, .run = refuseConnection };

fn refuseConnection(_: ?*anyopaque, reader: transport.Reader, writer: frame_writer.Writer) void {
    var state = RefusalState{ .writer = writer };
    frame_loop.run(RefusalHandlers, &state, std.heap.c_allocator, reader);
}

const RefusalState = struct {
    writer: frame_writer.Writer,
    terminate_connection: bool = false,
};

// The answers match fx acp's frame loop for a frame it cannot read or nests too
// deeply (`src/acp/server.zig` answerTooDeepFrame), so no second parser is needed.
// Every request gets `-32601`, never a successful `initialize`.
const RefusalHandlers = struct {
    pub fn reap(_: *RefusalState) void {}

    pub fn tooDeep(state: *RefusalState, alloc: Allocator, too_deep: jsonrpc.TooDeep, _: usize) !void {
        switch (too_deep) {
            .notification => {},
            .answer => |id| try state.writer.writeError(alloc, id, .{
                .code = jsonrpc.ErrorCode.invalid_request,
                .message = "Frame nests too deeply",
            }),
        }
    }

    pub fn response(_: *RefusalState, _: Allocator, _: *jsonrpc.Message) void {}

    pub fn notification(_: *RefusalState, _: Allocator, _: *jsonrpc.Message) !void {}

    pub fn request(state: *RefusalState, alloc: Allocator, msg: *jsonrpc.Message) !void {
        try state.writer.writeError(alloc, msg.id, .{
            .code = jsonrpc.ErrorCode.method_not_found,
            .message = "Method not found",
        });
    }

    pub fn requestFailed(err: anyerror) jsonrpc.RpcError {
        return .{ .code = jsonrpc.ErrorCode.internal_error, .message = @errorName(err) };
    }
};

test "the leader socket refuses a request with method not found, and answers no notification" {
    const Feed = struct {
        bytes: []const u8,
        sent: bool = false,

        fn read(raw: ?*anyopaque, buf: []u8) usize {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (self.sent) return 0;
            self.sent = true;
            @memcpy(buf[0..self.bytes.len], self.bytes);
            return self.bytes.len;
        }
    };
    const Capture = struct {
        bytes: std.ArrayList(u8) = .empty,

        fn write(raw: ?*anyopaque, frame: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try self.bytes.appendSlice(std.testing.allocator, frame);
        }
    };
    var feed: Feed = .{
        .bytes = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}\n" ++
            "{\"jsonrpc\":\"2.0\",\"method\":\"session/cancel\",\"params\":{}}\n",
    };
    var capture: Capture = .{};
    defer capture.bytes.deinit(std.testing.allocator);
    const reader = transport.Reader.initCallback(&feed, Feed.read);
    const writer = frame_writer.Writer.initCallback(&capture, Capture.write);
    refuseConnection(null, reader, writer);

    const out = capture.bytes.items;
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "\n"));
    try std.testing.expect(std.mem.indexOf(u8, out, "\"id\":1,\"error\":{\"code\":-32601,\"message\":\"Method not found\"}") != null);
}
