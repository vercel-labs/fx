//! The app's side of monitors (`src/core/monitor/`): once a second the main
//! loop looks at each monitor's command, passes new output through
//! `Registry.ingest`, writes every read to `mon-N.log`, and posts each event
//! directly to the main agent's worker queue like a subagent message. An idle
//! agent starts a turn; a busy one takes waiting messages together at its next
//! step. A quiet monitor costs a read of one counter, no model call.

const std = @import("std");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const managed_execution = @import("../execution/managed_execution.zig");
const monitor = @import("../monitor/monitor.zig");
const app_session_runtime = @import("app_session_runtime.zig");

const event = monitor.event;
const saved = monitor.saved;
const output_log = monitor.output_log;

pub fn Runtime(comptime App: type) type {
    return struct {
        const Session = app_session_runtime.Runtime(App);

        /// Loads the session's saved monitors once it opens again, raises
        /// `Registry.next_id` past any saved IDs and existing `mon-N.log`
        /// files, and queues the restart note. The on-disk record stays intact
        /// until `postRestartNote` delivers it so an early quit or deferred
        /// post never loses the monitors.
        fn noteLeftRunning(app: *App) void {
            const home = io_mod.homeDir() orelse return;
            const id = Session.activeSessionId(&app.main_agent) orelse return;
            const registry = &app.main_agent.monitors;
            const max_log = output_log.maxMonitorNumber(app.alloc, home, id);
            if (max_log > 0) registry.raiseNextId(max_log +| 1);
            var loaded = saved.load(app.alloc, home, id) orelse return;
            defer loaded.deinit();
            registry.raiseNextId(loaded.next_id);
            const text = saved.note(registry.alloc, loaded.entries) catch return;
            registry.setRestartNote(text);
            debug_trace.logf("monitor", "event=restart_noted count={d}", .{loaded.entries.len});
        }

        /// Flushes any unsaved monitor record change for `session_id` right
        /// before `closeV2Session` releases its exclusive writer lock (R3.6),
        /// bypassing `saveDue`. Keeps both the record and logs when monitors
        /// were running or a restart note is still unposted; removes stale logs
        /// only when neither remains.
        pub fn flushForClose(app: *App, session_id: []const u8) void {
            const home = io_mod.homeDir() orelse return;
            const registry = &app.main_agent.monitors;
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

        /// Saves the record when the monitors changed, and posts the restart
        /// note and the events that are due. Runs on the main loop each pass.
        pub fn tick(app: *App) void {
            tickMonitors(app);
            // A monitor that started or ended changes the footer's count.
            if (app.main_agent.monitors.takeCountChange()) {
                if (comptime @hasField(App, "shell")) app.shell.render_requests.request(.footer);
            }
        }

        fn tickMonitors(app: *App) void {
            const agent = &app.main_agent;
            const registry = &agent.monitors;
            const now_ms = io_mod.milliTimestamp();
            followOpenSession(app, registry);
            saveChange(app, registry, now_ms);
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

        /// Follows the open session. The monitors of one that closed stop,
        /// and one that opened, by launch, the picker, or `/resume`, gets the
        /// note of the monitors a restart ended, if any.
        fn followOpenSession(app: *App, registry: *monitor.Registry) void {
            const followed = registry.followSession(Session.activeSessionId(&app.main_agent), app.main_agent.session_persistence.conversation) catch return;
            if (followed.departed) |departed| stopDeparted(app, registry, departed);
            if (followed.opened) noteLeftRunning(app);
        }

        /// Stops the monitors of a session that is no longer open, in the
        /// background so the loop never waits on a command. The departed
        /// session's record was already flushed before its writer lock closed,
        /// so this path never modifies disk after unlock (R3.6).
        fn stopDeparted(app: *App, registry: *monitor.Registry, departed: monitor.Registry.Departed) void {
            debug_trace.logf("monitor", "event=session_changed count={d}", .{departed.exec_ids.len});
            if (departed.session) |session| registry.alloc.free(session);
            const runtime = &app.main_agent.managed_executions;
            startBackgroundStops(runtime, registry.alloc, departed.exec_ids, "session_changed");
            app.writeDomainNotice(.{
                .topic = "monitor",
                .tone = .neutral,
                .body = "monitors of the earlier conversation were stopped",
            }, true) catch |err| debug_trace.logf("monitor", "event=notice_failed err={s}", .{@errorName(err)});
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
                debug_trace.logf("monitor", "event=stop_failed exec_id={s} reason={s} err={s}", .{ exec_id, reason, @errorName(err) });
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
                    debug_trace.logf("monitor", "event=stop_failed exec_id={s} reason={s} err={s}", .{ exec_id, reason, @errorName(err) });
                    continue;
                };
                defer stopped.deinit(alloc);
                commitRead(runtime, exec_id, stopped.reservation_id);
            }
        }

        fn saveChange(app: *App, registry: *monitor.Registry, now_ms: i64) void {
            if (!registry.hasUnsaved() or !registry.saveDue(now_ms)) return;
            const home = io_mod.homeDir() orelse return;
            const id = Session.activeSessionId(&app.main_agent) orelse return;
            const change = (registry.takeChange(app.alloc) catch return) orelse return;
            defer change.deinit(app.alloc);
            saved.save(app.alloc, home, id, change.next_id, change.entries) catch |err| {
                debug_trace.logf("monitor", "event=record_save_failed err={s}", .{@errorName(err)});
                registry.markUnsaved();
                return;
            };
            debug_trace.logf("monitor", "event=record_saved count={d}", .{change.entries.len});
        }

        fn postRestartNote(app: *App, agent: anytype, registry: *monitor.Registry, now_ms: i64) void {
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
                if (Session.activeSessionId(&app.main_agent)) |id| {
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
            app.writeDomainNotice(.{
                .topic = "monitor",
                .tone = .neutral,
                .body = "previous monitors were stopped when this session closed; the agent can start them again",
            }, true) catch |err| debug_trace.logf("monitor", "event=restart_notice_failed err={s}", .{@errorName(err)});
        }

        fn poll(app: *App, agent: anytype, registry: *monitor.Registry, item: monitor.Seen, now_ms: i64) void {
            // While fx is stopping for a Ctrl+G restart, leave reads untouched.
            if (agent.worker.stopsForRestart()) return;
            const runtime = &agent.managed_executions;
            const state = runtime.stateFor(item.exec_id) orelse {
                // Its entry is gone, so nothing is left to read or stop.
                _ = registry.remove(item.id);
                debug_trace.logf("monitor", "event=stop id={s} reason=entry_gone", .{item.id});
                return;
            };
            const ended = state != .running;
            const waiting = runtime.pendingOutputBytesFor(item.exec_id) orelse 0;
            const due = event.due(now_ms, item.last_event_ms, ended, monitor.gapMs());
            // Output is read each second so `mon-N.log` keeps all of it and
            // `until` fires immediately even inside the 10-second gap.
            if (ended or waiting > 0 or (due and registry.hasPending(item.id))) {
                read(app, agent, registry, item, now_ms, due);
            }
        }

        /// Reads new command output, logs it to `mon-N.log`, runs `Registry.ingest`,
        /// and posts any resulting event directly to the worker's mail queue.
        fn read(app: *App, agent: anytype, registry: *monitor.Registry, item: monitor.Seen, now_ms: i64, due: bool) void {
            const runtime = &agent.managed_executions;
            var prepared = runtime.wait(app.alloc, item.exec_id, 0, null) catch |err| {
                debug_trace.logf("monitor", "event=read_deferred id={s} reason={s}", .{ item.id, @errorName(err) });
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
                debug_trace.logf("monitor", "event=read_deferred id={s} reason={s}", .{ item.id, @errorName(err) });
                return;
            };
            defer outcome.deinit(app.alloc);

            switch (outcome) {
                .gone => cancelRead(runtime, item.exec_id, prepared.reservation_id),
                .buffered => finishRead(app, runtime, item.id, item.exec_id, prepared.reservation_id, prepared.snapshot.output_delta),
                .skipped => |reason| {
                    finishRead(app, runtime, item.id, item.exec_id, prepared.reservation_id, prepared.snapshot.output_delta);
                    if (reason != .blank) {
                        debug_trace.logf("monitor", "event=dropped id={s} reason={s}", .{ item.id, @tagName(reason) });
                    }
                },
                .post_event => |ev| {
                    finishRead(app, runtime, item.id, item.exec_id, prepared.reservation_id, prepared.snapshot.output_delta);
                    const file = outputFile(app, item.id);
                    defer if (file) |path| app.alloc.free(path);
                    const framed = event.frame(app.alloc, ev.label, item.id, ev.body, file) catch |err| {
                        debug_trace.logf("monitor", "event=post_failed id={s} reason={s}", .{ item.id, @errorName(err) });
                        return;
                    };
                    defer app.alloc.free(framed);
                    // `postAgentMessage` consumes the reserved `.message` slot.
                    reserved = false;
                    app.postAgentMessage(agent, framed, .child, .message) catch |err| {
                        debug_trace.logf("monitor", "event=post_failed id={s} reason={s}", .{ item.id, @errorName(err) });
                        return;
                    };
                    debug_trace.logf("monitor", "event=event id={s} bytes={d} more_lines={d} ended=false", .{ item.id, ev.body.len, ev.more_lines });
                },
                .post_final => |ev| {
                    finishRead(app, runtime, item.id, item.exec_id, prepared.reservation_id, prepared.snapshot.output_delta);
                    const file = outputFile(app, item.id);
                    defer if (file) |path| app.alloc.free(path);
                    const framed = event.frame(app.alloc, ev.label, item.id, ev.body, file) catch |err| {
                        debug_trace.logf("monitor", "event=post_failed id={s} reason={s}", .{ item.id, @errorName(err) });
                        if (ev.stop_exec_id) |exec_id| stopOneBackground(runtime, registry.alloc, exec_id, @tagName(ev.reason));
                        return;
                    };
                    defer app.alloc.free(framed);
                    // Terminal events post as `.report` so they are never refused by
                    // `agent_frame.queue_cap` and never steal subagent `.message` slots.
                    app.postAgentMessage(agent, framed, .child, .report) catch |err| {
                        debug_trace.logf("monitor", "event=post_failed id={s} reason={s}", .{ item.id, @errorName(err) });
                    };
                    debug_trace.logf("monitor", "event=event id={s} bytes={d} more_lines={d} ended=true", .{ item.id, ev.body.len, ev.more_lines });
                    debug_trace.logf("monitor", "event=stop id={s} reason={s}", .{ item.id, @tagName(ev.reason) });
                    if (ev.stop_exec_id) |exec_id| {
                        stopOneBackground(runtime, registry.alloc, exec_id, @tagName(ev.reason));
                    }
                },
            }
        }

        /// The path of the file that holds everything monitor `id` printed, or
        /// null when the session or the profile folder is unknown.
        fn outputFile(app: *App, id: []const u8) ?[]u8 {
            const home = io_mod.homeDir() orelse return null;
            const session = Session.activeSessionId(&app.main_agent) orelse return null;
            return output_log.filePath(app.alloc, home, session, id) catch null;
        }

        fn logOutput(app: *App, id: []const u8, output: []const u8) void {
            if (output.len == 0) return;
            const home = io_mod.homeDir() orelse return;
            const session = Session.activeSessionId(&app.main_agent) orelse return;
            output_log.append(app.alloc, home, session, id, output) catch |err|
                debug_trace.logf("monitor", "event=log_failed id={s} err={s}", .{ id, @errorName(err) });
        }

        /// Gives a read's output back to the entry, so a later read carries it.
        fn cancelRead(runtime: *managed_execution.Runtime, exec_id: []const u8, reservation_id: u64) void {
            runtime.cancelDelivery(exec_id, reservation_id) catch |err|
                debug_trace.logf("monitor", "event=cancel_failed exec_id={s} err={s}", .{ exec_id, @errorName(err) });
        }

        /// Writes a read's output to `mon-N.log`, then commits the reservation on
        /// the backing execution so the file never records a read twice.
        fn finishRead(app: *App, runtime: *managed_execution.Runtime, mon_id: []const u8, exec_id: []const u8, reservation_id: u64, output: []const u8) void {
            logOutput(app, mon_id, output);
            commitRead(runtime, exec_id, reservation_id);
        }

        /// Takes a read's output off the entry once kept.
        fn commitRead(runtime: *managed_execution.Runtime, exec_id: []const u8, reservation_id: u64) void {
            runtime.commitDelivery(exec_id, reservation_id) catch |err|
                debug_trace.logf("monitor", "event=commit_failed exec_id={s} err={s}", .{ exec_id, @errorName(err) });
        }
    };
}
