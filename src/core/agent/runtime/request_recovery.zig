//! Carries out `src/core/recovery/` plans for one model request.
//!
//! The recovery module decides and this file acts. The turn loop reports what
//! happened to the request (`start`, `failed`, `responding`, `succeeded`,
//! `cancel`), and each report becomes one `recovery.step` call on the boot
//! clock. Its plan's status goes to the host, and its send tells the loop to
//! resend. Between sends `waitForSend` delivers `tick` every 100 ms, so a
//! jittered wait ends within a tick of its time, and polls the cancel flag
//! every 25 ms; in single-threaded builds each poll also gives the host its
//! cooperative pulse, which is where the host's Esc arrives. While a send is
//! on the wire, a ticker keeps a sign-in wait's status counting: an Io task in
//! threaded builds, or the transport's cooperative pulse in single-threaded
//! ones. A resend's retry status stays until its first byte.
//!
//! The module's state is not thread-safe, so every `step` call holds `mutex`.
//! Statuses are pushed under the same lock, so the host sees them in the order
//! the module produced them.
//!
//! On hosts that keep the module's record (`save_recovery_record`), every
//! `Plan.save` reaches the turn. A save that goes with a send travels in the
//! write before that send (`sendRecord`), so a turn's first write carries it;
//! a completed response clears it in the write that saves the response
//! (`responseRecord`); any other save is written at once. A launch reads the
//! newest one to resume the request (`tests/tla/recovery/Resume.tla`). Every
//! request that keeps a record registers for `closeActive`, which SIGHUP and
//! SIGTERM call from the closer thread, and a terminal that hangs up calls
//! from the main thread. One fx process runs main, its subagents and other
//! instances, and each can have a request in flight.
//!
//! Without a retry budget (`retry_budget_ms == null`), the module retries every
//! transient failure for as long as it lasts, except for unreadable replies and
//! OS errors that Zig has no name for: only Esc ends a request whose other
//! failures keep coming. `fx ask` sets `retry_budget_ms` (5 minutes from the
//! request's first failure), after which transient failures end the request on
//! its error.

const std = @import("std");
const builtin = @import("builtin");
const recovery = @import("../../recovery/recovery.zig");
const network_watch = @import("../../network_watch/network_watch.zig");
const types = @import("../../shared/types.zig");
const io_mod = @import("../../shared/io.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const close_latch = @import("../../shared/close_latch.zig");
const agent_stream_provider = @import("../stream_provider.zig");
const runtime_deps = @import("deps.zig");

pub const Failure = recovery.Failure;
const Send = recovery.Send;
/// The longest `Failure.cause_text` the status line shows.
pub const max_cause_text_bytes = recovery.max_cause_text_bytes;

/// The module expects `tick` at least once a second from `start` until
/// `finish`; a send on the wire ticks this often.
const tick_ms: u64 = 1_000;
/// How often a wait ticks. The module ends a wait at the first tick past its
/// jittered time, so a whole-second tick would round every wait up to a
/// whole second and every client would resend together.
const wait_tick_ms: u64 = 100;
/// How often a wait checks for Esc.
const cancel_poll_ms: u64 = 25;
/// How often a wait for a sign-in asks whether the store holds a new login.
const sign_in_check_ms: u64 = 1_000;
/// Tests run the ticker fast; the module still sees the virtual clock.
const ticker_interval_ns: i96 = if (builtin.is_test) 5 * std.time.ns_per_ms else tick_ms * std.time.ns_per_ms;
/// The virtual boot clock tests start at.
const test_epoch_ms: u64 = 1_000_000;

/// The module's failure kind for each of fx's transient causes, and null for
/// a cause that never reaches it. Every failure site in the turn loop reports
/// through this.
pub fn failureKind(cause: types.ModelRecoveryCause) ?Failure.Kind {
    return switch (cause) {
        // A path that is down sent nothing.
        .connectivity_lost => .offline,
        // A connection that broke after connecting may have sent the request.
        .network_interrupted, .response_interrupted, .provider_stream_timeout => .dropped,
        .provider_unavailable => .server,
        .rate_limited => .rate_limited,
        .authentication, .request_limit_reached, .compaction_prepared => null,
    };
}

/// The unreadable replies one request takes before its turn ends: a server
/// that sends one every time is broken, not having a bad moment.
const max_unreadable_replies = 3;

/// The OS errors that Zig has no name for one request takes before its turn
/// ends. Their cause is not known, so one that comes back every time is taken
/// as a defect, not a bad moment on the network. Other network failures in
/// between do not count.
const max_unnamed_os_errors = 3;

/// Whether the store now holds a login the waiting request can send, other
/// than the one the provider refused, as another fx process that signs in
/// saves.
const SignInRenewed = struct {
    ctx: *anyopaque,
    check: *const fn (ctx: *anyopaque) bool,
};

/// Told after each failure whether fx sends the request again on its own:
/// when it does not, the turn loop shows the failed call's Ctrl+O line as a
/// final error at once.
pub const FailureNoted = struct {
    ctx: *anyopaque,
    noted: *const fn (ctx: *anyopaque, retries_on_its_own: bool) void,
};

pub const RequestRecovery = struct {
    deps: *const runtime_deps.AgentRuntimeDeps,
    cancel_flag: *std.atomic.Value(bool),
    trace_ctx: debug_trace.TraceContext,
    /// Set by the host when the user answers a request that waits for them,
    /// for example with Enter. Null on hosts that cannot ask the user, which
    /// end the turn instead (`canAskUser`).
    continue_flag: ?*std.atomic.Value(bool) = null,
    /// Optional retry budget in milliseconds from a request's first failure.
    /// Only `fx ask` sets this; null keeps retrying without a time cap.
    retry_budget_ms: ?u64 = null,
    /// Set by the same host when the sign-in it opened for this request
    /// closes without a new login (`recovery.Event.sign_in_closed`).
    sign_in_closed_flag: ?*std.atomic.Value(bool) = null,
    /// Set by the same host when the person switches provider while the
    /// request waits for their answer: the wait ends with no send
    /// (`endedForSwitch`).
    end_flag: ?*std.atomic.Value(bool) = null,
    /// Set by the same host when the person picks another model for this
    /// subagent request while it waits (`recovery.Event.model_picked`).
    model_pick_flag: ?*std.atomic.Value(bool) = null,
    /// Set once fx exits (`Config.exit_flag`): a cancel then leaves a waiting
    /// request for the next launch (`cancel`).
    exit_flag: ?*const std.atomic.Value(bool) = null,
    /// Set while the request waits to be sent again, for time or for the
    /// person, from the step that starts the wait to the one that ends it,
    /// or to the request's end (`endWithError`, `takeEndForSwitch`,
    /// `deinit`) (`Config.resend_wait_flag`). It follows the state, not
    /// `waitForSend`, since the out-of-credits and daily-limit cards wait
    /// without it.
    resend_wait_flag: ?*std.atomic.Value(bool) = null,
    /// Set by fx while the request waits for a sign-in. Asked about once a
    /// second; a new login answers the wait as the user's continue does.
    sign_in_renewed: ?SignInRenewed = null,
    failure_noted: ?FailureNoted = null,
    /// Off in tests unless a test exercises the thread itself.
    ticker_enabled: bool = !builtin.is_test,
    /// Replies this request could not read. Touched only by the request's
    /// own thread.
    unreadable_replies: u8 = 0,
    /// Sends that failed with an OS error Zig has no name for. Touched only
    /// by the request's own thread.
    unnamed_os_errors: u8 = 0,
    /// `waitForSend` ended the wait for the person because they switched
    /// provider. Touched only by the request's own thread.
    ended_for_switch: bool = false,
    /// Links the request into `registry` while it is registered. Guarded by
    /// `registry_mutex`, not `mutex`.
    registry_node: std.DoublyLinkedList.Node = .{},
    registered: bool = false,
    fallback_switches: u8 = 0,
    /// Set by the host when it asks this turn to yield for a restart (Ctrl+G).
    yield_flag: ?*const std.atomic.Value(bool) = null,
    /// Whether this request may yield while waiting between retries.
    can_yield_for_restart: bool = false,
    /// `waitForSend` returned null because `yield_flag` was set while waiting
    /// for time with a saved record. Touched only by the request's own thread.
    yield_requested: bool = false,

    mutex: std.Io.Mutex = .init,
    // Everything below is guarded by `mutex`.
    state: recovery.State = .{},
    /// Sends the module asked for in this process, including the first.
    attempts: u16 = 0,
    /// The try number of the request's latest send, counted across the fx
    /// processes it ran in (`recovery.currentTry`), or of the try a resume
    /// cut off while it asks the user first. Kept after the module ends the
    /// request, so `recovered` and `failed` name the try the status line
    /// last named.
    latest_try: u16 = 0,
    /// How the latest send goes out.
    send: Send = .{},
    /// The host showed a status for this request, so a success reports
    /// `recovered`.
    recovery_shown: bool = false,
    /// `responding` was delivered for the current send.
    responded: bool = false,
    /// The host's status line holds a module status right now.
    host_showing: bool = false,
    /// The try number and cause of the module's latest send when it made
    /// that send on its own after a failure: at the end of a wait, or at
    /// once for a blocked or refused reply (`types.OwnResend.of`). The cause
    /// is a copy, since the state names the next failure later. Null for any
    /// other send, including a sign-in wait's own resend, since the request
    /// still waits for the user, and the resend after the user signs in. The
    /// turn loop's next send takes it (`takeOwnResend`), so a resend of
    /// fx's own inside it, such as after a compaction, is none, and the
    /// send's failure, answer or cancel drops one no send took.
    own_resend: ?types.OwnResend = null,
    /// True once this request issued at least one automatic retry send.
    auto_retried: bool = false,
    /// The kind of this request's last failed send (`failed`), reported with every status after it.
    last_failure: ?Failure.Kind = null,
    /// The module took a model the person picked, so the request's next send
    /// goes out on it (`takePickedModel`). A pick the module has no use for
    /// sets nothing (`tests/tla/subagent/ViewWaits.tla` PickForItsWaitOnly).
    pick_taken: bool = false,
    /// The kind and attempt of the last status saved in the session log.
    saved: ?struct { kind: types.RouteRecoveryStatus.Kind, attempt: usize } = null,
    ticker: ?std.Io.Future(void) = null,
    ticker_stop: bool = false,
    ticker_wake: std.Io.Condition = .init,
    /// Single-threaded builds tick from the transport's cooperative pulse.
    inner_pulse: ?agent_stream_provider.CooperativePulse = null,
    /// The module's newest save, and whether it reached the turn.
    record: ?recovery.Record = null,
    /// The try and cause of the send `record` goes with when the module made
    /// that send on its own after a failure (`own_resend` then); null for
    /// any other save.
    record_own_resend: ?types.OwnResend = null,
    record_written: bool = false,
    /// A record on disk says a send is or was in flight; a completed
    /// response or the request's end clears it.
    record_live: bool = false,
    /// `closeActive` saved the record marked clean: fx is exiting, and
    /// nothing after that may replace it.
    closed: bool = false,
    /// What `closeForYield` replaced, so a cancelled restart can put the
    /// request back (`reopenAfterYield`).
    before_yield: ?BeforeYield = null,
    /// The module ended this request because its `retry_budget_ms` passed.
    budget_exhausted: bool = false,
    next_beat_ms: u64 = 0,
    /// Tests run on this virtual boot clock, so a 30-second wait takes no
    /// real time.
    virtual_now_ms: std.atomic.Value(u64) = .init(test_epoch_ms),

    pub fn init(
        deps: *const runtime_deps.AgentRuntimeDeps,
        cancel_flag: *std.atomic.Value(bool),
        trace_ctx: debug_trace.TraceContext,
    ) RequestRecovery {
        return .{ .deps = deps, .cancel_flag = cancel_flag, .trace_ctx = trace_ctx };
    }

    /// Every exit of the request ends here, so a module status the host still
    /// shows is cleared and a retry warning never outlives its request
    /// (`tests/tla/recovery/Recovery.tla` StatusHonest).
    pub fn deinit(self: *RequestRecovery) void {
        unregister(self);
        self.endSend();
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.clearShownLocked();
        self.endResendWaitLocked();
    }

    /// The request ends while its state may still wait to be sent again:
    /// it no longer waits, so an exit from here on stops the turn's captures
    /// (`resend_wait_flag`).
    fn endResendWaitLocked(self: *RequestRecovery) void {
        if (self.resend_wait_flag) |flag| flag.store(false, .seq_cst);
    }

    const Resume = types.RecoveryResume;

    const BeforeYield = struct { state: recovery.State, record: ?recovery.Record, record_own_resend: ?types.OwnResend };

    /// A new request, or one resumed. `fast` is the request's Fast
    /// selection, which makes "retrying without Fast" a real option.
    /// Returns the first send, or null when the module asks the user first;
    /// the caller then writes the turn and calls `waitForSend`.
    pub fn start(self: *RequestRecovery, fast: bool, resumed: ?Resume) !?Send {
        if (self.deps.begin_route_recovery_request) |begin| begin(self.deps.ctx);
        if (self.deps.save_recovery_record != null) register(self);
        // A continue or a closed sign-in from before this request answers none
        // of its questions. Both are cleared before the step, which may ask,
        // to keep a quick answer.
        if (self.continue_flag) |flag| if (flag.swap(false, .seq_cst)) {
            debug_trace.eventf("recovery", "answer_dropped", self.trace_ctx, "event=user_continue origin=start reason=nothing_waits_for_it", .{});
        };
        if (self.sign_in_closed_flag) |flag| if (flag.swap(false, .seq_cst)) {
            debug_trace.eventf("recovery", "answer_dropped", self.trace_ctx, "event=sign_in_closed origin=start reason=nothing_waits_for_it", .{});
        };
        if (self.end_flag) |flag| if (flag.swap(false, .seq_cst)) {
            debug_trace.eventf("recovery", "answer_dropped", self.trace_ctx, "event=provider_switch origin=start reason=nothing_waits_for_it", .{});
        };
        if (self.model_pick_flag) |flag| if (flag.swap(false, .seq_cst)) {
            debug_trace.eventf("recovery", "answer_dropped", self.trace_ctx, "event=model_picked origin=start reason=nothing_waits_for_it", .{});
        };
        const from = resumed orelse Resume{};
        return self.event(.{ .start = .{
            .fast = fast,
            .fallback_switches = self.fallback_switches,
            .resume_from = from.record,
            .crashes = from.crashes,
            .continues = from.continues,
            .retry_budget_ms = self.retry_budget_ms,
            .seed_salt = if (builtin.is_test) 0 else nextSeedSalt(self),
        } });
    }

    /// The record for the write just before a send: the module's save for
    /// that send, until it is written. `.keep` on hosts that keep no record.
    pub fn sendRecord(self: *RequestRecovery) types.RecoveryRecordWrite {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.closed or self.deps.save_recovery_record == null or self.record_written) return .keep;
        const record = self.record orelse return .keep;
        self.record_written = true;
        self.record_live = true;
        return .{ .save = .{ .record = record, .own_resend = self.record_own_resend } };
    }

    /// The record for the write that saves a response: a complete response
    /// clears it there, before its pieces reach the turn, so a death after
    /// that is not a death with a send in flight
    /// (`tests/tla/recovery/Resume.tla` NoFalseCrash).
    pub fn responseRecord(self: *RequestRecovery, complete: bool) types.RecoveryRecordWrite {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (!complete or self.closed or !self.record_live) return .keep;
        self.record_live = false;
        return .clear;
    }

    /// Writes a save the module made with a send now, for providers whose
    /// sends have no write before them.
    pub fn flushRecord(self: *RequestRecovery) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.writeRecordLocked();
    }

    /// SIGHUP, SIGTERM, or a terminal that hangs up: delivers `closing` to
    /// every registered request and writes the clean record each returns, so
    /// the next launch resumes them without counting a death
    /// (`tests/tla/recovery/Resume.tla` NoFalseCrash). Main, its
    /// subagents and other instances can each have a request in flight.
    /// Waits at most `io_mod.close_wait_ms` for each lock, or what is left of
    /// the end's deadline (`close_latch.waitWithin`). Returns how many records
    /// were written. It sets the close latch first: from then on every
    /// agent's turn holds at its next request, hook, record, or tool start
    /// (`close_latch`).
    pub fn closeActive() usize {
        const io = io_mod.getIo();
        close_latch.close();
        if (!io_mod.lockWithin(&registry_mutex, close_latch.waitWithin(io_mod.close_wait_ms))) {
            debug_trace.logf("recovery", "closing skipped every request reason=registry_busy", .{});
            return 0;
        }
        defer registry_mutex.unlock(io);
        var written: usize = 0;
        var node = registry.first;
        while (node) |current| : (node = current.next) {
            const request: *RequestRecovery = @fieldParentPtr("registry_node", current);
            if (request.close()) written += 1;
        }
        return written;
    }

    /// Takes this request's lock for a reopen once fx is not closing, and
    /// returns with the lock held. The close is checked with the lock held:
    /// `closeActive` sets the latch before it takes this lock, so a close
    /// that starts after the check finds the request open and closes it, and
    /// one that started before is seen here. A check before the lock would
    /// let a close skip the yield's closed request in between, and the
    /// reopen would then open it over the clean record
    /// (`tests/tla/recovery/HeadlessClose.tla` NoStepAfterClose).
    fn lockForReopen(self: *RequestRecovery) void {
        const io = io_mod.getIo();
        while (true) {
            if (builtin.is_test) _ = reopen_locks_for_test.fetchAdd(1, .seq_cst);
            self.mutex.lockUncancelable(io);
            if (!close_latch.isClosing()) return;
            self.mutex.unlock(io);
            close_latch.holdWhileClosing("request_reopen");
        }
    }

    /// Test-only: ends every hold and lets turns run again, after a test
    /// that called `closeActive`.
    pub fn resetClosingForTest() void {
        if (comptime !builtin.is_test) @compileError("resetClosingForTest is test-only");
        close_latch.resetForTest();
        reopen_locks_for_test.store(0, .seq_cst);
    }

    /// Test-only: how many times a reopen began to take its request's lock
    /// since the last reset.
    fn reopenLocksForTest() u32 {
        if (comptime !builtin.is_test) @compileError("reopenLocksForTest is test-only");
        return reopen_locks_for_test.load(.seq_cst);
    }

    /// Test-only: how many turns began to hold since the last reset.
    pub fn heldTurnsForTest() u32 {
        if (comptime !builtin.is_test) @compileError("heldTurnsForTest is test-only");
        return close_latch.heldForTest();
    }

    /// Closes this request for `closeActive`. Returns whether its clean
    /// record was written.
    fn close(self: *RequestRecovery) bool {
        const io = io_mod.getIo();
        if (!io_mod.lockWithin(&self.mutex, close_latch.waitWithin(io_mod.close_wait_ms))) {
            // Its record stays as it was, so the next launch counts a death.
            debug_trace.eventf("recovery", "closing_skipped", self.trace_ctx, "reason=request_busy", .{});
            return false;
        }
        defer self.mutex.unlock(io);
        if (self.closed) return false;
        // The person cancelled this turn: its cancel mark, which the close
        // writes next, decides the next launch, and a clean record would say
        // fx closed it instead (D108).
        if (self.deps.turn_cancel) |turn| if (turn.kept()) {
            self.closed = true;
            debug_trace.eventf("recovery", "closed", self.trace_ctx, "record_written=false reason=cancelled", .{});
            return false;
        };
        _ = self.stepLocked(.closing) catch |err| {
            debug_trace.logf("recovery", "closing status publication failed err={t}", .{err});
        };
        const written = self.record_written;
        self.closed = true;
        debug_trace.eventf("recovery", "closed", self.trace_ctx, "record_written={}", .{written});
        return written;
    }

    /// The turn stops before this request's send, between steps, for an
    /// upgrade's restart: saves the clean record `closing` returns, as
    /// SIGTERM does, so the next launch continues the request without
    /// counting a death (`tests/tla/recovery/Resume.tla` Hold,
    /// NoFalseCrash). Only a cancelled restart replaces that record
    /// afterwards (`reopenAfterYield`).
    /// When the clean record does not land, the request stays as it was,
    /// open and with its send's record, so the turn goes on and its next
    /// boundary asks again (`Resume.tla` YieldSaveFails). Returns whether
    /// this call saved the clean record: a request that SIGTERM already
    /// closed returns false and keeps the record that close wrote, and its
    /// turn ends with the process. Called on the request's own thread.
    pub fn closeForYield(self: *RequestRecovery) bool {
        const io = io_mod.getIo();
        if (!io_mod.lockWithin(&self.mutex, close_latch.waitWithin(io_mod.close_wait_ms))) {
            debug_trace.eventf("recovery", "closing_skipped", self.trace_ctx, "reason=request_busy", .{});
            return false;
        }
        defer self.mutex.unlock(io);
        if (self.closed) return false;
        const state_before = self.state;
        const record_before = self.record;
        const own_resend_before = self.record_own_resend;
        const written_before = self.record_written;
        _ = self.stepLocked(.closing) catch |err| {
            debug_trace.logf("recovery", "closing status publication failed err={t}", .{err});
        };
        if (!self.record_written) {
            self.state = state_before;
            self.record = record_before;
            self.record_own_resend = own_resend_before;
            self.record_written = written_before;
            debug_trace.eventf("recovery", "yield_close_failed", self.trace_ctx, "reason=clean_record_not_saved", .{});
            return false;
        }
        self.before_yield = .{ .state = state_before, .record = record_before, .record_own_resend = own_resend_before };
        self.closed = true;
        debug_trace.eventf("recovery", "closed", self.trace_ctx, "record_written=true", .{});
        return true;
    }

    const ReopenError = error{ NotYielded, RecordNotSaved };

    /// The restart this request's turn stopped for was cancelled: the request
    /// goes back to how it was before `closeForYield`, and its send's record
    /// is saved again before the send, so a death during that send counts
    /// (`tests/tla/recovery/Resume.tla` CancelRestart, CrashLoopStops). When
    /// the record does not land, the request stays closed with its clean
    /// record and this fails, so no send goes out without its record.
    /// Called on the request's own thread.
    pub fn reopenAfterYield(self: *RequestRecovery) ReopenError!void {
        // A restart cancelled while fx closes reopens nothing: its send's
        // record would replace the clean one the close saved.
        self.lockForReopen();
        defer self.mutex.unlock(io_mod.getIo());
        const before = self.before_yield orelse return error.NotYielded;
        self.before_yield = null;
        self.state = before.state;
        self.record = before.record;
        self.record_own_resend = before.record_own_resend;
        self.record_written = false;
        self.closed = false;
        self.writeRecordLocked();
        if (!self.record_written) {
            self.closed = true;
            debug_trace.eventf("recovery", "yield_reopen_failed", self.trace_ctx, "reason=send_record_not_saved", .{});
            return error.RecordNotSaved;
        }
        debug_trace.eventf("recovery", "reopened", self.trace_ctx, "reason=restart_cancelled", .{});
    }

    /// A steer joined the cancelled restart's held request, so the step
    /// rebuilds the request instead of sending it as it was. The request goes
    /// back to how it was before `closeForYield`, with its send's record not
    /// yet written: the rebuilt request's checkpoint saves that record with
    /// the checkpoint (`sendRecord`), so no send's record lands before the
    /// request it belongs to (`tests/tla/recovery/Resume.tla` CancelRestart).
    /// Writes nothing. Called on the request's own thread.
    pub fn reopenForRebuild(self: *RequestRecovery) ReopenError!void {
        // As in `reopenAfterYield`: a restart cancelled while fx closes reopens
        // nothing, or the rebuilt request's send record would replace the clean
        // one the close kept (`tests/tla/recovery/HeadlessClose.tla` NoStepAfterClose).
        self.lockForReopen();
        defer self.mutex.unlock(io_mod.getIo());
        const before = self.before_yield orelse return error.NotYielded;
        self.before_yield = null;
        self.state = before.state;
        self.record = before.record;
        self.record_written = false;
        self.closed = false;
        debug_trace.eventf("recovery", "reopened", self.trace_ctx, "reason=restart_cancelled_rebuild", .{});
    }

    /// The restart this request's turn stopped for was cancelled, and the
    /// turn ends with it: the request opens again as it was before
    /// `closeForYield`, without saving its send's record again, so `cancel`
    /// then ends it as any other request and clears what it shows. Called on
    /// the request's own thread.
    pub fn reopenToCancel(self: *RequestRecovery) void {
        // As in `reopenAfterYield`: while fx closes, the cancel must not end the
        // request over the clean record the close kept, which resumes the turn.
        self.lockForReopen();
        defer self.mutex.unlock(io_mod.getIo());
        const before = self.before_yield orelse return;
        self.before_yield = null;
        self.state = before.state;
        self.record = before.record;
        self.closed = false;
    }

    /// Whether this request's record is in the session log, so a turn
    /// stopped before its send can be resumed from it after a restart.
    /// False on hosts that keep no record. Called on the request's own
    /// thread.
    pub fn recordSaved(self: *RequestRecovery) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return !self.closed and self.record_live;
    }

    /// Whether fx closed this request for a closed window, leaving its turn
    /// open with a clean record for the next launch to resume
    /// (`tests/tla/recovery/Resume.tla` Close).
    pub fn isClosed(self: *RequestRecovery) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.closed;
    }

    /// Reports a failed send. Returns the send the module asks for at once,
    /// which only compaction, a failure the user already answered while a
    /// sign-in resend was on the wire, a blocked reply, and a refusal of the
    /// send's effort updates do. Any other kind makes the module wait or ask
    /// the user; the caller then calls `waitForSend`.
    pub fn failed(self: *RequestRecovery, failure: Failure) !?Send {
        return self.reportFailure(failure, .answers_nothing);
    }

    /// `failed` for a failure whose wait for a model pick the host opened
    /// before this report, so the person could pick as soon as the error
    /// showed: a pick the host claimed for that wait answers it, also when
    /// it came before this report (`tests/tla/recovery/ModelRecovery.tla`
    /// NoStrandedPick).
    pub fn failedWithPickWait(self: *RequestRecovery, failure: Failure) !?Send {
        return self.reportFailure(failure, .answers_the_wait);
    }

    /// What a model pick made before a failure report does.
    const EarlyPick = enum { answers_nothing, answers_the_wait };

    fn reportFailure(self: *RequestRecovery, failure: Failure, early_pick: EarlyPick) !?Send {
        // An answer given before this failure answers nothing, except a
        // sign-in that finished, or a model the person picked, while a resend
        // for a sign-in was on the wire: the module keeps that one for the
        // resend's failure. It ignores the answer in every other phase.
        if (self.continue_flag) |flag| if (flag.swap(false, .seq_cst)) {
            _ = try self.deliverAnswer(.user_continue, "failed_send");
        };
        // The send that failed was the saved login's try, so a sign-in that
        // closed while it was on the wire leaves nothing more to try.
        if (self.sign_in_closed_flag) |flag| if (flag.swap(false, .seq_cst)) {
            debug_trace.eventf("recovery", "answer_dropped", self.trace_ctx, "event=sign_in_closed origin=failed_send reason=the_failed_send_tried_the_saved_login", .{});
        };
        // A pick for the wait this failure opens stays in its flag, and
        // `waitForSend` delivers it once the module waits for the person.
        if (early_pick == .answers_nothing) if (self.model_pick_flag) |flag| if (flag.swap(false, .seq_cst)) {
            _ = try self.deliverAnswer(.model_picked, "failed_send");
        };
        const send = try self.event(.{ .failed = failure });
        // The module sent again on its own, so no wait opened for the pick.
        if (send != null and early_pick == .answers_the_wait) if (self.model_pick_flag) |flag| if (flag.swap(false, .seq_cst)) {
            debug_trace.eventf("recovery", "answer_dropped", self.trace_ctx, "event=model_picked origin=failed_send reason=no_wait_opened", .{});
        };
        // fx compacts a request before it reports it too long, so the turn
        // loop reports a compacted send's failure again at once
        // (`orchestrator.zig` waitForUser), and the hook hears that answer.
        if (send) |planned| if (planned.compact_first) return send;
        if (self.failure_noted) |hook| hook.noted(hook.ctx, self.nextAutomaticTry() != null);
        return send;
    }

    /// The try the module makes on its own after the latest failure, or null
    /// when it makes none, including when the retry budget ended the request.
    fn nextAutomaticTry(self: *RequestRecovery) ?u16 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.budget_exhausted) return null;
        return recovery.nextAutomaticTry(&self.state);
    }

    /// Whether the host can answer a request that needs the user. Hosts that
    /// cannot keep fx's own handling and end the turn.
    pub fn canAskUser(self: *const RequestRecovery) bool {
        return self.continue_flag != null;
    }

    /// The user answered a request that waits for them, other than through
    /// the continue flag, for example with a picker choice. Returns the
    /// module's send.
    pub fn userContinue(self: *RequestRecovery) !?Send {
        return self.deliverAnswer(.user_continue, "host");
    }

    /// Whether the request waits for the user rather than for time
    /// (`recovery.waitsForUser`).
    pub fn waitsForUser(self: *RequestRecovery) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return recovery.waitsForUser(&self.state);
    }

    /// Whether the request waits, for time or for the user, with no send on
    /// the wire (`recovery.waitsToResend`).
    fn waitsToResend(self: *RequestRecovery) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return recovery.waitsToResend(&self.state);
    }

    /// Takes a provider switch the person made while the request waits for
    /// them: true when it ends the wait (`endedForSwitch`). A request that
    /// waits only for time drops it, with a trace.
    pub fn takeEndForSwitch(self: *RequestRecovery) bool {
        const flag = self.end_flag orelse return false;
        if (!flag.swap(false, .seq_cst)) return false;
        if (self.endWaitForUserForSwitch()) {
            debug_trace.eventf("recovery", "wait_ended", self.trace_ctx, "reason=provider_switch", .{});
            self.ended_for_switch = true;
            return true;
        }
        debug_trace.eventf("recovery", "answer_dropped", self.trace_ctx, "event=provider_switch origin=wait reason=not_waiting_for_person", .{});
        return false;
    }

    /// Ends the wait when the request waits for the person, so the turn ends
    /// as failed with no wait to resend; true when it did.
    fn endWaitForUserForSwitch(self: *RequestRecovery) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (!recovery.waitsForUser(&self.state)) return false;
        self.endResendWaitLocked();
        return true;
    }

    /// Whether `waitForSend` ended the wait for the person because they
    /// switched provider.
    pub fn endedForSwitch(self: *const RequestRecovery) bool {
        return self.ended_for_switch;
    }

    /// Whether the request ended because its `retry_budget_ms` passed.
    pub fn budgetExhausted(self: *RequestRecovery) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.budget_exhausted;
    }

    /// Configures whether `waitForSend` yields early when `flag` is set.
    pub fn setYieldControl(self: *RequestRecovery, flag: ?*const std.atomic.Value(bool), can_yield: bool) void {
        self.yield_flag = flag;
        self.can_yield_for_restart = can_yield;
    }

    /// Returns and clears whether the last `waitForSend` returned for a yield.
    pub fn takeYieldRequested(self: *RequestRecovery) bool {
        const requested = self.yield_requested;
        self.yield_requested = false;
        return requested;
    }

    fn shouldYieldForRestart(self: *RequestRecovery) bool {
        if (!self.can_yield_for_restart) return false;
        const flag = self.yield_flag orelse return false;
        if (!flag.load(.seq_cst)) return false;
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return !recovery.waitsForUser(&self.state) and !self.closed and self.record_live;
    }

    /// Waits for the module's next send, delivering `tick` every
    /// `wait_tick_ms`, `user_continue` when the continue flag is set or
    /// `sign_in_renewed` finds a new login, and `sign_in_closed` when the
    /// sign-in closed flag is set. Returns null when the cancel flag is set,
    /// the retry budget already ended the request, a restart yield was
    /// requested, or the person switched provider while it waited for them; the
    /// caller checks `budgetExhausted`, `takeYieldRequested`, and
    /// `endedForSwitch` before running its cancel path.
    pub fn waitForSend(self: *RequestRecovery) !?Send {
        var seen_net = network_watch.poll();
        var next_tick_ms = self.nowMs() +| wait_tick_ms;
        var next_sign_in_check_ms = self.nowMs() +| sign_in_check_ms;
        while (true) {
            if (self.cancel_flag.load(.seq_cst)) return null;
            if (self.budgetExhausted()) return null;
            if (self.takeEndForSwitch()) return null;
            if (self.shouldYieldForRestart()) {
                self.yield_requested = true;
                return null;
            }
            if (network_watch.changedUp(seen_net)) |next| {
                seen_net = next;
                if (try self.event(.network_up)) |send| return send;
            }
            if (self.model_pick_flag) |flag| if (flag.swap(false, .seq_cst)) {
                if (try self.deliverAnswer(.model_picked, "wait")) |send| return send;
            };
            if (self.continue_flag) |flag| if (flag.swap(false, .seq_cst)) {
                if (try self.deliverAnswer(.user_continue, "wait")) |send| return send;
            };
            if (self.sign_in_closed_flag) |flag| if (flag.swap(false, .seq_cst)) {
                if (try self.deliverAnswer(.sign_in_closed, "wait")) |send| return send;
            };
            const now_ms = self.nowMs();
            if (self.sign_in_renewed) |renewed| if (now_ms >= next_sign_in_check_ms) {
                next_sign_in_check_ms = now_ms +| sign_in_check_ms;
                if (renewed.check(renewed.ctx)) {
                    if (try self.deliverAnswer(.user_continue, "stored_sign_in")) |send| {
                        if (self.deps.stored_sign_in_resumed) |resumed| resumed(self.deps.ctx);
                        return send;
                    }
                }
            };
            if (now_ms < next_tick_ms) {
                if (self.shouldYieldForRestart()) {
                    self.yield_requested = true;
                    return null;
                }
                self.sleepMs(@min(cancel_poll_ms, next_tick_ms - now_ms));
                continue;
            }
            next_tick_ms = now_ms +| wait_tick_ms;
            if (try self.event(.tick)) |send| return send;
        }
    }

    /// The first output of the current send arrived. Called from the
    /// transport's event callback, which cannot fail, so publication errors
    /// are traced. The check and the step share one hold of `mutex`, because
    /// `stepLocked` resets `responded` for each new send.
    pub fn responding(self: *RequestRecovery) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.responded) return;
        self.responded = true;
        _ = self.stepLocked(.responding) catch |err| {
            debug_trace.logf("recovery", "responding status publication failed err={t}", .{err});
        };
    }

    /// The response arrived complete. After a request that showed a status,
    /// hosts that report a result get a `recovered` status, which carries
    /// the attempt that succeeded and the last failure.
    pub fn succeeded(self: *RequestRecovery) !void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        _ = try self.stepLocked(.succeeded);
        if (!self.recovery_shown) return;
        self.recovery_shown = false;
        self.host_showing = false;
        const recovered: types.RouteRecoveryStatus = .{
            .kind = .recovered,
            .attempt = self.latest_try,
            .failure = self.last_failure,
        };
        defer self.saveStatusLocked(recovered);
        try self.deps.push_route_recovery_status(self.deps.ctx, recovered);
    }

    /// Whether this request issued at least one automatic retry send.
    pub fn hasAutoRetried(self: *RequestRecovery) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.auto_retried;
    }
    pub fn needsRefusalFallback(self: *RequestRecovery) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return recovery.needsRefusalFallback(&self.state);
    }

    /// Esc or quitting: ends the request and clears its status.
    /// Ends the request for the person's cancel, or for fx's exit. Quitting
    /// is not a cancel of what the person sent: an exit while the request
    /// waits to be sent again, with its record saved, closes it as a closed
    /// window does and fails with `error.TurnYielded`, so the turn stays open
    /// and the next launch resumes it (`recovery.zig` resumeFrom,
    /// `tests/tla/recovery/Resume.tla` QuitKeepsWait).
    pub fn cancel(self: *RequestRecovery) !void {
        if (self.leavesForExit()) return error.TurnYielded;
        _ = try self.event(.user_cancel);
    }

    /// Closes a request that waits when fx exits (`cancel`). False for a
    /// request with a send on the wire or no saved record, or whose clean
    /// record does not land: such a request ends as cancelled, as before.
    /// False too when the person cancelled the turn before the exit: their
    /// cancel decides the next launch, as for a close (`close`, D108).
    fn leavesForExit(self: *RequestRecovery) bool {
        const exiting = self.exit_flag orelse return false;
        if (!exiting.load(.seq_cst)) return false;
        if (self.deps.turn_cancel) |turn| if (turn.kept()) return false;
        if (!self.waitsToResend() or !self.recordSaved()) return false;
        // The turn's start capture is saved first (D98), as for a yield.
        if (self.deps.start_workspace_capture) |capture| capture(self.deps.ctx, false, .settle);
        if (!self.closeForYield()) return false;
        debug_trace.eventf("recovery", "left_for_resume", self.trace_ctx, "reason=exit_while_waiting", .{});
        return true;
    }

    /// fx's own terminal status replaces the module's on the host. Terminal
    /// failures keep fx's handling and wording in this change. The terminal
    /// status is the request's result, so nothing reports over it.
    pub fn replaceStatus(self: *RequestRecovery, status: types.RouteRecoveryStatus) !void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.host_showing = false;
        self.recovery_shown = false;
        var shown = status;
        if (shown.failure == null) shown.failure = self.last_failure;
        defer self.saveStatusLocked(shown);
        try self.deps.push_route_recovery_status(self.deps.ctx, shown);
    }

    /// The request ended on an error with no success, cancel, or terminal
    /// status of fx's own, for example an HTTP error after a retry or a
    /// resend that never reached the transport. After the host showed a
    /// status, hosts that report a result get `failed`, which also clears the
    /// TUI's status line; otherwise a module status still shown is cleared.
    pub fn endWithError(self: *RequestRecovery) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.endResendWaitLocked();
        if (recovery.waitsToResend(&self.state)) {
            debug_trace.eventf("recovery", "wait_ended", self.trace_ctx, "reason=request_error", .{});
        }
        if (!self.recovery_shown) return self.clearShownLocked();
        self.recovery_shown = false;
        self.host_showing = false;
        const failed_status: types.RouteRecoveryStatus = .{
            .kind = .failed,
            .attempt = self.latest_try,
            .failure = self.last_failure,
        };
        self.deps.push_route_recovery_status(self.deps.ctx, failed_status) catch |err| {
            debug_trace.logf("recovery", "failed status publication failed err={t}", .{err});
        };
        self.saveStatusLocked(failed_status);
    }

    /// Saves `status` in the session log when its kind or attempt differs
    /// from the last one saved, so a countdown's updates add nothing. A
    /// failed save is traced and never fails the request.
    fn saveStatusLocked(self: *RequestRecovery, status: types.RouteRecoveryStatus) void {
        const save = self.deps.save_route_recovery_status orelse return;
        if (self.saved) |last| if (last.kind == status.kind and last.attempt == status.attempt) return;
        self.saved = .{ .kind = status.kind, .attempt = status.attempt };
        save(self.deps.ctx, status) catch |err| {
            debug_trace.logf("recovery", "status save failed err={t} kind={s}", .{ err, @tagName(status.kind) });
        };
    }

    fn clearShownLocked(self: *RequestRecovery) void {
        if (!self.host_showing) return;
        self.host_showing = false;
        self.deps.push_event(self.deps.ctx, .clear_route_recovery_status) catch |err| {
            debug_trace.logf("recovery", "stale status clear failed err={t}", .{err});
        };
    }

    /// Sends so far, including the first.
    /// Counts a reply this request could not read, and says whether it is
    /// the last one: past `max_unreadable_replies` the turn ends with the
    /// error instead of another resend.
    pub fn unreadableReplyEndsRequest(self: *RequestRecovery) bool {
        self.unreadable_replies +|= 1;
        return self.unreadable_replies >= max_unreadable_replies;
    }

    /// Counts a send that failed with an OS error Zig has no name for, and
    /// says whether it is the last one: at `max_unnamed_os_errors` the turn
    /// ends with the error instead of another resend.
    pub fn unnamedOsErrorEndsRequest(self: *RequestRecovery) bool {
        self.unnamed_os_errors +|= 1;
        return self.unnamed_os_errors >= max_unnamed_os_errors;
    }

    /// The try number of the module's latest send while no send of the
    /// turn loop has taken it (`own_resend`).
    pub fn ownResendTry(self: *RequestRecovery) ?u16 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const resend = self.own_resend orelse return null;
        return resend.try_number;
    }

    /// For a send the turn loop makes now: its try number and cause when it
    /// is the module's own resend after a failure, and null when it is the
    /// first send, the user's answer, a resume, or a resend of fx's own
    /// inside the module's send. A call's record keeps them, so a replay can
    /// tell a failure fx retried from one it did not, and name it as the
    /// status line did.
    pub fn takeOwnResend(self: *RequestRecovery) ?types.OwnResend {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const taken = self.own_resend;
        self.own_resend = null;
        return taken;
    }

    /// The try number of the request's latest send, counted across the fx
    /// processes it ran in, as the status line names it
    /// (`recovery.currentTry`). `attempt` counts this process's sends only.
    pub fn tryNumber(self: *RequestRecovery) u16 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return recovery.currentTry(&self.state);
    }

    pub fn attempt(self: *RequestRecovery) u16 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.attempts;
    }

    /// Returns the module's current transient and offline backoff steps.
    pub fn backoffSteps(self: *RequestRecovery) struct { backoff: u8, offline: u8 } {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const steps = recovery.backoffSteps(&self.state);
        return .{ .backoff = steps.backoff, .offline = steps.offline };
    }

    /// Reports the transport stage of the in-flight send and publishes an
    /// updated retry status when its formatted text changes.
    fn setStage(self: *RequestRecovery, stage: agent_stream_provider.TransportStage) void {
        const mapped: recovery.SendStage = switch (stage) {
            .connecting => .connecting,
            .sending => .sending,
            .waiting_for_reply => .waiting_for_reply,
        };
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        _ = self.stepLocked(.{ .stage_changed = mapped }) catch |err| {
            debug_trace.logf("recovery", "stage status publication failed err={t}", .{err});
        };
    }

    pub fn stageSink(self: *RequestRecovery) agent_stream_provider.StageSink {
        return .{ .context = self, .emit_fn = emitStage };
    }

    fn emitStage(raw: *anyopaque, stage: agent_stream_provider.TransportStage) void {
        const self: *RequestRecovery = @ptrCast(@alignCast(raw));
        self.setStage(stage);
    }

    /// Starts the ticker that keeps a sign-in wait's status or an active retry
    /// stage's elapsed time counting while a send is on the wire.
    ///
    /// Why calling the host from this second thread is safe. The ticker only
    /// steps `tick` under `mutex`, and while a send is out `tick` can only
    /// refresh the sign-in or active retry stage status the turn loop already
    /// published for it (`recovery.zig` `onTick`, phase `sending`): no clear,
    /// no send. Until
    /// `endSend`, every other route status for the request also comes from
    /// this file under `mutex` (`responding`'s clear), and fx's terminal
    /// statuses go through `replaceStatus` only after the stream returns.
    /// The turn loop keeps calling the host's other callbacks meanwhile, and
    /// each host takes a status from another thread safely:
    ///
    /// - TUI (`app_callbacks.agentPushRouteRecoveryStatus`): copies the event
    ///   with `std.heap.c_allocator` and queues it under `worker_mutex`.
    /// - ACP (`AcpContext.sendModelRecoveryStatus`): formats into a local
    ///   writer and writes one frame under `jsonrpc.Writer.mutex`; libfx's
    ///   writer callback queues under its own mutex. The allocator is the
    ///   server loop's (`processAllocator()` for `fx acp`, `c_allocator` for
    ///   libfx, and `state.alloc` for subagent children), never an arena, and
    ///   the loop thread already shares it with the prompt thread.
    /// - `fx ask` (`pushRouteRecoveryStatus`): writes only its three recovery
    ///   fields. During a send their only other writer is the clear from
    ///   `responding`, under `mutex`, and the result reads them after the
    ///   ticker is awaited. It prints only when the kind or the attempt
    ///   changes, which a `retrying` refresh never does.
    /// - Subagent children and the default deps drop the status.
    ///
    /// Single-threaded builds, such as wasm, tick from the transport's
    /// cooperative pulse on the turn loop's own thread instead.
    pub fn beginSend(self: *RequestRecovery) void {
        if (comptime builtin.single_threaded) {
            self.next_beat_ms = self.nowMs() +| tick_ms;
            return;
        }
        if (!self.ticker_enabled or self.ticker != null) return;
        // Skip spawning when the host discards recovery statuses (in-flight
        // ticks only refresh elapsed text for the same kind and attempt) or
        // when nothing is polling or shown (neither can turn on mid-send).
        if (self.deps.push_route_recovery_status == runtime_deps.discardRouteRecoveryStatus) return;
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        const needs_ticker = self.state.polling or self.state.shown != 0;
        self.mutex.unlock(io);
        if (!needs_ticker) return;
        self.ticker_stop = false;
        // An Io task reuses a worker of the process Io instead of starting a
        // thread for each send (RULES D7).
        self.ticker = io.concurrent(tickerMain, .{self}) catch |err| {
            // The status then refreshes at the next event instead.
            debug_trace.logf("recovery", "status ticker unavailable err={t}", .{err});
            return;
        };
    }

    pub fn endSend(self: *RequestRecovery) void {
        if (self.ticker == null) return;
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        self.ticker_stop = true;
        self.ticker_wake.signal(io);
        self.mutex.unlock(io);
        self.ticker.?.await(io);
        self.ticker = null;
    }

    /// Single-threaded builds have no ticker task, so the transport's
    /// cooperative pulse delivers the in-flight `tick` instead. Threaded
    /// builds get `inner` back unchanged.
    pub fn cooperativePulse(
        self: *RequestRecovery,
        inner: ?agent_stream_provider.CooperativePulse,
    ) ?agent_stream_provider.CooperativePulse {
        if (comptime !builtin.single_threaded) return inner;
        self.inner_pulse = inner;
        return .{ .ctx = self, .run = pulseBeat };
    }

    fn pulseBeat(raw: *anyopaque) anyerror!void {
        const self: *RequestRecovery = @ptrCast(@alignCast(raw));
        const now_ms = self.nowMs();
        if (now_ms >= self.next_beat_ms) {
            self.next_beat_ms = now_ms +| tick_ms;
            _ = self.event(.tick) catch |err| {
                debug_trace.logf("recovery", "status tick publication failed err={t}", .{err});
            };
        }
        if (self.inner_pulse) |inner| try inner.pulse();
    }

    fn tickerMain(self: *RequestRecovery) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (!self.ticker_stop) {
            self.ticker_wake.waitTimeout(io, &self.mutex, .{ .duration = .{
                .raw = .fromNanoseconds(ticker_interval_ns),
                .clock = .awake,
            } }) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => return,
            };
            if (self.ticker_stop) return;
            _ = self.stepLocked(.tick) catch |err| {
                debug_trace.logf("recovery", "status tick publication failed err={t}", .{err});
            };
        }
    }

    fn event(self: *RequestRecovery, value: recovery.Event) !?Send {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.stepLocked(value);
    }

    /// Steps the module with a user's answer, and traces the answer when
    /// the module has no use for it, since that drops what the user did: an
    /// Enter while nothing waits for them, or a closed sign-in while no wait
    /// is for one. `origin` names where the answer was read.
    fn deliverAnswer(self: *RequestRecovery, value: recovery.Event, origin: []const u8) !?Send {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (!recovery.usesAnswer(&self.state, value)) {
            debug_trace.eventf("recovery", "answer_dropped", self.trace_ctx, "event={s} origin={s} reason=nothing_waits_for_it", .{ @tagName(value), origin });
        } else if (value == .model_picked) {
            self.pick_taken = true;
        }
        return self.stepLocked(value);
    }

    /// Whether the send about to go out takes the model the person picked:
    /// true once for each pick the module took, whether it sent at once or
    /// after the failure of a resend that was on the wire.
    pub fn takePickedModel(self: *RequestRecovery) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const taken = self.pick_taken;
        self.pick_taken = false;
        return taken;
    }

    /// Steps the module and carries out its plan in field order. Returns
    /// the plan's send, which the caller carries out.
    fn stepLocked(self: *RequestRecovery, value: recovery.Event) !?Send {
        switch (value) {
            .start => {
                self.budget_exhausted = false;
                self.auto_retried = false;
            },
            .failed => |failure| self.last_failure = failure.kind,
            else => {},
        }
        // fx is exiting with the clean record saved; nothing replaces it.
        if (self.closed) return null;
        const now_ms = self.nowMs();
        const plan = recovery.step(&self.state, value, now_ms);
        // Only a step changes the phase (a yield's restore puts back the phase
        // it closed with), so the worker hears of every wait here. An exit
        // during one then leaves the turn's start capture running until the
        // turn saves it (D98, `WorkerRuntime.requestShutdown`, `leavesForExit`).
        if (self.resend_wait_flag) |flag| flag.store(recovery.waitsToResend(&self.state), .seq_cst);
        // A failure, an answer or a cancel ends the latest send, and with it
        // a resend of fx's own that no send of the turn loop took.
        switch (value) {
            .failed, .succeeded, .user_cancel => self.own_resend = null,
            else => {},
        }
        if (plan.send != null or value == .start) self.latest_try = recovery.currentTry(&self.state);
        if (plan.send) |send| {
            self.attempts +|= 1;
            self.send = send;
            self.responded = false;
            self.own_resend = switch (value) {
                .tick, .failed => types.OwnResend.of(&self.state),
                else => null,
            };
            if (self.own_resend != null) self.auto_retried = true;
        }
        if (plan.send != null or plan.status != null or plan.finish != null) {
            // `attempt` counts this process's sends; `try` is the try of the
            // request's latest send across processes, the one its reports
            // name, kept after a step that ends the request.
            debug_trace.eventf("recovery", "step", self.trace_ctx, "event={s} now_ms={d} attempt={d} try={d} send={s} no_fast={} no_effort_updates={} status={s} finish={s}", .{
                @tagName(value),
                now_ms,
                self.attempts,
                self.latest_try,
                if (plan.send != null) "true" else "false",
                self.send.no_fast,
                self.send.no_effort_updates,
                if (plan.status) |status| @tagName(status.kind) else "none",
                if (plan.finish) |finish| @tagName(finish) else "none",
            });
        }
        if (plan.save) |record| {
            self.record = record;
            self.record_own_resend = if (plan.send != null) self.own_resend else null;
            self.record_written = false;
            // A save with a send travels in the write before that send.
            if (plan.send == null) self.writeRecordLocked();
        }
        if (plan.status) |status| try self.showLocked(status);
        if (plan.finish) |finish| switch (finish) {
            // A response that never reached `responseRecord` clears here.
            .succeeded => if (self.record_live) {
                _ = self.saveLocked(.clear);
            },
            // The turn ends cancelled, which ends its record too.
            .cancelled => self.recovery_shown = false,
            .crash_loop => self.recovery_shown = false,
            // The retry budget passed (`fx ask`): drop any saved record and
            // keep `recovery_shown` set so `endWithError` emits `failed` even
            // when the first failure exceeded the budget.
            .failed => {
                if (self.record_live) {
                    debug_trace.eventf("recovery", "record_dropped", self.trace_ctx, "reason=retry_budget_exhausted cause={s} attempt={d} try={d}", .{
                        if (self.last_failure) |cause| @tagName(cause) else "none",
                        self.attempts,
                        self.latest_try,
                    });
                    _ = self.saveLocked(.clear);
                }
                self.recovery_shown = true;
                self.budget_exhausted = true;
                debug_trace.eventf("recovery", "retry_budget_exhausted", self.trace_ctx, "cause={s} attempt={d} try={d} budget_ms={d}", .{
                    if (self.last_failure) |cause| @tagName(cause) else "none",
                    self.attempts,
                    self.latest_try,
                    self.retry_budget_ms orelse 0,
                });
            },
        };
        return plan.send;
    }

    /// Writes the newest save if the turn is on disk; otherwise it waits for
    /// the turn's first write.
    fn writeRecordLocked(self: *RequestRecovery) void {
        if (self.record_written) return;
        const record = self.record orelse return;
        if (self.saveLocked(.{ .save = .{ .record = record, .own_resend = self.record_own_resend } })) {
            self.record_written = true;
            self.record_live = true;
        }
    }

    fn saveLocked(self: *RequestRecovery, write: types.RecoveryRecordWrite) bool {
        const save = self.deps.save_recovery_record orelse return false;
        const written = save(self.deps.ctx, write) catch |err| {
            debug_trace.logf("recovery", "record {s} failed err={t}", .{ @tagName(write), err });
            return false;
        };
        if (written and write == .clear) self.record_live = false;
        return written;
    }

    fn showLocked(self: *RequestRecovery, status: recovery.Status) !void {
        // After a content filter's last resend, a host that cannot ask has
        // nobody to answer the question, and the turn loop ends the request
        // on fx's own content-filter status next, so the question never
        // reaches it.
        if (status.need == .content_filter and !self.canAskUser()) {
            debug_trace.eventf("recovery", "status_not_shown", self.trace_ctx, "need=content_filter reason=host_cannot_ask", .{});
            return;
        }
        // A wait for try N reports N - 1, the sends so far, and try N on the
        // wire reports N, counted across processes as the text counts them.
        if (types.RouteRecoveryStatus.fromRecovery(status, recovery.currentTry(&self.state))) |converted| {
            var shown = converted;
            shown.failure = self.last_failure;
            shown.own_resend = shown.kind == .retrying and self.own_resend != null;
            self.recovery_shown = true;
            self.host_showing = true;
            defer self.saveStatusLocked(shown);
            try self.deps.push_route_recovery_status(self.deps.ctx, shown);
        } else {
            self.host_showing = false;
            try self.deps.push_event(self.deps.ctx, .clear_route_recovery_status);
        }
    }

    fn nowMs(self: *RequestRecovery) u64 {
        if (comptime builtin.is_test) return self.virtual_now_ms.load(.seq_cst);
        const ns = std.Io.Clock.Timestamp.now(io_mod.getIo(), .boot).raw.toNanoseconds();
        return if (ns <= 0) 0 else @intCast(@divTrunc(ns, std.time.ns_per_ms));
    }

    fn sleepMs(self: *RequestRecovery, ms: u64) void {
        if (comptime builtin.is_test) {
            _ = self.virtual_now_ms.fetchAdd(ms, .seq_cst);
            return;
        }
        // A single-threaded host, such as the browser SDK, delivers Esc only
        // through the cooperative pulse, so a wait that never pulsed ended
        // before the cancel could arrive.
        if (comptime builtin.single_threaded) {
            if (self.inner_pulse) |inner| inner.pulse() catch |err| {
                debug_trace.logf("recovery", "wait pulse failed err={t}", .{err});
            };
        }
        // An early wakeup (such as task cancellation) simply returns to the loop, which rechecks cancellation and the clock.
        io_mod.getIo().sleep(.fromNanoseconds(@as(i96, ms) * std.time.ns_per_ms), .awake) catch {};
    }
};

var instance_counter: std.atomic.Value(u32) = .init(0);

fn nextSeedSalt(self: *const RequestRecovery) u64 {
    const seq: u64 = instance_counter.fetchAdd(1, .monotonic);
    const now_ns: u64 = @truncate(@as(u128, @bitCast(io_mod.nanoTimestamp())));
    const ptr: u64 = @intCast(@intFromPtr(self));
    return seq ^ now_ns ^ (ptr *% 0x9e3779b97f4a7c15);
}

var reopen_locks_for_test = std.atomic.Value(u32).init(0);

/// The requests `closeActive` closes: every running request that keeps a
/// record, in every agent of the process. Each links itself through its own
/// `registry_node`, so registering never allocates.
var registry_mutex: std.Io.Mutex = .init;
var registry: std.DoublyLinkedList = .{};

fn register(request: *RequestRecovery) void {
    const io = io_mod.getIo();
    {
        registry_mutex.lockUncancelable(io);
        defer registry_mutex.unlock(io);
        // `closeActive` sets the latch before it takes this lock, so a
        // request either registers in time to be closed or sees the latch
        // and holds before it writes a record over the close's clean one.
        if (!close_latch.isClosing()) {
            if (request.registered) return;
            registry.append(&request.registry_node);
            request.registered = true;
            return;
        }
    }
    close_latch.holdWhileClosing("request_record");
}

/// Removes only `request`, so a request that ends never takes another
/// agent's out of `closeActive`'s reach.
fn unregister(request: *RequestRecovery) void {
    const io = io_mod.getIo();
    registry_mutex.lockUncancelable(io);
    defer registry_mutex.unlock(io);
    if (!request.registered) return;
    registry.remove(&request.registry_node);
    request.registry_node = .{};
    request.registered = false;
}

// Tests.

const support = @import("tests/support.zig");

fn statusTexts(fake: *const support.FakeAgentRuntimeDeps, buf: [][]const u8) [][]const u8 {
    var count: usize = 0;
    for (fake.route_recovery_statuses.items) |*status| {
        if (count == buf.len) break;
        buf[count] = status.text.slice();
        count += 1;
    }
    return buf[0..count];
}

test "a transient failure waits with the module's status, then resends" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = try request.start(false, null);
    try std.testing.expectEqual(@as(u16, 1), request.attempt());
    try std.testing.expectEqual(@as(usize, 0), fake.route_recovery_statuses.items.len);

    _ = try request.failed(.{ .kind = .dropped });
    const waiting = fake.route_recovery_statuses.items[0];
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.waiting, waiting.kind);
    try std.testing.expectEqualStrings("Connection lost · in 1s (try 2)", waiting.text.slice());
    try std.testing.expectEqual(@as(usize, 1), waiting.attempt);

    const send = (try request.waitForSend()).?;
    try std.testing.expectEqual(Send{}, send);
    try std.testing.expectEqual(@as(u16, 2), request.attempt());
    const retrying = fake.route_recovery_statuses.items[fake.route_recovery_statuses.items.len - 1];
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.retrying, retrying.kind);
    try std.testing.expect(std.mem.startsWith(u8, retrying.text.slice(), "Connection lost · retrying (try 2)"));
}

test "a custom connection's longest words for a first response that ran out fit the status line" {
    const configured_provider = @import("../../config/configured_provider.zig");
    const text_utils = @import("../../shared/text_utils.zig");
    var buf: [max_cause_text_bytes]u8 = undefined;
    const longest = agent_stream_provider.expiredWaitCause(&buf, .{
        .wait = .awaiting_head,
        .connection = text_utils.repeat("a", configured_provider.max_id_bytes),
        // The longest bound that is not whole seconds.
        .bound_ms = configured_provider.max_timeout_ms - 1,
    }) orelse return error.TestExpectedNamedWait;
    try std.testing.expectEqual(@as(usize, 147), longest.len);
}

test "the first output clears the status and success reports the recovery" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = try request.start(false, null);
    _ = try request.failed(.{ .kind = .server });
    _ = (try request.waitForSend()).?;
    const shown = fake.route_recovery_statuses.items.len;

    request.responding();
    try std.testing.expectEqual(@as(usize, 1), fake.route_recovery_clear_count);
    // One `responding` per send.
    request.responding();
    try std.testing.expectEqual(@as(usize, 1), fake.route_recovery_clear_count);

    try request.succeeded();
    try std.testing.expectEqual(shown + 1, fake.route_recovery_statuses.items.len);
    const recovered = fake.route_recovery_statuses.items[shown];
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.recovered, recovered.kind);
    try std.testing.expectEqual(@as(usize, 2), recovered.attempt);
    // `recovered` reports the attempt only.
    try std.testing.expectEqual(@as(usize, 0), recovered.text.len);
}

test "the recovered status names the failure its last send had, and a healthy request names none" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = try request.start(false, null);
    _ = try request.failed(.{ .kind = .rate_limited });
    const waiting = fake.route_recovery_statuses.items[0];
    try std.testing.expectEqual(@as(?Failure.Kind, .rate_limited), waiting.failure);
    _ = (try request.waitForSend()).?;
    request.responding();
    try request.succeeded();
    const recovered = fake.route_recovery_statuses.items[fake.route_recovery_statuses.items.len - 1];
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.recovered, recovered.kind);
    try std.testing.expectEqual(@as(?Failure.Kind, .rate_limited), recovered.failure);

    // A request that never failed pushes no status, so none names a failure.
    const pushed = fake.route_recovery_statuses.items.len;
    var healthy_cancel = std.atomic.Value(bool).init(false);
    var healthy = RequestRecovery.init(&deps, &healthy_cancel, .{});
    defer healthy.deinit();
    _ = try healthy.start(true, null);
    healthy.responding();
    try healthy.succeeded();
    try std.testing.expectEqual(pushed, fake.route_recovery_statuses.items.len);
    for (fake.route_recovery_statuses.items[pushed..]) |status| {
        try std.testing.expectEqual(@as(?Failure.Kind, null), status.failure);
    }
}

test "the session log gets each status once per kind and attempt, and the outcome" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    // The countdown: three `waiting` updates in one wait, then a retry, then success.
    _ = try request.start(false, null);
    _ = try request.failed(.{ .kind = .rate_limited, .retry_after_ms = 3_000 });
    _ = (try request.waitForSend()).?;
    request.responding();
    try request.succeeded();

    const pushed = fake.route_recovery_statuses.items;
    const saved = fake.saved_route_recovery_statuses.items;
    try std.testing.expect(pushed.len > saved.len);
    try std.testing.expectEqual(@as(usize, 3), saved.len);
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.waiting, saved[0].kind);
    try std.testing.expectEqual(@as(usize, 1), saved[0].attempt);
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.retrying, saved[1].kind);
    try std.testing.expectEqual(@as(usize, 2), saved[1].attempt);
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.recovered, saved[2].kind);
    try std.testing.expectEqual(@as(usize, 2), saved[2].attempt);
    for (saved, 0..) |status, i| {
        try std.testing.expectEqual(@as(?Failure.Kind, .rate_limited), status.failure);
        if (i == 0) continue;
        const before = saved[i - 1];
        try std.testing.expect(before.kind != status.kind or before.attempt != status.attempt);
    }
}

test "responding from two threads at once delivers one responding" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = try request.start(false, null);
    for (0..50) |_| {
        _ = try request.failed(.{ .kind = .dropped });
        _ = (try request.waitForSend()).?;
        const clears = fake.route_recovery_clear_count;
        const racer = try std.Thread.spawn(.{}, RequestRecovery.responding, .{&request});
        request.responding();
        racer.join();
        // The retrying status clears exactly once per send.
        try std.testing.expectEqual(clears + 1, fake.route_recovery_clear_count);
    }
}

test "a host that cannot ask resends a blocked reply at once and never shows the question" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = try request.start(false, null);
    for (0..3) |_| {
        try std.testing.expectEqual(Send{}, (try request.failed(.{ .kind = .content_filter })).?);
    }
    try std.testing.expectEqual(@as(u16, 4), request.attempt());
    // The fourth block needs the user, whom this host cannot ask.
    try std.testing.expectEqual(@as(?Send, null), try request.failed(.{ .kind = .content_filter }));
    const statuses = fake.route_recovery_statuses.items;
    try std.testing.expectEqual(@as(usize, 3), statuses.len);
    for (statuses) |status| try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.retrying, status.kind);
    try std.testing.expectEqualStrings("Blocked by the content filter · retrying (3/3)", statuses[2].text.slice());
}

test "a host that can ask resends a blocked reply at once, then shows the question" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var continue_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    request.continue_flag = &continue_flag;
    defer request.deinit();

    _ = try request.start(false, null);
    for (0..3) |_| {
        try std.testing.expectEqual(Send{}, (try request.failed(.{ .kind = .content_filter })).?);
    }
    try std.testing.expectEqual(@as(?Send, null), try request.failed(.{ .kind = .content_filter }));
    const statuses = fake.route_recovery_statuses.items;
    try std.testing.expectEqual(@as(usize, 4), statuses.len);
    try std.testing.expectEqualStrings("Blocked by the content filter · retrying (3/3)", statuses[2].text.slice());
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.need_user, statuses[3].kind);
    // Enter sends it again.
    continue_flag.store(true, .seq_cst);
    try std.testing.expectEqual(Send{}, (try request.waitForSend()).?);
    try std.testing.expectEqual(@as(u16, 5), request.attempt());
}

test "a provider switch ends a wait for the person with no send, and nothing else" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var continue_flag = std.atomic.Value(bool).init(false);
    var end_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    request.continue_flag = &continue_flag;
    request.end_flag = &end_flag;
    defer request.deinit();

    // A switch from before the request answers none of its waits.
    end_flag.store(true, .seq_cst);
    _ = try request.start(false, null);
    try std.testing.expect(!end_flag.load(.seq_cst));

    // A wait to resend after a server error is not the person's to end.
    try std.testing.expectEqual(@as(?Send, null), try request.failed(.{ .kind = .server }));
    end_flag.store(true, .seq_cst);
    try std.testing.expect((try request.waitForSend()) != null);
    try std.testing.expect(!request.endedForSwitch());
    try std.testing.expect(!end_flag.load(.seq_cst));

    try std.testing.expectEqual(@as(?Send, null), try request.failed(.{ .kind = .rejected }));
    const attempts = request.attempt();
    end_flag.store(true, .seq_cst);
    try std.testing.expectEqual(@as(?Send, null), try request.waitForSend());
    try std.testing.expect(request.endedForSwitch());
    try std.testing.expect(!cancel_flag.load(.seq_cst));
    try std.testing.expectEqual(attempts, request.attempt());
}

test "a healthy request shows nothing and reports no recovery" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = try request.start(true, null);
    request.responding();
    try request.succeeded();
    try std.testing.expectEqual(@as(usize, 0), fake.route_recovery_statuses.items.len);
    try std.testing.expectEqual(@as(usize, 0), fake.route_recovery_clear_count);
}

const StoredSignInProbe = struct {
    found_after: usize,
    checks: usize = 0,

    fn check(raw: *anyopaque) bool {
        const self: *StoredSignInProbe = @ptrCast(@alignCast(raw));
        self.checks += 1;
        return self.checks > self.found_after;
    }
};

test "a request waiting for a sign-in resends once another fx process saves a login" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    var deps = fake.deps();
    // The host hears of the resend, which no answer of its own started.
    const Host = struct {
        var resumed: usize = 0;
        fn storedSignInResumed(_: *anyopaque) void {
            resumed += 1;
        }
    };
    Host.resumed = 0;
    deps.stored_sign_in_resumed = Host.storedSignInResumed;
    var cancel_flag = std.atomic.Value(bool).init(false);
    var continue_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    request.continue_flag = &continue_flag;
    defer request.deinit();
    var probe = StoredSignInProbe{ .found_after = 2 };
    request.sign_in_renewed = .{ .ctx = &probe, .check = StoredSignInProbe.check };

    _ = try request.start(false, null);
    try std.testing.expect(try request.failed(.{ .kind = .sign_in }) == null);
    const waited_from_ms = request.nowMs();
    try std.testing.expectEqual(Send{}, (try request.waitForSend()).?);
    try std.testing.expectEqual(@as(usize, 3), probe.checks);
    try std.testing.expectEqual(@as(usize, 1), Host.resumed);
    try std.testing.expectEqual(@as(u16, 2), request.attempt());
    // About a second apart, and long before the wait's own next try.
    const waited_ms = request.nowMs() - waited_from_ms;
    try std.testing.expect(waited_ms >= 3 * sign_in_check_ms);
    try std.testing.expect(waited_ms < 60 * 1000);
}

test "a sign-in that finishes while a sign-in resend is on the wire sends again when that resend fails" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var continue_flag = std.atomic.Value(bool).init(false);
    var closed_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    request.continue_flag = &continue_flag;
    request.sign_in_closed_flag = &closed_flag;
    defer request.deinit();

    _ = try request.start(false, null);
    try std.testing.expect(try request.failed(.{ .kind = .sign_in }) == null);
    // The sign-in fx opened closes, so the request tries its saved login.
    closed_flag.store(true, .seq_cst);
    try std.testing.expectEqual(Send{}, (try request.waitForSend()).?);
    try std.testing.expectEqual(@as(u16, 2), request.attempt());
    try std.testing.expect(!closed_flag.load(.seq_cst));
    // The user signs in while that resend is on the wire, and it fails.
    continue_flag.store(true, .seq_cst);
    try std.testing.expectEqual(Send{}, (try request.failed(.{ .kind = .sign_in })).?);
    try std.testing.expectEqual(@as(u16, 3), request.attempt());
    try std.testing.expect(!continue_flag.load(.seq_cst));
}

test "a sign-in during a sign-in resend that then fails on the way waits briefly, then resends" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var continue_flag = std.atomic.Value(bool).init(false);
    var closed_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    request.continue_flag = &continue_flag;
    request.sign_in_closed_flag = &closed_flag;
    defer request.deinit();

    _ = try request.start(false, null);
    try std.testing.expect(try request.failed(.{ .kind = .sign_in }) == null);
    closed_flag.store(true, .seq_cst);
    try std.testing.expectEqual(Send{}, (try request.waitForSend()).?);
    // The user signs in while that resend is on the wire, and the connection
    // drops. The turn loop's transient sites take their send from
    // `waitForSend`, so `failed` must not hand one back here.
    continue_flag.store(true, .seq_cst);
    try std.testing.expect(try request.failed(.{ .kind = .dropped }) == null);
    try std.testing.expect(!continue_flag.load(.seq_cst));
    try std.testing.expectEqual(Send{}, (try request.waitForSend()).?);
    try std.testing.expectEqual(@as(u16, 3), request.attempt());
}

test "a continue or a closed sign-in before an ordinary failure answers nothing" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var continue_flag = std.atomic.Value(bool).init(false);
    var closed_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    request.continue_flag = &continue_flag;
    request.sign_in_closed_flag = &closed_flag;
    defer request.deinit();

    _ = try request.start(false, null);
    continue_flag.store(true, .seq_cst);
    closed_flag.store(true, .seq_cst);
    try std.testing.expect(try request.failed(.{ .kind = .dropped }) == null);
    try std.testing.expect(!continue_flag.load(.seq_cst));
    try std.testing.expect(!closed_flag.load(.seq_cst));
    // The request still waits, then resends.
    _ = (try request.waitForSend()).?;
    try std.testing.expectEqual(@as(u16, 2), request.attempt());
}

test "a model pick claimed for the wait a failure opens answers it, also when it came before the report" {
    const worker_runtime = @import("../worker_runtime.zig");
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var worker: worker_runtime.WorkerRuntime = .{};
    worker.active_turn_id = 7;
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    request.continue_flag = &worker.recovery_continue_requested;
    request.model_pick_flag = &worker.recovery_model_picked;
    defer request.deinit();

    _ = try request.start(false, null);
    const wait_gen = worker.beginMissingModelWait(.{
        .turn_id = 7,
        .provider = .gateway,
        .credential_source = .ai_gateway_api_key,
        .model = "alpha",
        .account_id = null,
        .gateway_team = null,
    });
    // The person picks as soon as the error shows, before fx reports it.
    try std.testing.expect(worker.tryContinueMissingModelWait(.{
        .expected_generation = wait_gen,
        .provider = .gateway,
        .credential_source = .ai_gateway_api_key,
        .account_id = null,
        .gateway_team = null,
        .model = "beta",
    }));
    try std.testing.expect(try request.failedWithPickWait(.{ .kind = .rejected }) == null);
    try std.testing.expect(request.waitsForUser());

    // The wait takes the pick at once and sends on the picked model.
    _ = (try request.waitForSend()).?;
    try std.testing.expect(request.takePickedModel());
    const selection = worker.takeContinueSelectionForGeneration(wait_gen) orelse return error.TestExpectedSelection;
    try std.testing.expectEqualStrings("beta", selection.modelText());
}

test "a model pick before an ordinary failure answers nothing, and one before a resend of fx's own is dropped" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var continue_flag = std.atomic.Value(bool).init(false);
    var pick_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    request.continue_flag = &continue_flag;
    request.model_pick_flag = &pick_flag;
    defer request.deinit();

    _ = try request.start(false, null);
    pick_flag.store(true, .seq_cst);
    try std.testing.expect(try request.failed(.{ .kind = .rejected }) == null);
    try std.testing.expect(!pick_flag.load(.seq_cst));
    try std.testing.expect(request.waitsForUser());
    try std.testing.expect(!request.takePickedModel());

    // A wait the module never opens, as for a refusal of effort updates it
    // resends without, takes no pick.
    var second = RequestRecovery.init(&deps, &cancel_flag, .{});
    second.continue_flag = &continue_flag;
    second.model_pick_flag = &pick_flag;
    defer second.deinit();
    _ = try second.start(false, null);
    pick_flag.store(true, .seq_cst);
    try std.testing.expect(try second.failedWithPickWait(.{ .kind = .rejected, .updates_refused = true }) != null);
    try std.testing.expect(!pick_flag.load(.seq_cst));
    try std.testing.expect(!second.takePickedModel());
}

test "Esc during a wait stops waiting and cancel clears the status" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    var cancel_flag = std.atomic.Value(bool).init(false);
    fake.cancel_on_auto_retry_status = &cancel_flag;
    const deps = fake.deps();
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = try request.start(false, null);
    _ = try request.failed(.{ .kind = .rate_limited, .retry_after_ms = 20_000 });
    try std.testing.expect(cancel_flag.load(.seq_cst));
    try std.testing.expect(try request.waitForSend() == null);
    try std.testing.expectEqual(@as(u16, 1), request.attempt());

    try request.cancel();
    try std.testing.expectEqual(@as(usize, 1), fake.route_recovery_clear_count);
    // A cancelled request ignores later events.
    try request.succeeded();
    try std.testing.expectEqual(@as(usize, 1), fake.route_recovery_statuses.items.len);
}

test "three server errors in a row with Fast on resend without Fast" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = try request.start(true, null);
    for (0..2) |_| {
        _ = try request.failed(.{ .kind = .server });
        try std.testing.expectEqual(Send{}, (try request.waitForSend()).?);
    }
    _ = try request.failed(.{ .kind = .server });
    const send = (try request.waitForSend()).?;
    try std.testing.expect(send.no_fast);
    try std.testing.expect(request.send.no_fast);
    const retrying = fake.route_recovery_statuses.items[fake.route_recovery_statuses.items.len - 1];
    try std.testing.expect(std.mem.startsWith(u8, retrying.text.slice(), "Gateway error · retrying without Fast (try 4)"));

    // The rest of the request stays off Fast.
    _ = try request.failed(.{ .kind = .dropped });
    try std.testing.expect((try request.waitForSend()).?.no_fast);
}

test "a server's Retry-After is honored up to the 30 second ceiling" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = try request.start(false, null);
    _ = try request.failed(.{ .kind = .server, .retry_after_ms = 3_000 });
    try std.testing.expectEqualStrings("Gateway error · in 3s (try 2)", fake.route_recovery_statuses.items[0].text.slice());
    var started_ms = request.nowMs();
    _ = (try request.waitForSend()).?;
    try std.testing.expectEqual(@as(u64, 3_000), request.nowMs() - started_ms);

    _ = try request.failed(.{ .kind = .server, .retry_after_ms = 120_000 });
    try std.testing.expect(std.mem.startsWith(u8, fake.route_recovery_statuses.items[fake.route_recovery_statuses.items.len - 1].text.slice(), "Gateway error · in 30s (try 3)"));
    started_ms = request.nowMs();
    _ = (try request.waitForSend()).?;
    try std.testing.expectEqual(@as(u64, 30_000), request.nowMs() - started_ms);
}

test "the countdown refreshes once a second while waiting" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = try request.start(false, null);
    _ = try request.failed(.{ .kind = .rate_limited, .retry_after_ms = 3_000 });
    _ = (try request.waitForSend()).?;
    var buf: [8][]const u8 = undefined;
    const texts = statusTexts(&fake, &buf);
    try std.testing.expectEqual(@as(usize, 4), texts.len);
    try std.testing.expectEqualStrings("Rate limited · in 3s (try 2)", texts[0]);
    try std.testing.expectEqualStrings("Rate limited · in 2s (try 2)", texts[1]);
    try std.testing.expectEqualStrings("Rate limited · in 1s (try 2)", texts[2]);
    try std.testing.expectEqualStrings("Rate limited · retrying (try 2)", texts[3]);
}

test "a silent resend keeps its retry status on the host through a minute of ticks" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = try request.start(false, null);
    _ = try request.failed(.{ .kind = .dropped });
    _ = (try request.waitForSend()).?;
    const clears_before = fake.route_recovery_clear_count;
    // The ticker's own tick, once a second while the model is silent.
    var second: usize = 0;
    while (second < 60) : (second += 1) {
        _ = request.virtual_now_ms.fetchAdd(1_000, .seq_cst);
        try std.testing.expect(try request.event(.tick) == null);
    }

    try std.testing.expectEqual(clears_before, fake.route_recovery_clear_count);
    const shown = fake.route_recovery_statuses.items[fake.route_recovery_statuses.items.len - 1];
    try std.testing.expectEqualStrings("Connection lost · retrying (try 2)", shown.text.slice());
}

/// Puts a request in a sign-in wait's resend, on the wire, with its ticker on.
fn startSignInResend(request: *RequestRecovery, closed_flag: *std.atomic.Value(bool)) !void {
    request.sign_in_closed_flag = closed_flag;
    request.ticker_enabled = true;
    _ = try request.start(false, null);
    try std.testing.expect(try request.failed(.{ .kind = .sign_in }) == null);
    closed_flag.store(true, .seq_cst);
    try std.testing.expectEqual(Send{}, (try request.waitForSend()).?);
    request.beginSend();
    try std.testing.expect(request.ticker != null);
}

/// Passes each status on to the fake host and tells the test it arrived.
const StatusSignal = struct {
    var forward: *const fn (ctx: *anyopaque, status: types.RouteRecoveryStatus) anyerror!void = undefined;
    var shown: std.Io.Event = .unset;

    fn push(ctx: *anyopaque, status: types.RouteRecoveryStatus) anyerror!void {
        try forward(ctx, status);
        shown.set(io_mod.getIo());
    }
};

test "the ticker counts a sign-in resend's wait on the wire, and the send's end stops it" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    var deps = fake.deps();
    StatusSignal.forward = deps.push_route_recovery_status;
    deps.push_route_recovery_status = StatusSignal.push;
    var cancel_flag = std.atomic.Value(bool).init(false);
    var closed_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();
    try startSignInResend(&request, &closed_flag);

    // The wait's seconds move on, and the ticker shows them with no event
    // from the turn loop.
    const io = io_mod.getIo();
    StatusSignal.shown.reset();
    _ = request.virtual_now_ms.fetchAdd(5_000, .seq_cst);
    // A timeout leaves the check below to fail.
    StatusSignal.shown.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }) catch {};
    try std.testing.expect(StatusSignal.shown.isSet());

    const ended_from_ms = io_mod.awakeMilliTimestamp();
    request.endSend();
    try std.testing.expect(io_mod.awakeMilliTimestamp() - ended_from_ms < 1_000);
    try std.testing.expect(request.ticker == null);
}

test "Esc and then the request's close while a resend is on the wire stop the ticker" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var closed_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    // An error before the timed close below still ends the ticker, which
    // holds `request` (RULES D7).
    var closed = false;
    defer if (!closed) request.deinit();
    try startSignInResend(&request, &closed_flag);

    cancel_flag.store(true, .seq_cst);
    try request.cancel();
    // The turn ends with the send still out: `deinit` alone ends the ticker.
    const closed_from_ms = io_mod.awakeMilliTimestamp();
    request.deinit();
    closed = true;
    try std.testing.expect(io_mod.awakeMilliTimestamp() - closed_from_ms < 1_000);
    try std.testing.expect(request.ticker == null);
}

test "beginSend skips the ticker for a first send with nothing shown or polling" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();
    request.ticker_enabled = true;

    _ = (try request.start(false, null)).?;
    request.beginSend();
    try std.testing.expect(request.ticker == null);
    const sink = request.stageSink();
    sink.emit_fn(sink.context, .connecting);
    try std.testing.expect(request.ticker == null);
    try std.testing.expectEqual(@as(usize, 0), fake.route_recovery_statuses.items.len);
    request.endSend();
    try std.testing.expect(request.ticker == null);
}

test "beginSend skips the ticker when the host discards recovery statuses" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    var deps = fake.deps();
    deps.push_route_recovery_status = runtime_deps.discardRouteRecoveryStatus;
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();
    request.ticker_enabled = true;

    _ = (try request.start(false, null)).?;
    _ = try request.failed(.{ .kind = .dropped });
    _ = (try request.waitForSend()).?;
    const saved_before_send = fake.saved_route_recovery_statuses.items.len;
    request.beginSend();
    try std.testing.expect(request.ticker == null);
    const sink = request.stageSink();
    sink.emit_fn(sink.context, .connecting);
    try std.testing.expectEqual(saved_before_send, fake.saved_route_recovery_statuses.items.len);
    request.endSend();
    try request.succeeded();
    try std.testing.expectEqual(saved_before_send + 1, fake.saved_route_recovery_statuses.items.len);
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.recovered, fake.saved_route_recovery_statuses.items[saved_before_send].kind);

    var closed_flag = std.atomic.Value(bool).init(false);
    var polling = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer polling.deinit();
    polling.sign_in_closed_flag = &closed_flag;
    polling.ticker_enabled = true;
    _ = (try polling.start(false, null)).?;
    try std.testing.expect(try polling.failed(.{ .kind = .sign_in }) == null);
    closed_flag.store(true, .seq_cst);
    _ = (try polling.waitForSend()).?;
    polling.beginSend();
    try std.testing.expect(polling.ticker == null);
    polling.endSend();
}

test "beginSend runs the ticker for an active retry on a host that displays statuses" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    var deps = fake.deps();
    StatusSignal.forward = deps.push_route_recovery_status;
    deps.push_route_recovery_status = StatusSignal.push;
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();
    request.ticker_enabled = true;

    _ = (try request.start(false, null)).?;
    _ = try request.failed(.{ .kind = .dropped });
    _ = (try request.waitForSend()).?;
    request.beginSend();
    try std.testing.expect(request.ticker != null);

    const sink = request.stageSink();
    sink.emit_fn(sink.context, .connecting);
    const io = io_mod.getIo();
    StatusSignal.shown.reset();
    _ = request.virtual_now_ms.fetchAdd(5_000, .seq_cst);
    StatusSignal.shown.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }) catch {};
    try std.testing.expect(StatusSignal.shown.isSet());

    request.endSend();
    try std.testing.expect(request.ticker == null);
    const latest = fake.route_recovery_statuses.items[fake.route_recovery_statuses.items.len - 1];
    try std.testing.expectEqualStrings("Connecting (5s) · try 2", latest.text.slice());
}

test "a failure tells its hook whether fx sends the request again on its own" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();
    const Hook = struct {
        answers: [4]bool = @splat(false),
        count: usize = 0,
        fn noted(raw: *anyopaque, retries_on_its_own: bool) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.answers[self.count] = retries_on_its_own;
            self.count += 1;
        }
    };
    var hook: Hook = .{};
    request.failure_noted = .{ .ctx = &hook, .noted = Hook.noted };

    _ = try request.start(false, null);
    _ = try request.failed(.{ .kind = .dropped });
    _ = (try request.waitForSend()).?;
    _ = try request.failed(.{ .kind = .server });
    _ = (try request.waitForSend()).?;
    // Only the user can fix this one, so fx makes no try on its own.
    _ = try request.failed(.{ .kind = .quota });

    try std.testing.expectEqual(@as(usize, 3), hook.count);
    try std.testing.expectEqualSlices(bool, &.{ true, true, false }, hook.answers[0..3]);
}

test "a too long request's hook hears only the answer after the repeated report" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();
    const Hook = struct {
        count: usize = 0,
        retries_on_its_own: bool = true,
        fn noted(raw: *anyopaque, retries_on_its_own: bool) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.count += 1;
            self.retries_on_its_own = retries_on_its_own;
        }
    };
    var hook: Hook = .{};
    request.failure_noted = .{ .ctx = &hook, .noted = Hook.noted };

    _ = try request.start(false, null);
    try std.testing.expect((try request.failed(.{ .kind = .too_long })).?.compact_first);
    try std.testing.expectEqual(@as(usize, 0), hook.count);
    // The compacted request is still too long, so the user is asked.
    try std.testing.expect(try request.failed(.{ .kind = .too_long }) == null);
    try std.testing.expectEqual(@as(usize, 1), hook.count);
    try std.testing.expect(!hook.retries_on_its_own);
}

fn tryOf(resend: ?types.OwnResend) ?u16 {
    const value = resend orelse return null;
    return value.try_number;
}

test "fx's own resend keeps the status row's cause, as it was when the module sent it" {
    var fake = recordingFake();
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = (try request.start(false, null)).?;
    _ = try request.failed(.{ .kind = .server, .retry_after_ms = 1_000 });
    _ = (try request.waitForSend()).?;
    // The write before the send carries the cause with the try.
    const saved = request.sendRecord().save.own_resend.?;
    try std.testing.expectEqual(@as(u16, 2), saved.try_number);
    try std.testing.expectEqualStrings("Gateway error", saved.recordCause().?);
    const taken = request.takeOwnResend().?;
    // The next failure names another cause; the taken copy keeps its own.
    try std.testing.expect(try request.failed(.{ .kind = .content_filter }) != null);
    try std.testing.expectEqualStrings("Gateway error", taken.recordCause().?);
    const blocked = request.takeOwnResend().?;
    try std.testing.expectEqual(@as(u16, 3), blocked.try_number);
    try std.testing.expectEqualStrings("Blocked by the content filter", blocked.recordCause().?);
    // A resend the status line names no failure for keeps the try alone.
    try std.testing.expect(try request.failed(.{ .kind = .rejected, .updates_refused = true }) != null);
    const refused = request.takeOwnResend().?;
    try std.testing.expectEqual(@as(u16, 4), refused.try_number);
    try std.testing.expectEqual(@as(?[]const u8, null), refused.recordCause());
}

test "only a send the module makes on its own after a failure counts as its own resend, once" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = try request.start(false, null);
    try std.testing.expectEqual(@as(?u16, null), tryOf(request.takeOwnResend()));
    _ = try request.failed(.{ .kind = .dropped });
    _ = (try request.waitForSend()).?;
    try std.testing.expectEqual(@as(?u16, 2), request.ownResendTry());
    try std.testing.expectEqual(@as(?u16, 2), tryOf(request.takeOwnResend()));
    // A send fx makes inside the module's send, such as after a compaction,
    // finds it taken.
    try std.testing.expectEqual(@as(?u16, null), tryOf(request.takeOwnResend()));
    // A blocked reply goes again at once, on fx's own.
    try std.testing.expect(try request.failed(.{ .kind = .content_filter }) != null);
    try std.testing.expectEqual(@as(?u16, 3), tryOf(request.takeOwnResend()));
    // The user's answer sends it again, which is no resend of fx's own.
    _ = try request.failed(.{ .kind = .rejected });
    _ = (try request.userContinue()).?;
    try std.testing.expectEqual(@as(?u16, null), tryOf(request.takeOwnResend()));
    // Nor is the resend a wait for a sign-in makes on its own: the request
    // still waits for the user, as its status line says.
    _ = try request.failed(.{ .kind = .sign_in });
    _ = request.virtual_now_ms.fetchAdd(181_000, .seq_cst);
    try std.testing.expect(try request.event(.tick) != null);
    try std.testing.expectEqual(@as(?u16, null), tryOf(request.takeOwnResend()));
}

test "no resend of fx's own outlives the send it was for" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = try request.start(false, null);
    // The compacted send fails the same way without going out, and the
    // module asks the user.
    try std.testing.expect((try request.failed(.{ .kind = .too_long })).?.compact_first);
    try std.testing.expect(try request.failed(.{ .kind = .too_long }) == null);
    try std.testing.expectEqual(@as(?u16, null), request.ownResendTry());
    // Esc before a blocked reply's resend goes out leaves nothing to send.
    _ = (try request.userContinue()).?;
    try std.testing.expect(try request.failed(.{ .kind = .content_filter }) != null);
    try request.cancel();
    try std.testing.expectEqual(@as(?u16, null), request.ownResendTry());
}

test "a resend after a sign-in that finished on the wire is the user's, not fx's own" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var continue_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    request.continue_flag = &continue_flag;
    defer request.deinit();

    _ = try request.start(false, null);
    _ = try request.failed(.{ .kind = .sign_in });
    _ = request.virtual_now_ms.fetchAdd(181_000, .seq_cst);
    // The wait's own resend goes out with the old login.
    try std.testing.expect(try request.event(.tick) != null);
    try std.testing.expectEqual(@as(?u16, null), tryOf(request.takeOwnResend()));
    // The user signs in while it is on the wire, and it fails.
    continue_flag.store(true, .seq_cst);
    try std.testing.expect(try request.failed(.{ .kind = .sign_in }) != null);
    try std.testing.expectEqual(@as(?u16, null), tryOf(request.takeOwnResend()));
}

test "a resumed request names its tries from the try that was cut off" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var first: recovery.State = .{};
    const on_the_wire = recovery.step(&first, .{ .start = .{} }, 1_000).save.?;
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    // The resume is try 2 and no retry of fx's own; this process made one send.
    try std.testing.expect(try request.start(false, .{ .record = on_the_wire }) != null);
    try std.testing.expectEqual(@as(u16, 2), request.tryNumber());
    try std.testing.expectEqual(@as(u16, 1), request.attempt());
    try std.testing.expectEqual(@as(?u16, null), tryOf(request.takeOwnResend()));
    _ = try request.failed(.{ .kind = .server });
    _ = (try request.waitForSend()).?;
    try std.testing.expectEqual(@as(u16, 3), request.tryNumber());
    try std.testing.expectEqual(@as(?u16, 3), tryOf(request.takeOwnResend()));
}

/// The try a module status's text names, `(try N)`.
fn namedTry(text: []const u8) ?usize {
    const open = "(try ";
    const start = (std.mem.find(u8, text, open) orelse return null) + open.len;
    const end = std.mem.findScalarPos(u8, text, start, ')') orelse return null;
    return std.fmt.parseInt(usize, text[start..end], 10) catch null;
}

test "a resumed request reports the try its status names" {
    const Ending = enum { succeeds, fails, passes_budget };
    for ([_]Ending{ .succeeds, .fails, .passes_budget }) |ending| {
        var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
        defer fake.deinit();
        const deps = fake.deps();
        var cancel_flag = std.atomic.Value(bool).init(false);
        var first: recovery.State = .{};
        const on_the_wire = recovery.step(&first, .{ .start = .{} }, 1_000).save.?;
        var request = RequestRecovery.init(&deps, &cancel_flag, .{});
        defer request.deinit();
        if (ending == .passes_budget) request.retry_budget_ms = recovery.min_test_retry_budget_ms;

        _ = try request.start(false, .{ .record = on_the_wire });
        switch (ending) {
            .succeeds, .fails => {
                _ = try request.failed(.{ .kind = .server });
                _ = (try request.waitForSend()).?;
                if (ending == .succeeds) try request.succeeded() else request.endWithError();
            },
            .passes_budget => {
                _ = try request.failed(.{ .kind = .server, .retry_after_ms = 1_000 });
                try std.testing.expect(request.budgetExhausted());
                request.endWithError();
            },
        }

        // A wait for try N reports N - 1, the sends so far; try N on the
        // wire reports N.
        const statuses = fake.route_recovery_statuses.items;
        try std.testing.expectEqualStrings("Resuming the interrupted request (try 2)", statuses[0].text.slice());
        for (statuses[0 .. statuses.len - 1]) |status| {
            const named = namedTry(status.text.slice()) orelse return error.TestUnexpectedResult;
            const expected = if (status.kind == .waiting) named - 1 else named;
            std.testing.expectEqual(expected, status.attempt) catch |err| {
                std.debug.print("ending={s} status={s} attempt={d}\n", .{ @tagName(ending), status.text.slice(), status.attempt });
                return err;
            };
        }
        // The ending names the try of the request's latest send.
        const last = statuses[statuses.len - 1];
        const last_try: usize = if (ending == .passes_budget) 2 else 3;
        try std.testing.expectEqual(@as(types.RouteRecoveryStatus.Kind, if (ending == .succeeds) .recovered else .failed), last.kind);
        try std.testing.expectEqual(last_try, last.attempt);
    }
}

test "a resumed request traces this process's sends beside the try its reports name" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);
    defer debug_trace.resetForTest();

    var fake = support.FakeAgentRuntimeDeps.init(alloc);
    defer fake.deinit();
    // A host that saves the record, so the resend's record is live when the
    // budget drops it.
    fake.enable_recovery_record = true;
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var first: recovery.State = .{};
    const on_the_wire = recovery.step(&first, .{ .start = .{} }, 1_000).save.?;
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();
    request.retry_budget_ms = recovery.min_test_retry_budget_ms;

    // The resume is this process's first send and the request's try 2; the
    // budget then ends the request, which clears the module's state.
    _ = try request.start(false, .{ .record = on_the_wire });
    try std.testing.expect(request.sendRecord() == .save);
    _ = try request.failed(.{ .kind = .server, .retry_after_ms = 1_000 });
    try std.testing.expect(request.budgetExhausted());

    var file = try std.Io.Dir.openFileAbsolute(std.testing.io, trace_path, .{});
    defer file.close(std.testing.io);
    var read_buf: [1024]u8 = undefined;
    var reader = file.reader(std.testing.io, &read_buf);
    const trace = try reader.interface.allocRemaining(alloc, std.Io.Limit.limited(64 * 1024));
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "event=start now_ms=") != null);
    try std.testing.expect(std.mem.find(u8, trace, " attempt=1 try=2 send=true") != null);
    try std.testing.expect(std.mem.find(u8, trace, " attempt=1 try=2 send=false") != null);
    try std.testing.expect(std.mem.find(u8, trace, "cause=server attempt=1 try=2 budget_ms=") != null);
    try std.testing.expect(std.mem.find(u8, trace, "reason=retry_budget_exhausted cause=server attempt=1 try=2") != null);
}

test "a failure past the retry budget makes no try of its own" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    request.retry_budget_ms = recovery.min_test_retry_budget_ms;
    defer request.deinit();
    const Hook = struct {
        retries_on_its_own: bool = true,
        fn noted(raw: *anyopaque, retries_on_its_own: bool) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.retries_on_its_own = retries_on_its_own;
        }
    };
    var hook: Hook = .{};
    request.failure_noted = .{ .ctx = &hook, .noted = Hook.noted };

    _ = try request.start(false, null);
    _ = try request.failed(.{ .kind = .server, .retry_after_ms = 1_000 });
    try std.testing.expect(request.budgetExhausted());
    try std.testing.expect(!hook.retries_on_its_own);
}

test "start tells the host a new request begins" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    var deps = fake.deps();
    const Host = struct {
        var begun: usize = 0;
        fn begin(_: *anyopaque) void {
            begun += 1;
        }
    };
    Host.begun = 0;
    deps.begin_route_recovery_request = Host.begin;
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = try request.start(false, null);
    try std.testing.expectEqual(@as(usize, 1), Host.begun);
}

test "an error after a status reports failed and every exit clears the status" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);

    {
        var request = RequestRecovery.init(&deps, &cancel_flag, .{});
        defer request.deinit();
        _ = try request.start(false, null);
        _ = try request.failed(.{ .kind = .server });
        _ = (try request.waitForSend()).?;
        request.endWithError();
        const last = fake.route_recovery_statuses.items[fake.route_recovery_statuses.items.len - 1];
        try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.failed, last.kind);
        try std.testing.expectEqual(@as(usize, 2), last.attempt);
    }
    // `failed` already ended the status, so the exit adds no clear.
    try std.testing.expectEqual(@as(usize, 0), fake.route_recovery_clear_count);

    const shown = fake.route_recovery_statuses.items.len;
    {
        var request = RequestRecovery.init(&deps, &cancel_flag, .{});
        defer request.deinit();
        _ = try request.start(false, null);
        _ = try request.failed(.{ .kind = .dropped });
        // fx's terminal status reports the result itself.
        try request.replaceStatus(.{ .kind = .terminal_provider_error, .attempt = 1 });
        request.endWithError();
    }
    try std.testing.expectEqual(shown + 2, fake.route_recovery_statuses.items.len);
    try std.testing.expectEqual(@as(usize, 0), fake.route_recovery_clear_count);

    {
        // A request that leaves without an error, such as a compaction handoff,
        // clears the status it still shows.
        var request = RequestRecovery.init(&deps, &cancel_flag, .{});
        defer request.deinit();
        _ = try request.start(false, null);
        _ = try request.failed(.{ .kind = .dropped });
    }
    try std.testing.expectEqual(@as(usize, 1), fake.route_recovery_clear_count);
}

fn recordingFake() support.FakeAgentRuntimeDeps {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    fake.enable_recovery_record = true;
    return fake;
}

test "a send's save travels with its write, and a wait's is written at once" {
    var fake = recordingFake();
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = (try request.start(false, null)).?;
    try std.testing.expectEqual(@as(usize, 0), fake.recovery_record_writes);
    const first = request.sendRecord();
    try std.testing.expect(first == .save);
    // Written once: the next write before a send carries nothing.
    try std.testing.expect(request.sendRecord() == .keep);

    // A wait has no send, so its save goes at once.
    try std.testing.expectEqual(@as(?Send, null), try request.failed(.{ .kind = .dropped }));
    try std.testing.expectEqual(@as(usize, 1), fake.recovery_record_writes);
    try std.testing.expect(!std.mem.eql(u8, &first.save.record, &fake.recovery_record.?));

    _ = (try request.waitForSend()).?;
    try std.testing.expect(request.sendRecord() == .save);
    // The response's write clears it; the success adds nothing.
    try std.testing.expect(request.responseRecord(true) == .clear);
    try request.succeeded();
    try std.testing.expectEqual(@as(usize, 0), fake.recovery_record_clears);
}

test "only the record that goes before fx's own resend names its try" {
    var fake = recordingFake();
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = (try request.start(false, null)).?;
    try std.testing.expectEqual(@as(?u16, null), tryOf(request.sendRecord().save.own_resend));
    // The wait's record goes at once, and it goes before no send.
    _ = try request.failed(.{ .kind = .dropped });
    try std.testing.expectEqual(@as(?u16, null), tryOf(fake.recovery_own_resend));
    _ = (try request.waitForSend()).?;
    try std.testing.expectEqual(@as(?u16, 2), tryOf(request.sendRecord().save.own_resend));
    _ = request.takeOwnResend();
    // A blocked reply goes again at once; a provider with no write before
    // its send flushes the record, with the try.
    try std.testing.expect(try request.failed(.{ .kind = .content_filter }) != null);
    request.flushRecord();
    try std.testing.expectEqual(@as(?u16, 3), tryOf(fake.recovery_own_resend));
    _ = request.takeOwnResend();
    // The user's answer is no resend of fx's own.
    _ = try request.failed(.{ .kind = .rejected });
    _ = (try request.userContinue()).?;
    try std.testing.expectEqual(@as(?u16, null), tryOf(request.sendRecord().save.own_resend));
}

test "a success whose response write never ran clears through the host" {
    var fake = recordingFake();
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = (try request.start(false, null)).?;
    _ = request.sendRecord();
    // An incomplete response keeps the record.
    try std.testing.expect(request.responseRecord(false) == .keep);
    try request.succeeded();
    try std.testing.expectEqual(@as(usize, 1), fake.recovery_record_clears);
}

test "closing saves a clean record that resumes without a death, and nothing replaces it" {
    defer RequestRecovery.resetClosingForTest();
    var fake = recordingFake();
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    {
        var request = RequestRecovery.init(&deps, &cancel_flag, .{});
        defer request.deinit();
        _ = (try request.start(false, null)).?;
        _ = request.sendRecord();
        try std.testing.expectEqual(@as(usize, 1), RequestRecovery.closeActive());
        const saved = fake.recovery_record.?;
        // The dying send's failure saves nothing over it.
        try std.testing.expectEqual(@as(?Send, null), try request.failed(.{ .kind = .dropped }));
        try std.testing.expectEqual(saved, fake.recovery_record.?);
        try std.testing.expectEqual(@as(usize, 0), RequestRecovery.closeActive());
    }
    // Ended requests are not closed.
    try std.testing.expectEqual(@as(usize, 0), RequestRecovery.closeActive());

    var probe: recovery.State = .{};
    const plan = recovery.step(&probe, .{ .start = .{ .resume_from = fake.recovery_record.? } }, 0);
    try std.testing.expect(plan.send != null);
}

test "closing a request of a turn the person cancelled saves no clean record, and nothing after it does (D108)" {
    defer RequestRecovery.resetClosingForTest();
    var fake = recordingFake();
    defer fake.deinit();
    var deps = fake.deps();
    var marks: @import("../../session/turn_marks.zig").TurnMarks = .{};
    marks.request(7);
    deps.turn_cancel = .{ .marks = &marks, .turn = 7 };
    var cancel_flag = std.atomic.Value(bool).init(true);
    {
        var request = RequestRecovery.init(&deps, &cancel_flag, .{});
        defer request.deinit();
        _ = (try request.start(false, null)).?;
        _ = request.sendRecord();
        // `tests/tla/recovery/HeadlessClose.tla` NoCleanAfterCancel.
        try std.testing.expectEqual(@as(usize, 0), RequestRecovery.closeActive());
        try std.testing.expectEqual(@as(?recovery.Record, null), fake.recovery_record);
        _ = try request.failed(.{ .kind = .dropped });
        try std.testing.expectEqual(@as(?recovery.Record, null), fake.recovery_record);
        try std.testing.expect(request.sendRecord() == .keep);
    }
}

test "an exit leaves a waiting request for the next launch, but not one whose turn the person cancelled (D108)" {
    defer RequestRecovery.resetClosingForTest();
    for ([_]bool{ false, true }) |person_cancelled| {
        var fake = recordingFake();
        defer fake.deinit();
        var deps = fake.deps();
        var marks: @import("../../session/turn_marks.zig").TurnMarks = .{};
        deps.turn_cancel = .{ .marks = &marks, .turn = 7 };
        var cancel_flag = std.atomic.Value(bool).init(false);
        var exit_flag = std.atomic.Value(bool).init(false);
        var request = RequestRecovery.init(&deps, &cancel_flag, .{});
        defer request.deinit();
        request.exit_flag = &exit_flag;
        _ = (try request.start(false, null)).?;
        _ = request.sendRecord();
        try std.testing.expectEqual(@as(?Send, null), try request.failed(.{ .kind = .not_sent }));
        try std.testing.expect(request.waitsToResend() and request.recordSaved());
        // Esc, then /quit before the wait saw the cancel.
        if (person_cancelled) marks.request(7);
        cancel_flag.store(true, .seq_cst);
        exit_flag.store(true, .seq_cst);
        if (person_cancelled) {
            try request.cancel();
            try std.testing.expect(!request.isClosed());
        } else {
            try std.testing.expectError(error.TurnYielded, request.cancel());
            try std.testing.expect(request.isClosed());
        }
    }
}

test "a request says it waits to be sent again from its failure on, before any wait starts (D98)" {
    // The out-of-credits and daily-limit cards wait for the person without
    // `waitForSend`, and an exit can come before any wait starts: either way
    // the exit must leave the turn's start capture running.
    for ([_]Failure.Kind{ .quota, .daily_limit, .not_sent, .server }) |kind| {
        var fake = recordingFake();
        defer fake.deinit();
        var deps = fake.deps();
        var cancel_flag = std.atomic.Value(bool).init(false);
        var waits = std.atomic.Value(bool).init(false);
        var request = RequestRecovery.init(&deps, &cancel_flag, .{});
        defer request.deinit();
        request.resend_wait_flag = &waits;
        _ = (try request.start(false, null)).?;
        try std.testing.expect(!waits.load(.seq_cst));
        _ = request.sendRecord();
        try std.testing.expectEqual(@as(?Send, null), try request.failed(.{ .kind = kind }));
        try std.testing.expect(waits.load(.seq_cst));
        try request.cancel();
        try std.testing.expect(!waits.load(.seq_cst));
    }
}

test "a request's wait to be sent again ends with its resend and with the request" {
    var fake = recordingFake();
    defer fake.deinit();
    var deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var waits = std.atomic.Value(bool).init(false);
    {
        var request = RequestRecovery.init(&deps, &cancel_flag, .{});
        defer request.deinit();
        request.resend_wait_flag = &waits;
        _ = (try request.start(false, null)).?;
        _ = request.sendRecord();
        _ = try request.failed(.{ .kind = .not_sent });
        try std.testing.expect(waits.load(.seq_cst));
        try std.testing.expect(try request.userContinue() != null);
        try std.testing.expect(!waits.load(.seq_cst));
        _ = try request.failed(.{ .kind = .not_sent });
        try std.testing.expect(waits.load(.seq_cst));
    }
    try std.testing.expect(!waits.load(.seq_cst));
}

test "a request's wait to be sent again ends when it ends on an error or a provider switch, before deinit" {
    // The turn runs its StopFailure hooks and its end capture after these
    // ends and before `deinit`: an exit then must stop the captures
    // (`WorkerRuntime.requestShutdown`).
    for ([_]Failure.Kind{ .quota, .daily_limit, .not_sent, .server }) |kind| {
        var fake = recordingFake();
        defer fake.deinit();
        var deps = fake.deps();
        var cancel_flag = std.atomic.Value(bool).init(false);
        var waits = std.atomic.Value(bool).init(false);
        var request = RequestRecovery.init(&deps, &cancel_flag, .{});
        defer request.deinit();
        request.resend_wait_flag = &waits;
        _ = (try request.start(false, null)).?;
        _ = request.sendRecord();
        try std.testing.expectEqual(@as(?Send, null), try request.failed(.{ .kind = kind }));
        try std.testing.expect(waits.load(.seq_cst));
        request.endWithError();
        try std.testing.expect(!waits.load(.seq_cst));
    }
    for ([_]Failure.Kind{ .quota, .rejected }) |kind| {
        var fake = recordingFake();
        defer fake.deinit();
        var deps = fake.deps();
        var cancel_flag = std.atomic.Value(bool).init(false);
        var continue_flag = std.atomic.Value(bool).init(false);
        var end_flag = std.atomic.Value(bool).init(false);
        var waits = std.atomic.Value(bool).init(false);
        var request = RequestRecovery.init(&deps, &cancel_flag, .{});
        defer request.deinit();
        request.continue_flag = &continue_flag;
        request.end_flag = &end_flag;
        request.resend_wait_flag = &waits;
        _ = (try request.start(false, null)).?;
        _ = request.sendRecord();
        try std.testing.expectEqual(@as(?Send, null), try request.failed(.{ .kind = kind }));
        try std.testing.expect(waits.load(.seq_cst));
        end_flag.store(true, .seq_cst);
        try std.testing.expect(request.takeEndForSwitch());
        try std.testing.expect(!waits.load(.seq_cst));
    }
}

test "a yield saves a clean record that resumes without a death" {
    defer RequestRecovery.resetClosingForTest();
    var fake = recordingFake();
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    {
        var request = RequestRecovery.init(&deps, &cancel_flag, .{});
        defer request.deinit();
        _ = (try request.start(false, null)).?;
        // The write before the send carries the send's record.
        try std.testing.expect(request.sendRecord() == .save);
        try std.testing.expect(request.closeForYield());
        const saved = fake.recovery_record.?;
        // Once closed, nothing writes over the clean record.
        try std.testing.expect(!request.closeForYield());
        try std.testing.expect(request.sendRecord() == .keep);
        try std.testing.expectEqual(@as(usize, 0), RequestRecovery.closeActive());
        try std.testing.expectEqual(saved, fake.recovery_record.?);
    }
    var probe: recovery.State = .{};
    const plan = recovery.step(&probe, .{ .start = .{ .resume_from = fake.recovery_record.? } }, 0);
    try std.testing.expect(plan.send != null);
}

test "a request reports its record saved from its send until it is closed" {
    var fake = recordingFake();
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    {
        var request = RequestRecovery.init(&deps, &cancel_flag, .{});
        defer request.deinit();
        _ = (try request.start(false, null)).?;
        try std.testing.expect(!request.recordSaved());
        try std.testing.expect(request.sendRecord() == .save);
        try std.testing.expect(request.recordSaved());
        try std.testing.expect(request.closeForYield());
        try std.testing.expect(!request.recordSaved());
    }

    // A host that keeps no record saves nothing with the send.
    var no_record = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer no_record.deinit();
    const no_record_deps = no_record.deps();
    var no_record_request = RequestRecovery.init(&no_record_deps, &cancel_flag, .{});
    defer no_record_request.deinit();
    _ = (try no_record_request.start(false, null)).?;
    try std.testing.expect(no_record_request.sendRecord() == .keep);
    try std.testing.expect(!no_record_request.recordSaved());
}

test "a yield whose clean record does not land leaves the request open with its send's record" {
    var fake = recordingFake();
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = (try request.start(false, null)).?;
    const send_write = request.sendRecord();
    try std.testing.expect(send_write == .save);
    // The write before the send stores the send's record.
    const sent = send_write.save.record;
    fake.recovery_record = sent;
    fake.recovery_record_save_failures = 1;

    // The clean record does not land: the request stays open with the send's record.
    try std.testing.expect(!request.closeForYield());
    try std.testing.expect(request.recordSaved());
    try std.testing.expectEqual(sent, fake.recovery_record.?);

    // The next boundary asks again, and the clean record lands.
    try std.testing.expect(request.closeForYield());
    try std.testing.expect(!request.recordSaved());

    var probe: recovery.State = .{};
    const plan = recovery.step(&probe, .{ .start = .{ .resume_from = fake.recovery_record.? } }, 0);
    try std.testing.expect(plan.send != null);
}

test "a cancelled restart reopens the request and saves its send's record again" {
    var fake = recordingFake();
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = (try request.start(false, null)).?;
    const send_write = request.sendRecord();
    try std.testing.expect(send_write == .save);
    const sent = send_write.save.record;
    fake.recovery_record = sent;
    try std.testing.expect(request.closeForYield());
    const clean = fake.recovery_record.?;

    try request.reopenAfterYield();
    try std.testing.expect(!std.mem.eql(u8, &clean, &fake.recovery_record.?));
    try std.testing.expectEqual(sent, fake.recovery_record.?);
    try std.testing.expect(request.recordSaved());
}

test "a reopen whose send record does not land fails and keeps the request closed" {
    var fake = recordingFake();
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = (try request.start(false, null)).?;
    const send_write = request.sendRecord();
    try std.testing.expect(send_write == .save);
    fake.recovery_record = send_write.save.record;
    try std.testing.expect(request.closeForYield());
    const clean = fake.recovery_record.?;

    fake.recovery_record_save_failures = 1;
    try std.testing.expectError(error.RecordNotSaved, request.reopenAfterYield());
    try std.testing.expect(!request.recordSaved());
    try std.testing.expectEqual(clean, fake.recovery_record.?);
}

/// Reopens `request` on its own thread, as the turn's thread does when a cancelled restart sends again
/// (`after_yield`), a steer (`rebuild`) or a cancel (`cancel`) ends a held restart.
const HeldReopen = struct {
    request: *RequestRecovery,
    kind: enum { after_yield, rebuild, cancel },
    done: std.atomic.Value(bool) = .init(false),
    result: RequestRecovery.ReopenError!void = {},

    fn run(self: *HeldReopen) void {
        switch (self.kind) {
            .after_yield => self.result = self.request.reopenAfterYield(),
            .rebuild => self.result = self.request.reopenForRebuild(),
            .cancel => self.request.reopenToCancel(),
        }
        self.done.store(true, .seq_cst);
    }

    /// Starts the reopen while fx closes and reports whether it held: it began to hold and had not returned
    /// within the deadline, and the request was still closed. Ends the close and joins the thread before it
    /// returns.
    fn heldWhileClosing(self: *HeldReopen) !bool {
        const thread = try std.Thread.spawn(.{}, HeldReopen.run, .{self});
        return self.endHold(thread);
    }

    /// Starts the reopen while the request's lock is busy, so the reopen waits for the lock after it began to
    /// take it. fx then closes, and the close skips the request, which the yield already closed and whose lock
    /// is busy. Once the lock is free, the reopen must see the close and hold, as in `heldWhileClosing`.
    fn heldWhenCloseComesFirst(self: *HeldReopen) !bool {
        const io = io_mod.getIo();
        self.request.mutex.lockUncancelable(io);
        // An earlier reopen's thread can count once more after the last reset, so this reopen waits for a count
        // above the one it starts from.
        const locks_before = RequestRecovery.reopenLocksForTest();
        const thread = std.Thread.spawn(.{}, HeldReopen.run, .{self}) catch |err| {
            self.request.mutex.unlock(io);
            return err;
        };
        const deadline_ms = io_mod.milliTimestamp() + 5000;
        while (RequestRecovery.reopenLocksForTest() == locks_before and io_mod.milliTimestamp() < deadline_ms) {
            // A failed yield only makes this bounded wait look again sooner.
            std.Thread.yield() catch {};
        }
        const began_to_lock = RequestRecovery.reopenLocksForTest() > locks_before;
        const written = RequestRecovery.closeActive();
        self.request.mutex.unlock(io);
        const held = try self.endHold(thread);
        return began_to_lock and held and written == 0;
    }

    fn endHold(self: *HeldReopen, thread: std.Thread) !bool {
        const deadline_ms = io_mod.milliTimestamp() + 5000;
        while (RequestRecovery.heldTurnsForTest() == 0 and !self.done.load(.seq_cst) and io_mod.milliTimestamp() < deadline_ms) {
            // A failed yield only makes this bounded wait look again sooner.
            std.Thread.yield() catch {};
        }
        const held = RequestRecovery.heldTurnsForTest() == 1 and !self.done.load(.seq_cst);
        // While it holds, the request is still closed: nothing it would write replaces the clean record.
        const still_closed = self.request.isClosed();
        RequestRecovery.resetClosingForTest();
        thread.join();
        return held and still_closed;
    }
};

/// A request that yielded for a restart, with the clean record that the yield saved.
fn yieldedRequest(request: *RequestRecovery) !void {
    _ = (try request.start(false, null)).?;
    try std.testing.expect(request.sendRecord() == .save);
    try std.testing.expect(request.closeForYield());
}

test "each reopen of a held restart while fx closes reopens nothing until the close ends" {
    defer RequestRecovery.resetClosingForTest();
    for ([_]@FieldType(HeldReopen, "kind"){ .after_yield, .rebuild, .cancel }) |kind| {
        var fake = recordingFake();
        defer fake.deinit();
        const deps = fake.deps();
        var cancel_flag = std.atomic.Value(bool).init(false);
        var request = RequestRecovery.init(&deps, &cancel_flag, .{});
        defer request.deinit();
        try yieldedRequest(&request);
        const clean = fake.recovery_record.?;
        // A SIGTERM, SIGHUP, or hangup closes fx while the turn is held; the held request keeps its clean record.
        try std.testing.expectEqual(@as(usize, 0), RequestRecovery.closeActive());

        var reopen: HeldReopen = .{ .request = &request, .kind = kind };
        try std.testing.expect(try reopen.heldWhileClosing());
        try reopen.result;
        // After the close ends, only `reopenAfterYield` saves its send's record again.
        if (kind != .after_yield) try std.testing.expectEqual(clean, fake.recovery_record.?);
    }
}

test "each reopen of a held restart holds when the close comes after it began to take the request's lock" {
    defer RequestRecovery.resetClosingForTest();
    for ([_]@FieldType(HeldReopen, "kind"){ .after_yield, .rebuild, .cancel }) |kind| {
        var fake = recordingFake();
        defer fake.deinit();
        const deps = fake.deps();
        var cancel_flag = std.atomic.Value(bool).init(false);
        var request = RequestRecovery.init(&deps, &cancel_flag, .{});
        defer request.deinit();
        try yieldedRequest(&request);
        const clean = fake.recovery_record.?;

        var reopen: HeldReopen = .{ .request = &request, .kind = kind };
        try std.testing.expect(try reopen.heldWhenCloseComesFirst());
        try reopen.result;
        if (kind != .after_yield) try std.testing.expectEqual(clean, fake.recovery_record.?);
    }
}

test "a steer that joins a held restart reopens the request and writes nothing" {
    var fake = recordingFake();
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();
    try yieldedRequest(&request);
    const clean = fake.recovery_record.?;

    try request.reopenForRebuild();
    try std.testing.expect(!request.isClosed());
    try std.testing.expectEqual(clean, fake.recovery_record.?);
    // The rebuilt request's checkpoint saves its send's record.
    try std.testing.expect(request.sendRecord() == .save);
}

test "a request that never yielded cannot be reopened" {
    var fake = recordingFake();
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = (try request.start(false, null)).?;
    try std.testing.expectError(error.NotYielded, request.reopenAfterYield());
    try std.testing.expectError(error.NotYielded, request.reopenForRebuild());
}

test "closing saves a clean record for every request in flight" {
    defer RequestRecovery.resetClosingForTest();
    var main_fake = recordingFake();
    defer main_fake.deinit();
    var subagent_fake = recordingFake();
    defer subagent_fake.deinit();
    var ended_fake = recordingFake();
    defer ended_fake.deinit();
    const main_deps = main_fake.deps();
    const subagent_deps = subagent_fake.deps();
    const ended_deps = ended_fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);

    var main_request = RequestRecovery.init(&main_deps, &cancel_flag, .{});
    defer main_request.deinit();
    _ = (try main_request.start(false, null)).?;
    _ = main_request.sendRecord();
    // A request that starts later and ends first leaves main's registered.
    {
        var ended = RequestRecovery.init(&ended_deps, &cancel_flag, .{});
        defer ended.deinit();
        _ = (try ended.start(false, null)).?;
        _ = ended.sendRecord();
    }
    // Another agent's request starts after main's.
    var subagent_request = RequestRecovery.init(&subagent_deps, &cancel_flag, .{});
    defer subagent_request.deinit();
    _ = (try subagent_request.start(false, null)).?;
    _ = subagent_request.sendRecord();

    try std.testing.expectEqual(@as(usize, 2), RequestRecovery.closeActive());
    for ([_]*const support.FakeAgentRuntimeDeps{ &main_fake, &subagent_fake }) |fake| {
        var probe: recovery.State = .{};
        const plan = recovery.step(&probe, .{ .start = .{ .resume_from = fake.recovery_record.? } }, 0);
        try std.testing.expect(plan.send != null);
    }
    try std.testing.expectEqual(@as(usize, 0), RequestRecovery.closeActive());
}

test "a resumed start at the crash-loop guard sends nothing and ends the request" {
    var fake = recordingFake();
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);

    var probe: recovery.State = .{};
    const record = recovery.step(&probe, .{ .start = .{} }, 0).save.?;
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();
    try std.testing.expectEqual(@as(?Send, null), try request.start(false, .{ .record = record, .crashes = 3 }));
}

test "a request that resumes below the crash-loop guard is not ended as one" {
    var fake = recordingFake();
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);

    var probe: recovery.State = .{};
    const record = recovery.step(&probe, .{ .start = .{} }, 0).save.?;
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();
    try std.testing.expectEqual(Send{}, (try request.start(false, .{ .record = record, .crashes = 2 })).?);
}

/// A record waiting for the user on a quota question.
fn quotaRecord() recovery.Record {
    var probe: recovery.State = .{};
    _ = recovery.step(&probe, .{ .start = .{} }, 0);
    return recovery.step(&probe, .{ .failed = .{ .kind = .quota } }, 0).save.?;
}

test "a continue from before a request does not answer the question it starts with" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var continue_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    request.continue_flag = &continue_flag;
    defer request.deinit();

    // An Enter that reached no waiting request, such as one typed just
    // after the out-of-credits picker's retry.
    continue_flag.store(true, .seq_cst);
    try std.testing.expectEqual(@as(?Send, null), try request.start(false, .{ .record = quotaRecord() }));
    try std.testing.expect(!continue_flag.load(.seq_cst));
    try std.testing.expect(recovery.usesAnswer(&request.state, .user_continue));
    try std.testing.expectEqual(@as(u16, 0), request.attempt());
    // The user's own Enter answers it.
    continue_flag.store(true, .seq_cst);
    try std.testing.expectEqual(Send{}, (try request.waitForSend()).?);
    try std.testing.expectEqual(@as(u16, 1), request.attempt());
}

test "an Enter as soon as a request's first question shows answers it" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    var continue_flag = std.atomic.Value(bool).init(false);
    fake.continue_on_need_user = &continue_flag;
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    request.continue_flag = &continue_flag;
    defer request.deinit();

    try std.testing.expectEqual(@as(?Send, null), try request.start(false, .{ .record = quotaRecord() }));
    try std.testing.expect(continue_flag.load(.seq_cst));
    try std.testing.expectEqual(Send{}, (try request.waitForSend()).?);
    try std.testing.expectEqual(@as(u16, 1), request.attempt());
}

test "a resume that opens on a question reports the try that was cut off" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    // A quota question after try 2, so the try differs from this process's
    // sends, which are none.
    var probe: recovery.State = .{};
    _ = recovery.step(&probe, .{ .start = .{} }, 0);
    _ = recovery.step(&probe, .{ .failed = .{ .kind = .server } }, 0);
    try std.testing.expect(recovery.step(&probe, .tick, 60_000).send != null);
    const record = recovery.step(&probe, .{ .failed = .{ .kind = .quota } }, 60_000).save.?;
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    try std.testing.expectEqual(@as(?Send, null), try request.start(false, .{ .record = record }));
    try std.testing.expectEqual(@as(u16, 0), request.attempt());
    const asked = fake.route_recovery_statuses.items[0];
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.need_user, asked.kind);
    try std.testing.expectEqual(@as(usize, 2), asked.attempt);
    // The request ends before it sends: its `failed` names the same try.
    request.endWithError();
    const last = fake.route_recovery_statuses.items[fake.route_recovery_statuses.items.len - 1];
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.failed, last.kind);
    try std.testing.expectEqual(@as(usize, 2), last.attempt);
}

/// The record a request saves while it waits for a sign-in.
fn signInWaitRecord() recovery.Record {
    var probe: recovery.State = .{};
    _ = recovery.step(&probe, .{ .start = .{} }, 0);
    return recovery.step(&probe, .{ .failed = .{ .kind = .sign_in } }, 0).save.?;
}

test "a sign-in closed before a request does not end the sign-in wait it resumes" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var closed_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    request.sign_in_closed_flag = &closed_flag;
    defer request.deinit();

    // The sign-in of an earlier request closed while that request's resend
    // was on the wire, and the resend went through.
    closed_flag.store(true, .seq_cst);
    try std.testing.expectEqual(@as(?Send, null), try request.start(false, .{ .record = signInWaitRecord() }));
    try std.testing.expect(!closed_flag.load(.seq_cst));
    try std.testing.expect(recovery.usesAnswer(&request.state, .sign_in_closed));
    try std.testing.expectEqual(@as(u16, 0), request.attempt());
    // The sign-in fx opens for this wait closes, and the request tries its
    // saved login.
    closed_flag.store(true, .seq_cst);
    try std.testing.expectEqual(Send{}, (try request.waitForSend()).?);
    try std.testing.expectEqual(@as(u16, 1), request.attempt());
}

test "a sign-in that closes as soon as a resumed sign-in wait shows ends that wait" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    var closed_flag = std.atomic.Value(bool).init(false);
    fake.sign_in_closed_on_sign_in_wait = &closed_flag;
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    request.sign_in_closed_flag = &closed_flag;
    defer request.deinit();

    try std.testing.expectEqual(@as(?Send, null), try request.start(false, .{ .record = signInWaitRecord() }));
    try std.testing.expect(closed_flag.load(.seq_cst));
    try std.testing.expectEqual(Send{}, (try request.waitForSend()).?);
    try std.testing.expectEqual(@as(u16, 1), request.attempt());
}

test "a resend leaves within one wait tick of its jittered deadline" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var below: usize = 0;
    var seed: u64 = 0;
    while (seed < 40) : (seed += 1) {
        var cancel_flag = std.atomic.Value(bool).init(false);
        var request = RequestRecovery.init(&deps, &cancel_flag, .{});
        defer request.deinit();
        request.virtual_now_ms.store(test_epoch_ms + seed * 7_919, .seq_cst);
        _ = try request.start(false, null);
        _ = try request.failed(.{ .kind = .server });
        const failed_at = request.virtual_now_ms.load(.seq_cst);
        _ = (try request.waitForSend()).?;
        const waited = request.virtual_now_ms.load(.seq_cst) - failed_at;
        // The first step is 1 s jittered to 80-100 %: 800 to 1000 ms, plus
        // at most one wait tick.
        try std.testing.expect(waited >= 800 and waited <= 1_000 + wait_tick_ms);
        if (waited <= 950) below += 1;
        _ = try request.cancel();
    }
    // A whole-second tick would put every resend at 1000 ms.
    try std.testing.expect(below >= 10);
}

test "ten thousand failures in a row keep every wait within its cap and never stop retrying" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();
    request.virtual_now_ms.store(test_epoch_ms, .seq_cst);
    _ = try request.start(false, null);
    var longest: u64 = 0;
    for (0..10_000) |_| {
        _ = try request.failed(.{ .kind = .server });
        const failed_at = request.virtual_now_ms.load(.seq_cst);
        _ = (try request.waitForSend()) orelse return error.TestExpectedSend;
        const waited = request.virtual_now_ms.load(.seq_cst) - failed_at;
        longest = @max(longest, waited);
        // The backoff tops out at 30 s; a wait ends within one tick of its time.
        try std.testing.expect(waited <= 30_000 + wait_tick_ms);
    }
    try std.testing.expect(longest >= 24_000);
    _ = try request.cancel();
}

test "a retry budget ends transient retries and emits failed status even on the first failure" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    request.retry_budget_ms = 1_500;
    defer request.deinit();

    _ = try request.start(false, null);
    _ = try request.failed(.{ .kind = .server });
    try std.testing.expect(!request.budgetExhausted());
    _ = (try request.waitForSend()) orelse return error.TestExpectedSend;
    _ = try request.failed(.{ .kind = .server });
    try std.testing.expect(request.budgetExhausted());
    try std.testing.expectEqual(@as(?Send, null), try request.waitForSend());
    request.endWithError();
    const last = fake.route_recovery_statuses.items[fake.route_recovery_statuses.items.len - 1];
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.failed, last.kind);
    try std.testing.expectEqual(@as(?Failure.Kind, .server), last.failure);

    // An oversized Retry-After on attempt 1 ends at once with cause rate_limited.
    var immediate = RequestRecovery.init(&deps, &cancel_flag, .{});
    immediate.retry_budget_ms = 300_000;
    defer immediate.deinit();
    _ = try immediate.start(false, null);
    _ = try immediate.failed(.{ .kind = .rate_limited, .retry_after_ms = 300_001 });
    try std.testing.expect(immediate.budgetExhausted());
    immediate.endWithError();
    const ended = fake.route_recovery_statuses.items[fake.route_recovery_statuses.items.len - 1];
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.failed, ended.kind);
    try std.testing.expectEqual(@as(?Failure.Kind, .rate_limited), ended.failure);
    try std.testing.expectEqual(@as(usize, 1), ended.attempt);
}

test "waitForSend yields early when yield_flag is set with a saved record, and ignores it when waiting for user" {
    var fake = recordingFake();
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var yield_flag = std.atomic.Value(bool).init(true);
    var continue_flag = std.atomic.Value(bool).init(false);

    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();
    request.setYieldControl(&yield_flag, true);

    _ = (try request.start(false, null)).?;
    try std.testing.expect(request.sendRecord() == .save);
    _ = try request.failed(.{ .kind = .server, .retry_after_ms = 10_000 });
    const started_ms = request.nowMs();
    try std.testing.expectEqual(@as(?Send, null), try request.waitForSend());
    try std.testing.expect(request.takeYieldRequested());
    try std.testing.expect(!request.takeYieldRequested());
    try std.testing.expectEqual(started_ms, request.nowMs());

    // Without a saved record, waitForSend does not yield.
    var no_record = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer no_record.deinit();
    const no_record_deps = no_record.deps();
    var plain = RequestRecovery.init(&no_record_deps, &cancel_flag, .{});
    defer plain.deinit();
    plain.setYieldControl(&yield_flag, true);
    _ = (try plain.start(false, null)).?;
    _ = try plain.failed(.{ .kind = .server, .retry_after_ms = 1_000 });
    try std.testing.expect((try plain.waitForSend()) != null);
    try std.testing.expect(!plain.takeYieldRequested());

    // While waiting for the user, waitForSend does not yield for a restart.
    var asking_fake = recordingFake();
    defer asking_fake.deinit();
    const asking_deps = asking_fake.deps();
    var asking = RequestRecovery.init(&asking_deps, &cancel_flag, .{});
    defer asking.deinit();
    asking.continue_flag = &continue_flag;
    asking.setYieldControl(&yield_flag, true);
    _ = (try asking.start(false, null)).?;
    try std.testing.expect(asking.sendRecord() == .save);
    _ = try asking.failed(.{ .kind = .quota });
    continue_flag.store(true, .seq_cst);
    try std.testing.expect((try asking.waitForSend()) != null);
    try std.testing.expect(!asking.takeYieldRequested());
}

test "stageSink updates retry status and backoffSteps reflects module counters" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    const sink = request.stageSink();
    _ = (try request.start(false, null)).?;
    // Attempt 1 stays silent.
    sink.emit_fn(sink.context, .connecting);
    try std.testing.expectEqual(@as(usize, 0), fake.route_recovery_statuses.items.len);

    _ = try request.failed(.{ .kind = .dropped });
    try std.testing.expectEqual(@as(u8, 1), request.backoffSteps().backoff);
    try std.testing.expectEqual(@as(u8, 0), request.backoffSteps().offline);
    _ = (try request.waitForSend()).?;

    sink.emit_fn(sink.context, .connecting);
    try std.testing.expectEqualStrings("Connecting (0s) · try 2", fake.route_recovery_statuses.items[fake.route_recovery_statuses.items.len - 1].text.slice());
    sink.emit_fn(sink.context, .waiting_for_reply);
    try std.testing.expectEqualStrings("Waiting for reply (0s) · try 2", fake.route_recovery_statuses.items[fake.route_recovery_statuses.items.len - 1].text.slice());
}

test "RequestRecovery hasAutoRetried tracks only automatic retries and survives succeeded" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = (try request.start(false, null)).?;
    try std.testing.expect(!request.hasAutoRetried());
    _ = try request.failed(.{ .kind = .dropped });
    _ = (try request.waitForSend()).?;
    try std.testing.expect(request.hasAutoRetried());
    try request.succeeded();
    try std.testing.expect(request.hasAutoRetried());
}
