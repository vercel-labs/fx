const std = @import("std");
const agents = @import("../agents/agents.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const edit_contract = @import("../input/editor_state.zig");
const input_action = @import("../input/input_action.zig");
const input_limit_rejection = @import("../input/input_limit_rejection.zig");
const approval_decision = @import("../permissions/approval_decision.zig");
const approval_screen = @import("../../ui/approval_screen.zig");
const approval_ui = @import("../../ui/footer/approval_ui.zig");
const types = @import("../shared/types.zig");
const input_interrupt_runtime = @import("input_interrupt_runtime.zig");
const app_session_runtime = @import("app_session_runtime.zig");
const app_render_runtime = @import("app_render_runtime.zig");
const session_permission_state = @import("../permissions/session_permission_state.zig");
const permission_request = @import("../permissions/permission_request.zig");
const interaction_state = @import("../../ui/footer/interaction_state.zig");
const approval_prompt = @import("../permissions/approval_prompt.zig");
const render_request = @import("../../ui/render_request.zig");
const text_utils = @import("../shared/text_utils.zig");
const app_worker_runtime = @import("app_worker_runtime.zig");

const ToolPermissionDecision = types.ToolPermissionDecision;

pub fn ApprovalRuntime(comptime App: type) type {
    return struct {
        const AppAgent = if (@hasField(App, "main_agent")) @FieldType(App, "main_agent") else struct {};
        const interrupt = input_interrupt_runtime.InterruptRuntime(App);

        fn requestActiveSurfaceFrame(app: *App) void {
            app_render_runtime.Runtime(App).requestActiveSurfaceFrame(app, .modal);
        }

        pub fn handlePermissionActionBounded(
            app: *App,
            agent: *AppAgent,
            action: approval_decision.Action,
            max_len: usize,
        ) !edit_contract.ByteResult {
            return handlePermissionActionWithLimit(app, agent, action, max_len);
        }

        /// A letter on an approval that takes none: the person types a message
        /// and has not seen the question. A letter in its open note is meant
        /// for it, so a yes counts again.
        pub fn noteTypedOver(app: *App, agent: *AppAgent) void {
            if (comptime !@hasField(App, "typed_over_ms")) return;
            app.typed_over_ms = if (agent.approval_prompt.isAmending()) -App.typing_rest_ms else io_mod.awakeMilliTimestamp();
        }

        fn handlePermissionActionWithLimit(
            app: *App,
            agent: *AppAgent,
            action: approval_decision.Action,
            max_len: ?usize,
        ) !edit_contract.ByteResult {
            const shown_choice = agent.approval_prompt.decision.choice_index;
            if (action == .insert_ascii or (action == .backspace and !agent.approval_prompt.isAmending())) noteTypedOver(app, agent);
            const event = try applyDecisionAction(app, agent, action, max_len);
            switch (event) {
                .none => return .ignored,
                .redraw => {
                    requestActiveSurfaceFrame(app);
                    return .consumed;
                },
                .decision => |decision| {
                    // Safety invariant (`RULES.md` S1): if an earlier byte or
                    // action on this decision surface was dropped by the replay
                    // guard, CPR fence, or orphan discard (for example, `'3'` in
                    // `3\r`, a mangled arrow, or a timed-out CPR `ESC`), never
                    // allow an affirmative decision (`.once`/`.always`, via
                    // `Enter` OR `.number` digit) until a trusted arrow key or
                    // DA1 fence clear resets the hint.
                    if (comptime @hasField(App, "terminal_input_runtime")) {
                        if (decision != .deny and
                            app.terminal_input_runtime.decisionAffirmativeInputBlocked())
                        {
                            // Blocking a real affirmative attempt promotes any
                            // transient OSC 11 guard into the sticky guard so
                            // ST arriving later cannot silently unlock Enter
                            // and the recovery hint is shown immediately.
                            app.terminal_input_runtime.decision_dropped_input_guard = true;
                            app.terminal_input_runtime.orphan_discard_hint_shown = true;
                            agent.approval_prompt.decision.choice_index = shown_choice;
                            const request_id = if (agent.approval_prompt.request) |request| request.id else 0;
                            traceBlockedAnswer(request_id, decision, "dropped_input_before_enter");
                            requestActiveSurfaceFrame(app);
                            return .consumed;
                        }
                    }
                    const request_id = if (agent.approval_prompt.request) |r| r.id else 0;
                    const now_ms = io_mod.awakeMilliTimestamp();
                    // The prompt remembers its own agent's last digit. Another
                    // agent's question can take its place on this screen.
                    const asker: ?u64 = if (comptime @hasField(App, "last_answer")) @as(*AppAgent, @alignCast(@fieldParentPtr("worker", app.approvalWorker(agent)))).screen_id else null;
                    const other_asker = if (comptime @hasField(App, "last_answer")) app.last_answer.asker != null and app.last_answer.asker != asker and now_ms - app.last_answer.ms <= 300 else false;
                    const typed_over = if (comptime @hasField(App, "typed_over_ms")) now_ms - app.typed_over_ms < App.typing_rest_ms else false;
                    if (comptime @hasField(App, "typed_over_ms")) app.typed_over_ms = if (typed_over) now_ms else app.typed_over_ms;
                    if (decision != .deny and (other_asker or typed_over or (action == .submit and agent.approval_prompt.rule_management == null and agent.approval_prompt.isTrailingEnterAfterDigit(request_id, now_ms)))) {
                        agent.approval_prompt.decision.choice_index = shown_choice;
                        traceBlockedAnswer(request_id, decision, if (typed_over) "person_typing" else if (other_asker) "another_agent_just_answered" else "trailing_enter_after_digit");
                        return .consumed;
                    }
                    // A digit that picks and answers at once moves the choice
                    // first; a yes the gate drops leaves the choice the
                    // person saw.
                    const picked = agent.approval_prompt.decision.choice_index;
                    const submit_result = try submitPermissionChoice(app, agent, decision, shown_choice, picked, .keys);
                    if (comptime @hasField(App, "last_answer")) app.last_answer = if (submit_result == .submitted) .{ .asker = asker, .ms = now_ms } else app.last_answer;
                    if (submit_result == .blocked) {
                        agent.approval_prompt.decision.choice_index = shown_choice;
                    } else if (submit_result == .submitted and action == .number) {
                        agent.approval_prompt.last_digit_submit_ms = now_ms;
                        agent.approval_prompt.last_digit_request_id = request_id;
                    }
                    return .consumed;
                },
                .limit_exceeded => return .limit_exceeded,
            }
        }

        pub fn routeApprovalEscapeAction(
            app: *App,
            agent: *AppAgent,
            action: input_action.Action,
            focused_edit: ?approval_decision.DraftAction,
        ) !void {
            app.input_runtime.vertical_navigation.reset();
            app.input_runtime.input_limit_rejection = input_limit_rejection.clear();
            const amending = agent.approval_prompt.isAmending();
            if (amending) {
                if (focused_edit) |edit| {
                    _ = try applyDecisionAction(
                        app,
                        agent,
                        .{ .edit_draft = edit },
                        null,
                    );
                    requestActiveSurfaceFrame(app);
                    return;
                }
            }
            switch (action) {
                .cursor_left, .word_left => {
                    if (!amending) {
                        _ = try applyDecisionAction(
                            app,
                            agent,
                            .{ .move_choice = .previous },
                            null,
                        );
                        requestActiveSurfaceFrame(app);
                    }
                },
                .cursor_right, .word_right => {
                    if (!amending) {
                        _ = try applyDecisionAction(
                            app,
                            agent,
                            .{ .move_choice = .next },
                            null,
                        );
                        requestActiveSurfaceFrame(app);
                    }
                },
                .cursor_up => {
                    _ = try applyDecisionAction(
                        app,
                        agent,
                        .{ .move_choice = .previous },
                        null,
                    );
                    requestActiveSurfaceFrame(app);
                },
                .cursor_down => {
                    _ = try applyDecisionAction(
                        app,
                        agent,
                        .{ .move_choice = .next },
                        null,
                    );
                    requestActiveSurfaceFrame(app);
                },
                .mouse_wheel => |direction| try handleApprovalWheel(app, agent, direction),
                else => {},
            }
        }

        fn applyDecisionAction(
            app: *App,
            agent: *AppAgent,
            action: approval_decision.Action,
            max_len: ?usize,
        ) !approval_decision.Event {
            const amendment_allowed: ?bool = if (agent.approval_prompt.request) |request|
                request.amendment_allowed
            else
                null;
            return agent.approval_prompt.decision.apply(
                app.alloc,
                action,
                amendment_allowed,
                max_len,
            );
        }

        fn clearApprovalPrompt(app: *App, agent: *AppAgent, reason: []const u8) void {
            agent.approval_prompt.clearWithReason(app.alloc, reason);
            app.approval_screen.clear();
        }

        fn clearApprovalPromptAfterSubmission(app: *App, agent: *AppAgent) void {
            agent.approval_prompt.clearAfterAcceptedSubmission(app.alloc);
            app.approval_screen.clear();
        }

        fn handleApprovalWheel(app: *App, agent: *AppAgent, direction: input_action.MouseWheel) !void {
            const request = agent.approval_prompt.request orelse return;
            const commit = app.approval_screen.screen_commit orelse return;
            if (!(try approval_screen.needsScreen(
                app.alloc,
                request.view(),
                app.shell.layout,
                agent.worker.queuedPromptCount(),
            )) or
                commit.request_id != request.id or
                !commit.document_scrollable)
            {
                return;
            }
            app.approval_screen.scrollDocument(
                approval_screen.documentWheelDelta(direction),
            );
            requestActiveSurfaceFrame(app);
        }

        pub const ExternalOutcome = enum { applied, not_shown, no_active_approval };

        /// An answer from the control channel, whose caller already proved
        /// what its controller saw: the signed wait it answers matches the
        /// open approval (`approvalMismatch`). A command needs no TUI frame on
        /// top of that; a file still needs one, as before.
        pub fn submitExternalDecision(app: *App, agent: *AppAgent, decision: ToolPermissionDecision) !ExternalOutcome {
            if (!agent.approval_prompt.isActive()) return .no_active_approval;
            // An answer from another surface names its decision, not a key:
            // the choice it grants is the one whose label must have shown.
            const shown = agent.approval_prompt.decision.choice_index;
            const picked: u8 = switch (decision) {
                .once => 0,
                .always => 1,
                else => shown,
            };
            return switch (try submitPermissionChoice(app, agent, decision, shown, picked, .signed_wait)) {
                .submitted => .applied,
                .blocked => .not_shown,
            };
        }

        /// Where an answer came from, which says what proves the person saw
        /// the approval: a TUI frame for keys, the matched signed wait for the
        /// control channel.
        const AnswerSource = enum { keys, signed_wait };

        const ChoiceOutcome = enum { submitted, blocked };

        /// Whether a committed frame showed `approval` the way a yes needs,
        /// for a command and a file alike. An App with no terminal has no
        /// frame of its own; there only a file's footer rows can show it.
        fn approvalShownForAffirmative(app: *App, shown: approval_prompt.Projection, shown_choice: u8, picked_choice: u8) bool {
            var approval = shown;
            approval.choice_index = picked_choice;
            if (comptime @hasField(App, "terminal")) {
                return approval_screen.approvalAffirmativeReadyFrom(&app.shell, approval, shown_choice, &app.approval_screen);
            }
            if (approval.request.file == null) return false;
            return approval_ui.fileApprovalAffirmativeReady(&app.shell, approval);
        }

        fn traceBlockedAnswer(request_id: u64, decision: ToolPermissionDecision, reason: []const u8) void {
            debug_trace.logf(
                "permission",
                "approval_answer_blocked request_id={d} decision={s} reason={s}",
                .{ request_id, @tagName(decision), reason },
            );
        }

        /// `shown_choice` is the choice the prompt held when the answer came;
        /// `picked_choice` is the choice the answer grants.
        fn submitPermissionChoice(
            app: *App,
            agent: *AppAgent,
            decision: ToolPermissionDecision,
            shown_choice: u8,
            picked_choice: u8,
            source: AnswerSource,
        ) !ChoiceOutcome {
            const request_id = agent.approval_prompt.request.?.id;
            const file_request = agent.approval_prompt.request.?.file != null;
            // An answer that grants needs the approval on screen, a saved
            // permission change's confirmation included; No, Esc, and Ctrl+C
            // go in the safe direction at any time.
            var affirmative_claimed = false;
            const needs_frame = source == .keys or file_request;
            if (needs_frame and (decision == .once or decision == .always)) {
                admitPendingApprovalResize(app);
                if (!approvalShownForAffirmative(app, agent.approval_prompt.projection().?, shown_choice, picked_choice)) {
                    requestActiveSurfaceFrame(app);
                    traceBlockedAnswer(request_id, decision, "not_shown");
                    return .blocked;
                }
                if (comptime @hasDecl(App, "beforeApprovalAffirmativeClaim")) {
                    app.beforeApprovalAffirmativeClaim();
                }
                if (!claimApprovalAffirmative(app)) {
                    traceBlockedAnswer(request_id, decision, "resize_interlock");
                    return .blocked;
                }
                affirmative_claimed = true;
            }
            defer if (affirmative_claimed) {
                releaseApprovalAffirmative(app);
            };
            debug_trace.logf(
                "permission",
                "approval response submitted request_id={d} decision={s}",
                .{ request_id, @tagName(decision) },
            );
            if (agent.approval_prompt.rule_management != null) {
                try submitRuleManagementChoice(app, agent, decision);
                return .submitted;
            }
            var response = try agent.approval_prompt.decision.materializeResponse(
                app.alloc,
                decision,
            );
            var response_submitted = false;
            errdefer if (!response_submitted) response.deinit();
            // A subagent's approval main's screen shows is answered here, on
            // main's screen, and its answer goes to that subagent's worker.
            const lent = if (comptime @hasDecl(App, "lentApproval")) app.lentApproval() else null;
            const worker = if (comptime @hasDecl(App, "approvalWorker"))
                app.approvalWorker(agent)
            else
                &agent.worker;
            // Withdraw the answered binding before waking the worker, keyed by
            // request_id, so a stale submit cannot erase a newer binding and a
            // fast re-prompt cannot lose its fresh one.
            if (comptime @hasDecl(App, "withdrawAnsweredApproval")) {
                app.withdrawAnsweredApproval(agent, request_id);
            }
            const result = worker.submitPermissionResponse(request_id, response);
            response_submitted = true;
            switch (result) {
                .accepted => {
                    if (comptime @hasDecl(App, "screenAgentId")) {
                        const asker = if (lent) |id| id else subagentIdOf(app, agent);
                        if (asker) |id| debug_trace.eventf("host", "approval_answered", .{}, "agent={s} screen={s}", .{ id, app.screenAgentId() });
                    }
                    clearApprovalPromptAfterSubmission(app, agent);
                    if (lent != null) {
                        if (comptime @hasField(App, "wait_card_enter_guard")) app.wait_card_enter_guard.arm(io_mod.milliTimestamp());
                    }
                    app.input_runtime.input_limit_rejection = input_limit_rejection.clear();
                    requestActiveSurfaceFrame(app);
                },
                .stale, .no_pending => {},
            }
            return .submitted;
        }

        fn submitRuleManagementChoice(
            app: *App,
            agent: *AppAgent,
            decision: ToolPermissionDecision,
        ) !void {
            if (comptime !agents.hasAgentField(App, "session") or
                !agents.hasAgentField(App, "session_persistence") or
                !@hasDecl(App, "writeDomainNotice"))
            {
                return error.RuleManagementUnavailable;
            } else {
                if (decision == .deny) {
                    clearApprovalPromptAfterSubmission(app, agent);
                    try app.writeDomainNotice(.{
                        .topic = "permissions",
                        .tone = .neutral,
                        .body = "saved-session permission change cancelled",
                    }, true);
                    requestActiveSurfaceFrame(app);
                    return;
                }
                const managed = agent.approval_prompt.rule_management orelse return;
                var current = try agent.session.snapshotPermissionState(app.alloc);
                defer current.deinit(app.alloc);
                const result = try session_permission_state.apply(
                    app.alloc,
                    current,
                    managed.event,
                );
                switch (result) {
                    .applied => |next_value| {
                        var next = next_value;
                        defer next.deinit(app.alloc);
                        try app_session_runtime.Runtime(App).commitPermissionState(
                            app,
                            agent,
                            next,
                        );
                        agent.session.replacePermissionStateOwned(app.alloc, &next);
                        clearApprovalPromptAfterSubmission(app, agent);
                        try app.writeDomainNotice(.{
                            .topic = "permissions",
                            .tone = .neutral,
                            .body = "saved-session permission rule updated",
                        }, true);
                    },
                    .stale => {
                        clearApprovalPrompt(app, agent, "rule_management_stale");
                        try app.writeDomainNotice(.{
                            .topic = "permissions",
                            .tone = .warning,
                            .body = "saved-session permission rule changed before confirmation",
                        }, true);
                    },
                    .full => {
                        clearApprovalPrompt(app, agent, "rule_management_full");
                        try app.writeDomainNotice(.{
                            .topic = "permissions",
                            .tone = .warning,
                            .body = "saved-session permission rule capacity reached",
                        }, true);
                    },
                    .invalid => {
                        clearApprovalPrompt(app, agent, "rule_management_invalid");
                        try app.writeDomainNotice(.{
                            .topic = "permissions",
                            .tone = .@"error",
                            .body = "saved-session permission rule is invalid",
                        }, true);
                    },
                }
                requestActiveSurfaceFrame(app);
            }
        }

        fn subagentIdOf(app: *App, agent: *AppAgent) ?[]const u8 {
            if (comptime !@hasDecl(App, "subagentIdOf")) return null;
            return app.subagentIdOf(agent);
        }

        pub fn cancelApprovalOperation(app: *App, agent: *AppAgent) !void {
            if (comptime @hasField(App, "last_answer")) app.last_answer = .{ .asker = @as(*AppAgent, @alignCast(@fieldParentPtr("worker", app.approvalWorker(agent)))).screen_id, .ms = io_mod.awakeMilliTimestamp() };
            // A subagent's approval main's screen shows is cancelled in that
            // subagent's context, as its own screen would cancel it.
            if (comptime @hasDecl(App, "answerLentApproval")) {
                if (try app.answerLentApproval(agent, cancelApprovalOperation)) return;
            }
            const already_cancelled = agent.worker.isCancelRequested();
            if (!already_cancelled) {
                debug_trace.logf("input", "cancel approval operation queued={d}", .{agent.worker.queuedPromptCount()});
                interrupt.traceInterruptRequested(app, agent, "input_approval");
                if (comptime @hasDecl(App, "noteUserStop")) app.noteUserStop(agent);
            }
            // A cancel that already landed kept its own cancel in the log.
            interrupt.cancelShownApproval(agent, if (already_cancelled) .not_kept else .kept_in_log);

            clearApprovalPrompt(app, agent, "cancelled");
            app.input_runtime.input_limit_rejection = input_limit_rejection.clear();

            if (!already_cancelled and agent.stream.active) {
                try app.shell.freezeAssistantTail(app.alloc, "cancel_approval");
                app_worker_runtime.Runtime(App).clearPacer(app, "cancel_approval");
                app.stopStream(agent);
            }
            requestActiveSurfaceFrame(app);
        }

        fn claimApprovalAffirmative(app: *App) bool {
            if (comptime @hasDecl(App, "claimApprovalAffirmative")) {
                return app.claimApprovalAffirmative();
            }
            return false;
        }

        fn releaseApprovalAffirmative(app: *App) void {
            if (comptime @hasDecl(App, "releaseApprovalAffirmative")) {
                app.releaseApprovalAffirmative();
            }
        }

        fn admitPendingApprovalResize(app: *App) void {
            if (comptime @hasDecl(App, "admitPendingApprovalResize")) {
                _ = app.admitPendingApprovalResize();
            }
        }
    };
}

test "approval wheel keeps scrolling a committed command review after review sync" {
    const WheelWorker = struct {
        pub fn queuedPromptCount(_: *const @This()) usize {
            return 0;
        }
    };
    const WheelApp = struct {
        alloc: std.mem.Allocator,
        main_agent: struct {
            approval_prompt: approval_prompt.ApprovalPrompt = .{},
            worker: WheelWorker = .{},
        } = .{},
        approval_screen: interaction_state.ApprovalScreenState = .{},
        shell: struct {
            layout: types.Layout = .{
                .rows = 24,
                .cols = 80,
                .content_bottom = 20,
                .divider_top_row = 21,
                .input_row = 22,
            },
            render_requests: render_request.RenderRequestState = .{},
        } = .{},

        fn deinit(self: *@This()) void {
            self.agent().approval_prompt.deinit(self.alloc);
        }

        fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }
    };

    const alloc = std.testing.allocator;
    var app = WheelApp{ .alloc = alloc };
    defer app.deinit();
    const request: permission_request.PermissionRequest = .{
        .id = 42,
        .label = "shell.run " ++ text_utils.repeat("x", 2_400),
    };
    try std.testing.expect(try app.agent().approval_prompt.syncRequest(alloc, request));
    try std.testing.expect(try approval_screen.needsScreen(
        alloc,
        request,
        app.shell.layout,
        app.agent().worker.queuedPromptCount(),
    ));
    app.approval_screen.recordScreenCommit(request.id, .{
        .request_id = request.id,
        .rows = app.shell.layout.rows,
        .cols = app.shell.layout.cols,
        .identity_visible = false,
        .all_decision_controls_visible = true,
        .changed_or_notice_visible = false,
        .document_scrollable = true,
        .choice_index = 0,
        .choice_labels_whole = @splat(true),
    });

    try std.testing.expect(!app.agent().approval_prompt.adoptReview(alloc, null, null, null));
    try ApprovalRuntime(WheelApp).handleApprovalWheel(&app, (&app).agent(), .up);
    try std.testing.expectEqual(@as(usize, 3), app.approval_screen.document_scroll_rows);
    try std.testing.expect(app.shell.render_requests.hasReason(.modal));
}

test "submitExternalDecision withdraws answered approval before waking worker" {
    const Event = enum { withdraw, submit };
    const OrderLog = struct {
        items: [4]Event = undefined,
        len: usize = 0,
        fn push(self: *@This(), event: Event) void {
            self.items[self.len] = event;
            self.len += 1;
        }
    };
    const OrderWorker = struct {
        log: *OrderLog,
        pub fn submitPermissionResponse(
            self: *@This(),
            _: u64,
            response: permission_request.OwnedPermissionResponse,
        ) enum { accepted, stale, no_pending } {
            var owned = response;
            owned.deinit();
            self.log.push(.submit);
            return .accepted;
        }
    };
    const OrderApp = struct {
        alloc: std.mem.Allocator,
        log: *OrderLog,
        main_agent: struct {
            approval_prompt: approval_prompt.ApprovalPrompt = .{},
            worker: OrderWorker,
        },
        approval_screen: interaction_state.ApprovalScreenState = .{},
        input_runtime: struct {
            input_limit_rejection: input_limit_rejection.State = .{},
        } = .{},
        shell: struct {
            render_requests: render_request.RenderRequestState = .{},
        } = .{},

        withdrawn_request_id: ?u64 = null,

        pub fn withdrawAnsweredApproval(self: *@This(), agent: anytype, request_id: u64) void {
            if (agent != &self.main_agent) return;
            self.withdrawn_request_id = request_id;
            self.log.push(.withdraw);
        }
    };

    const alloc = std.testing.allocator;
    var log: OrderLog = .{};
    var app: OrderApp = .{
        .alloc = alloc,
        .log = &log,
        .main_agent = .{ .worker = .{ .log = &log } },
    };
    defer app.main_agent.approval_prompt.deinit(alloc);
    try std.testing.expect(try app.main_agent.approval_prompt.syncRequest(alloc, .{
        .id = 42,
        .label = "shell ls",
    }));

    try std.testing.expectEqual(
        ApprovalRuntime(OrderApp).ExternalOutcome.applied,
        try ApprovalRuntime(OrderApp).submitExternalDecision(&app, &app.main_agent, .deny),
    );
    try std.testing.expectEqual(@as(usize, 2), log.len);
    try std.testing.expectEqual(Event.withdraw, log.items[0]);
    try std.testing.expectEqual(Event.submit, log.items[1]);
    try std.testing.expectEqual(@as(?u64, 42), app.withdrawn_request_id);
}

test "a yes within 300 ms of an answer never goes to another agent's question (32 seeds)" {
    const Worker = struct {
        answers: usize = 0,
        pub fn submitPermissionResponse(self: *@This(), _: u64, response: permission_request.OwnedPermissionResponse) enum { accepted, stale, no_pending } {
            var owned = response;
            owned.deinit();
            self.answers += 1;
            return .accepted;
        }
    };
    const Agent = struct {
        approval_prompt: approval_prompt.ApprovalPrompt = .{},
        worker: Worker = .{},
        screen_id: u64 = 0,
    };
    // One screen; `asker` owns the question it shows.
    const ScreenApp = struct {
        alloc: std.mem.Allocator,
        main_agent: Agent = .{},
        child: Agent = .{ .screen_id = 1 },
        asker: ?*Agent = null,
        last_answer: struct { asker: ?u64 = null, ms: i64 = 0 } = .{},
        typed_over_ms: i64 = -typing_rest_ms,
        approval_screen: interaction_state.ApprovalScreenState = .{},
        input_runtime: struct {
            input_limit_rejection: input_limit_rejection.State = .{},
        } = .{},
        shell: struct {
            render_requests: render_request.RenderRequestState = .{},
        } = .{},

        pub const typing_rest_ms: i64 = 1000;
        pub fn approvalWorker(self: *@This(), agent: anytype) *Worker {
            return if (self.asker) |asker| &asker.worker else &agent.worker;
        }
    };
    const Approvals = ApprovalRuntime(ScreenApp);
    const alloc = std.testing.allocator;
    var app: ScreenApp = .{ .alloc = alloc };
    defer app.main_agent.approval_prompt.deinit(alloc);
    const askers = [_]*Agent{ &app.main_agent, &app.child };
    // The digits count from 0: 1, 2, and below 3, which is No.
    const yes = [_]approval_decision.Action{ .submit, .{ .number = 0 }, .{ .number = 1 } };
    for (0..32) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        for (0..100) |_| {
            const asker = askers[random.uintLessThan(usize, askers.len)];
            // Number 2 is an agent that closed, whose memory the asker may
            // have now.
            const last = random.uintLessThan(u64, 3);
            const key = yes[random.uintLessThan(usize, yes.len)];
            const ago: i64 = switch (random.uintLessThan(u8, 4)) {
                0 => 300,
                1 => 301,
                else => random.intRangeAtMost(i64, 0, 600),
            };
            // Every agent's first request is number 1.
            _ = try app.main_agent.approval_prompt.syncRequest(alloc, .{ .id = 1, .label = "shell ls" });
            app.main_agent.approval_prompt.last_digit_request_id = 0;
            app.asker = asker;
            const set_ms = io_mod.awakeMilliTimestamp();
            app.last_answer = .{ .asker = last, .ms = set_ms - ago };
            const before = app.last_answer;
            _ = try Approvals.handlePermissionActionBounded(&app, &app.main_agent, key, 1024);
            const latest = ago + io_mod.awakeMilliTimestamp() - set_ms;
            // No frame showed this one, so even a yes that counts is not taken
            // here; only the one that waits leaves no trace of a frame asked for.
            const waited = !app.shell.render_requests.hasReason(.modal);
            // A clock that passed the edge during the key proves nothing.
            if ((ago <= 300) == (latest <= 300)) try std.testing.expectEqual(asker.screen_id != last and ago <= 300, waited);
            try std.testing.expectEqual(@as(u8, 0), app.main_agent.approval_prompt.decision.choice_index);
            try std.testing.expectEqual(before, app.last_answer);
            try std.testing.expectEqual(@as(usize, 0), asker.worker.answers);
            app.shell.render_requests = .{};
            // A no is never held back, and starts the time for the next question.
            _ = try Approvals.handlePermissionActionBounded(&app, &app.main_agent, .{ .number = 2 }, 1024);
            try std.testing.expectEqual(@as(usize, 1), asker.worker.answers);
            try std.testing.expectEqual(@as(?u64, asker.screen_id), app.last_answer.asker);
            asker.worker.answers = 0;
            app.shell.render_requests = .{};

            // Letters typed over it, then a yes some time later. Each yes
            // that waits starts the rest again.
            _ = try app.main_agent.approval_prompt.syncRequest(alloc, .{ .id = 1, .label = "shell ls" });
            app.main_agent.approval_prompt.last_digit_request_id = 0;
            app.last_answer = .{};
            const typed: approval_decision.Action = if (random.boolean()) .{ .insert_ascii = random.intRangeAtMost(u8, ' ', '~') } else .backspace;
            _ = try Approvals.handlePermissionActionBounded(&app, &app.main_agent, typed, 1024);
            const typed_ms = app.typed_over_ms;
            try std.testing.expect(typed_ms >= set_ms);
            const rested = random.boolean();
            app.typed_over_ms -= if (rested) ScreenApp.typing_rest_ms else random.intRangeAtMost(i64, 1, 900);
            const held_ms = app.typed_over_ms;
            app.shell.render_requests = .{};
            _ = try Approvals.handlePermissionActionBounded(&app, &app.main_agent, key, 1024);
            try std.testing.expectEqual(rested, app.shell.render_requests.hasReason(.modal));
            try std.testing.expectEqual(rested, app.typed_over_ms == held_ms);
            try std.testing.expectEqual(@as(usize, 0), asker.worker.answers);
            app.typed_over_ms = io_mod.awakeMilliTimestamp();
            // Tab may have been part of the message, so the yes of an empty
            // note waits too. A letter in the note is meant for the question.
            for ([_]approval_decision.Action{ .tab, .backspace }) |edit| _ = try Approvals.handlePermissionActionBounded(&app, &app.main_agent, edit, 1024);
            try std.testing.expect(app.main_agent.approval_prompt.isAmending());
            for ([_]bool{ false, false, true }) |written| {
                if (written) _ = try Approvals.handlePermissionActionBounded(&app, &app.main_agent, .{ .insert_ascii = 'n' }, 1024);
                app.shell.render_requests = .{};
                _ = try Approvals.handlePermissionActionBounded(&app, &app.main_agent, .submit, 1024);
                try std.testing.expectEqual(written, app.shell.render_requests.hasReason(.modal));
                try std.testing.expectEqual(@as(usize, 0), asker.worker.answers);
            }
            app.main_agent.approval_prompt.clearAfterAcceptedSubmission(alloc);
            _ = try app.main_agent.approval_prompt.syncRequest(alloc, .{ .id = 1, .label = "shell ls" });
            app.typed_over_ms = io_mod.awakeMilliTimestamp();
            _ = try Approvals.handlePermissionActionBounded(&app, &app.main_agent, .{ .number = 2 }, 1024);
            try std.testing.expectEqual(@as(usize, 1), asker.worker.answers);
            asker.worker.answers = 0;
            app.typed_over_ms = -ScreenApp.typing_rest_ms;
            app.shell.render_requests = .{};
        }
    }
}
