//! The app's side of monitors (`src/core/monitor/`): once a second the main
//! loop looks at each open TUI instance's monitors, passes new output through
//! `Registry.ingest`, writes every read to `mon-N.log`, and posts each event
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
const app_agent_runtime = @import("app_agent_runtime.zig");
const app_agents_runtime = @import("app_agents_runtime.zig");
const app_monitor_actions = @import("app_monitor_actions.zig");
const app_permission_runtime = @import("app_permission_runtime.zig");
const app_session_runtime = @import("app_session_runtime.zig");
const monitor_menu_presentation = @import("../../ui/footer/monitor_menu_presentation.zig");
const picker_presentation = @import("../../ui/footer/picker_presentation.zig");
const shell_runtime = @import("../../ui/shell_runtime.zig");
const types = @import("../shared/types.zig");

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

        /// Loads the session's saved monitors once it opens again, raises
        /// `Registry.next_id` past any saved IDs and existing `mon-N.log`
        /// files, routes legacy unversioned records to the agent, and restores
        /// v2 snapshot entries noninteractively through the real permission
        /// adapter (`app_agent_runtime.monitorStartReadmissionOutcome`) with
        /// zero model turns. Paused, in-flight, workspace-changed, or
        /// non-readmitted entries stay paused and preserved on disk.
        fn noteLeftRunning(app: *App, agent: *AppAgent, _: i64) void {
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
                    defer app.alloc.free(msg);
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
                    defer app.alloc.free(msg);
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
                    const current_workspace = if (comptime @hasField(App, "workspace_root")) app.workspace_root else "";
                    var note_entries: std.ArrayList(saved.Entry) = .empty;
                    defer note_entries.deinit(app.alloc);
                    var seen_ids: [monitor.max_monitors][]const u8 = undefined;
                    var seen_len: usize = 0;

                    var pending_streams: [monitor.max_monitors]PendingStreamLaunch = undefined;
                    var pending_streams_len: usize = 0;
                    defer for (pending_streams[0..pending_streams_len]) |*pending| pending.run_cfg.deinit();

                    var restored_count: usize = 0;
                    var paused_count: usize = 0;
                    var last_pause_reason: ?[]const u8 = null;
                    var snapshot_changed = false;
                    var restore_failed = false;

                    // Phase 1: restore ALL entries into the registry before ANY
                    // disk write or stream launch so later entries can never be
                    // lost by a partial snapshot write.
                    for (loaded.entries) |entry| {
                        var duplicate_id = false;
                        if (entry.id.len > 0) {
                            for (seen_ids[0..seen_len]) |prev| {
                                if (std.mem.eql(u8, prev, entry.id)) {
                                    duplicate_id = true;
                                    break;
                                }
                            }
                        }

                        switch (saved.planPreAdmission(loaded.format, entry, current_workspace, duplicate_id, monitor.max_events)) {
                            .route_to_agent => {
                                note_entries.append(app.alloc, entry) catch |err| {
                                    restore_failed = true;
                                    debug_trace.logf("monitor", "event=restore_note_dropped err={s}", .{@errorName(err)});
                                };
                            },
                            .skip_exhausted => {
                                snapshot_changed = true;
                                debug_trace.logf("monitor", "event=restore_skipped id={f} reason=event_limit", .{monitor.traceId(entry.id)});
                            },
                            .skip_invalid => {
                                snapshot_changed = true;
                                debug_trace.logf("monitor", "event=restore_skipped id={f} reason=invalid", .{monitor.traceId(entry.id)});
                            },
                            .keep_paused => |pause_kind| {
                                const reason = if (pause_kind == .already_paused)
                                    (entry.pause_reason orelse saved.defaultPauseReason(.already_paused, entry.kind))
                                else
                                    saved.defaultPauseReason(pause_kind, entry.kind);
                                registry.restorePaused(entry, reason) catch |err| {
                                    restore_failed = true;
                                    debug_trace.logf("monitor", "event=restore_paused_failed id={f} err={s}", .{ monitor.traceId(entry.id), @errorName(err) });
                                    continue;
                                };
                                if (seen_len < seen_ids.len) {
                                    seen_ids[seen_len] = entry.id;
                                    seen_len += 1;
                                }
                                if (!entry.paused) snapshot_changed = true;
                                paused_count += 1;
                                last_pause_reason = reason;
                                debug_trace.logf("monitor", "event=restore_paused id={f} reason={s}", .{ monitor.traceId(entry.id), @tagName(pause_kind) });
                            },
                            .needs_admission => {
                                switch (restoreViaAdmission(app, agent, registry, entry)) {
                                    .restored => {
                                        if (seen_len < seen_ids.len) {
                                            seen_ids[seen_len] = entry.id;
                                            seen_len += 1;
                                        }
                                        restored_count += 1;
                                    },
                                    .stream_pending => |pending| {
                                        if (pending_streams_len < pending_streams.len) {
                                            pending_streams[pending_streams_len] = pending;
                                            pending_streams_len += 1;
                                            if (seen_len < seen_ids.len) {
                                                seen_ids[seen_len] = entry.id;
                                                seen_len += 1;
                                            }
                                        } else {
                                            var drop = pending;
                                            drop.run_cfg.deinit();
                                            restore_failed = true;
                                        }
                                    },
                                    .paused => |p| {
                                        if (seen_len < seen_ids.len) {
                                            seen_ids[seen_len] = entry.id;
                                            seen_len += 1;
                                        }
                                        snapshot_changed = true;
                                        paused_count += 1;
                                        last_pause_reason = p.reason;
                                    },
                                    .failed => {
                                        restore_failed = true;
                                    },
                                }
                            },
                        }
                        if (loaded.format == .snapshot) registry.restoreDetails(entry) catch |err| {
                            debug_trace.logf("monitor", "event=preview_restore_failed id={f} err={s}", .{ monitor.traceId(entry.id), @errorName(err) });
                        };
                    }

                    // Phase 2: if any entry hit an unexpected restore failure (e.g.
                    // OOM), preserve the original on-disk record read-only and
                    // launch zero streams so nothing is silently dropped.
                    if (restore_failed) {
                        registry.setReadOnlyRecord(true);
                        for (pending_streams[0..pending_streams_len]) |pending| {
                            registry.pauseItem(pending.id, "restore incomplete; original snapshot preserved", true);
                            paused_count += 1;
                            last_pause_reason = "restore incomplete; original snapshot preserved";
                        }
                    } else if (note_entries.items.len > 0) {
                        const text = saved.note(registry.alloc, note_entries.items) catch return;
                        registry.setRestartNote(text);
                        debug_trace.logf("monitor", "event=restart_noted count={d}", .{note_entries.items.len});
                    } else if (pending_streams_len > 0) {
                        // Persist COMPLETE registry (all restored streams with
                        // `in_flight = true`, schedules, reminders, and paused
                        // entries) BEFORE launching ANY stream, and launch ONLY
                        // after confirmed `.saved` (never on `.skipped`/`.read_only`).
                        registry.markUnsaved();
                        const persisted = registry.persistNow(app.alloc, home, id, monitor.stop_save_max_attempts);
                        switch (persisted) {
                            .saved => {
                                var launch_changed = false;
                                const runtime = &agent.managed_executions;
                                for (pending_streams[0..pending_streams_len]) |*pending| {
                                    var exec_id_buf: [64]u8 = undefined;
                                    const exec_id = runtime.generatedId(&exec_id_buf) catch |err| {
                                        debug_trace.logf("monitor", "event=stream_restore_launch_failed id={f} err={s}", .{ monitor.traceId(pending.id), @errorName(err) });
                                        registry.pauseItem(pending.id, "command failed to restart", true);
                                        paused_count += 1;
                                        last_pause_reason = "command failed to restart";
                                        launch_changed = true;
                                        continue;
                                    };
                                    const cfg = pending.run_cfg.toInput();
                                    var prepared = runtime.startCaptured(app.alloc, .{
                                        .execution_id = exec_id,
                                        .command = pending.command,
                                        .cwd = cfg.cwd,
                                        .environment = cfg.environment,
                                        .authority = cfg.authority,
                                        .sandbox = cfg.sandbox,
                                        .identity = cfg.identity,
                                        .max_output_bytes = monitor.max_unread_output_bytes,
                                        .timeout_ms = null,
                                        .command_artifact_dir = cfg.command_artifact_dir,
                                        .yield_time_ms = 0,
                                    }) catch |err| {
                                        debug_trace.logf("monitor", "event=stream_restore_launch_failed id={f} err={s}", .{ monitor.traceId(pending.id), @errorName(err) });
                                        registry.pauseItem(pending.id, "command failed to restart", true);
                                        paused_count += 1;
                                        last_pause_reason = "command failed to restart";
                                        launch_changed = true;
                                        continue;
                                    };
                                    defer prepared.deinit(app.alloc);
                                    cancelRead(runtime, exec_id, prepared.reservation_id);
                                    const attached = registry.attachStreamExec(pending.id, exec_id) catch false;
                                    if (!attached) {
                                        stopOneBackground(runtime, registry.alloc, exec_id, "removed_during_restore");
                                        continue;
                                    }
                                    restored_count += 1;
                                    debug_trace.logf("monitor", "event=restored id={f} kind=stream events_emitted={d}", .{
                                        monitor.traceId(pending.id),
                                        pending.events_emitted,
                                    });
                                }
                                if (launch_changed) {
                                    _ = registry.persistNow(app.alloc, home, id, 1);
                                }
                            },
                            .failed => |err| {
                                debug_trace.logf("monitor", "event=record_save_failed err={s}", .{@errorName(err)});
                                if (registry.noteSaveFailed()) reportSaveFailure(app, agent, err);
                                for (pending_streams[0..pending_streams_len]) |pending| {
                                    registry.pauseItem(pending.id, "could not save in-flight state", true);
                                    paused_count += 1;
                                    last_pause_reason = "could not save in-flight state";
                                }
                            },
                            .read_only, .skipped, .unsaved_session => {
                                for (pending_streams[0..pending_streams_len]) |pending| {
                                    registry.pauseItem(pending.id, "could not confirm snapshot write before restart", true);
                                    paused_count += 1;
                                    last_pause_reason = "could not confirm snapshot write before restart";
                                }
                            },
                        }
                    } else if (snapshot_changed) {
                        registry.markUnsaved();
                        switch (registry.persistNow(app.alloc, home, id, 1)) {
                            .saved, .unsaved_session => {},
                            .read_only, .skipped => {},
                            .failed => |err| {
                                debug_trace.logf("monitor", "event=record_save_failed err={s}", .{@errorName(err)});
                                if (registry.noteSaveFailed()) reportSaveFailure(app, agent, err);
                            },
                        }
                    }

                    if (paused_count > 0) {
                        const msg = fmt_rt.allocPrint(app.alloc, "paused {d} saved {s} ({s})", .{
                            paused_count,
                            if (paused_count == 1) "monitor" else "monitors",
                            if (paused_count > 1) "see /monitor for details" else last_pause_reason orelse "permission or prior state requires review",
                        }) catch null;
                        defer if (msg) |m| app.alloc.free(m);
                        if (msg) |m| {
                            writeNotice(app, agent, .{ .topic = "monitor", .tone = .warning, .body = m }, "restore_notice_failed");
                        }
                    }
                    if (restored_count > 0) {
                        const msg = fmt_rt.allocPrint(app.alloc, "restored {d} saved {s}", .{
                            restored_count,
                            if (restored_count == 1) "monitor" else "monitors",
                        }) catch null;
                        defer if (msg) |m| app.alloc.free(m);
                        if (msg) |m| {
                            writeNotice(app, agent, .{ .topic = "monitor", .tone = .neutral, .body = m }, "restore_notice_failed");
                        }
                    }
                },
            }
        }

        // Text borrows the loaded snapshot until all pending streams are launched.
        const PendingStreamLaunch = struct {
            id: []const u8,
            command: []const u8,
            events_emitted: u32,
            run_cfg: monitor.StoredRunConfig,
        };

        const AdmissionRestoreResult = union(enum) {
            restored,
            stream_pending: PendingStreamLaunch,
            paused: struct { reason: []const u8 },
            failed,
        };

        /// Runs the real noninteractive readmission gate (`app_agent_runtime.monitorStartReadmissionOutcome`)
        /// for one v2 snapshot entry (reminder, scheduled command, or clean-stopped stream).
        /// Never writes to disk or spawns processes directly; streams return `.stream_pending`
        /// so Phase 2 persists the complete registry before launching any stream.
        fn restoreViaAdmission(
            app: *App,
            agent: *AppAgent,
            registry: *monitor.Registry,
            entry: saved.Entry,
        ) AdmissionRestoreResult {
            const kind = entry.kind orelse return .failed;
            var adm_arena_state = std.heap.ArenaAllocator.init(app.alloc);
            defer adm_arena_state.deinit();
            const adm_arena = adm_arena_state.allocator();

            var args_json: []const u8 = "";
            var expected_placement: ?tool_admission.ExpectedPlacement = null;
            switch (kind) {
                .reminder => {
                    const raw = entry.start_args_json orelse return pauseRecovered(registry, entry, .uncertain);
                    if (!saved.startArgsMatchesReminder(adm_arena, raw, entry)) {
                        return pauseRecovered(registry, entry, .uncertain);
                    }
                    args_json = raw;
                },
                .stream, .scheduled_command => {
                    const saved_placement = entry.placement orelse return pauseRecovered(registry, entry, .placement_missing);
                    args_json = saved.buildCommandStartArgsJson(adm_arena, entry) catch return .failed;
                    expected_placement = .{
                        .placement = monitor.fromSavedPlacement(saved_placement),
                        .profile = entry.placement_profile,
                    };
                },
            }

            const call: types.ToolCall = .{
                .id = entry.id,
                .name = "monitor",
                .arguments_json = args_json,
            };
            const outcome = app_agent_runtime.Runtime(App).monitorStartReadmissionOutcome(
                app,
                agent,
                adm_arena,
                call,
                expected_placement,
            ) catch |err| {
                debug_trace.logf("monitor", "event=readmission_error id={f} err={s}", .{ monitor.traceId(entry.id), @errorName(err) });
                return pauseRecovered(registry, entry, .permission_required);
            };

            const verdict: saved.AdmissionVerdict = if (outcome.tool_failure != null)
                .hold_invalid
            else if (outcome.decision == .policy_denied)
                .denied
            else if (outcome.decision.isDenied() or outcome.execution_authority == null)
                .hold_permission
            else
                .allowed;

            switch (saved.planPostAdmission(verdict)) {
                .keep_paused => |pause_kind| return pauseRecovered(registry, entry, pause_kind),
                .restore_active => {},
            }

            const authority = outcome.execution_authority orelse return pauseRecovered(registry, entry, .permission_required);
            switch (kind) {
                .reminder => {
                    switch (authority) {
                        .ordinary => {},
                        else => return pauseRecovered(registry, entry, .permission_required),
                    }
                    const parsed_ms = monitor.schedule.parseEvery(entry.every.?) catch return pauseRecovered(registry, entry, .uncertain);
                    const interval_ms = monitor.effectiveIntervalMs(parsed_ms);
                    registry.restoreReminder(
                        entry.id,
                        entry.label,
                        entry.prompt.?,
                        entry.every.?,
                        interval_ms,
                        entry.started_at_ms,
                        entry.next_run_ms.?,
                        entry.events_emitted,
                        entry.workspace_root,
                        entry.start_args_json,
                    ) catch |err| {
                        debug_trace.logf("monitor", "event=restore_failed id={f} err={s}", .{ monitor.traceId(entry.id), @errorName(err) });
                        return .failed;
                    };
                    debug_trace.logf("monitor", "event=restored id={f} kind=reminder next_run_ms={d} events_emitted={d}", .{
                        monitor.traceId(entry.id),
                        entry.next_run_ms.?,
                        entry.events_emitted,
                    });
                    return .restored;
                },
                .scheduled_command => {
                    const cmd_auth = switch (authority) {
                        .run_command => |a| a,
                        else => return pauseRecovered(registry, entry, .permission_required),
                    };
                    const run_cfg = app_monitor_actions.Runtime(App).buildFreshRunConfig(app, agent, adm_arena, cmd_auth) orelse
                        return pauseRecovered(registry, entry, .permission_required);
                    const parsed_ms = monitor.schedule.parseEvery(entry.every.?) catch return pauseRecovered(registry, entry, .uncertain);
                    const interval_ms = monitor.effectiveIntervalMs(parsed_ms);
                    const baseline: ?monitor.schedule.RunFingerprint = if (entry.baseline) |b|
                        .{ .output_hash = b.output_hash, .exit_code = b.exit_code }
                    else
                        null;
                    registry.restoreScheduledCommand(
                        entry.id,
                        entry.label,
                        entry.command,
                        entry.every.?,
                        interval_ms,
                        entry.started_at_ms,
                        entry.next_run_ms.?,
                        entry.until,
                        entry.events_emitted,
                        entry.first_run_done,
                        baseline,
                        entry.last_hash,
                        entry.workspace_root,
                        monitor.fromSavedPlacement(entry.placement.?),
                        entry.placement_profile,
                        run_cfg,
                    ) catch |err| {
                        debug_trace.logf("monitor", "event=restore_failed id={f} err={s}", .{ monitor.traceId(entry.id), @errorName(err) });
                        return .failed;
                    };
                    debug_trace.logf("monitor", "event=restored id={f} kind=scheduled_command next_run_ms={d} events_emitted={d}", .{
                        monitor.traceId(entry.id),
                        entry.next_run_ms.?,
                        entry.events_emitted,
                    });
                    return .restored;
                },
                .stream => {
                    const cmd_auth = switch (authority) {
                        .run_command => |a| a,
                        else => return pauseRecovered(registry, entry, .permission_required),
                    };
                    const run_cfg = app_monitor_actions.Runtime(App).buildFreshRunConfig(app, agent, adm_arena, cmd_auth) orelse
                        return pauseRecovered(registry, entry, .permission_required);
                    var stored_cfg = monitor.StoredRunConfig.cloneFrom(app.alloc, run_cfg) catch return .failed;
                    registry.restoreStream(
                        entry.id,
                        "",
                        entry.label,
                        entry.command,
                        entry.started_at_ms,
                        entry.until,
                        entry.events_emitted,
                        entry.last_hash,
                        entry.workspace_root,
                        monitor.fromSavedPlacement(entry.placement.?),
                        entry.placement_profile,
                        true,
                    ) catch |err| {
                        debug_trace.logf("monitor", "event=restore_failed id={f} err={s}", .{ monitor.traceId(entry.id), @errorName(err) });
                        stored_cfg.deinit();
                        return .failed;
                    };
                    return .{ .stream_pending = .{
                        .id = entry.id,
                        .command = entry.command,
                        .events_emitted = entry.events_emitted,
                        .run_cfg = stored_cfg,
                    } };
                },
            }
        }

        fn pauseRecovered(registry: *monitor.Registry, entry: saved.Entry, pause_kind: saved.PauseKind) AdmissionRestoreResult {
            const reason = saved.defaultPauseReason(pause_kind, entry.kind);
            registry.restorePaused(entry, reason) catch |err| {
                debug_trace.logf("monitor", "event=restore_paused_failed id={f} err={s}", .{ monitor.traceId(entry.id), @errorName(err) });
                return .failed;
            };
            debug_trace.logf("monitor", "event=restore_paused id={f} reason={s}", .{ monitor.traceId(entry.id), @tagName(pause_kind) });
            return .{ .paused = .{ .reason = reason } };
        }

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

            const streams = try agent.monitors.snapshotActiveStreamsForUpgrade(alloc);
            defer {
                for (streams) |s| s.deinit(alloc);
                alloc.free(streams);
            }
            const current_workspace = if (comptime @hasField(App, "workspace_root")) app.workspace_root else "";
            const has_home = io_mod.homeDir() != null;
            for (streams) |stream| {
                const verified = has_home and streamCanReadmitForUpgrade(app, agent, current_workspace, stream);
                _ = agent.monitors.setRestartSafe(stream.id, verified);
            }
            return agent.monitors.upgradeCandidateSnapshot(alloc, saved_sid);
        }

        fn streamCanReadmitForUpgrade(
            app: *App,
            agent: *AppAgent,
            current_workspace: []const u8,
            stream: monitor.ActiveStreamMeta,
        ) bool {
            if (stream.exec_id.len == 0 or stream.events_emitted >= monitor.max_events) return false;
            const saved_ws = stream.workspace_root orelse return false;
            if (saved_ws.len == 0 or current_workspace.len == 0 or !std.mem.eql(u8, saved_ws, current_workspace)) {
                return false;
            }
            const saved_placement = stream.placement orelse return false;

            var adm_arena_state = std.heap.ArenaAllocator.init(app.alloc);
            defer adm_arena_state.deinit();
            const adm_arena = adm_arena_state.allocator();

            const entry: saved.Entry = .{
                .id = stream.id,
                .kind = .stream,
                .label = stream.label,
                .command = stream.command,
                .until = stream.until,
                .workspace_root = saved_ws,
                .placement = monitor.toSavedPlacement(saved_placement),
                .placement_profile = stream.placement_profile,
                .events_emitted = stream.events_emitted,
            };
            const args_json = saved.buildCommandStartArgsJson(adm_arena, entry) catch return false;
            const call: types.ToolCall = .{
                .id = stream.id,
                .name = "monitor",
                .arguments_json = args_json,
            };
            const expected_placement: tool_admission.ExpectedPlacement = .{
                .placement = saved_placement,
                .profile = stream.placement_profile,
            };
            const outcome = app_agent_runtime.Runtime(App).monitorStartReadmissionOutcome(
                app,
                agent,
                adm_arena,
                call,
                expected_placement,
            ) catch return false;

            if (outcome.tool_failure != null or outcome.decision.isDenied()) return false;
            const authority = outcome.execution_authority orelse return false;
            const cmd_auth = switch (authority) {
                .run_command => |a| a,
                else => return false,
            };
            return app_monitor_actions.Runtime(App).buildFreshRunConfig(app, agent, adm_arena, cmd_auth) != null;
        }

        /// Flushes any unsaved monitor record change for `agent`'s `session_id`
        /// right before `closeV2Session` releases its exclusive writer lock
        /// (R3.6). Synchronously stops active stream commands (draining final
        /// output to `mon-N.log` and marking `in_flight = false` on confirmed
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
                if (active_execs.len > 0) app.alloc.free(active_execs);
            }
            const runtime = &agent.managed_executions;
            for (active_execs) |entry| {
                if (runtime.stop(app.alloc, entry.exec_id, false)) |stopped_val| {
                    var stopped = stopped_val;
                    defer stopped.deinit(app.alloc);
                    finishRead(app, agent, runtime, entry.id, entry.exec_id, stopped.reservation_id, stopped.snapshot.output_delta);
                    const confirmed = stopped.snapshot.state == .completed or stopped.snapshot.state == .stopped;
                    if (entry.kind == .stream and confirmed) {
                        registry.markStreamStoppedForClose(entry.id);
                    } else {
                        registry.clearExecKeepingInFlight(entry.id);
                    }
                } else |err| {
                    debug_trace.logf("monitor", "event=close_stop_failed id={f} err={s}", .{ monitor.traceId(entry.id), @errorName(err) });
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

        /// Detach immediately so no later tick delivers another event. The owner
        /// persists the stop before posting its confirmation, not on the input path.
        pub fn stopFromSlash(app: *App, agent: *AppAgent, id: []const u8) !void {
            const registry = &agent.monitors;
            const kept = registry.removeKeeping(id) orelse {
                const msg = try app.alloc.print("No running monitor with id {s}.", .{id});
                defer app.alloc.free(msg);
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
                debug_trace.logf("monitor", "event=control_dropped id={f} reason=stop_queue_failed", .{monitor.traceId(id)});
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
            defer app.alloc.free(msg);
            debug_trace.logf("monitor", "event=stop id={f} reason={s}", .{ monitor.traceId(id), if (failure == null) "slash_stop" else "slash_stop_unsaved" });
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
                const log_changed = drainCompletedLogLoad(app, agent);
                const hint_changed = syncDetailActionVisibility(app);
                if (menu_changed and menuActive(app)) {
                    refreshMenuIfOpen(app);
                    requestFooter(app);
                } else if (log_changed or hint_changed) {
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
                        debug_trace.logf("monitor", "event=control_feedback_failed id={f} err={s}", .{ monitor.traceId(mon_id), @errorName(err) });
                }
            }
            requestFooter(app);
        }

        fn drainCompletedLogLoad(app: *App, agent: *AppAgent) bool {
            if (comptime !has_menu) return false;
            var changed = false;
            if (app.monitor_menu.active and app.monitor_menu.screen == .log_view) {
                const cur_sid = logSessionId(app, agent);
                const view_sid = app.monitor_menu.log_view.session_id;
                const session_mismatch = if (view_sid) |vs|
                    (cur_sid == null or !std.mem.eql(u8, vs, cur_sid.?))
                else
                    true;
                if (session_mismatch) {
                    agent.monitors.cancelLogRequest();
                    app.monitor_menu.closeLogView(app.alloc);
                    changed = true;
                }
            }
            if (agent.monitors.takeCompletedLogLoad()) |load| {
                defer load.deinit(agent.monitors.alloc);
                if (app.monitor_menu.active and app.monitor_menu.screen == .log_view) {
                    if (app.monitor_menu.applyLogLoad(app.alloc, load) catch false) {
                        changed = true;
                    }
                }
            }
            return changed;
        }

        fn drainPauseNotices(app: *App, agent: *AppAgent) void {
            const outcomes = agent.monitors.drainPauseOutcomes(app.alloc) catch return;
            defer {
                for (outcomes) |o| o.deinit(app.alloc);
                if (outcomes.len > 0) app.alloc.free(outcomes);
            }
            for (outcomes) |o| {
                const msg = if (o.err_name) |err_name|
                    fmt_rt.allocPrint(app.alloc, "Could not stop monitor {s} ({s}); monitor is still stopping.", .{ o.id, err_name }) catch continue
                else
                    fmt_rt.allocPrint(app.alloc, "Monitor {s} paused.", .{o.id}) catch continue;
                defer app.alloc.free(msg);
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
                                debug_trace.logf("monitor", "event=pause_feedback_failed id={f} err={s}", .{ monitor.traceId(o.id), @errorName(err) });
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
                    debug_trace.logf("monitor", "event=notice_format_failed id={f} err={s}", .{ monitor.traceId(notice.monitor_id), @errorName(err) });
                    continue;
                };
                defer app.alloc.free(body);
                writeNotice(app, agent, .{
                    .topic = "monitor",
                    .tone = .warning,
                    .body = body,
                }, "warning_notice_failed");
                debug_trace.logf("monitor", "event=notice id={f} kind={s}", .{ monitor.traceId(notice.monitor_id), @tagName(notice.kind) });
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
            shown.monitors.cancelLogRequest();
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
            const home = io_mod.homeDir();
            const session_id = Session.activeSessionId(shown);
            const rows = try shown.monitors.snapshotMenuRows(app.alloc, home, session_id);
            const found_idx: ?usize = for (rows, 0..) |row, idx| {
                if (row.status != .ended and std.mem.eql(u8, row.id, id)) break idx;
            } else null;
            if (found_idx == null) {
                for (rows) |row| row.deinit(app.alloc);
                if (rows.len > 0) app.alloc.free(rows);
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
            const shown = agents.screenAgentOf(app);
            if (comptime @hasField(@TypeOf(shown.*), "monitors")) {
                shown.monitors.cancelLogRequest();
            }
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
            const was_editing_interval = app.monitor_menu.screen == .edit_interval;
            const list_filter = if (was_editing_interval) "" else menuFilterText(app);
            app.monitor_menu.replaceRows(app.alloc, rows, list_filter);
            if (was_editing_interval and app.monitor_menu.screen != .edit_interval) {
                clearMenuInput(app);
            }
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
            const visible = size.cols > 0 and monitor_menu_presentation.detailActionsFit(size.budget);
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

        fn exitIntervalEdit(app: *App) void {
            clearMenuInput(app);
            app.monitor_menu.cancelEditInterval(app.alloc);
            _ = syncDetailActionVisibility(app);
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
                .edit_interval => {
                    if (app.monitor_menu.feedback_is_error) {
                        app.monitor_menu.clearFeedback(app.alloc);
                    }
                    requestFooter(app);
                },
                .detail, .log_view => {},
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
                .edit_interval => return true,
                .log_view => {
                    stepLogView(app, delta, false) catch return false;
                    return true;
                },
            }
            requestFooter(app);
            return true;
        }

        fn stepLogView(app: *App, delta: i32, page_mode: bool) !void {
            const size = detailViewportSize(app);
            const action = try monitor_menu_presentation.stepLogNavigation(
                app.alloc,
                &app.monitor_menu,
                size.cols,
                size.budget,
                delta,
                page_mode,
            );
            switch (action) {
                .scrolled => requestFooter(app),
                .unchanged => {},
                .load_earlier => |off| {
                    const shown = agents.screenAgentOf(app);
                    if (comptime @hasField(@TypeOf(shown.*), "monitors")) {
                        if (app.monitor_menu.open_id) |id| {
                            const id_owned = try app.alloc.dupe(u8, id);
                            defer app.alloc.free(id_owned);
                            try startLogPageLoad(app, shown, id_owned, .{ .before_offset = off }, .tail, true);
                        }
                    }
                },
                .load_later => |off| {
                    const shown = agents.screenAgentOf(app);
                    if (comptime @hasField(@TypeOf(shown.*), "monitors")) {
                        if (app.monitor_menu.open_id) |id| {
                            const id_owned = try app.alloc.dupe(u8, id);
                            defer app.alloc.free(id_owned);
                            try startLogPageLoad(app, shown, id_owned, .{ .at_offset = off }, .head, true);
                        }
                    }
                },
            }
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
                .edit_interval => false,
                .list => if (delta > 0) try enterMenuItem(app) else false,
                .detail => if (delta < 0) backMenu(app) else false,
                .log_view => {
                    try stepLogView(app, delta, true);
                    return true;
                },
            };
        }

        pub fn backMenu(app: *App) bool {
            if (comptime !has_menu) return false;
            if (!app.monitor_menu.active) return false;
            switch (app.monitor_menu.screen) {
                .list => return false,
                .detail => {
                    const shown = agents.screenAgentOf(app);
                    if (comptime @hasField(@TypeOf(shown.*), "monitors")) {
                        shown.monitors.cancelLogRequest();
                    }
                    if (Agents.hasMonitorDetailReturn(app)) {
                        returnToAgentsMenuFromDetail(app);
                        return true;
                    }
                    app.monitor_menu.closeDetail(app.alloc);
                    requestFooter(app);
                    return true;
                },
                .edit_interval => {
                    exitIntervalEdit(app);
                    requestFooter(app);
                    return true;
                },
                .log_view => {
                    const shown = agents.screenAgentOf(app);
                    if (comptime @hasField(@TypeOf(shown.*), "monitors")) {
                        shown.monitors.cancelLogRequest();
                    }
                    app.monitor_menu.closeLogView(app.alloc);
                    _ = syncDetailActionVisibility(app);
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
                    defer app.alloc.free(id_owned);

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
                        .change_interval => {
                            clearMenuInput(app);
                            app.monitor_menu.beginEditInterval(app.alloc);
                            requestFooter(app);
                            return true;
                        },
                        .restart => {
                            try restartFromMenu(app, shown, id_owned);
                            return true;
                        },
                        .view_log => {
                            try openLogFromMenu(app, shown, id_owned);
                            return true;
                        },
                    }
                },
                .edit_interval => {
                    const shown = agents.screenAgentOf(app);
                    if (comptime !@hasField(@TypeOf(shown.*), "monitors")) return false;
                    const id_owned = if (app.monitor_menu.open_id) |id| try app.alloc.dupe(u8, id) else return false;
                    defer app.alloc.free(id_owned);
                    const raw_owned = try app.alloc.dupe(u8, menuFilterText(app));
                    defer app.alloc.free(raw_owned);
                    try submitIntervalEdit(app, shown, id_owned, raw_owned);
                    return true;
                },
                .log_view => return true,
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

        fn openLogFromMenu(app: *App, agent: *AppAgent, id: []const u8) !void {
            try startLogPageLoad(app, agent, id, .tail, .tail, false);
        }

        fn startLogPageLoad(
            app: *App,
            agent: *AppAgent,
            id: []const u8,
            page_req: output_log.PageRequest,
            anchor: monitor.LogAnchor,
            keep_existing: bool,
        ) !void {
            const home = logHomeDir(app) orelse {
                try setDetailFeedback(app, "Log file is not available for this monitor.", true);
                requestFooter(app);
                return;
            };
            const session_id = logSessionId(app, agent) orelse {
                try setDetailFeedback(app, "Log file is not available for this monitor.", true);
                requestFooter(app);
                return;
            };
            if (saved.parseMonitorNumber(id) == null) {
                try setDetailFeedback(app, "Log file is not available for this monitor.", true);
                requestFooter(app);
                return;
            }
            const registry = &agent.monitors;
            const request_id = registry.beginLogRequest();
            try app.monitor_menu.beginLogView(app.alloc, request_id, session_id, anchor, keep_existing);
            requestFooter(app);

            const reg_alloc = registry.alloc;
            const home_copy = try reg_alloc.dupe(u8, home);
            errdefer reg_alloc.free(home_copy);
            const session_copy = try reg_alloc.dupe(u8, session_id);
            errdefer reg_alloc.free(session_copy);
            const id_copy = try reg_alloc.dupe(u8, id);
            errdefer reg_alloc.free(id_copy);

            if (comptime @hasField(@TypeOf(agent.*), "managed_executions")) {
                agent.managed_executions.startBackground(loadLogPageTask, .{
                    registry,
                    reg_alloc,
                    request_id,
                    home_copy,
                    session_copy,
                    id_copy,
                    page_req,
                    anchor,
                }) catch |err| {
                    reg_alloc.free(home_copy);
                    reg_alloc.free(session_copy);
                    reg_alloc.free(id_copy);
                    debug_trace.logf("monitor", "event=log_load_bg_failed id={f} err={s}", .{ monitor.traceId(id), @errorName(err) });
                    _ = registry.finishLogRequest(request_id, anchor, .unreadable);
                    requestFooter(app);
                    return;
                };
            } else {
                loadLogPageTask(registry, reg_alloc, request_id, home_copy, session_copy, id_copy, page_req, anchor);
            }
        }

        fn loadLogPageTask(
            registry: *monitor.Registry,
            alloc: std.mem.Allocator,
            request_id: u64,
            home: []u8,
            session_id: []u8,
            monitor_id: []u8,
            page_req: output_log.PageRequest,
            anchor: monitor.LogAnchor,
        ) void {
            defer {
                alloc.free(home);
                alloc.free(session_id);
                alloc.free(monitor_id);
            }
            const result = output_log.readPage(alloc, home, session_id, monitor_id, page_req) catch output_log.PageResult.unreadable;
            if (registry.finishLogRequest(request_id, anchor, result)) {
                shell_runtime.wakeLoop();
            }
        }

        fn pauseFromMenu(app: *App, agent: *AppAgent, id: []const u8) !void {
            const registry = &agent.monitors;
            const res = try registry.pause(app.alloc, id);
            defer res.deinit(app.alloc);
            switch (res) {
                .paused => {
                    debug_trace.logf("monitor", "event=pause id={f}", .{monitor.traceId(id)});
                    _ = registry.takeCountChange();
                    try refreshMenuRows(app, agent);
                    const msg = try fmt_rt.allocPrint(app.alloc, "Monitor {s} paused.", .{id});
                    defer app.alloc.free(msg);
                    try setDetailFeedback(app, msg, false);
                    try emitMenuNotice(app, msg);
                },
                .stopping => |s| {
                    debug_trace.logf("monitor", "event=pause_stopping id={f} kind={s}", .{ monitor.traceId(id), @tagName(s.kind) });
                    if (comptime @hasField(@TypeOf(agent.*), "managed_executions")) {
                        startPauseStop(&agent.managed_executions, registry, id, s.stop_exec_id);
                    }
                    _ = registry.takeCountChange();
                    try refreshMenuRows(app, agent);
                    const msg = try fmt_rt.allocPrint(app.alloc, "Stopping {s} before pausing...", .{id});
                    defer app.alloc.free(msg);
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
            const res = try registry.requestResume(app.alloc, id);
            switch (res) {
                .needs_admission => |req| try enqueueAdmissionRequest(app, agent, req),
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
                defer app.alloc.free(msg);
                try setDetailFeedback(app, msg, false);
            } else {
                const msg = try fmt_rt.allocPrint(app.alloc, "An action for {s} is already queued.", .{id});
                defer app.alloc.free(msg);
                try setDetailFeedback(app, msg, true);
            }
            requestFooter(app);
        }

        fn submitIntervalEdit(app: *App, agent: *AppAgent, id: []const u8, raw_every: []const u8) !void {
            const registry = &agent.monitors;
            const res = try registry.requestChangeInterval(app.alloc, id, raw_every);
            switch (res) {
                .invalid_format => {
                    try app.monitor_menu.setFeedback(app.alloc, "Invalid interval: use <number><s|m|h|d>, e.g. 5m.", true);
                },
                .out_of_range => {
                    try app.monitor_menu.setFeedback(app.alloc, "Interval must be between 30s and 30d.", true);
                },
                .unchanged => {
                    exitIntervalEdit(app);
                    const trimmed = std.mem.trim(u8, raw_every, " \t\r\n");
                    const msg = try fmt_rt.allocPrint(app.alloc, "Interval is already {s}.", .{trimmed});
                    defer app.alloc.free(msg);
                    try setDetailFeedback(app, msg, false);
                },
                .needs_admission => |req| {
                    exitIntervalEdit(app);
                    try enqueueAdmissionRequest(app, agent, req);
                },
                .run_active => {
                    exitIntervalEdit(app);
                    try setDetailFeedback(app, "Wait for the active check to finish before changing the interval.", true);
                },
                .stopping => {
                    exitIntervalEdit(app);
                    try setDetailFeedback(app, "Wait for this monitor to finish stopping.", true);
                },
                .not_found, .not_schedulable => {
                    exitIntervalEdit(app);
                    try refreshMenuRows(app, agent);
                    try setDetailFeedback(app, "Cannot change interval for this monitor.", true);
                },
            }
            requestFooter(app);
        }

        fn restartFromMenu(app: *App, agent: *AppAgent, id: []const u8) !void {
            const registry = &agent.monitors;
            const res = try registry.requestRestartEnded(app.alloc, id);
            switch (res) {
                .needs_admission => |req| try enqueueAdmissionRequest(app, agent, req),
                .at_capacity => {
                    const msg = try fmt_rt.allocPrint(app.alloc, "Monitor limit reached ({d}). Stop a monitor before starting another.", .{monitor.max_monitors});
                    defer app.alloc.free(msg);
                    try setDetailFeedback(app, msg, true);
                },
                .not_found => {
                    try refreshMenuRows(app, agent);
                    try setDetailFeedback(app, "Monitor is no longer in recent history.", true);
                },
            }
            requestFooter(app);
        }

        fn enqueueAdmissionRequest(app: *App, agent: *AppAgent, request: monitor.AdmissionRequest) !void {
            defer request.deinit(app.alloc);
            const queued = try agent.monitors.enqueueDeferredAction(.{ .admission = request });
            if (queued) {
                if (request.action == .restart) app.monitor_menu.selected_action = null;
                debug_trace.logf("monitor", "event=control_queued action={s} id={f}", .{ @tagName(request.action), monitor.traceId(request.monitor_id) });
                try setDetailFeedback(app, "Checking permission...", false);
            } else {
                try setDetailFeedback(app, "An action for this monitor is already queued.", true);
            }
        }

        fn tickMonitors(app: *App, agent: *AppAgent, now_ms: i64) void {
            const registry = &agent.monitors;
            if (!followOpenSession(app, agent, registry, now_ms)) return;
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
                app.alloc.free(seen);
            }
            for (seen) |item| poll(app, agent, registry, item, now_ms);
        }

        fn reconcileStoppingExecs(app: *App, agent: *AppAgent, registry: *monitor.Registry) void {
            const stopping = registry.stoppingExecs(app.alloc) catch return;
            defer {
                for (stopping) |entry| entry.deinit(app.alloc);
                if (stopping.len > 0) app.alloc.free(stopping);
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
        /// and one that opened, by launch, the picker, or `/resume`, gets the
        /// note of the monitors that were running, if any.
        fn followOpenSession(app: *App, agent: *AppAgent, registry: *monitor.Registry, now_ms: i64) bool {
            const followed = registry.followSession(Session.activeSessionId(agent), agent.session_persistence.conversation) catch |err| {
                debug_trace.logf("monitor", "event=session_follow_deferred err={s}", .{@errorName(err)});
                return false;
            };
            if (followed.departed) |departed| stopDeparted(app, agent, registry, departed);
            if (followed.opened) noteLeftRunning(app, agent, now_ms);
            return true;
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

        fn startPauseStop(runtime: *managed_execution.Runtime, registry: *monitor.Registry, mon_id: []const u8, exec_id: []const u8) void {
            const alloc = registry.alloc;
            const owned_mon = alloc.dupe(u8, mon_id) catch {
                stopOneForPauseInline(runtime, registry, alloc, mon_id, exec_id);
                return;
            };
            const owned_exec = alloc.dupe(u8, exec_id) catch {
                alloc.free(owned_mon);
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
                alloc.free(mon_id);
                alloc.free(exec_id);
            }
            stopOneForPauseInline(runtime, registry, alloc, mon_id, exec_id);
        }

        fn stopOneForPauseInline(runtime: *managed_execution.Runtime, registry: *monitor.Registry, alloc: std.mem.Allocator, mon_id: []const u8, exec_id: []const u8) void {
            var stopped = runtime.stop(alloc, exec_id, false) catch |err| {
                const still_running = if (runtime.stateFor(exec_id)) |state| state == .running else false;
                if (still_running) {
                    debug_trace.logf("monitor", "event=pause_stop_failed id={f} exec_id={f} err={s}", .{ monitor.traceId(mon_id), monitor.traceId(exec_id), @errorName(err) });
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
            defer app.alloc.free(msg);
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
            defer app.alloc.free(framed);
            app.postAgentMessage(agent, framed, .child, .report) catch |err| {
                debug_trace.logf("monitor", "event=restart_note_deferred err={s}", .{@errorName(err)});
                registry.setRestartNote(text);
                return;
            };
            registry.alloc.free(text);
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
                    debug_trace.logf("monitor", "event=stop id={f} reason=entry_gone", .{monitor.traceId(item.id)});
                }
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

        pub fn spawnAndAttachScheduledRun(
            app: *App,
            agent: anytype,
            registry: *monitor.Registry,
            mon_id: []const u8,
            launch: *const monitor.ScheduledLaunch,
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
            const exec_id = runtime.generatedId(&exec_id_buf) catch |err| {
                debug_trace.logf("monitor", "event=scheduled_launch_failed id={f} err={s}", .{ monitor.traceId(mon_id), @errorName(err) });
                registry.cancelScheduledInFlight(mon_id);
                _ = registry.persistNow(app.alloc, io_mod.homeDir(), Session.activeSessionId(agent), 1);
                return false;
            };
            const cfg = launch.run_config.toInput();
            var prepared = runtime.startCaptured(app.alloc, .{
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
                debug_trace.logf("monitor", "event=scheduled_launch_failed id={f} err={s}", .{ monitor.traceId(mon_id), @errorName(err) });
                registry.cancelScheduledInFlight(mon_id);
                _ = registry.persistNow(app.alloc, io_mod.homeDir(), Session.activeSessionId(agent), 1);
                return false;
            };
            defer prepared.deinit(app.alloc);
            cancelRead(runtime, exec_id, prepared.reservation_id);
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
                _ = registry.persistNow(app.alloc, io_mod.homeDir(), Session.activeSessionId(agent), 1);
                return;
            }

            _ = spawnAndAttachScheduledRun(app, agent, registry, item.id, &launch);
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
            // Persist settled state (`in_flight = false`, baseline, events) promptly.
            switch (registry.persistNow(app.alloc, io_mod.homeDir(), Session.activeSessionId(agent), 1)) {
                .saved, .unsaved_session, .read_only, .skipped => {},
                .failed => |err| {
                    debug_trace.logf("monitor", "event=record_save_failed err={s}", .{@errorName(err)});
                    if (registry.noteSaveFailed()) reportSaveFailure(app, agent, err);
                },
            }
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

        /// Reads new command output, logs it to `mon-N.log`, runs `Registry.ingest`,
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
            if (output_log.append(app.alloc, home, session, id, output)) |_| {
                agent.monitors.noteLogWritten(id);
            } else |err| {
                debug_trace.logf("monitor", "event=log_failed id={f} err={s}", .{ monitor.traceId(id), @errorName(err) });
            }
        }

        /// Gives a read's output back to the entry, so a later read carries it.
        fn cancelRead(runtime: *managed_execution.Runtime, exec_id: []const u8, reservation_id: u64) void {
            runtime.cancelDelivery(exec_id, reservation_id) catch |err|
                debug_trace.logf("monitor", "event=cancel_failed exec_id={f} err={s}", .{ monitor.traceId(exec_id), @errorName(err) });
        }

        /// Writes a read's output to `mon-N.log`, then commits the reservation on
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

const MenuControlTestAgent = struct {
    monitors: monitor.Registry,
};

const MenuControlTestInput = struct {
    edit_state: struct {
        input: std.ArrayList(u8) = .empty,
        cursor: usize = 0,
    } = .{},

    fn setText(self: *MenuControlTestInput, alloc: std.mem.Allocator, text: []const u8) !void {
        self.edit_state.input.clearRetainingCapacity();
        try self.edit_state.input.appendSlice(alloc, text);
        self.edit_state.cursor = text.len;
    }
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

    // Pause idle schedule -> immediate pause; Resume enqueues real `.resume_scheduled` on owner registry.
    try std.testing.expect(try Rt.submitMenu(&app));
    try std.testing.expect(Rt.moveMenu(&app, 1));
    try std.testing.expect(try Rt.submitMenu(&app));
    try std.testing.expectEqual(@as(usize, 1), app.main_agent.monitors.count());
    try std.testing.expect(try Rt.submitMenu(&app));
    {
        var drained = app.main_agent.monitors.drainDeferredActions();
        defer drained.deinit();
        try std.testing.expectEqual(@as(usize, 1), drained.items().len);
        try std.testing.expectEqual(monitor.AdmissionAction.resume_scheduled, drained.items()[0].admission.action);
    }

    // Change interval rejects out-of-range and enqueues valid 15m onto owner registry.
    try std.testing.expect(Rt.moveMenu(&app, 1));
    try std.testing.expect(try Rt.submitMenu(&app));
    try std.testing.expectEqual(monitor.menu.Screen.edit_interval, app.monitor_menu.screen);
    try app.input_runtime.setText(alloc, "10s");
    try std.testing.expect(try Rt.submitMenu(&app));
    try std.testing.expectEqual(monitor.menu.Screen.edit_interval, app.monitor_menu.screen);

    try app.input_runtime.setText(alloc, "15m");
    try std.testing.expect(try Rt.submitMenu(&app));
    try std.testing.expectEqual(monitor.menu.Screen.detail, app.monitor_menu.screen);
    {
        var drained = app.main_agent.monitors.drainDeferredActions();
        defer drained.deinit();
        try std.testing.expectEqual(@as(usize, 1), drained.items().len);
        try std.testing.expectEqual(monitor.AdmissionAction.change_interval, drained.items()[0].admission.action);
        try std.testing.expectEqualStrings("15m", drained.items()[0].admission.requested_every.?);
    }

    // Invisible action guard: shrink viewport to 1 row so no action fits; Enter must NOT stop mon-1.
    app.test_viewport = .{ .cols = 40, .budget = 1 };
    app.monitor_menu.detail_scroll = 0;
    app.monitor_menu.selected_action = .stop;
    try std.testing.expect(try Rt.submitMenu(&app));
    try std.testing.expect(app.main_agent.monitors.contains(sched_id));
    app.test_viewport = .{ .cols = 100, .budget = monitor_menu_presentation.max_inline_rows };

    // Anti-stale guard: when mon-1 ends in background while Stop is selected, Enter must NOT enqueue Restart.
    try std.testing.expect(app.main_agent.monitors.removeWithReason(sched_id, .command_ended, "exit 1"));
    Rt.refreshMenuIfOpen(&app);
    try std.testing.expectEqual(@as(?monitor.menu.Action, null), app.monitor_menu.selected_action);
    try std.testing.expect(try Rt.submitMenu(&app));
    {
        var drained = app.main_agent.monitors.drainDeferredActions();
        defer drained.deinit();
        try std.testing.expectEqual(@as(usize, 0), drained.items().len);
    }

    // Active stream pause enters `.stopping`, then after finishPauseStop Resume enqueues `.resume_stream`.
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
    try std.testing.expectEqual(monitor.AdmissionAction.resume_stream, queued[0].admission.action);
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

test "monitor log: runtime opens View log, drains async page, handles Esc/close/session switch without stale output or leaks" {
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
        test_viewport: struct { cols: u16 = 80, budget: u16 = 10 } = .{},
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
    try output_log.append(alloc, home, "sess-log", id, "first-line\nsecond-line\n");
    app.main_agent.monitors.noteLogWritten(id);

    const Rt = Runtime(App);
    try Rt.openMenu(&app);
    // Enter opens mon-1 detail; actions = [stop, pause, view_log].
    try std.testing.expect(try Rt.submitMenu(&app));
    try std.testing.expect(Rt.moveMenu(&app, 2));
    try std.testing.expectEqual(@as(?monitor.menu.Action, .view_log), app.monitor_menu.selected_action);
    try std.testing.expect(try Rt.submitMenu(&app));
    try std.testing.expectEqual(monitor.menu.Screen.log_view, app.monitor_menu.screen);

    // Drain completed load into the viewer.
    try std.testing.expect(Rt.drainCompletedLogLoad(&app, &app.main_agent));
    try std.testing.expect(!app.monitor_menu.log_view.loading);
    try std.testing.expectEqualStrings("first-line\nsecond-line\n", app.monitor_menu.log_view.bytes.?);

    // Session switch releases log bytes and closes log_view cleanly.
    app.test_session_id = "sess-other";
    try std.testing.expect(Rt.drainCompletedLogLoad(&app, &app.main_agent));
    try std.testing.expectEqual(monitor.menu.Screen.detail, app.monitor_menu.screen);
    try std.testing.expect(app.monitor_menu.log_view.bytes == null);

    // Re-open under original session, then Esc returns to detail and frees log bytes.
    app.test_session_id = "sess-log";
    try std.testing.expect(try Rt.submitMenu(&app));
    try std.testing.expect(Rt.drainCompletedLogLoad(&app, &app.main_agent));
    try std.testing.expect(app.monitor_menu.log_view.bytes != null);
    try std.testing.expect(Rt.backMenu(&app));
    try std.testing.expectEqual(monitor.menu.Screen.detail, app.monitor_menu.screen);
    try std.testing.expect(app.monitor_menu.log_view.bytes == null);

    Rt.closeMenu(&app);
    try std.testing.expect(!app.monitor_menu.active);
}

test "short monitor: auto-leaving Change interval on until-end clears transient input without losing set-aside draft and syncs 80x12 action visibility" {
    const alloc = std.testing.allocator;
    const DraftTestInput = struct {
        edit_state: struct {
            input: std.ArrayList(u8) = .empty,
            cursor: usize = 0,
        } = .{},
        saved_draft: ?[]u8 = null,

        fn setText(self: *@This(), a: std.mem.Allocator, text: []const u8) !void {
            self.edit_state.input.clearRetainingCapacity();
            try self.edit_state.input.appendSlice(a, text);
            self.edit_state.cursor = text.len;
        }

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
    // Open mon-1 detail at 80x12 (budget=2): one action is visible and Enter opens Change interval.
    try std.testing.expect(try Rt.submitMenu(&app));
    try std.testing.expect(app.monitor_menu.detail_action_visible);
    try std.testing.expect(Rt.moveMenu(&app, 3));
    try std.testing.expectEqual(@as(?monitor.menu.Action, .change_interval), app.monitor_menu.selected_action);
    try std.testing.expect(try Rt.submitMenu(&app));
    try std.testing.expectEqual(monitor.menu.Screen.edit_interval, app.monitor_menu.screen);

    // Type "5m" into interval editor, then end mon-1 via `until` in background.
    try app.input_runtime.setText(alloc, "5m");
    const res = try app.main_agent.monitors.completeScheduledRun(alloc, id, "DONE\n", 0, false, 100_000, true);
    defer res.deinit(alloc);
    try std.testing.expect(res == .post_final);

    Rt.refreshMenuIfOpen(&app);
    try std.testing.expectEqual(monitor.menu.Screen.detail, app.monitor_menu.screen);
    // Transient "5m" interval input must be cleared automatically while the saved original draft stays intact.
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("original user draft", app.input_runtime.saved_draft.?);

    // Shrinking to budget=1 (truly no room for action) clears detail_action_visible so hints omit Enter.
    app.test_viewport = .{ .cols = 80, .budget = 1 };
    Rt.refreshMenuIfOpen(&app);
    try std.testing.expect(!app.monitor_menu.detail_action_visible);
}
