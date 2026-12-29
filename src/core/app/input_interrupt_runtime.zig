const std = @import("std");
const agents = @import("../agents/agents.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const diagnostics = @import("../workspace/diagnostics.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const shell_runtime = @import("../../ui/shell_runtime.zig");
const app_worker_runtime = @import("app_worker_runtime.zig");

const CancellationTarget = enum {
    none,
    agent_turn,
    context_compaction,
};

fn cancellationTarget(
    stream_active: bool,
    compaction_status: worker_runtime.ContextCompactionStatus,
) CancellationTarget {
    if (stream_active) return .agent_turn;
    return switch (compaction_status) {
        .idle => .none,
        .queued, .running => .context_compaction,
    };
}

test "cancellation target distinguishes agent turns and manual compaction" {
    try std.testing.expectEqual(
        CancellationTarget.none,
        cancellationTarget(false, .idle),
    );
    try std.testing.expectEqual(
        CancellationTarget.agent_turn,
        cancellationTarget(true, .idle),
    );
    try std.testing.expectEqual(
        CancellationTarget.context_compaction,
        cancellationTarget(false, .queued),
    );
    try std.testing.expectEqual(
        CancellationTarget.context_compaction,
        cancellationTarget(false, .running),
    );
    try std.testing.expectEqual(
        CancellationTarget.agent_turn,
        cancellationTarget(true, .running),
    );
}

pub fn InterruptRuntime(comptime App: type) type {
    return struct {
        const AppAgent = if (@hasField(App, "main_agent")) @FieldType(App, "main_agent") else struct {};
        fn ownsPromptRefresh(app: *App, agent: *AppAgent) bool {
            if (comptime !@hasField(App, "auth") or !@hasDecl(@TypeOf(app.auth), "promptRefreshPending")) return false;
            if (!app.auth.promptRefreshPending()) return false;
            if (comptime !agents.hasAgentField(App, "submission")) return false;
            if (agent.submission.compaction_pending) return true;
            return if (agent.submission.pending) |p| p.phase == .adopted and !p.credential_admitted else false;
        }

        pub fn hasActiveOperation(app: *App, agent: *AppAgent) bool {
            if (comptime @hasField(App, "auth")) {
                if (comptime @hasDecl(@TypeOf(app.auth), "providerPreparationPending")) {
                    if (app.auth.providerPreparationPending()) return true;
                }
            }
            if (ownsPromptRefresh(app, agent)) return true;
            // A setting change that waits for its hooks is active work too (RULES D6).
            // A finished check waits only for the tick, so Esc and Ctrl-C keep their normal meaning then.
            if (comptime @hasField(App, "hook_gate")) {
                if (app.hook_gate.cancelable()) return true;
            }
            // A `/hook test` counts as active work, so Esc and Ctrl-C reach it. Other `/hook` verbs do not.
            if (comptime @hasField(App, "hook_job")) {
                if (app.hook_job.cancelable()) return true;
            }
            // So is a `/skills install` that still clones or copies.
            if (comptime @hasField(App, "skills_install_job")) {
                if (app.skills_install_job.cancelable()) return true;
            }
            return activeCancellationTarget(agent) != .none;
        }

        pub fn dismissCompactionFeedback(app: *App, agent: *AppAgent) bool {
            if (comptime !@hasDecl(@TypeOf(agent.worker), "compactionActivitySnapshot")) return false;
            const observed = agent.worker.compactionActivitySnapshot();
            const op = observed.operation orelse return false;
            if (!op.visible(@import("../shared/io.zig").milliTimestamp())) return false;
            if (!agent.worker.dismissCompactionActivity(op.id, observed.revision)) return false;
            app.shell.render_requests.request(.footer);
            return true;
        }

        /// Stops the active work that `press` reached, and keeps the key and
        /// what it stopped for `/trace` (`diagnostics.recordKeyStop`), also
        /// when the screen update after the stop fails.
        pub fn cancelActiveOperation(app: *App, agent: *AppAgent, press: diagnostics.StopKeyPress) !void {
            var stop: diagnostics.KeyStop = .{
                .key = press.key,
                .esc_gap_ms = press.esc_gap_ms,
                .subagent_id = traceSubagentId(agent),
                .chat = traceChat(app, agent),
            };
            defer diagnostics.recordKeyStop(stop);
            try stopActiveOperation(app, agent, &stop);
        }

        /// Sets `stop.stopped`, and `stop.turn_id` for a turn, once the work
        /// is stopped.
        fn stopActiveOperation(app: *App, agent: *AppAgent, stop: *diagnostics.KeyStop) !void {
            if (comptime @hasField(App, "auth")) {
                if (comptime @hasDecl(@TypeOf(app.auth), "cancelProviderPreparation")) {
                    if (app.auth.cancelProviderPreparation()) {
                        stop.stopped = .provider_preparation;
                        if (comptime @hasDecl(App, "cancelPendingSubmission")) _ = App.cancelPendingSubmission(app, agent);
                        app.shell.render_requests.request(.footer);
                        return;
                    }
                }
            }
            if (ownsPromptRefresh(app, agent)) {
                const restored = stop.key != .ctrl_c and (if (comptime @hasDecl(App, "cancelPendingRefreshToComposer")) App.cancelPendingRefreshToComposer(app, agent) else false);
                if (restored or (if (comptime @hasDecl(App, "cancelPendingSubmission")) App.cancelPendingSubmission(app, agent) else false)) {
                    stop.stopped = .provider_preparation;
                    app.shell.render_requests.request(.footer);
                    return;
                }
            }
            if (comptime @hasField(App, "hook_gate")) {
                if (app.hook_gate.cancel()) {
                    stop.stopped = .hook;
                    app.shell.render_requests.request(.footer);
                    return;
                }
            }
            if (comptime @hasField(App, "hook_job")) {
                if (app.hook_job.cancel()) {
                    stop.stopped = .hook;
                    app.shell.render_requests.request(.footer);
                    return;
                }
            }
            if (comptime @hasField(App, "skills_install_job")) {
                if (app.skills_install_job.cancel()) {
                    stop.stopped = .skills_install;
                    app.shell.render_requests.request(.footer);
                    return;
                }
            }
            if (activeCancellationTarget(agent) == .context_compaction) {
                if (comptime !@hasDecl(
                    @TypeOf(agent.worker),
                    "cancelContextCompaction",
                )) return;
                const cancelled = agent.worker.cancelContextCompaction(
                    std.heap.c_allocator,
                );
                if (!cancelled) return;
                stop.stopped = .compaction;
                app_worker_runtime.Runtime(App).clearPacer(app, "cancel_compaction");
                if (comptime @hasDecl(App, "playCancelSound")) app.playCancelSound();
                app.shell.render_requests.request(.footer);
                return;
            }
            if (!agent.stream.active) return;
            // Pending approval keeps the stream active until resolution.
            // Avoid duplicate cancellation notices once the worker is cancelled.
            if (turnCancelled(agent)) return;
            const compacting = if (comptime @hasDecl(@TypeOf(agent.worker), "compactionActivitySnapshot")) blk: {
                const observed = agent.worker.compactionActivitySnapshot();
                break :blk if (observed.operation) |op| op.active() else false;
            } else false;
            const tool_active = activeToolStatusCount(app) > 0;
            const question = cancelQuestion(app);
            debug_trace.logf("input", "cancel active operation queued={d}", .{agent.worker.queuedPromptCount()});
            traceInterruptRequested(app, agent, "input_active_stream");
            if (comptime @hasDecl(App, "noteUserStop")) app.noteUserStop(agent);
            // Named before the cancel, which names it too: the worker can end
            // the turn and clear it while this press still rewrites the
            // transcript. The turn's saved end keeps what this line asks, so
            // a resume shows the same line.
            const cancelled_turn = cancelShownTurn(agent, .kept_in_log, question);
            if (cancelled_turn) |turn| {
                stop.stopped = .turn;
                stop.turn_id = turn.id();
            }
            try app.shell.freezeAssistantTail(app.alloc, "cancel");
            app_worker_runtime.Runtime(App).clearPacer(app, "cancel");
            if (comptime @hasDecl(App, "playCancelSound")) app.playCancelSound();
            if (compacting) {
                app.shell.render_requests.request(.footer);
                return;
            }
            // A turn whose session keeps the cancel's mark says "Cancelling…"
            // until the mark is synced; the worker's tick then says
            // "Cancelled" (D108, `tests/tla/recovery/Resume.tla`
            // ShownCancelKept). A turn with no saved session has nothing a
            // later start could continue, so it says "Cancelled" at once.
            const mark_due = cancelMarkDue(agent);
            // A press that cancelled no turn, as when the worker ended it on
            // its own first, writes no "Cancelled" and no "Cancelling…" line,
            // marks no tool row Cancelled, and keeps no notice: "Cancelled"
            // would be false, and no turn's end would replace the line
            // (`tests/tla/cancel_notice/CancelNotice.tla` NoFalseCancel,
            // Settle, `tests/tla/turn_cancel/TurnCancel.tla`
            // HeldNoticesSettle). Running tool rows still say "Cancelling…"
            // when a mark is due: that is only their status, which the
            // turn's drained end replaces with how each call ended.
            // The "Cancelling…" line's entry, which the settle changes in place.
            var line_entry: u32 = 0;
            if (tool_active) {
                if (mark_due) {
                    _ = try shell_runtime.presentActiveToolCancelling(app.alloc, &app.shell);
                } else if (cancelled_turn != null) {
                    _ = try shell_runtime.presentActiveToolCancellation(app.alloc, &app.shell);
                }
            } else if (comptime @hasField(App, "metrics")) {
                if (cancelled_turn != null) {
                    if (mark_due)
                        line_entry = try shell_runtime.writeTurnCancelling(app.alloc, &app.shell, &app.metrics, question)
                    else
                        line_entry = try shell_runtime.writeTurnCancellationReturningEntryId(app.alloc, &app.shell, &app.metrics, true, question);
                    if (comptime @hasField(AppAgent, "cancel_line_entry_id")) {
                        agent.cancel_line_entry_id = line_entry;
                    }
                }
            }
            if (comptime @hasField(AppAgent, "cancel_notice")) {
                if (mark_due) if (cancelled_turn) |turn| try app_worker_runtime.takeCancelNoticeOnScreen(app, agent, .{
                    .turn = turn,
                    .shown_on = if (tool_active) .tool_rows else .line,
                    .asks = question == .ask,
                    .line = line_entry,
                });
            }
            if (cancelled_turn != null) if (comptime @hasDecl(@TypeOf(app.shell), "worker_status_state")) {
                _ = app.shell.worker_status_state().clear_route_recovery();
            };
            if (tool_active) {
                app.shell.render_requests.request(.footer);
                return;
            }
            agent.stream = .{};
            app.shell.render_requests.request(.footer);
        }

        /// Cancels the turn on `agent`'s screen, the one that runs now, and no
        /// turn that begins after it, in one step under the worker's lock,
        /// with what its "Cancelled" line asks (`question`); its log keeps
        /// the cancel as `keep` says (D108,
        /// `tests/tla/subagent/TurnStop.tla` StopOnlyItsTurn). Returns the
        /// turn it cancelled, or null when none ran: then the worker ended
        /// it first, and no notice may name it
        /// (`tests/tla/cancel_notice/CancelNotice.tla` NoFalseCancel).
        pub fn cancelShownTurn(agent: *AppAgent, keep: worker_runtime.CancelKeep, question: shell_runtime.CancelQuestion) ?agents.NoticeTurn {
            const Worker = @TypeOf(agent.worker);
            // Read before the cancel, which can end the turn and clear it.
            const turn_id: u64 = if (comptime @hasDecl(Worker, "activeTurnId")) agent.worker.activeTurnId() else 0;
            if (comptime @hasDecl(Worker, "cancelTurnOnScreen")) {
                if (!agent.worker.cancelTurnOnScreen(turn_id, keep, question)) return null;
            } else if (comptime @hasDecl(Worker, "requestInteractiveCancel")) {
                agent.worker.requestInteractiveCancel(question);
            } else {
                agent.worker.requestCancel();
            }
            return agents.NoticeTurn.of(turn_id);
        }

        /// As `cancelShownTurn`, and declines the permission request the
        /// turn waits on, which the person's approval prompt shows.
        pub fn cancelShownApproval(agent: *AppAgent, keep: worker_runtime.CancelKeep) void {
            if (comptime @hasDecl(@TypeOf(agent.worker), "cancelRunningTurn")) {
                _ = agent.worker.cancelRunningTurn(agent.worker.activeTurnId(), keep, .approval);
                return;
            }
            agent.worker.cancelApprovalTurn();
        }

        /// The one decision of what the turn's "Cancelled" line asks: nothing
        /// when the cancel stops a request that failed, as the status line
        /// shows it (`types.RouteRecoveryStatus.stopsFailedRequest`).
        pub fn cancelQuestion(app: *App) shell_runtime.CancelQuestion {
            if (comptime !@hasDecl(@TypeOf(app.shell), "worker_status_state")) return .ask;
            return app.shell.worker_status_state().cancelQuestion();
        }

        /// Whether the turn's session writes the cancel's durable mark, so
        /// the transcript waits for it before it says "Cancelled".
        pub fn cancelMarkDue(agent: *AppAgent) bool {
            if (comptime !agents.hasAgentField(App, "session_persistence") or
                !@hasField(AppAgent, "cancel_notice") or
                !@hasDecl(@TypeOf(agent.worker), "turnFinal")) return false;
            return agent.session_persistence.v2 != null;
        }

        pub fn traceInterruptRequested(app: *App, agent: *AppAgent, source: []const u8) void {
            const approval_active = agent.approval_prompt.isActive();
            const question_active = agent.question_prompt.isActive();
            const tool_status_count = activeToolStatusCount(app);
            const pending_tool_call = approval_active or tool_status_count > 0;
            const running_tool = tool_status_count > 0 and !approval_active and !question_active;
            const active_streamed_text_response = agent.stream.active and !pending_tool_call and !question_active;
            debug_trace.eventf(
                "interrupt",
                "cancel_requested",
                .{},
                "source={s} stream_active={s} active_streamed_text_response={s} pending_tool_call={s} approval_prompt={s} running_tool={s} stream_activity_count={d} last_activity_kind={s}",
                .{
                    source,
                    if (agent.stream.active) "true" else "false",
                    if (active_streamed_text_response) "true" else "false",
                    if (pending_tool_call) "true" else "false",
                    if (approval_active) "true" else "false",
                    if (running_tool) "true" else "false",
                    agent.stream.chunks,
                    if (agent.stream.last_activity_kind) |kind| @tagName(kind) else "none",
                },
            );
        }

        /// The subagent number the trace gives `agent`'s work, or 0 for an
        /// instance's own.
        fn traceSubagentId(agent: *AppAgent) u64 {
            if (comptime !@hasField(AppAgent, "child_run")) return 0;
            const run = agent.child_run orelse return 0;
            return run.subagent_id;
        }

        /// The chat `/trace` puts `agent`'s work in, or 0 for an app whose
        /// agents keep no chat.
        fn traceChat(app: *App, agent: *AppAgent) u64 {
            if (comptime !agents.hasAgentField(App, "trace_chat")) return 0;
            return agents.traceChatOf(agent, &app.main_agent);
        }

        fn activeToolStatusCount(app: *App) usize {
            if (comptime !@hasDecl(@TypeOf(app.shell), "activeToolActivityCount")) {
                return 0;
            }
            return shell_runtime.activeToolActivityCount(&app.shell);
        }

        /// Whether the agent's turn is already cancelled. A steer's
        /// interrupt of the model is not a cancel, so the user's cancel
        /// still stops the turn and its workspace captures.
        fn turnCancelled(agent: *AppAgent) bool {
            if (comptime @hasDecl(@TypeOf(agent.worker), "isTurnCancelRequested")) return agent.worker.isTurnCancelRequested();
            return agent.worker.isCancelRequested();
        }

        fn activeCancellationTarget(agent: *AppAgent) CancellationTarget {
            const status = if (comptime @hasDecl(
                @TypeOf(agent.worker),
                "contextCompactionStatus",
            ))
                agent.worker.contextCompactionStatus()
            else
                worker_runtime.ContextCompactionStatus.idle;
            return cancellationTarget(agent.stream.active, status);
        }
    };
}

test "idle compaction feedback dismissal is scoped and never cancels active work" {
    const FakeApp = struct {
        main_agent: struct {
            worker: worker_runtime.WorkerRuntime = .{},
        } = .{},
        shell: struct { render_requests: @import("../../ui/render_request.zig").RenderRequestState = .{} } = .{},

        fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }
    };
    var app: FakeApp = .{};
    defer app.agent().worker.deinit(std.testing.allocator);
    const id = app.agent().worker.beginCompactionActivity(.manual, null);
    try std.testing.expect(!InterruptRuntime(FakeApp).dismissCompactionFeedback(&app, (&app).agent()));
    app.agent().worker.settleCompactionActivity(id, .{ .outcome = .cancelled });
    try std.testing.expect(InterruptRuntime(FakeApp).dismissCompactionFeedback(&app, (&app).agent()));
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
    try std.testing.expect(!app.agent().worker.isCancelRequested());
    try std.testing.expect(!InterruptRuntime(FakeApp).dismissCompactionFeedback(&app, (&app).agent()));
}

test "a hook check that finished is not active work while it waits for the tick" {
    // A change whose check is done but not yet taken: it still waits, and Esc can no longer stop it.
    const FinishedGate = struct {
        fn cancelable(_: *const @This()) bool {
            return false;
        }
        fn cancel(_: *@This()) bool {
            return false;
        }
    };
    const FakeApp = struct {
        main_agent: struct {
            worker: worker_runtime.WorkerRuntime = .{},
            stream: struct { active: bool = false } = .{},
        } = .{},
        hook_gate: FinishedGate = .{},

        fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }
    };
    var app: FakeApp = .{};
    defer app.agent().worker.deinit(std.testing.allocator);
    try std.testing.expect(!InterruptRuntime(FakeApp).hasActiveOperation(&app, (&app).agent()));
}

test "a steer's interrupt of the model leaves the user's cancel to stop the turn" {
    const alloc = std.testing.allocator;
    const FakeApp = struct {
        main_agent: struct {
            worker: worker_runtime.WorkerRuntime = .{},
        } = .{},

        fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }
    };
    var app: FakeApp = .{};
    const worker = &app.agent().worker;
    defer worker.deinit(alloc);
    try std.testing.expect(worker.beginDirectProcessing(41));
    defer worker.finishProcessing();
    try worker.admitInteractivePrompt(alloc, .{
        .author = .user,
        .prompt = try alloc.dupe(u8, "follow-up"),
        .images = &.{},
        .model = try alloc.dupe(u8, "model"),
        .api_key = try alloc.dupe(u8, "key"),
        .permission_mode = .auto,
        .history = try alloc.alloc(@import("../shared/types.zig").HistoryTurn, 0),
        .grants = try alloc.alloc(@import("../shared/types.zig").PermissionGrant, 0),
    });
    try std.testing.expect(worker.isCancelRequested());
    try std.testing.expect(!InterruptRuntime(FakeApp).turnCancelled((&app).agent()));
    worker.requestInteractiveCancel(.ask);
    try std.testing.expect(InterruptRuntime(FakeApp).turnCancelled((&app).agent()));
}

test "a cancel drops the finished turn the pacer held, so a later report is not held" {
    const alloc = std.testing.allocator;
    const types = @import("../shared/types.zig");
    const Prompt = struct {
        fn isActive(_: *const @This()) bool {
            return false;
        }
    };
    const App = struct {
        alloc: std.mem.Allocator,
        main_agent: struct {
            worker: worker_runtime.WorkerRuntime = .{},
            stream: struct { active: bool = false, chunks: usize = 0, last_activity_kind: ?enum { text } = null } = .{},
            approval_prompt: Prompt = .{},
            question_prompt: Prompt = .{},
        } = .{},
        pacer: @import("../../ui/assistant/pacer.zig").AssistantPacer = .{},
        shell: struct {
            render_requests: struct {
                fn request(_: *@This(), _: anytype) void {}
            } = .{},
            fn freezeAssistantTail(_: *@This(), _: std.mem.Allocator, _: []const u8) !void {}
        } = .{},
    };
    var app: App = .{ .alloc = alloc };
    defer app.pacer.deinit(alloc);
    defer app.main_agent.worker.deinit(alloc);
    const agent = &app.main_agent;
    agent.worker.enableCommitGate();
    agent.stream.active = true;

    // A turn finished and was committed and acknowledged at drain, while the
    // pacer still shows the answer.
    const turn: types.HistoryTurn = .{ .assistant = .{ .user = .{ .text = @constCast("prompt") }, .assistant = @constCast("answer") } };
    try agent.worker.pushEvent(alloc, .{ .finish_prompt = &.{ .turn = turn } });
    var taken = agent.worker.takeEvents();
    for (taken.items) |event| worker_runtime.freeWorkerEvent(alloc, event);
    taken.deinit(alloc);
    agent.worker.acknowledgeFinishCommitted();
    try app.pacer.enqueue(alloc, "still showing");
    try std.testing.expect(app.pacer.deferFinish(@import("../../ui/assistant/pacer.zig").DeferredPresentation.fromFinishedPrompt(.{ .turn = turn })));
    try std.testing.expectEqual(@as(u32, 0), agent.worker.unacknowledged_finishes);

    // The user cancels. Only the pacer's deferred presentation is dropped; the
    // commit gate stays clear.
    try InterruptRuntime(App).cancelActiveOperation(&app, agent, .{ .key = .esc_esc });
    try std.testing.expect(app.pacer.deferred_presentation == null);
    try std.testing.expectEqual(@as(u32, 0), agent.worker.unacknowledged_finishes);

    // A later turn finishes and is committed, and a report missed it.
    agent.worker.worker_processing = true;
    agent.worker.active_turn_id = 9;
    agent.worker.direct_steering_closed = true;
    try agent.worker.pushEvent(alloc, .{ .finish_prompt = &.{ .turn = turn } });
    try agent.worker.postMail(alloc, .{
        .author = .child,
        .prompt = try alloc.dupe(u8, "a report"),
        .images = &.{},
        .model = try alloc.dupe(u8, "test-model"),
        .api_key = try alloc.dupe(u8, "test-key"),
        .permission_mode = .auto,
        .history = try alloc.alloc(types.HistoryTurn, 0),
        .grants = try alloc.alloc(types.PermissionGrant, 0),
    });
    agent.worker.finishProcessing();
    agent.worker.acknowledgeFinishCommitted();
    const work = (try agent.worker.tryTakeNextWork(alloc)) orelse return error.TestExpectedReportToStart;
    defer worker_runtime.freeWorkItem(alloc, work);
    try std.testing.expectEqualStrings("a report", work.prompt.prompt);
}

test "a cancel's notice names the turn it cancelled even when the worker ends that turn during the press" {
    const alloc = std.testing.allocator;
    const Prompt = struct {
        fn isActive(_: *const @This()) bool {
            return false;
        }
    };
    const saved_session: u8 = 0;
    const App = struct {
        alloc: std.mem.Allocator,
        main_agent: struct {
            worker: worker_runtime.WorkerRuntime = .{},
            stream: struct { active: bool = false, chunks: usize = 0, last_activity_kind: ?enum { text } = null } = .{},
            approval_prompt: Prompt = .{},
            question_prompt: Prompt = .{},
            // A saved session, so the cancel says "Cancelling…" first.
            session_persistence: struct { v2: ?*const u8 = &saved_session } = .{},
            cancel_notice: @FieldType(agents.Agent, "cancel_notice") = null,
        } = .{},
        pacer: @import("../../ui/assistant/pacer.zig").AssistantPacer = .{},
        shell: struct {
            worker: ?*worker_runtime.WorkerRuntime = null,
            render_requests: struct {
                fn request(_: *@This(), _: anytype) void {}
            } = .{},
            fn freezeAssistantTail(_: *@This(), _: std.mem.Allocator, _: []const u8) !void {}

            pub fn activeToolActivityCount(_: *const @This()) usize {
                return 1;
            }

            /// The worker ends the cancelled turn while the press still
            /// marks the running row "Cancelling…".
            pub fn presentActiveToolCancelling(self: *@This(), _: std.mem.Allocator) !bool {
                self.worker.?.finishProcessing();
                return true;
            }
        } = .{},

        pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }
    };
    var app: App = .{ .alloc = alloc };
    defer app.pacer.deinit(alloc);
    const agent = &app.main_agent;
    defer agent.worker.deinit(alloc);
    app.shell.worker = &agent.worker;
    try std.testing.expect(agent.worker.beginDirectProcessing(41));
    agent.stream.active = true;

    try InterruptRuntime(App).cancelActiveOperation(&app, agent, .{ .key = .esc_esc });
    try std.testing.expectEqual(@as(u64, 0), agent.worker.activeTurnId());
    try std.testing.expectEqual(@as(u64, 41), agent.cancel_notice.?.turn.id());
}

test "a cancel pressed after the worker ended its turn on its own keeps no notice" {
    // The worker ended the turn before the press, so the cancel stops
    // nothing; the screen still shows the turn's rows until it drains the
    // turn's last events. Naming the rows' turn would let the settle say
    // Cancelled for a turn that completed (`tests/tla/cancel_notice/CancelNotice.tla`
    // NoFalseCancel, rows-turn.cfg).
    const alloc = std.testing.allocator;
    const Prompt = struct {
        fn isActive(_: *const @This()) bool {
            return false;
        }
    };
    const saved_session: u8 = 0;
    const App = struct {
        alloc: std.mem.Allocator,
        main_agent: struct {
            worker: worker_runtime.WorkerRuntime = .{},
            stream: struct { active: bool = false, chunks: usize = 0, last_activity_kind: ?enum { text } = null } = .{},
            approval_prompt: Prompt = .{},
            question_prompt: Prompt = .{},
            session_persistence: struct { v2: ?*const u8 = &saved_session } = .{},
            cancel_notice: @FieldType(agents.Agent, "cancel_notice") = null,
        } = .{},
        pacer: @import("../../ui/assistant/pacer.zig").AssistantPacer = .{},
        shell: struct {
            cancelling: usize = 0,
            render_requests: struct {
                fn request(_: *@This(), _: anytype) void {}
            } = .{},
            fn freezeAssistantTail(_: *@This(), _: std.mem.Allocator, _: []const u8) !void {}

            pub fn activeToolActivityCount(_: *const @This()) usize {
                return 1;
            }

            pub fn presentActiveToolCancelling(self: *@This(), _: std.mem.Allocator) !bool {
                self.cancelling += 1;
                return true;
            }
        } = .{},

        pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }
    };
    var app: App = .{ .alloc = alloc };
    defer app.pacer.deinit(alloc);
    const agent = &app.main_agent;
    defer agent.worker.deinit(alloc);
    try std.testing.expect(agent.worker.beginDirectProcessing(41));
    agent.worker.finishProcessing();
    agent.stream.active = true;

    try InterruptRuntime(App).cancelActiveOperation(&app, agent, .{ .key = .esc_esc });
    try std.testing.expectEqual(@as(usize, 1), app.shell.cancelling);
    // The press cancelled no turn, so it keeps no notice: none could name
    // the turn, and a notice of no turn would never settle
    // (`tests/tla/turn_cancel/TurnCancel.tla` HeldNoticesSettle).
    try std.testing.expect(agent.cancel_notice == null);
}

/// A screen whose stream shows a turn, for the stop key tests. With
/// `freeze_fails`, the screen update after the stop fails.
fn StopKeyApp(comptime freeze_fails: bool) type {
    const Prompt = struct {
        fn isActive(_: *const @This()) bool {
            return false;
        }
    };
    return struct {
        alloc: std.mem.Allocator,
        main_agent: struct {
            worker: worker_runtime.WorkerRuntime = .{},
            stream: struct { active: bool = false, chunks: usize = 0, last_activity_kind: ?enum { text } = null } = .{},
            approval_prompt: Prompt = .{},
            question_prompt: Prompt = .{},
        } = .{},
        pacer: @import("../../ui/assistant/pacer.zig").AssistantPacer = .{},
        shell: struct {
            render_requests: struct {
                fn request(_: *@This(), _: anytype) void {}
            } = .{},
            fn freezeAssistantTail(_: *@This(), _: std.mem.Allocator, _: []const u8) !void {
                if (freeze_fails) return error.OutOfMemory;
            }
        } = .{},
    };
}

test "each stop key keeps its key and what it stopped: the turn, then nothing once the turn is cancelled or over" {
    const alloc = std.testing.allocator;
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    const App = StopKeyApp(false);
    var app: App = .{ .alloc = alloc };
    defer app.pacer.deinit(alloc);
    const agent = &app.main_agent;
    defer agent.worker.deinit(alloc);
    try std.testing.expect(agent.worker.beginDirectProcessing(41));
    agent.stream.active = true;

    try InterruptRuntime(App).cancelActiveOperation(&app, agent, .{ .key = .esc_esc, .esc_gap_ms = 240 });
    // The screen still shows the turn, which is already cancelled.
    agent.stream.active = true;
    try InterruptRuntime(App).cancelActiveOperation(&app, agent, .{ .key = .ctrl_c });
    // The worker ended the turn; the screen has not drained it yet.
    agent.worker.finishProcessing();
    try InterruptRuntime(App).cancelActiveOperation(&app, agent, .{ .key = .esc });

    var stops: [diagnostics.key_stop_capacity]diagnostics.KeyStop = undefined;
    try std.testing.expectEqual(@as(usize, 3), diagnostics.snapshotKeyStops(&stops));
    try std.testing.expectEqual(diagnostics.KeyStop{
        .sequence = 1,
        .timestamp_ms = stops[0].timestamp_ms,
        .key = .esc_esc,
        .esc_gap_ms = 240,
        .stopped = .turn,
        .turn_id = 41,
    }, stops[0]);
    try std.testing.expectEqual(diagnostics.KeyStop{
        .sequence = 2,
        .timestamp_ms = stops[1].timestamp_ms,
        .key = .ctrl_c,
        .stopped = .nothing,
    }, stops[1]);
    try std.testing.expectEqual(diagnostics.KeyStop{
        .sequence = 3,
        .timestamp_ms = stops[2].timestamp_ms,
        .key = .esc,
        .stopped = .nothing,
    }, stops[2]);
}

test "a stop key that stopped the turn is kept even when the screen update after it fails" {
    const alloc = std.testing.allocator;
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    const App = StopKeyApp(true);
    var app: App = .{ .alloc = alloc };
    defer app.pacer.deinit(alloc);
    const agent = &app.main_agent;
    defer agent.worker.deinit(alloc);
    try std.testing.expect(agent.worker.beginDirectProcessing(7));
    defer agent.worker.finishProcessing();
    agent.stream.active = true;

    try std.testing.expectError(error.OutOfMemory, InterruptRuntime(App).cancelActiveOperation(&app, agent, .{ .key = .ctrl_c }));
    try std.testing.expect(agent.worker.isTurnCancelRequested());
    var stops: [1]diagnostics.KeyStop = undefined;
    try std.testing.expectEqual(@as(usize, 1), diagnostics.snapshotKeyStops(&stops));
    try std.testing.expectEqual(.turn, stops[0].stopped);
    try std.testing.expectEqual(@as(u64, 7), stops[0].turn_id);
}

test "a cancel of a later turn parks the notice of an earlier turn that did not settle (D108)" {
    // Turn 40's cancel still says "Cancelling…" when turn 41 begins and the
    // person cancels it too. Turn 40's notice must wait below the later
    // turn, not be dropped (`tests/tla/turn_cancel/TurnCancel.tla`
    // NoticeOffLaterRows).
    const alloc = std.testing.allocator;
    const Prompt = struct {
        fn isActive(_: *const @This()) bool {
            return false;
        }
    };
    const saved_session: u8 = 0;
    const App = struct {
        alloc: std.mem.Allocator,
        main_agent: struct {
            worker: worker_runtime.WorkerRuntime = .{},
            stream: struct { active: bool = false, chunks: usize = 0, last_activity_kind: ?enum { text } = null } = .{},
            approval_prompt: Prompt = .{},
            question_prompt: Prompt = .{},
            session_persistence: struct { v2: ?*const u8 = &saved_session } = .{},
            cancel_notice: @FieldType(agents.Agent, "cancel_notice") = null,
            closing_cancel_notices: @FieldType(agents.Agent, "closing_cancel_notices") = .{},
        } = .{},
        pacer: @import("../../ui/assistant/pacer.zig").AssistantPacer = .{},
        shell: struct {
            render_requests: struct {
                fn request(_: *@This(), _: anytype) void {}
            } = .{},
            fn freezeAssistantTail(_: *@This(), _: std.mem.Allocator, _: []const u8) !void {}

            pub fn activeToolActivityCount(_: *const @This()) usize {
                return 1;
            }

            pub fn presentActiveToolCancelling(_: *@This(), _: std.mem.Allocator) !bool {
                return true;
            }
        } = .{},

        pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }
    };
    var app: App = .{ .alloc = alloc };
    defer app.pacer.deinit(alloc);
    const agent = &app.main_agent;
    defer agent.worker.deinit(alloc);
    agent.cancel_notice = .{ .turn = agents.NoticeTurn.of(40).?, .shown_on = .line };
    try std.testing.expect(agent.worker.beginDirectProcessing(41));
    agent.stream.active = true;

    try InterruptRuntime(App).cancelActiveOperation(&app, agent, .{ .key = .esc_esc });
    try std.testing.expectEqual(@as(u64, 41), agent.cancel_notice.?.turn.id());
    try std.testing.expectEqual(@as(usize, 1), agent.closing_cancel_notices.len);
    try std.testing.expectEqual(@as(u64, 40), agent.closing_cancel_notices.slice()[0].turn.id());
}

test "a cancel pressed after a turn ended on its own leaves room for every later turn's notice below the next turns (D108)" {
    // Esc right after turn 41 ends on its own makes no notice of no turn, so
    // nothing holds the one place below the next turn for ever, and turn 42's
    // notice still says "Cancelled" once turn 43 begins
    // (`tests/tla/turn_cancel/TurnCancel.tla` HeldNoticesSettle, NoticeKept).
    const alloc = std.testing.allocator;
    const Prompt = struct {
        fn isActive(_: *const @This()) bool {
            return false;
        }
    };
    const saved_session: u8 = 0;
    const App = struct {
        alloc: std.mem.Allocator,
        main_agent: struct {
            worker: worker_runtime.WorkerRuntime = .{},
            stream: struct { active: bool = false, chunks: usize = 0, last_activity_kind: ?enum { text } = null } = .{},
            approval_prompt: Prompt = .{},
            question_prompt: Prompt = .{},
            session_persistence: struct { v2: ?*const u8 = &saved_session } = .{},
            cancel_notice: @FieldType(agents.Agent, "cancel_notice") = null,
            closing_cancel_notices: @FieldType(agents.Agent, "closing_cancel_notices") = .{},
        } = .{},
        pacer: @import("../../ui/assistant/pacer.zig").AssistantPacer = .{},
        shell: struct {
            render_requests: struct {
                fn request(_: *@This(), _: anytype) void {}
            } = .{},
            fn freezeAssistantTail(_: *@This(), _: std.mem.Allocator, _: []const u8) !void {}

            pub fn activeToolActivityCount(_: *const @This()) usize {
                return 1;
            }

            pub fn presentActiveToolCancelling(_: *@This(), _: std.mem.Allocator) !bool {
                return true;
            }
        } = .{},

        pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }
    };
    var app: App = .{ .alloc = alloc };
    defer app.pacer.deinit(alloc);
    const agent = &app.main_agent;
    defer agent.worker.deinit(alloc);

    // Turn 41 ends on its own just before the press.
    try std.testing.expect(agent.worker.beginDirectProcessing(41));
    agent.worker.finishProcessing();
    agent.stream.active = true;
    try InterruptRuntime(App).cancelActiveOperation(&app, agent, .{ .key = .esc_esc });
    try std.testing.expect(agent.cancel_notice == null);

    // Turns 42 and 43 are each cancelled while they run.
    for ([_]u64{ 42, 43 }) |turn| {
        try std.testing.expect(agent.worker.beginDirectProcessing(turn));
        agent.stream.active = true;
        try InterruptRuntime(App).cancelActiveOperation(&app, agent, .{ .key = .esc_esc });
        try std.testing.expectEqual(turn, agent.cancel_notice.?.turn.id());
        agent.worker.finishProcessing();
    }
    // Turn 42's notice waits below turn 43, the only one there.
    try std.testing.expectEqual(@as(usize, 1), agent.closing_cancel_notices.len);
    try std.testing.expectEqual(@as(u64, 42), agent.closing_cancel_notices.slice()[0].turn.id());
}

test "a cancel that reaches no turn names none, though the turn it read a moment before still ran" {
    // The worker ended turn 41 between the press's read and its cancel, so
    // the cancel reached nothing and no notice may name turn 41
    // (`tests/tla/cancel_notice/CancelNotice.tla` NoFalseCancel).
    const Worker = struct {
        pub fn activeTurnId(_: *@This()) u64 {
            return 41;
        }

        pub fn cancelTurnOnScreen(_: *@This(), _: u64, _: anytype, _: anytype) bool {
            return false;
        }
    };
    const Agent = struct { worker: Worker = .{} };
    const App = struct { main_agent: Agent = .{} };
    var agent: Agent = .{};
    try std.testing.expect(InterruptRuntime(App).cancelShownTurn(&agent, .kept_in_log, .none) == null);
}

test "a cancel pressed after the worker ended its turn on its own writes no Cancelling line that nothing would replace" {
    // No tool runs, so the press would write the turn's own "Cancelling…"
    // line, which only a kept cancel replaces; this press cancelled no turn
    // and asked for no mark (`tests/tla/turn_cancel/TurnCancel.tla`
    // HeldNoticesSettle).
    const types = @import("../shared/types.zig");
    const alloc = std.testing.allocator;
    const Prompt = struct {
        fn isActive(_: *const @This()) bool {
            return false;
        }
    };
    const saved_session: u8 = 0;
    const App = struct {
        alloc: std.mem.Allocator,
        metrics: types.Metrics = .{},
        main_agent: struct {
            worker: worker_runtime.WorkerRuntime = .{},
            stream: struct { active: bool = false, chunks: usize = 0, last_activity_kind: ?enum { text } = null } = .{},
            approval_prompt: Prompt = .{},
            question_prompt: Prompt = .{},
            session_persistence: struct { v2: ?*const u8 = &saved_session } = .{},
            cancel_notice: @FieldType(agents.Agent, "cancel_notice") = null,
            closing_cancel_notices: @FieldType(agents.Agent, "closing_cancel_notices") = .{},
        } = .{},
        pacer: @import("../../ui/assistant/pacer.zig").AssistantPacer = .{},
        shell: struct {
            cancelling_lines: usize = 0,
            render_requests: struct {
                fn request(_: *@This(), _: anytype) void {}
            } = .{},
            fn freezeAssistantTail(_: *@This(), _: std.mem.Allocator, _: []const u8) !void {}

            pub fn activeToolActivityCount(_: *const @This()) usize {
                return 0;
            }

            pub fn writeTurnCancelling(self: *@This(), _: std.mem.Allocator, _: anytype, _: anytype) !u32 {
                self.cancelling_lines += 1;
                return @intCast(self.cancelling_lines);
            }
        } = .{},

        pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }
    };
    var app: App = .{ .alloc = alloc };
    defer app.pacer.deinit(alloc);
    const agent = &app.main_agent;
    defer agent.worker.deinit(alloc);

    // Turn 41 ends on its own just before the press.
    try std.testing.expect(agent.worker.beginDirectProcessing(41));
    agent.worker.finishProcessing();
    agent.stream.active = true;
    try InterruptRuntime(App).cancelActiveOperation(&app, agent, .{ .key = .esc_esc });
    try std.testing.expectEqual(@as(usize, 0), app.shell.cancelling_lines);
    try std.testing.expect(agent.cancel_notice == null);

    // A press that cancels a running turn still says "Cancelling…".
    try std.testing.expect(agent.worker.beginDirectProcessing(42));
    agent.stream.active = true;
    try InterruptRuntime(App).cancelActiveOperation(&app, agent, .{ .key = .esc_esc });
    try std.testing.expectEqual(@as(usize, 1), app.shell.cancelling_lines);
    try std.testing.expectEqual(@as(u64, 42), agent.cancel_notice.?.turn.id());
    agent.worker.finishProcessing();
}

test "with no saved session, a press that cancelled no turn writes no Cancelled line and no tool-row Cancelled" {
    // No mark is due, so a press that cancelled a turn says "Cancelled" at
    // once; this press cancelled none, so it says nothing
    // (`tests/tla/cancel_notice/CancelNotice.tla` NoFalseCancel).
    const types = @import("../shared/types.zig");
    const alloc = std.testing.allocator;
    const Prompt = struct {
        fn isActive(_: *const @This()) bool {
            return false;
        }
    };
    const App = struct {
        alloc: std.mem.Allocator,
        metrics: types.Metrics = .{},
        main_agent: struct {
            worker: worker_runtime.WorkerRuntime = .{},
            stream: struct { active: bool = false, chunks: usize = 0, last_activity_kind: ?enum { text } = null } = .{},
            approval_prompt: Prompt = .{},
            question_prompt: Prompt = .{},
            session_persistence: struct { v2: ?*const u8 = null } = .{},
            cancel_notice: @FieldType(agents.Agent, "cancel_notice") = null,
            closing_cancel_notices: @FieldType(agents.Agent, "closing_cancel_notices") = .{},
        } = .{},
        pacer: @import("../../ui/assistant/pacer.zig").AssistantPacer = .{},
        shell: struct {
            tools_running: usize = 0,
            cancelled_lines: usize = 0,
            cancelled_tool_rows: usize = 0,
            render_requests: struct {
                fn request(_: *@This(), _: anytype) void {}
            } = .{},
            fn freezeAssistantTail(_: *@This(), _: std.mem.Allocator, _: []const u8) !void {}

            pub fn activeToolActivityCount(self: *const @This()) usize {
                return self.tools_running;
            }

            pub fn writeTurnCancellation(self: *@This(), _: std.mem.Allocator, _: anytype, _: bool, _: anytype) !void {
                self.cancelled_lines += 1;
            }

            pub fn presentActiveToolCancellation(self: *@This(), _: std.mem.Allocator) !bool {
                self.cancelled_tool_rows += 1;
                return true;
            }
        } = .{},

        pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }
    };
    var app: App = .{ .alloc = alloc };
    defer app.pacer.deinit(alloc);
    const agent = &app.main_agent;
    defer agent.worker.deinit(alloc);

    // Turn 41 ends on its own just before the press, with no tool running
    // and then with one still shown.
    for ([_]usize{ 0, 1 }) |tools| {
        app.shell.tools_running = tools;
        try std.testing.expect(agent.worker.beginDirectProcessing(41));
        agent.worker.finishProcessing();
        agent.stream.active = true;
        try InterruptRuntime(App).cancelActiveOperation(&app, agent, .{ .key = .esc_esc });
    }
    try std.testing.expectEqual(@as(usize, 0), app.shell.cancelled_lines);
    try std.testing.expectEqual(@as(usize, 0), app.shell.cancelled_tool_rows);
    try std.testing.expect(agent.cancel_notice == null);

    // A press that cancels a running turn still says "Cancelled", on its
    // line and then on its tool rows.
    for ([_]usize{ 0, 1 }) |tools| {
        app.shell.tools_running = tools;
        try std.testing.expect(agent.worker.beginDirectProcessing(42 + tools));
        agent.stream.active = true;
        try InterruptRuntime(App).cancelActiveOperation(&app, agent, .{ .key = .esc_esc });
        agent.worker.finishProcessing();
    }
    try std.testing.expectEqual(@as(usize, 1), app.shell.cancelled_lines);
    try std.testing.expectEqual(@as(usize, 1), app.shell.cancelled_tool_rows);
}

test "cancel clears route recovery immediately after reading cancelQuestion without wiping api status" {
    const types = @import("../shared/types.zig");
    const worker_status = @import("../output/worker_status.zig");
    const alloc = std.testing.allocator;
    const Prompt = struct {
        fn isActive(_: *const @This()) bool {
            return false;
        }
    };
    const App = struct {
        alloc: std.mem.Allocator,
        metrics: types.Metrics = .{},
        main_agent: struct {
            worker: worker_runtime.WorkerRuntime = .{},
            stream: struct { active: bool = false, chunks: usize = 0, last_activity_kind: ?enum { text } = null } = .{},
            approval_prompt: Prompt = .{},
            question_prompt: Prompt = .{},
            session_persistence: struct { v2: ?*const u8 = null } = .{},
            cancel_notice: @FieldType(agents.Agent, "cancel_notice") = null,
            closing_cancel_notices: @FieldType(agents.Agent, "closing_cancel_notices") = .{},
        } = .{},
        pacer: @import("../../ui/assistant/pacer.zig").AssistantPacer = .{},
        shell: struct {
            tools_running: usize = 0,
            cancelled_lines: usize = 0,
            last_question: ?shell_runtime.CancelQuestion = null,
            status: worker_status.State = .none,
            render_requests: struct {
                footer: usize = 0,
                fn request(self: *@This(), reason: anytype) void {
                    if (reason == .footer) self.footer += 1;
                }
            } = .{},
            fn freezeAssistantTail(_: *@This(), _: std.mem.Allocator, _: []const u8) !void {}

            pub fn worker_status_state(self: *@This()) *worker_status.State {
                return &self.status;
            }

            pub fn activeToolActivityCount(self: *const @This()) usize {
                return self.tools_running;
            }

            pub fn writeTurnCancellation(self: *@This(), _: std.mem.Allocator, _: anytype, _: bool, question: shell_runtime.CancelQuestion) !void {
                self.cancelled_lines += 1;
                self.last_question = question;
            }

            pub fn presentActiveToolCancellation(_: *@This(), _: std.mem.Allocator) !bool {
                return true;
            }
        } = .{},

        pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }
    };
    var app: App = .{ .alloc = alloc };
    defer app.pacer.deinit(alloc);
    const agent = &app.main_agent;
    defer agent.worker.deinit(alloc);

    // Cancelling a running turn waiting on route recovery with no active tool
    // reads `.none` from cancelQuestion first, then clears the route recovery
    // banner immediately.
    try std.testing.expect(agent.worker.beginDirectProcessing(50));
    agent.stream.active = true;
    app.shell.status.set_route_recovery(.{ .kind = .waiting, .attempt = 1 });
    try InterruptRuntime(App).cancelActiveOperation(&app, agent, .{ .key = .esc_esc });
    try std.testing.expectEqual(@as(?shell_runtime.CancelQuestion, .none), app.shell.last_question);
    try std.testing.expectEqual(@as(usize, 1), app.shell.cancelled_lines);
    try std.testing.expect(!agent.stream.active);
    try std.testing.expect(app.shell.status == .none);
    try std.testing.expect(app.shell.render_requests.footer > 0);
    agent.worker.finishProcessing();

    // API status stays intact across cancel.
    try std.testing.expect(agent.worker.beginDirectProcessing(51));
    agent.stream.active = true;
    app.shell.status.set_api("API error", .danger);
    try InterruptRuntime(App).cancelActiveOperation(&app, agent, .{ .key = .esc_esc });
    try std.testing.expect(app.shell.status == .api);
    agent.worker.finishProcessing();

    // Active tool cancellation also clears a lingering route recovery banner (such as a review retry).
    try std.testing.expect(agent.worker.beginDirectProcessing(52));
    agent.stream.active = true;
    app.shell.tools_running = 1;
    app.shell.status.set_route_recovery(.{ .kind = .waiting, .attempt = 1 });
    try InterruptRuntime(App).cancelActiveOperation(&app, agent, .{ .key = .esc_esc });
    try std.testing.expect(app.shell.status == .none);
    app.shell.tools_running = 0;
    agent.worker.finishProcessing();

    // A cancel after the turn already finished leaves route recovery untouched.
    try std.testing.expect(agent.worker.beginDirectProcessing(53));
    agent.worker.finishProcessing();
    agent.stream.active = true;
    app.shell.status.set_route_recovery(.{ .kind = .waiting, .attempt = 1 });
    try InterruptRuntime(App).cancelActiveOperation(&app, agent, .{ .key = .esc_esc });
    try std.testing.expect(app.shell.status == .route_recovery);
}

test "prompt refresh cancel stays owned by the waiting agent and restores only on Esc" {
    const types = @import("../shared/types.zig");
    const submission_state = @import("../session/submission_state.zig");
    const alloc = std.testing.allocator;
    const Prompt = struct {
        fn isActive(_: *const @This()) bool {
            return false;
        }
    };
    const AgentStub = struct {
        worker: worker_runtime.WorkerRuntime = .{},
        stream: struct { active: bool = false, chunks: usize = 0, last_activity_kind: ?enum { text } = null } = .{},
        submission: submission_state.State = .{},
        approval_prompt: Prompt = .{},
        question_prompt: Prompt = .{},
    };
    const App = struct {
        alloc: std.mem.Allocator,
        metrics: types.Metrics = .{},
        main_agent: AgentStub = .{},
        auth: struct {
            pending: bool = true,
            pub fn promptRefreshPending(self: *const @This()) bool {
                return self.pending;
            }
        } = .{},
        pacer: @import("../../ui/assistant/pacer.zig").AssistantPacer = .{},
        restores: usize = 0,
        cancels: usize = 0,
        shell: struct {
            render_requests: struct {
                fn request(_: *@This(), _: anytype) void {}
            } = .{},
            fn freezeAssistantTail(_: *@This(), _: std.mem.Allocator, _: []const u8) !void {}
            pub fn writeTurnCancellation(_: *@This(), _: std.mem.Allocator, _: anytype, _: bool, _: shell_runtime.CancelQuestion) !void {}
            pub fn presentActiveToolCancellation(_: *@This(), _: std.mem.Allocator) !bool {
                return true;
            }
        } = .{},
        pub fn cancelPendingRefreshToComposer(self: *@This(), a: *AgentStub) bool {
            if (a.submission.pending == null) return false;
            self.restores += 1;
            return true;
        }
        pub fn cancelPendingSubmission(self: *@This(), a: *AgentStub) bool {
            if (a.submission.pending == null and !a.submission.compaction_pending) return false;
            self.cancels += 1;
            return true;
        }
    };
    const Rt = InterruptRuntime(App);
    var app: App = .{ .alloc = alloc };
    defer app.pacer.deinit(alloc);
    defer app.main_agent.worker.deinit(alloc);
    var sub: AgentStub = .{};
    defer sub.worker.deinit(alloc);

    app.main_agent.submission.pending = .{ .draft = .{ .turn_id = 1, .prompt = &.{}, .images = &.{}, .skill_display_spans = &.{} }, .phase = .adopted };
    try std.testing.expect(Rt.hasActiveOperation(&app, &app.main_agent));
    try std.testing.expect(!Rt.hasActiveOperation(&app, &sub));

    try std.testing.expect(sub.worker.beginDirectProcessing(60));
    sub.stream.active = true;
    try Rt.cancelActiveOperation(&app, &sub, .{ .key = .ctrl_c });
    try std.testing.expect(!sub.stream.active);
    try std.testing.expectEqual(@as(usize, 0), app.restores + app.cancels);
    sub.worker.finishProcessing();

    try Rt.cancelActiveOperation(&app, &app.main_agent, .{ .key = .esc });
    try std.testing.expectEqual(@as(usize, 1), app.restores);
    try std.testing.expectEqual(@as(usize, 0), app.cancels);

    try Rt.cancelActiveOperation(&app, &app.main_agent, .{ .key = .ctrl_c });
    try std.testing.expectEqual(@as(usize, 1), app.restores);
    try std.testing.expectEqual(@as(usize, 1), app.cancels);

    app.main_agent.submission.pending = null;
    app.main_agent.submission.compaction_pending = true;
    try Rt.cancelActiveOperation(&app, &app.main_agent, .{ .key = .esc });
    try std.testing.expectEqual(@as(usize, 1), app.restores);
    try std.testing.expectEqual(@as(usize, 2), app.cancels);
}
