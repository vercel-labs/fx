//! Deferred control-action execution and permission readmission for `/monitor`
//! menu controls (`resume`, `check_now`, and `confirm_stop`).

const std = @import("std");
const agents = @import("../agents/agents.zig");
const approval_prompt = @import("../permissions/approval_prompt.zig");
const command_admission = @import("../permissions/command_admission.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const managed_execution = @import("../execution/managed_execution.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const monitor = @import("../monitor/monitor.zig");
const permission_request = @import("../permissions/permission_request.zig");
const session_permission_state = @import("../permissions/session_permission_state.zig");
const tool_admission = @import("../tooling/tool_admission.zig");
const types = @import("../shared/types.zig");
const app_agent_runtime = @import("app_agent_runtime.zig");
const app_monitor_runtime = @import("app_monitor_runtime.zig");
const app_session_runtime = @import("app_session_runtime.zig");
const review_job = @import("app_monitor_review_job.zig");
const text_utils = @import("../shared/text_utils.zig");

const Allocator = std.mem.Allocator;
const permission_auto_classifier = @import("../permissions/auto_classifier.zig");
const test_builtin_tools = if (@import("builtin").is_test) @import("../../builtins/tools.zig") else struct {};

const saved = monitor.saved;

const stale_resume_msg = "Monitor changed or is no longer paused.";
const resume_cancelled_msg = "Resume cancelled.";
const resume_replaced_msg = "Resume cancelled: another approval is waiting.";
const answer_open_approval_msg = "Answer the open approval first.";
const approval_changed_msg = "Monitor or its permission changed. Try Resume again.";
const checking_review_msg = "Checking permission with the safety review...";
/// The reason a restored monitor shows while its safety review runs.
pub const review_pending_reason = "checking permission with the safety review";
/// Room for a review's reason in a prompt's explanation, which holds 256 bytes.
const max_review_reason_bytes: usize = 240;

pub const Admission = union(enum) {
    command: monitor.RunConfigInput,
    reminder: []const u8,
    refused: struct {
        reason: saved.PauseKind,
        message: []const u8,
        /// Only the person's approval is missing, so the Resume control may
        /// ask for it (`Runtime.askToResume`).
        person_may_approve: bool = false,
        /// Auto mode found no rule for the monitor, so only the safety
        /// review, run off the loop, can decide (`Runtime.startReview`).
        review_may_decide: bool = false,
    },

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
                    .admission => |req| executeResume(app, agent, req, now_ms, true),
                    .review => |req| {
                        if (!startReview(app, agent, req, .restore)) holdAfterReview(app, agent, req, .restore, defaultHoldReason());
                    },
                }
            }
            takeReviews(app, agent, now_ms);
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
            return admitWith(app, agent, arena, entry, null);
        }

        /// `admit`, or, with `approved`, the gate after the person answered
        /// Yes once to that exact resume question.
        fn admitWith(
            app: *App,
            agent: *AppAgent,
            arena: Allocator,
            entry: saved.Entry,
            approved: ?permission_request.PermissionRequest,
        ) Admission {
            const args = saved.buildStartArgsJson(arena, entry) catch
                return Admission.refuse(.uncertain, "Could not prepare monitor request.");
            const call: types.ToolCall = .{ .id = entry.id, .name = "monitor", .arguments_json = args };
            const outcome_or_err = if (approved) |question|
                callApprovedReadmission(app, agent, arena, call, expectedPlacement(entry), question)
            else
                callReadmission(app, agent, arena, call, expectedPlacement(entry));
            const outcome = outcome_or_err catch |err| {
                debug_trace.logf("monitor", "event=readmission_error id={s} err={t}", .{ monitor.traceId(entry.id), err });
                return Admission.refuse(.permission_required, "Permission check failed. No changes were applied.");
            };
            return admissionFrom(app, agent, arena, entry, args, outcome, if (approved != null) .person else .unattended);
        }

        /// Which check made a permission outcome: the unattended readmission,
        /// the person's Yes to the resume question, or the auto-mode review.
        const Check = enum { unattended, person, review };

        /// What `outcome` lets `entry` do: run under its authority, or stay
        /// paused and why. The result borrows `arena`, `args`, and `outcome`.
        fn admissionFrom(
            app: *App,
            agent: *AppAgent,
            arena: Allocator,
            entry: saved.Entry,
            args: []const u8,
            outcome: command_admission.PermissionOutcome,
            check: Check,
        ) Admission {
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
                    const asks = reason == .permission_required and outcome.decision == .permission_required;
                    if (asks and check == .person) return Admission.refuse(reason, approval_changed_msg);
                    var refused = Admission.refuse(reason, permissionDenialMessage(outcome));
                    refused.refused.person_may_approve = asks and check == .unattended;
                    refused.refused.review_may_decide = check == .unattended and
                        outcome.denial_reason == .review_unavailable and
                        outcome.auto_review_failure == .reviewer_unconfigured;
                    return refused;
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

        fn expectedPlacement(entry: saved.Entry) ?tool_admission.ExpectedPlacement {
            const placement = entry.placement orelse return null;
            return .{ .placement = monitor.fromSavedPlacement(placement), .profile = entry.placement_profile };
        }

        /// A menu Resume. Where only the person's approval is missing, and
        /// `may_ask`, it asks for it instead of refusing.
        fn executeResume(app: *App, agent: *AppAgent, req: monitor.AdmissionRequest, now_ms: i64, may_ask: bool) void {
            const registry = &agent.monitors;
            if (!registry.canResume(req)) {
                return reportOutcome(app, agent, req.monitor_id, stale_resume_msg, true, null);
            }
            var storage = std.heap.ArenaAllocator.init(app.alloc);
            defer storage.deinit();
            const result = admit(app, agent, storage.allocator(), req.definition());
            if (result == .refused) {
                if (may_ask and result.refused.person_may_approve and askToResume(app, agent, storage.allocator(), req, null)) return;
                if (may_ask and result.refused.review_may_decide and startReview(app, agent, req, .resume_control)) {
                    MonitorRt.applyOwnerControlFeedback(app, agent, req.monitor_id, checking_review_msg, false, null);
                    return;
                }
                debug_trace.logf("monitor", "event=control_denied action=resume id={s} reason={t}", .{ monitor.traceId(req.monitor_id), result.refused.reason });
                return reportOutcome(app, agent, req.monitor_id, result.refused.message, true, null);
            }
            finishResume(app, agent, req, result, now_ms);
        }

        /// Starts `req` again under the authority `result` carries, if it is
        /// still the same paused monitor.
        fn finishResume(app: *App, agent: *AppAgent, req: monitor.AdmissionRequest, result: Admission, now_ms: i64) void {
            const registry = &agent.monitors;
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

        /// Shows the approval a fresh start of `req` asks, in the panel tool
        /// approvals use, and holds `req` until the person answers it. False
        /// when it asked nothing, so the caller reports the refusal.
        fn askToResume(app: *App, agent: *AppAgent, arena: Allocator, req: monitor.AdmissionRequest, explanation: ?[]const u8) bool {
            if (comptime !@hasField(AppAgent, "approval_prompt")) return false;
            const registry = &agent.monitors;
            const prompt: *approval_prompt.ApprovalPrompt = &agent.approval_prompt;
            if (registry.resumeApprovalId()) |open_id| {
                if (prompt.monitor_resume and prompt.request.?.id == open_id) {
                    reportOutcome(app, agent, req.monitor_id, answer_open_approval_msg, true, null);
                    return true;
                }
                // The prompt that asked it was cleared or replaced without an answer.
                freeMonitorId(registry, registry.dropResumeApproval(open_id, .stale) catch null);
            }
            // Another approval waits on the person; it keeps the panel.
            if (prompt.isActive()) return false;
            const entry = req.definition();
            const args = saved.buildStartArgsJson(arena, entry) catch return false;
            const call: types.ToolCall = .{ .id = entry.id, .name = "monitor", .arguments_json = args };
            const question = callResumeQuestion(app, agent, arena, call, expectedPlacement(entry)) catch |err| {
                debug_trace.logf("monitor", "event=resume_question_failed id={s} err={t}", .{ monitor.traceId(req.monitor_id), err });
                return false;
            };
            var shown = switch (question) {
                .ask => |asked| asked,
                .outcome => return false,
            };
            shown.id = debug_trace.nextStepId();
            shown.origin = .active_session;
            shown.amendment_allowed = false;
            shown.confirmation_only = false;
            if (explanation) |why| shown.explanation = why;
            const held = registry.holdResumeApproval(shown.id, req) catch false;
            if (!held) return false;
            prompt.syncMonitorResume(app.alloc, shown) catch |err| {
                debug_trace.logf("monitor", "event=resume_question_failed id={s} err={t}", .{ monitor.traceId(req.monitor_id), err });
                freeMonitorId(registry, registry.dropResumeApproval(shown.id, .stale) catch null);
                return false;
            };
            showNewApprovalPrompt(app);
            debug_trace.logf("monitor", "event=resume_approval_shown id={s} request={d}", .{ monitor.traceId(req.monitor_id), shown.id });
            MonitorRt.applyOwnerControlFeedback(app, agent, req.monitor_id, "Waiting for your approval.", false, null);
            return true;
        }

        /// Starts the auto-mode safety review of paused monitor `req` off the
        /// loop (`app_monitor_review_job.zig`); its result arrives on a later
        /// tick (`takeReviews`). One review per monitor at a time: true, and
        /// nothing new, while one runs. False when no review can decide.
        fn startReview(app: *App, agent: *AppAgent, req: monitor.AdmissionRequest, origin: review_job.Origin) bool {
            if (comptime !@hasDecl(App, "prepareMonitorReview")) return false;
            const registry = &agent.monitors;
            if (reviewRunning(registry, req.monitor_id)) return true;
            const job = review_job.Job.create(app.alloc, origin, registry.conversation) catch return false;
            var started = false;
            defer if (!started) job.destroy();
            const arena = job.arenaAllocator();
            job.req = req.clone(arena) catch return false;
            const entry = job.req.definition();
            job.call = .{
                .id = job.req.monitor_id,
                .name = "monitor",
                .arguments_json = saved.buildStartArgsJson(arena, entry) catch return false,
            };
            const setup = (app.prepareMonitorReview(agent, arena, expectedPlacement(entry), &job.cancel) catch |err| {
                debug_trace.logf("monitor", "event=review_not_started id={s} err={t}", .{ monitor.traceId(req.monitor_id), err });
                return false;
            }) orelse return false;
            job.input = setup.input;
            job.review = setup.review;
            job.authority = tool_admission.monitorAuthorityStamp(setup.input);
            registry.holdReview(job.task()) catch return false;
            job.start() catch |err| {
                _ = registry.releaseReview(job);
                debug_trace.logf("monitor", "event=review_not_started id={s} err={t}", .{ monitor.traceId(req.monitor_id), err });
                return false;
            };
            started = true;
            debug_trace.logf("monitor", "event=review_started id={s} origin={t}", .{ monitor.traceId(req.monitor_id), origin });
            return true;
        }

        fn authorityStamp(app: *App, agent: *AppAgent) ?u64 {
            if (comptime @hasDecl(App, "monitorAuthorityStamp")) return app.monitorAuthorityStamp(agent) catch null;
            if (comptime @hasField(App, "permission_engine")) {
                return app_agent_runtime.Runtime(App).monitorAuthorityStamp(app, agent) catch null;
            }
            return null;
        }

        /// Every task the registry holds is a `review_job.Job` (`startReview`).
        fn reviewRunning(registry: *monitor.Registry, mon_id: []const u8) bool {
            for (registry.review_tasks.items) |task| {
                const job: *review_job.Job = @ptrCast(@alignCast(task.context));
                if (!job.cancelled() and std.mem.eql(u8, job.req.monitor_id, mon_id)) return true;
            }
            return false;
        }

        /// Takes each finished review and applies its result on the owner's
        /// tick, then frees it.
        fn takeReviews(app: *App, agent: *AppAgent, now_ms: i64) void {
            const registry = &agent.monitors;
            var index: usize = 0;
            while (index < registry.review_tasks.items.len) {
                const job: *review_job.Job = @ptrCast(@alignCast(registry.review_tasks.items[index].context));
                if (!job.finished()) {
                    index += 1;
                    continue;
                }
                _ = registry.releaseReview(job);
                defer job.destroy();
                if (job.cancelled()) {
                    debug_trace.logf("monitor", "event=review_dropped id={s} reason=cancelled", .{monitor.traceId(job.req.monitor_id)});
                    continue;
                }
                applyReview(app, agent, job, now_ms);
            }
        }

        /// A clear resumes the monitor with the same ID and progress. A
        /// caution, missing evidence, or an unavailable review keeps it
        /// paused with that reason, and a Resume then asks the person. A
        /// result for a monitor that changed, stopped, or belongs to another
        /// conversation runs nothing (`tests/tla/monitor/MonitorRecovery.tla`
        /// ResumeOnlyWithAuthority).
        fn applyReview(app: *App, agent: *AppAgent, job: *review_job.Job, now_ms: i64) void {
            const registry = &agent.monitors;
            const req = job.req;
            if (job.conversation != registry.conversation or !registry.canResume(req)) {
                debug_trace.logf("monitor", "event=review_dropped id={s} reason=stale", .{monitor.traceId(req.monitor_id)});
                return;
            }
            // The rules or the mode changed while the review ran, so its
            // answer is about a check that no longer holds.
            const authority_now = authorityStamp(app, agent) orelse job.authority +% 1;
            if (authority_now != job.authority) {
                debug_trace.logf("monitor", "event=review_dropped id={s} reason=authority_changed", .{monitor.traceId(req.monitor_id)});
                return holdAfterReview(app, agent, req, job.origin, "Permission changed during the safety review. Try Resume again.");
            }
            const arena = job.arenaAllocator();
            const outcome = job.result catch |err| {
                debug_trace.logf("monitor", "event=review_failed id={s} err={t}", .{ monitor.traceId(req.monitor_id), err });
                return holdAfterReview(app, agent, req, job.origin, "Safety review failed.");
            };
            const result = admissionFrom(app, agent, arena, req.definition(), job.call.arguments_json, outcome, .review);
            if (result != .refused) {
                debug_trace.logf("monitor", "event=review_cleared id={s}", .{monitor.traceId(req.monitor_id)});
                return finishResume(app, agent, req, result, now_ms);
            }
            debug_trace.logf("monitor", "event=review_held id={s} reason={s}", .{ monitor.traceId(req.monitor_id), if (outcome.denial_reason) |why| @tagName(why) else @tagName(outcome.decision) });
            const reason = reviewHoldReason(arena, outcome, result.refused.message);
            if (job.origin == .resume_control and personMayOverrule(outcome) and askToResume(app, agent, arena, req, reason)) return;
            holdAfterReview(app, agent, req, job.origin, reason);
        }

        /// Whether a person may still approve after the review gave this
        /// outcome: a review with no decision, or a caution the person reads
        /// with the prompt. Never a rule's deny or invalid settings.
        fn personMayOverrule(outcome: command_admission.PermissionOutcome) bool {
            if (outcome.tool_failure != null or outcome.decision == .policy_denied) return false;
            const why = outcome.denial_reason orelse return false;
            return why == .review_caution or why == .review_unavailable or why == .review_evidence_incomplete;
        }

        /// The review's own reason, bounded and terminal-safe, in `arena`;
        /// `fallback` for any other refusal.
        fn reviewHoldReason(arena: Allocator, outcome: command_admission.PermissionOutcome, fallback: []const u8) []const u8 {
            const why = outcome.denial_reason orelse return fallback;
            const raw: []const u8 = switch (why) {
                .review_caution => if (outcome.auto_review_result) |result|
                    std.mem.concat(arena, u8, &.{ "Safety review cautioned: ", result.rationale }) catch "Safety review cautioned against this monitor."
                else
                    "Safety review cautioned against this monitor.",
                .review_unavailable => outcome.review_explanation orelse "Safety review unavailable.",
                .review_evidence_incomplete => "Safety review could not see enough to decide.",
                else => return fallback,
            };
            const safe = text_utils.encodeTerminalSafeInline(arena, raw, max_review_reason_bytes) catch return fallback;
            return safe.bytes;
        }

        fn defaultHoldReason() []const u8 {
            return saved.defaultPauseReason(.permission_required, null);
        }

        /// Keeps `req` paused with `reason` and tells the person.
        fn holdAfterReview(app: *App, agent: *AppAgent, req: monitor.AdmissionRequest, origin: review_job.Origin, reason: []const u8) void {
            if (agent.monitors.canResume(req)) agent.monitors.pauseItem(req.monitor_id, reason, false);
            switch (origin) {
                .restore => reportParts(app, agent, req.monitor_id, &.{ "Monitor ", req.monitor_id, " stays paused: ", reason }, true, null),
                .resume_control => reportOutcome(app, agent, req.monitor_id, reason, true, null),
            }
        }

        /// A new approval: what a frame showed of an earlier one says
        /// nothing about it (`render_request.reasonsAffectApproval`).
        fn showNewApprovalPrompt(app: *App) void {
            if (comptime @hasField(App, "approval_screen")) app.approval_screen.clear();
            if (comptime @hasField(App, "shell")) app.shell.render_requests.request(.modal);
        }

        /// Runs the person's answer to resume question `request_id`, whose
        /// shown request was `approved`: Yes once resumes on that approval
        /// alone, Yes always saves the exact saved-session rule and resumes
        /// through the unattended gate, and No keeps the monitor paused.
        pub fn answerResumeApproval(
            app: *App,
            agent: *AppAgent,
            request_id: u64,
            decision: types.ToolPermissionDecision,
            approved: permission_request.PermissionRequest,
            now_ms: i64,
        ) void {
            const registry = &agent.monitors;
            if (decision != .once and decision != .always) return dropResumeApproval(app, agent, request_id, .denied);
            const req = registry.takeResumeApproval(request_id) orelse {
                // The question was dropped first, as by a session switch.
                debug_trace.logf("monitor", "event=resume_approval_unmatched request={d}", .{request_id});
                return MonitorRt.writeNotice(app, agent, .{ .topic = "monitor", .tone = .warning, .body = stale_resume_msg }, "control_notice_failed");
            };
            defer req.deinit(registry.alloc);
            debug_trace.logf("monitor", "event=resume_approval_answered id={s} request={d} decision={t}", .{ monitor.traceId(req.monitor_id), request_id, decision });
            if (!registry.canResume(req)) {
                return reportOutcome(app, agent, req.monitor_id, stale_resume_msg, true, null);
            }
            var storage = std.heap.ArenaAllocator.init(app.alloc);
            defer storage.deinit();
            if (decision == .always) {
                rememberAllow(app, agent, storage.allocator(), req) catch |err| {
                    debug_trace.logf("monitor", "event=resume_rule_failed id={s} err={t}", .{ monitor.traceId(req.monitor_id), err });
                    return reportOutcome(app, agent, req.monitor_id, "Could not save the permission rule. The monitor stays paused.", true, null);
                };
                return executeResume(app, agent, req, now_ms, false);
            }
            const result = admitWith(app, agent, storage.allocator(), req.definition(), approved);
            if (result == .refused) {
                debug_trace.logf("monitor", "event=control_denied action=resume id={s} reason={t}", .{ monitor.traceId(req.monitor_id), result.refused.reason });
                return reportOutcome(app, agent, req.monitor_id, result.refused.message, true, null);
            }
            finishResume(app, agent, req, result, now_ms);
        }

        /// Stops waiting on the answer to resume question `request_id`: the
        /// person cancelled or refused it, or another approval took its place.
        /// The monitor stays paused, and the person is told.
        pub fn dropResumeApproval(app: *App, agent: *AppAgent, request_id: u64, reason: monitor.ResumeApprovalDrop) void {
            const registry = &agent.monitors;
            const mon_id = (registry.dropResumeApproval(request_id, reason) catch |err| {
                debug_trace.logf("monitor", "event=resume_approval_drop_failed request={d} err={t}", .{ request_id, err });
                return;
            }) orelse return;
            defer mem_utils.free(registry.alloc, mon_id);
            reportOutcome(app, agent, mon_id, if (reason == .replaced) resume_replaced_msg else resume_cancelled_msg, false, null);
        }

        fn freeMonitorId(registry: *monitor.Registry, mon_id: ?[]u8) void {
            if (mon_id) |id| mem_utils.free(registry.alloc, id);
        }

        /// Saves an allow rule for this saved session for the exact monitor
        /// start `req` makes, the rule `/permissions remember allow monitor`
        /// saves for those arguments.
        fn rememberAllow(app: *App, agent: *AppAgent, arena: Allocator, req: monitor.AdmissionRequest) !void {
            const args = try saved.buildStartArgsJson(arena, req.definition());
            const call: types.ToolCall = .{ .id = req.monitor_id, .name = "monitor", .arguments_json = args };
            if (comptime @hasDecl(App, "rememberMonitorAllow")) return app.rememberMonitorAllow(agent, call);
            if (comptime !agents.hasAgentField(App, "session_persistence") or !@hasDecl(App, "preparePermissionStateAction")) {
                return error.SavedSessionRulesUnavailable;
            } else {
                if (Session.activeSessionId(agent) == null) return error.NoSavedSession;
                const prepared = try app.preparePermissionStateAction(agent, arena, call);
                var current = try agent.session.snapshotPermissionState(arena);
                defer current.deinit(arena);
                const existing = session_permission_state.ruleForKey(current, prepared.key);
                const change = try Session.applyPermissionRuleEvent(app, agent, .{ .set = .{
                    .key = prepared.key,
                    .display_identity = prepared.display_identity,
                    .decision = .allow,
                    .expected_generation = if (existing) |rule| rule.generation else null,
                } });
                if (change != .applied) return error.PermissionRuleNotSaved;
                debug_trace.logf("monitor", "event=resume_rule_saved id={s}", .{monitor.traceId(req.monitor_id)});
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

        fn callResumeQuestion(
            app: *App,
            agent: *AppAgent,
            arena: Allocator,
            call: types.ToolCall,
            expected_placement: ?tool_admission.ExpectedPlacement,
        ) !tool_admission.MonitorResumeQuestion {
            if (comptime @hasDecl(App, "monitorResumeQuestion")) {
                return app.monitorResumeQuestion(agent, arena, call, expected_placement);
            }
            if (comptime @hasField(App, "permission_engine")) {
                return app_agent_runtime.Runtime(App).monitorResumeQuestion(app, agent, arena, call, expected_placement);
            }
            return .{ .outcome = tool_admission.monitorReadmissionHold() };
        }

        fn callApprovedReadmission(
            app: *App,
            agent: *AppAgent,
            arena: Allocator,
            call: types.ToolCall,
            expected_placement: ?tool_admission.ExpectedPlacement,
            approved: permission_request.PermissionRequest,
        ) !command_admission.PermissionOutcome {
            if (comptime @hasDecl(App, "monitorResumeApprovedOutcome")) {
                return app.monitorResumeApprovedOutcome(agent, arena, call, expected_placement, approved);
            }
            if (comptime @hasField(App, "permission_engine")) {
                return app_agent_runtime.Runtime(App).monitorResumeApprovedOutcome(app, agent, arena, call, expected_placement, approved);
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
    approval_prompt: approval_prompt.ApprovalPrompt = .{},
    notices: std.ArrayList([]u8) = .empty,

    fn init(a: Allocator) @This() {
        return .{ .monitors = .{ .alloc = a } };
    }

    fn deinit(self: *@This(), a: Allocator) void {
        for (self.notices.items) |n| a.free(n);
        self.notices.deinit(a);
        self.approval_prompt.deinit(a);
        self.monitors.deinit();
    }
};

const ActionTestApp = struct {
    alloc: Allocator,
    main_agent: ActionTestAgent,
    other_agent: ActionTestAgent,
    monitor_menu: monitor.menu.State = .{},
    lifecycle_view: struct {
        pre_tool_use: bool = false,
        pub fn hasPreToolUse(self: @This()) bool {
            return self.pre_tool_use;
        }
    } = .{},
    mode: enum { allow, hold, auto_unavailable, auto_needs_review, throw_err } = .allow,
    reviewer: FakeReviewer = .{},
    /// Bumps the live authority's stamp, as a rule change does.
    authority_changes: u64 = 0,
    /// What the resume question finds while readmission holds.
    question: enum { ask, hold } = .hold,
    remember: enum { saves, fails } = .saves,
    readmission_calls: usize = 0,
    question_calls: usize = 0,
    approved_calls: usize = 0,
    remembered: usize = 0,
    remove_on_readmission_id: ?[]const u8 = null,

    pub fn monitorResumeQuestion(
        self: *@This(),
        _: *ActionTestAgent,
        arena: Allocator,
        call: types.ToolCall,
        _: ?tool_admission.ExpectedPlacement,
    ) !tool_admission.MonitorResumeQuestion {
        self.question_calls += 1;
        if (self.question == .hold) return .{ .outcome = tool_admission.monitorReadmissionHold() };
        const parsed = try std.json.parseFromSlice(std.json.Value, arena, call.arguments_json, .{});
        return .{ .ask = .{
            .label = "Would you like to run the following command every 5m?",
            .command = try arena.dupe(u8, parsed.value.object.get("command").?.string),
        } };
    }

    pub fn monitorResumeApprovedOutcome(
        self: *@This(),
        agent_ptr: *ActionTestAgent,
        arena: Allocator,
        call: types.ToolCall,
        expected: ?tool_admission.ExpectedPlacement,
        approved: permission_request.PermissionRequest,
    ) !command_admission.PermissionOutcome {
        self.approved_calls += 1;
        const parsed = try std.json.parseFromSlice(std.json.Value, arena, call.arguments_json, .{});
        if (!std.mem.eql(u8, approved.command.?, parsed.value.object.get("command").?.string)) return tool_admission.monitorReadmissionHold();
        const mode = self.mode;
        const calls = self.readmission_calls;
        defer {
            self.mode = mode;
            self.readmission_calls = calls;
        }
        self.mode = .allow;
        return self.monitorStartReadmissionOutcome(agent_ptr, arena, call, expected);
    }

    pub fn prepareMonitorReview(
        self: *@This(),
        _: *ActionTestAgent,
        _: Allocator,
        _: ?tool_admission.ExpectedPlacement,
        cancel: *std.atomic.Value(bool),
    ) !?app_agent_runtime.MonitorReviewSetup {
        self.reviewer.cancel = cancel;
        return .{
            .input = reviewTestInput(),
            .review = .{ .classifier = permission_auto_classifier.Classifier.withOverride(@ptrCast(&self.reviewer), FakeReviewer.review), .model = "openai/gpt-5" },
        };
    }

    pub fn monitorAuthorityStamp(self: *@This(), _: *ActionTestAgent) !?u64 {
        return tool_admission.monitorAuthorityStamp(reviewTestInput()) +% self.authority_changes;
    }

    pub fn rememberMonitorAllow(self: *@This(), _: *ActionTestAgent, _: types.ToolCall) !void {
        if (self.remember == .fails) return error.TestRuleNotSaved;
        self.remembered += 1;
        self.mode = .allow;
    }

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
            .auto_unavailable => return .{ .decision = .deny, .denial_reason = .review_unavailable },
            .auto_needs_review => return .{ .decision = .deny, .denial_reason = .review_unavailable, .auto_review_failure = .reviewer_unconfigured },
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

const review_test_tools = if (@import("builtin").is_test) [_]@import("../tooling/tool_dispatch.zig").Tool{ test_builtin_tools.shell, test_builtin_tools.monitor } else [_]@import("../tooling/tool_dispatch.zig").Tool{};

fn reviewTestInput() tool_admission.MonitorReadmissionInput {
    return .{ .workspace_root = "/tmp", .permission_mode = .auto, .tool_registry = .{ .tools = &review_test_tools }, .worker = undefined };
}

/// Answers the safety review the way a test sets, on the review's task.
const FakeReviewer = struct {
    answer: enum { clear, caution, unavailable, waits_for_cancel } = .clear,
    calls: std.atomic.Value(usize) = .init(0),
    cancel: ?*std.atomic.Value(bool) = null,

    fn review(raw: *anyopaque, alloc: Allocator, _: permission_auto_classifier.ReviewRequest) anyerror!permission_auto_classifier.ParseOutcome {
        const self: *FakeReviewer = @ptrCast(@alignCast(raw));
        _ = self.calls.fetchAdd(1, .acq_rel);
        return switch (self.answer) {
            .clear => .{ .valid = .{ .risk = .low, .decision = .clear, .rationale = try alloc.dupe(u8, "routine status check") } },
            .caution => .{ .valid = .{ .risk = .high, .decision = .caution, .rationale = try alloc.dupe(u8, "posts to an outside host") } },
            .unavailable => .{ .invalid = .transport_timed_out },
            .waits_for_cancel => {
                // Waits on the cancel flag the job's end sets, as a request in flight does.
                while (!self.cancel.?.load(.acquire)) std.Thread.yield() catch {};
                return error.Cancelled;
            },
        };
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

fn lastNotice(app: *ActionTestApp) []const u8 {
    const notices = app.main_agent.notices.items;
    return if (notices.len == 0) "" else notices[notices.len - 1];
}

fn monitorStatus(app: *ActionTestApp, id: []const u8) !monitor.Status {
    const rows = try app.main_agent.monitors.snapshotMenuRows(app.alloc, null, null);
    defer {
        for (rows) |r| r.deinit(app.alloc);
        app.alloc.free(rows);
    }
    return findRow(rows, id).?.status;
}

/// A paused scheduled command whose Resume finds only the person's approval
/// missing, as in ask mode after a Yes once.
fn pausedAskingMonitor(app: *ActionTestApp) ![]u8 {
    const id = try app.main_agent.monitors.addScheduledCommand(app.alloc, "", "ci", "echo ok", "5m", 300_000, 900_000, null, testSchedCfg());
    errdefer app.alloc.free(id);
    const paused = try app.main_agent.monitors.pause(app.alloc, id);
    defer paused.deinit(app.alloc);
    try std.testing.expectEqual(monitor.PauseResult.paused, paused);
    app.mode = .hold;
    app.question = .ask;
    return id;
}

fn pressResume(app: *ActionTestApp, id: []const u8, now_ms: i64) !void {
    try std.testing.expectEqual(monitor.QueueResumeResult.queued, try app.main_agent.monitors.queueResume(id));
    Runtime(ActionTestApp).drainPending(app, &app.main_agent, now_ms);
}

test "monitor resume approval: a missing approval asks the start question, and Yes once resumes on that answer alone" {
    const alloc = std.testing.allocator;
    var app = ActionTestApp.init(alloc);
    defer app.deinit();
    const id = try pausedAskingMonitor(&app);
    defer alloc.free(id);
    const prompt = &app.main_agent.approval_prompt;

    try pressResume(&app, id, 1_000_000);
    try std.testing.expect(prompt.monitor_resume);
    const shown = prompt.request.?;
    try std.testing.expectEqualStrings("Would you like to run the following command every 5m?", shown.label);
    try std.testing.expectEqualStrings("echo ok", shown.command.?);
    try std.testing.expect(!shown.amendment_allowed);
    try std.testing.expect(!shown.confirmation_only);
    try std.testing.expect(shown.id != 0);
    try std.testing.expectEqual(shown.id, app.main_agent.monitors.resumeApprovalId().?);
    try std.testing.expectEqual(monitor.Status.paused, try monitorStatus(&app, id));
    try std.testing.expectEqual(@as(usize, 0), app.main_agent.notices.items.len);

    // A second Resume while the question is open asks nothing new.
    try pressResume(&app, id, 1_000_100);
    try std.testing.expectEqualStrings("Answer the open approval first.", lastNotice(&app));
    try std.testing.expectEqual(shown.id, prompt.request.?.id);
    try std.testing.expectEqual(@as(usize, 1), app.question_calls);

    var answer_storage = std.heap.ArenaAllocator.init(alloc);
    defer answer_storage.deinit();
    const answered = try permission_request.OwnedPermissionRequest.dupe(answer_storage.allocator(), prompt.request.?.view());
    prompt.clearAfterAcceptedSubmission(alloc);
    Runtime(ActionTestApp).answerResumeApproval(&app, &app.main_agent, answered.id, .once, answered.view(), 1_000_200);
    try std.testing.expectEqual(monitor.Status.running, try monitorStatus(&app, id));
    try std.testing.expectEqual(@as(usize, 1), app.approved_calls);
    try std.testing.expectEqual(@as(usize, 0), app.remembered);
    try std.testing.expectEqual(@as(?u64, null), app.main_agent.monitors.resumeApprovalId());
    try std.testing.expectEqualStrings("Monitor mon-1 resumed.", lastNotice(&app));

    // Yes once saved nothing: after the next pause, Resume asks again.
    const repaused = try app.main_agent.monitors.pause(alloc, id);
    defer repaused.deinit(alloc);
    try pressResume(&app, id, 1_000_300);
    try std.testing.expect(prompt.monitor_resume);
}

test "monitor resume approval: No, Esc, a replacing approval, and a changed monitor keep it paused" {
    const alloc = std.testing.allocator;
    var app = ActionTestApp.init(alloc);
    defer app.deinit();
    const id = try pausedAskingMonitor(&app);
    defer alloc.free(id);
    const prompt = &app.main_agent.approval_prompt;
    const Actions = Runtime(ActionTestApp);

    for ([_]struct { reason: ?monitor.ResumeApprovalDrop, msg: []const u8 }{
        .{ .reason = null, .msg = "Resume cancelled." },
        .{ .reason = .cancelled, .msg = "Resume cancelled." },
        .{ .reason = .replaced, .msg = "Resume cancelled: another approval is waiting." },
    }) |case| {
        try pressResume(&app, id, 1_000_000);
        const request_id = prompt.request.?.id;
        var answer_storage = std.heap.ArenaAllocator.init(alloc);
        defer answer_storage.deinit();
        const answered = try permission_request.OwnedPermissionRequest.dupe(answer_storage.allocator(), prompt.request.?.view());
        prompt.clear(alloc);
        if (case.reason) |reason| {
            Actions.dropResumeApproval(&app, &app.main_agent, request_id, reason);
        } else {
            Actions.answerResumeApproval(&app, &app.main_agent, request_id, .deny, answered.view(), 1_000_100);
        }
        try std.testing.expectEqualStrings(case.msg, lastNotice(&app));
        try std.testing.expectEqual(monitor.Status.paused, try monitorStatus(&app, id));
        try std.testing.expectEqual(@as(?u64, null), app.main_agent.monitors.resumeApprovalId());
        try std.testing.expectEqual(@as(usize, 0), app.approved_calls);
    }

    // A Yes for a monitor that changed after the question showed runs nothing.
    try pressResume(&app, id, 1_000_200);
    var answer_storage = std.heap.ArenaAllocator.init(alloc);
    defer answer_storage.deinit();
    const answered = try permission_request.OwnedPermissionRequest.dupe(answer_storage.allocator(), prompt.request.?.view());
    prompt.clear(alloc);
    try std.testing.expect(app.main_agent.monitors.remove(id));
    Actions.answerResumeApproval(&app, &app.main_agent, answered.id, .once, answered.view(), 1_000_300);
    try std.testing.expectEqualStrings(stale_resume_msg, lastNotice(&app));
    try std.testing.expectEqual(@as(usize, 0), app.approved_calls);

    // A Yes to a question fx already dropped says so instead of vanishing.
    const notices_before = app.main_agent.notices.items.len;
    Actions.answerResumeApproval(&app, &app.main_agent, answered.id, .once, answered.view(), 1_000_400);
    try std.testing.expectEqual(notices_before + 1, app.main_agent.notices.items.len);
    try std.testing.expectEqualStrings(stale_resume_msg, lastNotice(&app));
}

test "monitor resume approval: Yes always saves the rule and resumes through the unattended gate" {
    const alloc = std.testing.allocator;
    var app = ActionTestApp.init(alloc);
    defer app.deinit();
    const id = try pausedAskingMonitor(&app);
    defer alloc.free(id);
    const prompt = &app.main_agent.approval_prompt;
    const Actions = Runtime(ActionTestApp);

    app.remember = .fails;
    try pressResume(&app, id, 1_000_000);
    var failed_storage = std.heap.ArenaAllocator.init(alloc);
    defer failed_storage.deinit();
    const failed = try permission_request.OwnedPermissionRequest.dupe(failed_storage.allocator(), prompt.request.?.view());
    prompt.clear(alloc);
    Actions.answerResumeApproval(&app, &app.main_agent, failed.id, .always, failed.view(), 1_000_100);
    try std.testing.expectEqualStrings("Could not save the permission rule. The monitor stays paused.", lastNotice(&app));
    try std.testing.expectEqual(monitor.Status.paused, try monitorStatus(&app, id));

    app.remember = .saves;
    try pressResume(&app, id, 1_000_200);
    var answer_storage = std.heap.ArenaAllocator.init(alloc);
    defer answer_storage.deinit();
    const answered = try permission_request.OwnedPermissionRequest.dupe(answer_storage.allocator(), prompt.request.?.view());
    prompt.clear(alloc);
    const readmissions_before = app.readmission_calls;
    Actions.answerResumeApproval(&app, &app.main_agent, answered.id, .always, answered.view(), 1_000_300);
    try std.testing.expectEqual(@as(usize, 1), app.remembered);
    try std.testing.expectEqual(@as(usize, 0), app.approved_calls);
    try std.testing.expectEqual(readmissions_before + 1, app.readmission_calls);
    try std.testing.expectEqual(monitor.Status.running, try monitorStatus(&app, id));
}

test "monitor resume approval: auto review, hooks, an open approval, and no question keep the refusal" {
    const alloc = std.testing.allocator;
    var app = ActionTestApp.init(alloc);
    defer app.deinit();
    const id = try pausedAskingMonitor(&app);
    defer alloc.free(id);
    const prompt = &app.main_agent.approval_prompt;

    app.mode = .auto_unavailable;
    try pressResume(&app, id, 1_000_000);
    try std.testing.expectEqualStrings("Needs a saved allow rule in auto mode. Configure /permissions.", lastNotice(&app));

    app.mode = .hold;
    app.lifecycle_view.pre_tool_use = true;
    try pressResume(&app, id, 1_000_100);
    try std.testing.expectEqualStrings("Ask the agent to start a new monitor so fx can check hooks.", lastNotice(&app));
    app.lifecycle_view.pre_tool_use = false;

    try std.testing.expect(try prompt.syncRequest(alloc, .{ .id = 5, .label = "shell.run npm test" }));
    try pressResume(&app, id, 1_000_200);
    try std.testing.expectEqualStrings("Permission required. Allow this monitor in /permissions, then try again.", lastNotice(&app));
    try std.testing.expectEqual(@as(u64, 5), prompt.request.?.id);
    prompt.clear(alloc);

    app.question = .hold;
    try pressResume(&app, id, 1_000_300);
    try std.testing.expectEqualStrings("Permission required. Allow this monitor in /permissions, then try again.", lastNotice(&app));
    try std.testing.expect(!prompt.isActive());
    try std.testing.expectEqual(@as(usize, 1), app.question_calls);
    try std.testing.expectEqual(@as(?u64, null), app.main_agent.monitors.resumeApprovalId());
    try std.testing.expectEqual(monitor.Status.paused, try monitorStatus(&app, id));
}

/// Waits for every running review's task to end, so the next tick takes them.
fn awaitReviews(app: *ActionTestApp) void {
    for (app.main_agent.monitors.review_tasks.items) |task| {
        const job: *review_job.Job = @ptrCast(@alignCast(task.context));
        if (job.future) |*future| future.await(@import("../shared/io.zig").getIo());
        job.future = null;
    }
}

fn queueRestoreReview(app: *ActionTestApp, id: []const u8) !void {
    const registry = &app.main_agent.monitors;
    registry.pauseItem(id, review_pending_reason, false);
    const req = (try registry.pausedRequest(app.alloc, id)).?;
    defer req.deinit(app.alloc);
    try std.testing.expect(try registry.enqueueDeferredAction(.{ .review = req }));
}

fn pausedReviewMonitor(app: *ActionTestApp) ![]u8 {
    const id = try pausedAskingMonitor(app);
    app.mode = .auto_needs_review;
    return id;
}

test "monitor auto review: a restored monitor gets one review off the loop, and a clear resumes it with the same ID" {
    const alloc = std.testing.allocator;
    var app = ActionTestApp.init(alloc);
    defer app.deinit();
    const id = try pausedReviewMonitor(&app);
    defer alloc.free(id);
    const Actions = Runtime(ActionTestApp);

    try queueRestoreReview(&app, id);
    Actions.drainPending(&app, &app.main_agent, 1_000_000);
    try std.testing.expectEqual(@as(usize, 1), app.main_agent.monitors.review_tasks.items.len);
    try std.testing.expectEqual(monitor.Status.paused, try monitorStatus(&app, id));
    awaitReviews(&app);
    Actions.drainPending(&app, &app.main_agent, 1_000_100);
    try std.testing.expectEqual(@as(usize, 1), app.reviewer.calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), app.main_agent.monitors.review_tasks.items.len);
    try std.testing.expectEqual(monitor.Status.running, try monitorStatus(&app, id));
    try std.testing.expectEqualStrings("Monitor mon-1 resumed.", lastNotice(&app));

    // A monitor the unattended gate admits resumes with no review.
    const repaused = try app.main_agent.monitors.pause(alloc, id);
    defer repaused.deinit(alloc);
    app.mode = .allow;
    try pressResume(&app, id, 1_000_200);
    try std.testing.expectEqual(monitor.Status.running, try monitorStatus(&app, id));
    try std.testing.expectEqual(@as(usize, 1), app.reviewer.calls.load(.acquire));
}

test "monitor auto review: a caution or an unavailable review keeps it paused with its reason, and Resume then asks the person" {
    const alloc = std.testing.allocator;
    var app = ActionTestApp.init(alloc);
    defer app.deinit();
    const id = try pausedReviewMonitor(&app);
    defer alloc.free(id);
    const Actions = Runtime(ActionTestApp);
    const prompt = &app.main_agent.approval_prompt;

    app.reviewer.answer = .caution;
    try queueRestoreReview(&app, id);
    Actions.drainPending(&app, &app.main_agent, 1_000_000);
    awaitReviews(&app);
    Actions.drainPending(&app, &app.main_agent, 1_000_100);
    try std.testing.expectEqualStrings("Monitor mon-1 stays paused: Safety review cautioned: posts to an outside host", lastNotice(&app));
    try std.testing.expectEqual(monitor.Status.paused, try monitorStatus(&app, id));
    try std.testing.expect(!prompt.isActive());

    for ([_]@TypeOf(app.reviewer.answer){ .caution, .unavailable }, 0..) |answer, i| {
        app.reviewer.answer = answer;
        try pressResume(&app, id, 1_000_200);
        try std.testing.expect(!prompt.isActive());
        awaitReviews(&app);
        try std.testing.expectEqual(@as(usize, 2 + i), app.reviewer.calls.load(.acquire));
        Actions.drainPending(&app, &app.main_agent, 1_000_300);
        try std.testing.expect(prompt.monitor_resume);
        const why = prompt.request.?.explanation.?;
        try std.testing.expect(std.mem.startsWith(u8, why, if (answer == .caution) "Safety review cautioned" else "Safety review unavailable"));
        try std.testing.expectEqual(monitor.Status.paused, try monitorStatus(&app, id));
        Actions.dropResumeApproval(&app, &app.main_agent, prompt.request.?.id, .cancelled);
        prompt.clear(alloc);
    }
}

test "monitor auto review: a result for a changed or stopped monitor runs nothing, a second Resume starts no second review, and ending cancels it" {
    const alloc = std.testing.allocator;
    var app = ActionTestApp.init(alloc);
    defer app.deinit();
    const id = try pausedReviewMonitor(&app);
    defer alloc.free(id);
    const Actions = Runtime(ActionTestApp);
    const registry = &app.main_agent.monitors;

    try pressResume(&app, id, 1_000_000);
    try std.testing.expectEqual(@as(usize, 1), registry.review_tasks.items.len);
    try std.testing.expect(registry.remove(id));
    awaitReviews(&app);
    const notices = app.main_agent.notices.items.len;
    Actions.drainPending(&app, &app.main_agent, 1_000_100);
    try std.testing.expectEqual(@as(usize, 0), registry.review_tasks.items.len);
    try std.testing.expectEqual(notices, app.main_agent.notices.items.len);

    // A rule that changed while the review ran makes its clear stale.
    const ruled_id = try pausedReviewMonitor(&app);
    defer alloc.free(ruled_id);
    try pressResume(&app, ruled_id, 1_000_150);
    app.authority_changes += 1;
    awaitReviews(&app);
    Actions.drainPending(&app, &app.main_agent, 1_000_160);
    try std.testing.expectEqual(monitor.Status.paused, try monitorStatus(&app, ruled_id));
    try std.testing.expectEqualStrings("Permission changed during the safety review. Try Resume again.", lastNotice(&app));
    app.authority_changes = 0;

    const slow_id = try pausedReviewMonitor(&app);
    defer alloc.free(slow_id);
    app.reviewer.answer = .waits_for_cancel;
    try pressResume(&app, slow_id, 1_000_200);
    try pressResume(&app, slow_id, 1_000_300);
    try std.testing.expectEqual(@as(usize, 1), registry.review_tasks.items.len);
    // The session closes while the review waits on the network: the close
    // cancels it at once, and the next tick frees it once its task ends.
    registry.cancelReviews("test");
    try std.testing.expectEqual(@as(usize, 1), registry.review_tasks.items.len);
    awaitReviews(&app);
    const before_cancelled = app.main_agent.notices.items.len;
    Actions.drainPending(&app, &app.main_agent, 1_000_400);
    try std.testing.expectEqual(@as(usize, 0), registry.review_tasks.items.len);
    try std.testing.expectEqual(before_cancelled, app.main_agent.notices.items.len);
    try std.testing.expectEqual(monitor.Status.paused, try monitorStatus(&app, slow_id));

    // A review still running as the registry ends is cancelled and awaited.
    try pressResume(&app, slow_id, 1_000_500);
    try std.testing.expectEqual(@as(usize, 1), registry.review_tasks.items.len);
}
