const std = @import("std");
const build_options = @import("build_options");
const fmt_rt = @import("../../shared/fmt_rt.zig");
const types = @import("../../shared/types.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const session_codec = @import("../../session/session_codec.zig");
const session_event = @import("../../session/session_event.zig");
const execution_memory_helpers = @import("../execution_memory.zig");
const deps_mod = @import("deps.zig");
const execution_memory = @import("execution_memory.zig");
const lifecycle_runtime = @import("lifecycle.zig");
const telemetry = @import("telemetry.zig");
const worker_runtime = @import("../worker_runtime.zig");
const agent_frame = @import("../../shared/agent_frame.zig");
const recovery_prompt = @import("../../shared/recovery_prompt.zig");
const continuation = @import("../../continuation/continuation.zig");

const track_recorded_searches = !build_options.libfx;

/// Pre-allocated completed provider-executed search awaiting `saveRunningCalls`
/// confirmation before joining `TurnFinalizationGuard` without failing.
/// Owned with `TurnFinalizationGuard.lease_allocator` until committed or freed.
const PreparedRecordedSearch = if (track_recorded_searches) struct {
    call: types.ToolCall,
    prefix: ?[]u8 = null,

    pub fn deinit(self: *@This(), alloc: Allocator) void {
        types.freeToolCall(alloc, self.call);
        if (self.prefix) |text| alloc.free(text);
        self.* = undefined;
    }
} else void;

const RecordedSearchStore = struct {
    calls: std.ArrayList(types.ToolCall) = .empty,
    prefixes: std.ArrayList(session_codec.RunningPrefix) = .empty,
    emitted_assistants: usize = 0,

    fn deinit(self: *RecordedSearchStore, alloc: Allocator) void {
        for (self.calls.items) |call| types.freeToolCall(alloc, call);
        self.calls.deinit(alloc);
        self.clearPrefixes(alloc);
        self.prefixes.deinit(alloc);
    }

    fn clearPrefixes(self: *RecordedSearchStore, alloc: Allocator) void {
        for (self.prefixes.items) |prefix| alloc.free(prefix.text);
        self.prefixes.clearRetainingCapacity();
    }
};

const Allocator = std.mem.Allocator;
const AgentRuntimeDeps = deps_mod.AgentRuntimeDeps;
const ChatMessage = types.ChatMessage;
const HistoryTurn = types.HistoryTurn;
const LifecycleContext = lifecycle_runtime.LifecycleContext;
const QueuedPrompt = worker_runtime.QueuedPrompt;
const TraceContext = debug_trace.TraceContext;
const TurnSummaryAccumulator = telemetry.TurnSummaryAccumulator;

pub const PromptFinishTrace = struct {
    ctx: TraceContext,
    emitted: bool = false,

    pub fn finish(self: *PromptFinishTrace, outcome: []const u8) void {
        if (self.emitted) return;
        self.emitted = true;
        debug_trace.eventf("agent", "prompt_finish", self.ctx, "outcome_kind={s}", .{outcome});
    }
};

pub const TurnFinalizationGuard = struct {
    pub const State = enum {
        open,
        emitted,
        fatal,
        yielded,
    };

    deps: *const AgentRuntimeDeps,
    turn_id: u64,
    lifecycle: LifecycleContext,
    state: State = .open,
    outcome: ?types.TurnPresentationOutcome = null,
    /// The provider's words for the error that ends the turn, kept by
    /// `noteFailure`, which the turn's end reports when the turn failed.
    failure: ?types.ModelFailureDiagnostic = null,
    /// True once any step of this turn succeeded after an automatic retry.
    recovered_from_retry: bool = false,
    /// Every message the turn answers is a monitor's event: the prompt that
    /// opened it (`noteOpeningPrompt`) and each message that joined it
    /// (`noteJoined`). One message from the person or another agent makes
    /// the turn theirs, so it ends with its turn-end sound.
    monitor_events_only: bool = false,
    /// The user stopped the turn with a cancel, not a steering message. Set in `finish`
    /// once the host has said so; `processAgentPrompt` runs the user's Interrupt hooks for it.
    ended_by_user: bool = false,
    compacted_execution: execution_memory.CompactedExecutionBoundary = .{},
    /// The runtime context this turn captured for the session, if it did.
    /// Every save of the turn carries it, so a streamed turn keeps one prefix
    /// (D94). Borrowed from the turn's arena.
    captured_runtime_context: ?[][]u8 = null,
    /// The toolbox menu this turn sent first for the conversation, and what
    /// its change note told it, if it did. Every save of the turn carries
    /// them (D103). Borrowed from the turn's arena.
    saved_toolbox_menu: ?types.SavedToolboxMenu = null,
    toolbox_noted: ?types.ToolboxNoted = null,
    /// The effort this turn asked for, for a model that takes effort changes
    /// as messages, and the update it sends before its message. Every save of
    /// the turn carries them, from the first (D106).
    turn_effort: ?types.ReasoningEffort = null,
    effort_update: ?types.ReasoningEffort = null,
    /// The rules this turn gathered for the conversation's instructions, if
    /// it did. Every save of the turn carries them (D93). Borrowed from the
    /// turn's arena.
    saved_sent_rules: ?types.SavedSentRules = null,
    lease_allocator: Allocator = std.heap.c_allocator,
    agent_terminal_leases: std.ArrayList([]u8) = .empty,
    /// The turn's settled model calls, in the order they settled, for
    /// Ctrl+O. The first `stamped_model_calls` know their step; a newer one
    /// takes the step count the next save sees and keeps it, so every later
    /// save writes it the same way (`withTurnRecords`). Owned with
    /// `lease_allocator`.
    model_calls: std.ArrayList(types.ModelCallRecord) = .empty,
    stamped_model_calls: usize = 0,
    /// Some of the turn reached the session log, which keeps it open until
    /// its end is written, so a failure that ends it must end it there too
    /// (`AgentRuntimeDeps.session_log_turns`).
    turn_saved: bool = false,
    /// The prompt's write at the turn's start failed, and no write of the
    /// turn has landed since, so the next send writes it first.
    prompt_unsaved: bool = false,
    /// The turn ended with a finished prompt kept in history.
    turn_kept: bool = false,
    /// The step an error ended had its request closed for a closed window,
    /// whose clean record keeps the turn open for the next launch
    /// (`tests/tla/recovery/Resume.tla` Close).
    request_closed: bool = false,
    /// The turn's prompt went back to the person's composer, and the host
    /// left the turn out of the conversation (`give_back_prompt`), so the
    /// turn ends with nothing saved and no history of it.
    given_back: bool = false,
    /// A copy of the turn's prompt went to the composer, and the turn kept
    /// the prompt (`copy_prompt_back`), so no second copy follows.
    prompt_copied: bool = false,
    /// Shows the Ctrl+O lines of the running step's calls that still wait,
    /// so every line of the turn comes before its end, where a resume shows
    /// them (`tests/tla/full_detail/FullDetailOrder.tla` ReplayMatchesSaved).
    /// The step sets it while it runs (`orchestrator.zig` `CallRows`).
    waiting_rows: ?WaitingRows = null,
    /// Completed provider-executed searches already saved as `tool_running` in
    /// this turn's session log, matching `Session.running` so cancelled and
    /// steered live turns agree with `--resume` (`HistoryReadBack.tla`
    /// `LiveIsReload`). Owned with `lease_allocator`; `void` in `libfx`.
    recorded_searches: if (track_recorded_searches) RecordedSearchStore else void = if (track_recorded_searches) .{} else {},

    pub const WaitingRows = struct {
        ctx: *anyopaque,
        show: *const fn (ctx: *anyopaque) void,
    };

    /// Shows the running step's Ctrl+O lines that still wait, if a step
    /// runs (`waiting_rows`).
    pub fn showWaitingRows(self: *TurnFinalizationGuard) void {
        const rows = self.waiting_rows orelse return;
        rows.show(rows.ctx);
    }

    /// Notes whether a monitor's event opened the turn, from the prompt
    /// that begins it, and, for a resumed turn, whether every message that
    /// joined it before the stop was a monitor's event too.
    pub fn noteOpeningPrompt(self: *TurnFinalizationGuard, job: QueuedPrompt) void {
        self.monitor_events_only = isMonitorEvent(job.author, job.prompt);
        const checkpoint = job.resumed.checkpoint orelse return;
        for (checkpoint.execution.steering) |saved| {
            if (joinedFromSomeoneElse(saved.text)) self.monitor_events_only = false;
        }
    }

    /// Notes the messages that joined the turn at a boundary.
    pub fn noteJoined(self: *TurnFinalizationGuard, guidance: []const worker_runtime.SteeringMessage) void {
        for (guidance) |message| {
            if (!isMonitorEvent(message.author, message.text)) self.monitor_events_only = false;
        }
    }

    pub fn init(
        deps: *const AgentRuntimeDeps,
        turn_id: u64,
        lifecycle_context: LifecycleContext,
    ) TurnFinalizationGuard {
        std.debug.assert(turn_id != 0);
        return .{
            .deps = deps,
            .turn_id = turn_id,
            .lifecycle = lifecycle_context,
        };
    }

    /// The execution memory fx's history and the recovery checkpoint keep of
    /// this turn: the part after any in-turn compaction cut, with the runtime
    /// context the turn captured, the effort it asked for and the model calls
    /// it made. `execution`
    /// holds the whole turn; a call settled since the last save is placed
    /// after the steps it holds. Borrows `execution`, the captured texts and
    /// the call records.
    pub fn persistedExecution(self: *TurnFinalizationGuard, arena: Allocator, execution: types.ExecutionMemory) !types.ExecutionMemory {
        return self.compacted_execution.project(arena, self.withTurnRecords(execution));
    }

    /// The whole turn, with the same records, once a compaction inside it
    /// cut steps out of `persistedExecution`; null when none did. The session
    /// log saves it, and resume leaves the cut steps out again (D87). Borrows
    /// as `persistedExecution` does.
    pub fn savedExecution(self: *TurnFinalizationGuard, execution: types.ExecutionMemory) ?types.ExecutionMemory {
        const cut = self.compacted_execution;
        if (cut.tool_steps == 0 and cut.steering == 0) return null;
        return self.withTurnRecords(execution);
    }

    fn withTurnRecords(self: *TurnFinalizationGuard, execution: types.ExecutionMemory) types.ExecutionMemory {
        for (self.model_calls.items[self.stamped_model_calls..]) |*record| {
            record.after_tool_step_count = execution.tool_steps.len;
            record.after_steering_count = execution.steering.len;
        }
        self.stamped_model_calls = self.model_calls.items.len;
        var with_records = execution;
        with_records.model_calls = self.model_calls.items;
        with_records.runtime_context = self.captured_runtime_context;
        with_records.toolbox_menu = self.saved_toolbox_menu;
        with_records.toolbox_noted = self.toolbox_noted;
        with_records.turn_effort = self.turn_effort;
        with_records.effort_update = self.effort_update;
        with_records.sent_rules = self.saved_sent_rules;
        return with_records;
    }

    /// Keeps a settled call's record for every later save of the turn. One
    /// that can't be kept is traced and dropped: it only shows in Ctrl+O. A
    /// record the session would not read back (a model ID it refuses) is one
    /// of those, so the save never fails on it. Failure words the session
    /// would refuse are left out instead, as a read leaves them out, so the
    /// record and its tries are saved (`types.withShowableFailureWords`).
    pub fn recordModelCall(self: *TurnFinalizationGuard, settled: types.ModelCallRecord) void {
        const record = types.withShowableFailureWords(settled);
        if (!session_event.modelCallRecordReadable(record)) {
            debug_trace.logf("agent", "model call record dropped turn={d} model_len={d} dropped=saved_call_record reason=session_would_not_read", .{ self.turn_id, record.model.len });
            return;
        }
        const owned = types.dupeModelCallRecord(self.lease_allocator, record) catch |err| {
            debug_trace.logf("agent", "model call record dropped turn={d} err={s} dropped=saved_call_record", .{ self.turn_id, @errorName(err) });
            return;
        };
        self.model_calls.append(self.lease_allocator, owned) catch |err| {
            types.freeModelCallRecordStrings(self.lease_allocator, owned);
            debug_trace.logf("agent", "model call record dropped turn={d} err={s} dropped=saved_call_record", .{ self.turn_id, @errorName(err) });
        };
    }

    pub fn deinit(self: *TurnFinalizationGuard) void {
        for (self.agent_terminal_leases.items) |session_id| {
            self.lease_allocator.free(session_id);
        }
        self.agent_terminal_leases.deinit(self.lease_allocator);
        for (self.model_calls.items) |record| types.freeModelCallRecordStrings(self.lease_allocator, record);
        self.model_calls.deinit(self.lease_allocator);
        if (comptime track_recorded_searches) self.recorded_searches.deinit(self.lease_allocator);
        self.* = undefined;
    }

    pub fn hasRecordedSearches(self: *const TurnFinalizationGuard) bool {
        if (comptime !track_recorded_searches) return false;
        return self.recorded_searches.calls.items.len > 0;
    }

    /// Clones `call` (with `types.savedArguments` depth clamping) and optional
    /// non-empty `prefix`, reserving capacity so `commitRecordedSearch` cannot
    /// fail after `saveRunningCalls` succeeds. Returns null when `call`'s
    /// durable ID is already recorded or in `libfx`.
    pub fn prepareRecordedSearch(
        self: *TurnFinalizationGuard,
        call: types.ToolCall,
        prefix: ?[]const u8,
    ) Allocator.Error!?PreparedRecordedSearch {
        if (comptime !track_recorded_searches) return null;
        const alloc = self.lease_allocator;
        var clamped_call = call;
        const clamped = types.savedArguments(call.arguments_json, call.argument_integrity);
        clamped_call.arguments_json = clamped.arguments_json;
        var persisted = try execution_memory_helpers.dupePersistedToolCall(alloc, clamped_call);
        persisted.argument_integrity = clamped.argument_integrity;
        errdefer types.freeToolCall(alloc, persisted);
        for (self.recorded_searches.calls.items) |existing| {
            if (std.mem.eql(u8, existing.id, persisted.id)) {
                types.freeToolCall(alloc, persisted);
                return null;
            }
        }
        const owned_prefix: ?[]u8 = if (prefix) |text|
            if (text.len > 0) try alloc.dupe(u8, text) else null
        else
            null;
        errdefer if (owned_prefix) |text| alloc.free(text);
        try self.recorded_searches.calls.ensureUnusedCapacity(alloc, 1);
        if (owned_prefix != null) try self.recorded_searches.prefixes.ensureUnusedCapacity(alloc, 1);
        return .{ .call = persisted, .prefix = owned_prefix };
    }

    /// Commits a `PreparedRecordedSearch` after `saveRunningCalls` succeeded.
    pub fn commitRecordedSearch(self: *TurnFinalizationGuard, prepared: *PreparedRecordedSearch) void {
        if (comptime !track_recorded_searches) return;
        if (prepared.prefix) |text| {
            self.recorded_searches.prefixes.appendAssumeCapacity(.{
                .first = self.recorded_searches.calls.items.len,
                .text = text,
            });
        }
        self.recorded_searches.calls.appendAssumeCapacity(prepared.call);
        prepared.* = undefined;
    }

    /// Frees and clears recorded searches and their saved prefixes after the
    /// session log discards the open turn's running calls on a stream-guard
    /// abort. Keeps `emitted_assistants`, which tracks committed `.assistant`
    /// pieces still present in the turn log.
    pub fn clearRecordedSearches(self: *TurnFinalizationGuard) void {
        if (comptime !track_recorded_searches) return;
        const alloc = self.lease_allocator;
        for (self.recorded_searches.calls.items) |call| types.freeToolCall(alloc, call);
        self.recorded_searches.calls.clearRetainingCapacity();
        self.recorded_searches.clearPrefixes(alloc);
    }

    /// Clears saved assistant prefixes when `execution` advances the emitted
    /// `.assistant` event count, matching session replay (`session_adapter.zig`).
    pub fn noteEmittedAssistants(self: *TurnFinalizationGuard, execution: types.ExecutionMemory) void {
        if (comptime !track_recorded_searches) return;
        const count = countEmittedAssistants(execution);
        if (count > self.recorded_searches.emitted_assistants) {
            self.recorded_searches.clearPrefixes(self.lease_allocator);
            self.recorded_searches.emitted_assistants = count;
        }
    }

    /// Clears stale assistant prefixes from `existing`, then appends recorded
    /// searches not already represented in `existing.tool_steps` into `target`
    /// using `session_codec.appendAnsweredRunning`. `consumed_prefix` borrows
    /// from this guard until `noteEmittedAssistants` clears it or `deinit` runs.
    pub fn foldRecordedSearches(
        self: *TurnFinalizationGuard,
        alloc: Allocator,
        target: *types.ExecutionMemory,
        existing: types.ExecutionMemory,
    ) !session_codec.AnsweredRunningResult {
        if (comptime !track_recorded_searches) return .{};
        const calls = self.recorded_searches.calls.items;
        if (calls.len == 0) return .{};
        self.noteEmittedAssistants(existing);
        var scratch = std.heap.ArenaAllocator.init(alloc);
        defer scratch.deinit();
        const sa = scratch.allocator();
        var represented: std.ArrayList([]const u8) = .empty;
        for (existing.tool_steps) |step| {
            for (step.tool_calls) |call| try represented.append(sa, call.id);
            for (step.tool_results) |result| try represented.append(sa, result.tool_call_id);
        }
        const entries = try sa.alloc(session_codec.AnsweredRunning, calls.len);
        for (calls, entries) |call, *entry| {
            entry.* = .{
                .call = call,
                .recorded = if (call.provider_result) |output| .{
                    .output = output,
                    .failed = execution_memory.classifyProviderExecutedResultStatus(output) == .failure,
                } else null,
            };
        }
        return session_codec.appendAnsweredRunning(alloc, target, entries, represented.items, self.recorded_searches.prefixes.items, true);
    }

    pub fn track_agent_terminal_lease(
        self: *TurnFinalizationGuard,
        session_id: []const u8,
    ) Allocator.Error!void {
        // libfx's kernel never registers `.terminal` tools (`allowsNativeTools()` is false).
        if (comptime build_options.libfx_kernel) return;
        for (self.agent_terminal_leases.items) |tracked| {
            if (std.mem.eql(u8, tracked, session_id)) return;
        }
        const owned = try self.lease_allocator.dupe(u8, session_id);
        errdefer self.lease_allocator.free(owned);
        try self.agent_terminal_leases.append(self.lease_allocator, owned);
    }

    pub fn remove_agent_terminal_lease(
        self: *TurnFinalizationGuard,
        session_id: []const u8,
    ) void {
        if (comptime build_options.libfx_kernel) return;
        for (self.agent_terminal_leases.items, 0..) |tracked, index| {
            if (!std.mem.eql(u8, tracked, session_id)) continue;
            const removed = self.agent_terminal_leases.swapRemove(index);
            self.lease_allocator.free(removed);
            return;
        }
    }

    fn cleanup_agent_terminal_leases(self: *TurnFinalizationGuard) void {
        if (comptime build_options.libfx_kernel) return;
        for (self.agent_terminal_leases.items) |session_id| {
            self.deps.release_agent_terminal_lease(
                self.deps.ctx,
                session_id,
            ) catch |err| {
                debug_trace.logf(
                    "terminal",
                    "turn lease cleanup failed turn_id={d} session_id={s} err={s}",
                    .{ self.turn_id, session_id, @errorName(err) },
                );
            };
        }
    }

    /// Whether the turn ended because the user cancelled it. Only an interrupted
    /// turn can be one, and the host must confirm it: steering that hands the turn
    /// off also ends it interrupted. A host without the callback gives no answer,
    /// so its interruption is not counted as the user's. The host is asked at most
    /// once per finish, while the turn is still the active one.
    fn endsByUserCancel(self: *TurnFinalizationGuard, outcome: types.TurnPresentationOutcome) bool {
        if (comptime build_options.libfx_kernel) return false;
        if (outcome != .interrupted) return false;
        const explicit = self.deps.turn_ends_by_explicit_cancel orelse return false;
        return explicit(self.deps.ctx, self.turn_id);
    }

    /// Whether the turn's end must stop the commands steering moved to the
    /// background: only when the user cancelled it.
    fn stops_steering_detached_commands(self: *TurnFinalizationGuard, ended_by_user: bool) bool {
        if (comptime build_options.libfx_kernel) return false;
        return ended_by_user and self.deps.stop_steering_detached_commands != null;
    }

    fn stop_steering_detached_commands(self: *TurnFinalizationGuard) void {
        if (comptime build_options.libfx_kernel) return;
        const stop = self.deps.stop_steering_detached_commands orelse return;
        stop(self.deps.ctx, self.turn_id) catch |err| {
            debug_trace.logf(
                "shell",
                "steering-detached command cleanup failed turn_id={d} err={s} dropped=background_command_stop",
                .{ self.turn_id, @errorName(err) },
            );
        };
    }

    /// Keeps the provider's words for the error that ends this turn, so its
    /// end tells a subagent's parent why it failed. The first error stays:
    /// later ones follow from it.
    pub fn noteFailure(self: *TurnFinalizationGuard, diagnostic: types.ModelFailureDiagnostic) void {
        if (self.failure == null) self.failure = diagnostic;
    }

    /// Marks that a step in this turn succeeded after an automatic retry.
    pub fn noteRecoveredFromRetry(self: *TurnFinalizationGuard) void {
        self.recovered_from_retry = true;
    }

    /// Leaves a turn that yielded open: its host resumes the same turn, and
    /// that run reports how it ends (`tests/tla/recovery/Resume.tla`
    /// Relaunch). The terminal leases this run took are still released.
    pub fn leaveOpenForResume(self: *TurnFinalizationGuard) void {
        if (self.state != .open) return;
        self.cleanup_agent_terminal_leases();
        self.state = .yielded;
    }

    pub fn finish(
        self: *TurnFinalizationGuard,
        outcome: types.TurnPresentationOutcome,
        disposition: ?types.ProviderCompletionDisposition,
        finished_prompt: ?types.FinishedPrompt,
    ) !void {
        if (self.state != .open) {
            if (finished_prompt) |finished| {
                types.freeFinishedPrompt(std.heap.c_allocator, finished);
            }
            debug_trace.logf(
                "agent",
                "duplicate turn finalization ignored turn_id={d} state={s}",
                .{ self.turn_id, @tagName(self.state) },
            );
            return;
        }
        // The prompt is the person's again, so no save of the turn may bring
        // it back into the conversation.
        if (self.given_back) if (finished_prompt) |finished| {
            debug_trace.logf("agent", "given-back turn's save dropped turn_id={d} dropped=finished_prompt reason=prompt_given_back", .{self.turn_id});
            types.freeFinishedPrompt(std.heap.c_allocator, finished);
            return self.finish(outcome, disposition, null);
        };

        self.showWaitingRows();
        self.cleanup_agent_terminal_leases();
        // The turn's last reply ends here, failed or not, so the answer of a
        // turn after it, such as one for a subagent's report, starts a new
        // answer. Only a host's display reads it, so a failed send ends no
        // turn.
        self.deps.push_text(self.deps.ctx, .answer_break) catch |err| {
            debug_trace.logf("agent", "dropped the answer break at the end of turn_id={d}: {s}", .{ self.turn_id, @errorName(err) });
        };
        // Decided before the report, since a prompt typed once the turn is
        // reported can join its ending as steering. The stops start after
        // it and run in the background: a command that ignores SIGTERM takes
        // seconds to stop, and neither the turn's end nor the next prompt
        // waits for it.
        const ended_by_user = self.endsByUserCancel(outcome);
        self.ended_by_user = ended_by_user;
        const stop_detached = self.stops_steering_detached_commands(ended_by_user);

        const settled = settledDisposition(outcome, disposition, finished_prompt != null);
        self.deps.finalize_turn(self.deps.ctx, .{
            .turn_id = self.turn_id,
            .outcome = outcome,
            .disposition = settled,
            .failure = if (outcome == .failed) self.failure else null,
            .recovered_from_retry = outcome == .completed and self.recovered_from_retry,
        }) catch |err| {
            self.state = .fatal;
            if (stop_detached) self.stop_steering_detached_commands();
            if (finished_prompt) |finished| {
                types.freeFinishedPrompt(std.heap.c_allocator, finished);
            }
            return err;
        };
        self.state = .emitted;
        self.outcome = outcome;

        // Runs last, after the finish event and the post-turn checkpoint.
        defer if (stop_detached) self.stop_steering_detached_commands();
        defer lifecycle_runtime.dispatchPostTurnEndCheckpoint(self.lifecycle, .{
            .turn_id = self.turn_id,
            .outcome = outcome,
            .provider_disposition = settled,
            .monitor_events_only = self.monitor_events_only,
        });

        if (finished_prompt) |finished| {
            var qualified_finished = finished;
            qualified_finished.terminal_outcome = outcome;
            qualified_finished.turn_id = self.turn_id;
            const boxed = worker_runtime.box(std.heap.c_allocator, qualified_finished) catch |err| {
                types.freeFinishedPrompt(std.heap.c_allocator, qualified_finished);
                return err;
            };
            try self.deps.push_event(self.deps.ctx, .{ .finish_prompt = boxed });
            self.turn_kept = true;
        }
    }
};

/// Counts `.assistant` events `session_event.appendExecutionConversationEvents`
/// emits for `execution` without allocating.
fn countEmittedAssistants(execution: types.ExecutionMemory) usize {
    var count: usize = 0;
    for (execution.steering) |steering| {
        if (steering.assistant_prefix) |text| {
            if (text.len > 0) count += 1;
        }
    }
    for (execution.tool_steps, 0..) |step, index| {
        const assistant = step.assistant orelse "";
        const follows_standalone = index > 0 and execution.tool_steps[index - 1].tool_calls.len == 0;
        if (assistant.len > 0 or step.provider_replay != null or follows_standalone) count += 1;
    }
    return count;
}

/// A monitor's event reaches the agent as another agent's message in a
/// monitor's frame, which fx writes itself.
fn isMonitorEvent(author: types.MessageAuthor, prompt: []const u8) bool {
    return author == .child and agent_frame.monitorHeaderLen(prompt) != null;
}

/// Whether saved steering `text` is a message from the person or another
/// agent. A saved turn keeps no author, so a monitor's event is known by its
/// frame alone, as the restored turn shows it to the model. An empty boundary
/// mark, fx's prompt to a stalled turn, and its resume notice are fx's own.
fn joinedFromSomeoneElse(text: []const u8) bool {
    if (text.len == 0) return false;
    if (recovery_prompt.fromSaved(text) != null) return false;
    if (std.mem.eql(u8, text, continuation.resume_notice)) return false;
    return agent_frame.monitorHeaderLen(text) == null;
}

test "only a message in a monitor's frame from fx counts as a monitor's event" {
    const event = agent_frame.monitor_header ++ "{\"agent\":\"ci\",\"source\":\"monitor\",\"message\":\"tick\"}\n";
    try std.testing.expect(isMonitorEvent(.child, event));
    try std.testing.expect(isMonitorEvent(.child, agent_frame.legacy_monitor_header ++ "{}\n"));
    // The person typing the frame's words is still the person.
    try std.testing.expect(!isMonitorEvent(.user, event));
    try std.testing.expect(!isMonitorEvent(.child, agent_frame.message_header ++ "{}\n"));
    try std.testing.expect(!isMonitorEvent(.parent, event));
}

/// What a finish tells its host about the turn's place in the history. A
/// disposition the caller passed stays. A failed finish that carries a
/// finished prompt and no disposition is a kept failure: fx attaches a finished
/// prompt exactly where it saves the turn in the history, so the next request
/// holds this turn and the host must not report it as left out
/// (`tests/tla/acp/AcpStopReasons.tla` RefusalLeavesTurnOut, DroppedTurnRefuses).
fn settledDisposition(
    outcome: types.TurnPresentationOutcome,
    disposition: ?types.ProviderCompletionDisposition,
    finished_prompt_attached: bool,
) ?types.ProviderCompletionDisposition {
    if (disposition != null) return disposition;
    if (outcome == .failed and finished_prompt_attached) return .kept_failure;
    return null;
}

test "settledDisposition fills a null disposition only for a failed finish with a finished prompt" {
    const Disposition = types.ProviderCompletionDisposition;
    // The rule.
    try std.testing.expectEqual(@as(?Disposition, .kept_failure), settledDisposition(.failed, null, true));
    // A failed turn fx did not save has no finished prompt.
    try std.testing.expectEqual(@as(?Disposition, null), settledDisposition(.failed, null, false));
    // No other outcome is a failure.
    for ([_]types.TurnPresentationOutcome{ .completed, .interrupted, .paused }) |outcome| {
        try std.testing.expectEqual(@as(?Disposition, null), settledDisposition(outcome, null, true));
    }
    // A disposition the caller passed always stays.
    for ([_]Disposition{ .completed, .length_limited, .step_limited, .kept_failure }) |explicit| {
        for ([_]bool{ false, true }) |attached| {
            try std.testing.expectEqual(@as(?Disposition, explicit), settledDisposition(.failed, explicit, attached));
        }
    }
}

pub const TerminalText = struct {
    history: []const u8,
    presentation: ?[]const u8 = null,
    synthetic_empty: types.SyntheticEmpty = .none,
};

/// Joins two visible parts with one newline when both are non-empty.
pub fn joinVisibleSegments(
    alloc: Allocator,
    first: ?[]const u8,
    second: ?[]const u8,
) Allocator.Error![]u8 {
    const earlier = first orelse "";
    const later = second orelse "";
    if (earlier.len == 0) return alloc.dupe(u8, later);
    if (later.len == 0) return alloc.dupe(u8, earlier);
    return fmt_rt.allocPrint(alloc, "{s}\n{s}", .{ earlier, later });
}

test "visible segments join with one newline" {
    const joined = try joinVisibleSegments(
        std.testing.allocator,
        "first",
        "second",
    );
    defer std.testing.allocator.free(joined);

    try std.testing.expectEqualStrings("first\nsecond", joined);
}

/// The candidate is already retained as an original response. History borrows
/// only current text; the caller owns the joined presentation.
pub fn stopTerminalText(
    alloc: std.mem.Allocator,
    candidate: ?[]const u8,
    current: ?[]const u8,
) Allocator.Error!TerminalText {
    const presentation = try joinVisibleSegments(alloc, candidate, current);
    return .{
        .history = current orelse "",
        .presentation = presentation,
    };
}

pub fn finishAssistantTerminalWithExecution(
    deps: *const AgentRuntimeDeps,
    finalization: *TurnFinalizationGuard,
    job: QueuedPrompt,
    execution: types.ExecutionMemory,
    summary: *TurnSummaryAccumulator,
    assistant_text: []const u8,
    outcome: types.TurnPresentationOutcome,
    disposition: ?types.ProviderCompletionDisposition,
    finish_trace: *PromptFinishTrace,
    trace_outcome: []const u8,
    replay: ?types.ProviderReplay,
    presentation_text: ?[]const u8,
    synthetic_empty: types.SyntheticEmpty,
) !void {
    var projection_arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer projection_arena.deinit();
    const context_execution = try finalization.persistedExecution(projection_arena.allocator(), execution);
    const completed_summary = summary.finish();
    var turn: HistoryTurn = .{ .assistant = .{
        .user = .{ .text = job.prompt, .images = job.images, .work_id = job.work_id, .author = job.author, .input_id = job.input_id },
        .assistant = @constCast(assistant_text),
        .provider_replay = replay,
        .execution = context_execution,
        .saved_execution = finalization.savedExecution(execution),
    } };
    types.setHistoryTurnSummary(&turn, completed_summary);
    const finished = try types.dupeFinishedPrompt(
        std.heap.c_allocator,
        .{
            .turn = turn,
            .summary = completed_summary,
            .presentation_text = presentation_text,
            .synthetic_empty = synthetic_empty,
        },
    );

    var propagation_error: ?anyerror = null;
    deps.propagate_history_turn(deps.ctx, turn) catch |err| {
        propagation_error = err;
    };
    try finalization.finish(outcome, disposition, finished);
    finish_trace.finish(trace_outcome);
    if (propagation_error) |err| return err;
}

pub fn finishExecutionOnlyFailureIfNeeded(
    deps: *const AgentRuntimeDeps,
    finalization: *TurnFinalizationGuard,
    arena: Allocator,
    job: QueuedPrompt,
    current_turn_messages: []const ChatMessage,
    summary: *TurnSummaryAccumulator,
    finish_trace: *PromptFinishTrace,
    terminal_materializing: *bool,
    trace_outcome: []const u8,
) !bool {
    const execution = try execution_memory.buildExecutionMemory(
        arena,
        current_turn_messages,
    );
    if (execution.isEmpty()) return false;

    try finishFailedTurn(deps, finalization, job, execution, summary, finish_trace, terminal_materializing, trace_outcome);
    return true;
}

/// A turn that a hook stopped before its first request is saved as a failed
/// turn with its prompt even when it did nothing else, so each stopped turn
/// keeps its prompt, not only one that happened to hold a turn note.
pub fn finishFailureKeepingPrompt(
    deps: *const AgentRuntimeDeps,
    finalization: *TurnFinalizationGuard,
    arena: Allocator,
    job: QueuedPrompt,
    current_turn_messages: []const ChatMessage,
    summary: *TurnSummaryAccumulator,
    finish_trace: *PromptFinishTrace,
    terminal_materializing: *bool,
    trace_outcome: []const u8,
) !void {
    const execution = try execution_memory.buildExecutionMemory(
        arena,
        current_turn_messages,
    );
    try finishFailedTurn(deps, finalization, job, execution, summary, finish_trace, terminal_materializing, trace_outcome);
}

fn finishFailedTurn(
    deps: *const AgentRuntimeDeps,
    finalization: *TurnFinalizationGuard,
    job: QueuedPrompt,
    execution: types.ExecutionMemory,
    summary: *TurnSummaryAccumulator,
    finish_trace: *PromptFinishTrace,
    terminal_materializing: *bool,
    trace_outcome: []const u8,
) !void {
    terminal_materializing.* = true;
    try finishAssistantTerminalWithExecution(
        deps,
        finalization,
        job,
        execution,
        summary,
        "",
        .failed,
        null,
        finish_trace,
        trace_outcome,
        null,
        null,
        .none,
    );
}

pub fn finalizeRetainedCandidateFailure(
    deps: *const AgentRuntimeDeps,
    finalization: *TurnFinalizationGuard,
    arena: Allocator,
    job: QueuedPrompt,
    current_turn_messages: []const ChatMessage,
    summary: *TurnSummaryAccumulator,
    finish_trace: *PromptFinishTrace,
    retained_candidate: ?[]const u8,
    latest_partial: ?[]const u8,
    terminal_materializing: *bool,
) !void {
    terminal_materializing.* = true;
    const assistant_text = try stopTerminalText(
        arena,
        retained_candidate,
        latest_partial,
    );
    const execution = try execution_memory.buildExecutionMemory(
        arena,
        current_turn_messages,
    );
    try finishAssistantTerminalWithExecution(
        deps,
        finalization,
        job,
        execution,
        summary,
        assistant_text.history,
        .failed,
        null,
        finish_trace,
        "error",
        null,
        assistant_text.presentation,
        .none,
    );
}

test "a save that fails keeps the turn's call records, and the next save places them the same" {
    const alloc = std.testing.allocator;
    var guard: TurnFinalizationGuard = .{
        .deps = undefined,
        .turn_id = 1,
        .lifecycle = undefined,
        .lease_allocator = alloc,
        // The turn compacted after its first step, so a save rebases its
        // records into the arena.
        .compacted_execution = .{ .tool_steps = 1 },
    };
    defer guard.deinit();
    var steps: [3]types.ToolExecutionStep = undefined;
    guard.recordModelCall(.{ .at_ms = 1_000, .provider = "gateway", .model = "m", .generation_id = "gen-1" });

    // The save after the second step fails before anything reaches the log.
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    var failed_arena = std.heap.ArenaAllocator.init(failing.allocator());
    defer failed_arena.deinit();
    try std.testing.expectError(error.OutOfMemory, guard.persistedExecution(failed_arena.allocator(), .{ .tool_steps = steps[0..2] }));

    // The next save, a step later, still writes the call after the second
    // step: the first step after the cut.
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const saved = try guard.persistedExecution(arena.allocator(), .{ .tool_steps = steps[0..3] });
    try std.testing.expectEqual(@as(usize, 1), saved.model_calls.len);
    try std.testing.expectEqualStrings("gen-1", saved.model_calls[0].generation_id.?);
    try std.testing.expectEqual(@as(usize, 1), saved.model_calls[0].after_tool_step_count);
}

test "a call record the session would not read back is not kept for a save" {
    const alloc = std.testing.allocator;
    var guard: TurnFinalizationGuard = .{
        .deps = undefined,
        .turn_id = 1,
        .lifecycle = undefined,
        .lease_allocator = alloc,
        .compacted_execution = .{ .tool_steps = 1 },
    };
    defer guard.deinit();
    guard.recordModelCall(.{ .at_ms = 1_000, .provider = "gateway", .model = "bad\x1b[2J" });
    guard.recordModelCall(.{ .at_ms = 2_000, .provider = "gateway", .model = "m" });
    try std.testing.expectEqual(@as(usize, 1), guard.model_calls.items.len);
    try std.testing.expectEqualStrings("m", guard.model_calls.items[0].model);
}

test "a call record whose retry cause the session would refuse is kept without it, with its tries" {
    const alloc = std.testing.allocator;
    var guard: TurnFinalizationGuard = .{
        .deps = undefined,
        .turn_id = 1,
        .lifecycle = undefined,
        .lease_allocator = alloc,
        .compacted_execution = .{ .tool_steps = 1 },
    };
    defer guard.deinit();
    guard.recordModelCall(.{ .at_ms = 1_000, .provider = "gateway", .model = "m", .recovered_on_try = 2, .resent_as_try = 2, .resent_cause = "x\x1b[2J" });
    try std.testing.expectEqual(@as(usize, 1), guard.model_calls.items.len);
    const kept = guard.model_calls.items[0];
    try std.testing.expectEqual(@as(?[]const u8, null), kept.resent_cause);
    try std.testing.expectEqual(@as(?u32, 2), kept.resent_as_try);
    try std.testing.expectEqual(@as(?u32, 2), kept.recovered_on_try);
}

test "eb03: finishAssistantTerminalWithExecution carries job.input_id to UserTurn.input_id" {
    const support = @import("tests/support.zig");
    const alloc = std.testing.allocator;
    var fake = support.FakeAgentRuntimeDeps.init(alloc);
    defer fake.deinit();
    var runtime_deps = fake.deps();

    var guard = TurnFinalizationGuard.init(&runtime_deps, 7, support.testLifecycleContext(lifecycle_runtime.RuntimeView.empty(), alloc, "/tmp"));
    defer guard.deinit();
    var summary = TurnSummaryAccumulator.init(0, "hello");
    var trace: PromptFinishTrace = .{ .ctx = .{} };
    const job: QueuedPrompt = .{
        .author = .user,
        .turn_id = 7,
        .input_id = 88,
        .prompt = @constCast("hello"),
        .images = &.{},
        .model = @constCast("model"),
        .api_key = @constCast("key"),
        .permission_mode = .auto,
        .history = &.{},
        .grants = &.{},
    };
    try finishAssistantTerminalWithExecution(
        &runtime_deps,
        &guard,
        job,
        .{},
        &summary,
        "done",
        .completed,
        .completed,
        &trace,
        "completed",
        null,
        null,
        .none,
    );
    try std.testing.expectEqual(@as(usize, 1), fake.history_turns.items.len);
    try std.testing.expectEqual(@as(?u64, 88), fake.history_turns.items[0].assistant.user.input_id);
    try std.testing.expectEqual(@as(usize, 1), fake.finish_event_count);
    try std.testing.expectEqual(@as(?u64, 88), fake.finish_user_input_id);
}

test "TurnFinalizationGuard emits recovered_from_retry only on completed outcome" {
    const Capture = struct {
        last: ?types.TurnFinished = null,
        fn finalize(ctx: *anyopaque, finished: types.TurnFinished) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.last = finished;
        }
    };
    const alloc = std.testing.allocator;
    const support = @import("tests/support.zig");
    var fake = support.FakeAgentRuntimeDeps.init(alloc);
    defer fake.deinit();
    var capture: Capture = .{};
    var runtime_deps = fake.deps();
    runtime_deps.ctx = &capture;
    runtime_deps.finalize_turn = Capture.finalize;
    runtime_deps.push_text = struct {
        fn push(_: *anyopaque, _: deps_mod.TextEmission) !void {}
    }.push;
    runtime_deps.turn_ends_by_explicit_cancel = null;
    runtime_deps.stop_steering_detached_commands = null;
    var ok_guard = TurnFinalizationGuard.init(&runtime_deps, 1, support.testLifecycleContext(lifecycle_runtime.RuntimeView.empty(), alloc, "/tmp"));
    defer ok_guard.deinit();
    ok_guard.noteRecoveredFromRetry();
    try ok_guard.finish(.completed, null, null);
    try std.testing.expect(capture.last.?.recovered_from_retry);
    var fail_guard = TurnFinalizationGuard.init(&runtime_deps, 2, support.testLifecycleContext(lifecycle_runtime.RuntimeView.empty(), alloc, "/tmp"));
    defer fail_guard.deinit();
    fail_guard.noteRecoveredFromRetry();
    try fail_guard.finish(.failed, null, null);
    try std.testing.expect(!capture.last.?.recovered_from_retry);
}
