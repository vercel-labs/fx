const std = @import("std");
const input_loop_guard = @import("../shared/input_loop_guard.zig");
const builtin = @import("builtin");
const testing_allocator = @import("../shared/testing_allocator.zig");
const approval_registry = @import("approval_registry.zig");
const reports = @import("reports.zig");
const authority = @import("authority.zig");
const child_state = @import("child_state.zig");
const domain = @import("domain.zig");
const execution = @import("execution.zig");
const live_metrics = @import("live_metrics.zig");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const end_test_controls = @import("end_test_controls.zig");
const start_test_controls = @import("start_test_controls.zig");
const publish_test_controls = @import("publish_test_controls.zig");
const permission_request = @import("../permissions/permission_request.zig");
const session_adapter = @import("../session/session_adapter.zig");
const session_codec = @import("../session/session_codec.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const types = @import("../shared/types.zig");
const text_utils = @import("../shared/text_utils.zig");

const Allocator = std.mem.Allocator;

const StartError = error{ OutOfMemory, OwnerClosed, ChildUnavailable, ThreadSpawnFailed };
const WaitError = error{ OutOfMemory, ChildUnavailable, StateUnavailable };

pub const Observation = struct {
    phase: child_state.Phase,
    outcome: ?child_state.Outcome = null,
    failure: ?types.ModelFailureDiagnostic = null,
};

const Slot = struct {
    owner: *Owner,
    child_id: []u8,
    metrics: live_metrics.LiveMetrics = .{},
    cancel: std.atomic.Value(bool) = .init(false),
    shutdown: std.atomic.Value(bool) = .init(false),
    /// Set by a stop, a cancel, or a close of the slot's work, never by a
    /// shutdown, and cleared only when the host chooses the next work
    /// (`markNext`). Each turn of the work keeps it, also one that begins
    /// after it, while the worker's own flag clears as each turn begins; the
    /// child's log keeps the cancel by it (D108). The slot outlives every
    /// session and turn of its works, which read it (`TurnContext.durable_cancel`).
    durable_cancel: std.atomic.Value(bool) = .init(false),
    /// The turns of a plain run's works whose cancel the child's log keeps,
    /// and those that can never resume: a stop, a cancel, or a close of the
    /// work asks for the mark of `work_turn` (`stopTurn`). A hosted work's
    /// turns are its child agent's worker's (`WorkerRuntime.turn_marks`).
    /// The slot outlives every session and turn of its works, which read it
    /// (`TurnContext.turn_marks`).
    turn_marks: session_adapter.TurnMarks = .{},
    /// The turn id of the slot's work in `turn_marks`: the host's choice of
    /// the next work takes the next (`markNext`), so a stop of one work never
    /// speaks for another.
    work_turn: u64 = 1,
    /// Where a hosted work's own prompt turn is, which a stop of the work
    /// stops, and no other turn of the child's agent (`stopHostedTurn`).
    /// A plain run's worker runs only its work, so it is not used there.
    /// Guarded by the owner's lock.
    prompt_turn: PromptTurn = .not_queued,
    /// Set by the parent's `stop`, so the end owes no report.
    stopped_by_parent: bool = false,
    /// Set when the user stops the turn on the child's screen, so its
    /// report says who cancelled it.
    stopped_by_user: bool = false,
    /// Set when the user closes the child from the agent list, so its
    /// report says the user closed it.
    closed_by_user: bool = false,
    /// Set once the work's end is recorded, until the host chooses a next
    /// work for the slot (`markNext`). A stop or close that finds it set has
    /// no work to end, stopped or not: the slot has only not gone on yet
    /// (`tests/tla/subagent/StopMessage.tla` GapStopHonest).
    ended: bool = false,
    /// How many of the parent's messages the slot's work carries that no turn
    /// has begun on: set when the host chooses the work (`markNext`) or starts
    /// the slot with it, and zero once its turn begins: at the attach of a
    /// plain turn, or when the child's own agent begins a hosted one
    /// (`hostedTurnBegins`). The parent's stop or close before that drops them
    /// and counts them (`stop`,
    /// `tests/tla/subagent/StopMessage.tla` NoSilentLoss).
    unstarted: usize = 0,
    /// How many of the parent's messages `unstarted` held when the hosted
    /// turn's start took them (`hostedTurnBegins`), so a start the child's
    /// worker then refuses, as it does while fx waits to restart for an
    /// upgrade, reports them as never run. Guarded by the owner's lock.
    begun_messages: usize = 0,
    /// Set once the work's turn begins: at the attach of a plain turn, or
    /// once the child's worker took a hosted one (`hostedTurnTaken`), never
    /// for a start that failed, and cleared when the host chooses the slot's
    /// next work (`markNext`). Until then, and until the work's end is
    /// saved, its start is in flight (`startInFlight`). Guarded by the
    /// owner's lock.
    turn_begun: bool = false,
    /// Set by the host once it has no next work for the slot, which then
    /// finishes. A start for the child waits for that.
    ending: bool = false,
    /// The parent's messages the ended turn never took, as works of their
    /// own, for the host to queue next. Owned; emptied after each work.
    leftovers: std.ArrayList(child_state.ActiveWork) = .empty,
    /// How many of `leftovers`, from the first, the parent's stop or close has
    /// counted as dropped, or the host holds as waiting messages, so none counts
    /// them twice.
    leftovers_counted: usize = 0,
    /// How many of the parent's messages the ended turn never took were lost
    /// before `leftovers` held them, so no list holds them. `keepLeftovers`
    /// adds to it. A stop or close takes it (`takeKeptLocked`), the host's end
    /// hook takes it (`takeLostLeftovers`), and `freeLeftovers` drops it with
    /// a trace.
    leftovers_lost: usize = 0,
    /// Set once the parent's stop or close counted the kept messages: the
    /// host's end hook must not queue them (`handOverLeftovers`).
    kept_dropped: bool = false,
    /// True for this single work when it continues a child's yielded turn
    /// instead of sending a new message; cleared once this work ends.
    continues_yielded: bool = false,
    worker: ?*worker_runtime.WorkerRuntime = null,
    /// True when `worker` is the child agent's own, which runs its later
    /// turns too: stopping the turn cancels it instead of shutting it down.
    hosted: bool = false,
    work_id: ?[]const u8 = null,
    /// References a resolution holds to this slot's route. `pinWorkerRoute`
    /// takes one without the owner's lock, because a resolution holds the
    /// registry's mutex there and a stop holds the owner's while it waits for
    /// the child's worker (worker -> registry -> owner -> worker).
    route_refs: std.atomic.Value(usize) = .init(0),
    /// Set before `detachWorker` drops the worker: a route that is closed takes
    /// no new reference, so none outlives the worker.
    route_closed: std.atomic.Value(bool) = .init(false),
    waiters: usize = 0,
    route_changed: std.Io.Condition = .init,
    thread: ?std.Thread = null,
    completion: union(enum) { running, published: Observation, unpublished } = .running,
};

/// A child with this many unread messages from its parent takes no more
/// until its next step reads them (`tests/tla/subagent/SteerQueue.tla`
/// RefusedOnlyWhenFull).
pub const max_unread_feedback = 64;

const FeedbackResult = union(enum) {
    receipt: types.SteeringDelivery,
    waiting,
    /// A stop has ended the child's turn, which is still ending: the message
    /// waits for the child's next turn.
    stopping,
    /// The child's work is running but its turn has not begun: the worker
    /// has not attached, or has not started the turn. The message waits for
    /// the turn to begin and joins it (`tests/tla/subagent/StopMessage.tla`
    /// JoinsStartingWork).
    starting,
    /// The child's turn is asked to stop for fx's upgrade restart, so it
    /// takes no message: nothing would carry one across the restart.
    restarting,
    unavailable,
    cancelled,
    conflict,
    capacity,
};

const Feedback = struct {
    child_id: []u8,
    operation_id: []u8,
    fingerprint: [32]u8,
    receipt: worker_runtime.SteeringReceipt = .{},

    fn create(alloc: Allocator, child_id: []const u8, operation_id: []const u8, fingerprint: [32]u8) !*Feedback {
        const item = try alloc.create(Feedback);
        errdefer alloc.destroy(item);
        const child = try alloc.dupe(u8, child_id);
        errdefer alloc.free(child);
        const operation = try alloc.dupe(u8, operation_id);
        item.* = .{ .child_id = child, .operation_id = operation, .fingerprint = fingerprint, .receipt = .{ .operation_id = operation } };
        return item;
    }

    fn deinit(self: *Feedback, alloc: Allocator) void {
        alloc.free(self.child_id);
        alloc.free(self.operation_id);
        alloc.destroy(self);
    }
};

/// What the owner tells its host when one of a child's works ends: the work
/// is finished in the registry, and whether its end owes the parent a
/// report is recorded with it.
pub const WorkEnd = struct {
    child_id: []const u8,
    work_id: []const u8,
    outcome: child_state.Outcome,
    failure: ?types.ModelFailureDiagnostic = null,
    report_owed: bool,
    /// The work's reply, for a work the host can't find by its id: a turn
    /// the user started carries none in the child's log. Borrowed.
    reply: ?[]const u8 = null,
    /// Who started the work and why it was cancelled, or that the user
    /// closed a completed work, for its report.
    end: child_state.EndFacts = .{},
    /// The parent's messages the turn never took, for the host to queue as
    /// the child's next work.
    /// Borrowed for the call.
    leftovers: []const child_state.ActiveWork = &.{},
    /// How many of the parent's messages the turn never took this end
    /// dropped because the user stopped or closed the child, which no stop or
    /// close had counted. The host adds them to what the user's stop or close
    /// dropped, for the work's report or a notice.
    dropped_by_user: usize = 0,
    /// The user closed the child from the agent list while this work was
    /// running or had just returned. The host words the notice of
    /// `dropped_by_user` with it, since a notice names no work and carries no
    /// end facts.
    closed_by_user: bool = false,
    /// With `startFailure`: the registry still held an earlier work for the
    /// child when the work could not begin, so another message to it may be
    /// refused. The report then points the owner to `status`.
    start_held: bool = false,

    /// The name of the error that kept the work from beginning, for one whose
    /// turn never began: its slot could not start, or the child's worker
    /// refused its turn, as it does while fx waits to restart. Its failure
    /// says so (`start_failed_code`), and the finish saves the failure, so a
    /// report posted after a restart names the same cause. Borrows `self`.
    pub fn startFailure(self: *const WorkEnd) ?[]const u8 {
        const failure = if (self.failure) |*value| value.view() else return null;
        const prefix = start_failed_code ++ ": ";
        if (!std.mem.startsWith(u8, failure, prefix)) return null;
        return failure[prefix.len..];
    }

    /// How many of the parent's messages a work that never began carried: 0
    /// for a continuation of a turn that fx's restart or close stopped,
    /// which carries none.
    pub fn startMessages(self: *const WorkEnd) usize {
        return self.end.unrun_messages orelse 1;
    }
};

/// The failure code of a work whose turn never began
/// (`WorkEnd.startFailure`).
pub const start_failed_code = "start_failed";

/// The host's hook for a work's end, called on the child's slot thread with
/// no lock held. It returns true when it has installed the child's next
/// work in the registry, which the same slot then runs. Before it returns
/// true it must call `markNext`, so the slot's stop flags are the next
/// work's from then on.
const EndHook = struct {
    context: *anyopaque,
    end_fn: *const fn (*anyopaque, WorkEnd) bool,
};

/// A running child's current tool call, for status.
const ChildCall = struct {
    child_id: []const u8,
    call: ?live_metrics.Call = null,
    activity: ?live_metrics.Activity = null,
};

pub const Owner = struct {
    alloc: Allocator,
    /// The parent's children, borrowed (D22).
    children: *child_state.V2Children,
    state_store: child_state.Store,
    services: execution.Services,
    authority_resolver: *authority.Resolver,
    approvals: *approval_registry.Registry,
    /// Told when a child's approval request is registered, so its parent hears.
    approval_note: ?struct {
        context: *anyopaque,
        note_fn: *const fn (*anyopaque, []const u8, []const u8, []const u8) bool,
    } = null,
    /// A person answers the parent's prompts, as in the terminal or an ACP
    /// client, so a child's change that only a person may allow can reach one.
    /// The host sets it; `fx ask` leaves it false, and such a change does not run.
    person_at_root: bool = false,
    max_history_turns: usize = 8,
    mutex: std.Io.Mutex = .init,
    /// Signaled under `mutex` when a slot gains or loses a waiter, or its
    /// work finishes.
    waiters_changed: std.Io.Condition = .init,
    /// Counts each change of what `steer` reads of a work that has not begun
    /// its turn: its worker attaches or detaches, the turn begins on that
    /// worker (`WorkerRuntime.turn_begins`), a stop, an end, or the close,
    /// and the host's own changes (`noteStartChange`). A message that waits
    /// for a start reads it before it asks `steer`, then waits for it to move
    /// (`awaitStartChange`), so a change after that read still ends the wait.
    start_changes: std.atomic.Value(u32) = .init(0),
    slots: std.ArrayList(*Slot) = .empty,
    feedback: std.ArrayList(*Feedback) = .empty,
    closed: bool = false,
    /// `/close`, or a switch to another session, closed this owner's tree:
    /// works that end from now on owe no report, since nobody is left to take
    /// one, and a teardown ends them cancelled. A quit leaves it false, so its
    /// reports stay owed.
    tree_closed: bool = false,
    /// Set when fx starts to quit, so a work its quit cancels says so in
    /// its report.
    quitting: std.atomic.Value(bool) = .init(false),
    /// Told each time a work ends, set by the host.
    on_end: ?EndHook = null,

    fn feedbackReplayLocked(self: *Owner, operation_id: []const u8, fingerprint: [32]u8) ?FeedbackResult {
        for (self.feedback.items) |item| {
            if (!std.mem.eql(u8, item.operation_id, operation_id)) continue;
            return if (std.mem.eql(u8, &item.fingerprint, &fingerprint))
                .{ .receipt = item.receipt.state.load(.seq_cst) }
            else
                .conflict;
        }
        return null;
    }

    pub fn feedbackReplay(self: *Owner, operation_id: []const u8, fingerprint: [32]u8) ?FeedbackResult {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.feedbackReplayLocked(operation_id, fingerprint);
    }

    /// How many of `child_id`'s messages its running turn hasn't read yet.
    fn unreadFeedbackLocked(self: *const Owner, child_id: []const u8) usize {
        var count: usize = 0;
        for (self.feedback.items) |item| {
            if (std.mem.eql(u8, item.child_id, child_id) and item.receipt.state.load(.seq_cst) == .queued) count += 1;
        }
        return count;
    }

    /// Drops `child_id`'s settled messages as a new work of it begins. Their
    /// calls already answered, and only a replay of the last work needed
    /// them. Settled entries go only here and at a close, where no worker
    /// still touches their receipts, so a child keeps entries only for its
    /// current work's own messages (`tests/tla/subagent/SteerQueue.tla`
    /// EntriesFromThisWork).
    fn dropSettledFeedbackLocked(self: *Owner, child_id: []const u8) void {
        var index: usize = 0;
        var dropped: usize = 0;
        while (index < self.feedback.items.len) {
            const item = self.feedback.items[index];
            if (std.mem.eql(u8, item.child_id, child_id) and item.receipt.state.load(.seq_cst) != .queued) {
                _ = self.feedback.swapRemove(index);
                item.deinit(self.alloc);
                dropped += 1;
            } else index += 1;
        }
        if (dropped > 0) debug_trace.eventf("subagent", "feedback_settled_dropped", .{}, "child_id={s} count={d}", .{ child_id, dropped });
    }

    /// Forgets every message `child_id` took, once its close is saved.
    /// Nothing of the child runs then, so no worker still holds their
    /// receipts, and a later message to its name starts a new child
    /// (`tests/tla/subagent/SteerQueue.tla` ClosedHoldsNothing).
    pub fn forgetFeedback(self: *Owner, child_id: []const u8) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var index: usize = 0;
        var forgotten: usize = 0;
        while (index < self.feedback.items.len) {
            const item = self.feedback.items[index];
            if (std.mem.eql(u8, item.child_id, child_id)) {
                _ = self.feedback.swapRemove(index);
                item.deinit(self.alloc);
                forgotten += 1;
            } else index += 1;
        }
        if (forgotten > 0) debug_trace.eventf("subagent", "feedback_forgotten", .{}, "child_id={s} count={d}", .{ child_id, forgotten });
    }

    /// The count of start changes, for a waiter to read before it looks at
    /// the start it waits for (`start_changes`).
    pub fn startChanges(self: *const Owner) u32 {
        return self.start_changes.load(.acquire);
    }

    /// Adds one to `start_changes` and wakes every waiter, after a change of
    /// what a waiting message reads.
    pub fn noteStartChange(self: *Owner) void {
        _ = self.start_changes.fetchAdd(1, .release);
        io_mod.getIo().futexWake(u32, &self.start_changes.raw, std.math.maxInt(u32));
    }

    /// Waits until `start_changes` is no longer `seen`, or until `timeout`.
    /// It can end early, so the caller looks at the start and the time again.
    pub fn awaitStartChange(self: *Owner, seen: u32, timeout: std.Io.Timeout) void {
        io_mod.getIo().futexWaitTimeout(u32, &self.start_changes.raw, seen, timeout) catch |err| switch (err) {
            // The caller looks again either way.
            error.Canceled => {},
        };
    }

    /// Sends main's message `text` into child `child_id`'s running work
    /// `work_id`. When the turn takes it, the child's report rule becomes
    /// `rule`, unless that is null; any other answer changes no rule.
    pub fn steer(
        self: *Owner,
        child_id: []const u8,
        work_id: []const u8,
        operation_id: []const u8,
        fingerprint: [32]u8,
        text: []const u8,
        rule: ?reports.Rule,
    ) Allocator.Error!FeedbackResult {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.closed) return .unavailable;
        if (self.feedbackReplayLocked(operation_id, fingerprint)) |replay| return replay;
        var target: ?*Slot = null;
        for (self.slots.items) |slot| {
            if (std.mem.eql(u8, slot.child_id, child_id)) {
                target = slot;
                break;
            }
        }
        const slot = target orelse {
            const observation = self.observe(child_id) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => .unavailable,
            };
            return if (observation.phase == .running or observation.phase == .awaiting_approval) .unavailable else .waiting;
        };
        if (slot.shutdown.load(.seq_cst) or slot.closed_by_user) return .cancelled;
        // A work that has ended takes the message as its next turn, whatever
        // ended it.
        if (slot.completion != .running) return if (slot.completion == .published) .waiting else .unavailable;
        // The parent's or the user's stop has answered, and the stopped turn
        // reads no more messages: one sent now waits for the next turn
        // (`tests/tla/subagent/StopMessage.tla` RefusedOnlyWhenClosing). A
        // quit, the user's close, and any other cancel still refuse it.
        if (slot.stopped_by_parent or slot.stopped_by_user) return .stopping;
        if (slot.cancel.load(.seq_cst)) return .cancelled;
        // The work's worker has not attached, or has not begun the turn, so
        // nothing can take the message yet; it belongs to this work, not the
        // next one. A turn that runs with no worker takes none, as before.
        const attached = slot.work_id orelse return .starting;
        if (!std.mem.eql(u8, attached, work_id)) return .waiting;
        const worker = slot.worker orelse return .waiting;
        if (!worker.isProcessing()) return .starting;
        // The limit is this child's unread messages at one moment. A read
        // one stays only for a replay of its call, so it never counts.
        if (self.unreadFeedbackLocked(child_id) >= max_unread_feedback) return .capacity;
        try self.feedback.ensureUnusedCapacity(self.alloc, 1);
        const item = try Feedback.create(self.alloc, child_id, operation_id, fingerprint);
        var accepted = false;
        defer if (!accepted) item.deinit(self.alloc);
        const prompt = worker_runtime.QueuedPrompt{
            .prompt = try self.alloc.dupe(u8, text),
            .images = &.{},
            .model = &.{},
            .api_key = &.{},
            .permission_mode = .ask,
            .history = &.{},
            .grants = &.{},
            .steering_receipt = &item.receipt,
            .author = .parent,
        };
        defer if (!accepted) {
            item.receipt.state.store(.not_applied, .seq_cst);
            worker_runtime.freeQueuedPrompt(self.alloc, prompt);
        };
        // A turn that stops for fx's restart refuses it under its worker's
        // lock, where Ctrl+G asks (`WorkerRuntime.enqueuePromptLocked`).
        accepted = worker.admitActiveSteering(self.alloc, prompt) catch |err| switch (err) {
            error.ReceiverRestarting => {
                debug_trace.logf("subagent", "event=steer_refused reason=upgrade_restart child_id={s} work_id={s}", .{ child_id, work_id });
                return .restarting;
            },
            else => |other| return other,
        };
        if (!accepted) return .waiting;
        // A request that waits for a follow-up the parent may give takes the
        // parent's message as one, as it takes the user's Enter.
        if (worker.parent_may_continue.swap(false, .seq_cst)) worker.requestRecoveryContinue();
        self.feedback.appendAssumeCapacity(item);
        // The turn's end reads the rule under this lock too (`slotMain`), so
        // it sees the rule of every message the turn took, and a refused
        // message changes no rule (`tests/tla/subagent/SteerQueue.tla`
        // RefusalChangesNothing and AcceptedSetsRule).
        if (rule) |value| if (!self.setRunningReportRule(child_id, value)) {
            debug_trace.logf("subagent", "report rule not set child_id={s} rule={s}: no running work", .{ child_id, @tagName(value) });
        };
        debug_trace.eventf("subagent", "feedback_queued", .{}, "child_id={s} work_id={s} operation={s}", .{ child_id, work_id, operation_id });
        return .{ .receipt = .queued };
    }

    /// Sets child `child_id`'s report rule for a message that it took while
    /// its work runs, into its running turn or to wait for its next one; the
    /// work's end writes the rule (`child_state.Store.setRunningReportRule`).
    /// Returns false when the registry shows no running work, so the caller
    /// keeps the rule for the work the message starts. It takes the
    /// registry's lock, which comes after the owner's, as at a work's end.
    /// The admission that let the message in loaded the registry and found
    /// the child, and a working child is not closed, so the set does not
    /// fail; if it did, it returns false, which the trace says.
    pub fn setRunningReportRule(self: *Owner, child_id: []const u8, rule: reports.Rule) bool {
        var lock = self.state_store.acquireLock();
        defer lock.release();
        return self.state_store.setRunningReportRule(child_id, rule) catch |err| {
            debug_trace.logf("subagent", "report rule not set child_id={s} rule={s} err={t}", .{ child_id, @tagName(rule), err });
            return false;
        };
    }

    /// Each running turn's current tool call, by child id, allocated in
    /// `alloc`. Status reads them before it takes the registry's lock, since
    /// `wait` takes that lock under this owner's mutex.
    pub fn currentCalls(self: *Owner, alloc: Allocator) ![]const ChildCall {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var calls: std.ArrayList(ChildCall) = .empty;
        for (self.slots.items) |slot| {
            if (slot.completion != .running or slot.ended or slot.ending) continue;
            const status = slot.metrics.currentStatus() orelse continue;
            try calls.append(alloc, .{
                .child_id = try alloc.dupe(u8, slot.child_id),
                .call = status.call,
                .activity = status.activity,
            });
        }
        return calls.items;
    }

    /// Records a tool call's start or end in `child_id`'s running turn, for
    /// a turn whose events reach the host instead of the turn, as a hosted
    /// child's do in the interactive app. A null `label` ends `call_id`.
    pub fn noteCall(self: *Owner, child_id: []const u8, call_id: []const u8, label: ?[]const u8, now_ms: i64) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.slots.items) |slot| {
            if (!std.mem.eql(u8, slot.child_id, child_id)) continue;
            if (slot.completion != .running or slot.ended or slot.ending) return;
            if (label) |text| slot.metrics.callStarted(call_id, text, now_ms) else slot.metrics.callEnded(call_id);
            return;
        }
    }

    /// Records the latest turn phase in `child_id`'s running turn, for a turn
    /// whose events reach the host instead of the turn.
    pub fn notePhase(self: *Owner, child_id: []const u8, step_id: u64, phase: types.TurnPhase, now_ms: i64) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.slots.items) |slot| {
            if (!std.mem.eql(u8, slot.child_id, child_id)) continue;
            if (slot.completion != .running or slot.ended or slot.ending) return;
            slot.metrics.notePhase(step_id, phase, now_ms);
            return;
        }
    }

    /// A child whose running turn waits for the user, and what for.
    pub const UserWaiting = struct {
        child_id: []const u8,
        wait: worker_runtime.WorkerRuntime.UserWait,
    };

    /// The children whose running turns wait for the user now, in `alloc`,
    /// which should be an arena. It reads each worker's wait with no worker
    /// lock but takes the owner's, so call it with no state-store lock held:
    /// an approval commit takes the owner's lock first (`submitWorkerApproval`).
    pub fn userWaits(self: *Owner, alloc: Allocator) Allocator.Error![]const UserWaiting {
        var waits: std.ArrayList(UserWaiting) = .empty;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.slots.items) |slot| {
            const worker = slot.worker orelse continue;
            const waiting_for = worker.userWait() orelse continue;
            try waits.append(alloc, .{ .child_id = try alloc.dupe(u8, slot.child_id), .wait = waiting_for });
        }
        return waits.items;
    }

    /// Starts child `child_id`'s slot. `unstarted` is how many of the parent's
    /// messages its work carries that no turn has begun on: the one message of
    /// the call that made it where the app hosts the turn (`hostsTurns`), or the
    /// waiting ones a next work takes.
    pub fn start(self: *Owner, child_id: []const u8, unstarted: usize) StartError!void {
        return self.startSlot(child_id, unstarted, false);
    }

    /// Starts child `child_id`'s slot in continue mode for a work that resumes
    /// its yielded turn with no unstarted parent message.
    pub fn startContinue(self: *Owner, child_id: []const u8) StartError!void {
        return self.startSlot(child_id, 0, true);
    }

    fn startSlot(
        self: *Owner,
        child_id: []const u8,
        unstarted: usize,
        continues_yielded: bool,
    ) StartError!void {
        // A single-threaded build, such as the WebAssembly terminal, has no
        // slot threads, and its subagent tool is off, so no child is started.
        if (comptime builtin.single_threaded) return error.ThreadSpawnFailed;
        start_attempt: while (true) {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            self.reapCompletedLocked();
            if (self.closed) return error.OwnerClosed;
            for (self.slots.items) |slot| {
                if (!std.mem.eql(u8, slot.child_id, child_id)) continue;
                if (slot.completion == .running and slot.ending) {
                    self.waiters_changed.waitUncancelable(io_mod.getIo(), &self.mutex);
                    continue :start_attempt;
                }
                if (slot.completion == .running) return;
                std.debug.assert(slot.waiters != 0);
                self.waiters_changed.waitUncancelable(io_mod.getIo(), &self.mutex);
                continue :start_attempt;
            }
            self.dropSettledFeedbackLocked(child_id);
            const slot = try self.alloc.create(Slot);
            errdefer self.alloc.destroy(slot);
            slot.* = .{
                .owner = self,
                .child_id = try self.alloc.dupe(u8, child_id),
                .unstarted = unstarted,
                .continues_yielded = continues_yielded,
            };
            errdefer self.alloc.free(slot.child_id);
            try self.slots.append(self.alloc, slot);
            errdefer _ = self.slots.pop();
            if (start_test_controls.spawnFails()) return error.ThreadSpawnFailed;
            slot.thread = std.Thread.spawn(.{}, slotMain, .{slot}) catch
                return error.ThreadSpawnFailed;
            return;
        }
    }

    /// The host chose a next work for the child's slot, which goes on to run
    /// it: the ended work's stop is spent and its settled messages go, so a
    /// stop or close from here on is for the next work, which the slot then
    /// starts already stopped. The host calls it while it holds its
    /// admission lock, as it calls `markEnding`, so the choice and what a
    /// stop or close sees of it are in one order. The slot resets the live
    /// metrics itself as it goes on, which keeps this method off them: the
    /// term WebAssembly surface reaches the host's hook but never runs a
    /// slot, and 64-bit atomics do not compile there. `messages` is how many
    /// of the parent's messages the chosen work carries.
    pub fn markNext(self: *Owner, child_id: []const u8, messages: usize) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.slots.items) |slot| {
            if (!std.mem.eql(u8, slot.child_id, child_id) or slot.completion != .running) continue;
            self.dropSettledFeedbackLocked(slot.child_id);
            slot.cancel.store(false, .seq_cst);
            slot.durable_cancel.store(false, .seq_cst);
            slot.work_turn +|= 1;
            slot.prompt_turn = .not_queued;
            slot.stopped_by_parent = false;
            slot.stopped_by_user = false;
            slot.closed_by_user = false;
            slot.continues_yielded = false;
            slot.ended = false;
            slot.unstarted = messages;
            slot.turn_begun = false;
        }
    }

    /// Whether a work this owner started has not begun its turn and its end
    /// is not saved yet: from the host's choice of the work until the
    /// child's worker takes the turn, or until the end of a start that
    /// failed is saved, as when the worker refuses another agent's message
    /// while fx waits to restart for an upgrade. An upgrade's restart waits
    /// for it, so the start reaches the worker and a refusal or failure
    /// reaches the parent with its cause, not as the quit's
    /// (`tests/tla/recovery/RestartWait.tla` NoStartLostAtExit).
    pub fn startInFlight(self: *Owner) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.slots.items) |slot| {
            if (slot.completion == .running and !slot.ended and !slot.turn_begun) return true;
        }
        return false;
    }

    /// The host has no next work for the child's slot, which is about to
    /// finish its last one.
    pub fn markEnding(self: *Owner, child_id: []const u8) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.slots.items) |slot| {
            if (std.mem.eql(u8, slot.child_id, child_id) and slot.completion == .running) slot.ending = true;
        }
    }

    /// Marks this owner's tree closed by `/close` or by a switch to another
    /// session: every work that ends after this owes no report. Call before
    /// the tree's turns are cancelled or the owner is torn down.
    pub fn closeTree(self: *Owner) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.tree_closed = true;
    }

    /// Whether `closeTree` closed this owner's tree: a work that ends after
    /// that owes no report.
    pub fn treeClosed(self: *Owner) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.tree_closed;
    }

    /// Whether this owner's turns run on each child's own agent (the
    /// interactive app binds them, `execution.Services.bind`). There a turn
    /// begins only when the app starts it, so a work's unread count stays
    /// until then (`hostedTurnBegins`).
    pub fn hostsTurns(self: *const Owner) bool {
        return self.services.bind_fn != null;
    }

    /// How a turn its parent didn't start ended: whether it owes the parent
    /// a report, and what that report says of it.
    pub const TurnWorkEnd = struct { report_owed: bool, end: child_state.EndFacts };

    /// Who stopped a turn its parent didn't start.
    pub const StoppedBy = enum { none, parent, user };

    /// Finishes a work its parent didn't start (`tool_host.Runtime.beginTurnWork`):
    /// the user's turn on the child's own screen, or one its own child's
    /// report woke. Whether it owes the parent a report follows the child's
    /// rule for that starter, and the parent's own stop owes none.
    pub fn finishTurnWork(
        self: *Owner,
        child_id: []const u8,
        work_id: []const u8,
        outcome: child_state.Outcome,
        started_by: reports.StartedBy,
        stopped_by: StoppedBy,
        failure: ?types.ModelFailureDiagnostic,
        recovered_from_retry: bool,
    ) TurnWorkEnd {
        // Only the user, the parent, or fx's quit cancels a turn the user
        // started, so one with no stop recorded is the user's.
        const cause: ?child_state.Cause = if (stopped_by == .parent) null else self.cancelCause(outcome, stopped_by == .user) orelse
            if (outcome == .cancelled and started_by == .user) .user_stop else null;
        const end: child_state.EndFacts = .{
            .started_by = started_by,
            .cause = cause,
            .recovered_from_retry = outcome == .completed and recovered_from_retry,
        };
        const recorded_failure = if (outcome == .failed) failure else null;
        return .{ .report_owed = self.finish(child_id, work_id, outcome, recorded_failure, stopped_by == .parent, end).report_owed, .end = end };
    }

    /// A work no slot began, ended. `work_id` is owned by the caller, who
    /// frees it with `deinit`.
    pub const UnstartedEnd = struct {
        work_id: []u8,
        report_owed: bool,
        end: child_state.EndFacts,

        pub fn deinit(self: UnstartedEnd, alloc: Allocator) void {
            alloc.free(self.work_id);
        }
    };

    /// Ends the active work of `child_id`, which no slot began because its
    /// start failed with `err`. The work is failed, naming the start, and the
    /// child is idle again, so its next message starts a work as any idle
    /// child's does; without this the registry keeps the work running with no
    /// slot, and every message to the child meets `state_unavailable`.
    /// `owes_report` says whether its end may owe the parent a report: a
    /// work whose own call fails with the cause owes none, while a message
    /// the parent was told was queued owes one under the child's rule, and
    /// that report counts the work's `messages`, after a restart too.
    /// `expected_work_id`, when given, must be the active work. Null when
    /// the work could not be ended, and the trace names the stage and the
    /// work. At `state_load`, `work_id`, `state_finish` and `state_save` the
    /// registry could not be read or nothing was written, so the child stays
    /// marked running: it refuses messages until fx restarts
    /// (`recoverInterrupted`), and a close of it cannot be saved either, as a
    /// close is written only for an idle child. At `child_missing`,
    /// `no_active_work` and `other_active_work` there is no such work to end:
    /// the child is gone, has no active work, or runs another one. The
    /// host's two callers hold its admission lock from the save of the work
    /// to this call, so for them a null is one of the first four.
    pub fn endUnstarted(
        self: *Owner,
        child_id: []const u8,
        expected_work_id: ?[]const u8,
        err: anyerror,
        owes_report: bool,
        messages: usize,
    ) ?UnstartedEnd {
        var lock = self.state_store.acquireLock();
        defer lock.release();
        var registry = self.state_store.load(self.alloc) catch |load_err| {
            unstartedFailure(child_id, expected_work_id, "state_load", load_err);
            return null;
        };
        defer registry.deinit(self.alloc);
        const child = registry.findById(child_id) orelse {
            unstartedFailure(child_id, expected_work_id, "child_missing", error.ChildUnavailable);
            return null;
        };
        const active = child.active orelse {
            unstartedFailure(child_id, expected_work_id, "no_active_work", error.StaleWork);
            return null;
        };
        if (expected_work_id) |expected| if (!std.mem.eql(u8, expected, active.id)) {
            unstartedFailure(child_id, expected_work_id, "other_active_work", error.StaleWork);
            return null;
        };
        const work_id = self.alloc.dupe(u8, active.id) catch |alloc_err| {
            unstartedFailure(child_id, expected_work_id orelse active.id, "work_id", alloc_err);
            return null;
        };
        const owed = owes_report and !self.tree_closed and reports.reportable(child.report_rule, active.started_by, .failed, false);
        const end: child_state.EndFacts = if (owed) .{ .started_by = active.started_by, .unrun_messages = messages } else .{};
        registry.finishWithReport(self.alloc, child_id, work_id, .failed, execution.failureDiagnosticValue(start_failed_code, @errorName(err)), owed, end) catch |finish_err| {
            unstartedFailure(child_id, work_id, "state_finish", finish_err);
            self.alloc.free(work_id);
            return null;
        };
        self.state_store.save(self.alloc, registry) catch |save_err| {
            unstartedFailure(child_id, work_id, "state_save", save_err);
            self.alloc.free(work_id);
            return null;
        };
        return .{ .work_id = work_id, .report_owed = owed, .end = end };
    }

    /// The user stopped the child's running turn on its screen, which its
    /// report names as the cause.
    pub fn noteUserStop(self: *Owner, child_id: []const u8) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.slots.items) |slot| {
            if (!std.mem.eql(u8, slot.child_id, child_id)) continue;
            if (slot.completion == .running) {
                slot.stopped_by_user = true;
                self.noteStartChange();
            }
            return;
        }
    }

    /// fx is quitting: the works its quit cancels say so in their reports.
    pub fn noteQuitting(self: *Owner) void {
        self.quitting.store(true, .seq_cst);
    }

    /// Why a work that ended with `outcome` was cancelled, when fx knows.
    /// The user's stop wins over a quit that came after it.
    fn cancelCause(self: *const Owner, outcome: child_state.Outcome, stopped_by_user: bool) ?child_state.Cause {
        if (outcome != .cancelled) return null;
        if (stopped_by_user) return .user_stop;
        if (self.quitting.load(.seq_cst)) return .fx_quit;
        return null;
    }

    /// The user closed the child from the agent list: ends its running turn
    /// as the user's own stop does, and its report says the user closed it.
    /// False when nothing runs. The kept and unread messages the turn's end
    /// drops are counted at the slot's end (`WorkEnd.dropped_by_user`), not here.
    pub fn closeByUser(self: *Owner, child_id: []const u8) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.slots.items) |slot| {
            if (!std.mem.eql(u8, slot.child_id, child_id)) continue;
            if (slot.completion != .running) return false;
            // The work ended and the slot has not gone on: no work to end.
            if (slot.ended) return false;
            slot.stopped_by_user = true;
            slot.closed_by_user = true;
            slot.cancel.store(true, .seq_cst);
            stopTurn(slot, .cancel, true);
            return true;
        }
        return false;
    }

    /// The parent's `stop`: ends the child's running turn, which owes no
    /// report, since the stop call answers it. Returns how many of the parent's
    /// messages the stop drops, or null when nothing runs
    /// (`tests/tla/subagent/StopMessage.tla` NoSilentLoss): the unread ones the
    /// stop drops from the worker, and the ones the slot holds that no stop
    /// counted, which are the work the host chose or started that no turn has
    /// begun on, and the messages the ended turn never took, which the slot
    /// keeps for the host to queue, and the ones lost before it kept them. The
    /// stop sets the slot's cancel, so the work the host chose starts stopped
    /// and its messages never run. They are all counted in the section that
    /// sets `stopped_by_parent`: the slot's end drops the kept messages once the
    /// flag is set and zeroes the count of a work that ends before it attaches,
    /// and its turn's begin zeroes that count too (the attach of a plain turn,
    /// `hostedTurnBegins` for a hosted one), so each runs before the whole stop
    /// or after it.
    pub fn stop(self: *Owner, child_id: []const u8) ?usize {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.slots.items) |slot| {
            if (!std.mem.eql(u8, slot.child_id, child_id)) continue;
            if (slot.completion != .running) return null;
            // The work ended and the slot has not gone on: no work to stop.
            // Whatever waited for it is the host's to drop (`takeDropped`).
            if (slot.ended) return null;
            // A second stop of a turn still ending finds the first stop's
            // unread messages dropped, so it counts none of them here.
            slot.stopped_by_parent = true;
            slot.cancel.store(true, .seq_cst);
            stopTurn(slot, .cancel, true);
            // Dropped and counted after the cancel, in the worker's one hold of
            // its lock, so no step of the turn reads one of them any more
            // (`StopMessage.tla` CountedNeverRead), and a user's stop that comes
            // later finds none left to count (`dropAgentMessages`).
            const unread: usize = if (slot.worker) |worker| worker.dropParentSteering(self.alloc) else 0;
            const held = slot.unstarted + takeKeptLocked(slot);
            slot.unstarted = 0;
            return unread + held;
        }
        return null;
    }

    /// How many of the parent's messages a stop or close of `child_id` drops
    /// when the work had ended, so `stop` or `closeByUser` set no flag and
    /// counted nothing: the messages the ended turn never took, which the slot
    /// keeps until the host's end hook queues them, and the ones lost before it
    /// kept them (`tests/tla/subagent/StopMessage.tla` NoSilentLoss). The end
    /// sets no cancel and nothing else drops them before that hook, which needs
    /// the host's admission lock. Call with that lock held, as the stop or close
    /// does, so the hook's question comes before or after it.
    pub fn takeDropped(self: *Owner, child_id: []const u8) usize {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.slots.items) |slot| {
            if (!std.mem.eql(u8, slot.child_id, child_id) or slot.completion != .running) continue;
            return takeKeptLocked(slot);
        }
        return 0;
    }

    /// The host's end hook asks, before it queues the parent's messages the
    /// ended turn never took, whether it may. It may not once the parent's stop
    /// or close counted them (`stop`, `takeDropped`). When it may, the host
    /// holds them from now as waiting messages, which a stop counts there, and
    /// the slot counts them no more. Call with the host's admission lock held,
    /// as a stop or close of the child does.
    pub fn handOverLeftovers(self: *Owner, child_id: []const u8) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.slots.items) |slot| {
            if (!std.mem.eql(u8, slot.child_id, child_id) or slot.completion != .running) continue;
            if (slot.kept_dropped) return false;
            slot.leftovers_counted = slot.leftovers.items.len;
            return true;
        }
        return true;
    }

    /// The host's end hook takes, under its admission lock, how many of the
    /// parent's messages the ended turn never took were lost for memory before
    /// the slot could keep them. A stop or close that counted the kept messages
    /// took the count first (`takeKeptLocked`).
    pub fn takeLostLeftovers(self: *Owner, child_id: []const u8) usize {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.slots.items) |slot| {
            if (!std.mem.eql(u8, slot.child_id, child_id) or slot.completion != .running) continue;
            const lost = slot.leftovers_lost;
            slot.leftovers_lost = 0;
            return lost;
        }
        return 0;
    }

    /// Ends the running turn of each child that waits on an approval, as a
    /// quit ends every turn: its work ends interrupted and owes its report,
    /// and the wait ends. The other children keep running. Returns how many
    /// turns it ended. A host whose approvals reach no one calls it, so a
    /// turn that waits for one does not wait for ever.
    pub fn interruptApprovalWaits(self: *Owner) usize {
        var waiting: std.ArrayList([]u8) = .empty;
        defer {
            for (waiting.items) |child_id| self.alloc.free(child_id);
            waiting.deinit(self.alloc);
        }
        {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            for (self.slots.items) |slot| {
                if (slot.completion != .running) continue;
                // The worker's own flag, read under its lock: the registry's phase is saved only
                // after the request is registered, so a turn still registering would read as running.
                const worker = slot.worker orelse continue;
                if (!worker.permissionWaiting()) continue;
                const child_id = self.alloc.dupe(u8, slot.child_id) catch continue;
                waiting.append(self.alloc, child_id) catch {
                    self.alloc.free(child_id);
                    continue;
                };
            }
        }
        for (waiting.items) |child_id| self.stopAndJoin(child_id, .interrupted);
        return waiting.items.len;
    }

    /// Ends the running turn of `child_id` and joins its slot: the wait of
    /// an approval ends too. `.cancelled` keeps an explicit cancellation as
    /// one, and `.interrupted` ends the work as a quit would.
    fn stopAndJoin(self: *Owner, child_id: []const u8, end: enum { cancelled, interrupted }) void {
        const slot = blk: {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            for (self.slots.items) |candidate| {
                if (!std.mem.eql(u8, candidate.child_id, child_id)) continue;
                if (candidate.completion == .running) {
                    candidate.cancel.store(true, .seq_cst);
                    if (end == .interrupted) candidate.shutdown.store(true, .seq_cst);
                    // Stop approval waits without changing explicit cancellation to interruption.
                    stopTurn(candidate, .shutdown, end == .cancelled);
                }
                candidate.waiters += 1;
                self.waiters_changed.broadcast(io_mod.getIo());
                break :blk candidate;
            }
            return;
        };
        debug_trace.eventf("subagent", "steering_child_join_started", .{}, "child_id={s}", .{child_id});
        if (slot.thread) |thread| {
            thread.join();
        }
        self.mutex.lockUncancelable(io_mod.getIo());
        slot.thread = null;
        slot.waiters -= 1;
        self.waiters_changed.broadcast(io_mod.getIo());
        const unpublished = slot.completion == .unpublished;
        const reaped = self.takeCompletedSlotLocked(slot);
        self.mutex.unlock(io_mod.getIo());
        if (reaped) destroySlot(self, slot);
        if (unpublished) debugFailure(child_id, "cancel_join", error.StateUnavailable);
        debug_trace.eventf("subagent", "steering_child_join_finished", .{}, "child_id={s}", .{child_id});
    }

    pub fn recoverInterrupted(self: *Owner) !void {
        var observed = try self.state_store.load(self.alloc);
        defer observed.deinit(self.alloc);
        if (observed.children.len == 0) return;

        var lock = self.state_store.acquireLock();
        defer lock.release();
        var registry = try self.state_store.load(self.alloc);
        defer registry.deinit(self.alloc);
        const generation = registry.generation;
        registry.interruptActive(self.alloc);
        if (registry.generation != generation) try self.state_store.save(self.alloc, registry);
    }

    pub fn deinit(self: *Owner) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        self.closed = true;
        self.noteStartChange();
        for (self.slots.items) |slot| {
            slot.shutdown.store(true, .seq_cst);
            slot.cancel.store(true, .seq_cst);
            stopTurn(slot, .shutdown, false);
        }
        self.mutex.unlock(io_mod.getIo());

        // A slot's thread ends its work in the host's end hook, which walks
        // every slot in `self.slots`, so each slot stays listed and alive
        // until all the threads have ended. Freeing one slot as soon as its
        // own thread has been joined would leave it listed for the others.
        for (self.slots.items) |slot| {
            joinSlot(self, slot);
        }
        for (self.slots.items) |slot| {
            destroySlot(self, slot);
        }
        self.slots.deinit(self.alloc);
        for (self.feedback.items) |item| item.deinit(self.alloc);
        self.feedback.deinit(self.alloc);
        self.* = undefined;
    }

    fn takeCompletedSlotLocked(self: *Owner, slot: *Slot) bool {
        for (self.slots.items, 0..) |candidate, candidate_index| {
            if (candidate == slot and candidate.completion != .running and candidate.waiters == 0) {
                _ = self.slots.swapRemove(candidate_index);
                return true;
            }
        }
        return false;
    }

    fn takeCompletedBatchLocked(self: *Owner, out: []*Slot) usize {
        var index = self.slots.items.len;
        var count: usize = 0;
        while (index > 0 and count < out.len) {
            index -= 1;
            const slot = self.slots.items[index];
            if (slot.completion != .running and slot.waiters == 0) {
                out[count] = self.slots.swapRemove(index);
                count += 1;
            }
        }
        return count;
    }

    /// Requires `self.mutex` held on entry; temporarily releases and reacquires it whenever `count > 0`, so callers must re-check `self.closed` on return.
    noinline fn reapCompletedLocked(self: *Owner) void {
        while (!self.closed) {
            var batch: [32]*Slot = undefined;
            const count = self.takeCompletedBatchLocked(&batch);
            if (count == 0) break;
            self.mutex.unlock(io_mod.getIo());
            for (batch[0..count]) |slot| {
                debug_trace.eventf("subagent", "slot_reaped", .{}, "child_id={s}", .{slot.child_id});
                destroySlot(self, slot);
            }
            self.mutex.lockUncancelable(io_mod.getIo());
        }
    }

    fn observe(self: *Owner, child_id: []const u8) WaitError!Observation {
        var lock = self.state_store.acquireLock();
        defer lock.release();
        var registry = self.state_store.load(self.alloc) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.StateUnavailable,
        };
        defer registry.deinit(self.alloc);
        const child = registry.findById(child_id) orelse return error.ChildUnavailable;
        return .{ .phase = child.phase, .outcome = child.last_outcome, .failure = child.last_failure };
    }

    fn phaseTransition(
        raw: *anyopaque,
        child_id: []const u8,
        work_id: []const u8,
        phase: child_state.Phase,
    ) !void {
        const self: *Owner = @ptrCast(@alignCast(raw));
        var lock = self.state_store.acquireLock();
        defer lock.release();
        var registry = try self.state_store.load(self.alloc);
        defer registry.deinit(self.alloc);
        const child = registry.findById(child_id) orelse return error.ChildUnavailable;
        const active = child.active orelse return error.StaleWork;
        if (!std.mem.eql(u8, active.id, work_id)) return error.StaleWork;
        if (child.phase == phase) return;
        child.phase = phase;
        registry.generation +|= 1;
        try self.state_store.save(self.alloc, registry);
    }

    const Finished = struct { observation: ?Observation, report_owed: bool };

    /// Finishes the work in the registry, recording whether its end owes
    /// the parent a report under the child's report rule and who started
    /// it, unless the parent stopped it or the tree closed, and for one
    /// that does, `end`.
    fn finish(
        self: *Owner,
        child_id: []const u8,
        work_id: []const u8,
        outcome: child_state.Outcome,
        failure: ?types.ModelFailureDiagnostic,
        stopped_by_parent: bool,
        end: child_state.EndFacts,
    ) Finished {
        var lock = self.state_store.acquireLock();
        defer lock.release();
        var registry = self.state_store.load(self.alloc) catch |err| {
            debugFailure(child_id, "state_load", err);
            return .{ .observation = null, .report_owed = false };
        };
        defer registry.deinit(self.alloc);
        const rule = if (registry.findById(child_id)) |child| child.report_rule else .final;
        const owed = !self.tree_closed and reports.reportable(rule, end.started_by, outcome, stopped_by_parent);
        registry.finishWithReport(self.alloc, child_id, work_id, outcome, failure, owed, end) catch |err| {
            debugFailure(child_id, "state_finish", err);
            return .{ .observation = null, .report_owed = false };
        };
        self.state_store.save(self.alloc, registry) catch |err| {
            debugFailure(child_id, "state_save", err);
            return .{ .observation = null, .report_owed = false };
        };
        const child = registry.findById(child_id) orelse return .{ .observation = null, .report_owed = owed };
        return .{ .observation = .{ .phase = child.phase, .outcome = child.last_outcome, .failure = child.last_failure }, .report_owed = owed };
    }
};

/// Joins the slot's thread, once.
fn joinSlot(owner: *Owner, slot: *Slot) void {
    const thread = slot.thread orelse return;
    const known = input_loop_guard.beginKnownWait(.subagent_slots_join, &.{.thread_join});
    input_loop_guard.noteBlockingWork(.thread_join);
    thread.join();
    known.end();
    owner.mutex.lockUncancelable(io_mod.getIo());
    slot.thread = null;
    owner.mutex.unlock(io_mod.getIo());
}

/// Frees the slot. The caller has taken it out of `owner.slots`, or no slot
/// thread runs any more.
fn destroySlot(owner: *Owner, slot: *Slot) void {
    joinSlot(owner, slot);
    owner.mutex.lockUncancelable(io_mod.getIo());
    while (slot.waiters != 0) owner.waiters_changed.waitUncancelable(io_mod.getIo(), &owner.mutex);
    owner.mutex.unlock(io_mod.getIo());
    std.debug.assert(slot.route_refs.load(.seq_cst) == 0);
    freeLeftovers(owner.alloc, slot);
    owner.alloc.free(slot.child_id);
    owner.alloc.destroy(slot);
}

/// An allocator that notes each block of a slot's size that is freed through
/// it, so a test can tell whether the owner still lists a slot it freed.
const SlotFreeWatch = struct {
    backing: Allocator,
    mutex: std.Io.Mutex = .init,
    freed: [4]usize = @splat(0),
    freed_count: usize = 0,
    /// Set when the first slot is freed.
    first_freed: std.Io.Event = .unset,

    fn allocator(self: *SlotFreeWatch) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(raw: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *SlotFreeWatch = @ptrCast(@alignCast(raw));
        return self.backing.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *SlotFreeWatch = @ptrCast(@alignCast(raw));
        return self.backing.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *SlotFreeWatch = @ptrCast(@alignCast(raw));
        return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *SlotFreeWatch = @ptrCast(@alignCast(raw));
        if (memory.len == @sizeOf(Slot)) {
            self.mutex.lockUncancelable(io_mod.getIo());
            if (self.freed_count < self.freed.len) {
                self.freed[self.freed_count] = @intFromPtr(memory.ptr);
                self.freed_count += 1;
            }
            self.mutex.unlock(io_mod.getIo());
            self.first_freed.set(io_mod.getIo());
        }
        self.backing.rawFree(memory, alignment, ret_addr);
    }

    fn wasFreed(self: *SlotFreeWatch, slot: *const Slot) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.freed[0..self.freed_count]) |address| {
            if (address == @intFromPtr(slot)) return true;
        }
        return false;
    }
};

/// How long a test here waits for the owner or a fixture to reach a state.
const test_wait_limit: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } };

/// `err`, for a test wait whose signal never came within `test_wait_limit`,
/// after it says which state the wait looked for.
fn waitRanOut(comptime err: anytype, state: []const u8) @TypeOf(err) {
    std.debug.print("{s}: no signal said that {s} within test_wait_limit\n", .{ @errorName(err), state });
    return err;
}

/// Waits until `slot`'s work is cancelled, on the owner's count of start
/// changes, which every stop moves once it has set `cancel` (`stopTurn`).
/// The count moves before the stop asks the worker to stop, so this says
/// only that `cancel` is set; a test that needs the worker to know waits for
/// that (`waitForStopRequest`).
fn waitForCancel(slot: *Slot) !void {
    const owner = slot.owner;
    const io = io_mod.getIo();
    const deadline = test_wait_limit.toDeadline(io);
    while (true) {
        const seen = owner.startChanges();
        if (slot.cancel.load(.seq_cst)) return;
        if (deadline.deadline.durationFromNow(io).raw.nanoseconds <= 0) return waitRanOut(error.CancelNeverSignalled, "the slot's work was cancelled");
        owner.awaitStartChange(seen, deadline);
    }
}

/// Waits until `child_id`'s slot has no running work, on `Owner.waiters_changed`.
fn waitForSlotEnd(owner: *Owner, child_id: []const u8) !void {
    const io = io_mod.getIo();
    const deadline = test_wait_limit.toDeadline(io);
    owner.mutex.lockUncancelable(io);
    defer owner.mutex.unlock(io);
    while (true) {
        const active = for (owner.slots.items) |slot| {
            if (std.mem.eql(u8, slot.child_id, child_id)) break slot;
        } else return;
        switch (active.completion) {
            .published => return,
            .unpublished => return error.StateUnavailable,
            .running => {},
        }
        owner.waiters_changed.waitTimeout(io, &owner.mutex, deadline) catch return waitRanOut(error.SlotNeverEnded, "the slot finished its work");
    }
}

/// Slot threads that end their work once the owner cancels it, as `slotMain`
/// ends a work that has no next one: the host's end hook walks the owner's
/// slots (`Owner.markEnding`). The last thread first waits for the owner to
/// free the first slot, so its work ends while that slot is being destroyed.
const TeardownTest = struct {
    watch: *SlotFreeWatch,
    checks: std.atomic.Value(usize) = .init(0),
    listed_freed: std.atomic.Value(usize) = .init(0),
    missed_cancel: std.atomic.Value(bool) = .init(false),

    fn slotMain(self: *TeardownTest, slot: *Slot, last: bool) void {
        const owner = slot.owner;
        // A cancel that no signal reports runs this wait to its limit, and
        // the work then ends anyway, so the test fails instead of hanging.
        waitForCancel(slot) catch self.missed_cancel.store(true, .seq_cst);
        if (last) self.countListedFreed(owner);
        owner.markEnding(slot.child_id);
        owner.mutex.lockUncancelable(io_mod.getIo());
        slot.completion = .unpublished;
        owner.waiters_changed.broadcast(io_mod.getIo());
        owner.noteStartChange();
        owner.mutex.unlock(io_mod.getIo());
    }

    /// An owner that frees its slots only once no slot thread runs never
    /// sets the event, so the wait ends at its limit.
    fn countListedFreed(self: *TeardownTest, owner: *Owner) void {
        self.watch.first_freed.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(50) } }) catch {};
        owner.mutex.lockUncancelable(io_mod.getIo());
        defer owner.mutex.unlock(io_mod.getIo());
        for (owner.slots.items) |slot| {
            if (self.watch.wasFreed(slot)) _ = self.listed_freed.fetchAdd(1, .seq_cst);
        }
        _ = self.checks.fetchAdd(1, .seq_cst);
    }
};

test "closing the owner frees no slot that another slot's thread can still reach" {
    // The first call builds the process's Io, which two threads must not race to do.
    _ = io_mod.getIo();
    var watch = SlotFreeWatch{ .backing = std.testing.allocator };
    const alloc = watch.allocator();
    var owner = Owner{ .alloc = alloc, .children = undefined, .state_store = undefined, .services = undefined, .authority_resolver = undefined, .approvals = undefined };
    var fixture = TeardownTest{ .watch = &watch };
    var closed = false;
    defer if (!closed) owner.deinit();
    for ([_][]const u8{ "child-1", "child-2" }, 0..) |name, index| {
        const slot = try alloc.create(Slot);
        slot.* = .{ .owner = &owner, .child_id = try alloc.dupe(u8, name) };
        try owner.slots.append(alloc, slot);
        slot.thread = try std.Thread.spawn(.{}, TeardownTest.slotMain, .{ &fixture, slot, index == 1 });
    }

    // The owner cancels both works, joins and frees the first slot, and the
    // second work ends while it does.
    closed = true;
    owner.deinit();
    try std.testing.expect(!fixture.missed_cancel.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), fixture.checks.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), fixture.listed_freed.load(.seq_cst));
}

test "a cancelled work's cause is the user's stop, else fx's quit, else unknown" {
    var owner = Owner{ .alloc = std.testing.allocator, .children = undefined, .state_store = undefined, .services = undefined, .authority_resolver = undefined, .approvals = undefined };
    const none: ?child_state.Cause = null;
    try std.testing.expectEqual(none, owner.cancelCause(.cancelled, false));
    try std.testing.expectEqual(@as(?child_state.Cause, .user_stop), owner.cancelCause(.cancelled, true));
    try std.testing.expectEqual(none, owner.cancelCause(.completed, true));
    owner.noteQuitting();
    try std.testing.expectEqual(@as(?child_state.Cause, .fx_quit), owner.cancelCause(.cancelled, false));
    // The user's stop came first.
    try std.testing.expectEqual(@as(?child_state.Cause, .user_stop), owner.cancelCause(.cancelled, true));
    // A crash or a lost child is its own outcome.
    try std.testing.expectEqual(none, owner.cancelCause(.interrupted, false));
}

test "a stop or cancel of a child's work keeps its cancel in the child's log, and a shutdown does not (D108)" {
    const alloc = std.testing.allocator;
    var owner = Owner{ .alloc = alloc, .children = undefined, .state_store = undefined, .services = undefined, .authority_resolver = undefined, .approvals = undefined };
    defer owner.deinit();
    for ([_]bool{ false, true }) |hosted| {
        var cancelled = worker_runtime.WorkerRuntime{};
        defer cancelled.deinit(alloc);
        var child_id = "child".*;
        // A hosted work's stop reaches its own named turn, which runs.
        var slot: Slot = .{ .owner = &owner, .child_id = &child_id, .worker = &cancelled, .work_id = "work", .hosted = hosted, .prompt_turn = .{ .id = 9 } };
        if (hosted) try std.testing.expect(cancelled.beginDirectProcessing(9));
        stopTurn(&slot, .cancel, true);
        // A hosted turn's session keeps the cancel by its worker's record, a
        // plain run's by the slot's own (`agent_adapter.watchChildCancel`).
        try std.testing.expect(slot.durable_cancel.load(.seq_cst));
        try std.testing.expectEqual(hosted, cancelled.turn_marks.requested(9));
        try std.testing.expectEqual(!hosted, slot.turn_marks.requested(slot.work_turn));
        try std.testing.expect(cancelled.isTurnCancelRequested());

        var shut = worker_runtime.WorkerRuntime{};
        defer shut.deinit(alloc);
        slot.worker = &shut;
        if (hosted) try std.testing.expect(shut.beginDirectProcessing(9));
        stopTurn(&slot, .shutdown, false);
        try std.testing.expect(!shut.turn_marks.requested(9));
        try std.testing.expect(shut.isCancelRequested());
    }
}

test "a stop of a child's work that lands before its turn begins is kept for that turn, until the next work (D108)" {
    const alloc = std.testing.allocator;
    var worker = worker_runtime.WorkerRuntime{};
    defer worker.deinit(alloc);
    var owner = Owner{ .alloc = alloc, .children = undefined, .state_store = undefined, .services = undefined, .authority_resolver = undefined, .approvals = undefined };
    defer owner.deinit();
    const slot = try alloc.create(Slot);
    slot.* = .{ .owner = &owner, .child_id = try alloc.dupe(u8, "child"), .worker = &worker, .work_id = "work" };
    try owner.slots.append(alloc, slot);

    // The worker attached, and the parent's stop came before the turn began.
    try std.testing.expect(owner.stop("child") != null);
    try std.testing.expect(worker.beginDirectProcessing(1));
    // The worker asks for no mark of its own; the work's turn's, which the
    // child's session marks by (`TurnContext.turn_marks`), stays asked for.
    const stopped_turn = slot.work_turn;
    try std.testing.expect(!worker.turn_marks.requested(1));
    try std.testing.expect(slot.durable_cancel.load(.seq_cst));
    try std.testing.expect(slot.turn_marks.requested(stopped_turn));
    worker.finishProcessing();

    // The work ended, and the host chose the slot's next work, whose turn
    // the stop says nothing for.
    slot.ended = true;
    owner.markNext("child", 1);
    try std.testing.expect(!slot.durable_cancel.load(.seq_cst));
    try std.testing.expect(slot.work_turn != stopped_turn);
    try std.testing.expect(!slot.turn_marks.requested(slot.work_turn));

    // A shutdown is not the work's cancel.
    slot.shutdown.store(true, .seq_cst);
    slot.cancel.store(true, .seq_cst);
    owner.mutex.lockUncancelable(io_mod.getIo());
    stopTurn(slot, .shutdown, false);
    owner.mutex.unlock(io_mod.getIo());
    try std.testing.expect(!slot.durable_cancel.load(.seq_cst));
}

fn postTestPrompt(alloc: Allocator, worker: *worker_runtime.WorkerRuntime, text: []const u8, turn_id: u64) !void {
    try worker.postMail(alloc, .{
        .author = .parent,
        .prompt = try alloc.dupe(u8, text),
        .images = &.{},
        .model = try alloc.dupe(u8, "test-model"),
        .api_key = try alloc.dupe(u8, "test-key"),
        .permission_mode = .auto,
        .history = try alloc.alloc(types.HistoryTurn, 0),
        .grants = try alloc.alloc(types.PermissionGrant, 0),
        .turn_id = turn_id,
    });
}

test "a stop of a hosted work whose start failed before its prompt was queued leaves the child's next turn alone (RULES D6)" {
    const alloc = std.testing.allocator;
    var worker = worker_runtime.WorkerRuntime{};
    defer worker.deinit(alloc);
    var owner = Owner{ .alloc = alloc, .children = undefined, .state_store = undefined, .services = undefined, .authority_resolver = undefined, .approvals = undefined };
    defer owner.deinit();
    const slot = try alloc.create(Slot);
    slot.* = .{ .owner = &owner, .child_id = try alloc.dupe(u8, "child"), .worker = &worker, .work_id = "work", .hosted = true, .unstarted = 1 };
    try owner.slots.append(alloc, slot);

    // `tests/tla/subagent/TurnStop.tla` StopOnlyItsTurn: the host begins the
    // work's start, the parent stops it, and the start fails before the
    // work's prompt is queued.
    try std.testing.expect(hostedTurnBegins(slot));
    try std.testing.expect(owner.stop("child") != null);
    // The child's next turn is another work's, or one the person typed.
    try postTestPrompt(alloc, &worker, "a later work", 12);
    const later = (try worker.tryTakeNextWork(alloc)) orelse return error.TestExpectedQueuedWork;
    defer worker_runtime.freeWorkItem(alloc, later);
    try std.testing.expect(!worker.isCancelRequested());
    try std.testing.expect(!worker.turn_marks.requested(12));
    worker.finishProcessing();
}

test "a parent's stop of a hosted work stops the work's own prompt turn from its take, and no other turn of the child's (RULES D6; D108)" {
    const alloc = std.testing.allocator;
    var worker = worker_runtime.WorkerRuntime{};
    defer worker.deinit(alloc);
    var owner = Owner{ .alloc = alloc, .children = undefined, .state_store = undefined, .services = undefined, .authority_resolver = undefined, .approvals = undefined };
    defer owner.deinit();
    const slot = try alloc.create(Slot);
    slot.* = .{ .owner = &owner, .child_id = try alloc.dupe(u8, "child"), .worker = &worker, .work_id = "work", .hosted = true, .unstarted = 1 };
    try owner.slots.append(alloc, slot);

    // `tests/tla/subagent/TurnStop.tla` StopOnlyItsTurn, StopReachesItsTurn.
    // The person's own turn runs on the child's agent.
    try postTestPrompt(alloc, &worker, "the person's turn", 10);
    const typed = (try worker.tryTakeNextWork(alloc)) orelse return error.TestExpectedQueuedWork;
    defer worker_runtime.freeWorkItem(alloc, typed);
    // The host starts the work, the parent's stop comes while the start
    // builds its prompt, and the start queues it behind that turn.
    try std.testing.expect(hostedTurnBegins(slot));
    try std.testing.expect(owner.stop("child") != null);
    hostedPromptNamed(slot, 11);
    try postTestPrompt(alloc, &worker, "the work", 11);
    hostedTurnTaken(slot);
    // The person's turn goes on.
    try std.testing.expect(!worker.isCancelRequested());
    worker.finishProcessing();
    const taken = (try worker.tryTakeNextWork(alloc)) orelse return error.TestExpectedQueuedWork;
    defer worker_runtime.freeWorkItem(alloc, taken);
    // The work's turn is cancelled from its first step, before any request,
    // and its log keeps the stop.
    try std.testing.expect(worker.isCancelRequested());
    try std.testing.expect(worker.isTurnCancelRequested());
    try std.testing.expect(worker.turn_marks.requested(11));
    worker.finishProcessing();

    // The next turn is not the stopped work's, and begins as any turn does.
    try postTestPrompt(alloc, &worker, "a later turn", 12);
    const later = (try worker.tryTakeNextWork(alloc)) orelse return error.TestExpectedQueuedWork;
    defer worker_runtime.freeWorkItem(alloc, later);
    try std.testing.expect(!worker.isCancelRequested());
    try std.testing.expect(!worker.turn_marks.requested(12));
    worker.finishProcessing();
}

test "a parent's stop of a hosted work whose prompt turn runs cancels that turn (RULES D6; D108)" {
    const alloc = std.testing.allocator;
    var worker = worker_runtime.WorkerRuntime{};
    defer worker.deinit(alloc);
    var owner = Owner{ .alloc = alloc, .children = undefined, .state_store = undefined, .services = undefined, .authority_resolver = undefined, .approvals = undefined };
    defer owner.deinit();
    const slot = try alloc.create(Slot);
    slot.* = .{ .owner = &owner, .child_id = try alloc.dupe(u8, "child"), .worker = &worker, .work_id = "work", .hosted = true, .unstarted = 1 };
    try owner.slots.append(alloc, slot);

    try std.testing.expect(hostedTurnBegins(slot));
    hostedPromptNamed(slot, 11);
    try postTestPrompt(alloc, &worker, "the work", 11);
    hostedTurnTaken(slot);
    const taken = (try worker.tryTakeNextWork(alloc)) orelse return error.TestExpectedQueuedWork;
    defer worker_runtime.freeWorkItem(alloc, taken);
    try std.testing.expect(!worker.isCancelRequested());
    try std.testing.expect(owner.stop("child") != null);
    try std.testing.expect(worker.isTurnCancelRequested());
    try std.testing.expect(worker.turn_marks.requested(11));
    worker.finishProcessing();
}

test "child feedback deduplicates operations and bounds queued receipts" {
    const alloc = std.testing.allocator;
    var worker = worker_runtime.WorkerRuntime{};
    var owner = Owner{ .alloc = alloc, .children = undefined, .state_store = undefined, .services = undefined, .authority_resolver = undefined, .approvals = undefined };
    const slot = try alloc.create(Slot);
    slot.* = .{ .owner = &owner, .child_id = try alloc.dupe(u8, "child"), .worker = &worker, .work_id = "work" };
    try owner.slots.append(alloc, slot);
    defer {
        slot.worker = null;
        worker.deinit(alloc);
        owner.deinit();
    }
    try std.testing.expect(worker.beginDirectProcessing(7));
    const fingerprint: [32]u8 = @splat(1);
    try std.testing.expect((try owner.steer("child", "previous-work", "first", fingerprint, "same text", null)) == .waiting);
    try std.testing.expectEqual(@as(usize, 0), worker.queuedPromptCount());
    try std.testing.expect(owner.feedbackReplay("first", fingerprint) == null);
    try std.testing.expectEqual(types.SteeringDelivery.queued, (try owner.steer("child", "work", "first", fingerprint, "same text", null)).receipt);
    try std.testing.expectEqual(types.SteeringDelivery.queued, (try owner.steer("child", "work", "first", fingerprint, "same text", null)).receipt);
    try std.testing.expect((try owner.steer("child", "work", "first", @as([32]u8, @splat(2)), "different", null)) == .conflict);
    try std.testing.expectEqual(@as(usize, 1), worker.queuedPromptCount());
    for (1..64) |index| {
        const id = try alloc.print("feedback-{d}", .{index});
        defer alloc.free(id);
        try std.testing.expectEqual(types.SteeringDelivery.queued, (try owner.steer("child", "work", id, fingerprint, "same text", null)).receipt);
    }
    try std.testing.expect((try owner.steer("child", "work", "overflow", fingerprint, "same text", null)) == .capacity);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const result = try worker.takeSteeringBoundaryInto(alloc, arena.allocator(), 7, .model);
    try std.testing.expectEqual(@as(usize, 64), result.continue_turn.len);
    // The parent wrote every one, so the child's turn never reads it as the user's.
    for (result.continue_turn) |message| try std.testing.expectEqual(worker_runtime.MessageAuthor.parent, message.author);
    try std.testing.expectEqual(types.SteeringDelivery.applied, owner.feedbackReplay("first", fingerprint).?.receipt);
    // Once read, they no longer count: the limit is one moment's, not the
    // session's.
    try std.testing.expectEqual(types.SteeringDelivery.queued, (try owner.steer("child", "work", "after-read", fingerprint, "same text", null)).receipt);
    try std.testing.expectEqual(types.SteeringDelivery.applied, owner.feedbackReplay("feedback-63", fingerprint).?.receipt);
}

test "child feedback counts each child's unread messages alone, and a close forgets them" {
    const alloc = std.testing.allocator;
    var first_worker = worker_runtime.WorkerRuntime{};
    var second_worker = worker_runtime.WorkerRuntime{};
    var owner = Owner{ .alloc = alloc, .children = undefined, .state_store = undefined, .services = undefined, .authority_resolver = undefined, .approvals = undefined };
    for ([_][]const u8{ "first", "second" }, [_]*worker_runtime.WorkerRuntime{ &first_worker, &second_worker }) |child_id, worker| {
        const slot = try alloc.create(Slot);
        slot.* = .{ .owner = &owner, .child_id = try alloc.dupe(u8, child_id), .worker = worker, .work_id = "work" };
        try owner.slots.append(alloc, slot);
    }
    defer {
        for (owner.slots.items) |slot| slot.worker = null;
        first_worker.deinit(alloc);
        second_worker.deinit(alloc);
        owner.deinit();
    }
    try std.testing.expect(first_worker.beginDirectProcessing(1));
    try std.testing.expect(second_worker.beginDirectProcessing(2));
    const fingerprint: [32]u8 = @splat(1);
    for (0..max_unread_feedback) |index| {
        const id = try alloc.print("first-{d}", .{index});
        defer alloc.free(id);
        try std.testing.expectEqual(types.SteeringDelivery.queued, (try owner.steer("first", "work", id, fingerprint, "text", null)).receipt);
    }
    try std.testing.expect((try owner.steer("first", "work", "first-full", fingerprint, "text", null)) == .capacity);
    // The other child's turn still takes messages.
    try std.testing.expectEqual(types.SteeringDelivery.queued, (try owner.steer("second", "work", "second-0", fingerprint, "text", null)).receipt);

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    _ = try first_worker.takeSteeringBoundaryInto(alloc, arena.allocator(), 1, .model);
    owner.slots.items[0].worker = null;
    owner.forgetFeedback("first");
    try std.testing.expect(owner.feedbackReplay("first-0", fingerprint) == null);
    try std.testing.expectEqual(@as(usize, 1), owner.feedback.items.len);
    try std.testing.expect(owner.feedbackReplay("second-0", fingerprint) != null);
}

test "a work whose turn has not begun answers starting until its worker processes the turn" {
    const alloc = std.testing.allocator;
    var worker = worker_runtime.WorkerRuntime{};
    var owner = Owner{ .alloc = alloc, .children = undefined, .state_store = undefined, .services = undefined, .authority_resolver = undefined, .approvals = undefined };
    const slot = try alloc.create(Slot);
    slot.* = .{ .owner = &owner, .child_id = try alloc.dupe(u8, "child"), .worker = null, .work_id = null };
    try owner.slots.append(alloc, slot);
    defer {
        slot.worker = null;
        worker.deinit(alloc);
        owner.deinit();
    }
    const fingerprint: [32]u8 = @splat(1);

    // The work has not attached its worker yet, then has one that has not
    // begun the turn.
    try std.testing.expect((try owner.steer("child", "work", "before-attach", fingerprint, "text", null)) == .starting);
    slot.work_id = "work";
    slot.worker = &worker;
    try std.testing.expect((try owner.steer("child", "work", "before-begin", fingerprint, "text", null)) == .starting);
    try std.testing.expectEqual(@as(usize, 0), worker.queuedPromptCount());

    // Once the worker processes the turn, the message joins it.
    try std.testing.expect(worker.beginDirectProcessing(1));
    try std.testing.expectEqual(types.SteeringDelivery.queued, (try owner.steer("child", "work", "after-begin", fingerprint, "text", null)).receipt);

    // A turn that runs with no worker leaves the message for the next turn.
    slot.worker = null;
    try std.testing.expect((try owner.steer("child", "work", "no-worker", fingerprint, "text", null)) == .waiting);
    slot.worker = &worker;

    // A work that has ended still leaves a message for the next turn.
    slot.completion = .{ .published = .{ .phase = .finished, .outcome = .cancelled } };
    try std.testing.expect((try owner.steer("child", "work", "after-end", fingerprint, "text", null)) == .waiting);
}

test "a turn that begins on a starting work's worker wakes a message waiting for it at once" {
    const alloc = std.testing.allocator;
    var worker = worker_runtime.WorkerRuntime{};
    var owner = Owner{ .alloc = alloc, .children = undefined, .state_store = undefined, .services = undefined, .authority_resolver = undefined, .approvals = undefined };
    const slot = try alloc.create(Slot);
    slot.* = .{ .owner = &owner, .child_id = try alloc.dupe(u8, "child"), .worker = &worker, .work_id = "work" };
    try owner.slots.append(alloc, slot);
    // Set as the attach sets it (`runSlot`), and cleared as the detach does.
    worker.watchTurnBegins(&owner.start_changes);
    defer {
        worker.watchTurnBegins(null);
        slot.worker = null;
        worker.deinit(alloc);
        owner.deinit();
    }
    const fingerprint: [32]u8 = @splat(1);
    // A missed signal waits this long.
    const limit_ms = 5_000;

    // The waiter reads the count before it asks, as `Runtime.executeManaged`
    // does, so a turn that begins after the ask still ends the wait.
    const seen = owner.startChanges();
    try std.testing.expect((try owner.steer("child", "work", "before-begin", fingerprint, "text", null)) == .starting);
    const Begin = struct {
        fn run(on: *worker_runtime.WorkerRuntime) void {
            _ = on.beginDirectProcessing(1);
        }
    };
    const thread = try std.Thread.spawn(.{}, Begin.run, .{&worker});
    defer thread.join();
    const asked_ms = io_mod.milliTimestamp();
    owner.awaitStartChange(seen, .{ .duration = .{ .raw = .fromMilliseconds(limit_ms), .clock = .awake } });
    const waited_ms = io_mod.milliTimestamp() - asked_ms;
    if (waited_ms >= limit_ms / 2) {
        std.debug.print("the wait for the turn's begin took {d} ms: nothing signalled it\n", .{waited_ms});
        return error.TestUnexpectedResult;
    }
    // The count moves after the turn began, so the turn is there to join.
    try std.testing.expectEqual(types.SteeringDelivery.queued, (try owner.steer("child", "work", "after-begin", fingerprint, "text", null)).receipt);
}

test "a work's start is in flight from the host's choice until its turn begins or its end is saved" {
    const alloc = std.testing.allocator;
    var owner = Owner{ .alloc = alloc, .children = undefined, .state_store = undefined, .services = undefined, .authority_resolver = undefined, .approvals = undefined };
    const slot = try alloc.create(Slot);
    slot.* = .{ .owner = &owner, .child_id = try alloc.dupe(u8, "child"), .unstarted = 1 };
    try owner.slots.append(alloc, slot);
    defer owner.deinit();

    // The host started the work, whose turn has not begun.
    try std.testing.expect(owner.startInFlight());
    // The child's own agent starts the hosted turn: until its worker takes
    // it, a start that fails is still in flight.
    try std.testing.expect(hostedTurnBegins(slot));
    try std.testing.expect(owner.startInFlight());
    hostedPromptNamed(slot, 5);
    hostedTurnTaken(slot);
    try std.testing.expect(!owner.startInFlight());

    // The work ended, and the host chose the slot's next work.
    slot.ended = true;
    try std.testing.expect(!owner.startInFlight());
    owner.markNext("child", 1);
    try std.testing.expect(owner.startInFlight());
    // A stop came first, so that turn does not begin: the start stays in
    // flight until the work's end is saved.
    slot.cancel.store(true, .seq_cst);
    try std.testing.expect(!hostedTurnBegins(slot));
    try std.testing.expect(owner.startInFlight());
    slot.ended = true;
    try std.testing.expect(!owner.startInFlight());
}

test "currentCalls, noteCall, and notePhase ignore ended and ending slots" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var owner = Owner{ .alloc = alloc, .children = undefined, .state_store = undefined, .services = undefined, .authority_resolver = undefined, .approvals = undefined };
    const slot = try alloc.create(Slot);
    slot.* = .{ .owner = &owner, .child_id = try alloc.dupe(u8, "child") };
    try owner.slots.append(alloc, slot);
    defer owner.deinit();

    owner.notePhase("child", 1, .thinking, 1_000);
    owner.noteCall("child", "tc-1", "read_file", 1_500);
    try std.testing.expectEqual(@as(usize, 1), (try owner.currentCalls(arena)).len);

    slot.ended = true;
    try std.testing.expectEqual(@as(usize, 0), (try owner.currentCalls(arena)).len);
    slot.metrics.reset();
    owner.notePhase("child", 2, .generating, 2_000);
    owner.noteCall("child", "tc-2", "grep_files", 2_500);
    try std.testing.expect(slot.metrics.currentStatus() == null);

    slot.ended = false;
    owner.notePhase("child", 1, .thinking, 3_000);
    owner.noteCall("child", "tc-3", "read_file", 3_500);
    try std.testing.expectEqual(@as(usize, 1), (try owner.currentCalls(arena)).len);

    slot.ending = true;
    try std.testing.expectEqual(@as(usize, 0), (try owner.currentCalls(arena)).len);
    slot.metrics.reset();
    owner.notePhase("child", 2, .generating, 4_000);
    owner.noteCall("child", "tc-4", "grep_files", 4_500);
    try std.testing.expect(slot.metrics.currentStatus() == null);
}

test "hostedTurnBegins clears stale call and activity" {
    const alloc = std.testing.allocator;
    var owner = Owner{ .alloc = alloc, .children = undefined, .state_store = undefined, .services = undefined, .authority_resolver = undefined, .approvals = undefined };
    const slot = try alloc.create(Slot);
    slot.* = .{ .owner = &owner, .child_id = try alloc.dupe(u8, "child"), .unstarted = 1 };
    try owner.slots.append(alloc, slot);
    defer owner.deinit();

    slot.metrics.notePhase(1, .thinking, 1_000);
    slot.metrics.callStarted("tc-1", "read_file", 1_500);
    try std.testing.expect(hostedTurnBegins(slot));
    try std.testing.expect(slot.metrics.currentStatus() == null);
}

test "a steer into a child whose restart was asked is refused and never queued" {
    const alloc = std.testing.allocator;
    var phase: worker_runtime.RestartPhase = .{};
    var worker = worker_runtime.WorkerRuntime{ .restart_phase = &phase };
    var owner = Owner{ .alloc = alloc, .children = undefined, .state_store = undefined, .services = undefined, .authority_resolver = undefined, .approvals = undefined };
    const slot = try alloc.create(Slot);
    slot.* = .{ .owner = &owner, .child_id = try alloc.dupe(u8, "child"), .worker = &worker, .work_id = "work" };
    try owner.slots.append(alloc, slot);
    defer {
        slot.worker = null;
        worker.deinit(alloc);
        owner.deinit();
    }
    const fingerprint: [32]u8 = @splat(1);
    try std.testing.expect(worker.beginDirectProcessing(1));

    phase.ask();
    worker.noteRestartAsked();
    try std.testing.expect((try owner.steer("child", "work", "during-restart", fingerprint, "steer text", null)) == .restarting);
    try std.testing.expectEqual(@as(usize, 0), worker.queuedPromptCount());
    try std.testing.expectEqual(@as(usize, 0), owner.feedback.items.len);

    // Once the restart is cancelled, the same child takes the message again.
    _ = phase.takeBack();
    worker.noteRestartCancelled();
    try std.testing.expectEqual(types.SteeringDelivery.queued, (try owner.steer("child", "work", "after-cancel", fingerprint, "steer text", null)).receipt);
}

test "a stopped turn that is still ending takes no message, and its stop counts the unread ones once" {
    const alloc = std.testing.allocator;
    var parent_worker = worker_runtime.WorkerRuntime{};
    var user_worker = worker_runtime.WorkerRuntime{};
    var owner = Owner{ .alloc = alloc, .children = undefined, .state_store = undefined, .services = undefined, .authority_resolver = undefined, .approvals = undefined };
    for ([_][]const u8{ "parent-stopped", "user-stopped" }, [_]*worker_runtime.WorkerRuntime{ &parent_worker, &user_worker }) |child_id, worker| {
        const slot = try alloc.create(Slot);
        slot.* = .{ .owner = &owner, .child_id = try alloc.dupe(u8, child_id), .worker = worker, .work_id = "work" };
        try owner.slots.append(alloc, slot);
    }
    defer {
        for (owner.slots.items) |slot| slot.worker = null;
        parent_worker.deinit(alloc);
        user_worker.deinit(alloc);
        owner.deinit();
    }
    try std.testing.expect(parent_worker.beginDirectProcessing(1));
    try std.testing.expect(user_worker.beginDirectProcessing(2));
    const fingerprint: [32]u8 = @splat(1);

    // The parent's stop counts the message its turn never read, once.
    try std.testing.expectEqual(types.SteeringDelivery.queued, (try owner.steer("parent-stopped", "work", "unread", fingerprint, "text", null)).receipt);
    try std.testing.expectEqual(@as(?usize, 1), owner.stop("parent-stopped"));
    try std.testing.expectEqual(@as(?usize, 0), owner.stop("parent-stopped"));
    // A message sent while the stopped turn ends waits for the next turn.
    try std.testing.expect((try owner.steer("parent-stopped", "work", "after-stop", fingerprint, "text", null)) == .stopping);
    // The stop dropped the unread message from the worker's queue, and the later one never joined it.
    try std.testing.expectEqual(@as(usize, 0), parent_worker.queuedPromptCount());

    // So does one sent while the user's stop ends the turn.
    owner.noteUserStop("user-stopped");
    try std.testing.expect((try owner.steer("user-stopped", "work", "after-user-stop", fingerprint, "text", null)) == .stopping);
    try std.testing.expectEqual(@as(usize, 0), user_worker.queuedPromptCount());

    // Once the work has ended, the child takes it as before.
    owner.slots.items[0].completion = .{ .published = .{ .phase = .finished, .outcome = .cancelled } };
    try std.testing.expect((try owner.steer("parent-stopped", "work", "after-end", fingerprint, "text", null)) == .waiting);
    try std.testing.expectEqual(@as(?usize, null), owner.stop("parent-stopped"));
}

test "a stop counts a message the owner lost before it kept it" {
    const alloc = std.testing.allocator;
    var worker = worker_runtime.WorkerRuntime{};
    var owner = Owner{ .alloc = alloc, .children = undefined, .state_store = undefined, .services = undefined, .authority_resolver = undefined, .approvals = undefined };
    const slot = try alloc.create(Slot);
    slot.* = .{ .owner = &owner, .child_id = try alloc.dupe(u8, "child"), .worker = &worker, .work_id = "work" };
    try owner.slots.append(alloc, slot);
    defer {
        for (owner.slots.items) |item| item.worker = null;
        worker.deinit(alloc);
        owner.deinit();
    }
    try std.testing.expect(worker.beginDirectProcessing(1));
    slot.leftovers_lost = 1;
    try std.testing.expectEqual(@as(?usize, 1), owner.stop("child"));
    try std.testing.expectEqual(@as(usize, 0), slot.leftovers_lost);
}

fn checkFeedbackAllocation(alloc: Allocator) !void {
    var owner = Owner{ .alloc = alloc, .children = undefined, .state_store = undefined, .services = undefined, .authority_resolver = undefined, .approvals = undefined };
    defer owner.deinit();
    var worker = worker_runtime.WorkerRuntime{};
    defer {
        for (owner.slots.items) |slot| slot.worker = null;
        worker.deinit(alloc);
    }
    {
        const slot = try alloc.create(Slot);
        errdefer alloc.destroy(slot);
        slot.* = .{ .owner = &owner, .child_id = try alloc.dupe(u8, "child"), .worker = &worker, .work_id = "work" };
        errdefer alloc.free(slot.child_id);
        try owner.slots.append(alloc, slot);
    }
    try std.testing.expect(worker.beginDirectProcessing(1));
    const result = try owner.steer("child", "work", "message", @as([32]u8, @splat(1)), "feedback", null);
    try std.testing.expectEqual(types.SteeringDelivery.queued, result.receipt);
}

test "child feedback allocation failure preserves ownership" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, checkFeedbackAllocation, .{});
}

/// Runs the child's works one after another: each one's end is finished in
/// the registry and handed to the host, which may install the child's next
/// work. The slot stays running until no next work is installed, so a
/// message that arrives meanwhile finds the child busy and waits its turn.
fn slotMain(slot: *Slot) void {
    const owner = slot.owner;
    while (true) {
        const outcome = runOne(slot);
        defer outcome.deinit(owner.alloc);
        if (end_test_controls.runArmed()) end_test_controls.holdAfterRun(slot.child_id, false);
        if (end_test_controls.armed()) {
            const stopped_by: ?[]const u8 = blk: {
                owner.mutex.lockUncancelable(io_mod.getIo());
                defer owner.mutex.unlock(io_mod.getIo());
                break :blk if (slot.stopped_by_parent) "parent" else if (slot.stopped_by_user) "user" else null;
            };
            if (stopped_by) |by| end_test_controls.holdStoppedEnd(slot.child_id, by);
        }
        // Startup must not inspect the old slot between saved and in-memory completion.
        // Take owner before registry, matching cancellation and approval lock ordering.
        owner.mutex.lockUncancelable(io_mod.getIo());
        slot.continues_yielded = false;
        const end: child_state.EndFacts = .{
            .started_by = outcome.started_by,
            .unrun_messages = outcome.unrun_messages,
            .recovered_from_retry = outcome.outcome == .completed and outcome.recovered_from_retry,
            .refusal_fallback = outcome.refusal_fallback,
            .cause = if (slot.closed_by_user and (outcome.outcome == .cancelled or outcome.outcome == .completed))
                .user_close
            else
                owner.cancelCause(outcome.outcome, slot.stopped_by_user),
        };
        const finished = owner.finish(slot.child_id, outcome.work_id, outcome.outcome, outcome.failure, slot.stopped_by_parent, end);
        slot.ended = true;
        slot.metrics.clearActivity();
        // The end accounts for the work's messages: it ran them, or its report
        // tells main it failed or was cancelled. A work that ended before its
        // worker attached (a failed bind, `Owner.cancel`) still holds the count
        // `markNext` set, which a stop or close in the gap must not count again.
        slot.unstarted = 0;
        const closing = owner.closed or slot.shutdown.load(.seq_cst);
        const closed_by_user = slot.closed_by_user;
        // A stop drops the parent's messages, as do a quit and `/close`.
        var dropped_by_user: usize = 0;
        if (slot.stopped_by_parent or slot.stopped_by_user or closing or owner.tree_closed or owner.quitting.load(.seq_cst)) {
            // The parent was told these joined the turn. The user's stop or close
            // drops them here, and no stop of the parent's counted them.
            if (slot.stopped_by_user) dropped_by_user = slot.leftovers.items.len - slot.leftovers_counted + slot.leftovers_lost;
            if (slot.leftovers_lost > 0 and !slot.stopped_by_user) debug_trace.logf("mailbox", "lost messages uncounted child={s} count={d}: the stopped work's end dropped them", .{ slot.child_id, slot.leftovers_lost });
            slot.leftovers_lost = 0;
            dropLeftovers(owner.alloc, slot, "stopped");
        }
        owner.mutex.unlock(io_mod.getIo());
        if (end_test_controls.runArmed()) end_test_controls.holdAfterRun(slot.child_id, true);
        const next = if (owner.on_end) |hook| hook.end_fn(hook.context, .{
            .child_id = slot.child_id,
            .work_id = outcome.work_id,
            .outcome = outcome.outcome,
            .failure = outcome.failure,
            .report_owed = finished.report_owed,
            .end = end,
            .leftovers = slot.leftovers.items,
            .dropped_by_user = dropped_by_user,
            .closed_by_user = closed_by_user,
        }) else false;
        publish_test_controls.holdPublish(slot.child_id);
        owner.mutex.lockUncancelable(io_mod.getIo());
        freeLeftovers(owner.alloc, slot);
        if (next and !closing and !owner.closed and !slot.shutdown.load(.seq_cst)) {
            // The host's choice of this work already spent the ended work's
            // stop (`markNext`), so a stop since then is this work's and
            // stays: it starts stopped.
            std.debug.assert(!slot.ended);
            slot.metrics.reset();
            owner.mutex.unlock(io_mod.getIo());
            continue;
        }
        owner.reapCompletedLocked();
        slot.completion = if (finished.observation) |value| .{ .published = value } else .unpublished;
        // A start that waited for this slot to finish goes on.
        owner.waiters_changed.broadcast(io_mod.getIo());
        owner.noteStartChange();
        owner.mutex.unlock(io_mod.getIo());
        return;
    }
}

const OneOutcome = struct {
    work_id: []u8,
    started_by: reports.StartedBy = .parent,
    outcome: child_state.Outcome,
    failure: ?types.ModelFailureDiagnostic = null,
    /// How many of the parent's messages a work whose turn never began
    /// carried (`child_state.EndFacts.unrun_messages`); null for one that
    /// began.
    unrun_messages: ?usize = null,
    recovered_from_retry: bool = false,
    refusal_fallback: types.OpusFallback = .{},

    fn deinit(self: OneOutcome, alloc: Allocator) void {
        alloc.free(self.work_id);
    }
};

fn runOne(slot: *Slot) OneOutcome {
    const owner = slot.owner;
    var snapshot = loadRunSnapshot(owner, slot.child_id) catch |err| {
        debugFailure(slot.child_id, "run_snapshot", err);
        return fallbackOutcome(owner.alloc, "unknown", .failed);
    };
    defer snapshot.deinit(owner.alloc);
    const work_id = owner.alloc.dupe(u8, snapshot.active.id) catch
        return fallbackOutcome(owner.alloc, "unknown", .failed);
    var result = runOneSnapshot(slot, &snapshot, work_id);
    result.started_by = snapshot.active.started_by;
    return result;
}

fn runOneSnapshot(slot: *Slot, snapshot: *const RunSnapshot, work_id: []u8) OneOutcome {
    const owner = slot.owner;
    const continues_yielded = blk: {
        owner.mutex.lockUncancelable(io_mod.getIo());
        defer owner.mutex.unlock(io_mod.getIo());
        break :blk slot.continues_yielded;
    };

    // In the interactive app the child's own agent holds its session and
    // saves its turns, as main does; only fx ask and ACP open it for a
    // run.
    const hosted = owner.hostsTurns();
    var child: ?OpenChild = if (hosted) null else OpenChild.open(owner, slot.child_id, snapshot.instructions) catch |err|
        return failedOutcome(work_id, "session_resume", err);
    defer if (child) |*value| value.close(owner.alloc);
    var turn = if (child) |*value| value.turn(owner.alloc, owner.max_history_turns) catch |err|
        return failedOutcome(work_id, "turn_initialization", err) else execution.TurnContext.initHosted(owner.alloc, owner.max_history_turns);
    defer turn.deinit();
    var hosted_preferences: ?session_codec.DurableSessionPreferences = if (child == null)
        readChildPreferences(owner, slot.child_id) catch |err| return failedOutcome(work_id, "preferences", err)
    else
        null;
    defer if (hosted_preferences) |*value| value.deinit(owner.alloc);
    turn.live_authority = owner.authority_resolver;
    turn.approval_registry = owner.approvals;
    turn.child_id = slot.child_id;
    turn.child_name = if (snapshot.name.len > 0) snapshot.name else null;
    turn.child_purpose = if (snapshot.purpose.len > 0) snapshot.purpose else null;
    turn.active_work_id = snapshot.active.id;
    turn.phase_context = owner;
    turn.phase_fn = Owner.phaseTransition;
    turn.begin_context = slot;
    turn.begin_fn = hostedTurnBegins;
    turn.named_fn = hostedPromptNamed;
    turn.taken_fn = hostedTurnTaken;
    // A run main started is noted, whether this host runs the turn in a session
    // of its own (fx ask, ACP) or on the child's agent (the app). A turn the
    // person typed on the child's screen is not: its approval stays with the
    // person (`tests/tla/subagent/TuiParentApproval.tla` TypedStaysWithPerson).
    if (snapshot.active.started_by == .parent) {
        if (owner.approval_note) |hook| {
            turn.approval_note_context = hook.context;
            turn.approval_note_fn = hook.note_fn;
        }
    }
    turn.person_at_root = owner.person_at_root;
    turn.live_metrics = &slot.metrics;
    turn.turn_marks = &slot.turn_marks;
    turn.host_turn = slot.work_turn;
    // The interactive app runs the turn on the child's own agent. Bound before
    // `slot.worker` is read, so cancel, steering, and approvals reach it.
    owner.services.bind(&turn, &slot.cancel) catch |err| return if (err == error.Cancelled) .{
        .work_id = work_id,
        .outcome = .cancelled,
    } else failedOutcome(work_id, "hosted_agent", err);
    // A test can hold the start here, after the turn is built and before its
    // worker attaches (src/core/subagent/start_test_controls.zig).
    if (start_test_controls.armed()) start_test_controls.holdStart(slot.child_id, &slot.cancel);
    owner.mutex.lockUncancelable(io_mod.getIo());
    // Before the work's message reaches the worker, so its turn's begin wakes
    // a message that waits for it; `detachWorker` clears it.
    turn.workerRuntime().watchTurnBegins(&owner.start_changes);
    slot.worker = turn.workerRuntime();
    // A slot runs its later works too: this run's route is open again, and the
    // last run's `detachWorker` waited for every reference it had.
    slot.route_closed.store(false, .seq_cst);
    slot.hosted = turn.hosted_worker != null;
    // A hosted turn begins later, on the child's own agent, which asks
    // `hostedTurnBegins` then: until it does, the count stays for a stop.
    if (!slot.hosted) {
        slot.unstarted = 0;
        slot.turn_begun = true;
    }
    slot.begun_messages = 0;
    slot.work_id = turn.active_work_id;
    owner.noteStartChange();
    if (slot.cancel.load(.seq_cst)) stopTurn(slot, .shutdown, false);
    owner.mutex.unlock(io_mod.getIo());
    turn.approval_worker_route = workerRoute(slot);
    defer detachWorker(slot, &snapshot.active);

    var work_for_message = snapshot.active;
    if (continues_yielded) work_for_message.message = @constCast("");
    var message = work_for_message.queuedMessage(
        owner.alloc,
        owner.state_store.parent_id,
        if (child) |*value| value.session.childInstructions() else snapshot.instructions,
    ) catch |err| return failedOutcome(work_id, "message_preparation", err);
    if (continues_yielded) message.continues_yielded = true;
    defer message.deinit(owner.alloc);
    const admission = owner.services.capture(owner.alloc, .{
        .child_id = slot.child_id,
        .parent_id = owner.state_store.parent_id,
        .source_id = owner.state_store.parent_id,
        .preferences = turnPreferencesForDurable(if (child) |*value| value.preferences else hosted_preferences.?),
    }) catch |err| return if (err == error.Cancelled) .{
        .work_id = work_id,
        .outcome = .cancelled,
    } else admissionFailure(owner, work_id, slot.child_id, err);
    @import("../shared/debug_trace.zig").logf(
        "subagent",
        "child turn admitted child_id={s} work_id={s} provider={s} model={s} effort={s}",
        .{
            slot.child_id,
            work_id,
            @tagName(admission.provider),
            admission.model,
            admission.effort.label(),
        },
    );
    var owned_admission = admission;
    defer owned_admission.deinit(owner.alloc);
    const result = owner.services.run(
        &turn,
        message,
        admission,
        &slot.cancel,
    ) catch |err| {
        // The child's worker refused the turn, so it never began: that is
        // the work's end, also when fx's quit set the cancel since, as the
        // restart's exit does once every turn has stopped.
        if (err == error.ReceiverRestarting) return refusedStart(slot, work_id, err);
        const outcome: child_state.Outcome = if (interruptedByTeardown(slot))
            .interrupted
        else if (slot.cancel.load(.seq_cst) or err == error.Cancelled)
            .cancelled
        else
            .failed;
        return .{
            .work_id = work_id,
            .outcome = outcome,
            .failure = if (outcome == .failed)
                turn.failureDiagnostic() orelse execution.failureDiagnosticValue("agent_execution", @errorName(err))
            else
                null,
            .refusal_fallback = turn.refusal_fallback,
        };
    };
    if (interruptedByTeardown(slot)) return .{
        .work_id = work_id,
        .outcome = .interrupted,
        .refusal_fallback = turn.refusal_fallback,
    };
    if (slot.cancel.load(.seq_cst)) return .{
        .work_id = work_id,
        .outcome = .cancelled,
        .refusal_fallback = turn.refusal_fallback,
    };
    return .{
        .work_id = work_id,
        .outcome = switch (result) {
            .completed => .completed,
            .awaiting_approval, .paused => .interrupted,
        },
        .recovered_from_retry = result == .completed and turn.recovered_from_retry,
        .refusal_fallback = turn.refusal_fallback,
    };
}

/// Whether the owner's teardown ended `slot`'s work as a quit does:
/// interrupted, with its report left owed. After `closeTree` the teardown
/// ends the work cancelled instead, which owes nothing. A finish that owes
/// nothing is saved without data, and a reopen reads an interrupted finish
/// without data as crash repair, which owes a report
/// (`reports.PendingFold.step`), so only a cancelled one stays quiet.
fn interruptedByTeardown(slot: *Slot) bool {
    if (!slot.shutdown.load(.seq_cst)) return false;
    const owner = slot.owner;
    owner.mutex.lockUncancelable(io_mod.getIo());
    defer owner.mutex.unlock(io_mod.getIo());
    return !owner.tree_closed;
}

/// A child's saved preferences, read without opening its session. Caller
/// owns.
pub fn readChildPreferences(owner: *Owner, child_id: []const u8) !session_codec.DurableSessionPreferences {
    const children = owner.children;
    return children.parent.store.childPreferences(owner.alloc, child_id) catch |err| switch (err) {
        // A child's log starts on its first open, which the agent does after
        // this run is admitted; until then its preferences are the seed that
        // open writes.
        error.NotFound => (try newChildSeed(owner, children, child_id)).preferences,
        else => return err,
    };
}

/// The preferences and language a new v2 child's log starts with: its
/// seed, or the parent's current preferences without one. Caller owns the
/// preferences.
fn newChildSeed(owner: *Owner, children: *child_state.V2Children, child_id: []const u8) !child_state.V2Children.ChildSeed {
    return (try children.seedFor(owner.alloc, child_id)) orelse blk: {
        debug_trace.logf("subagent", "child seed unavailable child_id={s} using=parent_preferences", .{child_id});
        break :blk .{
            .preferences = try children.parent.currentPreferences(owner.alloc),
            .language = types.ConversationLanguage.default(),
        };
    };
}

/// Opens child `child_id`'s session for its own agent, which holds it until
/// main's session ends, with the same recovery a run's open does. The
/// caller owns the session.
pub fn openChildForAgent(owner: *Owner, child_id: []const u8) !*session_adapter.Session {
    const instructions = try childInstructions(owner, child_id);
    defer if (instructions.len > 0) owner.alloc.free(instructions);
    var opened = try OpenChild.open(owner, child_id, instructions);
    opened.preferences.deinit(owner.alloc);
    return opened.session;
}

/// The instructions the registry keeps for a persistent child, or empty.
fn childInstructions(owner: *Owner, child_id: []const u8) ![]u8 {
    var lock = owner.state_store.acquireLock();
    defer lock.release();
    var registry = try owner.state_store.load(owner.alloc);
    defer registry.deinit(owner.alloc);
    const child = registry.findById(child_id) orelse return error.ChildUnavailable;
    return if (child.instructions().len == 0) &.{} else try owner.alloc.dupe(u8, child.instructions());
}

/// The child session one work item runs in (D22).
const OpenChild = struct {
    session: *session_adapter.Session,
    preferences: session_codec.DurableSessionPreferences,

    /// Opens the child's log, or starts it under the id its spawn line
    /// names with the seed its admission left (D34).
    fn open(owner: *Owner, child_id: []const u8, instructions: []const u8) !OpenChild {
        const children = owner.children;
        var seed = try newChildSeed(owner, children, child_id);
        defer seed.preferences.deinit(owner.alloc);
        const session = try session_adapter.Session.openChild(
            owner.alloc,
            children.parent.store,
            children.parent.id(),
            child_id,
            children.workspace,
            .{
                .preferences = seed.preferences,
                .language = seed.language,
                .permission_state = .{},
                .instructions = instructions,
            },
        );
        errdefer session.close();
        return .{ .session = session, .preferences = try session.currentPreferences(owner.alloc) };
    }

    fn close(self: *OpenChild, alloc: Allocator) void {
        self.preferences.deinit(alloc);
        self.session.close();
    }

    fn turn(self: *OpenChild, alloc: Allocator, max_history_turns: usize) !execution.TurnContext {
        return execution.TurnContext.init(alloc, self.session, max_history_turns);
    }
};

fn workerRoute(slot: *Slot) approval_registry.WorkerRoute {
    return .{
        .context = slot,
        .submit_fn = submitWorkerApproval,
        .cancel_fn = cancelWorkerApproval,
        .pin_fn = pinWorkerRoute,
        .release_fn = releaseWorkerRoute,
    };
}

fn submitWorkerApproval(
    raw: *anyopaque,
    request_id: u64,
    response: permission_request.OwnedPermissionResponse,
    commit: ?worker_runtime.WorkerRuntime.PermissionCommit,
) worker_runtime.WorkerRuntime.PermissionCommitError!worker_runtime.PermissionSubmissionResult {
    const slot: *Slot = @ptrCast(@alignCast(raw));
    const owner = slot.owner;
    owner.mutex.lockUncancelable(io_mod.getIo());
    defer owner.mutex.unlock(io_mod.getIo());
    const worker = slot.worker orelse {
        var owned = response;
        owned.deinit();
        return .no_pending;
    };
    return worker.submitPermissionResponseAfterCommit(
        request_id,
        response,
        commit,
    );
}

fn cancelWorkerApproval(raw: *anyopaque) void {
    const slot: *Slot = @ptrCast(@alignCast(raw));
    const owner = slot.owner;
    owner.mutex.lockUncancelable(io_mod.getIo());
    defer owner.mutex.unlock(io_mod.getIo());
    // The approval's own turn, and no other (`tests/tla/subagent/TurnStop.tla`
    // StopOnlyItsTurn).
    if (slot.worker) |worker| _ = worker.cancelApprovalWait(.not_kept);
}

/// Takes a reference to the slot's worker without the owner's lock: the
/// registry's mutex is held here (`approval_registry.resolveIndexLocked`), and
/// a stop or close holds the owner's mutex while it waits for the child's
/// worker, so taking that mutex inside the registry's would close the cycle
/// worker -> registry -> owner -> worker. One read of `route_closed` is enough:
/// a pin runs only for a binding still in the registry, so `invalidateChild`
/// has not removed it, and `detachWorker` sets `route_closed` before it takes
/// the registry for that removal. A pin that read a closed route starts after
/// the close; one that read an open route has incremented by then, so its
/// increment is visible to the wait that follows. `releaseWorkerRoute` gives it
/// back after the registry is unlocked, and the slot is freed only after every
/// reference is gone (`destroySlot`).
fn pinWorkerRoute(raw: *anyopaque) bool {
    const slot: *Slot = @ptrCast(@alignCast(raw));
    if (slot.route_closed.load(.seq_cst)) return false;
    _ = slot.route_refs.fetchAdd(1, .seq_cst);
    return true;
}

fn releaseWorkerRoute(raw: *anyopaque) void {
    const slot: *Slot = @ptrCast(@alignCast(raw));
    const owner = slot.owner;
    owner.mutex.lockUncancelable(io_mod.getIo());
    defer owner.mutex.unlock(io_mod.getIo());
    std.debug.assert(slot.route_refs.load(.seq_cst) > 0);
    if (slot.route_refs.fetchSub(1, .seq_cst) == 1) slot.route_changed.broadcast(io_mod.getIo());
}

/// Keeps the parent's messages the ended turn never took as works of their
/// own, each with the ended work's evidence, for the host to queue next.
/// Call with the owner's lock held.
fn keepLeftovers(alloc: Allocator, slot: *Slot, worker: *worker_runtime.WorkerRuntime, active: *const child_state.ActiveWork) void {
    const taken = worker.takeLeftoverMessages(alloc);
    slot.leftovers_lost += worker.takeLostSteering();
    defer {
        for (taken) |item| item.deinit(alloc);
        alloc.free(taken);
    }
    for (taken) |item| {
        var work = leftoverWork(alloc, active, item) catch {
            debug_trace.eventf("mailbox", "dropped", .{}, "child={s} work_id={s} reason=out_of_memory", .{ slot.child_id, item.operation_id });
            slot.leftovers_lost += 1;
            continue;
        };
        slot.leftovers.append(alloc, work) catch {
            debug_trace.eventf("mailbox", "dropped", .{}, "child={s} work_id={s} reason=out_of_memory", .{ slot.child_id, item.operation_id });
            slot.leftovers_lost += 1;
            work.deinit(alloc);
        };
    }
}

fn leftoverWork(alloc: Allocator, active: *const child_state.ActiveWork, item: worker_runtime.WorkerRuntime.LeftoverMessage) !child_state.ActiveWork {
    var work = try active.clone(alloc);
    errdefer work.deinit(alloc);
    const id = try alloc.dupe(u8, item.operation_id);
    errdefer alloc.free(id);
    const message = try alloc.dupe(u8, item.text);
    alloc.free(work.id);
    alloc.free(work.message);
    work.id = id;
    work.message = message;
    work.request_fingerprint = @splat(0);
    work.created_at_ms = io_mod.milliTimestamp();
    return work;
}

/// Drops the leftovers a stop, quit, or close ended, tracing each. Call
/// with the owner's lock held.
fn dropLeftovers(alloc: Allocator, slot: *Slot, reason: []const u8) void {
    if (debug_trace.isScopeEnabled("mailbox")) {
        for (slot.leftovers.items) |work| {
            debug_trace.eventf("mailbox", "dropped", .{}, "child={s} work_id={s} reason={s}", .{ slot.child_id, work.id, reason });
        }
    }
    freeLeftovers(alloc, slot);
}

/// Counts the messages `slot` keeps that no stop or close has counted, and
/// the messages lost before it kept them, and takes that lost count. The kept
/// ones are marked dropped so the end hook queues none. Holds `Owner.mutex`.
fn takeKeptLocked(slot: *Slot) usize {
    const kept = slot.leftovers.items.len - slot.leftovers_counted;
    const lost = slot.leftovers_lost;
    slot.leftovers_lost = 0;
    if (kept > 0) {
        slot.leftovers_counted = slot.leftovers.items.len;
        slot.kept_dropped = true;
    }
    return kept + lost;
}

fn freeLeftovers(alloc: Allocator, slot: *Slot) void {
    if (slot.leftovers_lost > 0) debug_trace.logf("mailbox", "lost messages unreported child={s} count={d}: nothing took the count", .{ slot.child_id, slot.leftovers_lost });
    slot.leftovers_lost = 0;
    for (slot.leftovers.items) |*work| work.deinit(alloc);
    slot.leftovers.clearAndFree(alloc);
    slot.leftovers_counted = 0;
    slot.kept_dropped = false;
}

fn detachWorker(slot: *Slot, active: *const child_state.ActiveWork) void {
    const owner = slot.owner;
    // No new reference may start: the worker is about to go. Set before the
    // bindings are removed, so a resolution that finds one sees a closed route
    // and rejects instead of pinning a worker that is ending.
    slot.route_closed.store(true, .seq_cst);
    const dropped = owner.approvals.invalidateChild(slot.child_id) catch |err| blk: {
        debugFailure(slot.child_id, "approval_invalidate", err);
        break :blk 0;
    };
    if (dropped > 0) debug_trace.logf("subagent", "approval requests dropped child={s} count={d} reason=worker_detached", .{ slot.child_id, dropped });
    owner.mutex.lockUncancelable(io_mod.getIo());
    while (slot.route_refs.load(.seq_cst) > 0) {
        slot.route_changed.waitUncancelable(io_mod.getIo(), &owner.mutex);
    }
    if (slot.worker) |worker| {
        keepLeftovers(owner.alloc, slot, worker, active);
        worker.watchTurnBegins(null);
        // A stop of a turn that never began, as when the start failed after
        // its prompt was queued, stops no later turn.
        if (slot.prompt_turn == .id) worker.forgetTurnStop(slot.prompt_turn.id);
    }
    slot.worker = null;
    slot.hosted = false;
    slot.prompt_turn = .not_queued;
    slot.work_id = null;
    owner.noteStartChange();
    owner.mutex.unlock(io_mod.getIo());
}

/// A hosted turn is about to begin on the child's own agent
/// (`execution.TurnContext.hostedTurnBegins`). The work's unread messages
/// stay counted until here: a stop or close that came first has counted them
/// and set the cancel, so the turn must not begin; otherwise the turn takes
/// them from now on, and a later stop counts none of them. The start is
/// still in flight until the worker takes the turn (`hostedTurnTaken`).
fn hostedTurnBegins(raw: *anyopaque) bool {
    const slot: *Slot = @ptrCast(@alignCast(raw));
    const owner = slot.owner;
    owner.mutex.lockUncancelable(io_mod.getIo());
    defer owner.mutex.unlock(io_mod.getIo());
    if (slot.cancel.load(.seq_cst)) return false;
    slot.begun_messages = slot.unstarted;
    slot.unstarted = 0;
    slot.metrics.clearActivity();
    // The host queues the work's prompt next: a stop until it names that
    // prompt waits for it (`hostedTurnTaken`).
    slot.prompt_turn = .queueing;
    return true;
}

/// The host built the hosted work's prompt as turn `prompt_turn_id`, and the
/// child's worker does not have it yet (`execution.TurnContext.hostedPromptNamed`):
/// from here on a stop of the work stops that turn and no other. The first
/// prompt the start builds is the work's. A stop that came while the start
/// queued it makes that turn begin stopped.
fn hostedPromptNamed(raw: *anyopaque, prompt_turn_id: u64) void {
    const slot: *Slot = @ptrCast(@alignCast(raw));
    const owner = slot.owner;
    owner.mutex.lockUncancelable(io_mod.getIo());
    defer owner.mutex.unlock(io_mod.getIo());
    if (slot.prompt_turn != .queueing) return;
    slot.prompt_turn = .{ .id = prompt_turn_id };
    const worker = slot.worker orelse return;
    if (slot.cancel.load(.seq_cst)) stopHostedTurn(slot, worker, keepOf(slot));
}

/// The child's worker took the hosted turn
/// (`execution.TurnContext.hostedTurnTaken`), so it has begun. Every start
/// names its prompt as the main loop builds it (`App.snapshotPrompt`); one
/// that did not leaves the turn no stop can name, which the trace says,
/// since a stop never cancels a turn it cannot name.
fn hostedTurnTaken(raw: *anyopaque) void {
    const slot: *Slot = @ptrCast(@alignCast(raw));
    const owner = slot.owner;
    owner.mutex.lockUncancelable(io_mod.getIo());
    defer owner.mutex.unlock(io_mod.getIo());
    slot.turn_begun = true;
    if (slot.prompt_turn == .queueing) debug_trace.logf("subagent", "hosted turn taken unnamed child={s}: a stop of the work reaches no turn", .{slot.child_id});
}

/// Whether the child's log keeps the slot's stop (D108).
fn keepOf(slot: *const Slot) worker_runtime.CancelKeep {
    return if (slot.durable_cancel.load(.seq_cst)) .kept_in_log else .not_kept;
}

/// Where a hosted work's own prompt turn is on the child's agent.
const PromptTurn = union(enum) {
    /// No prompt of the work's is queued: the start reads `cancel` before
    /// it queues one (`hostedTurnBegins`).
    not_queued,
    /// The start is building the prompt: it reads `cancel` once it names
    /// the prompt (`hostedPromptNamed`).
    queueing,
    /// The work's prompt turn.
    id: u64,
};

/// Stops the slot's turn: `.cancel` interrupts it, and `.shutdown` also ends
/// its approval waits. `durable` is a stop, a cancel, or a close of the work,
/// which the child's own log keeps, never a shutdown (D108). A plain run's
/// worker runs only this work, and its turn reads `cancel` as it begins
/// (`agent_adapter.run`). A hosted work's turn is one of the child's agent's
/// turns, so the stop reaches that turn alone (`stopHostedTurn`).
/// Call with the owner's lock held.
fn stopTurn(slot: *Slot, how: enum { cancel, shutdown }, durable: bool) void {
    // Every stop changes what a message waiting for this work's start reads,
    // a work with no worker yet too.
    slot.owner.noteStartChange();
    if (durable) {
        slot.durable_cancel.store(true, .seq_cst);
        // A plain run's child session marks its work's turn by the slot's
        // own record (`agent_adapter.watchChildCancel`).
        if (!slot.hosted) slot.turn_marks.request(slot.work_turn);
    }
    const worker = slot.worker orelse return;
    if (slot.hosted) return stopHostedTurn(slot, worker, if (durable) .kept_in_log else .not_kept);
    // So a plain run's worker asks for no mark itself.
    switch (how) {
        .cancel => worker.requestCancel(),
        .shutdown => worker.requestShutdown(),
    }
}

/// Stops a hosted work's own prompt turn, in one step under the worker's
/// lock: cancels it with every wait of it while it runs, or makes it, and no
/// other turn, begin stopped (`WorkerRuntime.stopTurn`). Before the work's
/// prompt is named, its start reads `cancel` instead
/// (`tests/tla/subagent/TurnStop.tla` StopOnlyItsTurn, StopReachesItsTurn).
/// Call with the owner's lock held.
fn stopHostedTurn(slot: *Slot, worker: *worker_runtime.WorkerRuntime, keep: worker_runtime.CancelKeep) void {
    switch (slot.prompt_turn) {
        .not_queued, .queueing => {},
        .id => |id| worker.stopTurn(id, keep),
    }
}

const RunSnapshot = struct {
    active: child_state.ActiveWork,
    instructions: []u8,
    /// The name the parent gave a persistent child, or empty for a one-off.
    name: []u8,
    /// What the child is for, or empty when it has none.
    purpose: []u8,

    fn deinit(self: *RunSnapshot, alloc: Allocator) void {
        self.active.deinit(alloc);
        if (self.instructions.len > 0) alloc.free(self.instructions);
        if (self.name.len > 0) alloc.free(self.name);
        if (self.purpose.len > 0) alloc.free(self.purpose);
        self.* = undefined;
    }
};

fn loadRunSnapshot(owner: *Owner, child_id: []const u8) !RunSnapshot {
    var lock = owner.state_store.acquireLock();
    defer lock.release();
    var registry = try owner.state_store.load(owner.alloc);
    defer registry.deinit(owner.alloc);
    const child = registry.findById(child_id) orelse return error.ChildUnavailable;
    const active = child.active orelse return error.ChildUnavailable;
    const owned_active = try active.clone(owner.alloc);
    errdefer {
        var value = owned_active;
        value.deinit(owner.alloc);
    }
    const instructions: []u8 = if (child.instructions().len == 0)
        &.{}
    else
        try owner.alloc.dupe(u8, child.instructions());
    errdefer if (instructions.len > 0) owner.alloc.free(instructions);
    const name: []u8 = if (child.agentName()) |value| try owner.alloc.dupe(u8, value) else &.{};
    errdefer if (name.len > 0) owner.alloc.free(name);
    const purpose: []u8 = if (child.purpose) |value| try owner.alloc.dupe(u8, value) else &.{};
    return .{
        .active = owned_active,
        .instructions = instructions,
        .name = name,
        .purpose = purpose,
    };
}

/// Borrows the child's durable preferences; a persisted disable stays disabled.
pub fn turnPreferencesForDurable(
    preferences: session_codec.DurableSessionPreferences,
) execution.TurnPreferences {
    return .{
        .provider = preferences.provider,
        .model = preferences.model,
        .effort = preferences.effort,
        .fast_mode = preferences.fast_mode,
        .ultrafast_mode = preferences.ultrafast_mode,
    };
}

test "resumed child turn preferences preserve explicit fast and ultrafast disable" {
    const enabled = turnPreferencesForDurable(.{
        .model = @constCast("child"),
        .effort = .auto,
        .fast_mode = true,
        .ultrafast_mode = true,
    });
    const disabled = turnPreferencesForDurable(.{
        .model = @constCast("child"),
        .effort = .auto,
        .fast_mode = false,
        .ultrafast_mode = false,
    });
    try std.testing.expect(enabled.fast_mode);
    try std.testing.expect(enabled.ultrafast_mode);
    try std.testing.expect(!disabled.fast_mode);
    try std.testing.expect(!disabled.ultrafast_mode);
}

/// A work whose turn the child's worker refused to begin, as it refuses
/// another agent's message while fx waits to restart for an upgrade: it ends
/// failed, and its report names `err` and says its messages never ran.
fn refusedStart(slot: *Slot, work_id: []u8, err: anyerror) OneOutcome {
    const messages = blk: {
        slot.owner.mutex.lockUncancelable(io_mod.getIo());
        defer slot.owner.mutex.unlock(io_mod.getIo());
        break :blk slot.begun_messages;
    };
    debug_trace.eventf("mailbox", "start_refused", .{}, "child={s} work_id={s} messages={d} error={t}", .{ slot.child_id, work_id, messages, err });
    return .{
        .work_id = work_id,
        .outcome = .failed,
        .failure = execution.failureDiagnosticValue(start_failed_code, @errorName(err)),
        .unrun_messages = messages,
    };
}

fn fallbackOutcome(alloc: Allocator, work_id: []const u8, outcome: child_state.Outcome) OneOutcome {
    return .{
        .work_id = alloc.dupe(u8, work_id) catch &.{},
        .outcome = outcome,
    };
}

/// The failure code of a child whose profile could not be loaded. Every later
/// message to it fails the same way, so a report with this code leaves the
/// child out of the idle note (`tool_host.zig` `IdleFacts`).
pub const profile_unavailable_code = "profile_unavailable";

/// What works for a child that cannot load its profile. A profile cannot be
/// given to a child that exists, so a new one is the only other way. It has no
/// final period: the report that carries the failure adds one.
const profile_next_step = "Restore the profile, or close this subagent and start a new one, which loses its conversation";

/// The outcome of a work whose admission could not be captured. When the child's
/// profile could not be loaded, the failure says so, names the profile, and
/// says what works; otherwise it names only the stage.
fn admissionFailure(owner: *Owner, work_id: []u8, child_id: []const u8, err: anyerror) OneOutcome {
    const found = owner.authority_resolver.profileFailure(owner.alloc, child_id) catch null;
    const message = found orelse return failedOutcome(work_id, "admission", err);
    defer owner.alloc.free(message);
    return .{
        .work_id = work_id,
        .outcome = .failed,
        .failure = profileUnavailableFailure(message),
    };
}

/// `profile_unavailable: <reason>; <next step>`, within the bytes a failure
/// holds. The reason is cut to leave room for the next step, which the parent
/// needs more.
fn profileUnavailableFailure(reason: []const u8) types.ModelFailureDiagnostic {
    var buffer: [types.ModelFailureDiagnostic.max_bytes]u8 = undefined;
    const room = buffer.len -| profile_unavailable_code.len -| 4 -| profile_next_step.len;
    const cut = text_utils.utf8PrefixByBytes(reason, room);
    const why = if (text_utils.isTerminalSafe(cut)) cut else "its profile could not be loaded";
    const detail = std.mem.print(&buffer, "{s}; {s}", .{ why, profile_next_step }) catch profile_next_step;
    return execution.failureDiagnosticValue(profile_unavailable_code, detail);
}

fn failedOutcome(work_id: []u8, stage: []const u8, err: anyerror) OneOutcome {
    return .{
        .work_id = work_id,
        .outcome = .failed,
        .failure = execution.failureDiagnosticValue(stage, @errorName(err)),
    };
}

/// A work whose start failed could not be ended in the registry. At some
/// stages that leaves it marked running with no slot behind it
/// (`endUnstarted`).
fn unstartedFailure(child_id: []const u8, work_id: ?[]const u8, stage: []const u8, err: anyerror) void {
    debug_trace.logf(
        "subagent",
        "failed start could not be ended child_id={s} work_id={s} stage={s} err={t}: the work may still be marked running in the registry, and the child may refuse messages until fx restarts",
        .{ child_id, work_id orelse "unknown", stage, err },
    );
}

test "an admission that failed for the child's profile names the profile, and any other names only its stage" {
    const alloc = std.testing.allocator;
    var cache: authority.ProfileCache = .{ .alloc = alloc, .roots = .{ .home = null, .workspace_root = null } };
    defer cache.deinit();
    try std.testing.expectError(error.HostAuthorityUnavailable, cache.get("kid", "reviewer", null));
    var resolver: authority.Resolver = .{ .children = undefined, .host = undefined, .profiles = &cache };
    var owner = Owner{ .alloc = alloc, .children = undefined, .state_store = undefined, .services = undefined, .authority_resolver = &resolver, .approvals = undefined };

    const named = admissionFailure(&owner, try alloc.dupe(u8, "work-1"), "kid", error.AdmissionFailed);
    defer named.deinit(alloc);
    try std.testing.expectEqual(child_state.Outcome.failed, named.outcome);
    // The reason, then what works, and no period of its own: the report that
    // carries it adds one.
    try std.testing.expectEqualStrings(
        "profile_unavailable: no profile named 'reviewer'. Profiles: agent, main; Restore the profile, or close this subagent and start a new one, which loses its conversation",
        named.failure.?.view(),
    );
    try std.testing.expect(!std.mem.endsWith(u8, named.failure.?.view(), "."));

    const plain = admissionFailure(&owner, try alloc.dupe(u8, "work-2"), "other", error.AdmissionFailed);
    defer plain.deinit(alloc);
    try std.testing.expectEqualStrings("admission: AdmissionFailed", plain.failure.?.view());
}

fn debugFailure(child_id: []const u8, stage: []const u8, err: anyerror) void {
    @import("../shared/debug_trace.zig").logf(
        "subagent",
        "managed child state update failed child_id={s} stage={s} err={s}",
        .{ child_id, stage, @errorName(err) },
    );
}

test "managed owner cancellation join wakes pending permission" {
    try testCancellationJoin(.pending, .cancel);
}

test "managed owner cancellation join stops late permission registration" {
    try testCancellationJoin(.before_permission, .cancel);
}

test "managed owner cancellation join reaches worker attached after cancellation" {
    try testCancellationJoin(.before_attachment, .cancel);
}

/// Waits until `worker` was asked to stop, on its own signal:
/// `WorkerRuntime.requestStop` sets `worker_stop_requested` under the
/// worker's lock and broadcasts `worker_cond`. It waits on the condition
/// itself, as a test may (`scripts/check-worker-wait-boundary.sh`), so it
/// stays below the file's first test.
fn waitForStopRequest(worker: *worker_runtime.WorkerRuntime) !void {
    const io = io_mod.getIo();
    const deadline = test_wait_limit.toDeadline(io);
    worker.worker_mutex.lockUncancelable(io);
    defer worker.worker_mutex.unlock(io);
    while (!worker.worker_stop_requested) {
        worker.worker_cond.waitTimeout(io, &worker.worker_mutex, deadline) catch return waitRanOut(error.StopNeverRequested, "the slot's worker was asked to stop");
    }
}

test "managed owner interrupts a turn that waits on an approval, which ends the work interrupted" {
    try testCancellationJoin(.pending, .interrupt);
}

const JoinEnd = enum { cancel, interrupt };

const CancellationJoinTest = struct {
    owner: *Owner,
    slot: *Slot,
    start: std.Io.Event = .unset,
    entered: std.Io.Event = .unset,
    permission: std.Io.Event = .unset,
    registered: std.Io.Event = .unset,
    returned: std.Io.Event = .unset,
    finish: std.Io.Event = .unset,
    turn: ?*execution.TurnContext = null,
    request_id: u64 = 0,
    decision: ?types.ToolPermissionDecision = null,
    effects: usize = 0,
    commits: usize = 0,
    /// Which call ends the turn: the parent's cancel, or the interruption
    /// of the turns that wait on an approval.
    end: JoinEnd = .cancel,
    interrupted: usize = 0,
    /// Whether the worker was asked to stop when the turn went on to ask
    /// for its permission.
    stopped_at_permission: ?bool = null,

    fn childMain(self: *@This()) void {
        self.start.waitUncancelable(io_mod.getIo());
        slotMain(self.slot);
    }

    fn joinMain(self: *@This()) void {
        switch (self.end) {
            .cancel => self.owner.stopAndJoin("child", .cancelled),
            .interrupt => self.interrupted = self.owner.interruptApprovalWaits(),
        }
    }

    fn capture(_: ?*anyopaque, alloc: Allocator, request: execution.CaptureRequest) execution.ServiceError!domain.AdmissionSnapshot {
        return domain.captureAdmission(alloc, .{
            .parent_id = request.parent_id,
            .source_id = request.source_id,
            .model = request.preferences.model,
            .effort = request.preferences.effort,
        }) catch return error.AdmissionFailed;
    }

    fn run(raw: ?*anyopaque, turn: *execution.TurnContext, _: domain.QueuedMessage, _: domain.AdmissionSnapshot, cancel: *std.atomic.Value(bool)) execution.ServiceError!execution.RunOutcome {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        self.turn = turn;
        defer {
            self.returned.set(io_mod.getIo());
            self.finish.waitUncancelable(io_mod.getIo());
        }
        const worker = turn.workerRuntime();
        worker.worker_mutex.lockUncancelable(io_mod.getIo());
        worker.worker_processing = true;
        worker.worker_mutex.unlock(io_mod.getIo());
        self.entered.set(io_mod.getIo());
        self.permission.waitUncancelable(io_mod.getIo());
        worker.worker_mutex.lockUncancelable(io_mod.getIo());
        self.stopped_at_permission = worker.worker_stop_requested;
        worker.worker_mutex.unlock(io_mod.getIo());
        var response = worker.requestPermissionBlockingObserved(
            turn.alloc,
            .{ .label = "review child action" },
            null,
            .{ .context = self, .observe_fn = observe },
        ) catch return error.ProviderFailed;
        defer response.deinit();
        self.decision = response.decision;
        if (cancel.load(.seq_cst) or worker.isCancelRequested()) return error.Cancelled;
        self.effects += 1;
        return .completed;
    }

    fn observe(raw: *anyopaque, _: *worker_runtime.WorkerRuntime, request: permission_request.PermissionRequest) error{ OutOfMemory, PermissionRegistrationFailed, PermissionCapacityExceeded }!void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        const turn = self.turn.?;
        Owner.phaseTransition(self.owner, "child", "work", .awaiting_approval) catch
            return error.PermissionRegistrationFailed;
        self.owner.approvals.registerTool("approval", "child", "parent", "work", request, .{ .id = "call-1", .name = "shell", .arguments_json = "{}" }, &.{}, turn.approval_worker_route.?, 1) catch
            return error.PermissionRegistrationFailed;
        self.request_id = request.id;
        self.registered.set(io_mod.getIo());
    }

    fn commit(raw: *anyopaque) worker_runtime.WorkerRuntime.PermissionCommitError!void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.commits += 1;
    }

    fn rescue(self: *@This()) void {
        self.owner.mutex.lockUncancelable(io_mod.getIo());
        defer self.owner.mutex.unlock(io_mod.getIo());
        self.slot.cancel.store(true, .seq_cst);
        stopTurn(self.slot, .shutdown, false);
    }

    fn wait(event: *std.Io.Event) !void {
        try event.waitTimeout(io_mod.getIo(), .{ .duration = .{
            .clock = .awake,
            .raw = .fromMilliseconds(1000),
        } });
    }
};

fn testCancellationJoin(timing: enum { pending, before_permission, before_attachment }, end: JoinEnd) !void {
    const alloc = std.testing.allocator;
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const state_store = parent.stateStore();
    {
        var registry = try child_state.Registry.init(alloc, parent.parent.id());
        defer registry.deinit(alloc);
        try registry.appendOneOff(alloc, "child", .{
            .id = @constCast("work"),
            .message = @constCast("child request"),
            .created_at_ms = 1,
        });
        try state_store.save(alloc, registry);
    }
    var approvals = approval_registry.Registry{ .alloc = alloc };
    defer approvals.deinit();
    var owner = Owner{
        .alloc = alloc,
        .children = &parent.children,
        .state_store = state_store,
        .services = undefined,
        .authority_resolver = undefined,
        .approvals = &approvals,
    };
    defer owner.deinit();
    const slot = try alloc.create(Slot);
    slot.* = .{ .owner = &owner, .child_id = try alloc.dupe(u8, "child") };
    try owner.slots.append(alloc, slot);
    var fixture = CancellationJoinTest{ .owner = &owner, .slot = slot, .end = end };
    owner.services = .{ .context = &fixture, .capture_fn = CancellationJoinTest.capture, .run_fn = CancellationJoinTest.run };
    slot.thread = try std.Thread.spawn(.{}, CancellationJoinTest.childMain, .{&fixture});
    // Release every gate and stop the real worker even when an assertion fails.
    errdefer {
        fixture.start.set(io_mod.getIo());
        fixture.permission.set(io_mod.getIo());
        fixture.finish.set(io_mod.getIo());
    }
    if (timing != .before_attachment) {
        fixture.start.set(io_mod.getIo());
        try CancellationJoinTest.wait(&fixture.entered);
    }
    if (timing == .pending) {
        fixture.permission.set(io_mod.getIo());
        try CancellationJoinTest.wait(&fixture.registered);
    }
    var rescued = false;
    {
        const joiner = try std.Thread.spawn(.{}, CancellationJoinTest.joinMain, .{&fixture});
        var route_pinned = false;
        const route = workerRoute(slot);
        defer joiner.join();
        defer {
            fixture.rescue();
            fixture.start.set(io_mod.getIo());
            fixture.permission.set(io_mod.getIo());
            fixture.finish.set(io_mod.getIo());
            if (route_pinned) route.release_fn(route.context);
        }
        // The stop sets the cancel and moves the owner's count of start
        // changes before it asks the worker to stop, so a wait on that count
        // could let the permission go first. Before its attachment the work
        // has no worker: it reads the cancel as it attaches.
        if (timing == .before_attachment) try waitForCancel(slot) else try waitForStopRequest(fixture.turn.?.workerRuntime());
        fixture.start.set(io_mod.getIo());
        try CancellationJoinTest.wait(&fixture.entered);
        route_pinned = route.pin_fn(route.context);
        try std.testing.expect(route_pinned);
        fixture.permission.set(io_mod.getIo());
        // Rescue blocked permission waits so regressions fail instead of hanging.
        rescued = if (CancellationJoinTest.wait(&fixture.returned)) |_| false else |_| blk: {
            fixture.rescue();
            try CancellationJoinTest.wait(&fixture.returned);
            break :blk true;
        };
        try std.testing.expectEqual(@as(?types.ToolPermissionDecision, .deny), fixture.decision);
        // In `.pending` the turn asked before the stop. In the other timings
        // the test lets the permission go only after the stop, so the turn
        // must meet the stop's request when it asks.
        if (timing != .pending) try std.testing.expectEqual(@as(?bool, true), fixture.stopped_at_permission);
        for ([_]types.ToolPermissionDecision{ .once, .deny }) |decision| {
            try std.testing.expectEqual(worker_runtime.PermissionSubmissionResult.no_pending, try route.submit_fn(
                route.context,
                fixture.request_id,
                permission_request.OwnedPermissionResponse.init(alloc, decision, null),
                .{ .context = &fixture, .commit_fn = CancellationJoinTest.commit },
            ));
        }
        try std.testing.expectEqual(@as(usize, 0), fixture.commits);
        try std.testing.expectEqual(end == .interrupt, slot.shutdown.load(.seq_cst));
        try CancellationJoinTest.wait(&fixture.registered);
        fixture.finish.set(io_mod.getIo());
        // Detach invalidates the approval, but cannot release the worker while pinned.
        {
            const io = io_mod.getIo();
            const deadline = test_wait_limit.toDeadline(io);
            approvals.mutex.lockUncancelable(io);
            defer approvals.mutex.unlock(io);
            while (approvals.bindings.items.len != 0) {
                approvals.pending_changed.waitTimeout(io, &approvals.mutex, deadline) catch return waitRanOut(error.ApprovalNeverInvalidated, "the detach invalidated the approval");
            }
        }
        owner.mutex.lockUncancelable(io_mod.getIo());
        const retained = slot.worker != null and slot.route_refs.load(.seq_cst) == 1 and slot.completion == .running;
        owner.mutex.unlock(io_mod.getIo());
        try std.testing.expect(retained);
    }
    try std.testing.expectEqual(@as(usize, 0), fixture.effects);
    try std.testing.expectEqual(@as(usize, 0), owner.slots.items.len);
    const observation = try owner.observe("child");
    try std.testing.expectEqual(if (end == .interrupt) child_state.Outcome.interrupted else child_state.Outcome.cancelled, observation.outcome.?);
    try std.testing.expectEqual(if (end == .interrupt) @as(usize, 1) else 0, fixture.interrupted);
    try std.testing.expect(observation.failure == null);
    var pending = try approvals.firstPendingForChild(alloc, "child");
    defer if (pending) |*request| request.deinit(alloc);
    try std.testing.expect(pending == null);
    try std.testing.expectEqual(false, rescued);
}

// The owner's copy of a leftover can fail. Then no list holds the message, so the
// slot counts it as lost, and a stop or the end still has the count to report.
test "a leftover the owner cannot keep is counted as lost" {
    const alloc = testing_allocator.no_resize;
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
        var receipt = worker_runtime.SteeringReceipt{ .operation_id = "op-8" };
        var approvals = approval_registry.Registry{ .alloc = alloc };
        defer approvals.deinit();
        var owner = Owner{
            .alloc = failing.allocator(),
            .children = undefined,
            .state_store = undefined,
            .services = undefined,
            .authority_resolver = undefined,
            .approvals = &approvals,
        };
        var worker = worker_runtime.WorkerRuntime{};
        defer worker.deinit(alloc);
        try std.testing.expect(worker.beginDirectProcessing(1));
        const steering = worker_runtime.QueuedPrompt{
            .prompt = try alloc.dupe(u8, "from the parent"),
            .images = &.{},
            .model = &.{},
            .api_key = &.{},
            .permission_mode = .ask,
            .history = &.{},
            .grants = &.{},
            .steering_receipt = &receipt,
            .author = .parent,
        };
        try std.testing.expect(try worker.admitActiveSteering(alloc, steering));

        var slot = Slot{
            .owner = &owner,
            .child_id = try alloc.dupe(u8, "child"),
            .worker = &worker,
        };
        defer alloc.free(slot.child_id);
        defer {
            for (slot.leftovers.items) |*work| work.deinit(failing.allocator());
            slot.leftovers.deinit(failing.allocator());
        }
        const active = child_state.ActiveWork{ .id = @constCast("work"), .message = @constCast(""), .created_at_ms = 0 };
        detachWorker(&slot, &active);
        try std.testing.expectEqual(@as(usize, 1), slot.leftovers.items.len + slot.leftovers_lost);
        if (!failing.has_induced_failure) break;
    }
}

test "worker detach invalidates approval routes before worker deinit" {
    const alloc = std.testing.allocator;
    var approvals = approval_registry.Registry{ .alloc = alloc };
    defer approvals.deinit();
    var owner = Owner{
        .alloc = alloc,
        .children = undefined,
        .state_store = undefined,
        .services = undefined,
        .authority_resolver = undefined,
        .approvals = &approvals,
    };
    var worker = worker_runtime.WorkerRuntime{};
    defer worker.deinit(alloc);
    worker.worker_processing = true;
    worker.pending_permission_waiting = true;
    worker.pending_permission_request_shared =
        try permission_request.OwnedPermissionRequest.dupe(
            alloc,
            .{ .id = 9, .label = "review" },
        );
    var slot = Slot{
        .owner = &owner,
        .child_id = try alloc.dupe(u8, "child"),
        .worker = &worker,
    };
    defer alloc.free(slot.child_id);
    const route = workerRoute(&slot);
    try approvals.registerTool(
        "approval",
        "child",
        "root",
        "work",
        .{ .id = 9, .label = "review" },
        .{ .id = "call-1", .name = "shell", .arguments_json = "{}" },
        &.{},
        route,
        1,
    );

    const active = child_state.ActiveWork{ .id = @constCast("work"), .message = @constCast(""), .created_at_ms = 0 };
    detachWorker(&slot, &active);
    try std.testing.expect(slot.worker == null);
    var pending = try approvals.firstPendingForChild(alloc, "child");
    defer if (pending) |*request| request.deinit(alloc);
    try std.testing.expect(pending == null);
    try std.testing.expectEqual(
        worker_runtime.PermissionSubmissionResult.no_pending,
        try route.submit_fn(
            route.context,
            9,
            permission_request.OwnedPermissionResponse.init(alloc, .deny, null),
            null,
        ),
    );
}

const ContinueSlotTest = struct {
    alloc: Allocator,
    owner: *Owner,
    cancel_run: bool = false,
    runs: usize = 0,
    continues: [2]bool = .{ false, false },
    contents: [2][]u8 = .{ &.{}, &.{} },
    ends: [2]WorkEndSummary = .{ .{}, .{} },
    end_count: usize = 0,

    const WorkEndSummary = struct {
        report_owed: bool = false,
        end: child_state.EndFacts = .{},
    };

    fn deinit(self: *ContinueSlotTest) void {
        for (self.contents) |text| {
            if (text.len > 0) self.alloc.free(text);
        }
    }

    fn capture(_: ?*anyopaque, alloc: Allocator, request: execution.CaptureRequest) execution.ServiceError!domain.AdmissionSnapshot {
        return domain.captureAdmission(alloc, .{
            .parent_id = request.parent_id,
            .source_id = request.source_id,
            .model = request.preferences.model,
            .effort = request.preferences.effort,
        }) catch return error.AdmissionFailed;
    }

    fn run(raw: ?*anyopaque, _: *execution.TurnContext, message: domain.QueuedMessage, _: domain.AdmissionSnapshot, _: *std.atomic.Value(bool)) execution.ServiceError!execution.RunOutcome {
        const self: *ContinueSlotTest = @ptrCast(@alignCast(raw.?));
        const index = self.runs;
        self.runs += 1;
        if (index < 2) {
            self.continues[index] = message.continues_yielded;
            self.contents[index] = if (message.content.len == 0)
                &.{}
            else
                try self.alloc.dupe(u8, message.content);
        }
        if (self.cancel_run) {
            self.owner.noteUserStop("child");
            return error.Cancelled;
        }
        return .completed;
    }

    fn ended(raw: *anyopaque, end: WorkEnd) bool {
        const self: *ContinueSlotTest = @ptrCast(@alignCast(raw));
        const index = self.end_count;
        self.end_count += 1;
        if (index < 2) {
            self.ends[index] = .{ .report_owed = end.report_owed, .end = end.end };
        }
        if (index == 0 and !self.cancel_run) {
            var lock = self.owner.state_store.acquireLock();
            defer lock.release();
            var registry = self.owner.state_store.load(self.alloc) catch return false;
            defer registry.deinit(self.alloc);
            _ = registry.startPersistentWork(self.alloc, "reviewer", null, .{
                .id = @constCast("work-2"),
                .message = @constCast("follow up"),
                .created_at_ms = 2,
            }) catch return false;
            self.owner.state_store.save(self.alloc, registry) catch return false;
            self.owner.markNext(end.child_id, 1);
            return true;
        }
        self.owner.markEnding(end.child_id);
        return false;
    }
};

test "continue mode sets continues_yielded with empty content once, preserves started_by, and clears for next work" {
    const alloc = std.testing.allocator;
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const state_store = parent.stateStore();
    {
        var registry = try child_state.Registry.init(alloc, parent.parent.id());
        defer registry.deinit(alloc);
        try registry.appendPersistent(alloc, "child", "reviewer", "", .{
            .id = @constCast("work-1"),
            .message = @constCast("should stay hidden"),
            .created_at_ms = 1,
            .started_by = .user,
        });
        try state_store.save(alloc, registry);
    }
    var approvals = approval_registry.Registry{ .alloc = alloc };
    defer approvals.deinit();
    var cache: authority.ProfileCache = .{ .alloc = alloc, .roots = .{ .home = null, .workspace_root = null } };
    defer cache.deinit();
    var resolver: authority.Resolver = .{ .children = &parent.children, .host = undefined, .profiles = &cache };
    var owner = Owner{
        .alloc = alloc,
        .children = &parent.children,
        .state_store = state_store,
        .services = undefined,
        .authority_resolver = &resolver,
        .approvals = &approvals,
    };
    defer owner.deinit();
    var fixture = ContinueSlotTest{ .alloc = alloc, .owner = &owner };
    defer fixture.deinit();
    owner.services = .{ .context = &fixture, .capture_fn = ContinueSlotTest.capture, .run_fn = ContinueSlotTest.run };
    owner.on_end = .{ .context = &fixture, .end_fn = ContinueSlotTest.ended };

    try owner.startContinue("child");
    try waitForSlotEnd(&owner, "child");

    try std.testing.expectEqual(@as(usize, 2), fixture.runs);
    try std.testing.expect(fixture.continues[0]);
    try std.testing.expectEqualStrings("", fixture.contents[0]);
    try std.testing.expect(!fixture.continues[1]);
    try std.testing.expectEqualStrings("follow up", fixture.contents[1]);
    try std.testing.expectEqual(@as(usize, 2), fixture.end_count);
    try std.testing.expectEqual(reports.StartedBy.user, fixture.ends[0].end.started_by);
    try std.testing.expect(!fixture.ends[0].report_owed);
    try std.testing.expectEqual(reports.StartedBy.parent, fixture.ends[1].end.started_by);
    try std.testing.expect(fixture.ends[1].report_owed);
}

test "slotMain records user starter and user_stop cause when user-started continuation cancels" {
    const alloc = std.testing.allocator;
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const state_store = parent.stateStore();
    {
        var registry = try child_state.Registry.init(alloc, parent.parent.id());
        defer registry.deinit(alloc);
        try registry.appendPersistent(alloc, "child", "reviewer", "", .{
            .id = @constCast("work-1"),
            .message = @constCast(""),
            .created_at_ms = 1,
            .started_by = .user,
        });
        try registry.setReportRule("child", .every_turn);
        try state_store.save(alloc, registry);
    }
    var approvals = approval_registry.Registry{ .alloc = alloc };
    defer approvals.deinit();
    var cache: authority.ProfileCache = .{ .alloc = alloc, .roots = .{ .home = null, .workspace_root = null } };
    defer cache.deinit();
    var resolver: authority.Resolver = .{ .children = &parent.children, .host = undefined, .profiles = &cache };
    var owner = Owner{
        .alloc = alloc,
        .children = &parent.children,
        .state_store = state_store,
        .services = undefined,
        .authority_resolver = &resolver,
        .approvals = &approvals,
    };
    defer owner.deinit();
    var fixture = ContinueSlotTest{ .alloc = alloc, .owner = &owner, .cancel_run = true };
    defer fixture.deinit();
    owner.services = .{ .context = &fixture, .capture_fn = ContinueSlotTest.capture, .run_fn = ContinueSlotTest.run };
    owner.on_end = .{ .context = &fixture, .end_fn = ContinueSlotTest.ended };

    try owner.startContinue("child");
    try waitForSlotEnd(&owner, "child");

    try std.testing.expectEqual(@as(usize, 1), fixture.end_count);
    try std.testing.expect(fixture.ends[0].report_owed);
    try std.testing.expectEqual(child_state.EndFacts{ .started_by = .user, .cause = .user_stop }, fixture.ends[0].end);
}

test "an approval resolution does not wait for the owner's lock a stop holds" {
    const alloc = std.testing.allocator;
    var approvals = approval_registry.Registry{ .alloc = alloc };
    defer approvals.deinit();
    var owner = Owner{
        .alloc = alloc,
        .children = undefined,
        .state_store = undefined,
        .services = undefined,
        .authority_resolver = undefined,
        .approvals = &approvals,
    };
    const slot = try alloc.create(Slot);
    defer alloc.destroy(slot);
    slot.* = .{ .owner = &owner, .child_id = try alloc.dupe(u8, "child-1") };
    defer alloc.free(slot.child_id);
    const Submit = struct {
        fn submit(
            _: *anyopaque,
            _: u64,
            _: permission_request.OwnedPermissionResponse,
            _: ?worker_runtime.WorkerRuntime.PermissionCommit,
        ) worker_runtime.WorkerRuntime.PermissionCommitError!worker_runtime.PermissionSubmissionResult {
            return .accepted;
        }

        fn cancel(_: *anyopaque) void {}

        fn release(_: *anyopaque) void {}
    };
    var route = workerRoute(slot);
    route.submit_fn = Submit.submit;
    route.cancel_fn = Submit.cancel;
    // `release` takes the owner's lock by design, to wake `detachWorker`; this
    // test measures the pin, which must not take it, so release is recorded
    // without the lock.
    route.release_fn = Submit.release;
    try approvals.registerTool(
        "approval-1",
        "child-1",
        "root",
        "work-1",
        .{ .id = 7, .label = "Allow?" },
        .{ .id = "call-1", .name = "shell", .arguments_json = "{}" },
        &.{},
        route,
        1,
    );
    const Runner = struct {
        fn run(app: *approval_registry.Registry, done: *std.Io.Event) void {
            _ = app.resolve("approval-1", "child-1", .once, null, 0) catch {
                // The decision is not what this test reads.
            };
            done.set(io_mod.getIo());
        }
    };
    // A stop or close holds this lock and waits for the child's worker; a note
    // holds the child's worker and waits for the registry. Resolution holds the
    // registry, so its pin must not want this lock too (worker -> registry ->
    // owner -> worker). It fails the deadline here instead of hanging.
    var done: std.Io.Event = .unset;
    owner.mutex.lockUncancelable(io_mod.getIo());
    const thread = try std.Thread.spawn(.{}, Runner.run, .{ &approvals, &done });
    const resolved = if (done.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } })) |_| true else |_| false;
    owner.mutex.unlock(io_mod.getIo());
    thread.join();
    try std.testing.expect(resolved);
}

test "invalidateChild cancels the child's worker without the registry held" {
    const alloc = std.testing.allocator;
    var approvals = approval_registry.Registry{ .alloc = alloc };
    defer approvals.deinit();
    var owner = Owner{
        .alloc = alloc,
        .children = undefined,
        .state_store = undefined,
        .services = undefined,
        .authority_resolver = undefined,
        .approvals = &approvals,
    };
    const slot = try alloc.create(Slot);
    defer alloc.destroy(slot);
    slot.* = .{ .owner = &owner, .child_id = try alloc.dupe(u8, "child-1") };
    defer alloc.free(slot.child_id);
    const Route = struct {
        slot: *Slot,
        entered: *std.Io.Event,

        fn submit(
            _: *anyopaque,
            _: u64,
            _: permission_request.OwnedPermissionResponse,
            _: ?worker_runtime.WorkerRuntime.PermissionCommit,
        ) worker_runtime.WorkerRuntime.PermissionCommitError!worker_runtime.PermissionSubmissionResult {
            return .accepted;
        }

        fn cancel(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.entered.set(io_mod.getIo());
            // Blocks on the owner's mutex, which the test holds as a stop does.
            cancelWorkerApproval(self.slot);
        }

        fn pin(raw: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return pinWorkerRoute(self.slot);
        }

        fn release(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            releaseWorkerRoute(self.slot);
        }
    };
    var entered: std.Io.Event = .unset;
    var route_owner = Route{ .slot = slot, .entered = &entered };
    const route = approval_registry.WorkerRoute{
        .context = &route_owner,
        .submit_fn = Route.submit,
        .cancel_fn = Route.cancel,
        .pin_fn = Route.pin,
        .release_fn = Route.release,
    };
    try approvals.registerTool(
        "approval-1",
        "child-1",
        "root",
        "work-1",
        .{ .id = 7, .label = "Allow?" },
        .{ .id = "call-1", .name = "shell", .arguments_json = "{}" },
        &.{},
        route,
        1,
    );
    const Invalidate = struct {
        fn run(app: *approval_registry.Registry, done: *std.Io.Event) void {
            _ = app.invalidateChild("child-1") catch {
                // The count is not what this test reads.
            };
            done.set(io_mod.getIo());
        }
    };
    const Note = struct {
        fn run(app: *approval_registry.Registry, done: *std.Io.Event) void {
            app.markNoted("approval-1");
            done.set(io_mod.getIo());
        }
    };
    var invalidated: std.Io.Event = .unset;
    var noted: std.Io.Event = .unset;
    owner.mutex.lockUncancelable(io_mod.getIo());
    const invalidator = try std.Thread.spawn(.{}, Invalidate.run, .{ &approvals, &invalidated });
    // Deterministic: the cancel is inside the invalidation, blocked on the lock.
    try entered.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    const noter = try std.Thread.spawn(.{}, Note.run, .{ &approvals, &noted });
    const note_finished = if (noted.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } })) |_| true else |_| false;
    owner.mutex.unlock(io_mod.getIo());
    invalidator.join();
    noter.join();
    // A registry-only call had to wait for a worker cancel that waits for the
    // owner's lock: the invalidation held the registry across it.
    try std.testing.expect(note_finished);
}

test "a resolution completes while the route closes and reopens" {
    const alloc = std.testing.allocator;
    var approvals = approval_registry.Registry{ .alloc = alloc };
    defer approvals.deinit();
    var owner = Owner{
        .alloc = alloc,
        .children = undefined,
        .state_store = undefined,
        .services = undefined,
        .authority_resolver = undefined,
        .approvals = &approvals,
    };
    const slot = try alloc.create(Slot);
    defer alloc.destroy(slot);
    slot.* = .{ .owner = &owner, .child_id = try alloc.dupe(u8, "child-1") };
    defer alloc.free(slot.child_id);
    const Route = struct {
        slot: *Slot,

        fn submit(
            _: *anyopaque,
            _: u64,
            _: permission_request.OwnedPermissionResponse,
            _: ?worker_runtime.WorkerRuntime.PermissionCommit,
        ) worker_runtime.WorkerRuntime.PermissionCommitError!worker_runtime.PermissionSubmissionResult {
            return .accepted;
        }

        fn cancel(_: *anyopaque) void {}

        fn pin(raw: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return pinWorkerRoute(self.slot);
        }

        fn release(_: *anyopaque) void {}
    };
    var route_owner = Route{ .slot = slot };
    const route = approval_registry.WorkerRoute{
        .context = &route_owner,
        .submit_fn = Route.submit,
        .cancel_fn = Route.cancel,
        .pin_fn = Route.pin,
        .release_fn = Route.release,
    };
    var done: std.Io.Event = .unset;
    var stop = std.atomic.Value(bool).init(false);
    const Rounds = struct {
        fn run(app: *approval_registry.Registry, route_value: approval_registry.WorkerRoute, finished: *std.Io.Event) void {
            var index: usize = 0;
            while (index < 2000) : (index += 1) {
                var buffer: [32]u8 = undefined;
                const id = std.mem.print(&buffer, "approval-{d}", .{index}) catch break;
                app.registerTool(id, "child-1", "root", "work-1", .{ .id = 7, .label = "Allow?" }, .{ .id = "call-1", .name = "shell", .arguments_json = "{}" }, &.{}, route_value, 1) catch break;
                _ = app.resolve(id, "child-1", .once, null, 0) catch {
                    // The decision is not what this test reads.
                };
            }
            finished.set(io_mod.getIo());
        }
    };
    const Toggle = struct {
        fn run(slot_value: *Slot, stopped: *std.atomic.Value(bool)) void {
            while (!stopped.load(.seq_cst)) {
                slot_value.route_closed.store(true, .seq_cst);
                slot_value.route_closed.store(false, .seq_cst);
            }
        }
    };
    // A stop holds the owner's lock; with a give-back under that lock, a
    // resolution that read an open route and found it closed after incrementing
    // would stall here.
    owner.mutex.lockUncancelable(io_mod.getIo());
    const toggler = try std.Thread.spawn(.{}, Toggle.run, .{ slot, &stop });
    const resolver = try std.Thread.spawn(.{}, Rounds.run, .{ &approvals, route, &done });
    const finished = if (done.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(10) } })) |_| true else |_| false;
    stop.store(true, .seq_cst);
    owner.mutex.unlock(io_mod.getIo());
    toggler.join();
    resolver.join();
    try std.testing.expect(finished);
}

test "phaseTransition is a no-op when child is already in the target phase" {
    const alloc = std.testing.allocator;
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const store = parent.stateStore();
    var registry = try child_state.Registry.init(alloc, parent.parent.id());
    defer registry.deinit(alloc);
    try registry.appendPersistent(alloc, "child", "reviewer", "", .{
        .id = @constCast("work-1"),
        .message = @constCast("check"),
        .created_at_ms = 1,
    });
    try store.save(alloc, registry);
    const gen_initial = registry.generation;

    var owner = Owner{
        .alloc = alloc,
        .children = &parent.children,
        .state_store = store,
        .services = undefined,
        .authority_resolver = undefined,
        .approvals = undefined,
    };
    defer owner.deinit();

    try Owner.phaseTransition(&owner, "child", "work-1", .running);
    {
        var after_same = try store.load(alloc);
        defer after_same.deinit(alloc);
        try std.testing.expectEqual(gen_initial, after_same.generation);
        try std.testing.expectEqual(child_state.Phase.running, after_same.findById("child").?.phase);
    }

    try Owner.phaseTransition(&owner, "child", "work-1", .awaiting_approval);
    {
        var after_change = try store.load(alloc);
        defer after_change.deinit(alloc);
        try std.testing.expectEqual(gen_initial + 1, after_change.generation);
        try std.testing.expectEqual(child_state.Phase.awaiting_approval, after_change.findById("child").?.phase);
    }

    try Owner.phaseTransition(&owner, "child", "work-1", .awaiting_approval);
    {
        var after_repeat = try store.load(alloc);
        defer after_repeat.deinit(alloc);
        try std.testing.expectEqual(gen_initial + 1, after_repeat.generation);
        try std.testing.expectEqual(child_state.Phase.awaiting_approval, after_repeat.findById("child").?.phase);
    }
}

test "reapCompletedLocked covers edge cases, sequential, parallel burst, concurrency, and seeded fuzz" {
    const H = struct {
        const published_ok: @FieldType(Slot, "completion") = .{ .published = .{ .phase = .finished, .outcome = .completed } };

        fn appendSyntheticSlot(owner: *Owner, child_id: []const u8, completion: @FieldType(Slot, "completion"), waiters: usize) !*Slot {
            const slot = try owner.alloc.create(Slot);
            errdefer owner.alloc.destroy(slot);
            slot.* = .{ .owner = owner, .child_id = try owner.alloc.dupe(u8, child_id), .completion = completion, .waiters = waiters };
            errdefer owner.alloc.free(slot.child_id);
            try owner.slots.append(owner.alloc, slot);
            return slot;
        }

        fn slotCounts(owner: *Owner) struct { total: usize, settled_free: usize } {
            owner.mutex.lockUncancelable(io_mod.getIo());
            defer owner.mutex.unlock(io_mod.getIo());
            var settled_free: usize = 0;
            for (owner.slots.items) |slot| {
                if (slot.completion != .running and slot.waiters == 0) settled_free += 1;
            }
            return .{ .total = owner.slots.items.len, .settled_free = settled_free };
        }

        fn waitAllSlotsSettled(owner: *Owner) !usize {
            const io = io_mod.getIo();
            const deadline = test_wait_limit.toDeadline(io);
            owner.mutex.lockUncancelable(io);
            defer owner.mutex.unlock(io);
            while (true) {
                var any_running = false;
                for (owner.slots.items) |slot| {
                    if (slot.completion == .running) {
                        any_running = true;
                        break;
                    }
                }
                if (!any_running) return owner.slots.items.len;
                owner.waiters_changed.waitTimeout(io, &owner.mutex, deadline) catch
                    return waitRanOut(error.SlotNeverEnded, "all slots settled");
            }
        }

        fn expectUniqueReapedTrace(text: []const u8, prefix: []const u8, seen: []bool, expected_remaining: []const u8) !void {
            @memset(seen, false);
            var count: usize = 0;
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |line| {
                const marker = std.mem.find(u8, line, "event=slot_reaped") orelse continue;
                const key = "child_id=";
                const pos = std.mem.find(u8, line[marker..], key) orelse return error.MissingChildId;
                const val = line[marker + pos + key.len ..];
                var end: usize = 0;
                while (end < val.len and val[end] != ' ' and val[end] != '\r') : (end += 1) {}
                const id = val[0..end];
                try std.testing.expect(std.mem.startsWith(u8, id, prefix));
                const idx = try std.fmt.parseInt(usize, id[prefix.len..], 10);
                try std.testing.expect(idx < seen.len);
                try std.testing.expect(!seen[idx]);
                seen[idx] = true;
                count += 1;
            }
            try std.testing.expectEqual(seen.len - 1, count);
            try std.testing.expect(std.mem.startsWith(u8, expected_remaining, prefix));
            const rem_idx = try std.fmt.parseInt(usize, expected_remaining[prefix.len..], 10);
            try std.testing.expect(!seen[rem_idx]);
        }

        const Fixture = struct {
            alloc: Allocator,
            parent: child_state.TestParent,
            approvals: approval_registry.Registry,
            cache: authority.ProfileCache,
            resolver: authority.Resolver,
            owner: Owner,
            owner_deinited: bool = false,
            gate_enabled: bool = false,
            gate: std.Io.Event = .unset,
            started: std.atomic.Value(usize) = .init(0),
            target_started: usize = 0,
            all_started: std.Io.Event = .unset,
            check_settled_on_run: bool = false,
            saw_settled_during_run: std.atomic.Value(usize) = .init(0),
            work_seq: std.atomic.Value(usize) = .init(1),

            fn init(self: *Fixture, alloc: Allocator) !void {
                _ = io_mod.getIo();
                self.alloc = alloc;
                try self.parent.init(alloc);
                errdefer self.parent.deinit();
                self.approvals = .{ .alloc = alloc };
                self.cache = .{ .alloc = alloc, .roots = .{ .home = null, .workspace_root = null } };
                self.resolver = .{ .children = &self.parent.children, .host = undefined, .profiles = &self.cache };
                self.owner = .{
                    .alloc = alloc,
                    .children = &self.parent.children,
                    .state_store = self.parent.stateStore(),
                    .services = .{ .context = self, .capture_fn = ContinueSlotTest.capture, .run_fn = run },
                    .on_end = .{ .context = self, .end_fn = ended },
                    .authority_resolver = &self.resolver,
                    .approvals = &self.approvals,
                };
                self.owner_deinited = false;
                self.gate_enabled = false;
                self.gate = .unset;
                self.started = .init(0);
                self.target_started = 0;
                self.all_started = .unset;
                self.check_settled_on_run = false;
                self.saw_settled_during_run = .init(0);
                self.work_seq = .init(1);
                var registry = try child_state.Registry.init(alloc, self.parent.parent.id());
                defer registry.deinit(alloc);
                try self.owner.state_store.save(alloc, registry);
            }

            fn deinit(self: *Fixture) void {
                self.gate.set(io_mod.getIo());
                if (!self.owner_deinited) {
                    self.owner.deinit();
                    self.owner_deinited = true;
                }
                self.cache.deinit();
                self.approvals.deinit();
                self.parent.deinit();
            }

            fn armGate(self: *Fixture, target: usize) void {
                self.gate_enabled = true;
                self.gate = .unset;
                self.started.store(0, .seq_cst);
                self.target_started = target;
                self.all_started = .unset;
            }

            fn startChild(self: *Fixture, child_id: []const u8) !void {
                const seq = self.work_seq.fetchAdd(1, .seq_cst);
                var work_buf: [32]u8 = undefined;
                const work_id = try std.mem.print(&work_buf, "work-{d}", .{seq});
                {
                    var lock = self.owner.state_store.acquireLock();
                    defer lock.release();
                    var registry = try self.owner.state_store.load(self.alloc);
                    defer registry.deinit(self.alloc);
                    const work: child_state.ActiveWork = .{
                        .id = @constCast(work_id),
                        .message = @constCast("ping"),
                        .created_at_ms = @intCast(seq),
                    };
                    if (registry.findById(child_id)) |existing| {
                        if (existing.active == null) {
                            _ = try registry.startPersistentWork(self.alloc, child_id, null, work);
                        }
                    } else {
                        try registry.appendPersistent(self.alloc, child_id, child_id, "", work);
                    }
                    try self.owner.state_store.save(self.alloc, registry);
                }
                try self.owner.start(child_id, 0);
            }

            fn run(raw: ?*anyopaque, _: *execution.TurnContext, _: domain.QueuedMessage, _: domain.AdmissionSnapshot, cancel: *std.atomic.Value(bool)) execution.ServiceError!execution.RunOutcome {
                const self: *Fixture = @ptrCast(@alignCast(raw.?));
                if (self.check_settled_on_run) {
                    const counts = slotCounts(&self.owner);
                    if (counts.settled_free > 0) _ = self.saw_settled_during_run.fetchAdd(counts.settled_free, .seq_cst);
                }
                const count = self.started.fetchAdd(1, .seq_cst) + 1;
                if (self.target_started > 0 and count >= self.target_started) self.all_started.set(io_mod.getIo());
                if (self.gate_enabled and !cancel.load(.seq_cst)) self.gate.waitUncancelable(io_mod.getIo());
                return if (cancel.load(.seq_cst)) error.Cancelled else .completed;
            }

            fn ended(raw: *anyopaque, end: WorkEnd) bool {
                const self: *Fixture = @ptrCast(@alignCast(raw));
                self.owner.markEnding(end.child_id);
                return false;
            }
        };

        fn edgeCases() !void {
            _ = io_mod.getIo();
            const alloc = std.testing.allocator;
            var owner = Owner{
                .alloc = alloc,
                .children = undefined,
                .state_store = undefined,
                .services = undefined,
                .authority_resolver = undefined,
                .approvals = undefined,
            };
            defer owner.deinit();

            var batch: [4]*Slot = undefined;
            var empty: [0]*Slot = .{};
            owner.mutex.lockUncancelable(io_mod.getIo());
            try std.testing.expectEqual(@as(usize, 0), owner.takeCompletedBatchLocked(&batch));
            _ = try appendSyntheticSlot(&owner, "a", published_ok, 0);
            try std.testing.expectEqual(@as(usize, 0), owner.takeCompletedBatchLocked(&empty));
            try std.testing.expectEqual(@as(usize, 1), owner.slots.items.len);
            owner.mutex.unlock(io_mod.getIo());

            // startSlot reaps dead slots even when ThreadSpawnFailed is injected.
            {
                owner.mutex.lockUncancelable(io_mod.getIo());
                _ = try appendSyntheticSlot(&owner, "b", published_ok, 0);
                _ = try appendSyntheticSlot(&owner, "c", published_ok, 0);
                owner.mutex.unlock(io_mod.getIo());
                start_test_controls.test_fail_spawn = true;
                defer start_test_controls.test_fail_spawn = false;
                try std.testing.expectError(error.ThreadSpawnFailed, owner.start("new-child", 0));
                try std.testing.expectEqual(@as(usize, 0), slotCounts(&owner).total);
            }

            // Settled slot with waiters == 1 is skipped by reapCompletedLocked and freed by stopAndJoin.
            {
                var hold: std.Io.Event = .unset;
                const Hold = struct {
                    fn main(ev: *std.Io.Event) void {
                        ev.waitUncancelable(io_mod.getIo());
                    }
                    fn join(o: *Owner) void {
                        o.stopAndJoin("held", .cancelled);
                    }
                };
                const held_slot = try appendSyntheticSlot(&owner, "held", published_ok, 0);
                _ = try appendSyntheticSlot(&owner, "free", published_ok, 0);
                held_slot.thread = try std.Thread.spawn(.{}, Hold.main, .{&hold});
                const joiner = try std.Thread.spawn(.{}, Hold.join, .{&owner});
                errdefer {
                    hold.set(io_mod.getIo());
                    joiner.join();
                }
                const io = io_mod.getIo();
                const deadline = test_wait_limit.toDeadline(io);
                owner.mutex.lockUncancelable(io);
                while (held_slot.waiters == 0) {
                    owner.waiters_changed.waitTimeout(io, &owner.mutex, deadline) catch return error.WaiterNeverArrived;
                }
                owner.reapCompletedLocked();
                const remaining_len = owner.slots.items.len;
                const remaining_held = remaining_len == 1 and std.mem.eql(u8, owner.slots.items[0].child_id, "held");
                owner.mutex.unlock(io);
                try std.testing.expectEqual(@as(usize, 1), remaining_len);
                try std.testing.expect(remaining_held);
                hold.set(io);
                joiner.join();
                try std.testing.expectEqual(@as(usize, 0), slotCounts(&owner).total);
            }

            // Closed owner does not reap settled slots.
            owner.mutex.lockUncancelable(io_mod.getIo());
            _ = try appendSyntheticSlot(&owner, "after-close", published_ok, 0);
            owner.closed = true;
            owner.reapCompletedLocked();
            const after_close = owner.slots.items.len;
            owner.mutex.unlock(io_mod.getIo());
            try std.testing.expectEqual(@as(usize, 1), after_close);
            try std.testing.expectError(error.OwnerClosed, owner.start("another", 0));
            try std.testing.expectEqual(@as(usize, 1), slotCounts(&owner).total);
        }

        fn sequential() !void {
            const alloc = std.testing.allocator;
            const total = 20;
            var fixture: Fixture = undefined;
            try fixture.init(alloc);
            defer fixture.deinit();
            fixture.check_settled_on_run = true;

            const trace_supported = comptime builtin.target.os.tag != .wasi and builtin.target.os.tag != .windows;
            var trace = if (trace_supported) try debug_trace.TestTraceFile.start(alloc, "slot-reap-seq.log", "subagent") else {};
            defer if (trace_supported) trace.deinit(alloc);

            for (0..total) |i| {
                var id_buf: [16]u8 = undefined;
                const id = try std.mem.print(&id_buf, "seq-{d}", .{i});
                try fixture.startChild(id);
                try std.testing.expectEqual(@as(usize, 1), try waitAllSlotsSettled(&fixture.owner));
            }
            try std.testing.expectEqual(@as(usize, 0), fixture.saw_settled_during_run.load(.seq_cst));
            if (trace_supported) {
                const text = try trace.finish(alloc, 256 * 1024);
                defer alloc.free(text);
                var seen: [total]bool = undefined;
                try expectUniqueReapedTrace(text, "seq-", &seen, "seq-19");
            }
        }

        fn parallelBurst() !void {
            const alloc = std.testing.allocator;
            const total = 40;
            var fixture: Fixture = undefined;
            try fixture.init(alloc);
            defer fixture.deinit();
            fixture.armGate(total);

            const trace_supported = comptime builtin.target.os.tag != .wasi and builtin.target.os.tag != .windows;
            var trace = if (trace_supported) try debug_trace.TestTraceFile.start(alloc, "slot-reap-burst.log", "subagent") else {};
            defer if (trace_supported) trace.deinit(alloc);

            for (0..total) |i| {
                var id_buf: [16]u8 = undefined;
                const id = try std.mem.print(&id_buf, "par-{d}", .{i});
                try fixture.startChild(id);
            }
            try fixture.all_started.waitTimeout(io_mod.getIo(), test_wait_limit);
            fixture.gate.set(io_mod.getIo());
            try std.testing.expectEqual(@as(usize, 1), try waitAllSlotsSettled(&fixture.owner));

            var rem_buf: [16]u8 = undefined;
            const remaining_id = blk: {
                fixture.owner.mutex.lockUncancelable(io_mod.getIo());
                defer fixture.owner.mutex.unlock(io_mod.getIo());
                const id = fixture.owner.slots.items[0].child_id;
                @memcpy(rem_buf[0..id.len], id);
                break :blk rem_buf[0..id.len];
            };
            if (trace_supported) {
                const text = try trace.finish(alloc, 256 * 1024);
                defer alloc.free(text);
                var seen: [total]bool = undefined;
                try expectUniqueReapedTrace(text, "par-", &seen, remaining_id);
            }
        }

        fn concurrency() !void {
            const alloc = std.testing.allocator;
            {
                var fixture: Fixture = undefined;
                try fixture.init(alloc);
                defer fixture.deinit();
                const Worker = struct {
                    fn run(f: *Fixture, worker_idx: usize, failed: *std.atomic.Value(bool)) void {
                        for (0..8) |step| {
                            var id_buf: [24]u8 = undefined;
                            const id = if (step % 2 == 0)
                                std.mem.print(&id_buf, "shared-{d}", .{step % 4}) catch {
                                    failed.store(true, .seq_cst);
                                    return;
                                }
                            else
                                std.mem.print(&id_buf, "w-{d}-{d}", .{ worker_idx, step }) catch {
                                    failed.store(true, .seq_cst);
                                    return;
                                };
                            f.startChild(id) catch {
                                failed.store(true, .seq_cst);
                                return;
                            };
                        }
                    }
                };
                var failed = std.atomic.Value(bool).init(false);
                var threads: [4]std.Thread = undefined;
                var spawned: usize = 0;
                defer for (threads[0..spawned]) |thread| thread.join();
                for (0..threads.len) |i| {
                    threads[i] = try std.Thread.spawn(.{}, Worker.run, .{ &fixture, i, &failed });
                    spawned += 1;
                }
                for (threads[0..spawned]) |thread| thread.join();
                spawned = 0;
                try std.testing.expect(!failed.load(.seq_cst));
                try std.testing.expect(try waitAllSlotsSettled(&fixture.owner) <= 1);
            }

            for (0..6) |_| {
                var fixture: Fixture = undefined;
                try fixture.init(alloc);
                defer fixture.deinit();
                fixture.armGate(8);
                for (0..8) |i| {
                    var id_buf: [16]u8 = undefined;
                    const id = try std.mem.print(&id_buf, "race-{d}", .{i});
                    try fixture.startChild(id);
                }
                try fixture.all_started.waitTimeout(io_mod.getIo(), test_wait_limit);
                fixture.gate.set(io_mod.getIo());
                fixture.owner_deinited = true;
                fixture.owner.deinit();
            }
        }

        fn seededFuzz() !void {
            const alloc = std.testing.allocator;
            const seeds = [_]u64{
                0x1111_2222_3333_4444,
                0x5555_6666_7777_8888,
                0x9999_aaaa_bbbb_cccc,
                0xdead_beef_cafe_f00d,
            };
            const pool = [_][]const u8{ "r0", "r1", "r2", "r3", "r4", "r5" };
            for (seeds, 0..) |seed, seed_idx| {
                var prng = std.Random.DefaultPrng.init(seed);
                const rng = prng.random();
                var fixture: Fixture = undefined;
                try fixture.init(alloc);
                defer fixture.deinit();
                var unique_seq: usize = 0;

                for (0..24) |_| {
                    const op = rng.uintLessThan(u8, 4);
                    if (op == 0) {
                        var id_buf: [24]u8 = undefined;
                        const id = if (rng.boolean()) pool[rng.uintLessThan(usize, pool.len)] else blk: {
                            unique_seq += 1;
                            break :blk try std.mem.print(&id_buf, "u-{d}", .{unique_seq});
                        };
                        fixture.gate_enabled = false;
                        try fixture.startChild(id);
                        _ = try waitAllSlotsSettled(&fixture.owner);
                        try std.testing.expect(slotCounts(&fixture.owner).settled_free <= 1);
                    } else if (op == 1 or op == 2) {
                        const burst = rng.intRangeAtMost(usize, 2, 5);
                        fixture.armGate(burst);
                        var first_buf: [24]u8 = undefined;
                        var first_id: []const u8 = "";
                        var used_pool: u8 = 0;
                        for (0..burst) |k| {
                            var id_buf: [24]u8 = undefined;
                            const id = blk: {
                                if (rng.boolean()) {
                                    const idx = rng.uintLessThan(usize, pool.len);
                                    const bit = @as(u8, 1) << @intCast(idx);
                                    if (used_pool & bit == 0) {
                                        used_pool |= bit;
                                        break :blk pool[idx];
                                    }
                                }
                                unique_seq += 1;
                                break :blk try std.mem.print(&id_buf, "b-{d}", .{unique_seq});
                            };
                            if (k == 0) {
                                @memcpy(first_buf[0..id.len], id);
                                first_id = first_buf[0..id.len];
                            }
                            try fixture.startChild(id);
                        }
                        try fixture.all_started.waitTimeout(io_mod.getIo(), test_wait_limit);
                        fixture.gate.set(io_mod.getIo());
                        if (op == 2 and first_id.len > 0) fixture.owner.stopAndJoin(first_id, .cancelled);
                        _ = try waitAllSlotsSettled(&fixture.owner);
                        try std.testing.expect(slotCounts(&fixture.owner).settled_free <= 1);
                    } else {
                        fixture.owner.mutex.lockUncancelable(io_mod.getIo());
                        if (rng.boolean() and fixture.owner.slots.items.len > 0) {
                            var id_buf: [24]u8 = undefined;
                            const id = fixture.owner.slots.items[0].child_id;
                            @memcpy(id_buf[0..id.len], id);
                            fixture.owner.mutex.unlock(io_mod.getIo());
                            fixture.owner.stopAndJoin(id_buf[0..id.len], .cancelled);
                        } else {
                            fixture.owner.reapCompletedLocked();
                            fixture.owner.mutex.unlock(io_mod.getIo());
                        }
                        try std.testing.expectEqual(@as(usize, 0), slotCounts(&fixture.owner).settled_free);
                    }
                }

                if (seed_idx % 2 == 1) {
                    fixture.gate_enabled = false;
                    for (0..3) |_| {
                        unique_seq += 1;
                        var id_buf: [24]u8 = undefined;
                        const id = try std.mem.print(&id_buf, "tail-{d}", .{unique_seq});
                        try fixture.startChild(id);
                    }
                }
                fixture.owner_deinited = true;
                fixture.owner.deinit();
            }
        }
    };
    try H.edgeCases();
    try H.sequential();
    try H.parallelBurst();
    try H.concurrency();
    try H.seededFuzz();
}
