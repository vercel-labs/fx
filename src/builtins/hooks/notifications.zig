const std = @import("std");
const agent_runtime = @import("../../core/agent/agent_runtime.zig");
const experiment_build = @import("../../core/config/experiment_build.zig");
const runtime_lifecycle = @import("../../core/agent/runtime/lifecycle.zig");
const host_target = @import("../../core/hosts/target.zig");
const notification_contract = @import("../../core/notifications/notification_contract.zig");
const notification_sound = @import("../../core/notifications/sound.zig");
const debug_trace = @import("../../core/shared/debug_trace.zig");

const Preferences = notification_contract.Preferences;
const Kind = notification_contract.Kind;
const Cue = notification_contract.Cue;
const Notification = notification_contract.Notification;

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

pub fn Runtime(comptime App: type) type {
    return struct {
        pub fn configure(app: *App) void {
            app.notifications.configure(.{
                .ctx = app,
                .emit = emitInteractiveBell,
            });
            app.lifecycle_view.post_turn_end = postTurnEndHandler;
            app.lifecycle_view.post_turn_end_ctx = app;
            app.lifecycle_view.attention_required = attentionRequiredHandler;
            app.lifecycle_view.attention_required_ctx = app;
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

        /// `session_id` and `permission_mode` belong to the agent whose turn
        /// needs attention, which need not be the one on screen.
        pub fn dispatchAttentionRequired(
            app: *App,
            session_id: ?[]const u8,
            turn_id: u64,
            kind: runtime_lifecycle.AttentionKind,
            permission_mode: []const u8,
        ) void {
            agent_runtime.dispatchAttentionRequiredCheckpoint(.{
                .view = app.lifecycle_view,
                .scope = .{
                    .kind = .interactive,
                    .workspace_root = app.workspace_root,
                    .session_id = session_id,
                },
                .outcome_allocator = app.alloc,
                .user_hooks = if (comptime experiment_build.native and !host_target.is_wasm and @hasField(App, "user_hooks"))
                    if (app.user_hooks) |*rt| rt else null
                else
                    null,
                .permission_mode = permission_mode,
            }, .{
                .turn_id = turn_id,
                .kind = kind,
            });
        }

        fn postTurnEndHandler(
            raw: ?*anyopaque,
            input: runtime_lifecycle.PostTurnEndInput,
        ) void {
            // `tests/e2e/notifications.test.ts` reads this trace line to confirm dispatch.
            debug_trace.eventf(
                "hooks",
                "handler_start",
                .{
                    .turn_id = input.invocation.turn_id orelse 0,
                    .subagent_id = input.invocation.scope.subagent_id orelse 0,
                },
                "lifecycle_event=PostTurnEnd handler=fx.sound.turn_end scope={s}",
                .{@tagName(input.invocation.scope.kind)},
            );
            const app: *App = @ptrCast(@alignCast(raw.?));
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
            raw: ?*anyopaque,
            input: runtime_lifecycle.AttentionRequiredInput,
        ) void {
            // `tests/e2e/notifications.test.ts` reads this trace line to confirm dispatch.
            debug_trace.eventf(
                "hooks",
                "handler_start",
                .{
                    .turn_id = input.invocation.turn_id orelse 0,
                    .subagent_id = input.invocation.scope.subagent_id orelse 0,
                },
                "lifecycle_event=AttentionRequired handler=fx.sound.attention_required scope={s}",
                .{@tagName(input.invocation.scope.kind)},
            );
            const app: *App = @ptrCast(@alignCast(raw.?));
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

test "notifications: dispatchAttentionRequired forwards user_hooks when present" {
    if (comptime !experiment_build.native or host_target.is_wasm) return error.SkipZigTest;
    const hooks_host = @import("../../core/hooks_host/hooks_host.zig");
    const io_mod = @import("../../core/shared/io.zig");

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "home");
    try tmp.dir.createDirPath(io, "workspace/.fx");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    const marker = try std.Io.Dir.path.join(alloc, &.{ workspace, "notified.txt" });
    defer alloc.free(marker);
    const hooks_json = try alloc.print(
        "{{\"hooks\":{{\"Notification\":[{{\"hooks\":[{{\"type\":\"command\",\"command\":\"cat > '{s}'\"}}]}}]}}}}",
        .{marker},
    );
    defer alloc.free(hooks_json);
    try tmp.dir.writeFile(io, .{ .sub_path = "workspace/.fx/hooks.json", .data = hooks_json });
    var listed = try hooks_host.folder_trust.review(alloc, .{ .home = home, .workspace_root = workspace });
    defer listed.deinit();
    _ = try hooks_host.folder_trust.apply(alloc, home, &listed);

    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");

    const FakeApp = struct {
        lifecycle_view: runtime_lifecycle.RuntimeView = runtime_lifecycle.RuntimeView.empty(),
        workspace_root: []const u8,
        alloc: std.mem.Allocator,
        user_hooks: ?hooks_host.Runtime = null,
    };
    const MinimalApp = struct {
        lifecycle_view: runtime_lifecycle.RuntimeView = runtime_lifecycle.RuntimeView.empty(),
        workspace_root: []const u8,
        alloc: std.mem.Allocator,
    };

    var app: FakeApp = .{ .workspace_root = workspace, .alloc = alloc };
    defer if (app.user_hooks) |*rt| rt.deinit();
    // Unset optional runtime must stay a no-op.
    Runtime(FakeApp).dispatchAttentionRequired(&app, "sess-1", 1, .permission, "ask");

    app.user_hooks = try hooks_host.Runtime.init(alloc, .{
        .enabled = true,
        .home = home,
        .workspace_root = workspace,
    });
    app.user_hooks.?.native.base_env = &env;
    // `user_hooks.notification` does not refresh synchronously; turns refresh first.
    app.user_hooks.?.refresh();
    try std.testing.expect(app.user_hooks.?.current != null);
    Runtime(FakeApp).dispatchAttentionRequired(&app, "sess-1", 2, .permission, "full-access");
    app.user_hooks.?.waitDetached();
    var marker_file = try tmp.dir.openFile(io, "workspace/notified.txt", .{});
    defer marker_file.close(io);
    const payload = try io_mod.readFileToEnd(alloc, &marker_file, 4096);
    defer alloc.free(payload);
    try std.testing.expect(std.mem.find(u8, payload, "\"permission_mode\":\"full-access\"") != null);

    // Mock apps without `user_hooks` must still compile and dispatch unchanged.
    var minimal: MinimalApp = .{ .workspace_root = workspace, .alloc = alloc };
    Runtime(MinimalApp).dispatchAttentionRequired(&minimal, null, 3, .question, "");
}

test "notifications runtime binds lifecycle callbacks directly and filters interactive events" {
    const FakeApp = struct {
        const WorkerEvent = union(enum) { notification: Notification };
        notifications: State = .{},
        lifecycle_view: runtime_lifecycle.RuntimeView = runtime_lifecycle.RuntimeView.empty(),
        workspace_root: []const u8 = "/Users/example/workspace",
        alloc: std.mem.Allocator = std.testing.allocator,
        metrics: struct {} = .{},
        pacer: struct {
            pub fn hasPending(_: *const @This()) bool {
                return false;
            }
        } = .{},
        shell: struct {
            render_requests: struct {
                pub fn request(_: *@This(), comptime _: anytype) void {}
            } = .{},
            pub fn writeNotificationBell(_: *@This(), _: anytype) void {}
        } = .{},
        main_agent: struct {
            worker: struct {
                queued: [8]Notification = undefined,
                len: usize = 0,
                pub fn pushEvent(self: *@This(), _: std.mem.Allocator, event: WorkerEvent) std.mem.Allocator.Error!void {
                    self.queued[self.len] = event.notification;
                    self.len += 1;
                }
            } = .{},
        } = .{},
    };

    const RT = Runtime(FakeApp);
    var app: FakeApp = .{};
    RT.configure(&app);
    try std.testing.expect(app.lifecycle_view.hasPostTurnEnd());
    try std.testing.expect(app.lifecycle_view.hasAttentionRequired());

    RT.setPreferences(&app, .{ .turn_end = true, .attention_required = true, .max = true });
    const prefs = RT.preferences(&app);
    try std.testing.expect(prefs.turn_end and prefs.attention_required and prefs.max);
    try std.testing.expect(RT.maxEnabled(&app));

    const interactive_scope: runtime_lifecycle.Scope = .{ .kind = .interactive, .workspace_root = app.workspace_root };
    app.lifecycle_view.runPostTurnEnd(.{
        .invocation = .{ .scope = interactive_scope, .turn_id = 1 },
        .outcome = .completed,
        .monitor_events_only = true,
    });
    app.lifecycle_view.runPostTurnEnd(.{
        .invocation = .{ .scope = interactive_scope, .turn_id = 2 },
        .outcome = .failed,
    });
    app.lifecycle_view.runPostTurnEnd(.{
        .invocation = .{ .scope = interactive_scope, .turn_id = 3 },
        .outcome = .interrupted,
    });
    app.lifecycle_view.runPostTurnEnd(.{
        .invocation = .{ .scope = .{ .kind = .ask, .workspace_root = app.workspace_root }, .turn_id = 4 },
        .outcome = .completed,
    });
    RT.dispatchAttentionRequired(&app, "sess-1", 5, .permission, "auto");
    app.lifecycle_view.runAttentionRequired(.{
        .invocation = .{ .scope = .{ .kind = .acp, .workspace_root = app.workspace_root }, .turn_id = 6 },
        .kind = .question,
    });

    try std.testing.expectEqual(@as(usize, 3), app.main_agent.worker.len);
    try std.testing.expectEqual(Kind.turn_end, app.main_agent.worker.queued[0].kind);
    try std.testing.expectEqual(Cue.success, app.main_agent.worker.queued[0].cue);
    try std.testing.expect(app.main_agent.worker.queued[0].monitor_events_only);
    try std.testing.expectEqual(Kind.turn_end, app.main_agent.worker.queued[1].kind);
    try std.testing.expectEqual(Cue.@"error", app.main_agent.worker.queued[1].cue);
    try std.testing.expectEqual(Kind.attention_required, app.main_agent.worker.queued[2].kind);
}
