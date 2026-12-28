const std = @import("std");
const agent_runtime = @import("../../core/agent/agent_runtime.zig");
const runtime_lifecycle = @import("../../core/agent/runtime/lifecycle.zig");
const notification_contract = @import("../../core/notifications/notification_contract.zig");
const notification_sound = @import("../../core/notifications/sound.zig");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const io_mod = @import("../../core/shared/io.zig");

const Preferences = notification_contract.Preferences;
const Kind = notification_contract.Kind;
const Cue = notification_contract.Cue;
const Notification = notification_contract.Notification;

const turn_end_handler_name = "fx.sound.turn_end";
const attention_handler_name = "fx.sound.attention_required";

const ReadyNotifications = struct {
    turn_end_success: usize = 0,
    turn_end_error: usize = 0,
    attention_required: usize = 0,
};

pub const State = struct {
    player: ?notification_sound.Player = null,
    turn_end_enabled: std.atomic.Value(bool) = .init(false),
    attention_required_enabled: std.atomic.Value(bool) = .init(false),
    max_enabled: std.atomic.Value(bool) = .init(false),
    pending_turn_end_success: usize = 0,
    pending_turn_end_error: usize = 0,
    pending_attention_required: usize = 0,

    fn configure(self: *State, bell: notification_sound.BellSink) void {
        std.debug.assert(self.player == null);
        self.player = notification_sound.Player.init(bell);
    }

    fn setPreferences(self: *State, next: Preferences) void {
        self.turn_end_enabled.store(next.turn_end, .release);
        self.attention_required_enabled.store(next.attention_required, .release);
        self.max_enabled.store(next.max, .release);
    }

    fn preferences(self: *const State) Preferences {
        return .{
            .turn_end = self.turn_end_enabled.load(.acquire),
            .attention_required = self.attention_required_enabled.load(.acquire),
            .max = self.max_enabled.load(.acquire),
        };
    }

    // Gate for max-only sound points. Requires sound on and max selected.
    fn maxEnabled(self: *const State) bool {
        return self.soundEnabled() and self.max_enabled.load(.acquire);
    }

    fn enabled(self: *const State, kind: Kind) bool {
        return switch (kind) {
            .turn_end => self.turn_end_enabled.load(.acquire),
            .attention_required => self.attention_required_enabled.load(.acquire),
        };
    }

    // The /sound master switch moves both flags together, so turn_end stands
    // in for "sound on" when playing cues without a turn/attention hook.
    fn soundEnabled(self: *const State) bool {
        return self.turn_end_enabled.load(.acquire);
    }

    fn enabledForScope(
        self: *const State,
        kind: Kind,
        scope: runtime_lifecycle.ScopeKind,
    ) bool {
        return scope == .interactive and self.enabled(kind);
    }

    fn queue(
        self: *State,
        notification: Notification,
        turn_end_held: bool,
    ) bool {
        return switch (notification.kind) {
            .turn_end => blk: {
                // Turn notifications only ever carry success or error; bloom and
                // press play directly via playCue, never through this queue.
                if (notification.cue == .@"error") {
                    self.pending_turn_end_error +|= 1;
                } else {
                    self.pending_turn_end_success +|= 1;
                }
                break :blk !turn_end_held;
            },
            .attention_required => blk: {
                self.pending_attention_required +|= 1;
                break :blk true;
            },
        };
    }

    fn presentationFinished(self: *const State) bool {
        return self.pending_turn_end_success != 0 or self.pending_turn_end_error != 0;
    }

    fn takeReady(
        self: *State,
        turn_end_held: bool,
    ) ReadyNotifications {
        const ready = ReadyNotifications{
            .turn_end_success = if (turn_end_held) 0 else @min(self.pending_turn_end_success, 1),
            .turn_end_error = if (turn_end_held) 0 else @min(self.pending_turn_end_error, 1),
            .attention_required = self.pending_attention_required,
        };
        if (!turn_end_held) {
            const merged = (self.pending_turn_end_success - ready.turn_end_success) +
                (self.pending_turn_end_error - ready.turn_end_error);
            if (merged > 0) debug_trace.logf("notifications", "turn-end cues merged count={d} reason=one_cue_per_run", .{merged});
            self.pending_turn_end_success = 0;
            self.pending_turn_end_error = 0;
        }
        self.pending_attention_required = 0;
        return ready;
    }
};

fn Runtime(comptime App: type) type {
    return struct {
        pub fn configure(app: *App) void {
            app.notifications.configure(.{
                .ctx = app,
                .emit = emitInteractiveBell,
            });
            app.lifecycle_view = .{
                .post_turn_end = postTurnEndHandler,
                .post_turn_end_ctx = app,
                .attention_required = attentionRequiredHandler,
                .attention_required_ctx = app,
            };
        }

        pub fn setPreferences(
            app: *App,
            next: Preferences,
        ) void {
            app.notifications.setPreferences(next);
        }

        pub fn preferences(app: *const App) Preferences {
            return app.notifications.preferences();
        }

        // Whether max-only sound points should fire. Consulted by future
        // trigger sites gated on the max level.
        pub fn maxEnabled(app: *const App) bool {
            return app.notifications.maxEnabled();
        }

        /// A run of turns, and the subagents and active monitors they started,
        /// ends with one cue once the whole run on screen is done, whichever
        /// of its agents the person looks at.
        fn turnEndHeld(app: *App) bool {
            if (app.pacer.hasPending()) return true;
            if (comptime !@hasDecl(App, "runWorkGoing")) return false;
            return app.runWorkGoing();
        }

        /// While the run on screen still has an active non-reminder monitor,
        /// fx goes on with the run when its next event comes, so a turn that
        /// answered only monitors' events ends without a cue. Once the run's
        /// last active monitor has stopped, the turn of its last event plays
        /// one.
        fn monitorKeepsRunGoing(app: *App, notification: Notification) bool {
            if (notification.kind != .turn_end or !notification.monitor_events_only) return false;
            if (comptime !@hasDecl(App, "monitorsRunning")) return false;
            return app.monitorsRunning();
        }

        pub fn queue(app: *App, notification: Notification) void {
            if (monitorKeepsRunGoing(app, notification)) {
                debug_trace.logf("notifications", "turn-end cue dropped reason=monitor_running", .{});
                return;
            }
            if (app.notifications.queue(notification, turnEndHeld(app))) {
                app.shell.render_requests.request(.notification);
            }
        }

        // Plays a cue immediately, bypassing the turn/attention queue. Used for
        // one-off events (startup, cancellation) gated by the /sound switch.
        pub fn playCue(app: *App, cue: Cue) void {
            if (!app.notifications.soundEnabled()) return;
            const player = if (app.notifications.player) |*configured| configured else return;
            debug_trace.logf("notifications", "sound play cue={s} trigger=direct", .{@tagName(cue)});
            player.play(cue);
        }

        // Plays a cue for a max-only point: silent unless the level is max.
        pub fn playMaxCue(app: *App, cue: Cue) void {
            if (!app.notifications.maxEnabled()) return;
            const player = if (app.notifications.player) |*configured| configured else return;
            debug_trace.logf("notifications", "sound play cue={s} trigger=max", .{@tagName(cue)});
            player.play(cue);
        }

        pub fn presentationFinished(app: *App) void {
            if (app.notifications.presentationFinished() and !turnEndHeld(app)) {
                app.shell.render_requests.request(.notification);
            }
        }

        pub fn flush(app: *App) void {
            const ready = app.notifications.takeReady(turnEndHeld(app));
            const count = ready.attention_required +| ready.turn_end_success +| ready.turn_end_error;
            if (count == 0) return;

            const player = if (app.notifications.player) |*configured|
                configured
            else {
                debug_trace.logf(
                    "notifications",
                    "notification delivery dropped count={d} reason=player_not_configured",
                    .{count},
                );
                return;
            };
            deliver(player, .attention_required, .success, ready.attention_required);
            deliver(player, .turn_end, .success, ready.turn_end_success);
            deliver(player, .turn_end, .@"error", ready.turn_end_error);
        }

        /// `session_id` is the session of the agent whose turn needs
        /// attention, which need not be the one on screen.
        pub fn dispatchAttentionRequired(
            app: *App,
            session_id: ?[]const u8,
            turn_id: u64,
            kind: notification_contract.AttentionKind,
        ) void {
            agent_runtime.dispatchAttentionRequiredCheckpoint(.{
                .view = app.lifecycle_view,
                .scope = .{
                    .kind = .interactive,
                    .workspace_root = app.workspace_root,
                    .session_id = session_id,
                },
                .outcome_allocator = app.alloc,
            }, .{
                .turn_id = turn_id,
                .kind = kind,
            });
        }

        fn postTurnEndHandler(
            raw: *anyopaque,
            input: runtime_lifecycle.PostTurnEndInput,
        ) void {
            const app: *App = @ptrCast(@alignCast(raw));
            const started_ms = io_mod.milliTimestamp();
            traceHandler(input.invocation, "PostTurnEnd", turn_end_handler_name, .start, started_ms);
            defer traceHandler(input.invocation, "PostTurnEnd", turn_end_handler_name, .finish, started_ms);
            if (!app.notifications.enabledForScope(
                .turn_end,
                input.invocation.scope.kind,
            )) return;
            const cue: Cue = switch (input.outcome) {
                .completed => .success,
                .failed => .@"error",
                // Cancellation already plays the press cue; stay silent here.
                .interrupted, .paused => return,
            };
            enqueue(app, .{ .kind = .turn_end, .cue = cue, .monitor_events_only = input.monitor_events_only });
        }

        fn attentionRequiredHandler(
            raw: *anyopaque,
            input: runtime_lifecycle.AttentionRequiredInput,
        ) void {
            const app: *App = @ptrCast(@alignCast(raw));
            const started_ms = io_mod.milliTimestamp();
            traceHandler(input.invocation, "AttentionRequired", attention_handler_name, .start, started_ms);
            defer traceHandler(input.invocation, "AttentionRequired", attention_handler_name, .finish, started_ms);
            if (!app.notifications.enabledForScope(
                .attention_required,
                input.invocation.scope.kind,
            )) return;
            enqueue(app, .{ .kind = .attention_required });
        }

        /// Queues a cue on the first slot's worker queue. Only interactive
        /// scopes, which are main's turns, are enabled, and the turn-end hook
        /// runs on the worker of the turn that ended. The main loop
        /// still drains that queue after the first instance closes
        /// (`app_agents_runtime.zig` `handOnClosedFirstCues`).
        fn enqueue(app: *App, notification: Notification) void {
            app.main_agent.worker.pushEvent(std.heap.c_allocator, .{ .notification = notification }) catch |err| {
                debug_trace.logf(
                    "notifications",
                    "interactive notification enqueue failed kind={s} err={s}",
                    .{ @tagName(notification.kind), @errorName(err) },
                );
            };
        }

        fn deliver(
            player: *notification_sound.Player,
            kind: Kind,
            cue: Cue,
            count: usize,
        ) void {
            for (0..count) |_| {
                debug_trace.logf(
                    "notifications",
                    "sound play kind={s} cue={s}",
                    .{ @tagName(kind), @tagName(cue) },
                );
                switch (kind) {
                    .attention_required => player.playAttention(cue),
                    .turn_end => player.play(cue),
                }
            }
        }

        fn emitInteractiveBell(raw: *anyopaque) void {
            const app: *App = @ptrCast(@alignCast(raw));
            app.shell.writeNotificationBell(&app.metrics);
        }
    };
}

fn handlerTraceContext(invocation: runtime_lifecycle.Invocation) debug_trace.TraceContext {
    return .{
        .turn_id = invocation.turn_id orelse 0,
        .subagent_id = invocation.scope.subagent_id orelse 0,
    };
}

/// `tests/e2e/notifications.test.ts` reads these trace lines to confirm dispatch.
fn traceHandler(
    invocation: runtime_lifecycle.Invocation,
    lifecycle_event: []const u8,
    handler: []const u8,
    outcome: enum { start, finish },
    started_ms: i64,
) void {
    switch (outcome) {
        .start => debug_trace.eventf(
            "hooks",
            "handler_start",
            handlerTraceContext(invocation),
            "lifecycle_event={s} handler={s} scope={s}",
            .{ lifecycle_event, handler, @tagName(invocation.scope.kind) },
        ),
        .finish => {
            const duration_ms = elapsedSince(started_ms, io_mod.milliTimestamp());
            debug_trace.eventf(
                "hooks",
                "handler_finish",
                handlerTraceContext(invocation),
                "lifecycle_event={s} handler={s} scope={s} duration_ms={d} outcome=ok",
                .{ lifecycle_event, handler, @tagName(invocation.scope.kind), duration_ms },
            );
        },
    }
}

/// Milliseconds from `started_ms` to `now_ms`: never negative, and saturated
/// rather than overflow on a clock at the ends of i64.
fn elapsedSince(started_ms: i64, now_ms: i64) i64 {
    if (now_ms <= started_ms) return 0;
    return std.math.sub(i64, now_ms, started_ms) catch std.math.maxInt(i64);
}

test "a handler's duration never overflows on clocks at the ends of i64" {
    try std.testing.expectEqual(@as(i64, std.math.maxInt(i64)), elapsedSince(std.math.minInt(i64), std.math.maxInt(i64)));
    try std.testing.expectEqual(@as(i64, 0), elapsedSince(std.math.maxInt(i64), std.math.minInt(i64)));
    try std.testing.expectEqual(@as(i64, 5), elapsedSince(10, 15));
}

pub fn provider(comptime App: type) notification_contract.Provider {
    const Adapter = ProviderAdapter(App);
    return .{
        .configure = Adapter.configure,
        .set_preferences = Adapter.setPreferences,
        .preferences = Adapter.preferences,
        .max_enabled = Adapter.maxEnabled,
        .queue = Adapter.queue,
        .presentation_finished = Adapter.presentationFinished,
        .flush = Adapter.flush,
        .play_cue = Adapter.playCue,
        .play_max_cue = Adapter.playMaxCue,
        .dispatch_attention_required = Adapter.dispatchAttentionRequired,
    };
}

fn ProviderAdapter(comptime App: type) type {
    return struct {
        const Concrete = Runtime(App);

        fn configure(raw: *anyopaque) notification_contract.ConfigureError!void {
            const app: *App = @ptrCast(@alignCast(raw));
            Concrete.configure(app);
        }

        fn setPreferences(raw: *anyopaque, next: Preferences) void {
            const app: *App = @ptrCast(@alignCast(raw));
            Concrete.setPreferences(app, next);
        }

        fn preferences(raw: *const anyopaque) Preferences {
            const app: *const App = @ptrCast(@alignCast(raw));
            return Concrete.preferences(app);
        }

        fn maxEnabled(raw: *const anyopaque) bool {
            const app: *const App = @ptrCast(@alignCast(raw));
            return Concrete.maxEnabled(app);
        }

        fn queue(raw: *anyopaque, notification: Notification) void {
            const app: *App = @ptrCast(@alignCast(raw));
            Concrete.queue(app, notification);
        }

        fn presentationFinished(raw: *anyopaque) void {
            const app: *App = @ptrCast(@alignCast(raw));
            Concrete.presentationFinished(app);
        }

        fn flush(raw: *anyopaque) void {
            const app: *App = @ptrCast(@alignCast(raw));
            Concrete.flush(app);
        }

        fn playCue(raw: *anyopaque, cue: Cue) void {
            const app: *App = @ptrCast(@alignCast(raw));
            Concrete.playCue(app, cue);
        }

        fn playMaxCue(raw: *anyopaque, cue: Cue) void {
            const app: *App = @ptrCast(@alignCast(raw));
            Concrete.playMaxCue(app, cue);
        }

        fn dispatchAttentionRequired(
            raw: *anyopaque,
            session_id: ?[]const u8,
            turn_id: u64,
            kind: notification_contract.AttentionKind,
        ) void {
            const app: *App = @ptrCast(@alignCast(raw));
            Concrete.dispatchAttentionRequired(app, session_id, turn_id, kind);
        }
    };
}

test "turn-end delivery waits for paced presentation while attention remains immediate" {
    var state = State{};
    state.setPreferences(.{
        .turn_end = true,
        .attention_required = true,
    });

    try std.testing.expect(state.enabled(.turn_end));
    try std.testing.expect(state.enabled(.attention_required));
    for ([_]runtime_lifecycle.ScopeKind{ .ask, .acp, .subagent }) |scope| {
        try std.testing.expect(!state.enabledForScope(.turn_end, scope));
        try std.testing.expect(!state.enabledForScope(.attention_required, scope));
    }
    try std.testing.expect(!state.queue(.{ .kind = .turn_end, .cue = .@"error" }, true));
    try std.testing.expect(state.queue(.{ .kind = .attention_required }, true));

    var ready = state.takeReady(true);
    try std.testing.expectEqual(@as(usize, 0), ready.turn_end_error);
    try std.testing.expectEqual(@as(usize, 1), ready.attention_required);
    try std.testing.expect(state.presentationFinished());

    ready = state.takeReady(false);
    try std.testing.expectEqual(@as(usize, 1), ready.turn_end_error);
    try std.testing.expectEqual(@as(usize, 0), ready.turn_end_success);
    try std.testing.expectEqual(@as(usize, 0), ready.attention_required);
    try std.testing.expect(!state.presentationFinished());
}

test "turn-end cues held across several turns play once" {
    var state = State{};
    state.setPreferences(.{
        .turn_end = true,
        .attention_required = true,
    });

    try std.testing.expect(!state.queue(.{ .kind = .turn_end, .cue = .success }, true));
    try std.testing.expect(!state.queue(.{ .kind = .turn_end, .cue = .success }, true));

    try std.testing.expectEqual(@as(usize, 0), state.takeReady(true).turn_end_success);
    try std.testing.expectEqual(@as(usize, 1), state.takeReady(false).turn_end_success);
    try std.testing.expectEqual(@as(usize, 0), state.takeReady(false).turn_end_success);
}

test "max gate requires both sound on and max selected" {
    var state = State{};
    try std.testing.expect(!state.maxEnabled());

    state.setPreferences(.{ .turn_end = true, .attention_required = true, .max = false });
    try std.testing.expect(!state.maxEnabled());
    try std.testing.expect(!state.preferences().max);

    state.setPreferences(.{ .turn_end = true, .attention_required = true, .max = true });
    try std.testing.expect(state.maxEnabled());
    try std.testing.expect(state.preferences().max);

    // Sound off suppresses max even if the flag lingers.
    state.setPreferences(.{ .turn_end = false, .attention_required = false, .max = true });
    try std.testing.expect(!state.maxEnabled());
}

test "monitor activity: active run monitors hold turn-end cues, drop monitor-only cues, and keep attention immediate" {
    const FakeApp = struct {
        notifications: State = .{},
        pacer: struct {
            pending: bool = false,
            pub fn hasPending(self: *const @This()) bool {
                return self.pending;
            }
        } = .{},
        shell: struct {
            render_requests: struct {
                notified: usize = 0,
                pub fn request(self: *@This(), comptime reason: anytype) void {
                    if (reason == .notification) self.notified += 1;
                }
            } = .{},
        } = .{},
        run_monitors_active: bool = false,
        run_work_going: bool = false,

        pub fn monitorsRunning(self: *@This()) bool {
            return self.run_monitors_active;
        }

        pub fn runWorkGoing(self: *@This()) bool {
            return self.run_work_going or self.run_monitors_active;
        }
    };

    const RT = Runtime(FakeApp);
    var app: FakeApp = .{ .run_monitors_active = true };
    app.notifications.setPreferences(.{ .turn_end = true, .attention_required = true });

    // A user turn that started a live monitor holds its turn-end cue instead of playing early.
    RT.queue(&app, .{ .kind = .turn_end, .cue = .success, .monitor_events_only = false });
    try std.testing.expectEqual(@as(usize, 0), app.shell.render_requests.notified);
    try std.testing.expect(app.notifications.presentationFinished());

    // An intermediate monitor-event turn while the run's monitor still runs drops its cue.
    RT.queue(&app, .{ .kind = .turn_end, .cue = .success, .monitor_events_only = true });
    try std.testing.expectEqual(@as(usize, 0), app.shell.render_requests.notified);

    // Attention-required cues stay immediate even while monitoring.
    RT.queue(&app, .{ .kind = .attention_required });
    try std.testing.expectEqual(@as(usize, 1), app.shell.render_requests.notified);
    const attention = app.notifications.takeReady(true);
    try std.testing.expectEqual(@as(usize, 1), attention.attention_required);
    try std.testing.expectEqual(@as(usize, 0), attention.turn_end_success);

    // Once the last active monitor stops, the held cue releases as a single run-end cue.
    app.run_monitors_active = false;
    RT.presentationFinished(&app);
    try std.testing.expectEqual(@as(usize, 2), app.shell.render_requests.notified);
    const done = app.notifications.takeReady(false);
    try std.testing.expectEqual(@as(usize, 1), done.turn_end_success);

    // With no active non-reminder watch (such as reminder-only), cues play immediately.
    RT.queue(&app, .{ .kind = .turn_end, .cue = .success, .monitor_events_only = true });
    try std.testing.expectEqual(@as(usize, 3), app.shell.render_requests.notified);
    try std.testing.expectEqual(@as(usize, 1), app.notifications.takeReady(false).turn_end_success);
}
