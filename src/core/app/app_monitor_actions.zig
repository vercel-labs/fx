//! Deferred control-action execution and permission readmission for `/monitor`
//! menu controls (`resume`, `check_now`, and `confirm_stop`).

const std = @import("std");
const command_admission = @import("../permissions/command_admission.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const managed_execution = @import("../execution/managed_execution.zig");
const monitor = @import("../monitor/monitor.zig");
const tool_admission = @import("../tooling/tool_admission.zig");
const types = @import("../shared/types.zig");
const app_agent_runtime = @import("app_agent_runtime.zig");
const app_monitor_runtime = @import("app_monitor_runtime.zig");
const app_session_runtime = @import("app_session_runtime.zig");

const Allocator = std.mem.Allocator;

const saved = monitor.saved;

const stale_resume_msg = "Monitor changed or is no longer paused.";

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
                    .admission => |req| executeResume(app, agent, req, now_ms),
                }
            }
        }

        fn executeCheckNow(app: *App, agent: *AppAgent, mon_id: []const u8) void {
            const registry = &agent.monitors;
            var res = registry.beginCheckNow(app.alloc, mon_id) catch |err| {
                debug_trace.logf("monitor", "event=check_now_failed id={s} err={t}", .{ monitor.traceId(mon_id), err });
                return reportOutcome(app, agent, mon_id, "Could not start check.", true, null);
            };
            defer res.deinit(app.alloc);
            switch (res) {
                .launch => |*launch| {
                    if (comptime !@hasField(AppAgent, "managed_executions")) {
                        return reportOutcome(app, agent, mon_id, "Command runner is unavailable.", true, null);
                    }
                    if (MonitorRt.schedulePolicyDenialReason(app, agent, launch.command, &launch.run_config)) |reason| {
                        MonitorRt.revokeAndPost(app, agent, registry, mon_id, reason, true);
                        return reportParts(app, agent, mon_id, &.{ "Monitor ", mon_id, " stopped: ", reason, "." }, true, null);
                    }
                    const ok = MonitorRt.spawnAndAttachScheduledRun(app, agent, registry, mon_id, launch.command, launch.until, launch.run_config.toInput());
                    if (ok) debug_trace.logf("monitor", "event=check_now id={s}", .{monitor.traceId(mon_id)});
                    const prefix: []const u8 = if (ok) "Check started for " else "Could not start check for ";
                    reportParts(app, agent, mon_id, &.{ prefix, mon_id, "." }, !ok, null);
                },
                .stopping => reportOutcome(app, agent, mon_id, "Wait for this monitor to finish stopping.", true, null),
                .already_running, .paused, .not_found, .not_scheduled, .missing_run_config => {
                    const parts: [2][]const u8 = switch (res) {
                        .already_running => .{ "A check for ", " is already running." },
                        .paused => .{ "Resume ", " before checking now." },
                        else => .{ "Cannot run check now for ", "." },
                    };
                    reportParts(app, agent, mon_id, &.{ parts[0], mon_id, parts[1] }, true, null);
                },
            }
        }

        /// Controls, recovery and update checks use the same unattended gate.
        /// The result borrows arena. A saved placement must still match.
        pub fn admit(app: *App, agent: *AppAgent, arena: Allocator, entry: saved.Entry) Admission {
            const args = saved.buildStartArgsJson(arena, entry) catch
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
                debug_trace.logf("monitor", "event=readmission_error id={s} err={t}", .{ monitor.traceId(entry.id), err });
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
                entry.every,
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

        fn executeResume(app: *App, agent: *AppAgent, req: monitor.AdmissionRequest, now_ms: i64) void {
            const registry = &agent.monitors;
            if (!registry.canResume(req)) {
                return reportOutcome(app, agent, req.monitor_id, stale_resume_msg, true, null);
            }
            var storage = std.heap.ArenaAllocator.init(app.alloc);
            defer storage.deinit();
            const result = admit(app, agent, storage.allocator(), req.definition());
            if (result == .refused) {
                debug_trace.logf("monitor", "event=control_denied action=resume id={s} reason={t}", .{ monitor.traceId(req.monitor_id), result.refused.reason });
                return reportOutcome(app, agent, req.monitor_id, result.refused.message, true, null);
            }
            if (!registry.canResume(req)) {
                return reportOutcome(app, agent, req.monitor_id, stale_resume_msg, true, null);
            }
            var id_buf: [64]u8 = undefined;
            const input: monitor.Registry.StartInput = switch (req.kind) {
                .reminder => .{ .reminder = result.reminder },
                .scheduled_command => .{ .scheduled_command = result.command },
                .stream => blk: {
                    if (comptime !@hasField(AppAgent, "managed_executions"))
                        return reportOutcome(app, agent, req.monitor_id, "Command runner is unavailable.", true, null);
                    const exec_id = monitor.launchCommand(&agent.managed_executions, app.alloc, &id_buf, req.body, result.command, .{ .output = .{ .registry = registry, .id = req.monitor_id, .until = req.until_pattern } }) catch |err| {
                        debug_trace.logf("monitor", "event=control_spawn_failed err={t}", .{err});
                        return reportOutcome(app, agent, req.monitor_id, "Could not start watch command.", true, null);
                    };
                    break :blk .{ .stream = exec_id };
                },
            };
            var attached = false;
            defer if (comptime @hasField(AppAgent, "managed_executions")) {
                if (!attached and input == .stream) MonitorRt.stopOneBackground(&agent.managed_executions, registry.alloc, input.stream, "monitor_attach_failed");
            };
            attached = registry.completeResume(req, input, now_ms) catch false;
            if (!attached) return reportOutcome(app, agent, req.monitor_id, stale_resume_msg, true, null);
            debug_trace.logf("monitor", "event=resume id={s} kind={t}", .{ monitor.traceId(req.monitor_id), req.kind });
            reportParts(app, agent, req.monitor_id, &.{ "Monitor ", req.monitor_id, " resumed." }, false, .stop);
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

        noinline fn reportParts(
            app: *App,
            agent: *AppAgent,
            mon_id: []const u8,
            parts: []const []const u8,
            is_error: bool,
            sync_action: ?monitor.menu.Action,
        ) void {
            const msg = std.mem.concat(app.alloc, u8, parts) catch return;
            defer app.alloc.free(msg);
            reportOutcome(app, agent, mon_id, msg, is_error, sync_action);
        }

        noinline fn reportOutcome(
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
    remove_on_readmission_id: ?[]const u8 = null,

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
        if (self.remove_on_readmission_id) |remove_id| {
            self.remove_on_readmission_id = null;
            _ = self.main_agent.monitors.remove(remove_id);
        }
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

fn findRow(rows: []const monitor.menu.Row, id: []const u8) ?monitor.menu.Row {
    for (rows) |row| {
        if (std.mem.eql(u8, row.id, id)) return row;
    }
    return null;
}

test "monitor controls: buildStartArgsJson emits canonical JSON and permissionDenialMessage points to /permissions without recommending full-access" {
    const alloc = std.testing.allocator;
    const sched_req: monitor.AdmissionRequest = .{
        .monitor_id = "mon-1",
        .kind = .scheduled_command,
        .label = "ci",
        .body = "echo SECRET_99",
        .current_every = "5m",
        .until_pattern = "^DONE$",
    };
    const sched_json = try saved.buildStartArgsJson(alloc, sched_req.definition());
    defer alloc.free(sched_json);
    try std.testing.expect(std.mem.find(u8, sched_json, "\"action\":\"start\"") != null);
    try std.testing.expect(std.mem.find(u8, sched_json, "\"every\":\"5m\"") != null);
    try std.testing.expect(std.mem.find(u8, sched_json, "\"until\":\"^DONE$\"") != null);

    const rem_req: monitor.AdmissionRequest = .{
        .monitor_id = "mon-2",
        .kind = .reminder,
        .label = "daily",
        .body = "Check PRs",
        .current_every = "1d",
    };
    const rem_json = try saved.buildStartArgsJson(alloc, rem_req.definition());
    defer alloc.free(rem_json);
    try std.testing.expectEqualStrings("{\"action\":\"start\",\"every\":\"1d\",\"prompt\":\"Check PRs\",\"label\":\"daily\"}", rem_json);

    const saved_raw = "{\"action\":\"start\",\"prompt\":\"Check PRs\",\"every\":\"1d\"}";
    var with_saved = rem_req.definition();
    with_saved.start_args_json = saved_raw;
    const kept_json = try saved.buildStartArgsJson(alloc, with_saved);
    defer alloc.free(kept_json);
    try std.testing.expectEqualStrings(saved_raw, kept_json);

    var tampered = rem_req.definition();
    tampered.start_args_json = "{\"action\":\"start\",\"prompt\":\"Other\",\"every\":\"1d\"}";
    try std.testing.expectError(error.InvalidReminder, saved.buildStartArgsJson(alloc, tampered));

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
    try std.testing.expect(std.mem.find(u8, permissionDenialMessage(.{ .decision = .deny, .tool_failure = "bad" }), "invalid") != null);
}

test "monitor controls: a queued resume only applies to the exact paused definition" {
    const alloc = std.testing.allocator;
    var app = ActionTestApp.init(alloc);
    defer app.deinit();
    const registry = &app.main_agent.monitors;
    const id = try registry.addReminder(alloc, "daily", "Check PRs", "1d", 86_400_000, 900_000, null);
    defer alloc.free(id);

    try std.testing.expect((try registry.queueResume(id)) == .not_paused);
    try std.testing.expect((try registry.queueResume("mon-999")) == .not_found);

    const paused = try registry.pause(alloc, id);
    defer paused.deinit(alloc);
    try std.testing.expectEqual(monitor.PauseResult.paused, paused);

    try std.testing.expect((try registry.queueResume(id)) == .queued);
    try std.testing.expect((try registry.queueResume(id)) == .already_queued);

    var first = registry.drainDeferredActions();
    defer first.deinit();
    const request = first.items()[0].admission;
    try std.testing.expectEqual(monitor.QueueResumeResult.queued, try registry.queueResume(id));
    var mismatched_every = request;
    mismatched_every.current_every = "2h";
    try std.testing.expect(!registry.canResume(mismatched_every));
    try std.testing.expect(!(try registry.completeResume(mismatched_every, .{ .reminder = "{\"action\":\"start\",\"every\":\"2h\",\"prompt\":\"Check PRs\"}" }, 1000)));
    var mismatched_body = request;
    mismatched_body.body = "Other";
    try std.testing.expect(!registry.canResume(mismatched_body));

    // Unpausing before drain makes the queued resume stale before readmission runs.
    try std.testing.expect(try registry.completeResume(
        request,
        .{ .reminder = "{\"action\":\"start\",\"every\":\"1d\",\"prompt\":\"Check PRs\",\"label\":\"daily\"}" },
        500,
    ));
    Runtime(ActionTestApp).drainPending(&app, &app.main_agent, 1000);
    try std.testing.expectEqual(0, app.readmission_calls);
    try std.testing.expectEqualStrings(stale_resume_msg, app.main_agent.notices.items[app.main_agent.notices.items.len - 1]);

    // Removing the monitor during readmission is caught by the pre-launch stale guard.
    const repaused = try registry.pause(alloc, id);
    defer repaused.deinit(alloc);
    try std.testing.expectEqual(monitor.PauseResult.paused, repaused);
    try std.testing.expect((try registry.queueResume(id)) == .queued);
    app.remove_on_readmission_id = id;
    Runtime(ActionTestApp).drainPending(&app, &app.main_agent, 2000);
    try std.testing.expectEqual(1, app.readmission_calls);
    try std.testing.expectEqualStrings(stale_resume_msg, app.main_agent.notices.items[app.main_agent.notices.items.len - 1]);
}

test "monitor controls: deferred owner-tick readmission commits resume and preserves paused state on denial or error" {
    const alloc = std.testing.allocator;
    var app = ActionTestApp.init(alloc);
    defer app.deinit();

    const sched_id = try app.main_agent.monitors.addScheduledCommand(alloc, "", "ci", "echo ok", "5m", 300_000, 900_000, null, testSchedCfg());
    defer alloc.free(sched_id);
    const rem_id = try app.main_agent.monitors.addReminder(alloc, "daily", "Check PRs", "1d", 86_400_000, 900_000, null);
    defer alloc.free(rem_id);

    const p_sched = try app.main_agent.monitors.pause(alloc, sched_id);
    defer p_sched.deinit(alloc);
    try std.testing.expectEqual(monitor.PauseResult.paused, p_sched);
    const p_rem = try app.main_agent.monitors.pause(alloc, rem_id);
    defer p_rem.deinit(alloc);
    try std.testing.expectEqual(monitor.PauseResult.paused, p_rem);

    const Actions = Runtime(ActionTestApp);

    // 1. Denied and throwing readmission preserve paused state on the owner tick and do not leak.
    for ([_]@TypeOf(app.mode){ .hold, .throw_err }) |mode| {
        app.mode = mode;
        try std.testing.expect((try app.main_agent.monitors.queueResume(sched_id)) == .queued);
        const calls_before = app.readmission_calls;
        Actions.drainPending(&app, &app.other_agent, 1_000_000);
        try std.testing.expectEqual(calls_before, app.readmission_calls);
        Actions.drainPending(&app, &app.main_agent, 1_000_000);
        try std.testing.expectEqual(calls_before + 1, app.readmission_calls);
        const rows = try app.main_agent.monitors.snapshotMenuRows(alloc, null, null);
        defer {
            for (rows) |r| r.deinit(alloc);
            alloc.free(rows);
        }
        const sched_row = findRow(rows, sched_id).?;
        try std.testing.expectEqual(monitor.Status.paused, sched_row.status);
        try std.testing.expectEqualStrings("5m", sched_row.every.?);
    }

    // 2. Approved deferred resumes transition paused command and reminder back to running.
    app.mode = .allow;
    try std.testing.expect((try app.main_agent.monitors.queueResume(sched_id)) == .queued);
    try std.testing.expect((try app.main_agent.monitors.queueResume(rem_id)) == .queued);
    Actions.drainPending(&app, &app.main_agent, 1_050_000);

    const rows = try app.main_agent.monitors.snapshotMenuRows(alloc, null, null);
    defer {
        for (rows) |r| r.deinit(alloc);
        alloc.free(rows);
    }
    try std.testing.expectEqual(monitor.Status.running, findRow(rows, sched_id).?.status);
    try std.testing.expectEqual(monitor.Status.running, findRow(rows, rem_id).?.status);

    // 3. Running monitors cannot queue resume and do not trigger readmission.
    const calls_after = app.readmission_calls;
    try std.testing.expect((try app.main_agent.monitors.queueResume(sched_id)) == .not_paused);
    Actions.drainPending(&app, &app.main_agent, 1_100_000);
    try std.testing.expectEqual(calls_after, app.readmission_calls);
}
