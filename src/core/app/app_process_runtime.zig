const std = @import("std");
const app_worker_runtime = @import("app_worker_runtime.zig");
const image_attachments = @import("../images/image_attachments.zig");
const tool_result_errors = @import("../tooling/tool_result_errors.zig");
const types = @import("../shared/types.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const config_runtime = @import("../config/config_runtime.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const compaction_activity = @import("../output/compaction_activity.zig");
const compactor = @import("../compactor/compactor.zig");
const app_agent_runtime = @import("app_agent_runtime.zig");
const runtime_profile = @import("../hosts/runtime_profile.zig");
const credentials = @import("../auth/credentials.zig");

/// Errors whose notice the turn already showed, so the worker adds no error
/// line. `CrashLoop` is the crash-loop guard's notice (`recovery.crash_loop_notice`).
fn isNoticeOnlyError(err: anyerror) bool {
    return err == error.RouteRecoveryStopped or err == error.CrashLoop;
}

/// Whether the work that just ended showed the text that ends its turn on an
/// error, such as a provider's refusal, as its closing line. Clears the mark
/// for the next work.
fn takeTurnFailureTold(agent: anytype) bool {
    if (comptime !@hasField(@TypeOf(agent.*), "turn_failure_told")) return false;
    defer agent.turn_failure_told = false;
    return agent.turn_failure_told;
}

fn compactionErrorHandled(work: worker_runtime.WorkItem, provenance: ?compaction_activity.ErrorProvenance, err: anyerror) bool {
    const failure = provenance orelse return false;
    if (failure.err != err) return false;
    return switch (work) {
        .prompt => |job| failure.turn_id == job.turn_id,
        .compact_context => |task| failure.turn_id == task.turn_id and task.operation_id == failure.operation_id,
    };
}

fn settleCompactionWorkFailure(worker: *worker_runtime.WorkerRuntime, work: worker_runtime.WorkItem, err: anyerror) void {
    switch (work) {
        .compact_context => |task| if (task.operation_id) |id| {
            worker.settleCompactionActivity(id, compaction_activity.failure(err, .preparation, worker.isCancelRequested()));
        },
        .prompt => {},
    }
}

/// What the transcript says when a turn stopped between steps for an
/// upgrade's restart. As an `error_text` event it also ends the screen's
/// turn, which no finished prompt does for a turn that yielded.
const yielded_notice: types.SemanticNotice = .{
    .topic = "update",
    .tone = .neutral,
    .body = "stopped between steps for the update; this turn goes on after fx restarts",
};

/// What the exit says of a turn whose request waited to be sent again when
/// fx quit: the turn stays open, and the next launch goes on with it.
const kept_for_resume_notice: types.SemanticNotice = .{
    .topic = "session",
    .tone = .neutral,
    .body = "this turn's request was waiting to be sent again; fx goes on with it when you resume this session",
};

/// The notice for a turn left open for the next launch: by an update's
/// restart, or by the exit while its request waited.
fn turnLeftNotice(agent: anytype) *const types.SemanticNotice {
    if (comptime @hasDecl(@TypeOf(agent.worker), "exitFlag")) {
        if (agent.worker.exitFlag().load(.seq_cst)) return &kept_for_resume_notice;
    }
    return &yielded_notice;
}

/// What the transcript says when a turn held for an upgrade's restart could
/// not save its next request again after the restart was cancelled
/// (`RequestRecovery.reopenAfterYield`).
const reopen_failed_text = "The turn stopped because fx could not save its next request after the update restart was cancelled. Send a prompt to go on.";

/// Whether `App` runs its agent on the main loop, without worker threads.
pub fn cooperativeHost(comptime App: type) bool {
    return @hasDecl(App, "host_profile") and App.host_profile.cooperative_agent;
}

pub fn Runtime(comptime App: type) type {
    return struct {
        const AppAgent = if (@hasField(App, "main_agent")) @FieldType(App, "main_agent") else struct {};

        /// Starts `agent`'s worker thread for the work the caller is about
        /// to queue, unless it has one. Every admission on the main loop
        /// calls this first, so a chat that nobody gave work holds no
        /// thread, and queued work always has one: a start that fails fails
        /// the admission before it queues (`tests/tla/agents/WorkerStart.tla`
        /// IdleHoldsNoThread, NoStrandedWork). A worker asked to stop refuses
        /// the work, and a thread started for it would outlive its close's
        /// join (JoinedWhenClosed). A subagent's thread starts when its run
        /// is admitted, before its work is queued (`ensureChild`). A
        /// cooperative host runs the work on its own loop.
        pub fn startWorkerForWork(app: *App, agent: *AppAgent) !void {
            if (comptime cooperativeHost(App)) return;
            if (comptime @hasField(AppAgent, "role")) {
                if (agent.role != .instance) return;
            }
            if (agent.worker_thread != null or agent.worker.stopRequested()) return;
            try startAgentWorkerThread(app, agent);
            debug_trace.eventf("host", "worker_started", .{}, "screen={d}", .{agentScreenId(agent)});
        }

        fn agentScreenId(agent: *const AppAgent) u64 {
            return if (comptime @hasField(AppAgent, "screen_id")) agent.screen_id else 0;
        }

        /// The main loop commits each finished turn of a threaded agent
        /// (`app_session_runtime.zig` appendFinishedPrompt) and says so, so
        /// the agent's next turn from mail waits for that commit
        /// (`WorkerRuntime.enableCommitGate`). A cooperative host turns it on
        /// as it takes work (`takeCooperativeWork`).
        fn enableCommitGate(agent: anytype) void {
            if (comptime @hasField(@TypeOf(agent.*), "worker") and
                @hasDecl(@TypeOf(agent.worker), "enableCommitGate"))
            {
                agent.worker.enableCommitGate();
            }
        }

        /// Starts `agent`'s own worker thread, which runs main's worker loop
        /// for that agent's conversation. A cooperative host runs no agent
        /// threads, so it hosts only its first agent.
        pub fn startAgentWorkerThread(app: *App, agent: *AppAgent) !void {
            if (comptime cooperativeHost(App)) return error.AgentThreadsUnavailable;
            enableCommitGate(agent);
            agent.worker_thread = try std.Thread.spawn(.{}, agentWorkerThreadMain, .{ app, agent });
        }

        /// Starts one queued prompt on a single-threaded host. Prompt admission
        /// is presented before agent work can suspend on host transport.
        pub fn processNextCooperativePrompt(
            app: *App,
            agent: *AppAgent,
            event_handlers: app_worker_runtime.WorkerEventHandlers,
            flush_frame: *const fn (*App) anyerror!void,
        ) !void {
            const work = (try takeCooperativeWork(agent)) orelse return;
            defer worker_runtime.freeWorkItem(std.heap.c_allocator, work);
            defer agent.worker.finishProcessing();
            processCooperativeWork(app, agent, event_handlers, flush_frame, work) catch |err| {
                settleCompactionWorkFailure(&agent.worker, work, err);
                return err;
            };
        }

        /// The next work of `agent` on a one-thread host, or null while none
        /// may start. Its loop commits each finished turn a pass after the
        /// turn pushed it, as a threaded host's does, so the commit gate is
        /// on here too, with the same limit, before the first turn is taken;
        /// turning it on again changes nothing.
        fn takeCooperativeWork(agent: anytype) !?worker_runtime.WorkItem {
            enableCommitGate(agent);
            return agent.worker.tryTakeNextWork(std.heap.c_allocator);
        }

        fn processCooperativeWork(
            app: *App,
            agent: *AppAgent,
            event_handlers: app_worker_runtime.WorkerEventHandlers,
            flush_frame: *const fn (*App) anyerror!void,
            work: worker_runtime.WorkItem,
        ) !void {
            try app_worker_runtime.Runtime(App).tick(
                app,
                agent,
                event_handlers,
            );
            try flush_frame(app);

            var failure_provenance: ?compaction_activity.ErrorProvenance = null;
            _ = takeTurnFailureTold(agent);
            app.processQueuedWork(agent, work, &failure_provenance) catch |err| {
                settleCompactionWorkFailure(&agent.worker, work, err);
                if (compactionErrorHandled(work, failure_provenance, err)) {
                    compactor.traceLog(compactionFailureTrace(app, agent, failure_provenance), true, "interactive error retained err={s}", .{@errorName(err)});
                } else if (err == error.TurnYielded) {
                    try agent.worker.pushEvent(std.heap.c_allocator, .{ .error_text = turnLeftNotice(agent) });
                } else if (!isNoticeOnlyError(err) and !takeTurnFailureTold(agent)) {
                    const body = try formatErrorBody(std.heap.c_allocator, "Request failed", err);
                    defer std.heap.c_allocator.free(body);
                    try agent.worker.pushEvent(std.heap.c_allocator, .{ .error_text = &.{
                        .topic = "",
                        .tone = .@"error",
                        .body = body,
                    } });
                }
            };
        }

        pub fn formatToolExecutionError(alloc: std.mem.Allocator, tool_name: []const u8, err: anyerror) ![]u8 {
            const error_detail = detailedErrorSummary(err);
            const details: []const tool_result_errors.Detail = if (error_detail) |detail|
                &[_]tool_result_errors.Detail{
                    .{ .name = "error", .value = .{ .string = @errorName(err) } },
                    .{ .name = "detail", .value = .{ .string = detail } },
                }
            else
                &[_]tool_result_errors.Detail{
                    .{ .name = "error", .value = .{ .string = @errorName(err) } },
                };

            return tool_result_errors.toolExecutionFailureJson(alloc, .{
                .tool_name = tool_name,
                .message = if (error_detail != null) "Tool execution failed while parsing or preparing data" else "Tool execution failed",
                .details = details,
                .suggestion = suggestionForError(err),
            });
        }

        fn detailedErrorSummary(err: anyerror) ?[]const u8 {
            return switch (err) {
                error.StreamInterrupted => "provider response ended before completion",
                error.UnexpectedEndOfInput => "incomplete JSON or internal response while parsing data",
                error.SyntaxError => "invalid JSON syntax while parsing data",
                error.MissingField => "required field missing while parsing data",
                error.InvalidEnumTag => "invalid enum value while parsing data",
                error.UnknownField => "unexpected field while parsing data",
                error.ImageTooLarge => image_attachments.image_too_large_notice,
                error.McpInputTimedOut => tool_result_errors.executionErrorMessage(err),
                else => null,
            };
        }

        fn suggestionForError(err: anyerror) ?[]const u8 {
            return switch (err) {
                error.UnexpectedEndOfInput, error.SyntaxError => "Check that the tool arguments are valid JSON and retry with corrected input.",
                error.MissingField => "Add the required input field named by the tool schema, then retry.",
                error.InvalidEnumTag, error.UnknownField => "Compare the input fields with the tool schema and retry with supported values.",
                error.ImageTooLarge => "Use a smaller image or reduce the image before retrying.",
                error.McpInputTimedOut => tool_result_errors.executionErrorSuggestion(err),
                else => null,
            };
        }

        /// The notice for an error, in plain words. The raw error name goes
        /// only to the trace.
        fn formatErrorBody(alloc: std.mem.Allocator, context: []const u8, err: anyerror) ![]u8 {
            debug_trace.logf("worker", "error notice context={s} err={s}", .{ context, @errorName(err) });
            switch (err) {
                error.ConnectionSetupTimedOut => return alloc.dupe(u8, "Connection setup timed out after 30 seconds."),
                error.TlsInitializationFailed => return alloc.dupe(u8, "Couldn't make a secure connection."),
                error.ModelImageCapabilityUnavailable => return alloc.dupe(u8, image_attachments.model_image_capability_unavailable_notice),
                // The turn's Google account signed out and no account is active.
                error.GoogleNoActiveAccount => return alloc.dupe(u8, credentials.no_active_google_account_interactive_message),
                else => {},
            }
            // Only a host that upgrades itself holds a turn for the restart.
            if (comptime runtime_profile.allows(App, .auto_upgrade)) {
                if (err == error.RecordNotSaved) return alloc.dupe(u8, reopen_failed_text);
            }
            if (try config_runtime.configuredProviderMessage(alloc, err)) |message| {
                defer alloc.free(message);
                return alloc.print("{s}: {s}", .{ context, message });
            }
            if (detailedErrorSummary(err)) |detail| {
                return alloc.print("{s}: {s}", .{ context, detail });
            }
            var words: [128]u8 = undefined;
            return alloc.print("{s}: {s}", .{ context, types.plainErrorText(@errorName(err), &words) });
        }

        fn agentWorkerThreadMain(app: *App, agent: *AppAgent) void {
            runWorkerLoop(app, agent);
        }

        fn runWorkerLoop(app: *App, agent: *AppAgent) void {
            // Last, after the loop's own last event: the exit waits for this
            // with its deadline (`Agent.waitWorkerEnded`).
            defer markWorkerEnded(agent);
            workerLoop(app, agent) catch |err| {
                const body = formatErrorBody(std.heap.c_allocator, "fx hit an internal error", err) catch return;
                defer std.heap.c_allocator.free(body);
                agent.worker.pushEvent(std.heap.c_allocator, .{ .error_text = &.{
                    .topic = "",
                    .tone = .@"error",
                    .body = body,
                } }) catch return;
            };
        }

        /// The chat and turn of the compaction whose failure `agent`'s work
        /// kept, so its note shows only in that chat's trace.
        fn compactionFailureTrace(app: *App, agent: *AppAgent, provenance: ?compaction_activity.ErrorProvenance) debug_trace.TraceContext {
            return .{
                .turn_id = if (provenance) |known| known.turn_id orelse 0 else 0,
                .chat = app_agent_runtime.Runtime(App).traceChat(app, agent),
            };
        }

        fn markWorkerEnded(agent: anytype) void {
            if (comptime @hasField(@TypeOf(agent.*), "worker_ended")) agent.worker_ended.set(io_mod.getIo());
        }

        fn workerLoop(app: *App, agent: *AppAgent) !void {
            while (true) {
                const work = (try agent.worker.waitAndTakeNextWork(std.heap.c_allocator)) orelse return;

                defer worker_runtime.freeWorkItem(std.heap.c_allocator, work);
                defer agent.worker.finishProcessing();
                var failure_provenance: ?compaction_activity.ErrorProvenance = null;
                _ = takeTurnFailureTold(agent);
                app.processQueuedWork(agent, work, &failure_provenance) catch |err| {
                    settleCompactionWorkFailure(&agent.worker, work, err);
                    if (compactionErrorHandled(work, failure_provenance, err)) {
                        compactor.traceLog(compactionFailureTrace(app, agent, failure_provenance), true, "interactive error retained err={s}", .{@errorName(err)});
                    } else if (err == error.TurnYielded) {
                        try agent.worker.pushEvent(std.heap.c_allocator, .{ .error_text = turnLeftNotice(agent) });
                    } else if (!isNoticeOnlyError(err) and !takeTurnFailureTold(agent)) {
                        const body = try formatErrorBody(std.heap.c_allocator, "Request failed", err);
                        defer std.heap.c_allocator.free(body);
                        try agent.worker.pushEvent(std.heap.c_allocator, .{ .error_text = &.{
                            .topic = "",
                            .tone = .@"error",
                            .body = body,
                        } });
                    }
                };
            }
        }
    };
}

test "compaction activity error routing requires exact operation and turn provenance" {
    const id: compaction_activity.OperationId = @fromBackingInt(@intCast(1));
    const task: worker_runtime.WorkItem = .{ .compact_context = .{
        .operation_id = id,
        .turn_id = 7,
        .model = @constCast("model"),
        .api_key = @constCast("fixture"),
        .history = &.{},
    } };
    const provenance: compaction_activity.ErrorProvenance = .{ .operation_id = id, .turn_id = 7, .err = error.ModelFailed };
    try std.testing.expect(compactionErrorHandled(task, provenance, error.ModelFailed));
    try std.testing.expect(!compactionErrorHandled(task, null, error.ModelFailed));
    try std.testing.expect(!compactionErrorHandled(task, provenance, error.OutOfMemory));
    var stale = provenance;
    stale.operation_id = @fromBackingInt(@intCast(2));
    try std.testing.expect(!compactionErrorHandled(task, stale, provenance.err));
    stale = provenance;
    stale.turn_id = 8;
    try std.testing.expect(!compactionErrorHandled(task, stale, provenance.err));
    const prompt: worker_runtime.WorkItem = .{ .prompt = .{
        .author = .user,
        .turn_id = 7,
        .prompt = @constCast("next"),
        .images = &.{},
        .model = @constCast("model"),
        .api_key = @constCast("fixture"),
        .permission_mode = .ask,
        .history = &.{},
        .grants = &.{},
    } };
    try std.testing.expect(compactionErrorHandled(prompt, provenance, provenance.err));
    try std.testing.expect(!compactionErrorHandled(prompt, stale, provenance.err));
    // An unrelated error of even the same error set has no call-scoped provenance.
    try std.testing.expect(!compactionErrorHandled(prompt, null, provenance.err));
}

const DummyApp = struct {
    main_agent: struct {
        worker: ?void = null,
        worker_thread: ?std.Thread = null,
    } = .{},

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

test "formatToolExecutionError includes tool name" {
    const alloc = std.testing.allocator;
    const Rt = Runtime(DummyApp);
    const msg = try Rt.formatToolExecutionError(alloc, "write_file", error.FileNotFound);
    defer alloc.free(msg);
    try std.testing.expect(std.mem.find(u8, msg, "write_file") != null);
    try std.testing.expect(std.mem.find(u8, msg, "FileNotFound") != null);
    try std.testing.expect(tool_result_errors.isToolExecutionFailedOutput(msg));
}

test "formatToolExecutionError includes detail for SyntaxError" {
    const alloc = std.testing.allocator;
    const Rt = Runtime(DummyApp);
    const msg = try Rt.formatToolExecutionError(alloc, "edit_file", error.SyntaxError);
    defer alloc.free(msg);
    try std.testing.expect(std.mem.find(u8, msg, "invalid JSON syntax") != null);
    try std.testing.expect(std.mem.find(u8, msg, "edit_file") != null);
}

test "formatErrorBody describes an interrupted provider response without presentation bytes" {
    const alloc = std.testing.allocator;
    const Rt = Runtime(DummyApp);
    const body = try Rt.formatErrorBody(alloc, "request failed", error.StreamInterrupted);
    defer alloc.free(body);

    try std.testing.expect(std.mem.find(u8, body, "provider response ended before completion") != null);
    try std.testing.expect(std.mem.find(u8, body, "StreamInterrupted") == null);
    try std.testing.expect(std.mem.find(u8, body, "\x1b[") == null);
    try std.testing.expect(!std.mem.endsWith(u8, body, "\n"));
}

test "formatErrorBody explains unresolved image capability" {
    const alloc = std.testing.allocator;
    const Rt = Runtime(DummyApp);
    const body = try Rt.formatErrorBody(
        alloc,
        "request failed",
        error.ModelImageCapabilityUnavailable,
    );
    defer alloc.free(body);

    try std.testing.expectEqualStrings(
        "Unable to verify image support for this model, so the image was not sent. Try again later, choose another model, or remove the image.",
        body,
    );
    try std.testing.expect(std.mem.find(u8, body, "ModelImageCapabilityUnavailable") == null);
}

test "formatErrorBody describes terminal connection setup failures plainly" {
    const alloc = std.testing.allocator;
    const Rt = Runtime(DummyApp);

    const timeout = try Rt.formatErrorBody(alloc, "request failed", error.ConnectionSetupTimedOut);
    defer alloc.free(timeout);
    try std.testing.expectEqualStrings("Connection setup timed out after 30 seconds.", timeout);

    const tls = try Rt.formatErrorBody(alloc, "request failed", error.TlsInitializationFailed);
    defer alloc.free(tls);
    try std.testing.expectEqualStrings("Couldn't make a secure connection.", tls);

    for ([_][]const u8{ timeout, tls }) |body| {
        try std.testing.expect(std.mem.find(u8, body, "\x1b[") == null);
        try std.testing.expect(!std.mem.endsWith(u8, body, "\n"));
        try std.testing.expect(std.mem.find(u8, body, "ConnectionSetupTimedOut") == null);
        try std.testing.expect(std.mem.find(u8, body, "TlsInitializationFailed") == null);
    }

    const unrelated_timeout = try Rt.formatErrorBody(alloc, "request failed", error.ConnectionTimedOut);
    defer alloc.free(unrelated_timeout);
    try std.testing.expectEqualStrings("request failed: connection timed out", unrelated_timeout);

    // An error with no phrase of its own still reads as words.
    const other = try Rt.formatErrorBody(alloc, "request failed", error.InvalidProviderCompletion);
    defer alloc.free(other);
    try std.testing.expectEqualStrings("request failed: invalid provider completion", other);
}

test "formatErrorBody says that no Google account is active and how to choose one" {
    const alloc = std.testing.allocator;
    const Rt = Runtime(DummyApp);
    const body = try Rt.formatErrorBody(alloc, "Request failed", error.GoogleNoActiveAccount);
    defer alloc.free(body);
    try std.testing.expectEqualStrings(credentials.no_active_google_account_interactive_message, body);
}

test "formatErrorBody says why a turn stopped after a cancelled restart and what to do next" {
    const alloc = std.testing.allocator;
    const body = try Runtime(DummyApp).formatErrorBody(alloc, "request failed", error.RecordNotSaved);
    defer alloc.free(body);
    try std.testing.expectEqualStrings(
        "The turn stopped because fx could not save its next request after the update restart was cancelled. Send a prompt to go on.",
        body,
    );
}

test "formatToolExecutionError includes detail for MissingField" {
    const alloc = std.testing.allocator;
    const Rt = Runtime(DummyApp);
    const msg = try Rt.formatToolExecutionError(alloc, "read_file", error.MissingField);
    defer alloc.free(msg);
    try std.testing.expect(std.mem.find(u8, msg, "required field missing") != null);
}

test "formatToolExecutionError includes detail for ImageTooLarge" {
    const alloc = std.testing.allocator;
    const Rt = Runtime(DummyApp);
    const msg = try Rt.formatToolExecutionError(alloc, "image_tool", error.ImageTooLarge);
    defer alloc.free(msg);
    try std.testing.expect(std.mem.find(u8, msg, image_attachments.image_too_large_notice) != null);
}

test "formatToolExecutionError generic error has no detail" {
    const alloc = std.testing.allocator;
    const Rt = Runtime(DummyApp);
    const msg = try Rt.formatToolExecutionError(alloc, "run_command", error.OutOfMemory);
    defer alloc.free(msg);
    try std.testing.expect(tool_result_errors.isToolExecutionFailedOutput(msg));
    try std.testing.expect(std.mem.find(u8, msg, "run_command") != null);
    try std.testing.expect(std.mem.find(u8, msg, "OutOfMemory") != null);
}

const TestWorkerApp = struct {
    main_agent: struct {
        worker: worker_runtime.WorkerRuntime = .{},
        worker_thread: ?std.Thread = null,
        turn_failure_told: bool = false,
    } = .{},
    first_process_error: ?anyerror = null,
    /// The first work shows the text that ends its turn, as a refusal does.
    first_process_tells_failure: bool = false,
    every_process_error: ?anyerror = null,
    shutdown_after_count: usize = 1,
    processed_count: usize = 0,
    successful_count: usize = 0,
    saw_recovery_prompt: bool = false,

    fn deinit(self: *TestWorkerApp) void {
        if (self.agent().worker_thread) |thread| {
            self.agent().worker.requestShutdown();
            thread.join();
            self.agent().worker_thread = null;
        }
        self.agent().worker.deinit(std.heap.c_allocator);
    }

    fn processQueuedWork(self: *TestWorkerApp, _: anytype, work: worker_runtime.WorkItem, _: *?compaction_activity.ErrorProvenance) !void {
        self.processed_count += 1;
        if (self.processed_count >= self.shutdown_after_count) self.agent().worker.requestShutdown();
        if (self.processed_count == 1) {
            if (self.first_process_tells_failure) self.agent().turn_failure_told = true;
            if (self.first_process_error) |err| return err;
        }
        if (self.every_process_error) |err| return err;
        self.successful_count += 1;
        self.saw_recovery_prompt = switch (work) {
            .prompt => |job| std.mem.eql(u8, job.prompt, "recovery"),
            .compact_context => false,
        };
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

fn makeQueuedPrompt(alloc: std.mem.Allocator, text: []const u8) !worker_runtime.QueuedPrompt {
    return .{
        .author = .user,
        .prompt = try alloc.dupe(u8, text),
        .images = &.{},
        .model = try alloc.dupe(u8, "test-model"),
        .api_key = try alloc.dupe(u8, "test-key"),
        .permission_mode = .ask,
        .history = try alloc.alloc(types.HistoryTurn, 0),
        .grants = try alloc.alloc(types.PermissionGrant, 0),
    };
}

fn queuePrompt(app: *TestWorkerApp, text: []const u8) !void {
    const prompt = try makeQueuedPrompt(std.heap.c_allocator, text);
    errdefer worker_runtime.freeQueuedPrompt(std.heap.c_allocator, prompt);
    try app.agent().worker.enqueuePrompt(std.heap.c_allocator, prompt);
}

test "an agent's first work starts its worker thread, which runs the work and exits on shutdown" {
    var app = TestWorkerApp{};
    defer app.deinit();

    try std.testing.expect(app.agent().worker_thread == null);
    try Runtime(TestWorkerApp).startWorkerForWork(&app, (&app).agent());
    try queuePrompt(&app, "hello");

    const thread = app.agent().worker_thread.?;
    thread.join();
    app.agent().worker_thread = null;

    try std.testing.expectEqual(@as(usize, 1), app.processed_count);
    const snapshot = try app.agent().worker.snapshotState(std.testing.allocator);
    defer snapshot.deinit(std.testing.allocator);
    try std.testing.expect(!snapshot.processing);
    try std.testing.expectEqual(@as(usize, 0), snapshot.queued_count);
}

test "a later admission keeps the agent's one worker thread" {
    var app = TestWorkerApp{ .shutdown_after_count = 2 };
    defer app.deinit();

    try Runtime(TestWorkerApp).startWorkerForWork(&app, (&app).agent());
    const first = app.agent().worker_thread.?;
    try queuePrompt(&app, "first");
    try Runtime(TestWorkerApp).startWorkerForWork(&app, (&app).agent());
    try std.testing.expectEqual(first.getHandle(), app.agent().worker_thread.?.getHandle());
    try queuePrompt(&app, "second");

    first.join();
    app.agent().worker_thread = null;
    try std.testing.expectEqual(@as(usize, 2), app.processed_count);
}

test "a worker asked to stop gets no thread for the work it refuses" {
    // A closed chat can stay listed until its slot thread lets go; a thread
    // started for it then would outlive its close's join
    // (`tests/tla/agents/WorkerStart.tla` JoinedWhenClosed).
    var app = TestWorkerApp{};
    defer app.deinit();

    app.agent().worker.requestShutdown();
    try Runtime(TestWorkerApp).startWorkerForWork(&app, (&app).agent());
    try std.testing.expect(app.agent().worker_thread == null);
    try std.testing.expectError(error.WorkerStopped, queuePrompt(&app, "refused"));
}

test "worker thread reports queued prompt failures as worker events" {
    var app = TestWorkerApp{ .first_process_error = error.SyntaxError };
    defer app.deinit();

    try Runtime(TestWorkerApp).startWorkerForWork(&app, (&app).agent());
    try queuePrompt(&app, "bad json");

    const thread = app.agent().worker_thread.?;
    thread.join();
    app.agent().worker_thread = null;

    var events = app.agent().worker.takeEvents();
    defer events.deinit(std.heap.c_allocator);
    defer for (events.items) |event| worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);

    var saw_error = false;
    for (events.items) |event| {
        switch (event) {
            .error_text => |notice| {
                saw_error = true;
                try std.testing.expectEqualStrings("", notice.topic);
                try std.testing.expectEqual(types.NoticeTone.@"error", notice.tone);
                try std.testing.expect(std.mem.find(u8, notice.body, "Request failed") != null);
                try std.testing.expect(std.mem.find(u8, notice.body, "invalid JSON syntax") != null);
                // The raw error name goes only to the trace.
                try std.testing.expect(std.mem.find(u8, notice.body, "SyntaxError") == null);
            },
            else => {},
        }
    }

    try std.testing.expect(saw_error);
}

test "a turn that showed why it failed gets no Request failed line, and the next turn does" {
    var app = TestWorkerApp{
        .first_process_tells_failure = true,
        .every_process_error = error.ModelError,
        .shutdown_after_count = 2,
    };
    defer app.deinit();

    try Runtime(TestWorkerApp).startWorkerForWork(&app, (&app).agent());
    try queuePrompt(&app, "refused");
    try queuePrompt(&app, "failed without words");
    const thread = app.agent().worker_thread.?;
    thread.join();
    app.agent().worker_thread = null;

    var events = app.agent().worker.takeEvents();
    defer events.deinit(std.heap.c_allocator);
    defer for (events.items) |event| worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
    var lines: usize = 0;
    for (events.items) |event| switch (event) {
        .error_text => |notice| {
            lines += 1;
            try std.testing.expectEqualStrings("Request failed: model error", notice.body);
        },
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 2), app.processed_count);
    try std.testing.expectEqual(@as(usize, 1), lines);
    try std.testing.expect(!app.agent().turn_failure_told);
}

test "worker continues after project context selector failures" {
    const errors = [_]anyerror{
        error.OutOfMemory,
        error.NoSpaceLeft,
        error.WriteFailed,
    };

    for (errors) |expected_error| {
        var app = TestWorkerApp{
            .first_process_error = expected_error,
            .shutdown_after_count = 2,
        };
        defer app.deinit();

        try Runtime(TestWorkerApp).startWorkerForWork(&app, (&app).agent());
        try queuePrompt(&app, "selector failure");
        try queuePrompt(&app, "recovery");

        const thread = app.agent().worker_thread.?;
        thread.join();
        app.agent().worker_thread = null;

        try std.testing.expectEqual(@as(usize, 2), app.processed_count);
        try std.testing.expectEqual(@as(usize, 1), app.successful_count);
        try std.testing.expect(app.saw_recovery_prompt);

        const snapshot = try app.agent().worker.snapshotState(std.testing.allocator);
        defer snapshot.deinit(std.testing.allocator);
        try std.testing.expect(!snapshot.processing);
        try std.testing.expectEqual(@as(usize, 0), snapshot.queued_count);

        var events = app.agent().worker.takeEvents();
        defer events.deinit(std.heap.c_allocator);
        defer for (events.items) |event| worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);

        var error_count: usize = 0;
        for (events.items) |event| switch (event) {
            .error_text => |notice| {
                error_count += 1;
                try std.testing.expect(std.mem.find(u8, notice.body, "Request failed") != null);
                var words: [128]u8 = undefined;
                const plain = types.plainErrorText(@errorName(expected_error), &words);
                try std.testing.expect(std.mem.find(u8, notice.body, plain) != null);
                try std.testing.expect(std.mem.find(u8, notice.body, @errorName(expected_error)) == null);
            },
            else => {},
        };
        try std.testing.expectEqual(@as(usize, 1), error_count);
    }
}

test "on a one-thread host, a prompt typed after a turn finished waits for that turn's commit" {
    // The browser terminal: its loop commits each finish a pass after the
    // turn pushed it. A turn that started first saved its first piece while
    // the finished turn was still open, and the late commit cleared it
    // (`tests/tla/subagent/MainMail.tla` CommitBeforeNextTurn, Cooperative).
    var app = TestWorkerApp{};
    defer app.deinit();
    const worker = &app.agent().worker;
    try std.testing.expect((try Runtime(TestWorkerApp).takeCooperativeWork(app.agent())) == null);

    const turn: types.HistoryTurn = .{ .assistant = .{ .user = .{ .text = @constCast("first") }, .assistant = @constCast("answer") } };
    try worker.pushEvent(std.heap.c_allocator, .{ .finish_prompt = &.{ .turn = turn, .turn_id = 41 } });
    try queuePrompt(&app, "typed after the finish");
    try std.testing.expect((try Runtime(TestWorkerApp).takeCooperativeWork(app.agent())) == null);

    worker.acknowledgeFinishCommitted();
    const work = (try Runtime(TestWorkerApp).takeCooperativeWork(app.agent())) orelse return error.TestExpectedWork;
    defer worker_runtime.freeWorkItem(std.heap.c_allocator, work);
    defer worker.finishProcessing();
    try std.testing.expectEqualStrings("typed after the finish", work.prompt.prompt);
}

test "a turn that yielded ends with a neutral update notice" {
    try std.testing.expectEqual(types.NoticeTone.neutral, yielded_notice.tone);
    try std.testing.expectEqualStrings("update", yielded_notice.topic);
}
