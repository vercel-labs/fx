//! The app's side of monitors (`src/core/monitor/`): once a second the main
//! loop looks at each open TUI instance's monitors, passes new output through
//! `Registry.ingest`, writes every read to `monitor-N.log`, and posts each event
//! directly to that instance's worker queue like a subagent message. An idle
//! agent starts a turn; a busy one takes waiting messages together at its next
//! step. A quiet monitor costs a read of one counter, no model call.

const std = @import("std");
const agents = @import("../agents/agents.zig");
const command_admission = @import("../permissions/command_admission.zig");
const command_contract = @import("../execution/command_contract.zig");
const command_environment = @import("../execution/command_environment.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const fmt_rt = @import("../shared/fmt_rt.zig");
const io_mod = @import("../shared/io.zig");
const list_window = @import("../shared/list_window.zig");
const managed_execution = @import("../execution/managed_execution.zig");
const monitor = @import("../monitor/monitor.zig");
const permissions = @import("../permissions/permissions.zig");
const session_permission_state = @import("../permissions/session_permission_state.zig");
const shell_snapshot = @import("../terminal/shell_snapshot.zig");
const tool_admission = @import("../tooling/tool_admission.zig");
const app_agents_runtime = @import("app_agents_runtime.zig");
const app_permission_runtime = @import("app_permission_runtime.zig");
const app_session_runtime = @import("app_session_runtime.zig");
const types = @import("../shared/types.zig");

const render_input = @import("../../ui/footer/render_input.zig");
const event = monitor.event;

pub const ActivityMonitor = struct {
    row: render_input.AgentsMenuRow,
    work: render_input.ActivityWork,
    ticking: bool,
};

fn activityMonitor(arena: std.mem.Allocator, item: monitor.menu.Row, clock: app_agents_runtime.ActivityClock) !ActivityMonitor {
    const events = try arena.print("{d}/{d}", .{ item.events_emitted, monitor.max_events });
    const running = switch (item.kind) {
        .stream => true,
        .scheduled_command => item.exec_active,
        .reminder => false,
    };
    const state = if (running) "running" else "waiting";
    const duration = if (item.kind == .stream)
        try app_agents_runtime.activityTime(arena, clock.elapsed(item.started_ms))
    else
        try arena.print("every {s}", .{item.every orelse ""});
    const remaining = if (running) 0 else clock.remaining(item.next_run_ms);
    const preview_status = if (remaining > 0) try arena.print("next in {d}s", .{remaining}) else state;
    var facts: std.ArrayList(render_input.ActivityWork.Fact) = .empty;
    if (item.every) |every| try facts.append(arena, .{ .label = "every", .value = every });
    if (item.until) |until| try facts.append(arena, .{ .label = "until", .value = until });
    try facts.append(arena, .{ .label = "events", .value = events });
    if (item.log_path) |path| try facts.append(arena, .{ .label = "log", .value = path });
    return .{
        .row = .{
            .kind = .monitor,
            .name = if (item.explicit_label) item.label else item.id,
            .preview_name = item.id,
            .title = item.body,
            .state = state,
            .duration = duration,
        },
        .work = .{
            .status = preview_status,
            .monitor_kind = monitor.menu.kindLabel(item.kind),
            .facts = facts.items,
            .command_label = if (item.kind == .reminder) "prompt" else "command",
            .command = item.body,
        },
        .ticking = item.kind == .stream or remaining > 0,
    };
}

test "activity monitor reminder rounds up and preserves prompt lines" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const result = try activityMonitor(arena, .{
        .kind = .reminder,
        .id = try arena.dupe(u8, "monitor-1"),
        .label = try arena.dupe(u8, "stretch"),
        .body = try arena.dupe(u8, "stand\nwalk"),
        .every = try arena.dupe(u8, "1m"),
        .next_run_ms = 2001,
        .explicit_label = true,
    }, .init(1000));
    try std.testing.expectEqualStrings("stretch", result.row.name);
    try std.testing.expectEqualStrings("monitor-1", result.row.preview_name.?);
    try std.testing.expectEqualStrings("stand\nwalk", result.row.title);
    try std.testing.expectEqualStrings("waiting", result.row.state);
    try std.testing.expectEqualStrings("every 1m", result.row.duration);
    try std.testing.expectEqualStrings("reminder", result.work.monitor_kind.?);
    try std.testing.expectEqualStrings("next in 2s", result.work.status);
    try std.testing.expectEqualStrings("every", result.work.facts[0].label);
    try std.testing.expectEqualStrings("events", result.work.facts[1].label);
    try std.testing.expectEqualStrings("prompt", result.work.command_label);
    try std.testing.expectEqualStrings("stand\nwalk", result.work.command);
    try std.testing.expect(result.work.output == null);
}
const saved = monitor.saved;
const output_log = monitor.output_log;

/// Whether `agent` may run monitors: every open top-level TUI instance does
/// (first instance while `first_open`, and every launched `.instance`), while
/// subagents and a closed first instance never do.
pub fn agentRunsMonitors(monitor_enabled: bool, role: agents.Role, is_first_instance: bool, first_open: bool) bool {
    return monitor_enabled and role == .instance and (!is_first_instance or first_open);
}

/// How a monitor domain notice should reach an instance's transcript.
pub const NoticeRoute = enum { visible_direct, hidden_visit, defer_handoff };

/// Pure routing rule for monitor domain notices: visible instances write
/// directly; hidden instances swap in their `ScreenSlot` via `visitScreen`,
/// or defer while a scrollback handoff owns the screen.
pub fn noticeTarget(is_visible: bool, scrollback_handoff_pending: bool) NoticeRoute {
    if (is_visible) return .visible_direct;
    return if (scrollback_handoff_pending) .defer_handoff else .hidden_visit;
}

pub fn Runtime(comptime App: type) type {
    return struct {
        const AppAgent = @FieldType(App, "main_agent");
        const Agents = app_agents_runtime.Runtime(App);
        const Session = app_session_runtime.Runtime(App);

        /// Loads the session's saved monitors once it opens again, raises
        /// `Registry.next_id` past any saved IDs and existing `monitor-N.log`
        /// files, and queues the restart note. The on-disk record stays intact
        /// until `postRestartNote` delivers it so an early quit or deferred
        /// post never loses the monitors.
        fn noteLeftRunning(app: *App, agent: *AppAgent) void {
            const home = io_mod.homeDir() orelse return;
            const id = Session.activeSessionId(agent) orelse return;
            const registry = &agent.monitors;
            const max_log = output_log.maxMonitorNumber(app.alloc, home, id);
            if (max_log > 0) registry.raiseNextId(max_log +| 1);
            var loaded = saved.load(app.alloc, home, id) orelse return;
            defer loaded.deinit();
            registry.raiseNextId(loaded.next_id);
            const text = saved.note(registry.alloc, loaded.entries) catch return;
            registry.setRestartNote(text);
            debug_trace.logf("monitor", "event=restart_noted count={d}", .{loaded.entries.len});
        }

        /// Flushes any unsaved monitor record change for `agent`'s `session_id`
        /// right before `closeV2Session` releases its exclusive writer lock
        /// (R3.6), bypassing `saveDue`. Keeps both the record and logs when
        /// monitors were running or a restart note is still unposted; removes
        /// stale logs only when neither remains.
        pub fn flushForClose(app: *App, agent: *AppAgent, session_id: []const u8) void {
            const home = io_mod.homeDir() orelse return;
            const registry = &agent.monitors;
            const plan = (registry.flushForSession(app.alloc, session_id) catch return) orelse return;
            defer plan.deinit(app.alloc);
            if (plan.change) |change| {
                saved.save(app.alloc, home, session_id, change.next_id, change.entries) catch |err| {
                    debug_trace.logf("monitor", "event=record_flush_failed err={s}", .{@errorName(err)});
                    registry.markUnsaved();
                    return;
                };
                debug_trace.logf("monitor", "event=record_flushed count={d}", .{change.entries.len});
            }
            if (plan.log_action == .remove_logs) {
                output_log.removeSession(app.alloc, home, session_id);
            }
        }

        /// Stops monitor `id` on `agent` from `/monitor stop <id>`, stopping
        /// any active backing execution in the background and refreshing the
        /// footer count. Returns false when no monitor with `id` runs.
        pub fn stopFromSlash(app: *App, agent: *AppAgent, id: []const u8) bool {
            const registry = &agent.monitors;
            const kept = registry.removeKeeping(id) orelse return false;
            if (kept.exec_id.len > 0) {
                stopOneBackground(&agent.managed_executions, registry.alloc, kept.exec_id, "slash_stop");
            }
            registry.freeKept(kept);
            debug_trace.logf("monitor", "event=stop id={f} reason=slash_stop", .{monitor.traceId(id)});
            if (registry.takeCountChange() and agent == agents.screenAgentOf(app)) {
                if (comptime @hasField(App, "shell")) app.shell.render_requests.request(.footer);
            }
            return true;
        }

        /// All rows and detail lines live in the caller's Activity arena.
        pub fn activityRows(agent: *AppAgent, arena: std.mem.Allocator, clock: app_agents_runtime.ActivityClock) ![]const ActivityMonitor {
            // Suppress the legacy menu's disk probe on the render path.
            const items = try agent.monitors.snapshotMenuRows(arena, null, null);
            if (items.len == 0) return &.{};
            const rows = try arena.alloc(ActivityMonitor, items.len);
            const home = io_mod.homeDir();
            const session = Session.activeSessionId(agent);
            for (items, rows) |*item, *row| {
                if (item.kind != .reminder and home != null and session != null) {
                    item.log_path = output_log.filePath(arena, home.?, session.?, item.id) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => null,
                    };
                }
                row.* = try activityMonitor(arena, item.*, clock);
            }
            return rows;
        }

        pub fn stopActivityMonitor(app: *App, agent: *AppAgent, id: []const u8) !void {
            if (!stopFromSlash(app, agent, id)) return;
            const msg = try fmt_rt.allocPrint(app.alloc, "Monitor {s} stopped.", .{id});
            defer app.alloc.free(msg);
            try app.writeDomainNotice(.{ .topic = "monitor", .tone = .neutral, .body = msg }, true);
        }

        /// Whether a monitor runs on any open instance. Main loop only.
        pub fn anyRunning(app: *App) bool {
            if (Agents.firstOpen(app) and app.main_agent.monitors.count() > 0) return true;
            if (comptime @hasField(App, "child_agents")) {
                for (app.child_agents.items) |child| {
                    if (child.agent.role == .instance and child.agent.monitors.count() > 0) return true;
                }
            }
            return false;
        }

        /// Saves records when monitors changed, and posts restart notes and
        /// due events for every open top-level TUI instance. Runs on the main
        /// loop each pass.
        pub fn tick(app: *App) void {
            const now_ms = io_mod.milliTimestamp();
            if (Agents.firstOpen(app)) tickInstance(app, &app.main_agent, now_ms);
            if (comptime @hasField(App, "child_agents")) {
                for (app.child_agents.items) |child| {
                    if (child.agent.role == .instance) tickInstance(app, &child.agent, now_ms);
                }
            }
        }

        fn tickInstance(app: *App, agent: *AppAgent, now_ms: i64) void {
            tickMonitors(app, agent, now_ms);
            const count_changed = agent.monitors.takeCountChange();
            const menu_changed = agent.monitors.takeMenuChange();
            // Activity projects all instances, not just the screen agent.
            if (comptime @hasField(App, "shell") and @hasField(App, "instances")) {
                if (menu_changed and Agents.menuActive(app)) app.shell.render_requests.request(.footer);
            }
            if (agent == agents.screenAgentOf(app)) {
                if (menu_changed and menuActive(app)) {
                    refreshMenuIfOpen(app);
                    if (comptime @hasField(App, "shell")) app.shell.render_requests.request(.footer);
                } else if (count_changed) {
                    if (comptime @hasField(App, "shell")) app.shell.render_requests.request(.footer);
                }
            }
        }

        fn menuActive(app: *App) bool {
            if (comptime !@hasField(App, "monitor_menu")) return false;
            return app.monitor_menu.active;
        }

        /// Opens the inline `/monitor` menu for the currently visible instance.
        pub fn openMenu(app: *App) !void {
            if (comptime !@hasField(App, "monitor_menu")) return;
            const shown = agents.screenAgentOf(app);
            if (comptime !@hasField(@TypeOf(shown.*), "monitors")) return;
            app.monitor_menu.close(app.alloc);
            app.monitor_menu.active = true;
            _ = shown.monitors.takeMenuChange();
            try refreshMenuRows(app, shown);
            if (comptime @hasField(App, "shell")) app.shell.render_requests.request(.footer);
        }

        pub fn closeMenu(app: *App) void {
            if (comptime !@hasField(App, "monitor_menu")) return;
            app.monitor_menu.close(app.alloc);
            if (comptime @hasField(App, "shell")) app.shell.render_requests.request(.footer);
        }

        pub fn refreshMenuIfOpen(app: *App) void {
            if (comptime !@hasField(App, "monitor_menu")) return;
            if (!app.monitor_menu.active) return;
            const shown = agents.screenAgentOf(app);
            if (comptime !@hasField(@TypeOf(shown.*), "monitors")) return;
            refreshMenuRows(app, shown) catch |err|
                debug_trace.logf("monitor", "event=menu_refresh_failed err={s}", .{@errorName(err)});
        }

        fn refreshMenuRows(app: *App, agent: *AppAgent) !void {
            const home = io_mod.homeDir();
            const session_id = Session.activeSessionId(agent);
            const rows = try agent.monitors.snapshotMenuRows(app.alloc, home, session_id);
            app.monitor_menu.replaceRows(app.alloc, rows);
        }

        pub fn syncMenuFilter(app: *App) void {
            if (comptime !@hasField(App, "monitor_menu")) return;
            if (!app.monitor_menu.active) return;
            if (app.monitor_menu.screen == .list) {
                var buf: [monitor.max_monitors]monitor.menu.Row = undefined;
                const filtered = monitor.menu.filterRows(app.monitor_menu.rows, app.input_runtime.edit_state.input.items, &buf);
                if (filtered.len == 0) {
                    app.monitor_menu.selected = 0;
                    app.monitor_menu.window_start = 0;
                } else if (app.monitor_menu.selected >= filtered.len) {
                    app.monitor_menu.selected = filtered.len - 1;
                }
            }
        }

        pub fn moveMenu(app: *App, delta: i32) bool {
            if (comptime !@hasField(App, "monitor_menu")) return false;
            if (!app.monitor_menu.active) return false;
            switch (app.monitor_menu.screen) {
                .list => {
                    var buf: [monitor.max_monitors]monitor.menu.Row = undefined;
                    const filtered = monitor.menu.filterRows(app.monitor_menu.rows, app.input_runtime.edit_state.input.items, &buf);
                    if (filtered.len == 0) return false;
                    list_window.advanceSelectionWithin(
                        &app.monitor_menu.selected,
                        &app.monitor_menu.window_start,
                        filtered.len,
                        delta,
                        @intCast(@min(filtered.len, monitor.menu.max_list_rows)),
                    );
                },
                .detail => {
                    if (delta < 0) {
                        app.monitor_menu.detail_scroll -|= @intCast(-delta);
                    } else if (delta > 0) {
                        app.monitor_menu.detail_scroll +|= @intCast(delta);
                    }
                },
            }
            if (comptime @hasField(App, "shell")) app.shell.render_requests.request(.footer);
            return true;
        }

        pub fn enterMenuItem(app: *App) !bool {
            if (comptime !@hasField(App, "monitor_menu")) return false;
            if (!app.monitor_menu.active or app.monitor_menu.screen != .list) return false;
            var buf: [monitor.max_monitors]monitor.menu.Row = undefined;
            const filtered = monitor.menu.filterRows(app.monitor_menu.rows, app.input_runtime.edit_state.input.items, &buf);
            if (filtered.len == 0) return false;
            const idx = @min(app.monitor_menu.selected, filtered.len - 1);
            try app.monitor_menu.openDetail(app.alloc, filtered[idx].id);
            if (comptime @hasField(App, "shell")) app.shell.render_requests.request(.footer);
            return true;
        }

        pub fn backMenu(app: *App) bool {
            if (comptime !@hasField(App, "monitor_menu")) return false;
            if (!app.monitor_menu.active or app.monitor_menu.screen != .detail) return false;
            app.monitor_menu.closeDetail(app.alloc);
            if (comptime @hasField(App, "shell")) app.shell.render_requests.request(.footer);
            return true;
        }

        pub fn submitMenu(app: *App) !bool {
            if (comptime !@hasField(App, "monitor_menu")) return false;
            if (!app.monitor_menu.active) return false;
            switch (app.monitor_menu.screen) {
                .list => return enterMenuItem(app),
                .detail => {
                    const shown = agents.screenAgentOf(app);
                    if (comptime !@hasField(@TypeOf(shown.*), "monitors")) return false;
                    const id_owned = if (app.monitor_menu.open_id) |id| try app.alloc.dupe(u8, id) else return false;
                    defer app.alloc.free(id_owned);
                    const stopped = stopFromSlash(app, shown, id_owned);
                    app.monitor_menu.closeDetail(app.alloc);
                    try refreshMenuRows(app, shown);
                    if (comptime @hasField(App, "shell")) app.shell.render_requests.request(.footer);
                    if (stopped) {
                        const msg = try fmt_rt.allocPrint(app.alloc, "Monitor {s} stopped.", .{id_owned});
                        defer app.alloc.free(msg);
                        try app.writeDomainNotice(.{ .topic = "monitor", .tone = .neutral, .body = msg }, true);
                    }
                    return true;
                },
            }
        }

        fn tickMonitors(app: *App, agent: *AppAgent, now_ms: i64) void {
            const registry = &agent.monitors;
            followOpenSession(app, agent, registry);
            saveChange(app, agent, registry, now_ms);
            postRestartNote(app, agent, registry, now_ms);
            if (!registry.takePoll(now_ms)) return;
            const seen = registry.seen(app.alloc) catch |err| {
                debug_trace.logf("monitor", "event=poll_dropped reason={s}", .{@errorName(err)});
                return;
            };
            defer {
                for (seen) |item| item.deinit(app.alloc);
                app.alloc.free(seen);
            }
            for (seen) |item| poll(app, agent, registry, item, now_ms);
        }

        /// Follows `agent`'s open session. The monitors of one that closed stop,
        /// and one that opened, by launch, the picker, or `/resume`, gets the
        /// note of the monitors that were running, if any.
        fn followOpenSession(app: *App, agent: *AppAgent, registry: *monitor.Registry) void {
            const followed = registry.followSession(Session.activeSessionId(agent), agent.session_persistence.conversation) catch return;
            if (followed.departed) |departed| stopDeparted(app, agent, registry, departed);
            if (followed.opened) noteLeftRunning(app, agent);
        }

        /// Stops the monitors of a session that is no longer open, in the
        /// background so the loop never waits on a command. The departed
        /// session's record was already flushed before its writer lock closed,
        /// so this path never modifies disk after unlock (R3.6).
        fn stopDeparted(app: *App, agent: *AppAgent, registry: *monitor.Registry, departed: monitor.Registry.Departed) void {
            debug_trace.logf("monitor", "event=session_changed count={d}", .{departed.exec_ids.len});
            if (departed.session) |session| registry.alloc.free(session);
            const runtime = &agent.managed_executions;
            startBackgroundStops(runtime, registry.alloc, departed.exec_ids, "session_changed");
            writeNotice(app, agent, .{
                .topic = "monitor",
                .tone = .neutral,
                .body = "monitors of the earlier conversation were stopped",
            }, "notice_failed");
        }

        fn startBackgroundStops(runtime: *managed_execution.Runtime, alloc: std.mem.Allocator, exec_ids: [][]u8, reason: []const u8) void {
            runtime.startBackground(stopAll, .{ runtime, alloc, exec_ids, reason }) catch |err| {
                // No thread to stop them on: stop them here, once.
                debug_trace.logf("monitor", "event=stop_inline reason={s}", .{@errorName(err)});
                stopAll(runtime, alloc, exec_ids, reason);
            };
        }

        fn stopOneBackground(runtime: *managed_execution.Runtime, alloc: std.mem.Allocator, exec_id: []const u8, reason: []const u8) void {
            const ids = alloc.alloc([]u8, 1) catch {
                stopOneInline(runtime, alloc, exec_id, reason);
                return;
            };
            ids[0] = alloc.dupe(u8, exec_id) catch {
                alloc.free(ids);
                stopOneInline(runtime, alloc, exec_id, reason);
                return;
            };
            startBackgroundStops(runtime, alloc, ids, reason);
        }

        fn stopOneInline(runtime: *managed_execution.Runtime, alloc: std.mem.Allocator, exec_id: []const u8, reason: []const u8) void {
            var stopped = runtime.stop(alloc, exec_id, false) catch |err| {
                debug_trace.logf("monitor", "event=stop_failed exec_id={f} reason={s} err={s}", .{ monitor.traceId(exec_id), reason, @errorName(err) });
                return;
            };
            defer stopped.deinit(alloc);
            commitRead(runtime, exec_id, stopped.reservation_id);
        }

        /// Stops each backing execution and frees `exec_ids`. Runs on a background task.
        fn stopAll(runtime: *managed_execution.Runtime, alloc: std.mem.Allocator, exec_ids: [][]u8, reason: []const u8) void {
            defer {
                for (exec_ids) |id| alloc.free(id);
                alloc.free(exec_ids);
            }
            for (exec_ids) |exec_id| {
                var stopped = runtime.stop(alloc, exec_id, false) catch |err| {
                    debug_trace.logf("monitor", "event=stop_failed exec_id={f} reason={s} err={s}", .{ monitor.traceId(exec_id), reason, @errorName(err) });
                    continue;
                };
                defer stopped.deinit(alloc);
                commitRead(runtime, exec_id, stopped.reservation_id);
            }
        }

        fn saveChange(app: *App, agent: *AppAgent, registry: *monitor.Registry, now_ms: i64) void {
            if (!registry.hasUnsaved() or !registry.saveDue(now_ms)) return;
            const home = io_mod.homeDir() orelse return;
            const id = Session.activeSessionId(agent) orelse return;
            const change = (registry.takeChange(app.alloc) catch return) orelse return;
            defer change.deinit(app.alloc);
            saved.save(app.alloc, home, id, change.next_id, change.entries) catch |err| {
                debug_trace.logf("monitor", "event=record_save_failed err={s}", .{@errorName(err)});
                registry.markUnsaved();
                return;
            };
            debug_trace.logf("monitor", "event=record_saved count={d}", .{change.entries.len});
        }

        fn postRestartNote(app: *App, agent: *AppAgent, registry: *monitor.Registry, now_ms: i64) void {
            if (noticeTarget(agent == agents.screenAgentOf(app), scrollbackHandoffPending(app)) == .defer_handoff) return;
            const text = registry.takeRestartNote(now_ms) orelse return;
            const framed = event.frame(app.alloc, "fx", "restart", text, null) catch {
                registry.setRestartNote(text);
                return;
            };
            defer app.alloc.free(framed);
            app.postAgentMessage(agent, framed, .child, .report) catch |err| {
                debug_trace.logf("monitor", "event=restart_note_deferred err={s}", .{@errorName(err)});
                registry.setRestartNote(text);
                return;
            };
            registry.alloc.free(text);
            // The note reached the agent's queue: clear the old record and
            // stale pre-close logs when no live monitor runs, or flush live
            // monitors at once so a crash never replays the old record
            // (`tests/tla/monitor/MonitorRecords.tla` NoDuplicateNote).
            if (io_mod.homeDir()) |home| {
                if (Session.activeSessionId(agent)) |id| {
                    if (registry.count() == 0) {
                        saved.clear(app.alloc, home, id);
                        output_log.removeSession(app.alloc, home, id);
                    } else if (registry.takeChange(app.alloc) catch null) |change| {
                        defer change.deinit(app.alloc);
                        saved.save(app.alloc, home, id, change.next_id, change.entries) catch |err| {
                            debug_trace.logf("monitor", "event=record_save_failed err={s}", .{@errorName(err)});
                            registry.markUnsaved();
                        };
                    }
                }
            }
            writeNotice(app, agent, .{
                .topic = "monitor",
                .tone = .neutral,
                .body = "previous monitors were stopped when this session closed; the agent can start them again",
            }, "restart_notice_failed");
        }

        fn scrollbackHandoffPending(app: *App) bool {
            if (comptime @hasField(App, "shell") and @hasDecl(@FieldType(App, "shell"), "sessionScrollbackHandoffPending")) {
                return app.shell.sessionScrollbackHandoffPending();
            }
            return false;
        }

        fn writeNotice(app: *App, agent: *AppAgent, notice: types.SemanticNotice, err_event: []const u8) void {
            switch (noticeTarget(agent == agents.screenAgentOf(app), scrollbackHandoffPending(app))) {
                .visible_direct => app.writeDomainNotice(notice, true) catch |err|
                    debug_trace.logf("monitor", "event={s} err={s}", .{ err_event, @errorName(err) }),
                .hidden_visit => Agents.writeNoticeForAgent(app, agent, notice, true) catch |err|
                    debug_trace.logf("monitor", "event={s} err={s}", .{ err_event, @errorName(err) }),
                .defer_handoff => debug_trace.logf("monitor", "event=notice_deferred reason=scrollback_handoff", .{}),
            }
        }

        fn poll(app: *App, agent: anytype, registry: *monitor.Registry, item: monitor.Seen, now_ms: i64) void {
            // While fx is stopping for a Ctrl+G restart, leave reads untouched.
            if (agent.worker.stopsForRestart()) return;
            switch (item.kind) {
                .stream => pollStream(app, agent, registry, item, now_ms),
                .scheduled_command => pollScheduledCommand(app, agent, registry, item, now_ms),
                .reminder => pollReminder(app, agent, registry, item, now_ms),
            }
        }

        fn pollStream(app: *App, agent: anytype, registry: *monitor.Registry, item: monitor.Seen, now_ms: i64) void {
            const runtime = &agent.managed_executions;
            const state = runtime.stateFor(item.exec_id) orelse {
                // Its entry is gone, so nothing is left to read or stop.
                _ = registry.remove(item.id);
                debug_trace.logf("monitor", "event=stop id={f} reason=entry_gone", .{monitor.traceId(item.id)});
                return;
            };
            const ended = state != .running;
            const waiting = runtime.pendingOutputBytesFor(item.exec_id) orelse 0;
            const due = event.due(now_ms, item.last_event_ms, ended, monitor.gapMs());
            // Output is read each second so `monitor-N.log` keeps all of it and
            // `until` fires immediately even inside the 10-second gap.
            if (ended or waiting > 0 or (due and registry.hasPending(item.id))) {
                read(app, agent, registry, item, now_ms, due);
            }
        }

        fn pollScheduledCommand(app: *App, agent: anytype, registry: *monitor.Registry, item: monitor.Seen, now_ms: i64) void {
            const runtime = &agent.managed_executions;
            // 1. Settle any active scheduled run that has finished or timed out.
            if (item.exec_id.len > 0) {
                const state = runtime.stateFor(item.exec_id) orelse {
                    completeScheduledEntry(app, agent, registry, item.id, "", 1, false, now_ms);
                    return;
                };
                if (state != .running) {
                    var prepared = runtime.wait(app.alloc, item.exec_id, 0, null) catch |err| {
                        debug_trace.logf("monitor", "event=scheduled_read_deferred id={f} reason={s}", .{ monitor.traceId(item.id), @errorName(err) });
                        return;
                    };
                    defer prepared.deinit(app.alloc);
                    const timed_out = if (prepared.snapshot.error_name) |name|
                        std.mem.eql(u8, name, "TimeoutExpired")
                    else
                        false;
                    const exit_code = exitCodeOf(prepared.snapshot.state);
                    finishRead(app, agent, runtime, item.id, item.exec_id, prepared.reservation_id, prepared.snapshot.output_delta);
                    completeScheduledEntry(app, agent, registry, item.id, prepared.snapshot.output_delta, exit_code, timed_out, now_ms);
                    // Re-check if monitor ended during completion before launching another run.
                    if (!registry.contains(item.id)) return;
                }
            }

            // 2. Launch the next scheduled run when due (skipping overlap if still active).
            var launch = (registry.beginScheduledLaunch(app.alloc, item.id, now_ms) catch return) orelse return;
            defer launch.deinit(app.alloc);

            if (schedulePolicyDenialReason(app, agent, launch.command, &launch.run_config)) |reason| {
                revokeAndPost(app, agent, registry, item.id, reason, true);
                return;
            }

            var exec_id_buf: [64]u8 = undefined;
            const exec_id = runtime.generatedId(&exec_id_buf) catch |err| {
                debug_trace.logf("monitor", "event=scheduled_launch_failed id={f} err={s}", .{ monitor.traceId(item.id), @errorName(err) });
                return;
            };
            const cfg = launch.run_config.toInput();
            var prepared = runtime.startCaptured(app.alloc, .{
                .monitor_owned = true,
                .execution_id = exec_id,
                .command = launch.command,
                .cwd = cfg.cwd,
                .environment = cfg.environment,
                .authority = cfg.authority,
                .sandbox = cfg.sandbox,
                .identity = cfg.identity,
                .max_output_bytes = monitor.max_unread_output_bytes,
                .timeout_ms = monitor.runTimeoutMs(),
                .command_artifact_dir = cfg.command_artifact_dir,
                .yield_time_ms = 0,
            }) catch |err| {
                debug_trace.logf("monitor", "event=scheduled_launch_failed id={f} err={s}", .{ monitor.traceId(item.id), @errorName(err) });
                return;
            };
            defer prepared.deinit(app.alloc);
            cancelRead(runtime, exec_id, prepared.reservation_id);
            const attached = registry.attachScheduledExec(item.id, exec_id) catch false;
            if (!attached) {
                stopOneBackground(runtime, registry.alloc, exec_id, "removed_during_launch");
            }
        }

        fn completeScheduledEntry(
            app: *App,
            agent: anytype,
            registry: *monitor.Registry,
            mon_id: []const u8,
            output: []const u8,
            exit_code: i64,
            timed_out: bool,
            now_ms: i64,
        ) void {
            var reserved = agent.worker.reserveAgentMessage();
            defer if (reserved) agent.worker.releaseAgentMessage();

            var outcome = registry.completeScheduledRun(app.alloc, mon_id, output, exit_code, timed_out, now_ms, reserved) catch |err| {
                debug_trace.logf("monitor", "event=scheduled_complete_failed id={f} err={s}", .{ monitor.traceId(mon_id), @errorName(err) });
                return;
            };
            defer outcome.deinit(app.alloc);
            postOutcome(app, agent, registry, mon_id, outcome, true, &reserved);
        }

        fn pollReminder(app: *App, agent: anytype, registry: *monitor.Registry, item: monitor.Seen, now_ms: i64) void {
            const next_ms = item.next_run_ms orelse return;
            if (now_ms >= next_ms) {
                if (reminderPolicyDenialReason(app, agent, item.start_args_json)) |reason| {
                    revokeAndPost(app, agent, registry, item.id, reason, false);
                    return;
                }
            }
            var reserved = if (now_ms >= next_ms) agent.worker.reserveAgentMessage() else false;
            defer if (reserved) agent.worker.releaseAgentMessage();

            var outcome = registry.fireReminder(app.alloc, item.id, now_ms, reserved) catch |err| {
                debug_trace.logf("monitor", "event=reminder_failed id={f} err={s}", .{ monitor.traceId(item.id), @errorName(err) });
                return;
            };
            defer outcome.deinit(app.alloc);
            postOutcome(app, agent, registry, item.id, outcome, false, &reserved);
        }

        fn revokeAndPost(app: *App, agent: anytype, registry: *monitor.Registry, mon_id: []const u8, reason: []const u8, with_log: bool) void {
            var outcome = registry.revokeMonitor(app.alloc, mon_id, reason) catch return;
            defer outcome.deinit(app.alloc);
            var reserved = false;
            postOutcome(app, agent, registry, mon_id, outcome, with_log, &reserved);
        }

        fn postOutcome(
            app: *App,
            agent: anytype,
            registry: *monitor.Registry,
            mon_id: []const u8,
            outcome: monitor.IngestResult,
            with_log: bool,
            reserved: *bool,
        ) void {
            const runtime = &agent.managed_executions;
            switch (outcome) {
                .gone, .buffered => {},
                .skipped => |reason| {
                    if (reason != .blank and reason != .baseline_ok and reason != .unchanged) {
                        debug_trace.logf("monitor", "event=dropped id={f} reason={s}", .{ monitor.traceId(mon_id), @tagName(reason) });
                    }
                },
                .post_event => |ev| {
                    const file = if (with_log) outputFile(app, agent, mon_id) else null;
                    defer if (file) |path| app.alloc.free(path);
                    const framed = event.frame(app.alloc, ev.label, mon_id, ev.body, file) catch |err| {
                        debug_trace.logf("monitor", "event=post_failed id={f} reason={s}", .{ monitor.traceId(mon_id), @errorName(err) });
                        return;
                    };
                    defer app.alloc.free(framed);
                    reserved.* = false;
                    app.postAgentMessage(agent, framed, .child, .message) catch |err| {
                        debug_trace.logf("monitor", "event=post_failed id={f} reason={s}", .{ monitor.traceId(mon_id), @errorName(err) });
                        return;
                    };
                    debug_trace.logf("monitor", "event=event id={f} bytes={d} more_lines={d} ended=false", .{ monitor.traceId(mon_id), ev.body.len, ev.more_lines });
                },
                .post_final => |ev| {
                    const file = if (with_log) outputFile(app, agent, mon_id) else null;
                    defer if (file) |path| app.alloc.free(path);
                    const framed = event.frame(app.alloc, ev.label, mon_id, ev.body, file) catch |err| {
                        debug_trace.logf("monitor", "event=post_failed id={f} reason={s}", .{ monitor.traceId(mon_id), @errorName(err) });
                        if (ev.stop_exec_id) |exec_id| stopOneBackground(runtime, registry.alloc, exec_id, @tagName(ev.reason));
                        return;
                    };
                    defer app.alloc.free(framed);
                    app.postAgentMessage(agent, framed, .child, .report) catch |err| {
                        debug_trace.logf("monitor", "event=post_failed id={f} reason={s}", .{ monitor.traceId(mon_id), @errorName(err) });
                    };
                    debug_trace.logf("monitor", "event=event id={f} bytes={d} more_lines={d} ended=true", .{ monitor.traceId(mon_id), ev.body.len, ev.more_lines });
                    debug_trace.logf("monitor", "event=stop id={f} reason={s}", .{ monitor.traceId(mon_id), @tagName(ev.reason) });
                    if (ev.stop_exec_id) |exec_id| {
                        stopOneBackground(runtime, registry.alloc, exec_id, @tagName(ev.reason));
                    }
                },
            }
        }

        fn exitCodeOf(state: managed_execution.SnapshotState) i64 {
            return switch (state) {
                .completed => |status| statusExitCode(status),
                .stopped => |status| if (status) |known| statusExitCode(known) else 1,
                .running, .lost => 1,
            };
        }

        fn statusExitCode(status: command_contract.CommandStatus) i64 {
            return switch (status) {
                .exit_code => |code| code,
                .signal => |sig| 128 + @as(i64, sig),
                .finished => 0,
                .indeterminate => 1,
            };
        }

        fn reminderPolicyDenialReason(app: *App, agent: *AppAgent, start_args_json: ?[]const u8) ?[]const u8 {
            if (comptime !@hasField(App, "permission_engine")) return null;
            if (app_permission_runtime.Runtime(App).modeOf(app, agent) == .yolo) return null;
            if (permissions.rulesHideTool(app.permission_engine.rules, "monitor")) {
                return "permission rule now denies this monitor";
            }
            if (start_args_json) |args_json| {
                if (comptime @hasDecl(@TypeOf(agent.session), "snapshotPermissionState")) {
                    if (agent.session.snapshotPermissionState(app.alloc) catch null) |state_val| {
                        var state = state_val;
                        defer state.deinit(app.alloc);
                        if (state.rules.items.len > 0) {
                            var key_arena_state = std.heap.ArenaAllocator.init(app.alloc);
                            defer key_arena_state.deinit();
                            const workspace = if (comptime @hasField(App, "workspace_root")) app.workspace_root else "";
                            const key = tool_admission.monitorReminderStateKey(key_arena_state.allocator(), workspace, args_json) catch null;
                            if (key) |resolved| {
                                if (session_permission_state.decide(state, resolved) == .deny) {
                                    return "permission rule now denies this monitor";
                                }
                            }
                        }
                    }
                }
            }
            return null;
        }

        fn schedulePolicyDenialReason(
            app: *App,
            agent: *AppAgent,
            command: []const u8,
            run_cfg: *const monitor.StoredRunConfig,
        ) ?[]const u8 {
            if (reminderPolicyDenialReason(app, agent, null)) |reason| return reason;
            const fp = managed_execution.admittedFingerprint(run_cfg.authority);
            if (comptime @hasField(App, "permission_engine")) {
                if (app_permission_runtime.Runtime(App).modeOf(app, agent) != .yolo) {
                    const target = fmt_rt.allocPrint(app.alloc, "{s}::{s}", .{ fp.resolved_cwd, command }) catch null;
                    defer if (target) |text| app.alloc.free(text);
                    if (target) |text| {
                        const decision = permissions.ruleDecisionFor(
                            app.alloc,
                            app.permission_engine.rules,
                            if (comptime @hasField(App, "workspace_root")) app.workspace_root else fp.resolved_cwd,
                            "run_command",
                            text,
                            .command_cwd,
                        ) catch .none;
                        if (decision == .deny) return "permission rule now denies this monitor";
                    }
                    if (comptime @hasDecl(@TypeOf(agent.session), "snapshotPermissionState")) {
                        if (agent.session.snapshotPermissionState(app.alloc) catch null) |state_val| {
                            var state = state_val;
                            defer state.deinit(app.alloc);
                            if (state.rules.items.len > 0) {
                                var key_arena_state = std.heap.ArenaAllocator.init(app.alloc);
                                defer key_arena_state.deinit();
                                const key_arena = key_arena_state.allocator();
                                const scheduled_ctx: command_admission.CommandContext = .{
                                    .command = fp.command,
                                    .resolved_cwd = fp.resolved_cwd,
                                    .target_os = fp.target_os,
                                    .environment = fp.environment,
                                    .execution_mode = fp.execution_mode,
                                    .placement = fp.placement,
                                    .placement_profile = fp.placement_profile,
                                    .sandbox = if (run_cfg.sandbox) |*sb| sb else null,
                                    .monitor_kind = fp.monitor_kind,
                                    .monitor_every = fp.monitor_every,
                                };
                                // Check both the schedule-bound key and the base command key so
                                // either `/permissions remember deny monitor ...` or
                                // `/permissions remember deny shell ...` stops the schedule.
                                if (tool_admission.commandStateKeyForContext(key_arena, scheduled_ctx) catch null) |resolved| {
                                    if (session_permission_state.decide(state, resolved) == .deny) {
                                        return "permission rule now denies this monitor";
                                    }
                                }
                                var base_ctx = scheduled_ctx;
                                base_ctx.monitor_kind = .none;
                                base_ctx.monitor_every = null;
                                if (tool_admission.commandStateKeyForContext(key_arena, base_ctx) catch null) |resolved| {
                                    if (session_permission_state.decide(state, resolved) == .deny) {
                                        return "permission rule now denies this monitor";
                                    }
                                }
                            }
                        }
                    }
                }
            }
            if (run_cfg.environment == .user) {
                if (shell_snapshot.processOwner().approvalEpoch() != run_cfg.shell_grant_epoch) {
                    return "shell startup files changed";
                }
            }
            if (comptime @hasField(App, "sandbox_policy")) {
                var arena_state = std.heap.ArenaAllocator.init(app.alloc);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                var cur_placement: command_environment.Placement = .local;
                var cur_profile: ?[]const u8 = null;
                if (app.sandbox_policy) |policy| {
                    const placed = policy.place(
                        arena,
                        if (comptime @hasField(App, "workspace_root")) app.workspace_root else fp.resolved_cwd,
                        command,
                        null,
                        null,
                    ) catch return "sandbox placement changed";
                    cur_placement = placed.placement;
                    cur_profile = placed.profile;
                }
                if (!command_admission.keepsPlacement(fp, cur_placement, cur_profile)) {
                    return "sandbox placement changed";
                }
            }
            return null;
        }

        /// Reads new command output, logs it to `monitor-N.log`, runs `Registry.ingest`,
        /// and posts any resulting event directly to the worker's mail queue.
        fn read(app: *App, agent: anytype, registry: *monitor.Registry, item: monitor.Seen, now_ms: i64, due: bool) void {
            const runtime = &agent.managed_executions;
            var prepared = runtime.wait(app.alloc, item.exec_id, 0, null) catch |err| {
                debug_trace.logf("monitor", "event=read_deferred id={f} reason={s}", .{ monitor.traceId(item.id), @errorName(err) });
                return;
            };
            defer prepared.deinit(app.alloc);

            const running = prepared.snapshot.state == .running;
            // Reserve a `.message` queue slot when an ordinary event may post;
            // terminal events (`.report`) never need a `.message` slot, and the
            // defer releases the slot if `ingest` did not use it.
            var reserved = if (running and due) agent.worker.reserveAgentMessage() else false;
            defer if (reserved) agent.worker.releaseAgentMessage();

            var outcome = registry.ingest(
                app.alloc,
                item.id,
                prepared.snapshot.output_delta,
                prepared.snapshot.state,
                now_ms,
                due,
                reserved,
            ) catch |err| {
                cancelRead(runtime, item.exec_id, prepared.reservation_id);
                debug_trace.logf("monitor", "event=read_deferred id={f} reason={s}", .{ monitor.traceId(item.id), @errorName(err) });
                return;
            };
            defer outcome.deinit(app.alloc);

            switch (outcome) {
                .gone => cancelRead(runtime, item.exec_id, prepared.reservation_id),
                .buffered => finishRead(app, agent, runtime, item.id, item.exec_id, prepared.reservation_id, prepared.snapshot.output_delta),
                .skipped => |reason| {
                    finishRead(app, agent, runtime, item.id, item.exec_id, prepared.reservation_id, prepared.snapshot.output_delta);
                    if (reason != .blank) {
                        debug_trace.logf("monitor", "event=dropped id={f} reason={s}", .{ monitor.traceId(item.id), @tagName(reason) });
                    }
                },
                .post_event => |ev| {
                    finishRead(app, agent, runtime, item.id, item.exec_id, prepared.reservation_id, prepared.snapshot.output_delta);
                    const file = outputFile(app, agent, item.id);
                    defer if (file) |path| app.alloc.free(path);
                    const framed = event.frame(app.alloc, ev.label, item.id, ev.body, file) catch |err| {
                        debug_trace.logf("monitor", "event=post_failed id={f} reason={s}", .{ monitor.traceId(item.id), @errorName(err) });
                        return;
                    };
                    defer app.alloc.free(framed);
                    // `postAgentMessage` consumes the reserved `.message` slot.
                    reserved = false;
                    app.postAgentMessage(agent, framed, .child, .message) catch |err| {
                        debug_trace.logf("monitor", "event=post_failed id={f} reason={s}", .{ monitor.traceId(item.id), @errorName(err) });
                        return;
                    };
                    debug_trace.logf("monitor", "event=event id={f} bytes={d} more_lines={d} ended=false", .{ monitor.traceId(item.id), ev.body.len, ev.more_lines });
                },
                .post_final => |ev| {
                    finishRead(app, agent, runtime, item.id, item.exec_id, prepared.reservation_id, prepared.snapshot.output_delta);
                    const file = outputFile(app, agent, item.id);
                    defer if (file) |path| app.alloc.free(path);
                    const framed = event.frame(app.alloc, ev.label, item.id, ev.body, file) catch |err| {
                        debug_trace.logf("monitor", "event=post_failed id={f} reason={s}", .{ monitor.traceId(item.id), @errorName(err) });
                        if (ev.stop_exec_id) |exec_id| stopOneBackground(runtime, registry.alloc, exec_id, @tagName(ev.reason));
                        return;
                    };
                    defer app.alloc.free(framed);
                    // Terminal events post as `.report` so they are never refused by
                    // `agent_frame.queue_cap` and never steal subagent `.message` slots.
                    app.postAgentMessage(agent, framed, .child, .report) catch |err| {
                        debug_trace.logf("monitor", "event=post_failed id={f} reason={s}", .{ monitor.traceId(item.id), @errorName(err) });
                    };
                    debug_trace.logf("monitor", "event=event id={f} bytes={d} more_lines={d} ended=true", .{ monitor.traceId(item.id), ev.body.len, ev.more_lines });
                    debug_trace.logf("monitor", "event=stop id={f} reason={s}", .{ monitor.traceId(item.id), @tagName(ev.reason) });
                    if (ev.stop_exec_id) |exec_id| {
                        stopOneBackground(runtime, registry.alloc, exec_id, @tagName(ev.reason));
                    }
                },
            }
        }

        /// The path of the file that holds everything monitor `id` printed, or
        /// null when the session or the profile folder is unknown.
        fn outputFile(app: *App, agent: *AppAgent, id: []const u8) ?[]u8 {
            const home = io_mod.homeDir() orelse return null;
            const session = Session.activeSessionId(agent) orelse return null;
            return output_log.filePath(app.alloc, home, session, id) catch null;
        }

        fn logOutput(app: *App, agent: *AppAgent, id: []const u8, output: []const u8) void {
            if (output.len == 0) return;
            const home = io_mod.homeDir() orelse return;
            const session = Session.activeSessionId(agent) orelse return;
            output_log.append(app.alloc, home, session, id, output) catch |err|
                debug_trace.logf("monitor", "event=log_failed id={f} err={s}", .{ monitor.traceId(id), @errorName(err) });
        }

        /// Gives a read's output back to the entry, so a later read carries it.
        fn cancelRead(runtime: *managed_execution.Runtime, exec_id: []const u8, reservation_id: u64) void {
            runtime.cancelDelivery(exec_id, reservation_id) catch |err|
                debug_trace.logf("monitor", "event=cancel_failed exec_id={f} err={s}", .{ monitor.traceId(exec_id), @errorName(err) });
        }

        /// Writes a read's output to `monitor-N.log`, then commits the reservation on
        /// the backing execution so the file never records a read twice.
        fn finishRead(app: *App, agent: *AppAgent, runtime: *managed_execution.Runtime, mon_id: []const u8, exec_id: []const u8, reservation_id: u64, output: []const u8) void {
            logOutput(app, agent, mon_id, output);
            commitRead(runtime, exec_id, reservation_id);
        }

        /// Takes a read's output off the entry once kept.
        fn commitRead(runtime: *managed_execution.Runtime, exec_id: []const u8, reservation_id: u64) void {
            runtime.commitDelivery(exec_id, reservation_id) catch |err|
                debug_trace.logf("monitor", "event=commit_failed exec_id={f} err={s}", .{ monitor.traceId(exec_id), @errorName(err) });
        }
    };
}

test "agentRunsMonitors allows open first and launched instances and excludes subagents and closed first" {
    try std.testing.expect(agentRunsMonitors(true, .instance, true, true));
    try std.testing.expect(agentRunsMonitors(true, .instance, false, true));
    try std.testing.expect(agentRunsMonitors(true, .instance, false, false));
    try std.testing.expect(!agentRunsMonitors(true, .instance, true, false));
    try std.testing.expect(!agentRunsMonitors(true, .subagent, false, true));
    try std.testing.expect(!agentRunsMonitors(false, .instance, true, true));
    try std.testing.expect(!agentRunsMonitors(false, .instance, false, true));
}

test "noticeTarget routes visible notices directly, hidden notices via visitScreen, and defers during scrollback handoff" {
    try std.testing.expectEqual(NoticeRoute.visible_direct, noticeTarget(true, false));
    try std.testing.expectEqual(NoticeRoute.visible_direct, noticeTarget(true, true));
    try std.testing.expectEqual(NoticeRoute.hidden_visit, noticeTarget(false, false));
    try std.testing.expectEqual(NoticeRoute.defer_handoff, noticeTarget(false, true));
}

test "Activity stream elapsed and reminder countdown change on the same boundary" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var item: monitor.menu.Row = .{
        .kind = .stream,
        .id = try arena.dupe(u8, "monitor-1"),
        .label = try arena.dupe(u8, "date"),
        .body = try arena.dupe(u8, "date"),
        .started_ms = 1750,
    };
    const before = app_agents_runtime.ActivityClock.init(2999);
    const after = app_agents_runtime.ActivityClock.init(3000);
    const stream = try activityMonitor(arena, item, before);
    try std.testing.expectEqualStrings("monitor-1", stream.row.name);
    try std.testing.expectEqualStrings("date", stream.row.title);
    try std.testing.expectEqualStrings("running", stream.row.state);
    try std.testing.expectEqualStrings("1s", stream.row.duration);
    try std.testing.expect(stream.ticking);
    try std.testing.expectEqualStrings("2s", (try activityMonitor(arena, item, after)).row.duration);

    // An explicit label can be identical to the generated label.
    item.explicit_label = true;
    item.kind = .scheduled_command;
    item.every = try arena.dupe(u8, "30s");
    item.next_run_ms = 4200;
    const waiting = try activityMonitor(arena, item, before);
    try std.testing.expectEqualStrings("date", waiting.row.name);
    try std.testing.expectEqualStrings("waiting", waiting.row.state);
    try std.testing.expectEqualStrings("every 30s", waiting.row.duration);
    try std.testing.expectEqualStrings("next in 3s", waiting.work.status);
    item.exec_active = true;
    const running = try activityMonitor(arena, item, after);
    try std.testing.expectEqualStrings("running", running.row.state);
    try std.testing.expectEqualStrings("running", running.work.status);
    try std.testing.expectEqualStrings("every 30s", running.row.duration);
    try std.testing.expect(!running.ticking);
    item.kind = .reminder;
    const reminder = try activityMonitor(arena, item, after);
    try std.testing.expectEqualStrings("waiting", reminder.row.state);
    try std.testing.expectEqualStrings("next in 2s", reminder.work.status);
    try std.testing.expectEqualStrings("every 30s", reminder.row.duration);
}
