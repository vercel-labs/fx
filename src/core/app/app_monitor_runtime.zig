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
const mem_utils = @import("../shared/mem_utils.zig");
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
const app_monitor_actions = @import("app_monitor_actions.zig");
const app_permission_runtime = @import("app_permission_runtime.zig");
const app_session_runtime = @import("app_session_runtime.zig");
const monitor_menu_presentation = @import("../../ui/footer/monitor_menu_presentation.zig");
const picker_presentation = @import("../../ui/footer/picker_presentation.zig");
const types = @import("../shared/types.zig");

const render_input = @import("../../ui/footer/render_input.zig");
const event = monitor.event;
const saved = monitor.saved;
const output_log = monitor.output_log;

pub const ActivityMonitor = struct {
    row: render_input.AgentsMenuRow,
    work: render_input.ActivityWork,
    ticking: bool,
    ended: bool,
};

fn activityMonitor(arena: std.mem.Allocator, item: monitor.menu.Row, clock: app_agents_runtime.ActivityClock) !ActivityMonitor {
    const events = try arena.print("{d}/{d}", .{ item.events_emitted, monitor.max_events });
    const executing = switch (item.kind) {
        .stream => true,
        .scheduled_command => item.run_active,
        .reminder => false,
    };
    const state: []const u8 = switch (item.status) {
        .running => if (executing) "running" else "waiting",
        .paused, .stopping, .ended => @tagName(item.status),
    };
    const elapsed = item.kind == .stream and item.status == .running and item.started_at_ms > 0;
    const duration = if (item.status == .ended)
        ""
    else if (elapsed)
        try app_agents_runtime.activityTime(arena, clock.elapsed(item.started_at_ms))
    else if (item.every) |interval|
        try arena.print("every {s}", .{interval})
    else
        "";
    const remaining = if (!executing and item.status == .running) clock.remaining(item.next_run_ms orelse 0) else 0;
    const preview_status = if (remaining > 0) try arena.print("next in {d}s", .{remaining}) else state;
    var facts: std.ArrayList(render_input.ActivityWork.Fact) = .empty;
    if (item.status == .ended) {
        var reason_buf: [128]u8 = undefined;
        const reason = try arena.dupe(u8, monitor.menu.formatStopReason(&reason_buf, item));
        try facts.append(arena, .{ .label = "reason", .value = reason });
    } else if (item.stop_detail) |detail| try facts.append(arena, .{ .label = "reason", .value = detail });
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
        .ticking = elapsed or remaining > 0,
        .ended = item.status == .ended,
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

/// Whether `agent` may run monitors: every open top-level TUI instance does
/// (first instance while `first_open`, and every launched `.instance`), while
/// subagents and a closed first instance never do.
pub fn agentRunsMonitors(monitor_enabled: bool, role: agents.Role, is_first_instance: bool, first_open: bool) bool {
    return monitor_enabled and role == .instance and (!is_first_instance or first_open);
}

/// How a monitor domain notice should reach an instance's transcript.
pub const NoticeRoute = enum { visible_direct, hidden_visit, defer_handoff };

pub fn noticeTarget(is_visible: bool, scrollback_handoff_pending: bool) NoticeRoute {
    if (is_visible) return .visible_direct;
    return if (scrollback_handoff_pending) .defer_handoff else .hidden_visit;
}

/// Pure cadence rule for live elapsed/countdown redraws: once per second only
/// while the `/monitor` menu is open and displaying at least one monitor.
pub fn menuTimeRefreshDue(active: bool, row_count: usize, now_ms: i64, last_refresh_ms: i64) bool {
    if (!active or row_count == 0) return false;
    return monitor.event.pollDue(now_ms, last_refresh_ms, monitor.menu.live_refresh_interval_ms);
}

pub fn Runtime(comptime App: type) type {
    return struct {
        const AppAgent = @FieldType(App, "main_agent");
        const has_menu = monitor.supported and @hasField(App, "monitor_menu");
        const Agents = app_agents_runtime.Runtime(App);
        const Session = app_session_runtime.Runtime(App);

        fn restoreSession(app: *App, agent: *AppAgent) void {
            const home = io_mod.homeDir() orelse return;
            const id = Session.activeSessionId(agent) orelse return;
            const registry = &agent.monitors;
            const max_log = output_log.maxMonitorNumber(app.alloc, home, id);
            if (max_log > 0) registry.raiseNextId(max_log +| 1);
            var status = saved.loadStatus(app.alloc, home, id);
            switch (status) {
                .missing => return,
                .unreadable => |err| {
                    registry.setReadOnlyRecord(true);
                    const msg = fmt_rt.allocPrint(app.alloc, "ignored unreadable or oversized monitor record ({s})", .{@errorName(err)}) catch return;
                    defer mem_utils.free(app.alloc, msg);
                    writeNotice(app, agent, .{ .topic = "monitor", .tone = .warning, .body = msg }, "restore_notice_failed");
                    return;
                },
                .malformed => {
                    // Preserve malformed record untouched on disk.
                    registry.setReadOnlyRecord(true);
                    writeNotice(app, agent, .{
                        .topic = "monitor",
                        .tone = .warning,
                        .body = "ignored malformed monitor record for this session",
                    }, "restore_notice_failed");
                    return;
                },
                .unsupported_version => |ver| {
                    // R3.5: open newer format read-only and never rewrite it.
                    registry.setReadOnlyRecord(true);
                    const msg = fmt_rt.allocPrint(app.alloc, "saved monitor snapshot uses newer format v{d}; opened read-only without restoring", .{ver}) catch return;
                    defer mem_utils.free(app.alloc, msg);
                    writeNotice(app, agent, .{ .topic = "monitor", .tone = .warning, .body = msg }, "restore_notice_failed");
                    return;
                },
                .session_mismatch => {
                    registry.setReadOnlyRecord(true);
                    writeNotice(app, agent, .{
                        .topic = "monitor",
                        .tone = .warning,
                        .body = "ignored monitor snapshot belonging to another session",
                    }, "restore_notice_failed");
                    return;
                },
                .loaded => |*loaded| {
                    defer loaded.deinit();
                    registry.raiseNextId(loaded.next_id);
                    registry.restoreRecent(loaded.recent) catch |err| {
                        registry.setReadOnlyRecord(true);
                        reportSaveFailure(app, agent, err);
                        return;
                    };
                    if (loaded.format == .legacy) {
                        if (loaded.entries.len == 0) return;
                        const text = saved.note(registry.alloc, loaded.entries) catch return;
                        registry.setRestartNote(text);
                        debug_trace.logf("monitor", "event=restart_noted count={d}", .{loaded.entries.len});
                        return;
                    }
                    var batch: RestoreBatch = .{};
                    defer batch.deinit();
                    for (loaded.entries) |entry| {
                        batch.restoreOne(app, agent, entry) catch |err| {
                            batch.failed = true;
                            debug_trace.logf("monitor", "event=restore_failed id={s} err={s}", .{ monitor.traceId(entry.id), @errorName(err) });
                        };
                    }
                    batch.finish(app, agent, home, id);
                },
            }
        }

        // No stream may launch until every entry is present and the complete
        // snapshot records the pending launches (MonitorRecovery.tla).
        const RestoreBatch = struct {
            const Pending = struct { entry: saved.Entry, config: monitor.StoredRunConfig };
            pending: [monitor.max_monitors]Pending = undefined,
            count: usize = 0,
            restored: usize = 0,
            paused: usize = 0,
            reason: []const u8 = "",
            changed: bool = false,
            failed: bool = false,

            fn deinit(self: *RestoreBatch) void {
                for (self.pending[0..self.count]) |*pending| pending.config.deinit();
            }

            fn notePause(self: *RestoreBatch, reason: []const u8) void {
                self.paused += 1;
                self.reason = reason;
            }

            fn restoreOne(self: *RestoreBatch, app: *App, agent: *AppAgent, entry: saved.Entry) !void {
                const registry = &agent.monitors;
                const workspace = if (comptime @hasField(App, "workspace_root")) app.workspace_root else "";
                const plan = saved.planPreAdmission(.snapshot, entry, workspace, registry.contains(entry.id), monitor.max_events);
                var arena = std.heap.ArenaAllocator.init(app.alloc);
                defer arena.deinit();
                var config: ?monitor.RunConfigInput = null;
                const hold: ?saved.PauseKind = switch (plan) {
                    .skip_exhausted, .skip_invalid, .route_to_agent => {
                        self.changed = true;
                        debug_trace.logf("monitor", "event=restore_skipped id={s} reason={s}", .{ monitor.traceId(entry.id), @tagName(plan) });
                        return;
                    },
                    .keep_paused => |why| why,
                    .needs_admission => switch (app_monitor_actions.Runtime(App).admit(app, agent, arena.allocator(), entry)) {
                        .refused => |denial| denial.reason,
                        .reminder => null,
                        .command => |cfg| blk: {
                            config = cfg;
                            break :blk null;
                        },
                    },
                };
                if (hold) |why| {
                    const reason = if (why == .already_paused) entry.pause_reason orelse "paused" else saved.defaultPauseReason(why, entry.kind);
                    try registry.restoreEntry(entry, null, reason);
                    if (!entry.paused) self.changed = true;
                    self.notePause(reason);
                    debug_trace.logf("monitor", "event=restore_paused id={s} reason={s}", .{ monitor.traceId(entry.id), @tagName(why) });
                } else if (entry.kind == .stream) {
                    if (self.count == self.pending.len) return error.TooManyMonitors;
                    var owned = try monitor.StoredRunConfig.cloneFrom(app.alloc, config orelse return error.MissingRunConfig);
                    errdefer owned.deinit();
                    try registry.restoreEntry(entry, null, null);
                    self.pending[self.count] = .{ .entry = entry, .config = owned };
                    self.count += 1;
                } else {
                    try registry.restoreEntry(entry, config, null);
                    self.noteRestored(entry);
                }
            }

            fn noteRestored(self: *RestoreBatch, entry: saved.Entry) void {
                self.restored += 1;
                debug_trace.logf("monitor", "event=restored id={s} kind={s} events_emitted={d}", .{ monitor.traceId(entry.id), @tagName(entry.kind.?), entry.events_emitted });
            }

            fn saveBeforeLaunch(self: *RestoreBatch, app: *App, agent: *AppAgent, home: []const u8, id: []const u8) ?[]const u8 {
                const registry = &agent.monitors;
                if (self.failed) {
                    registry.setReadOnlyRecord(true);
                    return "restore incomplete; original snapshot preserved";
                }
                if (!self.changed and self.count == 0) return null;
                registry.markUnsaved();
                const attempts = if (self.count > 0) monitor.stop_save_max_attempts else 1;
                switch (registry.persistNow(app.alloc, home, id, attempts)) {
                    .saved => return null,
                    .failed => |err| {
                        debug_trace.logf("monitor", "event=record_save_failed err={s}", .{@errorName(err)});
                        if (registry.noteSaveFailed()) reportSaveFailure(app, agent, err);
                        return "could not save in-flight state";
                    },
                    .read_only, .skipped, .unsaved_session => return "could not confirm snapshot write before restart",
                }
            }

            fn finish(self: *RestoreBatch, app: *App, agent: *AppAgent, home: []const u8, id: []const u8) void {
                const registry = &agent.monitors;
                const runtime = &agent.managed_executions;
                const hold = self.saveBeforeLaunch(app, agent, home, id);
                var launch_failed = false;
                for (self.pending[0..self.count]) |*pending| {
                    const entry = pending.entry;
                    if (hold) |reason| {
                        registry.pauseItem(entry.id, reason, true);
                        self.notePause(reason);
                        continue;
                    }
                    var exec_id_buf: [64]u8 = undefined;
                    const exec_id = monitor.launchCommand(runtime, app.alloc, &exec_id_buf, entry.command, pending.config.toInput(), .{ .output = .{ .registry = registry, .id = entry.id, .until = entry.until } }) catch |err| {
                        debug_trace.logf("monitor", "event=stream_restore_launch_failed id={s} err={s}", .{ monitor.traceId(entry.id), @errorName(err) });
                        registry.pauseItem(entry.id, "command failed to restart", true);
                        self.notePause("command failed to restart");
                        launch_failed = true;
                        continue;
                    };
                    if (!(registry.attachStreamExec(entry.id, exec_id) catch false)) {
                        stopOneBackground(runtime, registry.alloc, exec_id, "removed_during_restore");
                        continue;
                    }
                    self.noteRestored(entry);
                }
                if (launch_failed) _ = registry.persistNow(app.alloc, home, id, 1);
                if (self.paused > 0) {
                    const msg = fmt_rt.allocPrint(app.alloc, "paused {d} saved {s} ({s})", .{
                        self.paused,                                                      if (self.paused == 1) "monitor" else "monitors",
                        if (self.paused > 1) "see /monitor for details" else self.reason,
                    }) catch return;
                    defer mem_utils.free(app.alloc, msg);
                    writeNotice(app, agent, .{ .topic = "monitor", .tone = .warning, .body = msg }, "restore_notice_failed");
                }
                if (self.restored > 0) {
                    const msg = fmt_rt.allocPrint(app.alloc, "restored {d} saved {s}", .{ self.restored, if (self.restored == 1) "monitor" else "monitors" }) catch return;
                    defer mem_utils.free(app.alloc, msg);
                    writeNotice(app, agent, .{ .topic = "monitor", .tone = .neutral, .body = msg }, "restore_notice_failed");
                }
            }
        };

        /// Evaluates automatic-upgrade readiness for `agent`'s monitors without
        /// blocking I/O or user prompts (R2.1). Re-runs exact noninteractive
        /// readmission (`app_agent_runtime.monitorStartReadmissionOutcome`) with
        /// the saved workspace and sandbox placement for every active stream so
        /// arbitrary commands are never treated as restart-safe from text alone.
        pub fn upgradeCandidates(
            app: *App,
            agent: *AppAgent,
            alloc: std.mem.Allocator,
        ) std.mem.Allocator.Error!monitor.UpgradeCandidateSnapshot {
            if (comptime @hasDecl(App, "runsMonitors")) {
                if (!app.runsMonitors(agent)) {
                    return if (agent.monitors.count() > 0)
                        .{ .block_reason = .unsafe_stream }
                    else
                        .{};
                }
            }
            var sid_buf: [64]u8 = undefined;
            var saved_sid: ?[]const u8 = null;
            if (comptime @hasField(@TypeOf(agent.session_persistence), "write_mutex")) {
                const io = io_mod.getIo();
                agent.session_persistence.write_mutex.lockUncancelable(io);
                defer agent.session_persistence.write_mutex.unlock(io);
                if (Session.savedSessionId(agent)) |sid| {
                    if (sid.len > 0 and sid.len <= sid_buf.len) {
                        @memcpy(sid_buf[0..sid.len], sid);
                        saved_sid = sid_buf[0..sid.len];
                    }
                }
            } else if (Session.savedSessionId(agent)) |sid| {
                if (sid.len > 0 and sid.len <= sid_buf.len) {
                    @memcpy(sid_buf[0..sid.len], sid);
                    saved_sid = sid_buf[0..sid.len];
                }
            }

            var storage = std.heap.ArenaAllocator.init(alloc);
            defer storage.deinit();
            const streams = try agent.monitors.snapshotActiveStreamsForUpgrade(&storage);
            const current_workspace = if (comptime @hasField(App, "workspace_root")) app.workspace_root else "";
            const has_home = io_mod.homeDir() != null;
            for (streams) |stream| {
                const verified = has_home and stream.attached and streamCanReadmitForUpgrade(app, agent, current_workspace, stream.entry);
                _ = agent.monitors.setRestartSafe(stream.entry.id, verified);
            }
            return agent.monitors.upgradeCandidateSnapshot(alloc, saved_sid);
        }

        fn streamCanReadmitForUpgrade(
            app: *App,
            agent: *AppAgent,
            current_workspace: []const u8,
            entry: saved.Entry,
        ) bool {
            if (entry.placement == null or entry.events_emitted >= monitor.max_events) return false;
            const saved_ws = entry.workspace_root orelse return false;
            if (saved_ws.len == 0 or !std.mem.eql(u8, saved_ws, current_workspace)) return false;
            var adm_arena_state = std.heap.ArenaAllocator.init(app.alloc);
            defer adm_arena_state.deinit();
            const adm_arena = adm_arena_state.allocator();
            return app_monitor_actions.Runtime(App).admit(app, agent, adm_arena, entry) == .command;
        }

        /// Flushes any unsaved monitor record change for `agent`'s `session_id`
        /// right before `closeV2Session` releases its exclusive writer lock
        /// (R3.6). Synchronously stops active stream commands (draining final
        /// output to `monitor-N.log` and marking `in_flight = false` on confirmed
        /// stop for safe restart) and interrupts active scheduled runs while
        /// keeping `in_flight = true` (result unknown).
        pub fn flushForClose(app: *App, agent: *AppAgent, session_id: []const u8) void {
            if (comptime !monitor.supported) return;
            const home = io_mod.homeDir() orelse return;
            const registry = &agent.monitors;
            defer registry.releaseSession(session_id);
            if (registry.isReadOnlyRecord()) return;

            const active_execs = registry.snapshotActiveExecsForClose(app.alloc) catch &.{};
            defer {
                for (active_execs) |entry| entry.deinit(app.alloc);
                if (active_execs.len > 0) mem_utils.free(app.alloc, active_execs);
            }
            const runtime = &agent.managed_executions;
            for (active_execs) |entry| {
                if (runtime.stop(app.alloc, entry.exec_id, false)) |stopped_val| {
                    var stopped = stopped_val;
                    defer stopped.deinit(app.alloc);
                    syncLog(app, agent, entry.id, &stopped.snapshot);
                    commitRead(runtime, entry.exec_id, stopped.reservation_id);
                    const confirmed = stopped.snapshot.state == .completed or stopped.snapshot.state == .stopped;
                    if (entry.kind == .stream and confirmed) {
                        registry.markStreamStoppedForClose(entry.id);
                    } else {
                        registry.clearExecKeepingInFlight(entry.id);
                    }
                } else |err| {
                    debug_trace.logf("monitor", "event=close_stop_failed id={s} err={s}", .{ monitor.traceId(entry.id), @errorName(err) });
                    registry.clearExecKeepingInFlight(entry.id);
                }
            }

            if (registry.hasUnsaved()) {
                switch (registry.persistNow(app.alloc, home, session_id, monitor.stop_save_max_attempts)) {
                    .saved => |count| debug_trace.logf("monitor", "event=record_flushed count={d}", .{count}),
                    .unsaved_session, .read_only, .skipped => {},
                    .failed => |err| {
                        debug_trace.logf("monitor", "event=record_flush_failed err={s}", .{@errorName(err)});
                        if (registry.noteSaveFailed()) reportSaveFailure(app, agent, err);
                        return;
                    },
                }
            }
            if (registry.totalCount() == 0 and registry.historyCount() == 0 and !registry.isReadOnlyRecord() and !registry.hasRestartNote()) {
                output_log.removeSession(app.alloc, home, session_id);
            }
        }

        /// All rows and detail lines live in the caller's Activity arena.
        pub fn activityRows(agent: *AppAgent, arena: std.mem.Allocator, clock: app_agents_runtime.ActivityClock, include_recent: bool) ![]const ActivityMonitor {
            const items = if (include_recent)
                try agent.monitors.snapshotMenuRows(arena, io_mod.homeDir(), Session.activeSessionId(agent))
            else
                try agent.monitors.snapshotPickerRows(arena);
            if (items.len == 0) return &.{};
            const rows = try arena.alloc(ActivityMonitor, items.len);
            const home = io_mod.homeDir();
            const session = Session.activeSessionId(agent);
            for (items, rows) |*item, *row| {
                if (!include_recent and item.kind != .reminder and home != null and session != null and saved.parseMonitorNumber(item.id) != null) {
                    item.log_path = output_log.filePath(arena, home.?, session.?, item.id) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => null,
                    };
                }
                row.* = try activityMonitor(arena, item.*, clock);
            }
            return rows;
        }

        pub const stopActivityMonitor = stopFromSlash;

        /// Detach immediately so no later tick delivers another event. The owner
        /// persists the stop before posting its confirmation, not on the input path.
        pub fn stopFromSlash(app: *App, agent: *AppAgent, id: []const u8) !void {
            const registry = &agent.monitors;
            const kept = registry.removeKeeping(id) orelse {
                const msg = try app.alloc.print("No running monitor with id {s}.", .{id});
                defer mem_utils.free(app.alloc, msg);
                writeNotice(app, agent, .{ .topic = "monitor", .tone = .warning, .body = msg }, "stop_notice_failed");
                return;
            };
            if (kept.exec_id.len > 0) {
                if (comptime @hasField(@TypeOf(agent.*), "managed_executions")) {
                    stopOneBackground(&agent.managed_executions, registry.alloc, kept.exec_id, "slash_stop");
                }
            }
            registry.freeKeptWithReason(kept, .user_stopped, null);
            if (registry.takeCountChange() and agent == agents.screenAgentOf(app)) {
                if (comptime @hasField(App, "shell")) app.shell.render_requests.request(.footer);
            }
            if (!(registry.enqueueDeferredAction(.{ .confirm_stop = id }) catch false)) {
                debug_trace.logf("monitor", "event=control_dropped id={s} reason=stop_queue_failed", .{monitor.traceId(id)});
                writeNotice(app, agent, .{
                    .topic = "monitor",
                    .tone = .warning,
                    .body = "Stopped here, but fx could not confirm the save. Check /monitor before quitting.",
                }, "stop_notice_failed");
            }
        }

        pub fn confirmStop(app: *App, agent: *AppAgent, id: []const u8) void {
            const registry = &agent.monitors;
            const sid = if (comptime @hasField(AppAgent, "session_persistence")) Session.activeSessionId(agent) else null;
            const failure: ?anyerror = switch (registry.persistNow(app.alloc, io_mod.homeDir(), sid, monitor.stop_save_max_attempts)) {
                .saved, .unsaved_session => null,
                .read_only => error.ReadOnlyRecord,
                .skipped => error.SnapshotNotSaved,
                .failed => |err| err,
            };
            if (failure) |err| {
                debug_trace.logf("monitor", "event=record_save_failed err={s}", .{@errorName(err)});
                _ = registry.noteSaveFailed();
            }
            const msg = if (failure) |err|
                app.alloc.print("Monitor {s} stopped here, but the snapshot could not be saved ({s}). It may restart when you reopen this session.", .{ id, @errorName(err) }) catch return
            else
                app.alloc.print("Monitor {s} stopped.", .{id}) catch return;
            defer mem_utils.free(app.alloc, msg);
            debug_trace.logf("monitor", "event=stop id={s} reason={s}", .{ monitor.traceId(id), if (failure == null) "slash_stop" else "slash_stop_unsaved" });
            writeNotice(app, agent, .{ .topic = "monitor", .tone = if (failure == null) .neutral else .warning, .body = msg }, "stop_notice_failed");
        }

        /// Saves records when monitors changed, and posts restart notes and
        /// due events for every open top-level TUI instance. Runs on the main
        /// loop each pass, only after the first frame has painted (R2.2).
        pub fn tick(app: *App) void {
            if (comptime !monitor.supported) return;
            if (firstFramePending(app)) return;
            const now_ms = io_mod.milliTimestamp();
            if (Agents.firstOpen(app)) tickInstance(app, &app.main_agent, now_ms);
            if (comptime @hasField(App, "child_agents")) {
                for (app.child_agents.items) |child| {
                    if (child.agent.role == .instance) tickInstance(app, &child.agent, now_ms);
                }
            }
        }

        fn firstFramePending(app: *App) bool {
            if (comptime !@hasField(App, "shell")) return false;
            if (comptime !@hasField(@TypeOf(app.shell), "render_requests")) return false;
            return app.shell.render_requests.hasReason(.first_frame);
        }

        fn tickInstance(app: *App, agent: *AppAgent, now_ms: i64) void {
            tickMonitors(app, agent, now_ms);
            drainPauseNotices(app, agent);
            drainPendingNotices(app, agent);
            const count_changed = agent.monitors.takeCountChange();
            const menu_changed = agent.monitors.takeMenuChange();
            if (agent == agents.screenAgentOf(app)) {
                const hint_changed = syncDetailActionVisibility(app);
                if (menu_changed and menuActive(app)) {
                    refreshMenuIfOpen(app);
                    requestFooter(app);
                } else if (hint_changed) {
                    requestFooter(app);
                } else if (tickMenuLiveTime(app, now_ms)) {
                    requestFooter(app);
                } else if (count_changed) {
                    requestFooter(app);
                }
            }
            if ((menu_changed or count_changed) and Agents.menuActive(app)) requestFooter(app);
        }

        pub fn applyOwnerControlFeedback(
            app: *App,
            agent: *AppAgent,
            mon_id: []const u8,
            msg: []const u8,
            is_error: bool,
            sync_action: ?monitor.menu.Action,
        ) void {
            if (comptime !has_menu) return;
            if (agent != agents.screenAgentOf(app) or !menuActive(app)) return;
            refreshMenuRows(app, agent) catch |err|
                debug_trace.logf("monitor", "event=menu_refresh_failed err={s}", .{@errorName(err)});
            if (app.monitor_menu.open_id) |open_id| {
                if (std.mem.eql(u8, open_id, mon_id)) {
                    if (sync_action) |preferred| {
                        if (app.monitor_menu.openRow()) |row| app.monitor_menu.syncOpenSelection(row, preferred);
                    }
                    setDetailFeedback(app, msg, is_error) catch |err|
                        debug_trace.logf("monitor", "event=control_feedback_failed id={s} err={s}", .{ monitor.traceId(mon_id), @errorName(err) });
                }
            }
            requestFooter(app);
        }

        fn drainPauseNotices(app: *App, agent: *AppAgent) void {
            const outcomes = agent.monitors.drainPauseOutcomes() catch return;
            defer {
                for (outcomes) |o| o.deinit(agent.monitors.alloc);
                mem_utils.free(agent.monitors.alloc, outcomes);
            }
            for (outcomes) |o| {
                const msg = if (o.err_name) |err_name|
                    fmt_rt.allocPrint(app.alloc, "Could not stop monitor {s} ({s}); monitor is still stopping.", .{ o.id, err_name }) catch continue
                else
                    fmt_rt.allocPrint(app.alloc, "Monitor {s} paused.", .{o.id}) catch continue;
                defer mem_utils.free(app.alloc, msg);
                const is_err = o.err_name != null;
                writeNotice(app, agent, .{
                    .topic = "monitor",
                    .tone = if (is_err) .warning else .neutral,
                    .body = msg,
                }, "pause_notice_failed");
                if (agent == agents.screenAgentOf(app) and menuActive(app)) {
                    if (app.monitor_menu.open_id) |open_id| {
                        if (std.mem.eql(u8, open_id, o.id)) {
                            app.monitor_menu.setFeedback(app.alloc, msg, is_err) catch |err|
                                debug_trace.logf("monitor", "event=pause_feedback_failed id={s} err={s}", .{ monitor.traceId(o.id), @errorName(err) });
                        }
                    }
                }
            }
        }

        fn tickMenuLiveTime(app: *App, now_ms: i64) bool {
            if (comptime !has_menu) return false;
            if (!menuTimeRefreshDue(app.monitor_menu.active, app.monitor_menu.rows.len, now_ms, app.monitor_menu.last_time_refresh_ms)) {
                return false;
            }
            app.monitor_menu.now_ms = now_ms;
            app.monitor_menu.last_time_refresh_ms = now_ms;
            return true;
        }

        fn drainPendingNotices(app: *App, agent: *AppAgent) void {
            if (!agent.monitors.hasPendingNotices()) return;
            if (noticeTarget(agent == agents.screenAgentOf(app), scrollbackHandoffPending(app)) == .defer_handoff) return;
            var notices = agent.monitors.takeNotices();
            defer notices.deinit(agent.monitors.alloc);
            for (notices.items()) |notice| {
                const body = monitor.formatNoticeBody(app.alloc, notice) catch |err| {
                    debug_trace.logf("monitor", "event=notice_format_failed id={s} err={s}", .{ monitor.traceId(notice.monitor_id), @errorName(err) });
                    continue;
                };
                defer mem_utils.free(app.alloc, body);
                writeNotice(app, agent, .{
                    .topic = "monitor",
                    .tone = .warning,
                    .body = body,
                }, "warning_notice_failed");
                debug_trace.logf("monitor", "event=notice id={s} kind={s}", .{ monitor.traceId(notice.monitor_id), @tagName(notice.kind) });
            }
        }

        fn menuActive(app: *App) bool {
            if (comptime !has_menu) return false;
            return app.monitor_menu.active;
        }

        /// Exercises the underlying control list in isolation in unit tests.
        fn openMenu(app: *App) !void {
            if (comptime !has_menu) return;
            const shown = agents.screenAgentOf(app);
            if (comptime !@hasField(@TypeOf(shown.*), "monitors")) return;
            Agents.clearMonitorDetailReturn(app);
            app.monitor_menu.close(app.alloc);
            app.monitor_menu.active = true;
            _ = shown.monitors.takeMenuChange();
            try refreshMenuRows(app, shown);
            requestFooter(app);
        }

        /// Opens the existing inline monitor detail view directly for `id` on
        /// the currently visible instance. Recent rows open read-only. Returns
        /// false if the monitor has left both the active set and history.
        pub fn openDetail(app: *App, id: []const u8, ended: bool) !bool {
            if (comptime !has_menu) return false;
            const shown = agents.screenAgentOf(app);
            if (comptime !@hasField(@TypeOf(shown.*), "monitors")) return false;
            const home = logHomeDir(app);
            const session_id = logSessionId(app, shown);
            const rows = try shown.monitors.snapshotMenuRows(app.alloc, home, session_id);
            const found_idx: ?usize = for (rows, 0..) |row, idx| {
                if ((row.status == .ended) == ended and std.mem.eql(u8, row.id, id)) break idx;
            } else null;
            if (found_idx == null) {
                for (rows) |row| row.deinit(app.alloc);
                if (rows.len > 0) mem_utils.free(app.alloc, rows);
                return false;
            }
            app.monitor_menu.close(app.alloc);
            app.monitor_menu.active = true;
            errdefer app.monitor_menu.close(app.alloc);
            _ = shown.monitors.takeMenuChange();
            app.monitor_menu.replaceRows(app.alloc, rows, "");
            app.monitor_menu.now_ms = io_mod.milliTimestamp();
            app.monitor_menu.last_time_refresh_ms = app.monitor_menu.now_ms;
            app.monitor_menu.selected = found_idx.?;
            try app.monitor_menu.openDetail(app.alloc, rows[found_idx.?]);
            _ = syncDetailActionVisibility(app);
            if (comptime @hasField(App, "shell")) app.shell.render_requests.request(.footer);
            return true;
        }

        pub fn closeMenu(app: *App) void {
            if (comptime !has_menu) return;
            app.monitor_menu.close(app.alloc);
            Agents.clearMonitorDetailReturn(app);
            requestFooter(app);
        }

        fn returnToAgentsMenuFromDetail(app: *App) void {
            app.monitor_menu.close(app.alloc);
            if (comptime @hasField(App, "input_runtime")) {
                const restored = if (comptime @hasDecl(@FieldType(App, "input_runtime"), "giveBackQueryMenuDraft"))
                    app.input_runtime.giveBackQueryMenuDraft(app.alloc)
                else
                    false;
                if (!restored) clearMenuInput(app);
            }
            Agents.returnFromMonitorDetail(app);
        }

        pub fn refreshMenuIfOpen(app: *App) void {
            if (comptime !has_menu) return;
            if (!app.monitor_menu.active) return;
            const shown = agents.screenAgentOf(app);
            if (comptime !@hasField(@TypeOf(shown.*), "monitors")) return;
            refreshMenuRows(app, shown) catch |err|
                debug_trace.logf("monitor", "event=menu_refresh_failed err={s}", .{@errorName(err)});
        }

        fn refreshMenuRows(app: *App, agent: *AppAgent) !void {
            const now_ms = io_mod.milliTimestamp();
            const home = logHomeDir(app);
            const session_id = logSessionId(app, agent);
            const rows = try agent.monitors.snapshotMenuRows(app.alloc, home, session_id);
            app.monitor_menu.replaceRows(app.alloc, rows, menuFilterText(app));
            app.monitor_menu.now_ms = now_ms;
            app.monitor_menu.last_time_refresh_ms = now_ms;
            if (app.monitor_menu.active and app.monitor_menu.screen == .list and Agents.hasMonitorDetailReturn(app)) {
                returnToAgentsMenuFromDetail(app);
            }
            _ = syncDetailActionVisibility(app);
        }

        fn syncDetailActionVisibility(app: *App) bool {
            if (comptime !has_menu) return false;
            if (!app.monitor_menu.active or app.monitor_menu.screen != .detail) return false;
            const size = detailViewportSize(app);
            const has_actions = if (app.monitor_menu.openRow()) |row| monitor.menu.hasActions(row) else false;
            const visible = has_actions and size.cols > 0 and monitor_menu_presentation.detailActionsFit(size.budget);
            const changed = app.monitor_menu.detail_action_visible != visible;
            app.monitor_menu.detail_action_visible = visible;
            return changed;
        }

        fn detailViewportSize(app: *App) struct { cols: u16, budget: u16 } {
            if (comptime @hasField(App, "shell") and @hasField(@FieldType(App, "shell"), "layout")) {
                return .{
                    .cols = app.shell.layout.cols,
                    .budget = picker_presentation.inlinePickerRowBudgetCapped(
                        app.shell.layout.rows,
                        0,
                        0,
                        monitor_menu_presentation.max_inline_rows,
                    ),
                };
            }
            if (comptime @hasField(App, "test_viewport")) {
                return .{ .cols = app.test_viewport.cols, .budget = app.test_viewport.budget };
            }
            return .{ .cols = 100, .budget = monitor_menu_presentation.max_inline_rows };
        }

        fn menuFilterText(app: *App) []const u8 {
            if (comptime @hasField(App, "input_runtime")) {
                return app.input_runtime.edit_state.input.items;
            }
            return "";
        }

        fn clearMenuInput(app: *App) void {
            if (comptime @hasField(App, "input_runtime")) {
                if (comptime @hasDecl(@FieldType(App, "input_runtime"), "inputResetState")) {
                    app.input_runtime.inputResetState().clearCurrent(app.alloc);
                } else {
                    app.input_runtime.edit_state.input.clearRetainingCapacity();
                    app.input_runtime.edit_state.cursor = 0;
                }
            }
        }

        fn requestFooter(app: *App) void {
            if (comptime @hasField(App, "shell")) app.shell.render_requests.request(.footer);
        }

        fn emitMenuNotice(app: *App, body: []const u8) !void {
            if (comptime @hasDecl(App, "writeDomainNotice")) {
                try app.writeDomainNotice(.{ .topic = "monitor", .tone = .neutral, .body = body }, true);
            }
        }

        fn setDetailFeedback(app: *App, text: []const u8, is_error: bool) !void {
            try app.monitor_menu.setFeedback(app.alloc, text, is_error);
            if (app.monitor_menu.screen == .detail) {
                const size = detailViewportSize(app);
                try monitor_menu_presentation.scrollDetailToFeedback(app.alloc, &app.monitor_menu, menuFilterText(app), size.cols, size.budget);
                _ = syncDetailActionVisibility(app);
            }
        }

        pub fn cycleMenuTab(app: *App, delta: i32) bool {
            _ = delta;
            if (comptime !has_menu) return false;
            if (!app.monitor_menu.active or app.monitor_menu.screen != .list) return false;
            if (app.monitor_menu.tab == .active and !app.monitor_menu.hasRecentRows()) return false;
            app.monitor_menu.tab = if (app.monitor_menu.tab == .active) .recent else .active;
            app.monitor_menu.selected = 0;
            app.monitor_menu.window_start = 0;
            requestFooter(app);
            return true;
        }

        pub fn syncMenuFilter(app: *App) void {
            if (comptime !has_menu) return;
            if (!app.monitor_menu.active) return;
            switch (app.monitor_menu.screen) {
                .list => {
                    var buf: [monitor.max_menu_rows]monitor.menu.Row = undefined;
                    const filtered = monitor.menu.filterTabRows(
                        app.monitor_menu.rows,
                        app.monitor_menu.tab,
                        menuFilterText(app),
                        &buf,
                    );
                    if (filtered.len == 0) {
                        app.monitor_menu.selected = 0;
                        app.monitor_menu.window_start = 0;
                    } else if (app.monitor_menu.selected >= filtered.len) {
                        app.monitor_menu.selected = filtered.len - 1;
                    }
                },
                .detail => {},
            }
        }

        pub fn moveMenu(app: *App, delta: i32) bool {
            if (comptime !has_menu) return false;
            if (!app.monitor_menu.active) return false;
            switch (app.monitor_menu.screen) {
                .list => {
                    var buf: [monitor.max_menu_rows]monitor.menu.Row = undefined;
                    const filtered = monitor.menu.filterTabRows(
                        app.monitor_menu.rows,
                        app.monitor_menu.tab,
                        menuFilterText(app),
                        &buf,
                    );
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
                    const size = detailViewportSize(app);
                    _ = monitor_menu_presentation.stepDetailNavigation(
                        app.alloc,
                        &app.monitor_menu,
                        menuFilterText(app),
                        size.cols,
                        size.budget,
                        delta,
                    ) catch return false;
                    _ = syncDetailActionVisibility(app);
                },
            }
            requestFooter(app);
            return true;
        }

        pub fn enterMenuItem(app: *App) !bool {
            if (comptime !has_menu) return false;
            if (!app.monitor_menu.active or app.monitor_menu.screen != .list) return false;
            var buf: [monitor.max_menu_rows]monitor.menu.Row = undefined;
            const filtered = monitor.menu.filterTabRows(
                app.monitor_menu.rows,
                app.monitor_menu.tab,
                menuFilterText(app),
                &buf,
            );
            if (filtered.len == 0) return false;
            const idx = @min(app.monitor_menu.selected, filtered.len - 1);
            try app.monitor_menu.openDetail(app.alloc, filtered[idx]);
            _ = syncDetailActionVisibility(app);
            requestFooter(app);
            return true;
        }

        pub fn sidewaysMenu(app: *App, delta: i32) !bool {
            if (comptime !has_menu) return false;
            if (!app.monitor_menu.active) return false;
            return switch (app.monitor_menu.screen) {
                .list => if (delta > 0) try enterMenuItem(app) else false,
                .detail => if (delta < 0) backMenu(app) else false,
            };
        }

        pub fn backMenu(app: *App) bool {
            if (comptime !has_menu) return false;
            if (!app.monitor_menu.active) return false;
            switch (app.monitor_menu.screen) {
                .list => return false,
                .detail => {
                    if (Agents.hasMonitorDetailReturn(app)) {
                        returnToAgentsMenuFromDetail(app);
                        return true;
                    }
                    app.monitor_menu.closeDetail(app.alloc);
                    requestFooter(app);
                    return true;
                },
            }
        }

        pub fn submitMenu(app: *App) !bool {
            if (comptime !has_menu) return false;
            if (!app.monitor_menu.active) return false;
            switch (app.monitor_menu.screen) {
                .list => return enterMenuItem(app),
                .detail => {
                    const shown = agents.screenAgentOf(app);
                    if (comptime !@hasField(@TypeOf(shown.*), "monitors")) return false;
                    const row = app.monitor_menu.openRow() orelse return false;
                    const action = app.monitor_menu.selected_action orelse return true;
                    if (app.monitor_menu.open_status != row.status or monitor.menu.actionIndex(row, action) == null) {
                        app.monitor_menu.selected_action = null;
                        requestFooter(app);
                        return true;
                    }
                    const size = detailViewportSize(app);
                    const vp = try monitor_menu_presentation.inspectDetailViewport(
                        app.alloc,
                        .{ .state = app.monitor_menu, .filter = menuFilterText(app) },
                        size.cols,
                        size.budget,
                    );
                    if (!vp.selected_action_visible) return true;

                    const id_owned = try app.alloc.dupe(u8, row.id);
                    defer mem_utils.free(app.alloc, id_owned);

                    switch (action) {
                        .stop => {
                            try stopFromSlash(app, shown, id_owned);
                            app.monitor_menu.closeDetail(app.alloc);
                            try refreshMenuRows(app, shown);
                            requestFooter(app);
                            return true;
                        },
                        .pause => {
                            try pauseFromMenu(app, shown, id_owned);
                            return true;
                        },
                        .@"resume" => {
                            try resumeFromMenu(app, shown, id_owned);
                            return true;
                        },
                        .check_now => {
                            try checkNowFromMenu(app, shown, id_owned);
                            return true;
                        },
                    }
                },
            }
        }

        fn logHomeDir(app: *App) ?[]const u8 {
            if (comptime @hasField(App, "test_home")) return app.test_home;
            return io_mod.homeDir();
        }

        fn logSessionId(app: *App, agent: *AppAgent) ?[]const u8 {
            if (comptime @hasField(App, "test_session_id")) return app.test_session_id;
            if (comptime @hasField(@TypeOf(agent.*), "session_persistence")) return Session.activeSessionId(agent);
            return null;
        }

        fn pauseFromMenu(app: *App, agent: *AppAgent, id: []const u8) !void {
            const registry = &agent.monitors;
            const res = try registry.pause(app.alloc, id);
            defer res.deinit(app.alloc);
            switch (res) {
                .paused => {
                    debug_trace.logf("monitor", "event=pause id={s}", .{monitor.traceId(id)});
                    _ = registry.takeCountChange();
                    try refreshMenuRows(app, agent);
                    const msg = try fmt_rt.allocPrint(app.alloc, "Monitor {s} paused.", .{id});
                    defer mem_utils.free(app.alloc, msg);
                    try setDetailFeedback(app, msg, false);
                    try emitMenuNotice(app, msg);
                },
                .stopping => |s| {
                    debug_trace.logf("monitor", "event=pause_stopping id={s} kind={s}", .{ monitor.traceId(id), @tagName(s.kind) });
                    if (comptime @hasField(@TypeOf(agent.*), "managed_executions")) {
                        startPauseStop(&agent.managed_executions, registry, id, s.stop_exec_id);
                    }
                    _ = registry.takeCountChange();
                    try refreshMenuRows(app, agent);
                    const msg = try fmt_rt.allocPrint(app.alloc, "Stopping {s} before pausing...", .{id});
                    defer mem_utils.free(app.alloc, msg);
                    try setDetailFeedback(app, msg, false);
                },
                .already_stopping => {
                    try refreshMenuRows(app, agent);
                    try setDetailFeedback(app, "Monitor is still stopping.", false);
                },
                .already_paused => {
                    try refreshMenuRows(app, agent);
                    try setDetailFeedback(app, "Monitor is already paused.", false);
                },
                .not_found => {
                    try refreshMenuRows(app, agent);
                    try setDetailFeedback(app, "Monitor is no longer active.", true);
                },
            }
            requestFooter(app);
        }

        fn resumeFromMenu(app: *App, agent: *AppAgent, id: []const u8) !void {
            const registry = &agent.monitors;
            switch (try registry.queueResume(id)) {
                .queued => {
                    debug_trace.logf("monitor", "event=control_queued action=resume id={s}", .{monitor.traceId(id)});
                    try setDetailFeedback(app, "Checking permission...", false);
                },
                .already_queued => {
                    try setDetailFeedback(app, "An action for this monitor is already queued.", true);
                },
                .stopping => {
                    try refreshMenuRows(app, agent);
                    try setDetailFeedback(app, "Wait for this monitor to finish stopping.", true);
                },
                .not_paused => {
                    try refreshMenuRows(app, agent);
                    try setDetailFeedback(app, "Monitor is already running.", false);
                },
                .not_found => {
                    try refreshMenuRows(app, agent);
                    try setDetailFeedback(app, "Monitor is no longer active.", true);
                },
            }
            requestFooter(app);
        }

        fn checkNowFromMenu(app: *App, agent: *AppAgent, id: []const u8) !void {
            const registry = &agent.monitors;
            const queued = try registry.enqueueDeferredAction(.{ .check_now = id });
            if (queued) {
                const msg = try fmt_rt.allocPrint(app.alloc, "Starting check for {s}...", .{id});
                defer mem_utils.free(app.alloc, msg);
                try setDetailFeedback(app, msg, false);
            } else {
                const msg = try fmt_rt.allocPrint(app.alloc, "An action for {s} is already queued.", .{id});
                defer mem_utils.free(app.alloc, msg);
                try setDetailFeedback(app, msg, true);
            }
            requestFooter(app);
        }

        fn tickMonitors(app: *App, agent: *AppAgent, now_ms: i64) void {
            const registry = &agent.monitors;
            if (!followOpenSession(app, agent, registry)) return;
            reconcileStoppingExecs(app, agent, registry);
            const stopping_for_restart = if (comptime @hasField(@TypeOf(agent.*), "worker") and @hasDecl(@FieldType(@TypeOf(agent.*), "worker"), "stopsForRestart"))
                agent.worker.stopsForRestart()
            else
                false;
            if (!stopping_for_restart) {
                app_monitor_actions.Runtime(App).drainPending(app, agent, now_ms);
            }
            saveChange(app, agent, registry, now_ms);
            postRestartNote(app, agent, registry, now_ms);
            if (!registry.takePoll(now_ms)) return;
            const seen = registry.seen(app.alloc) catch |err| {
                debug_trace.logf("monitor", "event=poll_dropped reason={s}", .{@errorName(err)});
                return;
            };
            defer {
                for (seen) |item| item.deinit(app.alloc);
                mem_utils.free(app.alloc, seen);
            }
            for (seen) |item| poll(app, agent, registry, item, now_ms);
        }

        fn reconcileStoppingExecs(app: *App, agent: *AppAgent, registry: *monitor.Registry) void {
            const stopping = registry.stoppingExecs(app.alloc) catch return;
            defer {
                for (stopping) |entry| entry.deinit(app.alloc);
                if (stopping.len > 0) mem_utils.free(app.alloc, stopping);
            }
            const runtime = &agent.managed_executions;
            for (stopping) |entry| {
                const still_running = if (runtime.stateFor(entry.exec_id)) |state| state == .running else false;
                if (!still_running) {
                    registry.finishPauseStop(entry.id, entry.exec_id, null);
                }
            }
        }

        /// Follows `agent`'s open session. The monitors of one that closed stop,
        /// and the newly opened session restores only its own monitors.
        fn followOpenSession(app: *App, agent: *AppAgent, registry: *monitor.Registry) bool {
            const followed = registry.followSession(Session.activeSessionId(agent), agent.session_persistence.conversation) catch |err| {
                debug_trace.logf("monitor", "event=session_follow_deferred err={s}", .{@errorName(err)});
                return false;
            };
            if (followed.departed) |departed| stopDeparted(app, agent, registry, departed);
            if (followed.opened) restoreSession(app, agent);
            return true;
        }

        /// Stops the monitors of a session that is no longer open, in the
        /// background so the loop never waits on a command. The departed
        /// session's record was already flushed before its writer lock closed,
        /// so this path never modifies disk after unlock (R3.6).
        fn stopDeparted(app: *App, agent: *AppAgent, registry: *monitor.Registry, departed: monitor.Registry.Departed) void {
            debug_trace.logf("monitor", "event=session_changed count={d}", .{departed.exec_ids.len});
            if (departed.session) |session| mem_utils.free(registry.alloc, session);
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

        fn startPauseStop(runtime: *managed_execution.Runtime, registry: *monitor.Registry, mon_id: []const u8, exec_id: []const u8) void {
            const alloc = registry.alloc;
            const owned_mon = alloc.dupe(u8, mon_id) catch {
                stopOneForPauseInline(runtime, registry, alloc, mon_id, exec_id);
                return;
            };
            const owned_exec = alloc.dupe(u8, exec_id) catch {
                mem_utils.free(alloc, owned_mon);
                stopOneForPauseInline(runtime, registry, alloc, mon_id, exec_id);
                return;
            };
            runtime.startBackground(stopOneForPauseTask, .{ runtime, registry, alloc, owned_mon, owned_exec }) catch |err| {
                debug_trace.logf("monitor", "event=pause_stop_inline reason={s}", .{@errorName(err)});
                stopOneForPauseTask(runtime, registry, alloc, owned_mon, owned_exec);
            };
        }

        fn stopOneForPauseTask(runtime: *managed_execution.Runtime, registry: *monitor.Registry, alloc: std.mem.Allocator, mon_id: []u8, exec_id: []u8) void {
            defer {
                mem_utils.free(alloc, mon_id);
                mem_utils.free(alloc, exec_id);
            }
            stopOneForPauseInline(runtime, registry, alloc, mon_id, exec_id);
        }

        fn stopOneForPauseInline(runtime: *managed_execution.Runtime, registry: *monitor.Registry, alloc: std.mem.Allocator, mon_id: []const u8, exec_id: []const u8) void {
            var stopped = runtime.stop(alloc, exec_id, false) catch |err| {
                const still_running = if (runtime.stateFor(exec_id)) |state| state == .running else false;
                if (still_running) {
                    debug_trace.logf("monitor", "event=pause_stop_failed id={s} exec_id={s} err={s}", .{ monitor.traceId(mon_id), monitor.traceId(exec_id), @errorName(err) });
                    registry.finishPauseStop(mon_id, exec_id, @errorName(err));
                    return;
                }
                registry.finishPauseStop(mon_id, exec_id, null);
                return;
            };
            defer stopped.deinit(alloc);
            commitRead(runtime, exec_id, stopped.reservation_id);
            registry.finishPauseStop(mon_id, exec_id, null);
        }

        pub fn stopOneBackground(runtime: *managed_execution.Runtime, alloc: std.mem.Allocator, exec_id: []const u8, reason: []const u8) void {
            const ids = alloc.alloc([]u8, 1) catch {
                stopOneInline(runtime, alloc, exec_id, reason);
                return;
            };
            ids[0] = alloc.dupe(u8, exec_id) catch {
                mem_utils.free(alloc, ids);
                stopOneInline(runtime, alloc, exec_id, reason);
                return;
            };
            startBackgroundStops(runtime, alloc, ids, reason);
        }

        fn stopOneInline(runtime: *managed_execution.Runtime, alloc: std.mem.Allocator, exec_id: []const u8, reason: []const u8) void {
            var stopped = runtime.stop(alloc, exec_id, false) catch |err| {
                debug_trace.logf("monitor", "event=stop_failed exec_id={s} reason={s} err={s}", .{ monitor.traceId(exec_id), reason, @errorName(err) });
                return;
            };
            defer stopped.deinit(alloc);
            commitRead(runtime, exec_id, stopped.reservation_id);
        }

        /// Stops each backing execution and frees `exec_ids`. Runs on a background task.
        fn stopAll(runtime: *managed_execution.Runtime, alloc: std.mem.Allocator, exec_ids: [][]u8, reason: []const u8) void {
            defer {
                for (exec_ids) |id| mem_utils.free(alloc, id);
                mem_utils.free(alloc, exec_ids);
            }
            for (exec_ids) |exec_id| {
                var stopped = runtime.stop(alloc, exec_id, false) catch |err| {
                    debug_trace.logf("monitor", "event=stop_failed exec_id={s} reason={s} err={s}", .{ monitor.traceId(exec_id), reason, @errorName(err) });
                    continue;
                };
                defer stopped.deinit(alloc);
                commitRead(runtime, exec_id, stopped.reservation_id);
            }
        }

        fn saveChange(app: *App, agent: *AppAgent, registry: *monitor.Registry, now_ms: i64) void {
            if (!registry.canRetryPeriodicSave() or !registry.saveDue(now_ms)) return;
            const home = io_mod.homeDir() orelse return;
            const id = Session.activeSessionId(agent) orelse return;
            switch (registry.persistNow(app.alloc, home, id, 1)) {
                .saved => |count| debug_trace.logf("monitor", "event=record_saved count={d}", .{count}),
                .unsaved_session, .read_only, .skipped => {},
                .failed => |err| {
                    debug_trace.logf("monitor", "event=record_save_failed err={s}", .{@errorName(err)});
                    if (registry.notePeriodicSaveFailed()) reportSaveFailure(app, agent, err);
                },
            }
        }

        fn reportSaveFailure(app: *App, agent: *AppAgent, err: anyerror) void {
            const msg = fmt_rt.allocPrint(
                app.alloc,
                "could not save monitor snapshot ({s}); running monitors may not recover after restart",
                .{@errorName(err)},
            ) catch return;
            defer mem_utils.free(app.alloc, msg);
            writeNotice(app, agent, .{
                .topic = "monitor",
                .tone = .warning,
                .body = msg,
            }, "save_notice_failed");
        }

        fn postRestartNote(app: *App, agent: *AppAgent, registry: *monitor.Registry, now_ms: i64) void {
            if (noticeTarget(agent == agents.screenAgentOf(app), scrollbackHandoffPending(app)) == .defer_handoff) return;
            const text = registry.takeRestartNote(now_ms) orelse return;
            const framed = event.frame(app.alloc, "fx", "restart", text, null) catch {
                registry.setRestartNote(text);
                return;
            };
            defer mem_utils.free(app.alloc, framed);
            app.postAgentMessage(agent, framed, .child, .report) catch |err| {
                debug_trace.logf("monitor", "event=restart_note_deferred err={s}", .{@errorName(err)});
                registry.setRestartNote(text);
                return;
            };
            mem_utils.free(registry.alloc, text);
            // The note reached the agent's queue: clear the old record and
            // stale pre-close logs when no live or paused monitor remains, or
            // flush current monitors at once so a crash never replays the old
            // record (`tests/tla/monitor/MonitorRecords.tla` NoDuplicateNote).
            if (io_mod.homeDir()) |home| {
                if (Session.activeSessionId(agent)) |id| {
                    if (registry.totalCount() == 0) {
                        if (!registry.isReadOnlyRecord()) {
                            saved.clear(app.alloc, home, id);
                            output_log.removeSession(app.alloc, home, id);
                        }
                    } else {
                        registry.markUnsaved();
                        switch (registry.persistNow(app.alloc, home, id, 1)) {
                            .saved, .unsaved_session, .read_only, .skipped => {},
                            .failed => |err| {
                                debug_trace.logf("monitor", "event=record_save_failed err={s}", .{@errorName(err)});
                                if (registry.noteSaveFailed()) reportSaveFailure(app, agent, err);
                            },
                        }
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

        pub fn writeNotice(app: *App, agent: *AppAgent, notice: types.SemanticNotice, err_event: []const u8) void {
            switch (noticeTarget(agent == agents.screenAgentOf(app), scrollbackHandoffPending(app))) {
                .visible_direct => if (comptime @hasDecl(App, "writeDomainNotice")) {
                    app.writeDomainNotice(notice, true) catch |err|
                        debug_trace.logf("monitor", "event={s} err={s}", .{ err_event, @errorName(err) });
                },
                .hidden_visit => if (comptime @hasField(App, "child_agents")) {
                    Agents.writeNoticeForAgent(app, agent, notice, true) catch |err|
                        debug_trace.logf("monitor", "event={s} err={s}", .{ err_event, @errorName(err) });
                },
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
                if (registry.removeUnexpected(item.id)) {
                    debug_trace.logf("monitor", "event=stop id={s} reason=entry_gone", .{monitor.traceId(item.id)});
                }
                return;
            };
            const ended = state != .running;
            const waiting = runtime.pendingOutputBytesFor(item.exec_id) orelse 0;
            const due = event.due(now_ms, item.last_event_ms, ended, monitor.gapMs());
            // Read the worker's match even inside the ordinary message gap.
            if (ended or waiting > 0 or (due and registry.hasPending(item.id))) {
                read(app, agent, registry, item, now_ms, due);
            }
        }

        pub fn spawnAndAttachScheduledRun(
            app: *App,
            agent: anytype,
            registry: *monitor.Registry,
            mon_id: []const u8,
            command: []const u8,
            until: ?[]const u8,
            config: monitor.RunConfigInput,
        ) bool {
            switch (registry.persistNow(app.alloc, io_mod.homeDir(), Session.activeSessionId(agent), monitor.stop_save_max_attempts)) {
                .saved, .unsaved_session => {},
                .skipped, .read_only => {
                    registry.cancelScheduledInFlight(mon_id);
                    return false;
                },
                .failed => |err| {
                    registry.cancelScheduledInFlight(mon_id);
                    if (registry.noteSaveFailed()) reportSaveFailure(app, agent, err);
                    return false;
                },
            }
            const runtime = &agent.managed_executions;
            var exec_id_buf: [64]u8 = undefined;
            const exec_id = monitor.launchCommand(runtime, app.alloc, &exec_id_buf, command, config, .{
                .timeout_ms = monitor.runTimeoutMs(),
                .output = .{ .registry = registry, .id = mon_id, .until = until },
            }) catch |err| {
                debug_trace.logf("monitor", "event=scheduled_launch_failed id={s} err={s}", .{ monitor.traceId(mon_id), @errorName(err) });
                registry.cancelScheduledInFlight(mon_id);
                _ = registry.persistNow(app.alloc, io_mod.homeDir(), Session.activeSessionId(agent), 1);
                return false;
            };
            const attached = registry.attachScheduledExec(mon_id, exec_id) catch false;
            if (!attached) {
                stopOneBackground(runtime, registry.alloc, exec_id, "removed_during_launch");
                return false;
            }
            return true;
        }

        fn pollScheduledCommand(app: *App, agent: anytype, registry: *monitor.Registry, item: monitor.Seen, now_ms: i64) void {
            const runtime = &agent.managed_executions;
            // 1. Settle any active scheduled run that has finished or timed out.
            if (item.exec_id.len > 0) {
                const state = runtime.stateFor(item.exec_id) orelse {
                    completeScheduledEntry(app, agent, registry, item.id, .{ .bytes = "" }, 1, false, now_ms);
                    return;
                };
                if (state != .running) {
                    var prepared = runtime.wait(app.alloc, item.exec_id, 0, null) catch |err| {
                        debug_trace.logf("monitor", "event=scheduled_read_deferred id={s} reason={s}", .{ monitor.traceId(item.id), @errorName(err) });
                        return;
                    };
                    defer prepared.deinit(app.alloc);
                    const timed_out = if (prepared.snapshot.error_name) |name|
                        std.mem.eql(u8, name, "TimeoutExpired")
                    else
                        false;
                    const exit_code = exitCodeOf(prepared.snapshot.state);
                    syncLog(app, agent, item.id, &prepared.snapshot);
                    commitRead(runtime, item.exec_id, prepared.reservation_id);
                    completeScheduledEntry(app, agent, registry, item.id, monitor.Output.fromSnapshot(&prepared.snapshot), exit_code, timed_out, now_ms);
                    // Re-check if monitor ended during completion before launching another run.
                    if (!registry.contains(item.id)) return;
                }
            }

            // 2. Launch the next scheduled run when due (skipping overlap if still active).
            var launch = (registry.beginScheduledLaunch(app.alloc, item.id, now_ms) catch return) orelse return;
            defer launch.deinit(app.alloc);

            if (schedulePolicyDenialReason(app, agent, launch.command, &launch.run_config)) |reason| {
                revokeAndPost(app, agent, registry, item.id, reason, true);
                _ = registry.persistNow(app.alloc, io_mod.homeDir(), Session.activeSessionId(agent), 1);
                return;
            }

            _ = spawnAndAttachScheduledRun(app, agent, registry, item.id, launch.command, launch.until, launch.run_config.toInput());
        }

        fn completeScheduledEntry(
            app: *App,
            agent: anytype,
            registry: *monitor.Registry,
            mon_id: []const u8,
            output: monitor.Output,
            exit_code: i64,
            timed_out: bool,
            now_ms: i64,
        ) void {
            var reserved = agent.worker.reserveAgentMessage();
            defer if (reserved) agent.worker.releaseAgentMessage();

            var outcome = registry.completeScheduledRead(app.alloc, mon_id, output, exit_code, timed_out, now_ms, reserved) catch |err| {
                debug_trace.logf("monitor", "event=scheduled_complete_failed id={s} err={s}", .{ monitor.traceId(mon_id), @errorName(err) });
                return;
            };
            defer outcome.deinit(app.alloc);
            // Persist settled state (`in_flight = false`, baseline, events) promptly.
            switch (registry.persistNow(app.alloc, io_mod.homeDir(), Session.activeSessionId(agent), 1)) {
                .saved, .unsaved_session, .read_only, .skipped => {},
                .failed => |err| {
                    debug_trace.logf("monitor", "event=record_save_failed err={s}", .{@errorName(err)});
                    if (registry.noteSaveFailed()) reportSaveFailure(app, agent, err);
                },
            }
            postOutcome(app, agent, registry, mon_id, outcome, output.captured == null or output.captured.?.log != .failed, &reserved);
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
                debug_trace.logf("monitor", "event=reminder_failed id={s} err={s}", .{ monitor.traceId(item.id), @errorName(err) });
                return;
            };
            defer outcome.deinit(app.alloc);
            postOutcome(app, agent, registry, item.id, outcome, false, &reserved);
        }

        pub fn revokeAndPost(app: *App, agent: anytype, registry: *monitor.Registry, mon_id: []const u8, reason: []const u8, with_log: bool) void {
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
            const Post = struct {
                label: []const u8,
                body: []const u8,
                more_lines: usize,
                reason: ?monitor.EndReason = null,
                stop_exec_id: ?[]const u8 = null,
            };
            const post: Post = switch (outcome) {
                .gone, .buffered => return,
                .skipped => |reason| {
                    if (reason != .blank and reason != .baseline_ok and reason != .unchanged) {
                        debug_trace.logf("monitor", "event=dropped id={s} reason={s}", .{ monitor.traceId(mon_id), @tagName(reason) });
                    }
                    return;
                },
                .post_event => |ev| .{ .label = ev.label, .body = ev.body, .more_lines = ev.more_lines },
                .post_final => |ev| .{ .label = ev.label, .body = ev.body, .more_lines = ev.more_lines, .reason = ev.reason, .stop_exec_id = ev.stop_exec_id },
            };
            defer if (post.stop_exec_id) |exec_id| stopOneBackground(&agent.managed_executions, registry.alloc, exec_id, @tagName(post.reason.?));
            const file = if (with_log) outputFile(app, agent, mon_id) else null;
            defer if (file) |path| mem_utils.free(app.alloc, path);
            const framed = event.frame(app.alloc, post.label, mon_id, post.body, file) catch |err| {
                debug_trace.logf("monitor", "event=post_failed id={s} reason={s}", .{ monitor.traceId(mon_id), @errorName(err) });
                return;
            };
            defer mem_utils.free(app.alloc, framed);
            // Only ordinary messages consume a queue reservation. A final
            // report must still be delivered when that queue is full.
            const ended = post.reason != null;
            if (!ended) reserved.* = false;
            app.postAgentMessage(agent, framed, .child, if (ended) .report else .message) catch |err| {
                debug_trace.logf("monitor", "event=post_failed id={s} reason={s}", .{ monitor.traceId(mon_id), @errorName(err) });
                if (!ended) return;
            };
            debug_trace.logf("monitor", "event=event id={s} bytes={d} more_lines={d} ended={}", .{ monitor.traceId(mon_id), post.body.len, post.more_lines, ended });
            if (post.reason) |reason| debug_trace.logf("monitor", "event=stop id={s} reason={s}", .{ monitor.traceId(mon_id), @tagName(reason) });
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

        pub fn schedulePolicyDenialReason(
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
                    defer if (target) |text| mem_utils.free(app.alloc, text);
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
                debug_trace.logf("monitor", "event=read_deferred id={s} reason={s}", .{ monitor.traceId(item.id), @errorName(err) });
                return;
            };
            defer prepared.deinit(app.alloc);

            const running = prepared.snapshot.state == .running;
            // Reserve a `.message` queue slot when an ordinary event may post;
            // terminal events (`.report`) never need a `.message` slot, and the
            // defer releases the slot if `ingest` did not use it.
            var reserved = if (running and due) agent.worker.reserveAgentMessage() else false;
            defer if (reserved) agent.worker.releaseAgentMessage();

            syncLog(app, agent, item.id, &prepared.snapshot);
            var outcome = registry.ingestRead(
                app.alloc,
                item.id,
                monitor.Output.fromSnapshot(&prepared.snapshot),
                prepared.snapshot.state,
                now_ms,
                due,
                reserved,
            ) catch |err| {
                cancelRead(runtime, item.exec_id, prepared.reservation_id);
                debug_trace.logf("monitor", "event=read_deferred id={s} reason={s}", .{ monitor.traceId(item.id), @errorName(err) });
                return;
            };
            defer outcome.deinit(app.alloc);

            if (outcome == .gone) return cancelRead(runtime, item.exec_id, prepared.reservation_id);
            commitRead(runtime, item.exec_id, prepared.reservation_id);
            const captured = prepared.snapshot.monitor_result;
            postOutcome(app, agent, registry, item.id, outcome, captured == null or captured.?.log != .failed, &reserved);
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
            const home = logHomeDir(app) orelse return;
            const session = logSessionId(app, agent) orelse return;
            output_log.appendForRegistry(app.alloc, home, session, id, output, &agent.monitors) catch |err|
                debug_trace.logf("monitor", "event=log_failed id={s} err={s}", .{ monitor.traceId(id), @errorName(err) });
        }

        /// Gives a read's output back to the entry, so a later read carries it.
        fn cancelRead(runtime: *managed_execution.Runtime, exec_id: []const u8, reservation_id: u64) void {
            runtime.cancelDelivery(exec_id, reservation_id) catch |err|
                debug_trace.logf("monitor", "event=cancel_failed exec_id={s} err={s}", .{ monitor.traceId(exec_id), @errorName(err) });
        }

        // A delivery can be canceled and retried. The worker already wrote the
        // bytes; only publish the file or the first failure to the interface.
        fn syncLog(app: *App, agent: *AppAgent, id: []const u8, snapshot: *const managed_execution.Snapshot) void {
            const result = snapshot.monitor_result orelse return;
            switch (result.log) {
                .pending, .unavailable => {},
                .written => agent.monitors.noteLogWritten(id),
                .failed => |err| {
                    if (!agent.monitors.noteLogFailure(id)) return;
                    debug_trace.logf("monitor", "event=log_failed id={s} err={s}", .{ monitor.traceId(id), @errorName(err) });
                    var buf: [192]u8 = undefined;
                    const msg = std.mem.print(&buf, "Could not write the log for {s} ({s}). Monitoring continues, but the log is incomplete.", .{ id, @errorName(err) }) catch "Could not write the monitor log.";
                    writeNotice(app, agent, .{ .topic = "monitor", .tone = .warning, .body = msg }, "log_notice_failed");
                },
            }
        }

        /// Takes a read's output off the entry once kept.
        fn commitRead(runtime: *managed_execution.Runtime, exec_id: []const u8, reservation_id: u64) void {
            runtime.commitDelivery(exec_id, reservation_id) catch |err|
                debug_trace.logf("monitor", "event=commit_failed exec_id={s} err={s}", .{ monitor.traceId(exec_id), @errorName(err) });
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

test "monitor final events use report delivery when no message slot is available" {
    const Mail = @import("../shared/agent_frame.zig").MailKind;
    const Agent = struct {
        managed_executions: managed_execution.Runtime = .init(std.testing.allocator),
        session_persistence: app_session_runtime.Persistence = .{},
    };
    const App = struct {
        alloc: std.mem.Allocator = std.testing.allocator,
        main_agent: Agent = .{},
        last: Mail = .none,

        pub fn postAgentMessage(self: *@This(), _: *Agent, _: []const u8, _: types.MessageAuthor, kind: Mail) !void {
            self.last = kind;
        }
    };
    var app: App = .{};
    defer app.main_agent.managed_executions.deinit();
    var registry: monitor.Registry = .{ .alloc = app.alloc };
    defer registry.deinit();
    const id = try registry.add(app.alloc, "shell-1", "build", "echo status", null);
    defer app.alloc.free(id);
    var reserved = true;
    const update = try registry.ingest(app.alloc, id, "first\n", .running, 100, true, reserved);
    defer update.deinit(app.alloc);
    Runtime(App).postOutcome(&app, &app.main_agent, &registry, id, update, true, &reserved);
    try std.testing.expectEqual(Mail.message, app.last);
    try std.testing.expect(!reserved);
    const done = try registry.ingest(app.alloc, id, "last\n", .{ .completed = .{ .exit_code = 0 } }, 200, true, reserved);
    defer done.deinit(app.alloc);
    Runtime(App).postOutcome(&app, &app.main_agent, &registry, id, done, true, &reserved);
    try std.testing.expectEqual(Mail.report, app.last);
    try std.testing.expect(!reserved);
}

const MenuControlTestAgent = struct {
    monitors: monitor.Registry,
};

const MenuControlTestInput = struct {
    edit_state: struct {
        input: std.ArrayList(u8) = .empty,
        cursor: usize = 0,
    } = .{},
};

const MenuControlTestApp = struct {
    alloc: std.mem.Allocator,
    main_agent: MenuControlTestAgent,
    monitor_menu: monitor.menu.State = .{},
    input_runtime: MenuControlTestInput = .{},
    test_viewport: struct { cols: u16 = 100, budget: u16 = monitor_menu_presentation.max_inline_rows } = .{},

    pub fn agent(self: *@This()) *MenuControlTestAgent {
        return &self.main_agent;
    }

    fn init(a: std.mem.Allocator) @This() {
        return .{ .alloc = a, .main_agent = .{ .monitors = .{ .alloc = a } } };
    }

    fn deinit(self: *@This()) void {
        self.input_runtime.edit_state.input.deinit(self.alloc);
        self.monitor_menu.deinit(self.alloc);
        self.main_agent.monitors.deinit();
    }
};

fn testScheduleConfig() monitor.RunConfigInput {
    return .{
        .cwd = "/tmp",
        .environment = .legacy,
        .authority = .{ .shell_allowed = .{
            .fingerprint = .{ .command = "echo ok", .resolved_cwd = "/tmp", .target_os = .linux },
            .source = .interactive_once,
        } },
    };
}

test "monitor controls: menu enqueues real deferred requests, enforces stopping/invisible/anti-stale guards, and session change drops queued work" {
    const alloc = std.testing.allocator;
    var app = MenuControlTestApp.init(alloc);
    defer app.deinit();

    _ = try app.main_agent.monitors.followSession("sess-1", 1);
    const sched_id = try app.main_agent.monitors.addScheduledCommand(alloc, "", "ci", "echo ok", "5m", 300_000, 900_000, null, testScheduleConfig());
    defer alloc.free(sched_id);
    const stream_id = try app.main_agent.monitors.add(alloc, "shell-2", "logs", "tail -f log", null);
    defer alloc.free(stream_id);

    const Rt = Runtime(MenuControlTestApp);
    try Rt.openMenu(&app);

    // A running schedule queues Check now, pauses immediately, and queues Resume once on the owner.
    try std.testing.expect(try Rt.submitMenu(&app));
    try std.testing.expect(Rt.moveMenu(&app, 2));
    try std.testing.expectEqual(@as(?monitor.menu.Action, .check_now), app.monitor_menu.selected_action);
    try std.testing.expect(try Rt.submitMenu(&app));
    {
        var drained = app.main_agent.monitors.drainDeferredActions();
        defer drained.deinit();
        try std.testing.expectEqual(@as(usize, 1), drained.items().len);
        try std.testing.expectEqualStrings(sched_id, drained.items()[0].check_now);
    }

    try std.testing.expect(Rt.moveMenu(&app, -1));
    try std.testing.expectEqual(@as(?monitor.menu.Action, .pause), app.monitor_menu.selected_action);
    try std.testing.expect(try Rt.submitMenu(&app));
    try std.testing.expectEqual(@as(usize, 1), app.main_agent.monitors.count());
    try std.testing.expectEqual(@as(?monitor.menu.Action, .@"resume"), app.monitor_menu.selected_action);
    try std.testing.expect(try Rt.submitMenu(&app));
    try std.testing.expect(!app.monitor_menu.feedback_is_error);
    try std.testing.expect(try Rt.submitMenu(&app));
    try std.testing.expect(app.monitor_menu.feedback_is_error);
    {
        var drained = app.main_agent.monitors.drainDeferredActions();
        defer drained.deinit();
        try std.testing.expectEqual(@as(usize, 1), drained.items().len);
        try std.testing.expectEqualStrings(sched_id, drained.items()[0].admission.monitor_id);
        try std.testing.expectEqual(monitor.SourceKind.scheduled_command, drained.items()[0].admission.kind);
    }

    // Invisible action guard: shrink viewport to 1 row so no action fits; Enter must NOT stop monitor-1.
    app.test_viewport = .{ .cols = 40, .budget = 1 };
    app.monitor_menu.detail_scroll = 0;
    app.monitor_menu.selected_action = .stop;
    try std.testing.expect(try Rt.submitMenu(&app));
    try std.testing.expect(app.main_agent.monitors.contains(sched_id));
    app.test_viewport = .{ .cols = 100, .budget = monitor_menu_presentation.max_inline_rows };

    // Anti-stale guard: when monitor-1 ends in background while Stop is selected, Enter must remain a no-op.
    try std.testing.expect(app.main_agent.monitors.removeWithReason(sched_id, .command_ended, "exit 1"));
    Rt.refreshMenuIfOpen(&app);
    try std.testing.expectEqual(@as(?monitor.menu.Action, null), app.monitor_menu.selected_action);
    try std.testing.expect(!app.monitor_menu.detail_action_visible);
    try std.testing.expect(try Rt.submitMenu(&app));
    {
        var drained = app.main_agent.monitors.drainDeferredActions();
        defer drained.deinit();
        try std.testing.expectEqual(@as(usize, 0), drained.items().len);
    }

    // A stream can resume only after its process stops.
    try std.testing.expect(Rt.backMenu(&app));
    try std.testing.expect(try Rt.submitMenu(&app));
    try std.testing.expect(Rt.moveMenu(&app, 1));
    try std.testing.expect(try Rt.submitMenu(&app));
    try std.testing.expectEqual(monitor.Status.stopping, app.monitor_menu.openRow().?.status);
    try std.testing.expectEqual(@as(?monitor.menu.Action, null), app.monitor_menu.selected_action);
    try std.testing.expect(try Rt.submitMenu(&app));
    try std.testing.expectEqual(0, app.main_agent.monitors.pending_actions.items.len);

    app.main_agent.monitors.finishPauseStop(stream_id, "shell-2", null);
    Rt.refreshMenuIfOpen(&app);
    try std.testing.expectEqual(monitor.Status.paused, app.monitor_menu.openRow().?.status);
    try std.testing.expectEqual(@as(?monitor.menu.Action, .@"resume"), app.monitor_menu.selected_action);
    try std.testing.expect(try Rt.submitMenu(&app));

    // A session switch must drop the pending resume, even if a new monitor reuses the ID.
    const queued = app.main_agent.monitors.pending_actions.items;
    try std.testing.expectEqual(1, queued.len);
    try std.testing.expectEqual(monitor.SourceKind.stream, queued[0].admission.kind);
    try std.testing.expectEqualStrings(stream_id, queued[0].admission.monitor_id);
    try std.testing.expectEqualStrings(stream_id, queued[0].monitorId());
    const switched = try app.main_agent.monitors.followSession("sess-2", 2);
    if (switched.departed) |departed| app.main_agent.monitors.freeDeparted(departed);
    var after_switch = app.main_agent.monitors.drainDeferredActions();
    defer after_switch.deinit();
    try std.testing.expectEqual(@as(usize, 0), after_switch.items().len);
}

test "monitor details: live time refresh runs once per second only when menu is open with rows" {
    try std.testing.expect(!menuTimeRefreshDue(false, 2, 10_000, 1_000));
    try std.testing.expect(!menuTimeRefreshDue(true, 0, 10_000, 1_000));
    try std.testing.expect(!menuTimeRefreshDue(true, 1, 10_999, 10_000));
    try std.testing.expect(menuTimeRefreshDue(true, 1, 11_000, 10_000));
    // Backward clock jump still refreshes cleanly without stalling.
    try std.testing.expect(menuTimeRefreshDue(true, 1, 9_500, 10_000));
}

test "monitor details: preview and log path survive into scrollable read-only recent details with zero actions" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    const App = struct {
        alloc: std.mem.Allocator,
        main_agent: MenuControlTestAgent,
        monitor_menu: monitor.menu.State = .{},
        input_runtime: MenuControlTestInput = .{},
        test_viewport: struct { cols: u16 = 80, budget: u16 = 4 } = .{},
        test_home: ?[]const u8 = null,
        test_session_id: ?[]const u8 = null,

        pub fn agent(self: *@This()) *MenuControlTestAgent {
            return &self.main_agent;
        }

        fn deinit(self: *@This()) void {
            self.input_runtime.edit_state.input.deinit(self.alloc);
            self.monitor_menu.deinit(self.alloc);
            self.main_agent.monitors.deinit();
        }
    };

    var app: App = .{
        .alloc = alloc,
        .main_agent = .{ .monitors = .{ .alloc = alloc } },
        .test_home = home,
        .test_session_id = "sess-log",
    };
    defer app.deinit();

    const id = try app.main_agent.monitors.add(alloc, "shell-1", "logs", "tail -f app.log", null);
    defer alloc.free(id);
    const update = try app.main_agent.monitors.ingest(alloc, id, "first-line\nsecond-line\nthird-line\nfourth-line\n", .running, 100, true, true);
    defer update.deinit(alloc);
    try output_log.append(alloc, home, "sess-log", id, "first-line\nsecond-line\n");
    app.main_agent.monitors.noteLogWritten(id);

    const Rt = Runtime(App);
    try Rt.openMenu(&app);
    // Enter opens monitor-1 detail; stream actions are [stop, pause] only.
    try std.testing.expect(try Rt.submitMenu(&app));
    try std.testing.expectEqual(monitor.menu.Screen.detail, app.monitor_menu.screen);
    try std.testing.expect(app.monitor_menu.detail_action_visible);
    const active_row = app.monitor_menu.openRow().?;
    try std.testing.expect(active_row.latest_output != null);
    try std.testing.expect(std.mem.find(u8, active_row.latest_output.?, "first-line") != null);
    try std.testing.expect(active_row.log_path != null);
    try std.testing.expect(std.mem.endsWith(u8, active_row.log_path.?, "monitor-1.log"));

    try std.testing.expect(Rt.moveMenu(&app, 1));
    try std.testing.expectEqual(@as(?monitor.menu.Action, .pause), app.monitor_menu.selected_action);
    try std.testing.expect(Rt.moveMenu(&app, 1));
    try std.testing.expectEqual(@as(?monitor.menu.Action, .pause), app.monitor_menu.selected_action);
    try std.testing.expect(app.monitor_menu.detail_scroll > 0);

    // Ending monitor-1 keeps preview and log path on a scrollable read-only detail with zero actions.
    try std.testing.expect(app.main_agent.monitors.removeWithReason(id, .command_ended, "exit 0"));
    Rt.refreshMenuIfOpen(&app);
    try std.testing.expectEqual(monitor.menu.Screen.detail, app.monitor_menu.screen);
    try std.testing.expectEqual(@as(?monitor.menu.Action, null), app.monitor_menu.selected_action);
    try std.testing.expect(!app.monitor_menu.detail_action_visible);
    const ended_row = app.monitor_menu.openRow().?;
    try std.testing.expectEqual(monitor.Status.ended, ended_row.status);
    try std.testing.expect(ended_row.latest_output != null);
    try std.testing.expect(ended_row.log_path != null);
    try std.testing.expect(std.mem.endsWith(u8, ended_row.log_path.?, "monitor-1.log"));

    try std.testing.expect(try Rt.submitMenu(&app));
    try std.testing.expectEqual(@as(usize, 0), app.main_agent.monitors.pending_actions.items.len);

    app.monitor_menu.detail_scroll = 0;
    try std.testing.expect(Rt.moveMenu(&app, 2));
    try std.testing.expect(app.monitor_menu.detail_scroll > 0);
    try std.testing.expectEqual(@as(?monitor.menu.Action, null), app.monitor_menu.selected_action);
    try std.testing.expect(Rt.moveMenu(&app, -2));
    try std.testing.expectEqual(@as(usize, 0), app.monitor_menu.detail_scroll);

    // Esc returns to list; Tab -> Recent -> Enter opens the same read-only detail.
    try std.testing.expect(Rt.backMenu(&app));
    try std.testing.expectEqual(monitor.menu.Screen.list, app.monitor_menu.screen);
    try std.testing.expect(Rt.cycleMenuTab(&app, 1));
    try std.testing.expectEqual(monitor.menu.Tab.recent, app.monitor_menu.tab);
    try std.testing.expect(try Rt.submitMenu(&app));
    try std.testing.expectEqual(monitor.menu.Screen.detail, app.monitor_menu.screen);
    try std.testing.expectEqual(@as(?monitor.menu.Action, null), app.monitor_menu.selected_action);
    try std.testing.expect(!app.monitor_menu.detail_action_visible);

    Rt.closeMenu(&app);
    try std.testing.expect(!app.monitor_menu.active);
}

test "short monitor: 80x12 syncs action visibility and until-end leaves read-only detail without stale Enter or losing draft" {
    const alloc = std.testing.allocator;
    const DraftTestInput = struct {
        edit_state: struct {
            input: std.ArrayList(u8) = .empty,
            cursor: usize = 0,
        } = .{},
        saved_draft: ?[]u8 = null,

        fn saveDraft(self: *@This(), a: std.mem.Allocator, text: []const u8) !void {
            if (self.saved_draft) |old| a.free(old);
            self.saved_draft = try a.dupe(u8, text);
        }

        fn deinit(self: *@This(), a: std.mem.Allocator) void {
            self.edit_state.input.deinit(a);
            if (self.saved_draft) |old| a.free(old);
        }
    };
    const App = struct {
        alloc: std.mem.Allocator,
        main_agent: MenuControlTestAgent,
        monitor_menu: monitor.menu.State = .{},
        input_runtime: DraftTestInput = .{},
        test_viewport: struct { cols: u16 = 80, budget: u16 = 2 } = .{},

        pub fn agent(self: *@This()) *MenuControlTestAgent {
            return &self.main_agent;
        }

        fn deinit(self: *@This()) void {
            self.input_runtime.deinit(self.alloc);
            self.monitor_menu.deinit(self.alloc);
            self.main_agent.monitors.deinit();
        }
    };

    var app: App = .{
        .alloc = alloc,
        .main_agent = .{ .monitors = .{ .alloc = alloc } },
    };
    defer app.deinit();

    try app.input_runtime.saveDraft(alloc, "original user draft");
    const id = try app.main_agent.monitors.addScheduledCommand(alloc, "", "ci", "echo ok", "5m", 300_000, 900_000, "DONE", testScheduleConfig());
    defer alloc.free(id);

    const Rt = Runtime(App);
    try Rt.openMenu(&app);
    // Open monitor-1 detail at 80x12 (budget=2): actions are [stop, pause, check_now] only.
    try std.testing.expect(try Rt.submitMenu(&app));
    try std.testing.expect(app.monitor_menu.detail_action_visible);
    try std.testing.expect(Rt.moveMenu(&app, 2));
    try std.testing.expectEqual(@as(?monitor.menu.Action, .check_now), app.monitor_menu.selected_action);
    try std.testing.expect(Rt.moveMenu(&app, 1));
    try std.testing.expectEqual(@as(?monitor.menu.Action, .check_now), app.monitor_menu.selected_action);
    try std.testing.expect(app.monitor_menu.detail_scroll > 0);

    // Shrinking to budget=1 (no room for action) clears detail_action_visible and blocks Enter.
    app.test_viewport = .{ .cols = 80, .budget = 1 };
    Rt.refreshMenuIfOpen(&app);
    try std.testing.expect(!app.monitor_menu.detail_action_visible);
    try std.testing.expect(try Rt.submitMenu(&app));
    try std.testing.expectEqual(@as(usize, 0), app.main_agent.monitors.pending_actions.items.len);

    // Restoring budget=2 restores action visibility; ending monitor-1 via `until` clears actions and preserves draft.
    app.test_viewport = .{ .cols = 80, .budget = 2 };
    Rt.refreshMenuIfOpen(&app);
    try std.testing.expect(app.monitor_menu.detail_action_visible);

    const res = try app.main_agent.monitors.completeScheduledRun(alloc, id, "DONE\n", 0, false, 100_000, true);
    defer res.deinit(alloc);
    try std.testing.expect(res == .post_final);

    Rt.refreshMenuIfOpen(&app);
    try std.testing.expectEqual(monitor.menu.Screen.detail, app.monitor_menu.screen);
    try std.testing.expectEqual(monitor.Status.ended, app.monitor_menu.openRow().?.status);
    try std.testing.expectEqual(@as(?monitor.menu.Action, null), app.monitor_menu.selected_action);
    try std.testing.expect(!app.monitor_menu.detail_action_visible);
    try std.testing.expect(try Rt.submitMenu(&app));
    try std.testing.expectEqual(@as(usize, 0), app.main_agent.monitors.pending_actions.items.len);
    try std.testing.expectEqualStrings("original user draft", app.input_runtime.saved_draft.?);
}

test "log eviction: logOutput evicts ended monitor instead of active, paused, or stopping monitors and clears Recent log_path" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const io = io_mod.getIo();

    const Agent = struct { monitors: monitor.Registry };
    const App = struct { alloc: std.mem.Allocator, main_agent: Agent, test_home: ?[]const u8 = null, test_session_id: ?[]const u8 = null };
    var app: App = .{ .alloc = alloc, .main_agent = .{ .monitors = .{ .alloc = alloc } }, .test_home = home, .test_session_id = "sess-evict" };
    defer app.main_agent.monitors.deinit();
    const Rt = Runtime(App);

    var ids: [output_log.max_session_logs][]u8 = undefined;
    var started: usize = 0;
    defer for (ids[0..started]) |id| alloc.free(id);
    for (0..output_log.max_session_logs) |idx| {
        ids[idx] = try app.main_agent.monitors.add(alloc, if (idx == 2) "" else "shell-1", "w", "tail -f x", null);
        started += 1;
        Rt.logOutput(&app, &app.main_agent, ids[idx], "sample\n");
    }
    for ([_][]const u8{ ids[0], ids[1] }) |id| {
        const p = try output_log.filePath(alloc, home, "sess-evict", id);
        defer alloc.free(p);
        const rolled = try alloc.print("{s}.1", .{p});
        defer alloc.free(rolled);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = rolled, .data = "old\n" });
    }

    const p3 = try app.main_agent.monitors.pause(alloc, ids[2]);
    defer p3.deinit(alloc);
    const p4 = try app.main_agent.monitors.pause(alloc, ids[3]);
    defer p4.deinit(alloc);
    try std.testing.expect(p3 == .paused and p4 == .stopping);
    try std.testing.expect(app.main_agent.monitors.removeWithReason(ids[1], .user_stopped, null));

    const id17 = try app.main_agent.monitors.add(alloc, "shell-17", "w", "tail -f x", null);
    defer alloc.free(id17);
    Rt.logOutput(&app, &app.main_agent, id17, "sample-17\n");

    const p2 = try output_log.filePath(alloc, home, "sess-evict", ids[1]);
    defer alloc.free(p2);
    const p2_rolled = try alloc.print("{s}.1", .{p2});
    defer alloc.free(p2_rolled);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, p2, .{}));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, p2_rolled, .{}));

    // Late write for ended monitor-2 when all 16 others are protected must evict monitor-2 itself and keep every protected log.
    Rt.logOutput(&app, &app.main_agent, ids[1], "late-2\n");
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, p2, .{}));
    for ([_][]const u8{ ids[0], ids[2], ids[3], id17 }) |id| {
        const p = try output_log.filePath(alloc, home, "sess-evict", id);
        defer alloc.free(p);
        _ = try std.Io.Dir.cwd().statFile(io, p, .{});
    }
    const rows = try app.main_agent.monitors.snapshotMenuRows(alloc, home, "sess-evict");
    defer {
        for (rows) |row| row.deinit(alloc);
        alloc.free(rows);
    }
    for (rows) |row| {
        if (std.mem.eql(u8, row.id, ids[1])) try std.testing.expect(!row.has_log_file and row.log_path == null) else try std.testing.expect(row.has_log_file and row.log_path != null);
    }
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
        .started_at_ms = 1750,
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
    item.run_active = true;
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

test "Activity keeps paused monitors visible without a running clock" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var item: monitor.menu.Row = .{ .kind = .stream, .id = "mon-4", .label = "ci", .body = "watch", .status = .paused, .started_at_ms = 1000, .stop_detail = "needs approval" };
    const paused = try activityMonitor(arena, item, .init(5000));
    try std.testing.expectEqualStrings("paused", paused.row.state);
    try std.testing.expectEqualStrings("", paused.row.duration);
    try std.testing.expectEqualStrings("needs approval", paused.work.facts[0].value);
    try std.testing.expect(!paused.ticking);
    item.kind = .scheduled_command;
    item.every = "30s";
    const schedule = try activityMonitor(arena, item, .init(5000));
    try std.testing.expectEqualStrings("paused", schedule.work.status);
    try std.testing.expectEqualStrings("every 30s", schedule.row.duration);
    try std.testing.expect(!schedule.ticking);
    item.status = .ended;
    item.stop_reason = .user_stopped;
    item.stop_detail = null;
    const ended = try activityMonitor(arena, item, .init(6000));
    try std.testing.expect(ended.ended and !ended.ticking);
    try std.testing.expectEqualStrings("ended", ended.row.state);
    try std.testing.expectEqualStrings("", ended.row.duration);
    try std.testing.expectEqualStrings("stopped", ended.work.facts[0].value);
}
