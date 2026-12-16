//! Deferred control-action execution and permission readmission for `/monitor`
//! menu controls (`change_interval`, `restart`, `resume_*`, and `check_now`).

const std = @import("std");
const text_utils = @import("../shared/text_utils.zig");
const command_admission = @import("../permissions/command_admission.zig");
const command_environment = @import("../execution/command_environment.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const fmt_rt = @import("../shared/fmt_rt.zig");
const managed_execution = @import("../execution/managed_execution.zig");
const monitor = @import("../monitor/monitor.zig");
const sandbox_runner = @import("../runner/runner.zig");
const shell_snapshot = @import("../terminal/shell_snapshot.zig");
const tool_admission = @import("../tooling/tool_admission.zig");
const types = @import("../shared/types.zig");
const app_agent_runtime = @import("app_agent_runtime.zig");
const app_monitor_runtime = @import("app_monitor_runtime.zig");
const app_session_runtime = @import("app_session_runtime.zig");

const Allocator = std.mem.Allocator;

/// Builds canonical `monitor` tool `action="start"` JSON matching the monitor
/// tool decoder and `tool_admission.monitorStartReadmissionOutcome`.
fn buildStartArgsJson(alloc: Allocator, req: monitor.AdmissionRequest) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    // The saved reminder rule includes the original argument bytes, not the display label.
    if (req.kind == .reminder) {
        if (req.start_args_json) |raw| {
            if (!monitor.saved.startArgsMatchesReminder(alloc, raw, .{
                .label = req.label,
                .every = req.current_every,
                .prompt = req.body,
            })) return error.InvalidReminder;
            if (req.action != .change_interval) return alloc.dupe(u8, raw);
            var original = try std.json.parseFromSlice(std.json.Value, alloc, raw, .{});
            defer original.deinit();
            const every = original.value.object.getPtr("every") orelse return error.InvalidReminder;
            every.* = .{ .string = req.requested_every orelse return error.InvalidReminder };
            try text_utils.writeJsonCompact(original.value, &out.writer);
            return out.toOwnedSlice();
        }
    }
    const label_opt: ?[]const u8 = if (req.label.len > 0) req.label else null;
    const until_opt: ?[]const u8 = if (req.until_pattern) |u| (if (u.len > 0) u else null) else null;
    const target_every: ?[]const u8 = req.requested_every orelse req.current_every;
    switch (req.kind) {
        .stream => std.json.Stringify.value(.{
            .action = "start",
            .command = req.body,
            .label = label_opt,
            .until = until_opt,
        }, .{ .emit_null_optional_fields = false }, &out.writer) catch return error.OutOfMemory,
        .scheduled_command => std.json.Stringify.value(.{
            .action = "start",
            .command = req.body,
            .every = target_every,
            .label = label_opt,
            .until = until_opt,
        }, .{ .emit_null_optional_fields = false }, &out.writer) catch return error.OutOfMemory,
        .reminder => std.json.Stringify.value(.{
            .action = "start",
            .every = target_every,
            .prompt = req.body,
            .label = label_opt,
        }, .{ .emit_null_optional_fields = false }, &out.writer) catch return error.OutOfMemory,
    }
    return out.toOwnedSlice();
}

/// Maps a non-approved `PermissionOutcome` to a short, specific message pointing
/// to `/permissions` without raw command/prompt text or bypass recommendations.
pub fn permissionDenialMessage(outcome: command_admission.PermissionOutcome) []const u8 {
    if (outcome.tool_failure != null) {
        return "Monitor settings are invalid. No changes were applied.";
    }
    return switch (outcome.decision) {
        .policy_denied => "Blocked by your current permission rules. Review /permissions.",
        .deny => if (outcome.denial_reason == .review_unavailable)
            "Needs a saved allow rule in auto mode. Configure /permissions."
        else
            "Permission denied. Review /permissions.",
        .permission_required => "Permission required. Allow this monitor in /permissions, then try again.",
        .once, .always => "Permission check did not grant authority. Review /permissions.",
    };
}

pub fn Runtime(comptime App: type) type {
    return struct {
        const AppAgent = @FieldType(App, "main_agent");
        const MonitorRt = app_monitor_runtime.Runtime(App);
        const Session = app_session_runtime.Runtime(App);

        /// Drains and executes all deferred control actions queued for `agent`
        /// after session ownership has been verified on `agent`'s own tick.
        pub fn drainPending(app: *App, agent: *AppAgent, now_ms: i64) void {
            var drained = agent.monitors.drainDeferredActions();
            defer drained.deinit();
            for (drained.items()) |act| {
                switch (act) {
                    .check_now => |mon_id| executeCheckNow(app, agent, mon_id),
                    .confirm_stop => |mon_id| MonitorRt.confirmStop(app, agent, mon_id),
                    .admission => |req| executeAdmissionAction(app, agent, req, now_ms),
                }
            }
        }

        fn executeCheckNow(app: *App, agent: *AppAgent, mon_id: []const u8) void {
            const registry = &agent.monitors;
            var res = registry.beginCheckNow(app.alloc, mon_id) catch |err| {
                debug_trace.logf("monitor", "event=check_now_failed id={f} err={s}", .{ monitor.traceId(mon_id), @errorName(err) });
                reportOutcome(app, agent, mon_id, "Could not start check.", true, null);
                return;
            };
            defer res.deinit(app.alloc);
            switch (res) {
                .launch => |*launch| {
                    if (comptime !@hasField(@TypeOf(agent.*), "managed_executions")) {
                        reportOutcome(app, agent, mon_id, "Command runner is unavailable.", true, null);
                        return;
                    }
                    if (MonitorRt.schedulePolicyDenialReason(app, agent, launch.command, &launch.run_config)) |reason| {
                        MonitorRt.revokeAndPost(app, agent, registry, mon_id, reason, true);
                        const msg = fmt_rt.allocPrint(app.alloc, "Monitor {s} stopped: {s}.", .{ mon_id, reason }) catch return;
                        defer app.alloc.free(msg);
                        reportOutcome(app, agent, mon_id, msg, true, null);
                        return;
                    }
                    const ok = MonitorRt.spawnAndAttachScheduledRun(app, agent, registry, mon_id, launch);
                    if (ok) debug_trace.logf("monitor", "event=check_now id={f}", .{monitor.traceId(mon_id)});
                    const msg = (if (ok)
                        fmt_rt.allocPrint(app.alloc, "Check started for {s}.", .{mon_id})
                    else
                        fmt_rt.allocPrint(app.alloc, "Could not start check for {s}.", .{mon_id})) catch return;
                    defer app.alloc.free(msg);
                    reportOutcome(app, agent, mon_id, msg, !ok, null);
                },
                .already_running => {
                    const msg = fmt_rt.allocPrint(app.alloc, "A check for {s} is already running.", .{mon_id}) catch return;
                    defer app.alloc.free(msg);
                    reportOutcome(app, agent, mon_id, msg, true, null);
                },
                .stopping => reportOutcome(app, agent, mon_id, "Wait for this monitor to finish stopping.", true, null),
                .paused => {
                    const msg = fmt_rt.allocPrint(app.alloc, "Resume {s} before checking now.", .{mon_id}) catch return;
                    defer app.alloc.free(msg);
                    reportOutcome(app, agent, mon_id, msg, true, null);
                },
                .not_found, .not_scheduled, .missing_run_config => {
                    const msg = fmt_rt.allocPrint(app.alloc, "Cannot run check now for {s}.", .{mon_id}) catch return;
                    defer app.alloc.free(msg);
                    reportOutcome(app, agent, mon_id, msg, true, null);
                },
            }
        }

        fn executeAdmissionAction(app: *App, agent: *AppAgent, req: monitor.AdmissionRequest, now_ms: i64) void {
            if (!checkPreconditions(app, agent, req)) return;

            var arena_state = std.heap.ArenaAllocator.init(app.alloc);
            defer arena_state.deinit();
            const arena = arena_state.allocator();

            const start_args_json = buildStartArgsJson(arena, req) catch |err| {
                debug_trace.logf("monitor", "event=control_failed action={s} id={f} err={s}", .{ @tagName(req.action), monitor.traceId(req.monitor_id), @errorName(err) });
                reportOutcome(app, agent, req.monitor_id, "Could not prepare monitor request.", true, null);
                return;
            };
            const call: types.ToolCall = .{
                .id = "monitor-control",
                .name = "monitor",
                .arguments_json = start_args_json,
            };

            const outcome = callReadmission(app, agent, arena, call, null) catch |err| {
                debug_trace.logf("monitor", "event=control_permission_err action={s} id={f} err={s}", .{ @tagName(req.action), monitor.traceId(req.monitor_id), @errorName(err) });
                reportOutcome(app, agent, req.monitor_id, "Permission check failed. No changes were applied.", true, null);
                return;
            };

            if (outcome.decision.isDenied() or outcome.tool_failure != null or outcome.execution_authority == null) {
                debug_trace.logf("monitor", "event=control_denied action={s} id={f} decision={s}", .{ @tagName(req.action), monitor.traceId(req.monitor_id), @tagName(outcome.decision) });
                reportOutcome(app, agent, req.monitor_id, permissionDenialMessage(outcome), true, null);
                return;
            }

            switch (req.kind) {
                .reminder => {
                    switch (outcome.execution_authority.?) {
                        .ordinary => {},
                        else => {
                            debug_trace.logf("monitor", "event=control_denied action={s} id={f} reason=authority_mismatch", .{ @tagName(req.action), monitor.traceId(req.monitor_id) });
                            reportOutcome(app, agent, req.monitor_id, "Permission check did not grant reminder authority.", true, null);
                            return;
                        },
                    }
                    commitReminderAction(app, agent, req, start_args_json, now_ms);
                },
                .scheduled_command => {
                    const target_every = req.requested_every orelse req.current_every orelse {
                        reportOutcome(app, agent, req.monitor_id, "Schedule interval is missing.", true, null);
                        return;
                    };
                    const cmd_auth = extractCommandAuthority(outcome.execution_authority.?, .scheduled, req.body, target_every) orelse {
                        debug_trace.logf("monitor", "event=control_denied action={s} id={f} reason=authority_mismatch", .{ @tagName(req.action), monitor.traceId(req.monitor_id) });
                        reportOutcome(app, agent, req.monitor_id, "Permission check did not match this scheduled monitor.", true, null);
                        return;
                    };
                    const run_cfg = buildFreshRunConfig(app, agent, arena, cmd_auth) orelse {
                        debug_trace.logf("monitor", "event=control_denied action={s} id={f} reason=sandbox_placement", .{ @tagName(req.action), monitor.traceId(req.monitor_id) });
                        reportOutcome(app, agent, req.monitor_id, "Sandbox placement changed or is unavailable for this monitor.", true, null);
                        return;
                    };
                    commitScheduledAction(app, agent, req, target_every, run_cfg, now_ms);
                },
                .stream => {
                    const cmd_auth = extractCommandAuthority(outcome.execution_authority.?, .stream, req.body, null) orelse {
                        debug_trace.logf("monitor", "event=control_denied action={s} id={f} reason=authority_mismatch", .{ @tagName(req.action), monitor.traceId(req.monitor_id) });
                        reportOutcome(app, agent, req.monitor_id, "Permission check did not match this watch.", true, null);
                        return;
                    };
                    const run_cfg = buildFreshRunConfig(app, agent, arena, cmd_auth) orelse {
                        debug_trace.logf("monitor", "event=control_denied action={s} id={f} reason=sandbox_placement", .{ @tagName(req.action), monitor.traceId(req.monitor_id) });
                        reportOutcome(app, agent, req.monitor_id, "Sandbox placement changed or is unavailable for this watch.", true, null);
                        return;
                    };
                    commitStreamAction(app, agent, req, run_cfg);
                },
            }
        }

        fn checkPreconditions(app: *App, agent: *AppAgent, req: monitor.AdmissionRequest) bool {
            switch (req.action) {
                .restart => switch (agent.monitors.canRestartEnded(req)) {
                    .ok => return true,
                    .at_capacity => {
                        reportCapacityReached(app, agent, req.monitor_id);
                        return false;
                    },
                    .not_found => {
                        reportOutcome(app, agent, req.monitor_id, "Monitor is no longer in recent history.", true, null);
                        return false;
                    },
                },
                .change_interval => switch (agent.monitors.canChangeInterval(req.monitor_id)) {
                    .ok => return true,
                    .run_active => {
                        reportOutcome(app, agent, req.monitor_id, "Wait for the active check to finish before changing the interval.", true, null);
                        return false;
                    },
                    .stopping => {
                        reportOutcome(app, agent, req.monitor_id, "Wait for this monitor to finish stopping.", true, null);
                        return false;
                    },
                    .not_found => {
                        reportOutcome(app, agent, req.monitor_id, "Monitor is no longer active.", true, null);
                        return false;
                    },
                },
                .resume_stream => {
                    if (agent.monitors.canResumeStream(req.monitor_id)) return true;
                    reportOutcome(app, agent, req.monitor_id, "Watch is no longer paused.", true, null);
                    return false;
                },
                .resume_scheduled, .resume_reminder => {
                    if (agent.monitors.contains(req.monitor_id)) return true;
                    reportOutcome(app, agent, req.monitor_id, "Monitor is no longer active.", true, null);
                    return false;
                },
            }
        }

        fn callReadmission(
            app: *App,
            agent: *AppAgent,
            arena: Allocator,
            call: types.ToolCall,
            expected_placement: ?tool_admission.ExpectedPlacement,
        ) !command_admission.PermissionOutcome {
            if (comptime @hasDecl(App, "monitorStartReadmissionOutcome")) {
                return app.monitorStartReadmissionOutcome(agent, arena, call, expected_placement);
            }
            if (comptime @hasField(App, "permission_engine")) {
                return app_agent_runtime.Runtime(App).monitorStartReadmissionOutcome(app, agent, arena, call, expected_placement);
            }
            return tool_admission.monitorReadmissionHold();
        }

        fn extractCommandAuthority(
            authority: command_admission.ToolExecutionAuthority,
            expected_kind: command_environment.MonitorKind,
            expected_command: []const u8,
            expected_every: ?[]const u8,
        ) ?command_admission.CommandExecutionAuthority {
            const cmd_auth = switch (authority) {
                .run_command => |v| v,
                else => return null,
            };
            const fp = managed_execution.admittedFingerprint(cmd_auth);
            if (fp.monitor_kind != expected_kind) return null;
            if (!std.mem.eql(u8, fp.command, expected_command)) return null;
            if (expected_every) |every| {
                const fp_every = fp.monitor_every orelse return null;
                if (!std.mem.eql(u8, fp_every, every)) return null;
            }
            return cmd_auth;
        }

        pub fn buildFreshRunConfig(
            app: *App,
            agent: *AppAgent,
            arena: Allocator,
            cmd_auth: command_admission.CommandExecutionAuthority,
        ) ?monitor.RunConfigInput {
            const fp = managed_execution.admittedFingerprint(cmd_auth);
            var sandbox_ptr: ?*const sandbox_runner.Launch = null;
            if (fp.placement != .local) {
                if (comptime !@hasField(App, "sandbox_policy")) return null;
                const policy = app.sandbox_policy orelse return null;
                const workspace = if (comptime @hasField(App, "workspace_root")) app.workspace_root else fp.resolved_cwd;
                const placed = policy.place(arena, workspace, fp.command, null, null) catch return null;
                if (!command_admission.keepsPlacement(fp, placed.placement, placed.profile)) return null;
                if (placed.launch) |launch| {
                    const dup = arena.create(sandbox_runner.Launch) catch return null;
                    dup.* = sandbox_runner.duplicateLaunch(launch, arena) catch return null;
                    sandbox_ptr = dup;
                }
            }
            const session_id = if (comptime @hasField(@TypeOf(agent.*), "session_persistence")) Session.activeSessionId(agent) else null;
            return .{
                .cwd = fp.resolved_cwd,
                .environment = fp.environment,
                .authority = cmd_auth,
                .sandbox = sandbox_ptr,
                .identity = .{ .session_id = session_id },
                .shell_grant_epoch = shell_snapshot.processOwner().approvalEpoch(),
            };
        }

        fn commandOrigin(app: *App, cfg: monitor.RunConfigInput) monitor.OriginMeta {
            const fp = managed_execution.admittedFingerprint(cfg.authority);
            return .{
                .workspace_root = if (comptime @hasField(App, "workspace_root")) app.workspace_root else cfg.cwd,
                .placement = fp.placement,
                .placement_profile = fp.placement_profile,
            };
        }

        fn commitReminderAction(
            app: *App,
            agent: *AppAgent,
            req: monitor.AdmissionRequest,
            start_args_json: []const u8,
            now_ms: i64,
        ) void {
            const registry = &agent.monitors;
            switch (req.action) {
                .change_interval => {
                    const every = req.requested_every orelse return;
                    const every_ms = req.requested_every_ms orelse (monitor.schedule.parseEvery(every) catch return);
                    const applied = registry.applyAdmittedInterval(req.monitor_id, every, every_ms, now_ms, null, start_args_json) catch false;
                    if (!applied) {
                        reportOutcome(app, agent, req.monitor_id, "Could not change interval while monitor is unavailable.", true, null);
                        return;
                    }
                    debug_trace.logf("monitor", "event=interval_changed id={f} kind=reminder every={s}", .{ monitor.traceId(req.monitor_id), every });
                    const msg = fmt_rt.allocPrint(app.alloc, "Monitor {s} interval changed to {s}.", .{ req.monitor_id, every }) catch return;
                    defer app.alloc.free(msg);
                    reportOutcome(app, agent, req.monitor_id, msg, false, null);
                },
                .resume_reminder => {
                    const resumed = registry.completeResumeReminder(req.monitor_id, start_args_json, now_ms) catch false;
                    if (!resumed) {
                        reportOutcome(app, agent, req.monitor_id, "Reminder is no longer paused.", true, null);
                        return;
                    }
                    debug_trace.logf("monitor", "event=resume id={f} kind=reminder", .{monitor.traceId(req.monitor_id)});
                    const msg = fmt_rt.allocPrint(app.alloc, "Monitor {s} resumed.", .{req.monitor_id}) catch return;
                    defer app.alloc.free(msg);
                    reportOutcome(app, agent, req.monitor_id, msg, false, .stop);
                },
                .restart => {
                    if (!checkPreconditions(app, agent, req)) return;
                    const every = req.requested_every orelse req.current_every orelse return;
                    const parsed_ms = req.requested_every_ms orelse (monitor.schedule.parseEvery(every) catch return);
                    const eff_ms = monitor.effectiveIntervalMs(parsed_ms);
                    const new_id = registry.addReminderWithMeta(app.alloc, req.label, req.body, every, eff_ms, now_ms +| eff_ms, start_args_json, .{
                        .workspace_root = if (comptime @hasField(App, "workspace_root")) app.workspace_root else null,
                        .started_at_ms = now_ms,
                    }) catch |err| {
                        reportStartError(app, agent, req.monitor_id, err);
                        return;
                    };
                    defer app.alloc.free(new_id);
                    debug_trace.logf("monitor", "event=restart id={f} from_id={f} kind=reminder every={s}", .{ monitor.traceId(new_id), monitor.traceId(req.monitor_id), every });
                    const msg = fmt_rt.allocPrint(app.alloc, "Monitor {s} started.", .{new_id}) catch return;
                    defer app.alloc.free(msg);
                    reportOutcome(app, agent, req.monitor_id, msg, false, null);
                },
                .resume_stream, .resume_scheduled => {},
            }
        }

        fn commitScheduledAction(
            app: *App,
            agent: *AppAgent,
            req: monitor.AdmissionRequest,
            target_every: []const u8,
            run_cfg: monitor.RunConfigInput,
            now_ms: i64,
        ) void {
            const registry = &agent.monitors;
            switch (req.action) {
                .change_interval => {
                    const every_ms = req.requested_every_ms orelse (monitor.schedule.parseEvery(target_every) catch return);
                    const applied = registry.applyAdmittedInterval(req.monitor_id, target_every, every_ms, now_ms, run_cfg, null) catch false;
                    if (!applied) {
                        reportOutcome(app, agent, req.monitor_id, "Wait for the active check to finish before changing the interval.", true, null);
                        return;
                    }
                    debug_trace.logf("monitor", "event=interval_changed id={f} kind=scheduled_command every={s}", .{ monitor.traceId(req.monitor_id), target_every });
                    const msg = fmt_rt.allocPrint(app.alloc, "Monitor {s} interval changed to {s}.", .{ req.monitor_id, target_every }) catch return;
                    defer app.alloc.free(msg);
                    reportOutcome(app, agent, req.monitor_id, msg, false, null);
                },
                .resume_scheduled => {
                    const resumed = registry.completeResumeScheduled(req.monitor_id, run_cfg, now_ms) catch false;
                    if (!resumed) {
                        reportOutcome(app, agent, req.monitor_id, "Schedule is no longer paused.", true, null);
                        return;
                    }
                    debug_trace.logf("monitor", "event=resume id={f} kind=scheduled_command", .{monitor.traceId(req.monitor_id)});
                    const msg = fmt_rt.allocPrint(app.alloc, "Monitor {s} resumed.", .{req.monitor_id}) catch return;
                    defer app.alloc.free(msg);
                    reportOutcome(app, agent, req.monitor_id, msg, false, .stop);
                },
                .restart => {
                    if (!checkPreconditions(app, agent, req)) return;
                    if (comptime !@hasField(@TypeOf(agent.*), "managed_executions")) {
                        reportOutcome(app, agent, req.monitor_id, "Command runner is unavailable.", true, null);
                        return;
                    }
                    const parsed_ms = req.requested_every_ms orelse (monitor.schedule.parseEvery(target_every) catch return);
                    const eff_ms = monitor.effectiveIntervalMs(parsed_ms);
                    var exec_id_buf: [64]u8 = undefined;
                    const exec_id = spawnCommand(app, agent, &exec_id_buf, req.body, run_cfg, monitor.runTimeoutMs()) orelse {
                        reportOutcome(app, agent, req.monitor_id, "Could not start scheduled monitor command.", true, null);
                        return;
                    };
                    const new_id = registry.addScheduledCommandWithMeta(
                        app.alloc,
                        exec_id,
                        req.label,
                        req.body,
                        target_every,
                        eff_ms,
                        now_ms +| eff_ms,
                        req.until_pattern,
                        run_cfg,
                        commandOrigin(app, run_cfg),
                    ) catch |err| {
                        MonitorRt.stopOneBackground(&agent.managed_executions, registry.alloc, exec_id, "restart_register_failed");
                        reportStartError(app, agent, req.monitor_id, err);
                        return;
                    };
                    defer app.alloc.free(new_id);
                    debug_trace.logf("monitor", "event=restart id={f} from_id={f} kind=scheduled_command every={s}", .{ monitor.traceId(new_id), monitor.traceId(req.monitor_id), target_every });
                    const msg = fmt_rt.allocPrint(app.alloc, "Monitor {s} started.", .{new_id}) catch return;
                    defer app.alloc.free(msg);
                    reportOutcome(app, agent, req.monitor_id, msg, false, null);
                },
                .resume_stream, .resume_reminder => {},
            }
        }

        fn commitStreamAction(
            app: *App,
            agent: *AppAgent,
            req: monitor.AdmissionRequest,
            run_cfg: monitor.RunConfigInput,
        ) void {
            if (comptime !@hasField(@TypeOf(agent.*), "managed_executions")) {
                reportOutcome(app, agent, req.monitor_id, "Command runner is unavailable.", true, null);
                return;
            }
            const registry = &agent.monitors;
            switch (req.action) {
                .resume_stream => {
                    if (!registry.canResumeStream(req.monitor_id)) {
                        reportOutcome(app, agent, req.monitor_id, "Watch is no longer paused.", true, null);
                        return;
                    }
                    var exec_id_buf: [64]u8 = undefined;
                    const exec_id = spawnCommand(app, agent, &exec_id_buf, req.body, run_cfg, null) orelse {
                        reportOutcome(app, agent, req.monitor_id, "Could not start watch command.", true, null);
                        return;
                    };
                    const attached = registry.completeResumeStream(req.monitor_id, exec_id) catch false;
                    if (!attached) {
                        MonitorRt.stopOneBackground(&agent.managed_executions, registry.alloc, exec_id, "resume_stream_race");
                        reportOutcome(app, agent, req.monitor_id, "Watch is no longer paused.", true, null);
                        return;
                    }
                    debug_trace.logf("monitor", "event=resume id={f} kind=stream", .{monitor.traceId(req.monitor_id)});
                    const msg = fmt_rt.allocPrint(app.alloc, "Monitor {s} resumed.", .{req.monitor_id}) catch return;
                    defer app.alloc.free(msg);
                    reportOutcome(app, agent, req.monitor_id, msg, false, .stop);
                },
                .restart => {
                    if (!checkPreconditions(app, agent, req)) return;
                    var exec_id_buf: [64]u8 = undefined;
                    const exec_id = spawnCommand(app, agent, &exec_id_buf, req.body, run_cfg, null) orelse {
                        reportOutcome(app, agent, req.monitor_id, "Could not start watch command.", true, null);
                        return;
                    };
                    const new_id = registry.addWithMeta(app.alloc, exec_id, req.label, req.body, req.until_pattern, commandOrigin(app, run_cfg)) catch |err| {
                        MonitorRt.stopOneBackground(&agent.managed_executions, registry.alloc, exec_id, "restart_register_failed");
                        reportStartError(app, agent, req.monitor_id, err);
                        return;
                    };
                    defer app.alloc.free(new_id);
                    debug_trace.logf("monitor", "event=restart id={f} from_id={f} kind=stream", .{ monitor.traceId(new_id), monitor.traceId(req.monitor_id) });
                    const msg = fmt_rt.allocPrint(app.alloc, "Monitor {s} started.", .{new_id}) catch return;
                    defer app.alloc.free(msg);
                    reportOutcome(app, agent, req.monitor_id, msg, false, null);
                },
                .change_interval, .resume_scheduled, .resume_reminder => {},
            }
        }

        fn spawnCommand(
            app: *App,
            agent: *AppAgent,
            exec_id_buf: *[64]u8,
            command: []const u8,
            run_cfg: monitor.RunConfigInput,
            timeout_ms: ?usize,
        ) ?[]const u8 {
            const runtime = &agent.managed_executions;
            const exec_id = runtime.generatedId(exec_id_buf) catch |err| {
                debug_trace.logf("monitor", "event=control_spawn_failed err={s}", .{@errorName(err)});
                return null;
            };
            var prepared = runtime.startCaptured(app.alloc, .{
                .execution_id = exec_id,
                .command = command,
                .cwd = run_cfg.cwd,
                .environment = run_cfg.environment,
                .authority = run_cfg.authority,
                .sandbox = run_cfg.sandbox,
                .identity = run_cfg.identity,
                .max_output_bytes = monitor.max_unread_output_bytes,
                .timeout_ms = timeout_ms,
                .command_artifact_dir = run_cfg.command_artifact_dir,
                .yield_time_ms = 0,
            }) catch |err| {
                debug_trace.logf("monitor", "event=control_spawn_failed err={s}", .{@errorName(err)});
                return null;
            };
            defer prepared.deinit(app.alloc);
            runtime.cancelDelivery(exec_id, prepared.reservation_id) catch |err|
                debug_trace.logf("monitor", "event=cancel_failed exec_id={f} err={s}", .{ monitor.traceId(exec_id), @errorName(err) });
            return exec_id;
        }

        fn reportCapacityReached(app: *App, agent: *AppAgent, mon_id: []const u8) void {
            const msg = fmt_rt.allocPrint(app.alloc, "Monitor limit reached ({d}). Stop a monitor before starting another.", .{monitor.max_monitors}) catch return;
            defer app.alloc.free(msg);
            reportOutcome(app, agent, mon_id, msg, true, null);
        }

        fn reportStartError(app: *App, agent: *AppAgent, mon_id: []const u8, err: monitor.Registry.AddError) void {
            switch (err) {
                error.TooManyMonitors => reportCapacityReached(app, agent, mon_id),
                error.InvalidUntil, error.UntilTooLong => reportOutcome(app, agent, mon_id, "Monitor stop pattern is invalid.", true, null),
                error.OutOfMemory => reportOutcome(app, agent, mon_id, "Out of memory starting monitor.", true, null),
            }
        }

        fn reportOutcome(
            app: *App,
            agent: *AppAgent,
            mon_id: []const u8,
            msg: []const u8,
            is_error: bool,
            sync_action: ?monitor.menu.Action,
        ) void {
            MonitorRt.writeNotice(app, agent, .{
                .topic = "monitor",
                .tone = if (is_error) .warning else .neutral,
                .body = msg,
            }, "control_notice_failed");
            MonitorRt.applyOwnerControlFeedback(app, agent, mon_id, msg, is_error, sync_action);
        }
    };
}

const ActionTestAgent = struct {
    monitors: monitor.Registry,
    notices: std.ArrayList([]u8) = .empty,

    fn init(a: Allocator) @This() {
        return .{ .monitors = .{ .alloc = a } };
    }

    fn deinit(self: *@This(), a: Allocator) void {
        for (self.notices.items) |n| a.free(n);
        self.notices.deinit(a);
        self.monitors.deinit();
    }
};

const ActionTestApp = struct {
    alloc: Allocator,
    main_agent: ActionTestAgent,
    other_agent: ActionTestAgent,
    monitor_menu: monitor.menu.State = .{},
    mode: enum { allow, hold, throw_err } = .allow,
    readmission_calls: usize = 0,

    pub fn agent(self: *@This()) *ActionTestAgent {
        return &self.main_agent;
    }

    pub fn writeDomainNotice(self: *@This(), notice: types.SemanticNotice, _: bool) !void {
        try self.main_agent.notices.append(self.alloc, try self.alloc.dupe(u8, notice.body));
    }

    pub fn monitorStartReadmissionOutcome(
        self: *@This(),
        _: *ActionTestAgent,
        arena: Allocator,
        call: types.ToolCall,
        _: ?tool_admission.ExpectedPlacement,
    ) !command_admission.PermissionOutcome {
        self.readmission_calls += 1;
        switch (self.mode) {
            .throw_err => return error.ReadmissionUnavailable,
            .hold => return tool_admission.monitorReadmissionHold(),
            .allow => {},
        }
        const parsed = try std.json.parseFromSlice(std.json.Value, arena, call.arguments_json, .{});
        const obj = parsed.value.object;
        if (obj.get("prompt") != null) {
            return .{ .decision = .once, .execution_authority = .ordinary };
        }
        const cmd = obj.get("command").?.string;
        const every = if (obj.get("every")) |v| v.string else null;
        return .{
            .decision = .once,
            .execution_authority = .{ .run_command = .{ .shell_allowed = .{
                .fingerprint = .{
                    .command = try arena.dupe(u8, cmd),
                    .resolved_cwd = "/tmp",
                    .target_os = .linux,
                    .monitor_kind = if (every != null) .scheduled else .stream,
                    .monitor_every = if (every) |e| try arena.dupe(u8, e) else null,
                },
                .source = .session_state,
            } } },
        };
    }

    fn init(a: Allocator) @This() {
        return .{
            .alloc = a,
            .main_agent = ActionTestAgent.init(a),
            .other_agent = ActionTestAgent.init(a),
        };
    }

    fn deinit(self: *@This()) void {
        self.monitor_menu.deinit(self.alloc);
        self.main_agent.deinit(self.alloc);
        self.other_agent.deinit(self.alloc);
    }
};

fn testSchedCfg() monitor.RunConfigInput {
    return .{
        .cwd = "/tmp",
        .environment = .legacy,
        .authority = .{ .shell_allowed = .{
            .fingerprint = .{
                .command = "echo ok",
                .resolved_cwd = "/tmp",
                .target_os = .linux,
                .monitor_kind = .scheduled,
                .monitor_every = "5m",
            },
            .source = .interactive_once,
        } },
    };
}

test "monitor controls: buildStartArgsJson emits canonical JSON and permissionDenialMessage points to /permissions without recommending full-access" {
    const alloc = std.testing.allocator;
    const sched_req: monitor.AdmissionRequest = .{
        .action = .change_interval,
        .monitor_id = @constCast("mon-1"),
        .kind = .scheduled_command,
        .label = @constCast("ci"),
        .body = @constCast("echo SECRET_99"),
        .current_every = @constCast("5m"),
        .requested_every = @constCast("10m"),
        .requested_every_ms = 600_000,
        .until_pattern = @constCast("^DONE$"),
    };
    const sched_json = try buildStartArgsJson(alloc, sched_req);
    defer alloc.free(sched_json);
    try std.testing.expect(std.mem.find(u8, sched_json, "\"action\":\"start\"") != null);
    try std.testing.expect(std.mem.find(u8, sched_json, "\"every\":\"10m\"") != null);
    try std.testing.expect(std.mem.find(u8, sched_json, "\"until\":\"^DONE$\"") != null);

    for ([_]command_admission.PermissionOutcome{
        .{ .decision = .policy_denied },
        .{ .decision = .deny, .denial_reason = .review_unavailable },
        tool_admission.monitorReadmissionHold(),
    }) |outcome| {
        const msg = permissionDenialMessage(outcome);
        try std.testing.expect(std.mem.find(u8, msg, "/permissions") != null);
        try std.testing.expect(std.mem.find(u8, msg, "full-access") == null);
        try std.testing.expect(std.mem.find(u8, msg, "SECRET_99") == null);
    }
}

test "monitor controls: deferred owner-tick readmission commits controls, preserves state on denial/error, and blocks restart at capacity or inflight interval change without launch" {
    const alloc = std.testing.allocator;
    var app = ActionTestApp.init(alloc);
    defer app.deinit();

    const sched_id = try app.main_agent.monitors.addScheduledCommand(alloc, "", "ci", "echo ok", "5m", 300_000, 900_000, null, testSchedCfg());
    defer alloc.free(sched_id);
    const rem_id = try app.main_agent.monitors.addReminder(alloc, "daily", "Check PRs", "1d", 86_400_000, 900_000, null);
    defer alloc.free(rem_id);

    const Actions = Runtime(ActionTestApp);

    // 1. Denied and throwing readmission preserve 5m and do not leak.
    for ([_]@TypeOf(app.mode){ .hold, .throw_err }) |mode| {
        app.mode = mode;
        const req = try app.main_agent.monitors.requestChangeInterval(alloc, sched_id, "10m");
        defer req.deinit(alloc);
        try std.testing.expect(try app.main_agent.monitors.enqueueDeferredAction(.{ .admission = req.needs_admission }));
        Actions.drainPending(&app, &app.other_agent, 1_000_000);
        Actions.drainPending(&app, &app.main_agent, 1_000_000);
        const rows = try app.main_agent.monitors.snapshotMenuRows(alloc, null, null);
        defer {
            for (rows) |r| r.deinit(alloc);
            alloc.free(rows);
        }
        try std.testing.expectEqualStrings("5m", rows[0].every.?);
    }

    // 2. Approved change_interval updates to 10m; inflight run blocks change_interval before readmission.
    app.mode = .allow;
    const req_ok = try app.main_agent.monitors.requestChangeInterval(alloc, sched_id, "10m");
    defer req_ok.deinit(alloc);
    try std.testing.expect(try app.main_agent.monitors.enqueueDeferredAction(.{ .admission = req_ok.needs_admission }));
    Actions.drainPending(&app, &app.main_agent, 1_000_000);

    try std.testing.expect(try app.main_agent.monitors.attachScheduledExec(sched_id, "shell-running"));
    const calls_before_inflight = app.readmission_calls;
    try std.testing.expect(try app.main_agent.monitors.enqueueDeferredAction(.{ .admission = .{
        .action = .change_interval,
        .monitor_id = @constCast("mon-1"),
        .kind = .scheduled_command,
        .label = @constCast("ci"),
        .body = @constCast("echo ok"),
        .current_every = @constCast("10m"),
        .requested_every = @constCast("15m"),
        .requested_every_ms = 900_000,
    } }));
    Actions.drainPending(&app, &app.main_agent, 1_050_000);
    try std.testing.expectEqual(calls_before_inflight, app.readmission_calls);

    // 3. Restart at total capacity (running + paused == max_monitors) refuses BEFORE readmission or spawn.
    try std.testing.expect(app.main_agent.monitors.removeWithReason(rem_id, .user_stopped, null));
    const restart_req = try app.main_agent.monitors.requestRestartEnded(alloc, rem_id);
    defer restart_req.deinit(alloc);
    var id_buf: [32]u8 = undefined;
    for (1..monitor.max_monitors) |i| {
        const label = try std.mem.print(&id_buf, "fill-{d}", .{i});
        const fid = try app.main_agent.monitors.addReminder(alloc, label, "ping", "1h", 3_600_000, 5_000_000, null);
        defer alloc.free(fid);
        if (i == 1) {
            const p = try app.main_agent.monitors.pause(alloc, fid);
            defer p.deinit(alloc);
        }
    }
    const calls_before_cap = app.readmission_calls;
    try std.testing.expect(try app.main_agent.monitors.enqueueDeferredAction(.{ .admission = restart_req.needs_admission }));
    Actions.drainPending(&app, &app.main_agent, 1_100_000);
    try std.testing.expectEqual(calls_before_cap, app.readmission_calls);
    try std.testing.expect(std.mem.find(u8, app.main_agent.notices.items[app.main_agent.notices.items.len - 1], "Monitor limit reached") != null);
}
