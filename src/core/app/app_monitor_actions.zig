//! Deferred control-action execution and permission readmission for `/monitor`
//! menu controls (`change_interval`, `restart`, `resume`, and `check_now`).

const std = @import("std");
const text_utils = @import("../shared/text_utils.zig");
const command_admission = @import("../permissions/command_admission.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const fmt_rt = @import("../shared/fmt_rt.zig");
const managed_execution = @import("../execution/managed_execution.zig");
const monitor = @import("../monitor/monitor.zig");
const tool_admission = @import("../tooling/tool_admission.zig");
const types = @import("../shared/types.zig");
const app_agent_runtime = @import("app_agent_runtime.zig");
const app_monitor_runtime = @import("app_monitor_runtime.zig");
const app_session_runtime = @import("app_session_runtime.zig");

const Allocator = std.mem.Allocator;

const saved = monitor.saved;

/// A reminder's original bytes, including an omitted label, identify the
/// saved permission. An edit may change only the requested interval.
fn buildStartArgsJson(alloc: Allocator, entry: saved.Entry, new_every: ?[]const u8) ![]u8 {
    if (entry.kind != .reminder) {
        var start = entry;
        start.every = new_every orelse entry.every;
        return saved.buildCommandStartArgsJson(alloc, start);
    }
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    if (entry.start_args_json) |raw| {
        if (!saved.startArgsMatchesReminder(alloc, raw, entry)) return error.InvalidReminder;
        const interval = new_every orelse return alloc.dupe(u8, raw);
        var original = try std.json.parseFromSlice(std.json.Value, alloc, raw, .{});
        defer original.deinit();
        const every = original.value.object.getPtr("every") orelse return error.InvalidReminder;
        every.* = .{ .string = interval };
        try text_utils.writeJsonCompact(original.value, &out.writer);
    } else {
        try std.json.Stringify.value(.{
            .action = "start",
            .every = new_every orelse entry.every,
            .prompt = entry.prompt,
            .label = if (entry.label.len > 0) entry.label else null,
        }, .{ .emit_null_optional_fields = false }, &out.writer);
    }
    return out.toOwnedSlice();
}

pub const Admission = union(enum) {
    command: monitor.RunConfigInput,
    reminder: []const u8,
    refused: struct { reason: saved.PauseKind, message: []const u8 },

    fn refuse(reason: saved.PauseKind, message: []const u8) Admission {
        return .{ .refused = .{ .reason = reason, .message = message } };
    }
};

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
                    const ok = MonitorRt.spawnAndAttachScheduledRun(app, agent, registry, mon_id, launch.command, launch.run_config.toInput());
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

        /// Controls, recovery and update checks use the same unattended gate.
        /// The result borrows arena. A saved placement must still match.
        pub fn admit(app: *App, agent: *AppAgent, arena: Allocator, entry: saved.Entry, new_every: ?[]const u8) Admission {
            const args = buildStartArgsJson(arena, entry, new_every) catch
                return Admission.refuse(.uncertain, "Could not prepare monitor request.");
            const expected: ?tool_admission.ExpectedPlacement = if (entry.placement) |placement| .{
                .placement = monitor.fromSavedPlacement(placement),
                .profile = entry.placement_profile,
            } else null;
            const outcome = callReadmission(app, agent, arena, .{
                .id = entry.id,
                .name = "monitor",
                .arguments_json = args,
            }, expected) catch |err| {
                debug_trace.logf("monitor", "event=readmission_error id={f} err={s}", .{ monitor.traceId(entry.id), @errorName(err) });
                return Admission.refuse(.permission_required, "Permission check failed. No changes were applied.");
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
                .keep_paused => |reason| {
                    if (reason == .permission_required and app_agent_runtime.Runtime(App).monitorNeedsHookCheck(app)) {
                        return Admission.refuse(.hooks_required, "Ask the agent to start a new monitor so fx can check hooks.");
                    }
                    return Admission.refuse(reason, permissionDenialMessage(outcome));
                },
                .restore_active => {},
            }
            const mismatch = Admission.refuse(.permission_required, "Permission check did not match this monitor.");
            const authority = outcome.execution_authority orelse return mismatch;
            if (entry.kind == .reminder) return if (authority == .ordinary) .{ .reminder = args } else mismatch;
            if (authority != .run_command) return mismatch;
            const session_id = if (comptime @hasField(AppAgent, "session_persistence")) Session.activeSessionId(agent) else null;
            const cfg = monitor.RunConfigInput.fromAuthority(
                arena,
                authority.run_command,
                entry.command,
                new_every orelse entry.every,
                if (comptime @hasField(App, "workspace_root")) app.workspace_root else managed_execution.admittedFingerprint(authority.run_command).resolved_cwd,
                if (comptime @hasField(App, "sandbox_policy")) app.sandbox_policy else null,
                .{ .session_id = session_id },
                null,
            ) catch |err| switch (err) {
                error.AuthorityMismatch => return mismatch,
                else => return Admission.refuse(.permission_required, "Sandbox placement changed or is unavailable for this monitor."),
            };
            return .{ .command = cfg };
        }

        fn executeAdmissionAction(app: *App, agent: *AppAgent, req: monitor.AdmissionRequest, now_ms: i64) void {
            if (!checkPreconditions(app, agent, req)) return;
            var storage = std.heap.ArenaAllocator.init(app.alloc);
            defer storage.deinit();
            const result = admit(app, agent, storage.allocator(), req.definition(), req.requested_every);
            if (result == .refused) {
                debug_trace.logf("monitor", "event=control_denied action={s} id={f} reason={s}", .{ @tagName(req.action), monitor.traceId(req.monitor_id), @tagName(result.refused.reason) });
                return reportOutcome(app, agent, req.monitor_id, result.refused.message, true, null);
            }
            switch (req.action) {
                .change_interval => {
                    const every = req.requested_every orelse return;
                    const ms = req.requested_every_ms orelse return;
                    const applied = agent.monitors.applyAdmittedInterval(
                        req.monitor_id,
                        every,
                        ms,
                        now_ms,
                        if (result == .command) result.command else null,
                        if (result == .reminder) result.reminder else null,
                    ) catch false;
                    if (!applied) return reportOutcome(app, agent, req.monitor_id, "Could not change interval while monitor is unavailable.", true, null);
                    debug_trace.logf("monitor", "event=interval_changed id={f} kind={s} every={s}", .{ monitor.traceId(req.monitor_id), @tagName(req.kind), every });
                    const msg = fmt_rt.allocPrint(app.alloc, "Monitor {s} interval changed to {s}.", .{ req.monitor_id, every }) catch return;
                    defer app.alloc.free(msg);
                    reportOutcome(app, agent, req.monitor_id, msg, false, null);
                },
                .@"resume", .restart => startAdmitted(app, agent, req, result, now_ms),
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
                .@"resume" => {
                    if (agent.monitors.canResume(req)) return true;
                    reportOutcome(app, agent, req.monitor_id, "Monitor changed or is no longer paused.", true, null);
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

        fn startAdmitted(app: *App, agent: *AppAgent, req: monitor.AdmissionRequest, admission: Admission, now_ms: i64) void {
            if (!checkPreconditions(app, agent, req)) return;
            const registry = &agent.monitors;
            if (comptime !@hasField(AppAgent, "managed_executions")) {
                if (req.kind == .scheduled_command and req.action == .restart) return reportOutcome(app, agent, req.monitor_id, "Command runner is unavailable.", true, null);
            }
            var id_buf: [64]u8 = undefined;
            var definition = req.definition();
            if (comptime @hasField(App, "workspace_root")) definition.workspace_root = app.workspace_root;
            const input: monitor.Registry.StartInput = switch (req.kind) {
                .reminder => .{ .reminder = admission.reminder },
                .scheduled_command => .{ .scheduled_command = admission.command },
                .stream => blk: {
                    if (comptime !@hasField(AppAgent, "managed_executions"))
                        return reportOutcome(app, agent, req.monitor_id, "Command runner is unavailable.", true, null);
                    const cfg = admission.command;
                    definition.workspace_root = definition.workspace_root orelse cfg.cwd;
                    const fp = managed_execution.admittedFingerprint(cfg.authority);
                    definition.placement = monitor.toSavedPlacement(fp.placement);
                    definition.placement_profile = fp.placement_profile;
                    const exec_id = monitor.launchCommand(&agent.managed_executions, app.alloc, &id_buf, req.body, cfg, .{}) catch |err| {
                        debug_trace.logf("monitor", "event=control_spawn_failed err={s}", .{@errorName(err)});
                        return reportOutcome(app, agent, req.monitor_id, "Could not start watch command.", true, null);
                    };
                    break :blk .{ .stream = exec_id };
                },
            };
            var attached = false;
            defer if (comptime @hasField(AppAgent, "managed_executions")) {
                if (!attached and input == .stream) MonitorRt.stopOneBackground(&agent.managed_executions, registry.alloc, input.stream, "monitor_attach_failed");
            };
            if (req.action == .@"resume") {
                attached = registry.completeResume(req, input, now_ms) catch false;
                if (!attached) return reportOutcome(app, agent, req.monitor_id, "Monitor changed or is no longer paused.", true, null);
                debug_trace.logf("monitor", "event=resume id={f} kind={s}", .{ monitor.traceId(req.monitor_id), @tagName(req.kind) });
                const msg = fmt_rt.allocPrint(app.alloc, "Monitor {s} resumed.", .{req.monitor_id}) catch return;
                defer app.alloc.free(msg);
                return reportOutcome(app, agent, req.monitor_id, msg, false, .stop);
            }
            const id = registry.start(app.alloc, definition, input, now_ms) catch |err|
                return reportStartError(app, agent, req.monitor_id, err);
            defer app.alloc.free(id);
            attached = true;
            // A restarted schedule runs now, after saving the same pending
            // state as an ordinary check. Resume waits for the next tick.
            if (input == .scheduled_command) {
                if (comptime @hasField(AppAgent, "managed_executions")) {
                    if (!MonitorRt.spawnAndAttachScheduledRun(app, agent, registry, id, req.body, input.scheduled_command)) {
                        _ = registry.remove(id);
                        return reportOutcome(app, agent, req.monitor_id, "Could not start scheduled monitor command.", true, null);
                    }
                }
            }
            debug_trace.logf("monitor", "event=restart id={f} from_id={f} kind={s}", .{ monitor.traceId(id), monitor.traceId(req.monitor_id), @tagName(req.kind) });
            const msg = fmt_rt.allocPrint(app.alloc, "Monitor {s} started.", .{id}) catch return;
            defer app.alloc.free(msg);
            reportOutcome(app, agent, req.monitor_id, msg, false, null);
        }

        fn reportCapacityReached(app: *App, agent: *AppAgent, mon_id: []const u8) void {
            const msg = fmt_rt.allocPrint(app.alloc, "Monitor limit reached ({d}). Stop a monitor before starting another.", .{monitor.max_monitors}) catch return;
            defer app.alloc.free(msg);
            reportOutcome(app, agent, mon_id, msg, true, null);
        }

        fn reportStartError(app: *App, agent: *AppAgent, mon_id: []const u8, err: monitor.Registry.AddError) void {
            switch (err) {
                error.TooManyMonitors => reportCapacityReached(app, agent, mon_id),
                error.InvalidSchedule => reportOutcome(app, agent, mon_id, "Monitor interval is invalid.", true, null),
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
    const sched_json = try buildStartArgsJson(alloc, sched_req.definition(), sched_req.requested_every);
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

test "monitor controls: a queued resume only applies to the exact paused definition" {
    const alloc = std.testing.allocator;
    var app = ActionTestApp.init(alloc);
    defer app.deinit();
    const registry = &app.main_agent.monitors;
    const id = try registry.addReminder(alloc, "daily", "Check PRs", "1d", 86_400_000, 900_000, null);
    defer alloc.free(id);
    try std.testing.expectEqual(monitor.PauseResult.paused, try registry.pause(alloc, id));
    const request = try registry.requestResume(alloc, id);
    defer request.deinit(alloc);
    try std.testing.expect(try registry.enqueueDeferredAction(.{ .admission = request.needs_admission }));
    const changed =
        \\{"action":"start","prompt":"Check PRs","every":"2h"}
    ;
    try std.testing.expect(try registry.applyAdmittedInterval(id, "2h", 7_200_000, 0, null, changed));
    Runtime(ActionTestApp).drainPending(&app, &app.main_agent, 1000);
    const rows = try registry.snapshotMenuRows(alloc, null, null);
    defer {
        for (rows) |row| row.deinit(alloc);
        alloc.free(rows);
    }
    try std.testing.expectEqual(monitor.Status.paused, rows[0].status);
    try std.testing.expectEqualStrings("2h", rows[0].every.?);
    try std.testing.expectEqual(0, app.readmission_calls);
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
