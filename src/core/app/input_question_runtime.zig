const std = @import("std");
const question_prompt = @import("../agent/question_prompt.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const edit_contract = @import("../input/editor_state.zig");
const gesture_state = @import("../input/gesture_state.zig");
const input_action = @import("../input/input_action.zig");
const input_limit_rejection = @import("../input/input_limit_rejection.zig");
const question_ui = @import("../../ui/footer/question_ui.zig");
const question_freeform_layout = @import("../../ui/footer/question_freeform_layout.zig");
const input_interrupt_runtime = @import("input_interrupt_runtime.zig");
const app_worker_runtime = @import("app_worker_runtime.zig");
const agents = @import("../agents/agents.zig");

pub fn QuestionRuntime(comptime App: type) type {
    return struct {
        const AppAgent = if (@hasField(App, "main_agent")) @FieldType(App, "main_agent") else struct {};
        const interrupt = input_interrupt_runtime.InterruptRuntime(App);

        fn handleQuestionAction(app: *App, agent: *AppAgent, action: question_prompt.Action) !bool {
            return switch (try handleQuestionActionWithLimit(app, agent, action, null)) {
                .consumed => true,
                .ignored => false,
                .limit_exceeded => unreachable,
            };
        }

        pub fn handleQuestionActionBounded(
            app: *App,
            agent: *AppAgent,
            action: question_prompt.Action,
            max_len: usize,
        ) !edit_contract.ByteResult {
            return handleQuestionActionWithLimit(app, agent, action, max_len);
        }

        fn handleQuestionActionWithLimit(
            app: *App,
            agent: *AppAgent,
            action: question_prompt.Action,
            max_len: ?usize,
        ) !edit_contract.ByteResult {
            // Never let `Enter` or a digit ordinal submit a question option
            // right after an earlier byte/action was dropped by the replay
            // guard, CPR fence, or orphan discard (`RULES.md` S1).
            const blocks_answer = switch (action) {
                .submit, .select_ordinal => true,
                else => false,
            };
            if (comptime @hasField(App, "question_committed_stamp") and @hasField(@TypeOf(agent.question_prompt), "stamp")) {
                if (blocks_answer and agent.question_prompt.stamp != 0 and app.question_committed_stamp != agent.question_prompt.stamp) {
                    debug_trace.logf("input", "question_answer_blocked reason=uncommitted_frame", .{});
                    try rerenderQuestionBlock(app);
                    return .consumed;
                }
            }
            if (comptime @hasField(App, "terminal_input_runtime")) {
                if (blocks_answer and app.terminal_input_runtime.decisionAffirmativeInputBlocked()) {
                    app.terminal_input_runtime.decision_dropped_input_guard = true;
                    app.terminal_input_runtime.orphan_discard_hint_shown = true;
                    debug_trace.logf("input", "question_answer_blocked reason=dropped_input_before_enter", .{});
                    try rerenderQuestionBlock(app);
                    return .consumed;
                }
            }
            const event = if (max_len) |limit|
                try agent.question_prompt.applyBounded(app.alloc, action, limit)
            else
                try agent.question_prompt.apply(app.alloc, action);
            switch (event) {
                .none => return if (questionActionConsumesNoop(action)) .consumed else .ignored,
                .redraw, .decision => {
                    try rerenderQuestionBlock(app);
                    return .consumed;
                },
                .all_decided => {
                    try submitQuestionBatch(app, agent);
                    return .consumed;
                },
                .cancelled => {
                    try cancelQuestionPrompt(app, agent);
                    return .consumed;
                },
                .limit_exceeded => return .limit_exceeded,
            }
        }

        fn answerWaitIfActive(app: *App, agent: *AppAgent, choice: question_prompt.WaitChoice) !bool {
            if (!agent.question_prompt.isWait()) return false;
            if (comptime @hasDecl(App, "answerLentWait")) _ = try app.answerLentWait(choice) else agent.question_prompt.discard(app.alloc, "wait");
            return true;
        }

        pub fn cancelQuestionPrompt(app: *App, agent: *AppAgent) !void {
            if (try answerWaitIfActive(app, agent, .cancel)) return;
            if (comptime @hasDecl(App, "answerLentQuestion")) {
                if (try app.answerLentQuestion(agent, cancelQuestionPrompt)) return;
            }
            const route_recovery = isRouteRecoveryPrompt(agent);
            const mcp_elicitation = isMcpElicitationPrompt(agent);
            // A /compact's question belongs to no turn: Esc answers it No,
            // and the compaction's own line says so.
            const compaction = isCompactionPrompt(agent);
            interrupt.traceInterruptRequested(app, agent, "input_question");
            // The turn the cancel reached, kept before the worker can end it
            // and clear its id.
            var cancelled_turn: ?agents.NoticeTurn = null;
            if (!route_recovery and !compaction) {
                if (comptime @hasDecl(App, "noteUserStop")) app.noteUserStop(agent);
                cancelled_turn = interrupt.cancelShownTurn(agent, .kept_in_log, interrupt.cancelQuestion(app));
            }
            app_worker_runtime.Runtime(App).clearPacer(app, "cancel_question");
            if (!route_recovery and !mcp_elicitation and !compaction) try finalizeQuestionTranscript(app, agent, .{ .cancelled = cancelled_turn });
            try agent.worker.submitQuestionBatchAnswer(std.heap.c_allocator, null, null);
            agent.question_prompt.discard(app.alloc, "cancelled");
            app.input_runtime.input_limit_rejection = input_limit_rejection.clear();
            const gesture_transition = gesture_state.disarmEscapeClear(
                app.input_runtime.gestures,
            );
            app.input_runtime.gestures = gesture_transition.next;
            app.stopStream(agent);
            app.shell.render_requests.request(.modal);
        }

        pub fn submitQuestionBatch(app: *App, agent: *AppAgent) !void {
            if (agent.question_prompt.isWait()) {
                const e = agent.question_prompt.entries.items[0];
                _ = try answerWaitIfActive(app, agent, agent.question_prompt.waitChoiceAt(e.confirmed_choice_index orelse e.choice_index) orelse .cancel);
                return;
            }
            if (comptime @hasDecl(@TypeOf(agent.question_prompt), "selectedIsOpenScreen") and @hasDecl(App, "answerLentWait")) {
                if (agent.question_prompt.selectedIsOpenScreen() and try app.answerLentWait(.open_screen)) return;
            }
            if (comptime @hasDecl(App, "answerLentQuestion")) {
                if (try app.answerLentQuestion(agent, submitQuestionBatch)) return;
            }
            if (comptime @hasDecl(App, "screenAgentId")) {
                debug_trace.eventf("host", "question_answered", .{}, "agent={s} screen={s}", .{
                    app.subagentIdOf(agent) orelse "main",
                    app.screenAgentId(),
                });
            }
            var labels: std.ArrayList([]const u8) = .empty;
            defer labels.deinit(app.alloc);
            try labels.ensureTotalCapacity(app.alloc, agent.question_prompt.entries.items.len);
            for (agent.question_prompt.entries.items) |entry| {
                labels.appendAssumeCapacity(entry.answer.?);
            }

            if (!isRouteRecoveryPrompt(agent) and !isMcpElicitationPrompt(agent) and !isCompactionPrompt(agent)) {
                try finalizeQuestionTranscript(app, agent, .answered);
            }
            try agent.worker.submitQuestionBatchAnswer(std.heap.c_allocator, labels.items, null);
            agent.question_prompt.resetAfterSubmission(app.alloc);
            app.input_runtime.input_limit_rejection = input_limit_rejection.clear();
            app.shell.render_requests.request(.modal);
        }

        pub fn submitExternalAnswers(app: *App, agent: *AppAgent, answers: []const []const u8) !bool {
            if (!agent.question_prompt.isActive()) return false;
            if (answers.len != agent.question_prompt.entries.items.len) return false;
            for (agent.question_prompt.entries.items, answers) |*entry, answer_text| {
                entry.confirmed_freeform_buffer.clearRetainingCapacity();
                try entry.confirmed_freeform_buffer.appendSlice(app.alloc, answer_text);
                entry.answer = entry.confirmed_freeform_buffer.items;
            }
            try submitQuestionBatch(app, agent);
            return true;
        }

        fn rerenderQuestionBlock(app: *App) !void {
            app.shell.render_requests.request(.modal);
        }

        fn isRouteRecoveryPrompt(agent: *AppAgent) bool {
            const Worker = @TypeOf(agent.worker);
            if (comptime @hasDecl(Worker, "pendingQuestionBatchSource")) {
                return agent.worker.pendingQuestionBatchSource() == worker_runtime.QuestionPromptSource.route_recovery;
            }
            return false;
        }

        fn isMcpElicitationPrompt(agent: *AppAgent) bool {
            const Worker = @TypeOf(agent.worker);
            if (comptime @hasDecl(Worker, "pendingQuestionBatchSource")) {
                return agent.worker.pendingQuestionBatchSource() == worker_runtime.QuestionPromptSource.mcp_elicitation;
            }
            return false;
        }

        fn isCompactionPrompt(agent: *AppAgent) bool {
            const Worker = @TypeOf(agent.worker);
            if (comptime @hasDecl(Worker, "pendingQuestionBatchSource")) {
                return agent.worker.pendingQuestionBatchSource() == worker_runtime.QuestionPromptSource.compaction;
            }
            return false;
        }

        /// How a question prompt ended: answered, or cancelled, with the turn
        /// the cancel reached, if any.
        const QuestionEnd = union(enum) { answered, cancelled: ?agents.NoticeTurn };

        fn finalizeQuestionTranscript(app: *App, agent: *AppAgent, end: QuestionEnd) !void {
            // A turn whose session keeps the cancel's mark says "Cancelling…"
            // until the mark is synced; the worker's tick then says
            // "Cancelled" (D108, `tests/tla/recovery/Resume.tla`
            // ShownCancelKept). A cancel that reached no turn has no mark to
            // wait for (`tests/tla/turn_cancel/TurnCancel.tla` HeldNoticesSettle).
            const cancelled = end == .cancelled;
            if (comptime @hasField(AppAgent, "cancel_notice")) {
                if (end == .cancelled) if (end.cancelled) |turn| if (interrupt.cancelMarkDue(agent)) {
                    const text = try question_ui.composeCancelResolution(app.alloc, "Cancelling\u{2026}");
                    defer app.alloc.free(text);
                    // A pinned line of its own, which the settle changes in
                    // place wherever later lines put it.
                    const line: u32 = if (comptime @hasDecl(@TypeOf(app.shell), "appendPinnedLine"))
                        try app.shell.appendPinnedLine(app.alloc, text, .question_resolution)
                    else blk: {
                        _ = try app.appendReplaceableTranscriptLineClassified(text, .question_resolution);
                        break :blk 0;
                    };
                    try app_worker_runtime.takeCancelNoticeOnScreen(app, agent, .{ .turn = turn, .shown_on = .question, .line = line });
                    app.shell.render_requests.request(.modal);
                    return;
                };
            }
            if (cancelled) {
                const text = try question_ui.composeQuestionResolutions(
                    app.alloc,
                    &agent.question_prompt,
                    true,
                    app.shell.layout.cols,
                );
                defer app.alloc.free(text);
                _ = try app.appendReplaceableTranscriptLineClassified(text, .question_resolution);
            } else {
                // The transcript keeps the answers, not rows, so the block
                // re-wraps when the terminal is resized.
                const answers = try question_ui.resolvedAnswers(app.alloc, &agent.question_prompt);
                defer app.alloc.free(answers);
                _ = try app.appendQuestionAnswers(answers);
            }
            app.shell.render_requests.request(.modal);
        }

        pub fn routeQuestionEscapeAction(
            app: *App,
            agent: *AppAgent,
            action: input_action.Action,
            question_action: ?question_prompt.Action,
        ) !void {
            app.input_runtime.vertical_navigation.reset();
            app.input_runtime.input_limit_rejection = input_limit_rejection.clear();
            if (question_action) |typed| {
                if (try handleQuestionAction(app, agent, typed)) return;
            }
            if (agent.question_prompt.isFreeformSelected()) {
                switch (action) {
                    .cursor_up => {
                        // At the top of the freeform draft, Up leaves the
                        // slot and resumes option navigation.
                        if (!moveFreeformCursorVertical(app, agent, .up)) {
                            agent.question_prompt.moveChoice(-1);
                        }
                        try rerenderQuestionBlock(app);
                        return;
                    },
                    .cursor_down => {
                        if (!moveFreeformCursorVertical(app, agent, .down)) {
                            agent.question_prompt.moveChoice(1);
                        }
                        try rerenderQuestionBlock(app);
                        return;
                    },
                    else => {},
                }
            }

            switch (action) {
                .cursor_up => {
                    agent.question_prompt.moveChoice(-1);
                    try rerenderQuestionBlock(app);
                },
                .cursor_down => {
                    agent.question_prompt.moveChoice(1);
                    try rerenderQuestionBlock(app);
                },
                .cursor_left, .word_left => {
                    switch (agent.question_prompt.retreatToPrevious()) {
                        .redraw => try rerenderQuestionBlock(app),
                        else => {},
                    }
                },
                .cursor_right, .word_right => {
                    // Enter advances; right arrow remains inert to avoid skipping answers.
                },
                else => {},
            }
        }

        fn moveFreeformCursorVertical(
            app: *App,
            agent: *AppAgent,
            direction: question_freeform_layout.Direction,
        ) bool {
            const view = agent.question_prompt.freeformCursorView() orelse return false;
            const movement = question_freeform_layout.moveCursor(
                view.buffer,
                view.cursor,
                question_freeform_layout.contentWidth(
                    view.choice_index,
                    app.shell.layout.cols,
                ),
                direction,
                view.preferred_column,
            );
            agent.question_prompt.applyFreeformCursorMove(
                movement.cursor,
                movement.preferred_column,
            );
            return movement.moved;
        }

        fn questionActionConsumesNoop(action: question_prompt.Action) bool {
            return switch (action) {
                .backspace, .insert_ascii, .edit_freeform => true,
                else => false,
            };
        }
    };
}

test "a question's cancel in a later turn parks the notice of an earlier turn that did not settle, and names the turn it cancelled after the worker ended it (D108)" {
    // Turn 40's cancel still says "Cancelling…" when turn 41 asks a
    // question and the person cancels it. Turn 40's notice must wait below
    // the later turn, not be dropped (`tests/tla/turn_cancel/TurnCancel.tla`
    // NoticeOffLaterRows). The worker ends turn 41 before the transcript
    // says "Cancelling…", and the notice still names turn 41, the turn the
    // cancel reached, not "no turn" (HeldNoticesSettle).
    const alloc = std.testing.allocator;
    const saved_session: u8 = 0;
    const App = struct {
        alloc: std.mem.Allocator,
        lines: usize = 0,
        main_agent: struct {
            worker: worker_runtime.WorkerRuntime = .{},
            question_prompt: question_prompt.QuestionPrompt = .{},
            // A saved session, so the cancel says "Cancelling…" first.
            session_persistence: struct { v2: ?*const u8 = &saved_session } = .{},
            cancel_notice: @FieldType(agents.Agent, "cancel_notice") = null,
            closing_cancel_notices: @FieldType(agents.Agent, "closing_cancel_notices") = .{},
        } = .{},
        shell: struct {
            layout: struct { cols: u16 = 80 } = .{},
            render_requests: struct {
                fn request(_: *@This(), _: anytype) void {}
            } = .{},
        } = .{},

        pub fn appendReplaceableTranscriptLineClassified(self: *@This(), _: []const u8, _: anytype) !void {
            self.lines += 1;
        }

        fn appendQuestionAnswers(_: *@This(), _: anytype) !void {}

        /// Its own agent is the one on its screen (`agents.screenAgentOf`).
        pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }
    };
    var app: App = .{ .alloc = alloc };
    const agent = &app.main_agent;
    defer agent.worker.deinit(alloc);
    agent.cancel_notice = .{ .turn = agents.NoticeTurn.of(40).?, .shown_on = .line };
    try std.testing.expect(agent.worker.beginDirectProcessing(41));
    agent.worker.finishProcessing();
    try std.testing.expectEqual(@as(u64, 0), agent.worker.activeTurnId());

    try QuestionRuntime(App).finalizeQuestionTranscript(&app, agent, .{ .cancelled = agents.NoticeTurn.of(41) });
    try std.testing.expectEqual(@as(usize, 1), app.lines);
    try std.testing.expectEqual(@as(u64, 41), agent.cancel_notice.?.turn.id());
    try std.testing.expect(agent.cancel_notice.?.shown_on == .question);
    try std.testing.expectEqual(@as(usize, 1), agent.closing_cancel_notices.len);
    try std.testing.expectEqual(@as(u64, 40), agent.closing_cancel_notices.slice()[0].turn.id());
}

test "a question's cancel that reached no turn keeps no notice and says Cancelled at once (D108)" {
    // No turn ran when the person cancelled the question, so no mark will
    // keep a cancel and no notice could settle
    // (`tests/tla/turn_cancel/TurnCancel.tla` HeldNoticesSettle).
    const alloc = std.testing.allocator;
    const saved_session: u8 = 0;
    const App = struct {
        alloc: std.mem.Allocator,
        lines: usize = 0,
        main_agent: struct {
            worker: worker_runtime.WorkerRuntime = .{},
            question_prompt: question_prompt.QuestionPrompt = .{},
            session_persistence: struct { v2: ?*const u8 = &saved_session } = .{},
            cancel_notice: @FieldType(agents.Agent, "cancel_notice") = null,
            closing_cancel_notices: @FieldType(agents.Agent, "closing_cancel_notices") = .{},
        } = .{},
        shell: struct {
            layout: struct { cols: u16 = 80 } = .{},
            render_requests: struct {
                fn request(_: *@This(), _: anytype) void {}
            } = .{},
        } = .{},

        pub fn appendReplaceableTranscriptLineClassified(self: *@This(), _: []const u8, _: anytype) !void {
            self.lines += 1;
        }

        fn appendQuestionAnswers(_: *@This(), _: anytype) !void {}

        /// Its own agent is the one on its screen (`agents.screenAgentOf`).
        pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }
    };
    var app: App = .{ .alloc = alloc };
    const agent = &app.main_agent;
    defer agent.worker.deinit(alloc);
    defer agent.question_prompt.deinit(alloc);

    try QuestionRuntime(App).finalizeQuestionTranscript(&app, agent, .{ .cancelled = null });
    try std.testing.expectEqual(@as(usize, 1), app.lines);
    try std.testing.expect(agent.cancel_notice == null);
    try std.testing.expectEqual(@as(usize, 0), agent.closing_cancel_notices.len);
}
