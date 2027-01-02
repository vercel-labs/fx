//! The app's side of monitors (`src/core/monitor/`): once a second the main
//! loop looks at each open TUI instance's monitors, passes new output through
//! `Registry.ingestRead`, writes every read to `mon-N.log`, and posts each event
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
const testing_allocator = @import("../shared/testing_allocator.zig");

const event = monitor.event;
const saved = monitor.saved;
const output_log = monitor.output_log;

/// Whether `agent` may run monitors: every open top-level TUI instance does
/// (first instance while `first_open`, and every launched `.instance`), while
/// subagents and a closed first instance never do.
pub fn agentRunsMonitors(monitor_enabled: bool, role: agents.Role, is_first_instance: bool, first_open: bool) bool {
    return monitor_enabled and role == .instance and (!is_first_instance or first_open);
}

/// How a monitor domain notice should reach an instance's transcript.
const NoticeRoute = enum { visible_direct, hidden_visit, defer_handoff };

fn noticeTarget(is_visible: bool, scrollback_handoff_pending: bool) NoticeRoute {
    if (is_visible) return .visible_direct;
    return if (scrollback_handoff_pending) .defer_handoff else .hidden_visit;
}

/// Pure cadence rule for live elapsed/countdown redraws: once per second only
/// while the `/monitor` menu is open and displaying at least one monitor.
fn menuTimeRefreshDue(active: bool, row_count: usize, now_ms: i64, last_refresh_ms: i64) bool {
    if (!active or row_count == 0) return false;
    return monitor.event.pollDue(now_ms, last_refresh_ms, monitor.menu.live_refresh_interval_ms);
}

noinline fn traceSchedulePermissionCheck(
    environment: command_environment.Environment,
    framed: bool,
    decision: permissions.RuleDecision,
) void {
    debug_trace.logf(
        "permission",
        "event=perm_identity.schedule_check v=1 env={t} framed={} decision={t}",
        .{ environment, framed, decision },
    );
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
                    // RULES H2: open newer format read-only and never rewrite it.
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
                    const workspace = if (comptime @hasField(App, "workspace_root")) app.workspace_root else "";
                    if (loaded.format == .legacy) {
                        // An older record holds no approval fx recorded, so it
                        // never starts. It stays untouched on disk until fx
                        // starts a monitor of its own (finding /284).
                        registry.keepLegacyRecord();
                        debug_trace.logf("monitor", "event=record_ignored reason=legacy count={d}", .{loaded.entries.len});
                        writeNotice(app, agent, .{
                            .topic = "monitor",
                            .tone = .warning,
                            .body = "kept an older monitor record; ask the agent to start its monitors again",
                        }, "restore_notice_failed");
                        return;
                    }
                    var batch: RestoreBatch = .{ .session_id = id, .workspace = workspace, .approvals = saved.loadApprovals(app.alloc, home, id) };
                    defer batch.deinit();
                    for (loaded.entries) |entry| {
                        batch.restoreOne(app, agent, entry) catch |err| {
                            batch.failed = true;
                            debug_trace.logf("monitor", "event=restore_failed id={s} err={t}", .{ monitor.traceId(entry.id), err });
                        };
                    }
                    batch.finish(app, agent, home, id);
                },
            }
        }

        // Every saved monitor fx approved and the person did not pause starts
        // again. Streams launch once every entry is back in the registry.
        const RestoreBatch = struct {
            const Pending = struct { entry: saved.Entry, config: monitor.StoredRunConfig };
            session_id: []const u8,
            workspace: []const u8,
            approvals: saved.Approvals,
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
                // The record alone proves nothing: only fx's approval of this
                // exact entry lets it start (finding /284).
                const approved = self.approvals.covers(self.session_id, entry);
                const plan = saved.planPreAdmission(entry, approved, self.workspace, registry.contains(entry.id), monitor.max_events);
                var arena = std.heap.ArenaAllocator.init(app.alloc);
                defer arena.deinit();
                var config: ?monitor.RunConfigInput = null;
                const hold: ?saved.PauseKind = switch (plan) {
                    .skip_exhausted, .skip_invalid => {
                        // Only fx's own record is fx's to rewrite: a reopen
                        // leaves an entry fx never approved as it is on disk.
                        if (approved) self.changed = true;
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
                    const reason = if (why == .already_paused) entry.pause_reason orelse "paused" else saved.defaultPauseReason(why);
                    try registry.restoreEntry(entry, null, reason);
                    if (approved) registry.markApproved(entry.id);
                    // A hold for lack of approval changes nothing on disk, so
                    // a reopen that finds nothing approved writes neither the
                    // record nor its approvals; the next change fx or the
                    // person makes replaces both.
                    if (!entry.paused and why != .unapproved) self.changed = true;
                    self.notePause(reason);
                    debug_trace.logf("monitor", "event=restore_paused id={s} reason={s}", .{ monitor.traceId(entry.id), @tagName(why) });
                } else if (entry.kind == .stream) {
                    if (self.count == self.pending.len) return error.TooManyMonitors;
                    var owned = try monitor.StoredRunConfig.cloneFrom(app.alloc, config orelse return error.MissingRunConfig);
                    errdefer owned.deinit();
                    try registry.restoreEntry(entry, null, null);
                    registry.markApproved(entry.id);
                    self.pending[self.count] = .{ .entry = entry, .config = owned };
                    self.count += 1;
                } else {
                    try registry.restoreEntry(entry, config, null);
                    registry.markApproved(entry.id);
                    self.noteRestored(entry);
                }
            }

            fn noteRestored(self: *RestoreBatch, entry: saved.Entry) void {
                self.restored += 1;
                debug_trace.logf("monitor", "event=restored id={s} kind={s} events_emitted={d}", .{ monitor.traceId(entry.id), @tagName(entry.kind.?), entry.events_emitted });
            }

            fn finish(self: *RestoreBatch, app: *App, agent: *AppAgent, home: []const u8, id: []const u8) void {
                const registry = &agent.monitors;
                const runtime = &agent.managed_executions;
                if (self.failed) registry.setReadOnlyRecord(true);
                var launch_failed = false;
                for (self.pending[0..self.count]) |*pending| {
                    const entry = pending.entry;
                    var exec_id_buf: [64]u8 = undefined;
                    const exec_id = monitor.launchCommand(runtime, app.alloc, &exec_id_buf, entry.command, pending.config.toInput(), .{ .output = .{ .registry = registry, .id = entry.id, .until = entry.until } }) catch |err| {
                        debug_trace.logf("monitor", "event=stream_restore_launch_failed id={s} err={t}", .{ monitor.traceId(entry.id), err });
                        registry.pauseItem(entry.id, "command failed to restart");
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
                if (launch_failed or self.changed) {
                    registry.markUnsaved();
                    _ = registry.persistNow(app.alloc, home, id, 1);
                }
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

        /// Flushes any unsaved monitor record change for `agent`'s `session_id`
        /// right before `closeV2Session` releases its exclusive writer lock
        /// (RULES D2). Synchronously stops active commands, draining final output
        /// to `mon-N.log`; every monitor starts again on reopen.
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
                } else |err| {
                    debug_trace.logf("monitor", "event=close_stop_failed id={s} err={t}", .{ monitor.traceId(entry.id), err });
                }
                registry.clearExecForClose(entry.id);
            }

            if (registry.hasUnsaved()) {
                switch (registry.persistNow(app.alloc, home, session_id, monitor.stop_save_max_attempts)) {
                    .saved => |count| debug_trace.logf("monitor", "event=record_flushed count={d}", .{count}),
                    .unsaved_session, .read_only, .skipped => {},
                    .failed => |err| {
                        debug_trace.logf("monitor", "event=record_flush_failed err={t}", .{err});
                        if (registry.noteSaveFailed()) reportSaveFailure(app, agent, err);
                        return;
                    },
                }
            }
            if (registry.totalCount() == 0 and !registry.isReadOnlyRecord()) {
                output_log.removeSession(app.alloc, home, session_id);
            }
        }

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
            registry.freeKept(kept);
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
                debug_trace.logf("monitor", "event=record_save_failed err={t}", .{err});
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
        /// loop each pass, only after the first frame has painted (RULES P1).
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
                debug_trace.logf("monitor", "event=menu_refresh_failed err={t}", .{err});
            if (app.monitor_menu.open_id) |open_id| {
                if (std.mem.eql(u8, open_id, mon_id)) {
                    if (sync_action) |preferred| {
                        if (app.monitor_menu.openRow()) |row| app.monitor_menu.syncOpenSelection(row, preferred);
                    }
                    setDetailFeedback(app, msg, is_error) catch |err|
                        debug_trace.logf("monitor", "event=control_feedback_failed id={s} err={t}", .{ monitor.traceId(mon_id), err });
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
                                debug_trace.logf("monitor", "event=pause_feedback_failed id={s} err={t}", .{ monitor.traceId(o.id), err });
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
                    debug_trace.logf("monitor", "event=notice_format_failed id={s} err={t}", .{ monitor.traceId(notice.monitor_id), err });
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

        /// Opens the inline `/monitor` menu for the currently visible instance.
        pub fn openMenu(app: *App) !void {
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
        /// the currently visible instance. Returns false when `id` is no longer
        /// running, leaving `monitor_menu` closed.
        pub fn openDetail(app: *App, id: []const u8) !bool {
            if (comptime !has_menu) return false;
            const shown = agents.screenAgentOf(app);
            if (comptime !@hasField(@TypeOf(shown.*), "monitors")) return false;
            const home = logHomeDir();
            const session_id = logSessionId(shown);
            const rows = try shown.monitors.snapshotMenuRows(app.alloc, home, session_id);
            const found_idx: ?usize = for (rows, 0..) |row, idx| {
                if (std.mem.eql(u8, row.id, id)) break idx;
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

        fn refreshMenuIfOpen(app: *App) void {
            if (comptime !has_menu) return;
            if (!app.monitor_menu.active) return;
            const shown = agents.screenAgentOf(app);
            if (comptime !@hasField(@TypeOf(shown.*), "monitors")) return;
            refreshMenuRows(app, shown) catch |err|
                debug_trace.logf("monitor", "event=menu_refresh_failed err={t}", .{err});
        }

        fn refreshMenuRows(app: *App, agent: *AppAgent) !void {
            const now_ms = io_mod.milliTimestamp();
            const home = logHomeDir();
            const session_id = logSessionId(agent);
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

        pub fn syncMenuFilter(app: *App) void {
            if (comptime !has_menu) return;
            if (!app.monitor_menu.active) return;
            switch (app.monitor_menu.screen) {
                .list => {
                    var buf: [monitor.max_monitors]monitor.menu.Row = undefined;
                    const filtered = monitor.menu.filterRows(
                        app.monitor_menu.rows,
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
                    var buf: [monitor.max_monitors]monitor.menu.Row = undefined;
                    const filtered = monitor.menu.filterRows(
                        app.monitor_menu.rows,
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

        fn enterMenuItem(app: *App) !bool {
            if (comptime !has_menu) return false;
            if (!app.monitor_menu.active or app.monitor_menu.screen != .list) return false;
            var buf: [monitor.max_monitors]monitor.menu.Row = undefined;
            const filtered = monitor.menu.filterRows(
                app.monitor_menu.rows,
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

        fn logHomeDir() ?[]const u8 {
            return io_mod.homeDir();
        }

        fn logSessionId(agent: *AppAgent) ?[]const u8 {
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
            if (!registry.takePoll(now_ms)) return;
            const seen = registry.seen(app.alloc) catch |err| {
                debug_trace.logf("monitor", "event=poll_dropped reason={t}", .{err});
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
                debug_trace.logf("monitor", "event=session_follow_deferred err={t}", .{err});
                return false;
            };
            defer Agents.clearAwaitingMonitorRestore(app, agent);
            if (followed.departed) |departed| stopDeparted(app, agent, registry, departed);
            if (followed.opened) restoreSession(app, agent);
            return true;
        }

        /// Stops the monitors of a session that is no longer open, in the
        /// background so the loop never waits on a command. The departed
        /// session's record was already flushed before its writer lock closed,
        /// so this path never modifies disk after unlock (RULES D2).
        fn stopDeparted(app: *App, agent: *AppAgent, registry: *monitor.Registry, departed: monitor.Registry.Departed) void {
            debug_trace.logf("monitor", "event=session_changed count={d}", .{departed.exec_ids.len});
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
                debug_trace.logf("monitor", "event=stop_inline reason={t}", .{err});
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
                debug_trace.logf("monitor", "event=pause_stop_inline reason={t}", .{err});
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
                    debug_trace.logf("monitor", "event=pause_stop_failed id={s} exec_id={s} err={t}", .{ monitor.traceId(mon_id), monitor.traceId(exec_id), err });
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
                debug_trace.logf("monitor", "event=stop_failed exec_id={s} reason={s} err={t}", .{ monitor.traceId(exec_id), reason, err });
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
                    debug_trace.logf("monitor", "event=stop_failed exec_id={s} reason={s} err={t}", .{ monitor.traceId(exec_id), reason, err });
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
                    debug_trace.logf("monitor", "event=record_save_failed err={t}", .{err});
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
                        debug_trace.logf("monitor", "event={s} err={t}", .{ err_event, err });
                },
                .hidden_visit => if (comptime @hasField(App, "child_agents")) {
                    Agents.writeNoticeForAgent(app, agent, notice, true) catch |err|
                        debug_trace.logf("monitor", "event={s} err={t}", .{ err_event, err });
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
            const runtime = &agent.managed_executions;
            var exec_id_buf: [64]u8 = undefined;
            const exec_id = monitor.launchCommand(runtime, app.alloc, &exec_id_buf, command, config, .{
                .timeout_ms = monitor.runTimeoutMs(),
                .output = .{ .registry = registry, .id = mon_id, .until = until },
            }) catch |err| {
                debug_trace.logf("monitor", "event=scheduled_launch_failed id={s} err={t}", .{ monitor.traceId(mon_id), err });
                registry.cancelScheduledInFlight(mon_id);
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
                        debug_trace.logf("monitor", "event=scheduled_read_deferred id={s} reason={t}", .{ monitor.traceId(item.id), err });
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
                debug_trace.logf("monitor", "event=scheduled_complete_failed id={s} err={t}", .{ monitor.traceId(mon_id), err });
                return;
            };
            defer outcome.deinit(app.alloc);
            // Persist settled state (baseline, events) promptly.
            switch (registry.persistNow(app.alloc, io_mod.homeDir(), Session.activeSessionId(agent), 1)) {
                .saved, .unsaved_session, .read_only, .skipped => {},
                .failed => |err| {
                    debug_trace.logf("monitor", "event=record_save_failed err={t}", .{err});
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
                debug_trace.logf("monitor", "event=reminder_failed id={s} err={t}", .{ monitor.traceId(item.id), err });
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
                debug_trace.logf("monitor", "event=post_failed id={s} reason={t}", .{ monitor.traceId(mon_id), err });
                return;
            };
            defer mem_utils.free(app.alloc, framed);
            // Only ordinary messages consume a queue reservation. A final
            // report must still be delivered when that queue is full.
            const ended = post.reason != null;
            if (!ended) reserved.* = false;
            app.postAgentMessage(agent, framed, .child, if (ended) .report else .message) catch |err| {
                debug_trace.logf("monitor", "event=post_failed id={s} reason={t}", .{ monitor.traceId(mon_id), err });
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

        /// Returns the saved permission rules that apply to `agent`. The caller
        /// frees the returned state with `deinit(app.alloc)`.
        noinline fn snapshotEffectivePermissionState(app: *App, agent: *AppAgent, mode: types.PermissionMode) !session_permission_state.State {
            if (comptime agents.hasAgentField(App, "child_run")) if (agent.child_run) |*run| {
                var snap = try run.authority_resolver.resolveForUser(app.alloc, run.child_id, mode);
                defer snap.deinit(app.alloc);
                const state = snap.permission_state;
                snap.permission_state = .{};
                return state;
            };
            if (comptime agents.hasAgentField(App, "role")) if (agent.role == .subagent) return error.PermissionStateUnavailable;
            return agent.session.snapshotPermissionState(app.alloc);
        }

        fn reminderPolicyDenialReason(app: *App, agent: *AppAgent, start_args_json: ?[]const u8) ?[]const u8 {
            if (comptime !@hasField(App, "permission_engine")) return null;
            const mode = app_permission_runtime.Runtime(App).modeOf(app, agent);
            if (mode == .yolo) return null;
            if (permissions.rulesHideTool(app.permission_engine.rules, "monitor")) {
                return "permission rule now denies this monitor";
            }
            if (start_args_json) |args_json| {
                if (comptime @hasDecl(@TypeOf(agent.session), "snapshotPermissionState")) {
                    // Rules fx cannot read may deny this reminder, so it stops (`RULES.md` S1).
                    var state = snapshotEffectivePermissionState(app, agent, mode) catch
                        return "could not check saved permission rules";
                    defer state.deinit(app.alloc);
                    if (state.rules.items.len > 0) {
                        var key_arena_state = std.heap.ArenaAllocator.init(app.alloc);
                        defer key_arena_state.deinit();
                        const workspace = if (comptime @hasField(App, "workspace_root")) app.workspace_root else "";
                        const denied = tool_admission.savedReminderDeny(key_arena_state.allocator(), state, workspace, args_json) catch
                            return "could not check saved permission rules";
                        if (denied) return "permission rule now denies this monitor";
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
                const mode = app_permission_runtime.Runtime(App).modeOf(app, agent);
                if (mode != .yolo) {
                    var check_arena_state = std.heap.ArenaAllocator.init(app.alloc);
                    defer check_arena_state.deinit();
                    const check_arena = check_arena_state.allocator();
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
                    var rule_ctx = scheduled_ctx;
                    rule_ctx.command = command;
                    // Configured rules fx cannot check may deny this run, so it stops (`RULES.md` S1).
                    const identity = tool_admission.commandStateIdentity(check_arena, rule_ctx) catch
                        return "could not check permission rules";
                    const target = permissions.commandTarget(check_arena, fp.resolved_cwd, identity) catch
                        return "could not check permission rules";
                    const decision = permissions.ruleDecisionFor(
                        app.alloc,
                        app.permission_engine.rules,
                        if (comptime @hasField(App, "workspace_root")) app.workspace_root else fp.resolved_cwd,
                        "run_command",
                        target,
                        .command_cwd,
                    ) catch return "could not check permission rules";
                    traceSchedulePermissionCheck(
                        fp.environment,
                        (rule_ctx.environment != .legacy or
                            rule_ctx.execution_mode == .tty or
                            rule_ctx.placement != .local) and
                            command_environment.isExplicitPermissionCommandIdentity(identity),
                        decision,
                    );
                    if (decision == .deny) return "permission rule now denies this monitor";
                    if (comptime @hasDecl(@TypeOf(agent.session), "snapshotPermissionState")) {
                        // Rules fx cannot read may deny this run, so it stops (`RULES.md` S1).
                        var state = snapshotEffectivePermissionState(app, agent, mode) catch
                            return "could not check saved permission rules";
                        defer state.deinit(app.alloc);
                        if (state.rules.items.len > 0) {
                            // The same deny check as admission: the schedule's key and the plain
                            // run's key, so either `/permissions remember deny monitor ...` or
                            // `/permissions remember deny shell ...` stops the schedule, also when
                            // the deny was saved before keys named the shell profile.
                            const denied = tool_admission.savedRunDeny(check_arena, state, scheduled_ctx) catch
                                return "could not check saved permission rules";
                            if (denied) return "permission rule now denies this monitor";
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

        /// Reads new command output, logs it to `mon-N.log`, runs `Registry.ingestRead`,
        /// and posts any resulting event directly to the worker's mail queue.
        fn read(app: *App, agent: anytype, registry: *monitor.Registry, item: monitor.Seen, now_ms: i64, due: bool) void {
            const runtime = &agent.managed_executions;
            var prepared = runtime.wait(app.alloc, item.exec_id, 0, null) catch |err| {
                debug_trace.logf("monitor", "event=read_deferred id={s} reason={t}", .{ monitor.traceId(item.id), err });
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
                debug_trace.logf("monitor", "event=read_deferred id={s} reason={t}", .{ monitor.traceId(item.id), err });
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

        /// Gives a read's output back to the entry, so a later read carries it.
        fn cancelRead(runtime: *managed_execution.Runtime, exec_id: []const u8, reservation_id: u64) void {
            runtime.cancelDelivery(exec_id, reservation_id) catch |err|
                debug_trace.logf("monitor", "event=cancel_failed exec_id={s} err={t}", .{ monitor.traceId(exec_id), err });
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
                    debug_trace.logf("monitor", "event=log_failed id={s} err={t}", .{ monitor.traceId(id), err });
                    var buf: [192]u8 = undefined;
                    const msg = std.mem.print(&buf, "Could not write the log for {s} ({s}). Monitoring continues, but the log is incomplete.", .{ id, @errorName(err) }) catch "Could not write the monitor log.";
                    writeNotice(app, agent, .{ .topic = "monitor", .tone = .warning, .body = msg }, "log_notice_failed");
                },
            }
        }

        /// Takes a read's output off the entry once kept.
        fn commitRead(runtime: *managed_execution.Runtime, exec_id: []const u8, reservation_id: u64) void {
            runtime.commitDelivery(exec_id, reservation_id) catch |err|
                debug_trace.logf("monitor", "event=commit_failed exec_id={s} err={t}", .{ monitor.traceId(exec_id), err });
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
    const id = try registry.start(app.alloc, .{ .label = "build", .command = "echo status", .until = null }, .{ .stream = "shell-1" }, 0);
    defer app.alloc.free(id);
    var reserved = true;
    const update = try registry.ingestRead(app.alloc, id, .{ .bytes = "first\n" }, .running, 100, true, reserved);
    defer update.deinit(app.alloc);
    Runtime(App).postOutcome(&app, &app.main_agent, &registry, id, update, true, &reserved);
    try std.testing.expectEqual(Mail.message, app.last);
    try std.testing.expect(!reserved);
    const done = try registry.ingestRead(app.alloc, id, .{ .bytes = "last\n" }, .{ .completed = .{ .exit_code = 0 } }, 200, true, reserved);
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

fn savedRuleState(
    alloc: std.mem.Allocator,
    key: session_permission_state.RuleKey,
    decision: session_permission_state.Decision,
) !session_permission_state.State {
    var empty: session_permission_state.State = .{};
    defer empty.deinit(alloc);
    var applied = try session_permission_state.apply(alloc, empty, .{ .set = .{
        .key = key,
        .display_identity = "echo ok",
        .decision = decision,
        .expected_generation = null,
    } });
    return applied.takeApplied() orelse error.TestExpectedAppliedState;
}

test "a scheduled monitor run stops on a command deny saved before keys named the shell profile, and when fx cannot read the saved rules" {
    const alloc = std.testing.allocator;
    const Session = struct {
        state: session_permission_state.State = .{},
        unreadable: bool = false,

        pub fn snapshotPermissionState(self: *@This(), a: std.mem.Allocator) !session_permission_state.State {
            if (self.unreadable) return error.OutOfMemory;
            return session_permission_state.dupe(a, self.state);
        }
    };
    const Agent = struct { session: Session = .{} };
    const App = struct {
        alloc: std.mem.Allocator = std.testing.allocator,
        main_agent: Agent = .{},
        permission_engine: permissions.PermissionEngine = .{},
    };
    const Rt = Runtime(App);

    // A schedule admitted in the clean profile, as fx admits it today.
    const fingerprint: command_admission.AdmissionFingerprint = .{
        .command = "echo ok",
        .resolved_cwd = "/tmp",
        .target_os = .linux,
        .environment = .{ .clean = "/bin/sh" },
        .monitor_kind = .scheduled,
        .monitor_every = "5m",
    };
    var run_cfg = try monitor.StoredRunConfig.cloneFrom(alloc, .{
        .cwd = "/tmp",
        .environment = .{ .clean = "/bin/sh" },
        .authority = .{ .shell_allowed = .{ .fingerprint = fingerprint, .source = .interactive_once } },
    });
    defer run_cfg.deinit();

    // Rules saved before keys named the profile: the command text alone, for the schedule and for a plain run.
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const scheduled: command_admission.CommandContext = .{
        .command = "echo ok",
        .resolved_cwd = "/tmp",
        .target_os = .linux,
        .monitor_kind = .scheduled,
        .monitor_every = "5m",
    };
    var plain = scheduled;
    plain.monitor_kind = .none;
    plain.monitor_every = null;

    const Case = struct { context: command_admission.CommandContext, decision: session_permission_state.Decision, stops: bool };
    for ([_]Case{
        .{ .context = scheduled, .decision = .deny, .stops = true },
        .{ .context = plain, .decision = .deny, .stops = true },
        // Such an allow approves nothing, and nothing here denies the run either.
        .{ .context = scheduled, .decision = .allow, .stops = false },
    }) |case| {
        var app: App = .{};
        app.main_agent.session.state = try savedRuleState(alloc, try tool_admission.commandStateKeyForContext(arena, case.context), case.decision);
        defer app.main_agent.session.state.deinit(alloc);
        const reason = Rt.schedulePolicyDenialReason(&app, &app.main_agent, "echo ok", &run_cfg);
        std.testing.expectEqual(case.stops, reason != null) catch |err| {
            std.debug.print("case {s} {s}\n", .{ @tagName(case.context.monitor_kind), @tagName(case.decision) });
            return err;
        };
    }

    // When fx cannot read the saved rules, it cannot tell whether one denies the run, so the run stops.
    var unreadable: App = .{ .main_agent = .{ .session = .{ .unreadable = true } } };
    try std.testing.expectEqualStrings(
        "could not check saved permission rules",
        Rt.schedulePolicyDenialReason(&unreadable, &unreadable.main_agent, "echo ok", &run_cfg) orelse return error.TestExpectedReason,
    );
}

/// A session whose saved rules fail to read with `failure`, or read as `state`.
const RecheckTestSession = struct {
    state: session_permission_state.State = .{},
    failure: ?anyerror = null,

    pub fn snapshotPermissionState(self: *@This(), a: std.mem.Allocator) !session_permission_state.State {
        if (self.failure) |err| return err;
        return session_permission_state.dupe(a, self.state);
    }
};

const RecheckTestApp = struct {
    alloc: std.mem.Allocator = std.testing.allocator,
    main_agent: struct { session: RecheckTestSession = .{} } = .{},
    permission_engine: permissions.PermissionEngine = .{},
};

test "a scheduled monitor run stops whenever a failed allocation keeps fx from checking its permission rules" {
    const alloc = std.testing.allocator;
    const Rt = Runtime(RecheckTestApp);
    var run_cfg = try monitor.StoredRunConfig.cloneFrom(alloc, .{
        .cwd = "/tmp",
        .environment = .{ .clean = "/bin/sh" },
        .authority = .{ .shell_allowed = .{ .fingerprint = .{
            .command = "echo ok",
            .resolved_cwd = "/tmp",
            .target_os = .linux,
            .environment = .{ .clean = "/bin/sh" },
            .monitor_kind = .scheduled,
            .monitor_every = "5m",
        }, .source = .interactive_once } },
    });
    defer run_cfg.deinit();
    // A configured rule and a saved rule that do not match, so every check runs and none denies.
    var configured = [_]types.PermissionRule{.{ .permission = @constCast("bash"), .pattern = @constCast("rm *"), .action = .deny }};
    const other: command_admission.CommandContext = .{ .command = "rm -rf build", .resolved_cwd = "/tmp", .target_os = .linux };
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var saved_rules = try savedRuleState(alloc, try tool_admission.commandStateKeyForContext(arena_state.allocator(), other), .deny);
    defer saved_rules.deinit(alloc);

    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing: testing_allocator.OneShotFailure = .{ .child = testing_allocator.no_resize, .fail_index = fail_index };
        var app: RecheckTestApp = .{ .alloc = failing.allocator() };
        app.permission_engine.rules = .{ .rules = &configured };
        app.main_agent.session.state = saved_rules;
        const reason = Rt.schedulePolicyDenialReason(&app, &app.main_agent, "echo ok", &run_cfg);
        if (!failing.induced) {
            // Every allocation succeeded: nothing denies the run.
            try std.testing.expectEqual(@as(?[]const u8, null), reason);
            break;
        }
        std.testing.expect(std.mem.startsWith(u8, reason orelse "", "could not check")) catch |err| {
            std.debug.print("allocation {d} failed and the run went on\n", .{fail_index});
            return err;
        };
    }
    try std.testing.expect(fail_index > 0);
}

test "a reminder stops when fx cannot read its saved rules, and one too long for a saved rule keeps running" {
    const alloc = std.testing.allocator;
    const Rt = Runtime(RecheckTestApp);
    const short_args = "{\"action\":\"start\",\"prompt\":\"check the build\"}";

    // Saved rules that do not read, as a corrupt state would, cannot be checked: the reminder stops.
    {
        var app: RecheckTestApp = .{};
        app.main_agent.session.failure = error.InvalidPermissionState;
        try std.testing.expectEqualStrings(
            "could not check saved permission rules",
            Rt.reminderPolicyDenialReason(&app, &app.main_agent, short_args) orelse return error.TestExpectedReason,
        );
    }

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const short_key = try tool_admission.monitorReminderStateKey(arena, "", short_args);
    // A saved deny on the reminder stops it; a saved allow does not.
    for ([_]session_permission_state.Decision{ .deny, .allow }) |decision| {
        var app: RecheckTestApp = .{};
        app.main_agent.session.state = try savedRuleState(alloc, short_key, decision);
        defer app.main_agent.session.state.deinit(alloc);
        const reason = Rt.reminderPolicyDenialReason(&app, &app.main_agent, short_args);
        try std.testing.expectEqual(decision == .deny, reason != null);
    }

    // A failed allocation anywhere in the check keeps fx from reading the saved rules, so the reminder stops.
    {
        var saved_rules = try savedRuleState(alloc, short_key, .allow);
        defer saved_rules.deinit(alloc);
        var fail_index: usize = 0;
        while (true) : (fail_index += 1) {
            var failing: testing_allocator.OneShotFailure = .{ .child = testing_allocator.no_resize, .fail_index = fail_index };
            var app: RecheckTestApp = .{ .alloc = failing.allocator() };
            app.main_agent.session.state = saved_rules;
            const reason = Rt.reminderPolicyDenialReason(&app, &app.main_agent, short_args);
            if (!failing.induced) {
                try std.testing.expectEqual(@as(?[]const u8, null), reason);
                break;
            }
            std.testing.expectEqualStrings("could not check saved permission rules", reason orelse "") catch |err| {
                std.debug.print("allocation {d} failed and the reminder went on\n", .{fail_index});
                return err;
            };
        }
        try std.testing.expect(fail_index > 0);
    }

    // Arguments too long to name a saved rule can match none, as in admission, so the reminder goes on.
    const long_prompt = try arena.alloc(u8, 4096);
    @memset(long_prompt, 'x');
    const long_args = try arena.print("{{\"action\":\"start\",\"prompt\":\"{s}\"}}", .{long_prompt});
    try std.testing.expectError(error.InvalidPermissionIdentity, tool_admission.monitorReminderStateKey(arena, "", long_args));
    var app: RecheckTestApp = .{};
    app.main_agent.session.state = try savedRuleState(alloc, short_key, .deny);
    defer app.main_agent.session.state.deinit(alloc);
    try std.testing.expectEqual(@as(?[]const u8, null), Rt.reminderPolicyDenialReason(&app, &app.main_agent, long_args));
}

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
    const sched_id = try app.main_agent.monitors.start(alloc, .{ .label = "ci", .command = "echo ok", .every = "5m" }, .{ .scheduled_command = testScheduleConfig() }, 600_000);
    defer alloc.free(sched_id);
    app.main_agent.monitors.cancelScheduledInFlight(sched_id);
    const stream_id = try app.main_agent.monitors.start(alloc, .{ .label = "logs", .command = "tail -f log", .until = null }, .{ .stream = "shell-2" }, 0);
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
    try std.testing.expectEqual(@as(usize, 1), blk: {
        const act = app.main_agent.monitors.activity();
        break :blk act.count + act.reminders;
    });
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

    // Invisible action guard: shrink viewport to 1 row so no action fits; Enter must NOT stop mon-1.
    app.test_viewport = .{ .cols = 40, .budget = 1 };
    app.monitor_menu.detail_scroll = 0;
    app.monitor_menu.selected_action = .stop;
    try std.testing.expect(try Rt.submitMenu(&app));
    try std.testing.expect(app.main_agent.monitors.contains(sched_id));
    app.test_viewport = .{ .cols = 100, .budget = monitor_menu_presentation.max_inline_rows };

    // Anti-stale guard: when mon-1 ends in background while Stop is selected,
    // the menu goes back to the list and Enter only opens the next detail.
    try std.testing.expect(app.main_agent.monitors.remove(sched_id));
    Rt.refreshMenuIfOpen(&app);
    try std.testing.expectEqual(monitor.menu.Screen.list, app.monitor_menu.screen);
    try std.testing.expectEqual(@as(?monitor.menu.Action, null), app.monitor_menu.selected_action);
    try std.testing.expect(try Rt.submitMenu(&app));
    {
        var drained = app.main_agent.monitors.drainDeferredActions();
        defer drained.deinit();
        try std.testing.expectEqual(@as(usize, 0), drained.items().len);
    }

    // A stream can resume only after its process stops.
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
    if (switched.departed) |departed| {
        for (departed.exec_ids) |exec_id| mem_utils.free(app.main_agent.monitors.alloc, exec_id);
        mem_utils.free(app.main_agent.monitors.alloc, departed.exec_ids);
    }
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

test "short monitor: 80x12 syncs action visibility and until-end goes back to the list without stale Enter or losing draft" {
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
    const id = try app.main_agent.monitors.start(alloc, .{ .label = "ci", .command = "echo ok", .every = "5m", .until = "DONE" }, .{ .scheduled_command = testScheduleConfig() }, 600_000);
    defer alloc.free(id);
    app.main_agent.monitors.cancelScheduledInFlight(id);

    const Rt = Runtime(App);
    try Rt.openMenu(&app);
    // Open mon-1 detail at 80x12 (budget=2): actions are [stop, pause, check_now] only.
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

    // Restoring budget=2 restores action visibility; ending mon-1 via `until` closes its detail and preserves draft.
    app.test_viewport = .{ .cols = 80, .budget = 2 };
    Rt.refreshMenuIfOpen(&app);
    try std.testing.expect(app.monitor_menu.detail_action_visible);

    const res = try app.main_agent.monitors.completeScheduledRead(alloc, id, .{ .bytes = "DONE\n" }, 0, false, 100_000, true);
    defer res.deinit(alloc);
    try std.testing.expect(res == .post_final);

    Rt.refreshMenuIfOpen(&app);
    try std.testing.expectEqual(monitor.menu.Screen.list, app.monitor_menu.screen);
    try std.testing.expect(app.monitor_menu.openRow() == null);
    try std.testing.expectEqual(@as(?monitor.menu.Action, null), app.monitor_menu.selected_action);
    try std.testing.expect(!(try Rt.submitMenu(&app)));
    try std.testing.expectEqual(@as(usize, 0), app.main_agent.monitors.pending_actions.items.len);
    try std.testing.expectEqualStrings("original user draft", app.input_runtime.saved_draft.?);
}

const perm_id_prefixes = [_][]const u8{
    "",
    "@fx-placement:remote:prj_1:",
    "@fx-terminal-env:user:8:/bin/zsh::",
    "@fx-shell-mode:tty:",
    "@fx-workspace-clean:",
    "@fx-terminal-env:clean:9:/bin/bash::",
    "@fx-placement:isolated/media:prj_1:",
    "@fx-any-env:",
};

fn permIdBashRule(pattern: []const u8, action: types.PermissionAction) types.PermissionRule {
    return .{ .permission = @constCast("bash"), .pattern = @constCast(pattern), .action = action };
}

fn permIdScheduleConfig(
    alloc: std.mem.Allocator,
    cmd: []const u8,
    env: command_environment.Environment,
    remote: bool,
) !monitor.StoredRunConfig {
    var cfg = testScheduleConfig();
    cfg.environment = env;
    cfg.sandbox = if (remote) &.{
        .provider = &.{},
        .state_dir = "/fx/state",
        .workspace_root = "/tmp",
        .grace_ms = 700,
        .builtin = .{
            .team_id = "t",
            .team_slug = "a",
            .project_id = "prj_1",
            .project_name = "r",
            .user_id = "u",
            .token_sha256 = "00",
        },
    } else null;
    cfg.authority.shell_allowed.fingerprint = .{
        .command = cmd,
        .resolved_cwd = "/tmp",
        .target_os = .linux,
        .environment = env,
        .placement = if (remote) .remote else .local,
        .monitor_kind = .scheduled,
        .monitor_every = "5m",
    };
    return monitor.StoredRunConfig.cloneFrom(alloc, cfg);
}

fn permIdExpectRuleParity(
    arena: std.mem.Allocator,
    rules: types.PermissionRuleSet,
    cmd: []const u8,
    cfg: *const monitor.StoredRunConfig,
    want: bool,
) !void {
    const fp = managed_execution.admittedFingerprint(cfg.authority);
    const id = try tool_admission.commandStateIdentity(arena, .{
        .command = cmd,
        .resolved_cwd = fp.resolved_cwd,
        .target_os = fp.target_os,
        .environment = fp.environment,
        .execution_mode = fp.execution_mode,
        .placement = fp.placement,
        .placement_profile = fp.placement_profile,
        .sandbox = if (cfg.sandbox) |*sb| sb else null,
        .monitor_kind = fp.monitor_kind,
        .monitor_every = fp.monitor_every,
    });
    const target = try permissions.commandTarget(arena, fp.resolved_cwd, id);
    const direct = try permissions.ruleDecisionFor(arena, rules, fp.resolved_cwd, "run_command", target, .command_cwd);
    try std.testing.expectEqual(want, direct == .deny);
    var app: RecheckTestApp = .{ .permission_engine = .{ .rules = rules } };
    const got = Runtime(RecheckTestApp).schedulePolicyDenialReason(&app, &app.main_agent, cmd, cfg);
    try std.testing.expectEqual(want, got != null);
}

test "permission identity: schedulePolicyDenialReason frames monitor commands without stripping" {
    const alloc = std.testing.allocator;
    const Rt = Runtime(RecheckTestApp);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var trace = try debug_trace.TestTraceFile.start(alloc, "perm-id-mon.log", "permission");
    defer trace.deinit(alloc);

    const envs = [_]command_environment.Environment{
        .{ .user = "/bin/zsh" },
        .{ .clean = "/bin/zsh" },
        .workspace_clean,
    };
    var deny_fx = [_]types.PermissionRule{permIdBashRule("@fx-*", .deny)};
    var deny_echo = [_]types.PermissionRule{permIdBashRule("echo safe", .deny)};
    var last_wins = [_]types.PermissionRule{ permIdBashRule("*", .deny), permIdBashRule("echo safe", .allow) };
    for (envs) |env| {
        for ([_]bool{ false, true }) |remote| {
            for (perm_id_prefixes[0..5], 0..) |pfx, idx| {
                const cmd = try std.mem.concat(arena, u8, &.{ pfx, "echo safe" });
                var cfg = try permIdScheduleConfig(alloc, cmd, env, remote);
                defer cfg.deinit();
                try permIdExpectRuleParity(arena, .{ .rules = &deny_fx }, cmd, &cfg, idx > 0);
                try permIdExpectRuleParity(arena, .{ .rules = &deny_echo }, cmd, &cfg, idx == 0);
                try permIdExpectRuleParity(arena, .{ .rules = &last_wins }, cmd, &cfg, idx > 0);
            }
        }
    }
    // Divergent fp.command vs launch command uses launch command for rule framing.
    var diff_cfg = try permIdScheduleConfig(alloc, "echo safe", .{ .user = "/bin/zsh" }, false);
    defer diff_cfg.deinit();
    const spoof = "@fx-placement:remote:prj_1:echo safe";
    try permIdExpectRuleParity(arena, .{ .rules = &deny_fx }, spoof, &diff_cfg, true);
    try permIdExpectRuleParity(arena, .{ .rules = &deny_echo }, spoof, &diff_cfg, false);

    const text = try trace.finish(alloc, 64 * 1024);
    defer alloc.free(text);
    const ev_none = "event=perm_identity.schedule_check v=1 env=user framed=true decision=none";
    const ev_deny = "event=perm_identity.schedule_check v=1 env=user framed=true decision=deny";
    try std.testing.expect(std.mem.find(u8, text, ev_none) != null);
    try std.testing.expect(std.mem.find(u8, text, ev_deny) != null);
    try std.testing.expect(std.mem.find(u8, text, "framed=false") == null);

    var leg_trace = try debug_trace.TestTraceFile.start(alloc, "perm-id-mon-leg.log", "permission");
    defer leg_trace.deinit(alloc);
    var leg_cfg = try permIdScheduleConfig(alloc, spoof, .legacy, false);
    defer leg_cfg.deinit();
    try permIdExpectRuleParity(arena, .{ .rules = &deny_fx }, spoof, &leg_cfg, false);
    const leg_text = try leg_trace.finish(alloc, 16 * 1024);
    defer alloc.free(leg_text);
    const ev_leg = "event=perm_identity.schedule_check v=1 env=legacy framed=false decision=none";
    try std.testing.expect(std.mem.find(u8, leg_text, ev_leg) != null);

    var remote_cfg = try permIdScheduleConfig(alloc, "echo safe", .{ .clean = "/bin/zsh" }, true);
    defer remote_cfg.deinit();
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing: testing_allocator.OneShotFailure = .{
            .child = testing_allocator.no_resize,
            .fail_index = fail_index,
        };
        var app: RecheckTestApp = .{
            .alloc = failing.allocator(),
            .permission_engine = .{ .rules = .{ .rules = &deny_fx } },
        };
        const reason = Rt.schedulePolicyDenialReason(&app, &app.main_agent, "echo safe", &remote_cfg);
        if (!failing.induced) {
            try std.testing.expectEqual(@as(?[]const u8, null), reason);
            break;
        }
        try std.testing.expect(std.mem.startsWith(u8, reason orelse "", "could not check"));
    }
    try std.testing.expect(fail_index > 0);
}

test "permission identity: seeded fuzz of schedulePolicyDenialReason parity" {
    const alloc = std.testing.allocator;
    const Rt = Runtime(RecheckTestApp);
    var prng: std.Random.DefaultPrng = .init(0x7a31_4c02);
    const rng = prng.random();
    const tails = [_][]const u8{ "echo safe", "echo a::b", "rm -rf /tmp/x", "true" };
    const patterns = [_][]const u8{
        "@fx-*",
        "@fx-terminal-env:*",
        "@fx-placement:*",
        "@fx-shell-mode:*",
        "echo safe*",
        "rm *",
    };
    for (0..512) |iter| {
        errdefer std.debug.print("seed=0x7a314c02 iter={d}\n", .{iter});
        const p1 = perm_id_prefixes[rng.uintLessThan(usize, perm_id_prefixes.len)];
        const p2 = perm_id_prefixes[rng.uintLessThan(usize, perm_id_prefixes.len)];
        const cmd = try std.mem.concat(alloc, u8, &.{ p1, p2, tails[rng.uintLessThan(usize, tails.len)] });
        defer alloc.free(cmd);
        const pat = if (rng.uintLessThan(u8, 4) == 0) cmd else patterns[rng.uintLessThan(usize, patterns.len)];
        const env: command_environment.Environment = switch (rng.uintLessThan(u8, 3)) {
            0 => .{ .clean = "/bin/zsh" },
            1 => .{ .user = "/bin/bash" },
            else => .workspace_clean,
        };
        var cfg = try permIdScheduleConfig(alloc, cmd, env, rng.boolean());
        defer cfg.deinit();
        var rule_buf = [_]types.PermissionRule{permIdBashRule(pat, .deny)};
        const rules: types.PermissionRuleSet = .{ .rules = &rule_buf };
        var app: RecheckTestApp = .{ .permission_engine = .{ .rules = rules } };
        const want = permissions.ruleDecisionForPermissionPattern(rules, "bash", cmd, .none) == .deny;
        const got = Rt.schedulePolicyDenialReason(&app, &app.main_agent, cmd, &cfg);
        try std.testing.expectEqual(want, got != null);
    }
}

const FakeAuthoritySnapshot = struct {
    permission_state: session_permission_state.State = .{},
    marker: []u8,

    pub fn deinit(self: *@This(), alloc: std.mem.Allocator) void {
        self.permission_state.deinit(alloc);
        alloc.free(self.marker);
        self.* = undefined;
    }
};

const FakeAuthorityResolver = struct {
    state: session_permission_state.State = .{},
    failure: ?anyerror = null,
    mode: types.PermissionMode = .ask,
    mutex: ?*std.Io.Mutex = null,
    calls: usize = 0,
    locked_seen: bool = false,
    last_child_id: []const u8 = "",
    last_mode: ?types.PermissionMode = null,

    pub fn currentMode(self: *@This(), _: std.mem.Allocator, _: []const u8) !types.PermissionMode {
        return self.mode;
    }

    pub fn resolveForUser(
        self: *@This(),
        alloc: std.mem.Allocator,
        child_id: []const u8,
        mode: types.PermissionMode,
    ) !FakeAuthoritySnapshot {
        if (self.mutex) |mutex| {
            if (!mutex.tryLock()) {
                self.locked_seen = true;
            } else {
                mutex.unlock(io_mod.getIo());
            }
        }
        self.calls += 1;
        self.last_child_id = child_id;
        self.last_mode = mode;
        if (self.failure) |err| return err;
        const marker = try alloc.dupe(u8, child_id);
        errdefer alloc.free(marker);
        const state = try session_permission_state.dupe(alloc, self.state);
        return .{ .permission_state = state, .marker = marker };
    }
};

const FakeAuthorityChildRun = struct {
    child_id: []const u8 = "child-1",
    authority_resolver: *FakeAuthorityResolver,
};

const SubagentAuthorityTestAgent = struct {
    role: agents.Role = .instance,
    root_instance: ?*@This() = null,
    permission_mode: ?types.PermissionMode = .ask,
    session_grants: std.ArrayList(types.PermissionGrant) = .empty,
    child_run: ?FakeAuthorityChildRun = null,
    session: RecheckTestSession = .{},
};

const SubagentAuthorityTestApp = struct {
    alloc: std.mem.Allocator = std.testing.allocator,
    main_agent: SubagentAuthorityTestAgent = .{},
    screen_owner: ?*SubagentAuthorityTestAgent = null,
    permission_engine: permissions.PermissionEngine = .{},
    permission_state: app_permission_runtime.State = .{},
};

fn testSubagentScheduleConfig(alloc: std.mem.Allocator) !monitor.StoredRunConfig {
    return monitor.StoredRunConfig.cloneFrom(alloc, .{
        .cwd = "/tmp",
        .environment = .{ .clean = "/bin/sh" },
        .authority = .{ .shell_allowed = .{
            .fingerprint = .{
                .command = "echo ok",
                .resolved_cwd = "/tmp",
                .target_os = .linux,
                .environment = .{ .clean = "/bin/sh" },
                .monitor_kind = .scheduled,
                .monitor_every = "5m",
            },
            .source = .interactive_once,
        } },
    });
}

fn testSubagentCheckReason(
    app: *SubagentAuthorityTestApp,
    agent: *SubagentAuthorityTestAgent,
    is_schedule: bool,
    reminder_args: []const u8,
    run_cfg: *const monitor.StoredRunConfig,
) ?[]const u8 {
    const Rt = Runtime(SubagentAuthorityTestApp);
    return if (is_schedule)
        Rt.schedulePolicyDenialReason(app, agent, "echo ok", run_cfg)
    else
        Rt.reminderPolicyDenialReason(app, agent, reminder_args);
}

fn testExpectOptionalString(expected: ?[]const u8, actual: ?[]const u8) !void {
    if (expected) |want| {
        const got = actual orelse return error.TestExpectedEqual;
        try std.testing.expectEqualStrings(want, got);
    } else {
        try std.testing.expectEqual(@as(?[]const u8, null), actual);
    }
}

test "monitor policy recheck uses resolved subagent authority for saved denies" {
    const alloc = std.testing.allocator;
    const deny_msg = "permission rule now denies this monitor";
    const err_msg = "could not check saved permission rules";
    const reminder_args = "{\"action\":\"start\",\"prompt\":\"check the build\"}";

    var run_cfg = try testSubagentScheduleConfig(alloc);
    defer run_cfg.deinit();

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const rem_key = try tool_admission.monitorReminderStateKey(arena, "", reminder_args);
    const sched_key = try tool_admission.commandStateKeyForContext(arena, .{
        .command = "echo ok",
        .resolved_cwd = "/tmp",
        .target_os = .linux,
        .environment = .{ .clean = "/bin/sh" },
        .monitor_kind = .scheduled,
        .monitor_every = "5m",
    });

    for ([_]bool{ false, true }) |is_schedule| {
        const key = if (is_schedule) sched_key else rem_key;
        var deny_state = try savedRuleState(alloc, key, .deny);
        defer deny_state.deinit(alloc);
        var allow_state = try savedRuleState(alloc, key, .allow);
        defer allow_state.deinit(alloc);

        // Root instance reads its own session snapshot: empty/allow -> null, deny -> deny_msg, error -> err_msg.
        {
            var app: SubagentAuthorityTestApp = .{};
            try testExpectOptionalString(null, testSubagentCheckReason(&app, &app.main_agent, is_schedule, reminder_args, &run_cfg));
            app.main_agent.session.state = allow_state;
            try testExpectOptionalString(null, testSubagentCheckReason(&app, &app.main_agent, is_schedule, reminder_args, &run_cfg));
            app.main_agent.session.state = deny_state;
            try testExpectOptionalString(deny_msg, testSubagentCheckReason(&app, &app.main_agent, is_schedule, reminder_args, &run_cfg));
            app.main_agent.session.failure = error.InvalidPermissionState;
            try testExpectOptionalString(err_msg, testSubagentCheckReason(&app, &app.main_agent, is_schedule, reminder_args, &run_cfg));
        }

        // Subagent with child_run resolves parent/root deny even when its own session is empty or unreadable.
        for ([_]?anyerror{ null, error.InvalidPermissionState }) |session_failure| {
            var app: SubagentAuthorityTestApp = .{};
            var resolver: FakeAuthorityResolver = .{
                .state = deny_state,
                .mode = .auto,
                .mutex = &app.permission_state.authority_mutex,
            };
            var sub: SubagentAuthorityTestAgent = .{
                .role = .subagent,
                .root_instance = &app.main_agent,
                .permission_mode = null,
                .child_run = .{ .child_id = "child-7", .authority_resolver = &resolver },
                .session = .{ .failure = session_failure },
            };
            try testExpectOptionalString(deny_msg, testSubagentCheckReason(&app, &sub, is_schedule, reminder_args, &run_cfg));
            try std.testing.expectEqual(@as(usize, 1), resolver.calls);
            try std.testing.expectEqualStrings("child-7", resolver.last_child_id);
            try std.testing.expectEqual(@as(?types.PermissionMode, .auto), resolver.last_mode);
            try std.testing.expect(!resolver.locked_seen);
        }

        // Subagent with child_run resolving allow only is permitted without blocking spuriously.
        {
            var app: SubagentAuthorityTestApp = .{};
            var resolver: FakeAuthorityResolver = .{
                .state = allow_state,
                .mutex = &app.permission_state.authority_mutex,
            };
            var sub: SubagentAuthorityTestAgent = .{
                .role = .subagent,
                .root_instance = &app.main_agent,
                .permission_mode = .ask,
                .child_run = .{ .authority_resolver = &resolver },
            };
            try testExpectOptionalString(null, testSubagentCheckReason(&app, &sub, is_schedule, reminder_args, &run_cfg));
            try std.testing.expectEqual(@as(usize, 1), resolver.calls);
            try std.testing.expect(!resolver.locked_seen);
        }

        // Subagent in yolo mode (own or inherited via resolver) skips saved-deny recheck and stays allowed.
        for ([_]?types.PermissionMode{ .yolo, null }) |own_mode| {
            var app: SubagentAuthorityTestApp = .{};
            var resolver: FakeAuthorityResolver = .{
                .state = deny_state,
                .mode = .yolo,
                .failure = error.HostAuthorityUnavailable,
                .mutex = &app.permission_state.authority_mutex,
            };
            var sub: SubagentAuthorityTestAgent = .{
                .role = .subagent,
                .root_instance = &app.main_agent,
                .permission_mode = own_mode,
                .child_run = .{ .authority_resolver = &resolver },
            };
            try testExpectOptionalString(null, testSubagentCheckReason(&app, &sub, is_schedule, reminder_args, &run_cfg));
            try std.testing.expectEqual(@as(usize, 0), resolver.calls);
        }
    }
}

test "monitor policy recheck fails closed for subagent without child_run or on resolver error" {
    const alloc = std.testing.allocator;
    const err_msg = "could not check saved permission rules";
    const reminder_args = "{\"action\":\"start\",\"prompt\":\"check the build\"}";

    var run_cfg = try testSubagentScheduleConfig(alloc);
    defer run_cfg.deinit();

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const rem_key = try tool_admission.monitorReminderStateKey(arena, "", reminder_args);
    const sched_key = try tool_admission.commandStateKeyForContext(arena, .{
        .command = "echo ok",
        .resolved_cwd = "/tmp",
        .target_os = .linux,
        .environment = .{ .clean = "/bin/sh" },
        .monitor_kind = .scheduled,
        .monitor_every = "5m",
    });

    for ([_]bool{ false, true }) |is_schedule| {
        // Missing child_run fails closed even when the subagent's own session is empty.
        {
            var app: SubagentAuthorityTestApp = .{};
            var sub: SubagentAuthorityTestAgent = .{
                .role = .subagent,
                .root_instance = &app.main_agent,
                .permission_mode = .ask,
                .child_run = null,
            };
            try testExpectOptionalString(err_msg, testSubagentCheckReason(&app, &sub, is_schedule, reminder_args, &run_cfg));
        }

        // Resolver failure fails closed without leaking or falling back to own session.
        for ([_]anyerror{ error.HostAuthorityUnavailable, error.ChildNotAttached, error.StoreUnavailable }) |failure| {
            var app: SubagentAuthorityTestApp = .{};
            var resolver: FakeAuthorityResolver = .{
                .failure = failure,
                .mutex = &app.permission_state.authority_mutex,
            };
            var sub: SubagentAuthorityTestAgent = .{
                .role = .subagent,
                .root_instance = &app.main_agent,
                .permission_mode = .ask,
                .child_run = .{ .authority_resolver = &resolver },
            };
            try testExpectOptionalString(err_msg, testSubagentCheckReason(&app, &sub, is_schedule, reminder_args, &run_cfg));
            try std.testing.expectEqual(@as(usize, 1), resolver.calls);
            try std.testing.expect(!resolver.locked_seen);
        }

        // Any allocation failure while resolving subagent authority fails closed with zero leaks.
        var allow_state = try savedRuleState(alloc, if (is_schedule) sched_key else rem_key, .allow);
        defer allow_state.deinit(alloc);
        var fail_index: usize = 0;
        while (true) : (fail_index += 1) {
            var failing: testing_allocator.OneShotFailure = .{ .child = testing_allocator.no_resize, .fail_index = fail_index };
            var app: SubagentAuthorityTestApp = .{ .alloc = failing.allocator() };
            var resolver: FakeAuthorityResolver = .{
                .state = allow_state,
                .mutex = &app.permission_state.authority_mutex,
            };
            var sub: SubagentAuthorityTestAgent = .{
                .role = .subagent,
                .root_instance = &app.main_agent,
                .permission_mode = .ask,
                .child_run = .{ .authority_resolver = &resolver },
            };
            const reason = testSubagentCheckReason(&app, &sub, is_schedule, reminder_args, &run_cfg);
            if (!failing.induced) {
                try testExpectOptionalString(null, reason);
                break;
            }
            if (is_schedule) {
                try std.testing.expect(std.mem.startsWith(u8, reason orelse "", "could not check"));
            } else {
                try testExpectOptionalString(err_msg, reason);
            }
        }
        try std.testing.expect(fail_index > 0);
    }
}

test "monitor policy recheck subagent authority fuzz across four seeds" {
    const alloc = std.testing.allocator;
    const deny_msg = "permission rule now denies this monitor";
    const err_msg = "could not check saved permission rules";
    const reminder_args = "{\"action\":\"start\",\"prompt\":\"check the build\"}";

    var run_cfg = try testSubagentScheduleConfig(alloc);
    defer run_cfg.deinit();

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const rem_key = try tool_admission.monitorReminderStateKey(arena, "", reminder_args);
    const sched_key = try tool_admission.commandStateKeyForContext(arena, .{
        .command = "echo ok",
        .resolved_cwd = "/tmp",
        .target_os = .linux,
        .environment = .{ .clean = "/bin/sh" },
        .monitor_kind = .scheduled,
        .monitor_every = "5m",
    });

    var rem_deny = try savedRuleState(alloc, rem_key, .deny);
    defer rem_deny.deinit(alloc);
    var rem_allow = try savedRuleState(alloc, rem_key, .allow);
    defer rem_allow.deinit(alloc);
    var sched_deny = try savedRuleState(alloc, sched_key, .deny);
    defer sched_deny.deinit(alloc);
    var sched_allow = try savedRuleState(alloc, sched_key, .allow);
    defer sched_allow.deinit(alloc);

    const seeds = [_]u64{ 0x1b4e_92a1, 0x5c83_d7f4, 0x9a20_e613, 0xd4f7_185b };
    for (seeds) |seed| {
        var prng: std.Random.DefaultPrng = .init(seed);
        const rng = prng.random();
        for (0..128) |_| {
            const is_subagent = rng.boolean();
            const has_child_run = rng.boolean();
            const resolver_fails = rng.boolean();
            const has_deny = rng.boolean();
            const is_schedule = rng.boolean();
            const include_allow = rng.boolean();

            const active_state: session_permission_state.State = if (has_deny)
                (if (is_schedule) sched_deny else rem_deny)
            else if (include_allow)
                (if (is_schedule) sched_allow else rem_allow)
            else
                .{};

            var app: SubagentAuthorityTestApp = .{};
            var resolver: FakeAuthorityResolver = .{
                .state = active_state,
                .failure = if (resolver_fails) error.HostAuthorityUnavailable else null,
                .mode = if (rng.boolean()) .ask else .auto,
                .mutex = &app.permission_state.authority_mutex,
            };
            var agent: SubagentAuthorityTestAgent = .{
                .role = if (is_subagent) .subagent else .instance,
                .root_instance = if (is_subagent) &app.main_agent else null,
                .permission_mode = if (is_subagent and rng.boolean()) null else .ask,
                .child_run = if (is_subagent and has_child_run) .{ .authority_resolver = &resolver } else null,
                .session = if (is_subagent)
                    .{ .failure = if (rng.boolean()) error.InvalidPermissionState else null }
                else
                    .{ .state = active_state, .failure = if (resolver_fails) error.InvalidPermissionState else null },
            };

            const expected: ?[]const u8 = if (is_subagent) blk: {
                if (!has_child_run or resolver_fails) break :blk err_msg;
                break :blk if (has_deny) deny_msg else null;
            } else blk: {
                if (resolver_fails) break :blk err_msg;
                break :blk if (has_deny) deny_msg else null;
            };

            const actual = testSubagentCheckReason(&app, &agent, is_schedule, reminder_args, &run_cfg);
            try testExpectOptionalString(expected, actual);
            try std.testing.expectEqual(@as(usize, if (is_subagent and has_child_run) 1 else 0), resolver.calls);
            try std.testing.expect(!resolver.locked_seen);
        }
    }
}
