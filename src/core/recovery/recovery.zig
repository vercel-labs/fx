//! Recovery for one model request.
//!
//! fx reports what happened to a request through `step`, and `step` answers
//! with a `Plan`: save a record, send the request, replace the status line, or
//! finish. The module decides and fx acts. It performs no I/O, reads no clock,
//! starts no thread, keeps no global state, and never allocates, so the same
//! events at the same times always produce the same plans.
//!
//! Only `succeeded` finishes a request successfully. `user_cancel` ends it, an
//! `fx ask` retry budget (`retry_budget_ms`) ends it
//! (`tests/tla/recovery/Recovery.tla` BudgetEnds), and so does a start that
//! counts `crash_loop_after` crashes of its turn (CrashLoopStops). Otherwise
//! every failure waits: for time, or for the user when only they can fix it
//! (NeverGivesUp, Heals). A wait for a sign-in also resends now and then on its
//! own, since a login can work again without the user (SignInPoll). A reply the
//! content filter blocks is resent at once a few times before the request needs
//! the user (FilterBounded). A send whose effort update messages the provider
//! refuses goes again at once without them, once per request
//! (DropsUpdatesOnce). Comments below name the model property that pins each
//! rule.
//!
//! Outside code imports only this file, and this file imports only `std`.
//! `scripts/check-recovery-boundary.sh` enforces both in CI.

const std = @import("std");

/// The one entry point. `now_ms` is `std.Io.Clock.boot` in milliseconds,
/// which keeps counting while the machine sleeps. fx carries out the plan's
/// fields in declaration order and reports what happens as later events.
pub fn step(state: *State, event: Event, now_ms: u64) Plan {
    return switch (event) {
        .start => |start| onStart(state, start, now_ms),
        .responding => onResponding(state),
        .succeeded => onSucceeded(state),
        .failed => |failure| onFailed(state, failure, now_ms),
        .tick => onTick(state, now_ms),
        .user_continue => onUserContinue(state, now_ms),
        .model_picked => onModelPicked(state, now_ms),
        .sign_in_closed => onSignInClosed(state, now_ms),
        .user_cancel => onUserCancel(state),
        .closing => onClosing(state, now_ms),
        .network_up => onNetworkUp(state, now_ms),
        .stage_changed => |stage| onStageChanged(state, stage, now_ms),
    };
}

/// Active transport stage reported for an in-flight send.
pub const SendStage = enum(u8) { none, connecting, sending, waiting_for_reply };

/// What fx reports.
pub const Event = union(enum) {
    /// A new request, or one a previous fx process was running.
    start: Start,
    /// The first byte of the current send's response arrived.
    responding,
    /// The response arrived complete.
    succeeded,
    failed: Failure,
    /// Once a second from `start` until `finish`.
    tick,
    /// Enter, a successful sign-in, or a picker choice that retries.
    user_continue,
    /// The person picked another model for a subagent's request that waits
    /// for them, on its card or in its view. It answers every wait, a daily
    /// limit too: the limit was the old model's, and the resend goes to the
    /// new one (`tests/tla/subagent/ViewWaits.tla` ModelChosen). So does a
    /// Fast that the old model's gateway errors dropped: the new model may
    /// use it again.
    model_picked,
    /// The sign-in fx opened for this request closed without a new login,
    /// for example because its code expired. The saved login may still
    /// work, so a request that waits for a sign-in tries it once now.
    sign_in_closed,
    /// Esc, or quitting fx.
    user_cancel,
    /// SIGHUP or SIGTERM: fx is exiting, and the request resumes next launch.
    closing,
    /// The host observed a route change or wake from sleep.
    network_up,
    /// The transport entered `stage` for the in-flight send.
    stage_changed: SendStage,
};

pub const Start = struct {
    /// A record saved by a previous fx process; null starts a new request,
    /// or resumes one that had no request in flight.
    resume_from: ?Record = null,
    /// The request uses the Fast route, so dropping Fast is a real option.
    fast: bool = false,
    /// Abrupt deaths of the request's turn that the host counted, including
    /// the death this start resumes from. At `crash_loop_after` the request
    /// ends as a crash loop before anything is decoded, saved, or sent.
    crashes: u8 = 0,
    /// The request continues a turn that fx stopped between steps for its
    /// host's restart, at the save before this send, so nothing went out for
    /// it. The record's questions still apply; then the planned send goes out
    /// with no new attempt and nothing on the status line
    /// (`tests/tla/recovery/Recovery.tla` NoFalseAlarm).
    continues: bool = false,
    /// Optional retry budget in milliseconds from the request's first failure;
    /// null keeps retrying transient failures without a time cap. Only `fx ask`
    /// sets this (`tests/tla/recovery/Recovery.tla` BudgetEnds).
    retry_budget_ms: ?u64 = null,
    /// Optional per-request salt mixed into the jitter seed so concurrent
    /// requests started in the same millisecond spread out their retries.
    seed_salt: u64 = 0,
    fallback_switches: u8 = 0,
};

pub const Failure = struct {
    kind: Kind,
    /// The server's Retry-After, for `rate_limited` and `server`. Zero counts
    /// as absent.
    retry_after_ms: ?u32 = null,
    /// A transient failure's own waits before each resend, in order, from
    /// the provider, such as the Google AI Ultra plan's for a 503 or 504.
    /// They replace the backoff, the jitter, and `retry_after_ms`, and their
    /// count caps the resends after such failures: one more ends the request
    /// as `failed` (`tests/tla/recovery/Recovery.tla` ScheduleEnds). Borrowed
    /// for the `step` call.
    resend_waits_ms: ?[]const u32 = null,
    /// With `rejected`: the server refused the effort update messages this
    /// send carried, as a provider the AI Gateway falls back to that takes
    /// none does. Sending again without them is then a real option.
    updates_refused: bool = false,
    refusal: Refusal = .none,
    refusal_from: u2 = 0,
    refusal_to: u2 = 0,
    /// fx's own words for what failed, such as a custom connection that sent
    /// no first response within its bound. The status line shows them in
    /// place of the kind's name until the next failure. Borrowed for the
    /// `step` call; text longer than `max_cause_text_bytes` is left out. The
    /// record never holds them, so a resumed request names its kind.
    cause_text: ?[]const u8 = null,
    /// With `rejected`: the ID of the model fx requested, when the provider
    /// said the model does not exist (`gateway_error_format.namesModelNotFound`).
    /// The card builds its reason from this ID, never from the provider's
    /// wording. Borrowed for the `step` call and never saved.
    model_missing: ?[]const u8 = null,

    /// The failure reflects a local route or address change (such as
    /// `LocalAddressGone`), so backoff resets to the first jittered slot.
    network_changed: bool = false,

    pub const Kind = enum(u8) {
        /// No path to the gateway; nothing was sent.
        offline = 1,
        /// Connection lost, stream cut short or stalled, or garbled.
        dropped,
        /// 5xx, overloaded, or a provider error.
        server,
        rate_limited,
        /// The context window was exceeded.
        too_long,
        /// 400, 404, 422, or an unavailable model: resending unchanged can't help.
        rejected,
        /// Auth refresh failed, or there are no credentials.
        sign_in,
        quota,
        daily_limit,
        content_filter,
        /// The server answered with a stream fx could not read. Waits and
        /// resends as `dropped` does, under its own name.
        unreadable,
        /// The gateway refused a login that fx had just refreshed, so the
        /// login itself is good. Waits and resends as `server` does, under
        /// its own name, and never drops Fast: Fast is not the problem.
        refused,
        /// fx itself failed before the request left, so nothing reached the
        /// provider and sending it again cannot repeat any work. fx cannot
        /// tell when such a cause is gone, so the request waits for the
        /// person, and a relaunch, which can clear it, sends it once.
        not_sent,
    };
    pub const Refusal = enum { none, stop, retry_only, fallback };
};

/// What the module asks fx to do, in field order.
pub const Plan = struct {
    /// Persist, replacing any saved record.
    save: ?Record = null,
    /// Start the request.
    send: ?Send = null,
    /// Replace the status line.
    status: ?Status = null,
    /// Delete the saved record; no more events until the next `start`.
    finish: ?Finish = null,
};

/// How to send. `.{}` is a normal request.
pub const Send = packed struct {
    compact_first: bool = false,
    no_fast: bool = false,
    /// Leave out the request's effort update messages and name the turn's
    /// own effort instead.
    no_effort_updates: bool = false,
    fallback_switches: u2 = 0,
};

/// `crash_loop`: a start found the turn at the guard. Nothing was sent or
/// saved, and the request ends as `cancelled` does.
pub const Finish = enum { succeeded, cancelled, failed, crash_loop };

/// Opaque saved state. fx stores the bytes and hands them back unchanged.
pub const Record = [32]u8;

/// What the status line shows.
pub const Status = struct {
    kind: Kind,
    /// Set when `kind` is `need_user`; tells fx which prompt to show.
    need: ?Need = null,
    /// Canonical wording, shared by every host.
    text: Text = .{},
    /// A form that fits 46 columns; empty when `text` already does.
    short: Text = .{},
    /// With `need_user` and a rejected request whose model is missing: the ID
    /// of the model fx requested. Empty otherwise.
    model_missing: Text = .{},

    pub const Kind = enum { clear, waiting, retrying, need_user };

    pub const Need = enum(u8) {
        sign_in = 1,
        quota,
        content_filter,
        rejected,
        too_long,
        /// Bytes 6 and 7 were `crash_loop` and `stale`, the questions a
        /// resume no longer asks (`retired_need_bytes`).
        daily_limit = 8,

        /// Whether a plain continue (Enter, or a retry) answers this
        /// wait. A daily limit takes none: the same request would hit the
        /// same limit, so only waiting for its reset, another model, a
        /// switch, or Esc ends it. The one rule `usesAnswer`,
        /// `onUserContinue`, and the status row read.
        pub fn takesContinue(self: Need) bool {
            return switch (self) {
                .sign_in, .quota, .content_filter, .rejected, .too_long => true,
                .daily_limit => false,
            };
        }
    };
};

pub const Text = struct {
    len: u8 = 0,
    bytes: [capacity]u8 = @splat(0),

    /// The most `len` counts. A status that starts with a cause text of
    /// `max_cause_text_bytes` still fits with any countdown and attempt.
    pub const capacity = std.math.maxInt(u8);

    pub fn slice(text: *const Text) []const u8 {
        return text.bytes[0..text.len];
    }
};

/// One request's recovery state. fx holds it and passes it to `step`, but
/// never reads or writes its fields. `State{}` comes before the first `start`.
pub const State = struct {
    phase: Phase = .idle,
    flags: Flags = .{},
    need: ?Status.Need = null,
    /// Sends for this request, including the first.
    attempt: u16 = 0,
    /// The most recent failure, which the status line names.
    cause: ?Failure.Kind = null,
    /// Its `Failure.cause_text`, empty when it had none. Never saved.
    cause_text: Text = .{},
    /// fx's own words for why the current sign-in wait started, such as an
    /// older fx that changed the shared login, which its status names in
    /// place of "Sign-in expired" through the wait's own resends. Never saved.
    sign_in_text: Text = .{},
    /// Consecutive failures of `streak_kind`; offline never counts. A
    /// content filter's blocks count here too.
    streak: u8 = 0,
    streak_kind: ?Failure.Kind = null,
    backoff_step: u8 = 0,
    offline_step: u8 = 0,
    /// Jitter state, seeded from `now_ms` and `Start.seed_salt` at `start` so
    /// replays stay exact.
    seed: u32 = 1,
    /// Request time carried over from earlier fx processes.
    carried_ms: u32 = 0,
    /// When this process started or resumed the request.
    started_ms: u64 = 0,
    wait_until_ms: u64 = 0,
    // The rest is never saved.
    fast: bool = false,
    /// The rest of this request goes without its effort update messages. A
    /// new process builds the request again, with them.
    no_effort_updates: bool = false,
    fallback_switches: u8 = 0,
    fallback_from: u2 = 0,
    fallback_to: u2 = 0,
    refusal_retry: bool = false,
    flowing: bool = false,
    retry_label: RetryLabel = .after_failure,
    /// Key of the status line fx is showing; 0 means clear.
    shown: u32 = 0,
    /// When the current wait for a sign-in began. A resend that fails the
    /// same way keeps it, so the status counts the whole wait.
    asked_ms: u64 = 0,
    /// The send on the wire is a resend while waiting for a sign-in.
    polling: bool = false,
    /// What the person answered while that resend was on the wire.
    pending_answer: ?PendingAnswer = null,
    /// Optional budget in milliseconds from `first_failure_ms` (`fx ask`).
    retry_budget_ms: ?u64 = null,
    /// When the first failure of this request happened, for `retry_budget_ms`.
    first_failure_ms: ?u64 = null,
    /// Resends after failures that named their own waits
    /// (`Failure.resend_waits_ms`). A new process counts from zero.
    scheduled_resends: u8 = 0,
    /// Active transport stage of the in-flight send, if reported.
    stage: SendStage = .none,
    /// Boot-clock timestamp when `stage` started, for elapsed-second display.
    stage_started_ms: u64 = 0,
    /// Boot-clock timestamp when `network_up` last shortened a wait, for cooldown.
    last_network_up_ms: ?u64 = null,
};

const Phase = enum(u8) { idle = 0, sending = 1, waiting = 2, need_user = 3 };

/// Saved in the record, so every bit is part of the format.
const Flags = packed struct(u8) {
    clean_exit: bool = false,
    no_fast: bool = false,
    compacted: bool = false,
    unused: u5 = 0,
};

const RetryLabel = enum { after_failure, compacting, resuming, after_sign_in, after_user, after_content_filter, without_effort_updates };

/// An answer that waits for a sign-in resend's result. A picked model
/// changes the request, so it outlasts a continue given with it.
const PendingAnswer = enum { user_continue, model_picked };

// Policy.

/// Waits after dropped, server, and rate-limit failures without a
/// Retry-After hint. The last value repeats for every later wait.
const backoff_ms = [_]u32{ 1_000, 2_000, 4_000, 8_000, 16_000, 30_000 };
/// Waits while offline. Even failed connects consume sockets, DNS lookups, and
/// CPU across concurrent processes, so offline retries back off up to the same
/// 30-second cap (`tests/tla/recovery/RecoveryTimed.tla` WaitBounded).
const offline_ms = [_]u32{ 1_000, 2_000, 5_000, 10_000, 15_000, 30_000 };
/// Waits keep 80 to 100 percent of their table value, so retries from many
/// processes spread out without ever passing the 30-second cap.
const jitter_floor_percent: u32 = 80;
/// Minimum interval between `network_up` wakeups so a route handoff burst
/// cannot repeatedly reset backoff or re-shorten waits.
const network_up_cooldown_ms: u64 = 2_000;
/// Base delay applied when `network_up` shortens a connectivity wait
/// (400 to 500 ms with `jitter_floor_percent = 80`).
const network_up_wake_delay_ms: u32 = 500;
/// Consecutive same-kind failures before trying another way. Public so a
/// host that asks a copy of `State` how it would send next can look this far
/// ahead.
const escalate_after: u8 = 3;
/// Abrupt deaths of one turn, at any point in it, after which fx stops the
/// turn. A close or a yield is not one (`tests/tla/recovery/Recovery.tla`
/// CrashLoopStops).
pub const crash_loop_after: u8 = 3;
/// The notice at the guard. Its "three" must stay true for `crash_loop_after`.
pub const crash_loop_notice = "This turn crashed fx three times, so fx stopped it. Send a message to go on.";
comptime {
    if (crash_loop_after != 3) @compileError("crash_loop_notice says three crashes");
}

pub fn stopsTurn(crashes: u8) bool {
    return crashes >= crash_loop_after;
}

/// How a turn's last run ended, as its host read it back.
pub const Stop = enum {
    /// fx died with the turn running: a crash or a kill.
    crash,
    /// fx closed the turn: SIGHUP, SIGTERM, a terminal hang-up, or a host
    /// that cut the turn off at its own deadline.
    close,
    /// fx stopped the turn between steps for its host's restart.
    yield,
};

/// The turn's abrupt deaths after `stop`, from the `before` it counted until
/// then: a crash is one more, and a close or a yield is none. Every host
/// counts with this, so the guard reads one count (`stopsTurn`,
/// `tests/tla/recovery/Resume.tla` CrashLoopStops). Saturates at the byte.
pub fn crashesAfter(before: u8, stop: Stop) u8 {
    return switch (stop) {
        .crash => before +| 1,
        .close, .yield => before,
    };
}

/// Resends of a blocked reply in a row before the request needs the user
/// (`tests/tla/recovery/Recovery.tla` FilterBounded).
const content_filter_resends: u8 = 3;
const refusal_resends: u8 = 1;
const max_refusal_fallbacks: u8 = opus_chain.len - 1;
pub const OpusFallback = packed struct(u8) { from: u2 = 0, to: u2 = 0, active: bool = false, _pad: u3 = 0 };
pub const opus_chain = [_]struct { id: []const u8, label: []const u8 }{ .{ .id = "anthropic/claude-opus-5.6", .label = "Opus 5.6" }, .{ .id = "anthropic/claude-opus-5.5", .label = "Opus 5.5" }, .{ .id = "anthropic/claude-opus-5", .label = "Opus 5" }, .{ .id = "anthropic/claude-opus-4.8", .label = "Opus 4.8" } };
pub fn opusChainIndex(model: []const u8) ?u2 {
    for (opus_chain, 0..) |entry, i| if (std.mem.eql(u8, entry.id, model)) return @intCast(i);
    return null;
}
pub fn refusalFallbackNotice(buf: *[64]u8, fb: OpusFallback) ?[]const u8 {
    if (!fb.active) return null;
    const t = textOf("{s} refused this. fx uses {s} for this turn.", .{ opus_chain[fb.from].label, opus_chain[fb.to].label });
    @memcpy(buf[0..t.len], t.slice());
    return buf[0..t.len];
}
pub fn isRefusalFallbackStatus(text: []const u8) bool {
    return std.mem.startsWith(u8, text, "Opus ") and std.mem.find(u8, text, " refused · trying Opus ") != null;
}
/// How long a wait for a sign-in lasts before the module resends by itself.
/// Long, so a login that stays bad costs one refused request every few
/// minutes (`tests/tla/recovery/RecoveryTimed.tla` PollBounded, PollWaits).
const sign_in_poll_ms: u64 = 180_000;
/// The longest wait the sign-in status counts, so its short form always
/// fits: 999 hours and 59 minutes.
const max_sign_in_wait_seconds: u64 = 999 * 3600 + 59 * 60;
const record_version: u8 = 1;
/// The longest `Failure.cause_text` the status line shows. A custom
/// connection's longest one is 147 bytes: a 64-byte name, a bound such as
/// `86399999 ms`, and its setting.
pub const max_cause_text_bytes = 160;
/// Default retry budget for `fx ask`: 5 minutes from the request's first
/// failure (`tests/tla/recovery/Recovery.tla` BudgetEnds).
const default_retry_budget_ms: u64 = 5 * 60 * 1_000;
/// Shortest budget `FX_TEST_RECOVERY_RETRY_BUDGET_MS` may set.
pub const min_test_retry_budget_ms: u64 = 100;

/// Returns `default_retry_budget_ms`, or `value` when it is a whole number of
/// milliseconds from `min_test_retry_budget_ms` to the default.
pub fn retryBudgetFromValue(value: ?[]const u8) u64 {
    const text = value orelse return default_retry_budget_ms;
    const parsed = std.fmt.parseInt(u64, text, 10) catch return default_retry_budget_ms;
    if (parsed < min_test_retry_budget_ms or parsed > default_retry_budget_ms) return default_retry_budget_ms;
    return parsed;
}

// Events.

/// A new request shows nothing until something goes wrong
/// (`tests/tla/recovery/Recovery.tla` NoFalseAlarm). A turn at the guard ends
/// before anything is decoded, saved, or sent (`tests/tla/recovery/Resume.tla`
/// CrashLoopStops).
fn onStart(state: *State, start: Start, now_ms: u64) Plan {
    if (stopsTurn(start.crashes)) {
        state.* = .{};
        return .{ .finish = .crash_loop };
    }
    if (start.resume_from) |bytes| {
        if (decode(bytes)) |saved| return resumeFrom(state, saved, start, now_ms);
    }
    const sw: u2 = @intCast(@min(start.fallback_switches, max_refusal_fallbacks));
    state.* = .{
        .phase = .sending,
        .attempt = 1,
        .seed = seedFrom(now_ms, start.seed_salt),
        .started_ms = now_ms,
        .stage_started_ms = now_ms,
        .fast = start.fast,
        .fallback_switches = sw,
        .retry_budget_ms = start.retry_budget_ms,
    };
    return .{ .save = encode(state, now_ms), .send = .{ .fallback_switches = sw } };
}

/// A record left by SIGHUP or SIGTERM resumes without a question, and so does
/// one left while waiting, since the downtime already served as the wait
/// (`tests/tla/recovery/Recovery.tla` ResumesAfterClose). A question the record
/// was waiting on, such as a sign-in, is asked again. Any other record resends
/// at once (`tests/tla/recovery/Resume.tla` ResumeNeverAsks).
fn resumeFrom(state: *State, saved: State, start: Start, now_ms: u64) Plan {
    state.* = saved;
    state.fast = start.fast;
    state.started_ms = now_ms;
    state.retry_budget_ms = start.retry_budget_ms;
    state.first_failure_ms = null;
    state.flags.clean_exit = false;
    // A relaunch can clear what kept fx from sending, and nothing reached the
    // provider, so the request goes out once; a second failure asks again
    // (`tests/tla/recovery/Recovery.tla` NotSentResendsOnRelaunch).
    if (saved.phase == .need_user and saved.cause == .not_sent) {
        state.need = null;
        state.retry_label = .resuming;
        return sendNow(state, now_ms, .{});
    }
    if (saved.phase == .need_user) {
        // decode guarantees a need for need_user; resending is the safe fallback.
        if (saved.need) |need| return askUser(state, need, now_ms);
    }
    if (start.continues) return sendPlanned(state, now_ms);
    state.retry_label = .resuming;
    return sendNow(state, now_ms, .{});
}

/// The first byte clears any recovery status, so a retry warning never sits
/// over a streaming answer (`tests/tla/recovery/Recovery.tla` StatusHonest).
/// A sign-in resend that gets an answer no longer waits for a sign-in.
fn onResponding(state: *State) Plan {
    if (state.phase != .sending or state.flowing) return .{};
    state.flowing = true;
    state.polling = false;
    state.pending_answer = null;
    state.offline_step = 0;
    state.last_network_up_ms = null;
    if (state.shown == 0) return .{};
    return .{ .status = show(state, .{ .kind = .clear }) };
}

fn onSucceeded(state: *State) Plan {
    if (state.phase != .sending) return .{};
    const plan: Plan = .{
        .status = if (state.shown != 0) Status{ .kind = .clear } else null,
        .finish = .succeeded,
    };
    state.* = .{};
    return plan;
}

fn onFailed(state: *State, failure: Failure, now_ms: u64) Plan {
    if (state.phase != .sending) return .{};
    state.flowing = false;
    state.stage = .none;
    state.stage_started_ms = now_ms;
    const polled = state.polling;
    const answer = state.pending_answer;
    state.polling = false;
    state.pending_answer = null;
    if (polled and answer == .model_picked) return answerPolledPick(state, failure, now_ms);
    const signed_in = answer == .user_continue;
    return switch (failure.kind) {
        // A sign-in wait's own resend that fails on the way says nothing
        // about the login, so the request waits for the sign-in again and fx
        // opens no second one (`tests/tla/recovery/Recovery.tla`
        // PollKeepsSignIn). After a sign-in that finished while it was on
        // the wire, it is an ordinary failure: a short wait, then a resend
        // that loads the new login. The turn loop takes a transient
        // failure's send from that wait, so none goes out at once here.
        .offline, .dropped, .unreadable, .server, .rate_limited, .refused => if (polled and !signed_in)
            waitForSignInAgain(state, now_ms)
        else
            waitAfter(state, failure, now_ms),
        .too_long => if (state.flags.compacted) askUser(state, .too_long, now_ms) else compactAndSend(state, now_ms),
        .rejected => if (failure.updates_refused and !state.no_effort_updates)
            resendWithoutEffortUpdates(state, now_ms)
        else
            askUserNaming(state, .rejected, failure.model_missing, now_ms),
        // The user signed in while a resend with the old login was on the
        // wire: resend at once with theirs.
        .sign_in => if (signed_in)
            resendAfterSignIn(state, now_ms)
        else if (polled)
            waitForSignInAgain(state, now_ms)
        else
            askSignIn(state, failure.cause_text, now_ms),
        .quota => askUser(state, .quota, now_ms),
        .daily_limit => askDailyLimit(state, failure.retry_after_ms, now_ms),
        .content_filter => resendAfterContentFilter(state, failure, now_ms),
        .not_sent => if (polled and !signed_in)
            waitForSignInAgain(state, now_ms)
        else
            askNotSent(state, failure.cause_text, now_ms),
    };
}

/// A model picked while a sign-in wait's resend was on the wire answers
/// that resend's failure, which was the old model's: the request goes out
/// at once on the picked one, as a pick for a wait does. A failure on the
/// way still waits first, and a refusal of the effort updates still resends
/// without them; each sends again on its own (`tests/tla/recovery/Recovery.tla`
/// PickAnswersPoll).
fn answerPolledPick(state: *State, failure: Failure, now_ms: u64) Plan {
    return switch (failure.kind) {
        .offline, .dropped, .unreadable, .server, .rate_limited, .refused => wait: {
            fastAgainForPick(state);
            break :wait waitAfter(state, failure, now_ms);
        },
        .rejected => if (failure.updates_refused and !state.no_effort_updates)
            resendWithoutEffortUpdates(state, now_ms)
        else
            answerWait(state, .model_picked, now_ms),
        .too_long, .sign_in, .quota, .daily_limit, .content_filter, .not_sent => answerWait(state, .model_picked, now_ms),
    };
}

/// While waiting, the countdown changes every second. A resend keeps its
/// retry status until its first byte, however long the model is silent, so
/// a retry on a slow link never reads as plain thinking. A wait for a
/// sign-in counts its time and resends at its end; that resend keeps the
/// sign-in status (`tests/tla/recovery/RecoveryTimed.tla` StatusFresh,
/// PollBounded; `tests/tla/recovery/Recovery.tla` RetryStaysUntilAnswer).
fn onTick(state: *State, now_ms: u64) Plan {
    return switch (state.phase) {
        .waiting => if (now_ms >= state.wait_until_ms)
            sendNow(state, now_ms, .{})
        else
            refresh(state, waitingStatus(state, now_ms)),
        .sending => if (state.polling)
            refresh(state, signInStatus(state, now_ms))
        else if (state.stage != .none and !state.flowing and state.shown != 0)
            refresh(state, retryingStatus(state, now_ms))
        else
            .{},
        .need_user => if (state.need != .sign_in)
            .{}
        else if (now_ms >= state.wait_until_ms)
            poll(state, now_ms)
        else
            refresh(state, signInStatus(state, now_ms)),
        .idle => .{},
    };
}

/// Whether a user's answer would change anything now: `user_continue` and
/// `model_picked` answer a wait for the user, or wait for the answer of a
/// sign-in resend on the wire, and `sign_in_closed` resends a wait for a
/// sign-in. fx traces an answer that would not, since that drops what the
/// user did.
pub fn usesAnswer(state: *const State, event: Event) bool {
    const answer_lands = state.phase == .need_user or (state.phase == .sending and state.polling);
    return switch (event) {
        .user_continue => answer_lands and !(state.phase == .need_user and !needTakesContinue(state.need)),
        .model_picked => answer_lands,
        .sign_in_closed => state.phase == .need_user and state.need == .sign_in,
        else => true,
    };
}

/// The try number of the send the module makes on its own after a failure:
/// the resend on the wire, or the one at the end of the wait. Null for the
/// first send, a send the user's answer or sign-in made, a compacted request,
/// which is a new request rather than a resend, a wait for the user, and an
/// idle request. fx names it on a failed call's line in Ctrl+O.
pub fn nextAutomaticTry(state: *const State) ?u16 {
    return switch (state.phase) {
        .sending => if (state.attempt > 1 and !state.polling and resendsOnItsOwn(state.retry_label)) state.attempt else null,
        .waiting => state.attempt +| 1,
        .idle, .need_user => null,
    };
}

/// Whether a send with this label is one the module made on its own after a
/// failure, with nothing from the user.
fn resendsOnItsOwn(label: RetryLabel) bool {
    return switch (label) {
        .after_failure, .after_content_filter, .without_effort_updates => true,
        .compacting, .resuming, .after_sign_in, .after_user => false,
    };
}

/// Whether the request waits for the user, such as for a sign-in or past a
/// content filter's resends, rather than for time or a send on the wire.
pub fn waitsForUser(state: *const State) bool {
    return state.phase == .need_user;
}

/// Whether the request waits, for time or for the user, with no send on the
/// wire, so a close loses nothing of it and the next launch goes on with it
/// (`tests/tla/recovery/Resume.tla` QuitKeepsWait).
pub fn waitsToResend(state: *const State) bool {
    return state.phase == .waiting or state.phase == .need_user;
}

/// The try number of the request's latest send, counted across the fx
/// processes it ran in, as the status line names it: a resumed request
/// goes on from the try that was cut off.
pub fn currentTry(state: *const State) u16 {
    return state.attempt;
}

/// The current transient and offline backoff step counters.
pub fn backoffSteps(state: *const State) struct { backoff: u8, offline: u8 } {
    return .{ .backoff = state.backoff_step, .offline = state.offline_step };
}

fn onSignInClosed(state: *State, now_ms: u64) Plan {
    if (state.phase != .need_user or state.need != .sign_in) return .{};
    return poll(state, now_ms);
}

fn onUserContinue(state: *State, now_ms: u64) Plan {
    if (state.phase == .need_user and !needTakesContinue(state.need)) return .{};
    return onAnswer(state, .user_continue, now_ms);
}

/// A picked model answers every wait a continue answers, and a daily limit.
fn onModelPicked(state: *State, now_ms: u64) Plan {
    return onAnswer(state, .model_picked, now_ms);
}

fn onAnswer(state: *State, answer: PendingAnswer, now_ms: u64) Plan {
    // An answer while a sign-in wait's resend is on the wire waits for that
    // resend's answer, which may already be the good one.
    if (state.phase == .sending and state.polling) {
        if (state.pending_answer != .model_picked) state.pending_answer = answer;
        return .{};
    }
    if (state.phase != .need_user) return .{};
    return answerWait(state, answer, now_ms);
}

/// Whether a plain continue answers a wait for this need; a wait that
/// names none takes any answer.
fn needTakesContinue(need: ?Status.Need) bool {
    return if (need) |value| value.takesContinue() else true;
}

/// The person answered the wait: the request goes out at once. Only a
/// continue for a sign-in wait says the person signed in; a picked model
/// says nothing of a sign-in they did not make.
fn answerWait(state: *State, answer: PendingAnswer, now_ms: u64) Plan {
    // The user's answer starts the content filter's count over, so the
    // blocks after it get `content_filter_resends` resends again
    // (`tests/tla/recovery/Recovery.tla` AnswerGivesResends).
    if (state.streak_kind == .content_filter) state.streak = 0;
    if (answer == .model_picked) {
        fastAgainForPick(state);
        // The old model's gateway errors are not the picked one's, so it
        // gets its own run of them before Fast drops again.
        state.streak = 0;
    }
    const label: RetryLabel = if (answer == .user_continue and state.need == .sign_in) .after_sign_in else .after_user;
    state.need = null;
    state.retry_label = label;
    return sendNow(state, now_ms, .{});
}

/// A picked model gets the request's next send. Fast was dropped after the
/// old model's gateway errors, so it is an option again, and the save with
/// that send keeps it so for a relaunch. The person's own speed choice still
/// decides whether the send uses Fast.
fn fastAgainForPick(state: *State) void {
    state.flags.no_fast = false;
    state.fallback_switches = 0;
}

fn onUserCancel(state: *State) Plan {
    if (state.phase == .idle) return .{};
    const plan: Plan = .{
        .status = if (state.shown != 0) Status{ .kind = .clear } else null,
        .finish = .cancelled,
    };
    state.* = .{};
    return plan;
}

fn onClosing(state: *State, now_ms: u64) Plan {
    if (state.phase == .idle) return .{};
    state.flags.clean_exit = true;
    return .{ .save = encode(state, now_ms) };
}

/// Shortens a connectivity wait (`offline` or `dropped`) to a short jittered
/// slot when the host observes an interface-up or wake event, bounded by
/// `network_up_cooldown_ms`. The retry still fires through `onTick`
/// (`tests/tla/recovery/Recovery.tla` NoHotRetry).
fn onNetworkUp(state: *State, now_ms: u64) Plan {
    if (state.phase != .waiting or (state.cause != .offline and state.cause != .dropped)) return .{};
    if (state.last_network_up_ms) |last_ms| {
        if (now_ms -| last_ms < network_up_cooldown_ms) return .{};
    }
    state.last_network_up_ms = now_ms;
    state.offline_step = 0;
    state.backoff_step = 0;
    state.wait_until_ms = @min(state.wait_until_ms, now_ms +| jittered(state, network_up_wake_delay_ms));
    return refresh(state, waitingStatus(state, now_ms));
}

/// Records the in-flight send's transport stage and refreshes the status line
/// only when a retry status is already shown (never on a healthy first send,
/// `tests/tla/recovery/Recovery.tla` NoFalseAlarm).
fn onStageChanged(state: *State, stage: SendStage, now_ms: u64) Plan {
    if (state.phase != .sending) return .{};
    if (stage != state.stage) {
        state.stage = stage;
        state.stage_started_ms = now_ms;
    }
    if (state.shown == 0 or state.polling or state.flowing) return .{};
    return refresh(state, retryingStatus(state, now_ms));
}

// Transitions.

/// Every send goes out with a save, so the record always knows whether a
/// send is in flight. The crash-loop guard depends on that
/// (`tests/tla/recovery/Recovery.tla` SaveBeforeSend).
fn sendNow(state: *State, now_ms: u64, extra: Send) Plan {
    state.phase = .sending;
    state.flowing = false;
    state.stage = .none;
    state.stage_started_ms = now_ms;
    state.attempt +|= 1;
    const send: Send = .{
        .compact_first = extra.compact_first,
        .no_fast = state.flags.no_fast,
        .no_effort_updates = state.no_effort_updates,
        .fallback_switches = @intCast(@min(state.fallback_switches, 3)),
    };
    return .{
        .save = encode(state, now_ms),
        .send = send,
        .status = show(state, retryingStatus(state, now_ms)),
    };
}

/// Sends the request a host's restart stopped before it went out: its
/// attempt stays, and the status line shows nothing, as for a new
/// request (`tests/tla/recovery/Recovery.tla` NoFalseAlarm).
fn sendPlanned(state: *State, now_ms: u64) Plan {
    state.phase = .sending;
    state.flowing = false;
    state.stage = .none;
    state.stage_started_ms = now_ms;
    return .{ .save = encode(state, now_ms), .send = .{ .no_fast = state.flags.no_fast, .no_effort_updates = state.no_effort_updates, .fallback_switches = @intCast(@min(state.fallback_switches, 3)) } };
}

/// A transient failure waits before the next send, unless a budgeted host
/// (`fx ask`) would pass its budget (`tests/tla/recovery/Recovery.tla`
/// NoHotRetry, BudgetEnds).
fn waitAfter(state: *State, failure: Failure, now_ms: u64) Plan {
    if (state.first_failure_ms == null) state.first_failure_ms = now_ms;
    if (failure.resend_waits_ms) |waits| return waitOnSchedule(state, failure, waits, now_ms);
    state.phase = .waiting;
    noteCause(state, failure.kind, failure.cause_text);
    state.retry_label = .after_failure;
    if (failure.network_changed) {
        state.backoff_step = 0;
        state.offline_step = 0;
    }
    const delay_ms = switch (failure.kind) {
        .offline => offlineDelay(state),
        .dropped, .unreadable, .server, .rate_limited, .refused => transientDelay(state, failure),
        .too_long, .rejected, .sign_in, .quota, .daily_limit, .content_filter, .not_sent => unreachable, // routed by onFailed
    };
    const requested_delay_ms: u64 = if (failure.kind != .offline) blk: {
        if (failure.retry_after_ms) |hint| if (hint > 0) break :blk hint;
        break :blk delay_ms;
    } else delay_ms;
    if (passesBudget(state, requested_delay_ms, now_ms)) return finishFailed(state);
    state.wait_until_ms = now_ms +| delay_ms;
    return .{
        .save = encode(state, now_ms),
        .status = show(state, waitingStatus(state, now_ms)),
    };
}

/// Waits exactly the provider's next wait, or ends the request once its waits
/// are spent (`tests/tla/recovery/Recovery.tla` ScheduleEnds). A budgeted
/// host's budget still ends it first.
fn waitOnSchedule(state: *State, failure: Failure, waits_ms: []const u32, now_ms: u64) Plan {
    if (state.scheduled_resends >= waits_ms.len) return finishFailed(state);
    const delay_ms = waits_ms[state.scheduled_resends];
    if (passesBudget(state, delay_ms, now_ms)) return finishFailed(state);
    state.scheduled_resends +|= 1;
    state.phase = .waiting;
    noteCause(state, failure.kind, failure.cause_text);
    noteStreak(state, failure.kind);
    state.retry_label = .after_failure;
    state.wait_until_ms = now_ms +| delay_ms;
    return .{
        .save = encode(state, now_ms),
        .status = show(state, waitingStatus(state, now_ms)),
    };
}

/// Whether waiting `delay_ms` more would pass a budgeted host's retry budget
/// (`tests/tla/recovery/Recovery.tla` BudgetEnds).
fn passesBudget(state: *const State, delay_ms: u64, now_ms: u64) bool {
    const budget_ms = state.retry_budget_ms orelse return false;
    const elapsed_ms = now_ms -| (state.first_failure_ms orelse now_ms);
    return elapsed_ms +| delay_ms > budget_ms;
}

fn finishFailed(state: *State) Plan {
    const plan: Plan = .{
        .status = if (state.shown != 0) Status{ .kind = .clear } else null,
        .finish = .failed,
    };
    state.* = .{};
    return plan;
}

fn offlineDelay(state: *State) u32 {
    const delay = offline_ms[@min(state.offline_step, offline_ms.len - 1)];
    state.offline_step +|= 1;
    return jittered(state, delay);
}

fn transientDelay(state: *State, failure: Failure) u32 {
    noteStreak(state, failure.kind);
    escalate(state, failure.kind);
    // The server's hint replaces this wait's backoff step without advancing
    // it, and no hint waits past the ceiling, a rate limit's included.
    if (failure.retry_after_ms) |hint| {
        if (hint > 0) return @min(hint, backoff_ms[backoff_ms.len - 1]);
    }
    const base = backoff_ms[@min(state.backoff_step, backoff_ms.len - 1)];
    state.backoff_step +|= 1;
    return jittered(state, base);
}

/// Compacting changes the request, so it goes out at once: it is a new
/// request, not a resend of the one that failed.
fn compactAndSend(state: *State, now_ms: u64) Plan {
    state.flags.compacted = true;
    noteCause(state, .too_long, null);
    state.retry_label = .compacting;
    return sendNow(state, now_ms, .{ .compact_first = true });
}

fn askDailyLimit(state: *State, reset_after_ms: ?u32, now_ms: u64) Plan {
    noteCause(state, .daily_limit, null);
    state.phase = .need_user;
    state.need = .daily_limit;
    state.flowing = false;
    return .{
        .save = encode(state, now_ms),
        .status = show(state, dailyLimitStatus(reset_after_ms)),
    };
}

fn askUser(state: *State, need: Status.Need, now_ms: u64) Plan {
    return askUserNaming(state, need, null, now_ms);
}

/// `askUser`, with the ID of the model the provider says is missing, so the
/// status can name it.
fn askUserNaming(state: *State, need: Status.Need, model_missing: ?[]const u8, now_ms: u64) Plan {
    if (need == .sign_in) return askSignIn(state, null, now_ms);
    noteCause(state, needCause(need), null);
    state.phase = .need_user;
    state.need = need;
    state.flowing = false;
    var status = needStatus(need);
    if (model_missing) |model_id| copyTextSafe(&status.model_missing, model_id);
    return .{
        .save = encode(state, now_ms),
        .status = show(state, status),
    };
}

/// Copies `raw` into `dest` as whole characters. When `raw` does not fit,
/// the copy ends in `...` and never splits a UTF-8 character.
fn copyTextSafe(dest: *Text, raw: []const u8) void {
    if (raw.len <= dest.bytes.len) {
        @memcpy(dest.bytes[0..raw.len], raw);
        dest.len = @intCast(raw.len);
        return;
    }
    const marker = "...";
    var end = dest.bytes.len - marker.len;
    while (end > 0 and raw[end] & 0xc0 == 0x80) end -= 1;
    @memcpy(dest.bytes[0..end], raw[0..end]);
    @memcpy(dest.bytes[end..][0..marker.len], marker);
    dest.len = @intCast(end + marker.len);
}

/// Waits for the person after fx itself failed to send the request. It asks
/// as a rejected request does, so every host that answers a rejected
/// request answers this one, but in its own words, since the provider never
/// saw it (`tests/tla/recovery/Recovery.tla` NotSentAsks).
fn askNotSent(state: *State, cause_text: ?[]const u8, now_ms: u64) Plan {
    noteCause(state, .not_sent, cause_text);
    state.phase = .need_user;
    state.need = .rejected;
    state.flowing = false;
    return .{
        .save = encode(state, now_ms),
        .status = show(state, notSentStatus(state)),
    };
}

/// Starts a wait for a sign-in: the status counts from now, names fx's own
/// words for why when it has them (`State.sign_in_text`), and `poll` resends
/// once `sign_in_poll_ms` passes.
fn askSignIn(state: *State, cause_text: ?[]const u8, now_ms: u64) Plan {
    state.asked_ms = now_ms;
    state.sign_in_text = .{};
    if (cause_text) |text| if (text.len <= max_cause_text_bytes) {
        @memcpy(state.sign_in_text.bytes[0..text.len], text);
        state.sign_in_text.len = @intCast(text.len);
    };
    return waitForSignInAgain(state, now_ms);
}

/// Waits for the sign-in again after one of the wait's own resends failed.
/// It keeps the wait's start, so the status counts the whole wait.
fn waitForSignInAgain(state: *State, now_ms: u64) Plan {
    noteCause(state, .sign_in, null);
    state.wait_until_ms = now_ms +| sign_in_poll_ms;
    state.phase = .need_user;
    state.need = .sign_in;
    state.flowing = false;
    return .{
        .save = encode(state, now_ms),
        .status = show(state, signInStatus(state, now_ms)),
    };
}

/// Resends while waiting for a sign-in, in case the saved login works again:
/// the gateway stopped refusing it, or another fx process signed in. The
/// send keeps the sign-in status, so fx opens no second sign-in for it
/// (`tests/tla/recovery/Recovery.tla` SignInPoll, StatusHonest). A failure
/// the same way waits again.
fn poll(state: *State, now_ms: u64) Plan {
    state.phase = .sending;
    state.need = null;
    state.polling = true;
    state.pending_answer = null;
    state.flowing = false;
    state.stage = .none;
    state.stage_started_ms = now_ms;
    state.attempt +|= 1;
    return .{
        .save = encode(state, now_ms),
        .send = .{ .no_fast = state.flags.no_fast, .no_effort_updates = state.no_effort_updates, .fallback_switches = @intCast(@min(state.fallback_switches, 3)) },
        .status = show(state, signInStatus(state, now_ms)),
    };
}

pub fn needsRefusalFallback(state: *const State) bool {
    return state.fallback_switches < max_refusal_fallbacks and (state.fallback_switches > 0 or (state.streak_kind == .content_filter and state.streak >= refusal_resends));
}
/// The filter does not block every try, so the module resends a blocked
/// request unchanged at once, as a user's Enter would, up to
/// `content_filter_resends` times in a row. The block after those needs the
/// user: a host that can ask lets them rephrase, and one that cannot ends
/// the turn. The streak counts the blocks: any other failure that counts
/// toward a streak starts it over, offline leaves it as it was, and the
/// user's answer starts it over too, so the blocks after it get the resends
/// again (`tests/tla/recovery/Recovery.tla` FilterBounded).
fn resendAfterContentFilter(state: *State, failure: Failure, now_ms: u64) Plan {
    noteStreak(state, .content_filter);
    const r = failure.refusal;
    const want_switch = r != .none and (state.fallback_switches > 0 or state.streak > refusal_resends);
    if (if (r == .none) state.streak > content_filter_resends else r == .stop or (want_switch and (r != .fallback or state.fallback_switches >= max_refusal_fallbacks))) return askUser(state, .content_filter, now_ms);
    if (want_switch) {
        state.fallback_switches += 1;
        state.fallback_from = failure.refusal_from;
        state.fallback_to = failure.refusal_to;
    }
    state.refusal_retry = r != .none;
    noteCause(state, .content_filter, null);
    state.retry_label = .after_content_filter;
    return sendNow(state, now_ms, .{});
}

/// A provider the AI Gateway falls back to, when the model's own provider
/// fails, can refuse a request's effort update messages, while the request
/// without them is one it answers. So the module sends it again at once
/// without them, and every later send of this request goes without them too.
/// A second refusal needs the user, as any rejected request does
/// (`tests/tla/recovery/Recovery.tla` DropsUpdatesOnce).
fn resendWithoutEffortUpdates(state: *State, now_ms: u64) Plan {
    state.no_effort_updates = true;
    noteCause(state, .rejected, null);
    state.retry_label = .without_effort_updates;
    return sendNow(state, now_ms, .{});
}

fn resendAfterSignIn(state: *State, now_ms: u64) Plan {
    state.need = null;
    state.retry_label = .after_sign_in;
    return sendNow(state, now_ms, .{});
}

/// The failure a question waits on. Every question records it, so the saved
/// record names the wait it holds and never an earlier failure, such as a
/// send fx could not make, which a relaunch sends by itself
/// (`tests/tla/recovery/Recovery.tla` NotSentResendsOnRelaunch).
fn needCause(need: Status.Need) Failure.Kind {
    return switch (need) {
        .sign_in => .sign_in,
        .quota => .quota,
        .content_filter => .content_filter,
        .rejected => .rejected,
        .too_long => .too_long,
        .daily_limit => .daily_limit,
    };
}

/// Records the failure the status line names, with fx's own words for it
/// when they fit.
fn noteCause(state: *State, kind: Failure.Kind, cause_text: ?[]const u8) void {
    state.cause = kind;
    state.cause_text = .{};
    const text = cause_text orelse return;
    if (text.len > max_cause_text_bytes) return;
    @memcpy(state.cause_text.bytes[0..text.len], text);
    state.cause_text.len = @intCast(text.len);
}

fn noteStreak(state: *State, kind: Failure.Kind) void {
    if (state.streak_kind) |previous| {
        if (previous == kind) {
            state.streak +|= 1;
            return;
        }
    }
    state.streak_kind = kind;
    state.streak = 1;
}

fn escalate(state: *State, kind: Failure.Kind) void {
    if (state.streak < escalate_after) return;
    switch (kind) {
        .server => if (state.fast) {
            state.flags.no_fast = true;
        },
        .offline, .dropped, .unreadable, .rate_limited, .too_long, .rejected, .sign_in, .quota, .daily_limit, .content_filter, .refused, .not_sent => {},
    }
}

fn seedFrom(now_ms: u64, salt: u64) u32 {
    // SplitMix64 finalizer so concurrent requests started in the same
    // millisecond get distinct jitter seeds when given distinct salts.
    var z = now_ms ^ (salt +% 0x9e3779b97f4a7c15);
    z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
    z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
    z ^= z >> 31;
    const mixed: u32 = @truncate(z ^ (z >> 32));
    return mixed | 1;
}

fn jittered(state: *State, base_ms: u32) u32 {
    var x = state.seed;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    state.seed = x;
    const percent = jitter_floor_percent + x % (101 - jitter_floor_percent);
    // percent <= 100, so the result never exceeds base_ms.
    return @intCast(@as(u64, base_ms) * percent / 100);
}

/// Time since the request's first send, across relaunches. Time while no fx
/// process was running is not counted, since the record holds no clock values.
fn elapsedMs(state: *const State, now_ms: u64) u64 {
    return @as(u64, state.carried_ms) +| (now_ms -| state.started_ms);
}

// Wording.

/// The status line's name for a reply the content filter blocked.
const content_filter_name = "Blocked by the content filter";
// The Google AI Ultra plan's monthly allowance or an API key's daily quota.
const usage_limit_name = "Usage limit reached";
const seconds_per_minute: u64 = 60;
const seconds_per_hour: u64 = 60 * seconds_per_minute;
const seconds_per_day: u64 = 24 * seconds_per_hour;

/// The status line's name for what failed: fx's own words for it, else its
/// kind's. Null for a kind the status line names in its question instead,
/// and when nothing failed. Borrows `state`.
fn causeName(state: *const State) ?[]const u8 {
    if (state.cause_text.len > 0) return state.cause_text.slice();
    const cause = state.cause orelse return null;
    return switch (cause) {
        .offline => "Offline",
        .dropped => "Connection lost",
        .unreadable => "Unreadable reply",
        .server => "Gateway error",
        .refused => "Gateway refused the login",
        .rate_limited => "Rate limited",
        .too_long => "Conversation too long",
        .content_filter => content_filter_name,
        .not_sent => "Not sent",
        .rejected, .sign_in, .quota, .daily_limit => null,
    };
}

/// The status line's name for the failure the module resends after on its
/// own (`nextAutomaticTry`), so Ctrl+O names that failed call as the status
/// row did. Null when the module makes no such send, or the status line
/// names no failure for it. Borrows `state`.
pub fn automaticRetryCause(state: *const State) ?[]const u8 {
    _ = nextAutomaticTry(state) orelse return null;
    return causeName(state);
}

fn reasonText(state: *const State) []const u8 {
    return causeName(state) orelse "Retrying";
}

/// A wait names the try at its end, as the resend's own line and the failed
/// call's Ctrl+O line do (`nextAutomaticTry`), so one retry reads one way.
fn waitingStatus(state: *const State, now_ms: u64) Status {
    const remaining_ms = state.wait_until_ms -| now_ms;
    const next = Clock.of(@max(1, (remaining_ms +| 999) / 1000));
    return .{
        .kind = .waiting,
        .text = textOf("{s} · in {s} (try {d})", .{ reasonText(state), next.slice(), state.attempt +| 1 }),
    };
}

fn retryingStatus(state: *const State, now_ms: u64) Status {
    const show_stage = state.stage != .none and switch (state.retry_label) {
        .after_failure, .after_user, .after_sign_in => true,
        .resuming, .compacting, .without_effort_updates, .after_content_filter => false,
    };
    if (show_stage) {
        const elapsed = Clock.of((now_ms -| state.stage_started_ms) / 1000);
        const text = switch (state.stage) {
            .connecting => textOf("Connecting ({s}) · try {d}", .{ elapsed.slice(), state.attempt }),
            .sending => textOf("Sending ({s}) · try {d}", .{ elapsed.slice(), state.attempt }),
            .waiting_for_reply => textOf("Waiting for reply ({s}) · try {d}", .{ elapsed.slice(), state.attempt }),
            .none => unreachable,
        };
        return .{ .kind = .retrying, .text = text };
    }
    const text = switch (state.retry_label) {
        .compacting => constText("Conversation too long · compacting, then retrying"),
        .resuming => textOf("Resuming the interrupted request (try {d})", .{state.attempt}),
        .after_sign_in => textOf("Signed in · retrying (try {d})", .{state.attempt}),
        .after_user => textOf("Retrying (try {d})", .{state.attempt}),
        // 34 columns, so it needs no short form.
        .without_effort_updates => constText("Retrying without the effort change"),
        // 46 columns, so it needs no short form.
        .after_content_filter => if (state.fallback_switches > 0 and state.refusal_retry) textOf("{s} refused · trying {s}", .{ opus_chain[state.fallback_from].label, opus_chain[state.fallback_to].label }) else textOf(content_filter_name ++ " · retrying ({d}/{d})", .{ state.streak, if (state.refusal_retry) refusal_resends else content_filter_resends }),
        .after_failure => if (state.cause == .server and state.flags.no_fast)
            textOf("Gateway error · retrying without Fast (try {d})", .{state.attempt})
        else
            textOf("{s} · retrying (try {d})", .{ reasonText(state), state.attempt }),
    };
    return .{ .kind = .retrying, .text = text };
}

/// The wait for a sign-in, with how long it has lasted and when it resends.
fn signInStatus(state: *const State, now_ms: u64) Status {
    const waited = Clock.of(@min((now_ms -| state.asked_ms) / 1000, max_sign_in_wait_seconds));
    const reason = if (state.sign_in_text.len > 0) state.sign_in_text.slice() else "Sign-in expired";
    const text = if (state.polling)
        textOf("{s} · waiting {s} · trying again", .{ reason, waited.slice() })
    else
        textOf("{s} · waiting {s} · next try in {s}", .{
            reason,
            waited.slice(),
            Clock.of(@max(1, (state.wait_until_ms -| now_ms +| 999) / 1000)).slice(),
        });
    return .{
        .kind = .need_user,
        .need = .sign_in,
        .text = text,
        .short = textOf("{s} · waiting {s}", .{ reason, waited.slice() }),
    };
}

fn dailyLimitStatus(reset_after_ms: ?u32) Status {
    const ms = reset_after_ms orelse return needStatus(.daily_limit);
    if (ms == 0) return needStatus(.daily_limit);
    const secs: u64 = @max(1, (@as(u64, ms) +| 999) / 1000);
    const text = if (secs < seconds_per_minute)
        constText(usage_limit_name ++ " · resets in under a minute")
    else blk: {
        const days = secs / seconds_per_day;
        const hours = (secs % seconds_per_day) / seconds_per_hour;
        const minutes = (secs % seconds_per_hour) / seconds_per_minute;
        break :blk if (days > 0 and hours > 0)
            textOf(usage_limit_name ++ " · resets in {d} d {d} h", .{ days, hours })
        else if (days > 0)
            textOf(usage_limit_name ++ " · resets in {d} d", .{days})
        else if (hours > 0 and minutes > 0)
            textOf(usage_limit_name ++ " · resets in {d} h {d} min", .{ hours, minutes })
        else if (hours > 0)
            textOf(usage_limit_name ++ " · resets in {d} h", .{hours})
        else
            textOf(usage_limit_name ++ " · resets in {d} min", .{minutes});
    };
    const short: Text = if (text.len > 46) constText(usage_limit_name) else .{};
    return .{ .kind = .need_user, .need = .daily_limit, .text = text, .short = short };
}

fn needStatus(need: Status.Need) Status {
    return switch (need) {
        // askUser routes a sign-in to signInStatus, which counts the wait.
        .sign_in => needOf(need, "Sign-in expired", ""),
        .quota => needOf(need, "Out of credits", ""),
        .daily_limit => needOf(need, usage_limit_name, ""),
        .content_filter => needOf(
            need,
            content_filter_name ++ " · press Esc and rephrase",
            "Blocked by content filter · Esc, then rephrase",
        ),
        .rejected => needOf(need, "The provider rejected this request · press Esc", ""),
        .too_long => needOf(
            need,
            "Still too long after compacting · press Esc and shorten your message",
            "Still too long · Esc, then shorten it",
        ),
    };
}

/// The question for a request fx could not send, with fx's words for why.
fn notSentStatus(state: *const State) Status {
    const cause = if (state.cause_text.len > 0) state.cause_text.slice() else "fx couldn't send your message";
    return .{
        .kind = .need_user,
        .need = .rejected,
        .text = textOf("Not sent: {s} · Enter to send again, ↑ to edit, Esc to stop", .{cause}),
        .short = constText("Not sent · Enter to send again"),
    };
}

fn needOf(need: Status.Need, comptime text: []const u8, comptime short: []const u8) Status {
    return .{ .kind = .need_user, .need = need, .text = constText(text), .short = constText(short) };
}

fn constText(comptime value: []const u8) Text {
    comptime std.debug.assert(value.len <= Text.capacity);
    var text: Text = .{};
    @memcpy(text.bytes[0..value.len], value);
    text.len = value.len;
    return text;
}

/// Formats into a `Text`. Every format here fits the capacity for any
/// attempt or duration, so the fallback exists only to keep `step` total.
fn textOf(comptime format: []const u8, args: anytype) Text {
    var text: Text = .{};
    const written = std.mem.print(&text.bytes, format, args) catch return constText("Recovering");
    text.len = @intCast(written.len);
    return text;
}

/// `12s`, `1m 12s`, or `1h 02m`.
const Clock = struct {
    bytes: [24]u8 = @splat(0),
    len: u8 = 0,

    fn of(seconds: u64) Clock {
        var clock: Clock = .{};
        // 24 bytes hold the longest form: 16 digits of hours plus "h 59m".
        const written = (if (seconds < 60)
            std.mem.print(&clock.bytes, "{d}s", .{seconds})
        else if (seconds < 3600)
            std.mem.print(&clock.bytes, "{d}m {d:0>2}s", .{ seconds / 60, seconds % 60 })
        else
            std.mem.print(&clock.bytes, "{d}h {d:0>2}m", .{ seconds / 3600, seconds % 3600 / 60 })) catch unreachable;
        clock.len = @intCast(written.len);
        return clock;
    }

    fn slice(clock: *const Clock) []const u8 {
        return clock.bytes[0..clock.len];
    }
};

fn statusKey(status: *const Status) u32 {
    if (status.kind == .clear) return 0;
    const key = std.hash.Crc32.hash(status.text.slice());
    return if (key == 0) 1 else key;
}

fn show(state: *State, status: Status) Status {
    state.shown = statusKey(&status);
    return status;
}

/// Emits the status only when its text changed since fx last showed one.
fn refresh(state: *State, status: Status) Plan {
    const key = statusKey(&status);
    if (key == state.shown) return .{};
    state.shown = key;
    return .{ .status = status };
}

// The record.
//
//  0      version
//  1      phase (1 sending, 2 waiting, 3 need_user)
//  2      flags: clean exit, Fast dropped, compacted
//  3      need (0 none)
//  4..5   attempt, little endian
//  6      streak
//  7      unused: written as 0, ignored on read
//  8      backoff step
//  9      cause (0 none)
//  10     streak kind (0 none)
//  11     offline step
//  12..15 request time so far, ms, little endian
//  16..19 reserved, zero: no wait is saved, because a relaunch resends at once
//  20..23 jitter seed, little endian
//  24..27 reserved, zero
//  28..31 CRC-32 of bytes 0 to 27, little endian

fn encode(state: *const State, now_ms: u64) Record {
    var record: Record = @splat(0);
    record[0] = record_version;
    record[1] = @backingInt(state.phase);
    record[2] = @bitCast(state.flags);
    record[3] = if (state.need) |need| @backingInt(need) else 0;
    std.mem.writeInt(u16, record[4..6], state.attempt, .little);
    record[6] = state.streak;
    record[7] = 0;
    record[8] = state.backoff_step;
    record[9] = if (state.cause) |cause| @backingInt(cause) else 0;
    record[10] = if (state.streak_kind) |kind| @backingInt(kind) else 0;
    record[11] = state.offline_step;
    const elapsed = std.math.cast(u32, elapsedMs(state, now_ms)) orelse std.math.maxInt(u32);
    std.mem.writeInt(u32, record[12..16], elapsed, .little);
    std.mem.writeInt(u32, record[20..24], state.seed, .little);
    std.mem.writeInt(u32, record[28..32], std.hash.Crc32.hash(record[0..28]), .little);
    return record;
}

/// Whether `record` was saved by a close that ended its request cleanly
/// (`RequestRecovery.closeActive`). A close is not a death, so a launch that
/// reads this record counts none for the turn (`tests/tla/recovery/Resume.tla`
/// NoFalseCrash). A record this version cannot trust is not clean.
pub fn closedCleanly(record: Record) bool {
    const state = decode(record) orelse return false;
    return state.flags.clean_exit;
}

/// Need bytes older fx wrote for questions this version no longer asks: 6 was
/// the crash-loop question, 7 the day-old one. A record waiting on one of them
/// resends at once.
const retired_need_bytes = [_]u8{ 6, 7 };

/// Returns null for a record this version can't trust: a bad checksum, an
/// unknown version, or a value outside the format.
fn decode(record: Record) ?State {
    if (std.mem.readInt(u32, record[28..32], .little) != std.hash.Crc32.hash(record[0..28])) return null;
    if (record[0] != record_version) return null;
    for (record[16..20]) |byte| {
        if (byte != 0) return null;
    }
    for (record[24..28]) |byte| {
        if (byte != 0) return null;
    }
    var phase = std.enums.fromInt(Phase, record[1]) orelse return null;
    if (phase == .idle) return null;
    const flags: Flags = @bitCast(record[2]);
    if (flags.unused != 0) return null;
    const retired = std.mem.findScalar(u8, &retired_need_bytes, record[3]) != null;
    if (retired and phase != .need_user) return null;
    var need: ?Status.Need = null;
    if (retired) {
        phase = .waiting;
    } else {
        need = optionalFromByte(Status.Need, record[3]) catch return null;
    }
    if ((phase == .need_user) != (need != null)) return null;
    const cause = optionalFromByte(Failure.Kind, record[9]) catch return null;
    const streak_kind = optionalFromByte(Failure.Kind, record[10]) catch return null;
    const seed = std.mem.readInt(u32, record[20..24], .little);
    return .{
        .phase = phase,
        .flags = flags,
        .need = need,
        .attempt = std.mem.readInt(u16, record[4..6], .little),
        .cause = cause,
        .streak = record[6],
        .streak_kind = streak_kind,
        .backoff_step = record[8],
        .offline_step = record[11],
        .seed = if (seed == 0) 1 else seed,
        .carried_ms = std.mem.readInt(u32, record[12..16], .little),
    };
}

fn optionalFromByte(comptime E: type, byte: u8) error{Invalid}!?E {
    if (byte == 0) return null;
    return std.enums.fromInt(E, byte) orelse error.Invalid;
}

// Tests. Production code stays above the first test; the boundary script
// checks that it never acts.

const testing = std.testing;

fn startNew(state: *State, now_ms: u64, fast: bool) Plan {
    return step(state, .{ .start = .{ .fast = fast } }, now_ms);
}

fn fail(state: *State, kind: Failure.Kind, now_ms: u64) Plan {
    return step(state, .{ .failed = .{ .kind = kind } }, now_ms);
}

/// Ticks once a second until a send goes out; returns the plan and its time.
fn tickUntilSend(state: *State, from_ms: u64) struct { plan: Plan, at_ms: u64 } {
    var now_ms = from_ms;
    var ticks: usize = 0;
    while (ticks < 400) : (ticks += 1) {
        now_ms += 1_000;
        const plan = step(state, .tick, now_ms);
        if (plan.send != null) return .{ .plan = plan, .at_ms = now_ms };
    }
    return .{ .plan = .{}, .at_ms = now_ms };
}

fn columns(text: []const u8) usize {
    var count: usize = 0;
    for (text) |byte| {
        if (byte & 0xc0 != 0x80) count += 1;
    }
    return count;
}

fn startsWith(text: []const u8, prefix: []const u8) bool {
    return std.mem.startsWith(u8, text, prefix);
}

test "recovery: a record a close saved clean reads as closed, and no other record does" {
    var clean = State{ .phase = .sending, .flags = .{ .clean_exit = true }, .attempt = 1 };
    const saved = encode(&clean, 0);
    try testing.expect(closedCleanly(saved));

    var unclean = clean;
    unclean.flags.clean_exit = false;
    try testing.expect(!closedCleanly(encode(&unclean, 0)));

    var torn = saved;
    torn[1] ^= 1;
    try testing.expect(!closedCleanly(torn));
    try testing.expect(!closedCleanly(@splat(0)));
}

test "a request waits for the user only at a question, never while it waits for time or a send" {
    var state: State = .{};
    _ = step(&state, .{ .start = .{} }, 0);
    try testing.expect(!waitsForUser(&state));
    _ = step(&state, .{ .failed = .{ .kind = .rate_limited } }, 0);
    try testing.expect(!waitsForUser(&state));
    _ = step(&state, .{ .failed = .{ .kind = .quota } }, 0);
    try testing.expect(!waitsForUser(&state));
    _ = step(&state, .tick, 60_000);
    _ = step(&state, .{ .failed = .{ .kind = .quota } }, 60_000);
    try testing.expect(waitsForUser(&state));
    // A sign-in wait's own resend that fails on the way waits for the
    // sign-in again.
    var signing: State = .{};
    _ = step(&signing, .{ .start = .{} }, 0);
    _ = step(&signing, .{ .failed = .{ .kind = .sign_in } }, 0);
    try testing.expect(waitsForUser(&signing));
    _ = step(&signing, .tick, sign_in_poll_ms);
    try testing.expect(!waitsForUser(&signing));
    _ = step(&signing, .{ .failed = .{ .kind = .server } }, sign_in_poll_ms);
    try testing.expect(waitsForUser(&signing));
}

test "a rejected request whose model is missing names its ID for the card and sends only on the answer" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    const model = "google/gemini-4-neon-unknown";
    const asked = step(&state, .{ .failed = .{ .kind = .rejected, .model_missing = model } }, 1_000);
    try testing.expect(asked.send == null);
    try testing.expect(asked.save != null);
    try testing.expectEqual(Status.Kind.need_user, asked.status.?.kind);
    try testing.expectEqual(Status.Need.rejected, asked.status.?.need.?);
    try testing.expectEqualStrings("The provider rejected this request \u{b7} press Esc", asked.status.?.text.slice());
    try testing.expectEqualStrings(model, asked.status.?.model_missing.slice());
    try testing.expect(waitsForUser(&state));

    // Time alone does not send the request again.
    const ticked = step(&state, .tick, 61_000);
    try testing.expect(ticked.send == null);
    try testing.expect(ticked.status == null);

    // The person's model pick sends it once, and not again on a tick.
    const picked = step(&state, .model_picked, 62_000);
    try testing.expect(picked.send != null);
    try testing.expectEqual(Status.Kind.retrying, picked.status.?.kind);
    try testing.expectEqual(@as(u8, 0), picked.status.?.model_missing.len);
    try testing.expect(step(&state, .tick, 63_000).send == null);

    // Another rejected request, and every other kind, leave the field empty.
    const plain = step(&state, .{ .failed = .{ .kind = .rejected } }, 64_000);
    try testing.expectEqual(@as(u8, 0), plain.status.?.model_missing.len);
    try testing.expect(plain.send == null);
}

test "recovery: a rejected wait with a missing model uses the one askUser transition" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    const model = "google/gemini-4-neon-unknown";
    const asked = askUserNaming(&state, .rejected, model, 1_000);
    try testing.expect(asked.send == null);
    try testing.expect(asked.save != null);
    try testing.expectEqual(Status.Kind.need_user, asked.status.?.kind);
    try testing.expectEqual(Status.Need.rejected, asked.status.?.need.?);
    try testing.expectEqualStrings("The provider rejected this request \u{b7} press Esc", asked.status.?.text.slice());
    try testing.expectEqualStrings(model, asked.status.?.model_missing.slice());
}

test "a missing model ID too long for the status stops at whole characters" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    // 83 three-byte characters and two four-byte ones: the 255-byte cut with
    // its marker lands inside the first four-byte character.
    var raw: [83 * 3 + 2 * 4]u8 = undefined;
    for (0..83) |index| @memcpy(raw[index * 3 ..][0..3], "\u{65e5}");
    @memcpy(raw[83 * 3 ..][0..4], "\u{1f600}");
    @memcpy(raw[83 * 3 + 4 ..][0..4], "\u{1f600}");
    const plan = step(&state, .{ .failed = .{ .kind = .rejected, .model_missing = &raw } }, 1_000);
    const shown = plan.status.?.model_missing.slice();
    try testing.expect(shown.len <= 255);
    try testing.expect(std.mem.endsWith(u8, shown, "..."));
    try testing.expect(std.unicode.utf8ValidateSlice(shown));
    // 83 whole three-byte characters and the marker.
    try testing.expectEqual(@as(usize, 83 * 3 + 3), shown.len);
    var index: usize = 0;
    while (index < 83 * 3) : (index += 3) {
        try testing.expectEqualStrings("\u{65e5}", shown[index..][0..3]);
    }
}

test "a failure's own words name it in the wait and the resend, and a failure without them keeps its kind's name" {
    const words = "local did not send a first response within 120 s; raise timeouts.first_response_ms";
    var state: State = .{};
    _ = startNew(&state, 10_000, false);

    const named = step(&state, .{ .failed = .{ .kind = .dropped, .cause_text = words } }, 19_000);
    try testing.expectEqual(Status.Kind.waiting, named.status.?.kind);
    try testing.expectEqualStrings(words ++ " · in 1s (try 2)", named.status.?.text.slice());
    const named_retry = tickUntilSend(&state, 19_000);
    try testing.expectEqualStrings(words ++ " · retrying (try 2)", named_retry.plan.status.?.text.slice());
    // The record never holds the words.
    const restored = decode(encode(&state, named_retry.at_ms)) orelse return error.TestExpectedRecord;
    try testing.expectEqual(@as(?Failure.Kind, .dropped), restored.cause);
    try testing.expectEqual(@as(u8, 0), restored.cause_text.len);

    const dropped = fail(&state, .dropped, named_retry.at_ms + 500);
    try testing.expect(startsWith(dropped.status.?.text.slice(), "Connection lost · in "));
    const dropped_retry = tickUntilSend(&state, named_retry.at_ms + 500);
    try testing.expectEqualStrings("Connection lost · retrying (try 3)", dropped_retry.plan.status.?.text.slice());

    const server = fail(&state, .server, dropped_retry.at_ms + 500);
    try testing.expect(startsWith(server.status.?.text.slice(), "Gateway error · in "));
}

test "words longer than the status line takes leave the kind's name" {
    const words: [max_cause_text_bytes + 1]u8 = @splat('w');
    var state: State = .{};
    _ = startNew(&state, 10_000, false);
    const failed = step(&state, .{ .failed = .{ .kind = .dropped, .cause_text = &words } }, 19_000);
    try testing.expectEqualStrings("Connection lost · in 1s (try 2)", failed.status.?.text.slice());
}

test "an unreadable reply waits and resends as a dropped connection does, under its own name" {
    var state: State = .{};
    _ = startNew(&state, 10_000, false);
    const failed = fail(&state, .unreadable, 19_000);
    try testing.expect(failed.send == null);
    try testing.expectEqualStrings("Unreadable reply · in 1s (try 2)", failed.status.?.text.slice());
    const retry = tickUntilSend(&state, 19_000);
    try testing.expectEqualStrings("Unreadable reply · retrying (try 2)", retry.plan.status.?.text.slice());
    // A relaunch reads the cause back from the record.
    const restored = decode(encode(&state, retry.at_ms)) orelse return error.TestExpectedRecord;
    try testing.expectEqual(@as(?Failure.Kind, .unreadable), restored.cause);
}

test "a dropped connection waits, retries, and clears at the first byte" {
    var state: State = .{};
    const started = startNew(&state, 10_000, false);
    try testing.expect(started.save != null);
    try testing.expectEqual(Send{}, started.send.?);
    try testing.expect(started.status == null);

    const failed = fail(&state, .dropped, 19_000);
    try testing.expect(failed.save != null);
    try testing.expect(failed.send == null);
    try testing.expectEqual(Status.Kind.waiting, failed.status.?.kind);
    try testing.expectEqualStrings("Connection lost · in 1s (try 2)", failed.status.?.text.slice());

    const retry = tickUntilSend(&state, 19_000);
    try testing.expect(retry.plan.save != null);
    try testing.expectEqual(Send{}, retry.plan.send.?);
    try testing.expectEqualStrings("Connection lost · retrying (try 2)", retry.plan.status.?.text.slice());

    const flowing = step(&state, .responding, retry.at_ms + 300);
    try testing.expectEqual(Status.Kind.clear, flowing.status.?.kind);
    try testing.expectEqual(Plan{}, step(&state, .tick, retry.at_ms + 1_000));

    const done = step(&state, .succeeded, retry.at_ms + 2_000);
    try testing.expectEqual(Finish.succeeded, done.finish.?);
    try testing.expect(done.status == null);
    try testing.expectEqual(Phase.idle, state.phase);
}

test "the countdown updates once a second while waiting" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    const failed = step(&state, .{ .failed = .{ .kind = .rate_limited, .retry_after_ms = 5_000 } }, 1_000);
    try testing.expectEqualStrings("Rate limited · in 5s (try 2)", failed.status.?.text.slice());
    // The same second shows the same text, so there is nothing to redraw.
    try testing.expectEqual(Plan{}, step(&state, .tick, 1_000));
    const later = step(&state, .tick, 2_000);
    try testing.expectEqualStrings("Rate limited · in 4s (try 2)", later.status.?.text.slice());
}

test "a resend keeps its retry status while the model is silent, until the first byte" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    _ = fail(&state, .dropped, 1_000);
    const retry = tickUntilSend(&state, 1_000);
    try testing.expectEqualStrings("Connection lost · retrying (try 2)", retry.plan.status.?.text.slice());
    // A slow link keeps the resend silent for a minute; the line stays.
    var now_ms = retry.at_ms;
    while (now_ms < retry.at_ms + 70_000) : (now_ms += 1_000) {
        try testing.expectEqual(Plan{}, step(&state, .tick, now_ms));
    }
    const flowing = step(&state, .responding, retry.at_ms + 70_500);
    try testing.expectEqual(Status.Kind.clear, flowing.status.?.kind);
    const done = step(&state, .succeeded, retry.at_ms + 71_000);
    try testing.expectEqual(Plan{ .finish = .succeeded }, done);
}

test "the next automatic try is the resend on the wire or the one after the wait" {
    var state: State = .{};
    try testing.expectEqual(@as(?u16, null), nextAutomaticTry(&state));
    _ = startNew(&state, 0, false);
    // The first send is no retry.
    try testing.expectEqual(@as(?u16, null), nextAutomaticTry(&state));
    _ = fail(&state, .dropped, 1_000);
    try testing.expectEqual(@as(?u16, 2), nextAutomaticTry(&state));
    _ = tickUntilSend(&state, 1_000);
    try testing.expectEqual(@as(?u16, 2), nextAutomaticTry(&state));
    // A failure only the user can fix makes no try on its own.
    _ = fail(&state, .quota, 9_000);
    try testing.expectEqual(@as(?u16, null), nextAutomaticTry(&state));
}

test "a resend after the user's sign-in or a compaction is no try the module made on its own" {
    // The user signed in while the wait's own resend was on the wire, and
    // that resend failed with the old login.
    var signed_in: State = .{};
    _ = startNew(&signed_in, 0, false);
    _ = fail(&signed_in, .sign_in, 1_000);
    _ = step(&signed_in, .tick, 181_000);
    _ = step(&signed_in, .user_continue, 181_500);
    try testing.expect(fail(&signed_in, .sign_in, 182_000).send != null);
    try testing.expectEqual(@as(?u16, null), nextAutomaticTry(&signed_in));
    // A request too long goes out compacted: a new request, no resend.
    var long: State = .{};
    _ = startNew(&long, 0, false);
    try testing.expect(fail(&long, .too_long, 1_000).send.?.compact_first);
    try testing.expectEqual(@as(?u16, null), nextAutomaticTry(&long));
    // A blocked reply and a refused effort update go again on their own.
    var blocked: State = .{};
    _ = startNew(&blocked, 0, false);
    _ = fail(&blocked, .content_filter, 1_000);
    try testing.expectEqual(@as(?u16, 2), nextAutomaticTry(&blocked));
    _ = step(&blocked, .{ .failed = .{ .kind = .rejected, .updates_refused = true } }, 2_000);
    try testing.expectEqual(@as(?u16, 3), nextAutomaticTry(&blocked));
}

test "a cause is named by fx's words, else its kind's, and a kind the status line asks about is unnamed" {
    var state: State = .{};
    try testing.expectEqual(@as(?[]const u8, null), causeName(&state));
    const names = [_]struct { kind: Failure.Kind, name: ?[]const u8 }{
        .{ .kind = .offline, .name = "Offline" },
        .{ .kind = .dropped, .name = "Connection lost" },
        .{ .kind = .unreadable, .name = "Unreadable reply" },
        .{ .kind = .server, .name = "Gateway error" },
        .{ .kind = .refused, .name = "Gateway refused the login" },
        .{ .kind = .rate_limited, .name = "Rate limited" },
        .{ .kind = .too_long, .name = "Conversation too long" },
        .{ .kind = .content_filter, .name = "Blocked by the content filter" },
        .{ .kind = .rejected, .name = null },
        .{ .kind = .sign_in, .name = null },
        .{ .kind = .quota, .name = null },
        .{ .kind = .daily_limit, .name = null },
    };
    for (names) |entry| {
        state.cause = entry.kind;
        if (entry.name) |name| {
            try testing.expectEqualStrings(name, causeName(&state).?);
        } else {
            try testing.expectEqual(@as(?[]const u8, null), causeName(&state));
        }
    }
    noteCause(&state, .dropped, "local sent no first response");
    try testing.expectEqualStrings("local sent no first response", causeName(&state).?);
}

test "the cause of the module's own resend is the status row's, and a send it does not make names none" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    try testing.expectEqual(@as(?[]const u8, null), automaticRetryCause(&state));
    _ = step(&state, .{ .failed = .{ .kind = .server, .retry_after_ms = 4_000 } }, 1_000);
    try testing.expectEqualStrings("Gateway error", automaticRetryCause(&state).?);
    const retry = tickUntilSend(&state, 1_000);
    try testing.expectEqualStrings("Gateway error · retrying (try 2)", retry.plan.status.?.text.slice());
    try testing.expectEqualStrings("Gateway error", automaticRetryCause(&state).?);
    _ = fail(&state, .dropped, retry.at_ms + 500);
    try testing.expectEqualStrings("Connection lost", automaticRetryCause(&state).?);
    // fx's own words, as the status row shows them.
    const words = "local did not send a first response within 120 s";
    _ = tickUntilSend(&state, retry.at_ms + 500);
    _ = step(&state, .{ .failed = .{ .kind = .dropped, .cause_text = words } }, retry.at_ms + 10_000);
    try testing.expectEqualStrings(words, automaticRetryCause(&state).?);
    // A failure only the user can fix makes no try on its own.
    const named_retry = tickUntilSend(&state, retry.at_ms + 10_000);
    _ = fail(&state, .quota, named_retry.at_ms + 500);
    try testing.expectEqual(@as(?[]const u8, null), automaticRetryCause(&state));

    // A blocked reply goes again at once, under the status row's name.
    var blocked: State = .{};
    _ = startNew(&blocked, 0, false);
    const resent = fail(&blocked, .content_filter, 1_000);
    try testing.expectEqualStrings("Blocked by the content filter · retrying (1/3)", resent.status.?.text.slice());
    try testing.expectEqualStrings("Blocked by the content filter", automaticRetryCause(&blocked).?);
    // A refused effort update goes again on its own, but the status row
    // names no failure for it.
    _ = step(&blocked, .{ .failed = .{ .kind = .rejected, .updates_refused = true } }, 2_000);
    try testing.expectEqual(@as(?u16, 3), nextAutomaticTry(&blocked));
    try testing.expectEqual(@as(?[]const u8, null), automaticRetryCause(&blocked));
}

test "a resumed request's try goes on from the try that was cut off" {
    var state: State = .{};
    const first = step(&state, .{ .start = .{} }, 1_000);
    try testing.expectEqual(@as(u16, 1), currentTry(&state));
    // fx dies with the first try on the wire; the next launch resumes it.
    var resumed: State = .{};
    const plan = step(&resumed, .{ .start = .{ .resume_from = first.save.? } }, 60_000);
    try testing.expect(plan.send != null);
    try testing.expectEqual(@as(u16, 2), currentTry(&resumed));
    try testing.expectEqualStrings("Resuming the interrupted request (try 2)", plan.status.?.text.slice());
}

test "a quick refusal goes from the retry status straight to its countdown" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    _ = step(&state, .{ .failed = .{ .kind = .rate_limited, .retry_after_ms = 2_000 } }, 1_000);
    const retry = tickUntilSend(&state, 1_000);
    try testing.expectEqual(Plan{}, step(&state, .tick, retry.at_ms + 1_000));
    const refused = step(&state, .{ .failed = .{ .kind = .rate_limited, .retry_after_ms = 2_000 } }, retry.at_ms + 1_500);
    try testing.expectEqual(Status.Kind.waiting, refused.status.?.kind);
    try testing.expectEqualStrings("Rate limited · in 2s (try 3)", refused.status.?.text.slice());
}

test "a resend that fails after a long silence shows its countdown again" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    _ = fail(&state, .dropped, 1_000);
    const retry = tickUntilSend(&state, 1_000);
    _ = step(&state, .tick, retry.at_ms + 2_000);
    // The dead-peer probes fail a silent connection after 45 seconds.
    const failed = fail(&state, .dropped, retry.at_ms + 45_000);
    try testing.expectEqual(Status.Kind.waiting, failed.status.?.kind);
    try testing.expect(startsWith(failed.status.?.text.slice(), "Connection lost · in "));
    try testing.expect(std.mem.endsWith(u8, failed.status.?.text.slice(), " (try 3)"));
}

test "a healthy request shows nothing" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    try testing.expectEqual(Plan{}, step(&state, .tick, 1_000));
    try testing.expectEqual(Plan{}, step(&state, .responding, 1_200));
    const done = step(&state, .succeeded, 2_000);
    try testing.expectEqual(Plan{ .finish = .succeeded }, done);
}

test "backoff grows to the 30 second cap and never past it" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    var now_ms: u64 = 0;
    for (0..12) |round| {
        // Alternate kinds so neither escalates; both share the backoff.
        _ = fail(&state, if (round % 2 == 0) .server else .rate_limited, now_ms);
        const wait_ms = state.wait_until_ms - now_ms;
        const base = backoff_ms[@min(round, backoff_ms.len - 1)];
        try testing.expect(wait_ms <= base);
        try testing.expect(wait_ms >= @as(u64, base) * jitter_floor_percent / 100);
        try testing.expect(wait_ms <= 30_000);
        if (round >= backoff_ms.len) try testing.expect(wait_ms >= 24_000);
        const retry = tickUntilSend(&state, now_ms);
        try testing.expect(retry.plan.send != null);
        try testing.expect(retry.at_ms >= state.wait_until_ms or state.phase == .sending);
        now_ms = retry.at_ms;
    }
}

test "rate limits wait as long as the server asks, capped at the ceiling" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    _ = step(&state, .{ .failed = .{ .kind = .rate_limited, .retry_after_ms = 20_000 } }, 5_000);
    try testing.expectEqual(@as(u64, 25_000), state.wait_until_ms);
    try testing.expect(step(&state, .tick, 24_999).send == null);
    try testing.expect(step(&state, .tick, 25_000).send != null);

    // A longer hint waits the 30 second ceiling.
    _ = step(&state, .{ .failed = .{ .kind = .rate_limited, .retry_after_ms = 600_000 } }, 30_000);
    try testing.expectEqual(@as(u64, 60_000), state.wait_until_ms);
    try testing.expect(step(&state, .tick, 60_000).send != null);

    // Hints never advanced the backoff, so the first unhinted wait is the
    // first step. A zero hint carries no information and falls back to it.
    _ = step(&state, .{ .failed = .{ .kind = .rate_limited, .retry_after_ms = 0 } }, 70_000);
    try testing.expect(state.wait_until_ms > 70_000);
    try testing.expect(state.wait_until_ms <= 70_000 + backoff_ms[0]);
}

test "offline retries back off with jitter up to 30 seconds and never escalate" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    var now_ms: u64 = 0;
    const expected = [_]u64{ 1_000, 2_000, 5_000, 10_000, 15_000, 30_000, 30_000 };
    for (expected) |base_ms| {
        const plan = fail(&state, .offline, now_ms);
        const wait_ms = state.wait_until_ms - now_ms;
        try testing.expect(wait_ms >= base_ms * jitter_floor_percent / 100);
        try testing.expect(wait_ms <= base_ms);
        try testing.expect(wait_ms <= 30_000);
        try testing.expect(startsWith(plan.status.?.text.slice(), "Offline · in "));
        now_ms = tickUntilSend(&state, now_ms).at_ms;
    }
    try testing.expectEqual(Flags{}, state.flags);
    try testing.expectEqual(@as(u8, 0), state.streak);
}

test "repeated drops keep retrying the same way" {
    var state: State = .{};
    _ = startNew(&state, 0, true);
    var now_ms: u64 = 0;
    var last: Plan = .{};
    for (0..5) |_| {
        _ = fail(&state, .dropped, now_ms);
        const retry = tickUntilSend(&state, now_ms);
        last = retry.plan;
        now_ms = retry.at_ms;
    }
    try testing.expectEqual(Send{}, last.send.?);
    try testing.expect(startsWith(last.status.?.text.slice(), "Connection lost · retrying (try 6)"));
}

test "a server's Retry-After sets the wait, capped at the ceiling" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    _ = step(&state, .{ .failed = .{ .kind = .server, .retry_after_ms = 3_000 } }, 1_000);
    try testing.expectEqual(@as(u64, 4_000), state.wait_until_ms);
    _ = tickUntilSend(&state, 1_000);
    _ = step(&state, .{ .failed = .{ .kind = .server, .retry_after_ms = 600_000 } }, 10_000);
    try testing.expectEqual(@as(u64, 40_000), state.wait_until_ms);
}

test "three gateway errors drop Fast only when Fast is on" {
    for ([_]bool{ true, false }) |fast| {
        var state: State = .{};
        _ = startNew(&state, 0, fast);
        var now_ms: u64 = 0;
        var last: Plan = .{};
        for (0..3) |_| {
            _ = fail(&state, .server, now_ms);
            const retry = tickUntilSend(&state, now_ms);
            last = retry.plan;
            now_ms = retry.at_ms;
        }
        try testing.expectEqual(fast, last.send.?.no_fast);
        const text = last.status.?.text.slice();
        if (fast) {
            try testing.expect(startsWith(text, "Gateway error · retrying without Fast (try 4)"));
        } else {
            try testing.expect(startsWith(text, "Gateway error · retrying (try 4)"));
        }
    }
}

test "too long compacts once at once, then waits for the user" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    const compact = fail(&state, .too_long, 1_000);
    try testing.expect(compact.save != null);
    try testing.expectEqual(Send{ .compact_first = true }, compact.send.?);
    try testing.expectEqualStrings("Conversation too long · compacting, then retrying", compact.status.?.text.slice());

    const ask = fail(&state, .too_long, 2_000);
    try testing.expect(ask.send == null);
    try testing.expectEqual(Status.Need.too_long, ask.status.?.need.?);
    try testing.expectEqualStrings("Still too long · Esc, then shorten it", ask.status.?.short.slice());
}

test "out of credits waits for the user and continues after Enter" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    const ask = fail(&state, .quota, 3_000);
    try testing.expectEqual(Status.Need.quota, ask.status.?.need.?);
    try testing.expectEqualStrings("Out of credits", ask.status.?.text.slice());
    try testing.expectEqual(Plan{}, step(&state, .tick, 60_000));

    const resumed = step(&state, .user_continue, 64_000);
    try testing.expect(resumed.save != null);
    try testing.expectEqual(Send{}, resumed.send.?);
    try testing.expectEqualStrings("Retrying (try 2)", resumed.status.?.text.slice());
}

test "daily limit formats reset time and refuses retry" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    const ask = step(&state, .{ .failed = .{ .kind = .daily_limit, .retry_after_ms = 19_104 * 1000 } }, 1_000);
    try testing.expect(ask.send == null);
    try testing.expectEqual(Status.Kind.need_user, ask.status.?.kind);
    try testing.expectEqual(Status.Need.daily_limit, ask.status.?.need.?);
    try testing.expectEqualStrings("Usage limit reached · resets in 5 h 18 min", ask.status.?.text.slice());
    try testing.expect(!usesAnswer(&state, .user_continue));
    try testing.expectEqual(Plan{}, step(&state, .user_continue, 2_000));
    try testing.expectEqual(Plan{}, step(&state, .tick, 60_000));
    const cancelled = step(&state, .user_cancel, 3_000);
    try testing.expectEqual(Finish.cancelled, cancelled.finish.?);

    var no_reset: State = .{};
    _ = startNew(&no_reset, 0, false);
    const ask_plain = fail(&no_reset, .daily_limit, 1_000);
    try testing.expectEqualStrings("Usage limit reached", ask_plain.status.?.text.slice());
}

test "a usage limit that resets in days counts days and hours" {
    const cases = [_]struct { reset_s: u32, text: []const u8 }{
        .{ .reset_s = 86_400, .text = "Usage limit reached · resets in 1 d" },
        .{ .reset_s = 26 * 86_400 + 3 * 3_600 + 59, .text = "Usage limit reached · resets in 26 d 3 h" },
        .{ .reset_s = 86_399, .text = "Usage limit reached · resets in 23 h 59 min" },
    };
    for (cases) |case| {
        var state: State = .{};
        _ = startNew(&state, 0, false);
        const ask = step(&state, .{ .failed = .{ .kind = .daily_limit, .retry_after_ms = case.reset_s * 1000 } }, 1_000);
        try testing.expectEqualStrings(case.text, ask.status.?.text.slice());
    }
}

test "sign-in waits, then names the retry" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    const ask = fail(&state, .sign_in, 1_000);
    try testing.expectEqual(Status.Kind.need_user, ask.status.?.kind);
    try testing.expectEqual(Status.Need.sign_in, ask.status.?.need.?);
    try testing.expectEqualStrings("Sign-in expired · waiting 0s · next try in 3m 00s", ask.status.?.text.slice());
    try testing.expectEqualStrings("Sign-in expired · waiting 0s", ask.status.?.short.slice());
    const resumed = step(&state, .user_continue, 64_000);
    try testing.expectEqualStrings("Signed in · retrying (try 2)", resumed.status.?.text.slice());
}

test "a wait for a sign-in resends on its own after three minutes and keeps the sign-in status" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    _ = fail(&state, .sign_in, 1_000);
    // The wait counts up every second and sends nothing before its end.
    const early = step(&state, .tick, 2_000);
    try testing.expect(early.send == null);
    try testing.expectEqualStrings("Sign-in expired · waiting 1s · next try in 2m 59s", early.status.?.text.slice());
    const last_second = step(&state, .tick, 180_999);
    try testing.expect(last_second.send == null);
    try testing.expectEqualStrings("Sign-in expired · waiting 2m 59s · next try in 1s", last_second.status.?.text.slice());

    const polled = step(&state, .tick, 181_000);
    try testing.expectEqual(Send{}, polled.send.?);
    try testing.expectEqual(Status.Kind.need_user, polled.status.?.kind);
    try testing.expectEqual(Status.Need.sign_in, polled.status.?.need.?);
    try testing.expectEqualStrings("Sign-in expired · waiting 3m 00s · trying again", polled.status.?.text.slice());
    try testing.expectEqual(@as(u16, 2), state.attempt);
    // The record says a send is in flight, and holds no need.
    const saved = decode(polled.save.?).?;
    try testing.expectEqual(Phase.sending, saved.phase);
    try testing.expect(saved.need == null);

    // The resend keeps the sign-in status.
    const later = step(&state, .tick, 190_000);
    if (later.status) |status| try testing.expectEqual(Status.Kind.need_user, status.kind);
    // A refusal waits again, and the status counts the whole wait.
    const again = fail(&state, .sign_in, 191_000);
    try testing.expect(again.send == null);
    try testing.expectEqualStrings("Sign-in expired · waiting 3m 10s · next try in 3m 00s", again.status.?.text.slice());
    try testing.expectEqual(@as(u64, 371_000), state.wait_until_ms);
}

test "a sign-in resend that gets an answer clears the sign-in status" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    _ = fail(&state, .sign_in, 1_000);
    _ = step(&state, .tick, 181_000);
    const flowing = step(&state, .responding, 182_000);
    try testing.expectEqual(Status.Kind.clear, flowing.status.?.kind);
    // A failure after the answer started is an ordinary one.
    const dropped = fail(&state, .dropped, 183_000);
    try testing.expectEqual(Status.Kind.waiting, dropped.status.?.kind);
    _ = tickUntilSend(&state, 183_000);
    _ = step(&state, .responding, 190_000);
    const done = step(&state, .succeeded, 191_000);
    try testing.expectEqual(Finish.succeeded, done.finish.?);
}

test "a sign-in that finishes during a resend sends again at once when the resend fails" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    _ = fail(&state, .sign_in, 1_000);
    _ = step(&state, .tick, 181_000);
    // The continue waits for the resend's answer.
    const early = step(&state, .user_continue, 181_500);
    try testing.expect(early.send == null and early.status == null);
    const resent = fail(&state, .sign_in, 182_000);
    try testing.expectEqual(Send{}, resent.send.?);
    try testing.expectEqualStrings("Signed in · retrying (try 3)", resent.status.?.text.slice());
    // Without a continue, the same failure waits.
    var other: State = .{};
    _ = startNew(&other, 0, false);
    _ = fail(&other, .sign_in, 1_000);
    _ = step(&other, .tick, 181_000);
    try testing.expect(fail(&other, .sign_in, 182_000).send == null);
}

test "a sign-in resend that fails on the way keeps the sign-in wait, so fx opens no second sign-in" {
    for ([_]Failure.Kind{ .offline, .dropped, .unreadable, .server, .rate_limited, .refused }) |kind| {
        var state: State = .{};
        _ = startNew(&state, 0, false);
        _ = fail(&state, .sign_in, 1_000);
        _ = step(&state, .tick, 181_000);
        const kept = fail(&state, kind, 191_000);
        try testing.expect(kept.send == null);
        try testing.expectEqual(Status.Kind.need_user, kept.status.?.kind);
        try testing.expectEqual(Status.Need.sign_in, kept.status.?.need.?);
        // The status counts the whole wait, and the next resend is a full
        // wait away.
        try testing.expectEqualStrings("Sign-in expired · waiting 3m 10s · next try in 3m 00s", kept.status.?.text.slice());
        try testing.expectEqual(@as(u64, 371_000), state.wait_until_ms);
        // After a sign-in that finished while that resend was on the wire,
        // the failure is an ordinary one: a short wait, then a resend with
        // the new login. `failed` hands back no send, since the turn loop
        // takes a transient failure's send from the wait.
        var signed_in: State = .{};
        _ = startNew(&signed_in, 0, false);
        _ = fail(&signed_in, .sign_in, 1_000);
        _ = step(&signed_in, .tick, 181_000);
        _ = step(&signed_in, .user_continue, 181_500);
        const waited = fail(&signed_in, kind, 182_000);
        try testing.expect(waited.send == null);
        try testing.expectEqual(Status.Kind.waiting, waited.status.?.kind);
        const retry = tickUntilSend(&signed_in, 182_000);
        try testing.expect(retry.plan.send != null);
        try testing.expectEqual(@as(u16, 3), signed_in.attempt);
    }
    // A failure of an ordinary resend still waits as before.
    var ordinary: State = .{};
    _ = startNew(&ordinary, 0, false);
    try testing.expectEqual(Status.Kind.waiting, fail(&ordinary, .dropped, 1_000).status.?.kind);
}

test "a daily limit takes a model pick at once, and no plain continue" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    _ = step(&state, .{ .failed = .{ .kind = .daily_limit, .retry_after_ms = 19_104 * 1000 } }, 1_000);
    try testing.expect(!usesAnswer(&state, .user_continue));
    try testing.expect(usesAnswer(&state, .model_picked));
    try testing.expectEqual(Plan{}, step(&state, .user_continue, 2_000));
    const picked = step(&state, .model_picked, 3_000);
    try testing.expect(picked.send != null);
    try testing.expect(picked.save != null);
    // The pick answered the wait, so it asks nothing more.
    try testing.expect(!usesAnswer(&state, .model_picked));
    try testing.expectEqual(Plan{}, step(&state, .model_picked, 4_000));
}

/// A request that waits for a sign-in, with its wait's own resend on the
/// wire at 181 s.
fn pickDuringSignInResend(state: *State) void {
    _ = startNew(state, 0, false);
    _ = fail(state, .sign_in, 1_000);
    _ = step(state, .tick, 181_000);
}

test "a model pick during a sign-in wait's resend answers each failure that would ask, and sends at once" {
    for ([_]Failure.Kind{ .sign_in, .rejected, .quota, .daily_limit, .content_filter, .too_long, .not_sent }) |kind| {
        var state: State = .{};
        pickDuringSignInResend(&state);
        try testing.expect(usesAnswer(&state, .model_picked));
        const early = step(&state, .model_picked, 181_500);
        try testing.expect(early.send == null and early.status == null);
        // The failure was the old model's, so it asks nothing: the request
        // goes out on the picked one, as a pick for a wait does, and says
        // nothing of a sign-in the person did not make.
        const resent = fail(&state, kind, 182_000);
        try testing.expectEqual(Send{}, resent.send.?);
        try testing.expectEqualStrings("Retrying (try 3)", resent.status.?.text.slice());
        try testing.expect(!waitsForUser(&state));
    }
}

test "a model picked after three gateway errors dropped Fast for the old model sends Fast again" {
    for ([_]Event{ .model_picked, .user_continue }) |answer| {
        var state: State = .{};
        _ = startNew(&state, 0, true);
        var now_ms: u64 = 0;
        for (0..3) |_| {
            _ = fail(&state, .server, now_ms);
            now_ms = tickUntilSend(&state, now_ms).at_ms;
        }
        try testing.expect(state.flags.no_fast);
        // The old model is gone, so the request waits for the person.
        _ = fail(&state, .rejected, now_ms + 1_000);
        const sent = step(&state, answer, now_ms + 2_000);
        // A pick sends the request to another model, so Fast was not its
        // problem, and the save with the send keeps that for a relaunch. A
        // plain continue sends the same model again, still without Fast.
        const picked = answer == .model_picked;
        try testing.expectEqual(!picked, sent.send.?.no_fast);
        try testing.expectEqual(!picked, decode(sent.save.?).?.flags.no_fast);
        if (picked) {
            // The picked model gets its own run of gateway errors: its first
            // one keeps Fast.
            _ = fail(&state, .server, now_ms + 3_000);
            try testing.expect(!tickUntilSend(&state, now_ms + 3_000).plan.send.?.no_fast);
        }
    }
    // A pick during a sign-in wait's own resend answers the resend's failure
    // with a send that may use Fast as well.
    var polled: State = .{};
    _ = startNew(&polled, 0, true);
    polled.flags.no_fast = true;
    _ = fail(&polled, .sign_in, 1_000);
    _ = step(&polled, .tick, 181_000);
    _ = step(&polled, .model_picked, 181_500);
    const resent = fail(&polled, .rejected, 182_000);
    try testing.expect(!resent.send.?.no_fast);
}

test "a model picked for a sign-in wait sends at once and says nothing of a sign-in, while a continue says signed in" {
    var picked: State = .{};
    _ = startNew(&picked, 0, false);
    _ = fail(&picked, .sign_in, 1_000);
    const resent = step(&picked, .model_picked, 2_000);
    try testing.expectEqual(Send{}, resent.send.?);
    try testing.expectEqualStrings("Retrying (try 2)", resent.status.?.text.slice());
    var signed_in: State = .{};
    _ = startNew(&signed_in, 0, false);
    _ = fail(&signed_in, .sign_in, 1_000);
    const continued = step(&signed_in, .user_continue, 2_000);
    try testing.expectEqualStrings("Signed in · retrying (try 2)", continued.status.?.text.slice());
}

test "a model pick during a sign-in wait's resend waits out a failure on the way, then sends" {
    for ([_]Failure.Kind{ .offline, .dropped, .unreadable, .server, .rate_limited, .refused }) |kind| {
        var state: State = .{};
        pickDuringSignInResend(&state);
        _ = step(&state, .model_picked, 181_500);
        const waited = fail(&state, kind, 182_000);
        try testing.expect(waited.send == null);
        try testing.expectEqual(Status.Kind.waiting, waited.status.?.kind);
        try testing.expect(tickUntilSend(&state, 182_000).plan.send != null);
    }
}

test "a model pick during a sign-in wait's resend still resends without refused effort updates" {
    var state: State = .{};
    pickDuringSignInResend(&state);
    _ = step(&state, .model_picked, 181_500);
    const resent = step(&state, .{ .failed = .{ .kind = .rejected, .updates_refused = true } }, 182_000);
    try testing.expect(resent.send.?.no_effort_updates);
}

test "a model pick during a sign-in wait's resend outlasts a continue given with it" {
    for ([_][2]Event{ .{ .model_picked, .user_continue }, .{ .user_continue, .model_picked } }) |answers| {
        var state: State = .{};
        pickDuringSignInResend(&state);
        _ = step(&state, answers[0], 181_500);
        _ = step(&state, answers[1], 181_600);
        try testing.expect(fail(&state, .rejected, 182_000).send != null);
    }
}

test "a plain continue answers every wait but a daily limit's" {
    for (std.enums.values(Status.Need)) |need| {
        try testing.expectEqual(need != .daily_limit, need.takesContinue());
    }
}

test "an answer the module has no use for is one fx traces as dropped" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    try testing.expect(!usesAnswer(&state, .user_continue));
    try testing.expect(!usesAnswer(&state, .sign_in_closed));
    _ = fail(&state, .sign_in, 1_000);
    try testing.expect(usesAnswer(&state, .user_continue));
    try testing.expect(usesAnswer(&state, .sign_in_closed));
    // The wait's own resend keeps a continue for its answer.
    _ = step(&state, .tick, 181_000);
    try testing.expect(usesAnswer(&state, .user_continue));
    try testing.expect(!usesAnswer(&state, .sign_in_closed));
    var quota: State = .{};
    _ = startNew(&quota, 0, false);
    _ = fail(&quota, .quota, 1_000);
    try testing.expect(usesAnswer(&quota, .user_continue));
    try testing.expect(!usesAnswer(&quota, .sign_in_closed));
}

test "the sign-in fx opened closing resends once and keeps the sign-in status" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    _ = fail(&state, .sign_in, 1_000);
    const closed = step(&state, .sign_in_closed, 601_000);
    try testing.expectEqual(Send{}, closed.send.?);
    try testing.expectEqual(Status.Need.sign_in, closed.status.?.need.?);
    // Only a wait for a sign-in resends.
    try testing.expect(step(&state, .sign_in_closed, 601_500).send == null);
    for ([_]Failure.Kind{ .quota, .daily_limit, .rejected, .content_filter }) |kind| {
        var asked: State = .{};
        _ = startNew(&asked, 0, false);
        // A block asks only after its resends.
        const fails: usize = if (kind == .content_filter) content_filter_resends + 1 else 1;
        for (0..fails) |_| _ = fail(&asked, kind, 1_000);
        try testing.expectEqual(Plan{}, step(&asked, .sign_in_closed, 2_000));
        // Their waits never resend by themselves.
        try testing.expectEqual(Plan{}, step(&asked, .tick, 10_000_000));
    }
    var waiting: State = .{};
    _ = startNew(&waiting, 0, false);
    _ = fail(&waiting, .server, 1_000);
    try testing.expectEqual(Plan{}, step(&waiting, .sign_in_closed, 1_500));
}

test "a refused login waits and resends like a gateway error, and keeps Fast" {
    var state: State = .{};
    _ = startNew(&state, 0, true);
    var now_ms: u64 = 0;
    for (0..4) |i| {
        now_ms += 1_000;
        const plan = fail(&state, .refused, now_ms);
        try testing.expect(plan.send == null);
        try testing.expectEqual(Status.Kind.waiting, plan.status.?.kind);
        try testing.expect(startsWith(plan.status.?.text.slice(), "Gateway refused the login · in "));
        if (i == 0) try testing.expect(state.wait_until_ms - now_ms >= 800 and state.wait_until_ms - now_ms <= 1_000);
        const retry = tickUntilSend(&state, now_ms);
        try testing.expect(!retry.plan.send.?.no_fast);
        try testing.expect(startsWith(retry.plan.status.?.text.slice(), "Gateway refused the login · retrying (try "));
        now_ms = retry.at_ms;
    }
    try testing.expect(!state.flags.no_fast);
    // The record keeps the cause, so a relaunch names it too.
    const saved = decode(encode(&state, now_ms)).?;
    try testing.expectEqual(Failure.Kind.refused, saved.cause.?);
}

test "a resumed wait for a sign-in counts its time from the relaunch" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    _ = fail(&state, .sign_in, 1_000);
    const record = step(&state, .closing, 500_000).save.?;
    var next: State = .{};
    const resumed = step(&next, .{ .start = .{ .resume_from = record } }, 9_000_000);
    try testing.expectEqualStrings("Sign-in expired · waiting 0s · next try in 3m 00s", resumed.status.?.text.slice());
    try testing.expect(resumed.send == null);
    try testing.expectEqual(Send{}, step(&next, .tick, 9_180_000).send.?);
}

test "hours of sign-in resends keep the status, the attempt count, and the record bounded" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    _ = fail(&state, .sign_in, 0);
    var now_ms: u64 = 0;
    for (0..70_000) |_| {
        now_ms += sign_in_poll_ms;
        const polled = step(&state, .tick, now_ms);
        try testing.expect(polled.send != null);
        try testing.expectEqual(Status.Need.sign_in, polled.status.?.need.?);
        const again = fail(&state, .sign_in, now_ms);
        try testing.expect(again.send == null);
        try testing.expect(columns(again.status.?.short.slice()) <= 46);
        try testing.expect(!std.mem.eql(u8, "Recovering", again.status.?.text.slice()));
        try testing.expect(decode(again.save.?) != null);
    }
    try testing.expectEqual(std.math.maxInt(u16), state.attempt);
    try testing.expectEqualStrings("Sign-in expired · waiting 999h 59m", signInStatus(&state, now_ms).short.slice());
}

test "Esc ends the request from every active phase" {
    const setups = [_]Failure.Kind{ .dropped, .quota, .offline };
    for (setups) |kind| {
        var state: State = .{};
        _ = startNew(&state, 0, false);
        _ = fail(&state, kind, 1_000);
        const cancelled = step(&state, .user_cancel, 2_000);
        try testing.expectEqual(Finish.cancelled, cancelled.finish.?);
        try testing.expectEqual(Status.Kind.clear, cancelled.status.?.kind);
        try testing.expectEqual(Phase.idle, state.phase);
    }
    var sending: State = .{};
    _ = startNew(&sending, 0, false);
    try testing.expectEqual(Plan{ .finish = .cancelled }, step(&sending, .user_cancel, 1_000));
}

test "events that don't apply are ignored" {
    var idle: State = .{};
    for ([_]Event{ .responding, .succeeded, .tick, .user_continue, .model_picked, .user_cancel, .closing }) |event| {
        try testing.expectEqual(Plan{}, step(&idle, event, 1_000));
    }
    try testing.expectEqual(Plan{}, fail(&idle, .dropped, 1_000));

    var waiting: State = .{};
    _ = startNew(&waiting, 0, false);
    _ = fail(&waiting, .dropped, 1_000);
    try testing.expectEqual(Plan{}, step(&waiting, .responding, 1_100));
    try testing.expectEqual(Plan{}, step(&waiting, .succeeded, 1_200));
    try testing.expectEqual(Plan{}, fail(&waiting, .server, 1_300));
    try testing.expectEqual(Plan{}, step(&waiting, .user_continue, 1_400));
    try testing.expectEqual(Plan{}, step(&waiting, .model_picked, 1_500));
}

test "a closed window resumes without a question" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    _ = fail(&state, .dropped, 1_000);
    _ = tickUntilSend(&state, 1_000);
    for (0..3) |_| {
        const closing = step(&state, .closing, 5_000);
        const record = closing.save.?;
        state = .{};
        const resumed = step(&state, .{ .start = .{ .resume_from = record } }, 100);
        try testing.expect(resumed.send != null);
        try testing.expect(startsWith(resumed.status.?.text.slice(), "Resuming the interrupted request (try "));
    }
}

test "a request that continues a turn stopped for a restart shows nothing and keeps its attempt" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    // fx stops the turn at the save before this send, for its restart.
    const record = step(&state, .closing, 100).save.?;
    state = .{};
    const continued = step(&state, .{ .start = .{ .resume_from = record, .continues = true } }, 5_000);
    try testing.expect(continued.save != null);
    try testing.expect(continued.send != null);
    try testing.expect(continued.status == null);
    try testing.expectEqual(@as(u8, 1), state.attempt);

    // A paused retry's resend that a restart stopped keeps its attempt too.
    state = .{};
    _ = startNew(&state, 0, false);
    _ = fail(&state, .dropped, 1_000);
    _ = tickUntilSend(&state, 1_000);
    const attempt = state.attempt;
    const resend = step(&state, .closing, 5_000).save.?;
    state = .{};
    const again = step(&state, .{ .start = .{ .resume_from = resend, .continues = true } }, 9_000);
    try testing.expect(again.send != null);
    try testing.expect(again.status == null);
    try testing.expectEqual(attempt, state.attempt);
}

test "a crash counts one more death, a close or a yield none, and the count saturates" {
    try std.testing.expectEqual(@as(u8, 1), crashesAfter(0, .crash));
    try std.testing.expectEqual(@as(u8, 3), crashesAfter(2, .crash));
    try std.testing.expect(stopsTurn(crashesAfter(2, .crash)));
    try std.testing.expectEqual(@as(u8, 2), crashesAfter(2, .close));
    try std.testing.expectEqual(@as(u8, 2), crashesAfter(2, .yield));
    try std.testing.expectEqual(@as(u8, 255), crashesAfter(255, .crash));
}

test "three crashes end a request as a crash loop, with a record, without one, and when continued" {
    var record_state: State = .{};
    const record = startNew(&record_state, 0, false).save.?;
    const starts = [_]Start{
        .{ .resume_from = record, .crashes = 3 },
        .{ .resume_from = record, .crashes = 3, .continues = true },
        .{ .crashes = 3 },
    };
    for (starts) |start| {
        var state: State = .{};
        const plan = step(&state, .{ .start = start }, 50);
        try testing.expectEqual(Finish.crash_loop, plan.finish.?);
        try testing.expect(plan.send == null);
        try testing.expect(plan.save == null);
        try testing.expect(plan.status == null);
    }
}

test "two crashes resend at once with no question" {
    var state: State = .{};
    const record = startNew(&state, 0, false).save.?;
    state = .{};
    const plan = step(&state, .{ .start = .{ .resume_from = record, .crashes = 2 } }, 50);
    try testing.expectEqual(Send{}, plan.send.?);
    try testing.expectEqual(Status.Kind.retrying, plan.status.?.kind);
    try testing.expect(startsWith(plan.status.?.text.slice(), "Resuming the interrupted request (try "));
}

/// The record a request saved while it waited for a quota question, with its
/// need byte replaced, as an older fx wrote it.
fn recordWithNeedByte(need_byte: u8) Record {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    const record = fail(&state, .quota, 1_000).save.?;
    return resealed(record, 3, need_byte);
}

/// The record with one byte changed and its checksum made valid again.
fn resealed(record: Record, index: usize, byte: u8) Record {
    var out = record;
    out[index] = byte;
    std.mem.writeInt(u32, out[28..32], std.hash.Crc32.hash(out[0..28]), .little);
    return out;
}

test "a record waiting on the old crash question resends at once" {
    var state: State = .{};
    const plan = step(&state, .{ .start = .{ .resume_from = recordWithNeedByte(6) } }, 50);
    try testing.expectEqual(Send{}, plan.send.?);
    try testing.expect(startsWith(plan.status.?.text.slice(), "Resuming the interrupted request (try "));
}

test "a record waiting on the old day-old question resends at once" {
    var state: State = .{};
    const plan = step(&state, .{ .start = .{ .resume_from = recordWithNeedByte(7) } }, 50);
    try testing.expectEqual(Send{}, plan.send.?);
    try testing.expect(startsWith(plan.status.?.text.slice(), "Resuming the interrupted request (try "));
}

test "a record an older fx saved with byte 7 set resumes and sends" {
    var state: State = .{};
    const record = resealed(startNew(&state, 0, false).save.?, 7, 2);
    state = .{};
    const plan = step(&state, .{ .start = .{ .resume_from = record } }, 50);
    try testing.expectEqual(Send{}, plan.send.?);
}

test "a saved sign-in question is asked again on resume" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    const record = fail(&state, .sign_in, 1_000).save.?;
    state = .{};
    const asked = step(&state, .{ .start = .{ .resume_from = record } }, 2_000);
    try testing.expect(asked.send == null);
    try testing.expectEqual(Status.Need.sign_in, asked.status.?.need.?);
}

test "a continued request resends at once with two crashes counted" {
    var state: State = .{};
    const record = startNew(&state, 0, false).save.?;
    state = .{};
    const continued = step(&state, .{ .start = .{ .resume_from = record, .crashes = 2, .continues = true } }, 50);
    try testing.expect(continued.send != null);
    try testing.expect(continued.status == null);
}

test "a relaunch during a wait resends at once" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    // The longest wait there is, so the relaunch lands inside it.
    const record = step(&state, .{ .failed = .{ .kind = .rate_limited, .retry_after_ms = 30_000 } }, 1_000).save.?;
    state = .{};
    const resumed = step(&state, .{ .start = .{ .resume_from = record } }, 10);
    try testing.expect(resumed.save != null);
    try testing.expectEqual(Send{}, resumed.send.?);
}

test "two abrupt deaths with a send in flight both resend, since the host counts them" {
    var state: State = .{};
    var record = startNew(&state, 0, false).save.?;

    state = .{};
    const first = step(&state, .{ .start = .{ .resume_from = record, .crashes = 1 } }, 50);
    try testing.expect(first.send != null);
    record = first.save.?;

    state = .{};
    const second = step(&state, .{ .start = .{ .resume_from = record, .crashes = 2 } }, 50);
    try testing.expect(second.send != null);
}

test "a death while waiting counts toward the guard" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    const record = fail(&state, .dropped, 1_000).save.?;

    state = .{};
    const resumed = step(&state, .{ .start = .{ .resume_from = record, .crashes = 2 } }, 10);
    try testing.expect(resumed.send != null);

    state = .{};
    const stopped = step(&state, .{ .start = .{ .resume_from = record, .crashes = 3 } }, 10);
    try testing.expectEqual(Finish.crash_loop, stopped.finish.?);
}

test "a request waiting for the user resumes waiting" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    const record = blockTimes(&state, content_filter_resends + 1, 1_000).save.?;
    state = .{};
    const resumed = step(&state, .{ .start = .{ .resume_from = record } }, 10);
    try testing.expect(resumed.send == null);
    try testing.expectEqual(Status.Need.content_filter, resumed.status.?.need.?);
}

test "request time survives a relaunch" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    const record = fail(&state, .server, 70_000).save.?;
    state = .{};
    // A reboot starts the clock over; the record carries durations only.
    _ = step(&state, .{ .start = .{ .resume_from = record } }, 5);
    _ = fail(&state, .server, 5_005);
    try testing.expectEqual(@as(u64, 75_000), elapsedMs(&state, 5_005));
}

test "records round-trip and damaged records start fresh" {
    var state: State = .{};
    _ = startNew(&state, 123_456, true);
    _ = fail(&state, .server, 130_000);
    const record = encode(&state, 130_000);
    const restored = decode(record).?;
    try testing.expectEqual(state.phase, restored.phase);
    try testing.expectEqual(state.attempt, restored.attempt);
    try testing.expectEqual(state.cause, restored.cause);
    try testing.expectEqual(state.seed, restored.seed);
    try testing.expectEqual(@as(u32, 6_544), restored.carried_ms);

    for (0..record.len) |index| {
        var damaged = record;
        damaged[index] ^= 0x01;
        try testing.expect(decode(damaged) == null);
    }

    var fresh: State = .{};
    var damaged = record;
    damaged[5] ^= 0xff;
    const plan = step(&fresh, .{ .start = .{ .resume_from = damaged } }, 0);
    try testing.expectEqual(@as(u16, 1), fresh.attempt);
    try testing.expectEqual(Send{}, plan.send.?);
    try testing.expect(plan.status == null);
}

test "a record from an unknown version starts fresh" {
    var state: State = .{};
    var record = startNew(&state, 0, false).save.?;
    record[0] = record_version + 1;
    std.mem.writeInt(u32, record[28..32], std.hash.Crc32.hash(record[0..28]), .little);
    try testing.expect(decode(record) == null);
}

test "every status fits, and every short form fits 46 columns" {
    for (std.enums.values(Status.Need)) |need| {
        const status = needStatus(need);
        try testing.expect(status.text.len > 0);
        if (status.short.len == 0) {
            try testing.expect(columns(status.text.slice()) <= 46);
        } else {
            try testing.expect(columns(status.short.slice()) <= 46);
        }
    }
    var state: State = .{
        .phase = .waiting,
        .attempt = std.math.maxInt(u16),
        .cause = .server,
        .flags = .{ .no_fast = true },
        .carried_ms = std.math.maxInt(u32),
        .wait_until_ms = std.math.maxInt(u64),
    };
    try testing.expect(!std.mem.eql(u8, "Recovering", waitingStatus(&state, 0).text.slice()));
    try testing.expect(!std.mem.eql(u8, "Recovering", retryingStatus(&state, 0).text.slice()));
    state.retry_label = .after_sign_in;
    try testing.expect(!std.mem.eql(u8, "Recovering", retryingStatus(&state, 0).text.slice()));
    state.cause = .refused;
    try testing.expect(!std.mem.eql(u8, "Recovering", waitingStatus(&state, 0).text.slice()));
    state.retry_label = .after_failure;
    try testing.expect(!std.mem.eql(u8, "Recovering", retryingStatus(&state, 0).text.slice()));
    const longest_words: [max_cause_text_bytes]u8 = @splat('w');
    noteCause(&state, .dropped, &longest_words);
    try testing.expect(startsWith(waitingStatus(&state, 0).text.slice(), &longest_words));
    try testing.expect(startsWith(retryingStatus(&state, 0).text.slice(), &longest_words));
    for ([_]bool{ false, true }) |polling| {
        const longest: State = .{ .phase = .need_user, .need = .sign_in, .polling = polling, .wait_until_ms = std.math.maxInt(u64) };
        const status = signInStatus(&longest, std.math.maxInt(u64));
        try testing.expect(!std.mem.eql(u8, "Recovering", status.text.slice()));
        try testing.expect(columns(status.short.slice()) <= 46);
    }
}

test "durations read 12s, 1m 12s, and 1h 02m" {
    try testing.expectEqualStrings("0s", Clock.of(0).slice());
    try testing.expectEqualStrings("12s", Clock.of(12).slice());
    try testing.expectEqualStrings("1m 12s", Clock.of(72).slice());
    try testing.expectEqualStrings("3m 05s", Clock.of(185).slice());
    try testing.expectEqualStrings("1h 02m", Clock.of(3_720).slice());
}

test "the same events at the same times produce the same plans" {
    const events = [_]struct { event: Event, at_ms: u64 }{
        .{ .event = .{ .start = .{ .fast = true } }, .at_ms = 77_123 },
        .{ .event = .{ .failed = .{ .kind = .server } }, .at_ms = 78_000 },
        .{ .event = .tick, .at_ms = 79_000 },
        .{ .event = .tick, .at_ms = 80_000 },
        .{ .event = .{ .failed = .{ .kind = .server } }, .at_ms = 80_500 },
        .{ .event = .tick, .at_ms = 84_000 },
        .{ .event = .responding, .at_ms = 84_200 },
        .{ .event = .succeeded, .at_ms = 85_000 },
    };
    var first: State = .{};
    var second: State = .{};
    for (events) |entry| {
        const a = step(&first, entry.event, entry.at_ms);
        const b = step(&second, entry.event, entry.at_ms);
        try testing.expectEqualDeep(a, b);
    }
}

/// Blocks the request `blocks` times in a row from `now_ms`, 500 ms apart.
fn blockTimes(state: *State, blocks: usize, now_ms: u64) Plan {
    var plan: Plan = .{};
    for (0..blocks) |index| plan = fail(state, .content_filter, now_ms + 500 * index);
    return plan;
}

fn refuseUpdates(state: *State, now_ms: u64) Plan {
    return step(state, .{ .failed = .{ .kind = .rejected, .updates_refused = true } }, now_ms);
}

test "a refused effort update sends the request again at once without it" {
    var state: State = .{};
    _ = startNew(&state, 10_000, false);
    const plan = refuseUpdates(&state, 11_000);
    try testing.expect(plan.save != null);
    try testing.expectEqual(Send{ .no_effort_updates = true }, plan.send.?);
    try testing.expectEqualStrings("Retrying without the effort change", plan.status.?.text.slice());
    try testing.expectEqual(@as(u16, 2), state.attempt);
    // The first byte clears the status, as for any resend, and the answer
    // finishes the request.
    _ = step(&state, .responding, 11_500);
    try testing.expectEqual(Finish.succeeded, step(&state, .succeeded, 12_000).finish.?);
}

test "every later send of the request goes without its effort updates" {
    var state: State = .{};
    _ = startNew(&state, 10_000, false);
    _ = refuseUpdates(&state, 11_000);
    // The resend fails on the way, and the one after the wait still leaves
    // the updates out.
    try testing.expect(fail(&state, .server, 12_000).send == null);
    const retry = tickUntilSend(&state, 12_000);
    try testing.expect(retry.plan.send.?.no_effort_updates);
    // A rejected request that the user sends again leaves them out too.
    try testing.expect(fail(&state, .rejected, retry.at_ms + 100).send == null);
    try testing.expect(step(&state, .user_continue, retry.at_ms + 200).send.?.no_effort_updates);
}

test "a second refusal of effort updates needs the user, as any rejected request does" {
    var state: State = .{};
    _ = startNew(&state, 10_000, false);
    _ = refuseUpdates(&state, 11_000);
    const again = refuseUpdates(&state, 12_000);
    try testing.expect(again.send == null);
    try testing.expectEqual(Status.Kind.need_user, again.status.?.kind);
    try testing.expectEqual(@as(?Status.Need, .rejected), again.status.?.need);
}

test "a rejected request whose effort updates no one refused asks the user, and a relaunch sends them again" {
    var state: State = .{};
    _ = startNew(&state, 10_000, false);
    const rejected = fail(&state, .rejected, 11_000);
    try testing.expect(rejected.send == null);
    try testing.expectEqual(@as(?Status.Need, .rejected), rejected.status.?.need);

    // The flag is not saved: a new process builds the request again, with
    // its updates, and a refusal there drops them once more.
    var dropped: State = .{};
    _ = startNew(&dropped, 10_000, false);
    const record = refuseUpdates(&dropped, 11_000).save.?;
    var resumed: State = .{};
    const relaunch = step(&resumed, .{ .start = .{ .resume_from = record } }, 20_000);
    try testing.expect(!relaunch.send.?.no_effort_updates);
    try testing.expect(refuseUpdates(&resumed, 21_000).send.?.no_effort_updates);
}

test "a request fx could not send waits for the person, says why, and goes out on Enter" {
    var state: State = .{};
    _ = startNew(&state, 10_000, false);
    const asked = step(&state, .{ .failed = .{ .kind = .not_sent, .cause_text = "invalid gateway url" } }, 11_000);
    try testing.expect(asked.send == null);
    try testing.expect(asked.save != null);
    try testing.expect(asked.finish == null);
    try testing.expectEqual(Status.Kind.need_user, asked.status.?.kind);
    try testing.expectEqualStrings("Not sent: invalid gateway url · Enter to send again, ↑ to edit, Esc to stop", asked.status.?.text.slice());
    try testing.expectEqualStrings("Not sent · Enter to send again", asked.status.?.short.slice());
    try testing.expect(waitsForUser(&state));
    // Time alone never sends it: fx cannot tell when the cause is gone.
    try testing.expect(step(&state, .tick, 600_000).send == null);
    try testing.expect(step(&state, .user_continue, 600_100).send != null);
}

test "a request fx could not send names no cause it was not given" {
    var state: State = .{};
    _ = startNew(&state, 10_000, false);
    const asked = step(&state, .{ .failed = .{ .kind = .not_sent } }, 11_000);
    try testing.expectEqualStrings("Not sent: fx couldn't send your message · Enter to send again, ↑ to edit, Esc to stop", asked.status.?.text.slice());
}

test "a relaunch sends a request fx could not send once by itself, and asks again if it fails again" {
    var state: State = .{};
    _ = startNew(&state, 10_000, false);
    const record = step(&state, .{ .failed = .{ .kind = .not_sent, .cause_text = "invalid gateway url" } }, 11_000).save.?;
    // A quit closes it as SIGTERM does; the record waits for the next launch.
    const closed = step(&state, .closing, 12_000).save.?;
    for ([_]Record{ record, closed }) |saved| {
        var resumed: State = .{};
        const relaunch = step(&resumed, .{ .start = .{ .resume_from = saved } }, 20_000);
        try testing.expect(relaunch.send != null);
        try testing.expect(relaunch.save != null);
        try testing.expectEqualStrings("Resuming the interrupted request (try 2)", relaunch.status.?.text.slice());
        const again = step(&resumed, .{ .failed = .{ .kind = .not_sent, .cause_text = "invalid gateway url" } }, 21_000);
        try testing.expect(again.send == null);
        try testing.expectEqual(Status.Kind.need_user, again.status.?.kind);
    }
}

test "a question after a send fx could not make is asked again on relaunch, never sent by itself" {
    const later_failures = [_]Failure{
        .{ .kind = .rejected },
        .{ .kind = .quota },
        .{ .kind = .sign_in },
        .{ .kind = .daily_limit },
        .{ .kind = .too_long },
    };
    for (later_failures) |later| {
        var state: State = .{};
        _ = startNew(&state, 10_000, false);
        // A request too long asks only once it went out compacted.
        if (later.kind == .too_long) _ = step(&state, .{ .failed = .{ .kind = .too_long } }, 10_500);
        _ = step(&state, .{ .failed = .{ .kind = .not_sent, .cause_text = "invalid gateway url" } }, 11_000);
        try testing.expect(step(&state, .user_continue, 12_000).send != null);
        const asked = step(&state, .{ .failed = later }, 13_000);
        try testing.expect(asked.send == null);
        try testing.expect(waitsForUser(&state));
        for ([_]Record{ asked.save.?, step(&state, .closing, 14_000).save.? }) |saved| {
            var resumed: State = .{};
            const relaunch = step(&resumed, .{ .start = .{ .resume_from = saved } }, 20_000);
            testing.expect(relaunch.send == null) catch |err| {
                std.debug.print("a relaunch sent the request that waited on {s}\n", .{@tagName(later.kind)});
                return err;
            };
            try testing.expect(waitsForUser(&resumed));
        }
    }
}

test "a blocked reply is resent at once three times, then the request needs the user" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    var now_ms: u64 = 1_000;
    for (1..content_filter_resends + 1) |count| {
        const resend = fail(&state, .content_filter, now_ms);
        // At once, with its save, and no wait first.
        try testing.expect(resend.save != null);
        try testing.expectEqual(Send{}, resend.send.?);
        try testing.expectEqual(Phase.sending, state.phase);
        try testing.expectEqual(Status.Kind.retrying, resend.status.?.kind);
        var expected: [64]u8 = undefined;
        try testing.expectEqualStrings(
            try std.mem.print(&expected, "Blocked by the content filter · retrying ({d}/3)", .{count}),
            resend.status.?.text.slice(),
        );
        try testing.expect(columns(resend.status.?.text.slice()) <= 46);
        try testing.expectEqual(@as(u16, @intCast(count + 1)), state.attempt);
        now_ms += 500;
    }
    const asked = fail(&state, .content_filter, now_ms);
    try testing.expect(asked.send == null);
    try testing.expectEqual(Status.Kind.need_user, asked.status.?.kind);
    try testing.expectEqual(Status.Need.content_filter, asked.status.?.need.?);
    try testing.expectEqualStrings("Blocked by the content filter · press Esc and rephrase", asked.status.?.text.slice());
    try testing.expectEqual(Phase.need_user, state.phase);
    try testing.expectEqual(@as(u16, 4), state.attempt);
    // Nothing resends it after that but the user.
    try testing.expectEqual(Plan{}, step(&state, .tick, now_ms + 10_000_000));
}

test "after the user continues, the blocks after it get the resends again" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    _ = blockTimes(&state, content_filter_resends + 1, 1_000);
    try testing.expectEqual(Phase.need_user, state.phase);
    const resent = step(&state, .user_continue, 10_000);
    try testing.expectEqualStrings("Retrying (try 5)", resent.status.?.text.slice());
    // Enter starts the count over, so its blocks are resent at once again.
    var now_ms: u64 = 11_000;
    for (1..content_filter_resends + 1) |count| {
        const resend = fail(&state, .content_filter, now_ms);
        try testing.expect(resend.send != null);
        try testing.expectEqual(@as(u8, @intCast(count)), state.streak);
        now_ms += 500;
    }
    // The block after those asks again.
    const asked = fail(&state, .content_filter, now_ms);
    try testing.expect(asked.send == null);
    try testing.expectEqual(Status.Need.content_filter, asked.status.?.need.?);
    // An answer to the user's next resend finishes the request.
    _ = step(&state, .user_continue, now_ms + 1_000);
    try testing.expectEqual(Finish.succeeded, step(&state, .succeeded, now_ms + 2_000).finish.?);
}

test "a request that gets an answer after two blocks finishes" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    const second = blockTimes(&state, 2, 1_000);
    try testing.expectEqualStrings("Blocked by the content filter · retrying (2/3)", second.status.?.text.slice());
    try testing.expectEqual(Status.Kind.clear, step(&state, .responding, 2_500).status.?.kind);
    const done = step(&state, .succeeded, 3_000);
    try testing.expectEqual(Finish.succeeded, done.finish.?);
    try testing.expectEqual(Phase.idle, state.phase);
    // The next request starts with every resend again.
    _ = startNew(&state, 4_000, false);
    try testing.expect(fail(&state, .content_filter, 5_000).send != null);
    try testing.expectEqual(@as(u8, 1), state.streak);
}

test "another failure between blocks starts the content-filter count over, and offline does not" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    _ = blockTimes(&state, 2, 1_000);
    // A dropped connection follows its own rule: a wait, then a resend.
    const dropped = fail(&state, .dropped, 3_000);
    try testing.expect(dropped.send == null);
    try testing.expectEqual(Status.Kind.waiting, dropped.status.?.kind);
    var now_ms = tickUntilSend(&state, 3_000).at_ms;
    // It used none of the three resends, and gave back the two spent.
    for (1..content_filter_resends + 1) |count| {
        const resend = fail(&state, .content_filter, now_ms);
        try testing.expect(resend.send != null);
        try testing.expectEqual(@as(u8, @intCast(count)), state.streak);
        now_ms += 100;
    }
    // Offline counts toward no streak, so the count goes on past it.
    _ = fail(&state, .offline, now_ms);
    now_ms = tickUntilSend(&state, now_ms).at_ms;
    try testing.expectEqual(@as(u8, content_filter_resends), state.streak);
    try testing.expect(fail(&state, .content_filter, now_ms).send == null);
    try testing.expectEqual(Status.Need.content_filter, state.need.?);
}

test "a resumed request keeps its run of blocks" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    const record = fail(&state, .content_filter, 1_000).save.?;
    // The record keeps its 32 bytes and its layout.
    try testing.expectEqual(@as(usize, 32), record.len);
    try testing.expect(decode(record) != null);
    var resumed: State = .{};
    try testing.expect(step(&resumed, .{ .start = .{ .resume_from = record } }, 10).send != null);
    // The saved streak carries over: this is the second block in a row.
    const resend = fail(&resumed, .content_filter, 20);
    try testing.expectEqualStrings("Blocked by the content filter · retrying (2/3)", resend.status.?.text.slice());
}

test "refusal fallback counts one resend, cascades up to three, and respects stop and resume" {
    for (opus_chain, 0..) |entry, i| try testing.expectEqual(@as(?u2, @intCast(i)), opusChainIndex(entry.id));
    try testing.expectEqual(@as(?u2, null), opusChainIndex("anthropic/claude-sonnet-4"));
    try testing.expectEqual(@as(?u2, null), opusChainIndex("google/gemini-4-neon"));
    var nbuf: [64]u8 = undefined;
    try testing.expectEqual(@as(?[]const u8, null), refusalFallbackNotice(&nbuf, .{}));
    try testing.expectEqual(@as(?[]const u8, null), refusalFallbackNotice(&nbuf, .{ .from = 0, .to = 3, .active = false }));
    try testing.expectEqualStrings("Opus 5.6 refused this. fx uses Opus 5.5 for this turn.", refusalFallbackNotice(&nbuf, .{ .from = 0, .to = 1, .active = true }).?);
    try testing.expectEqualStrings("Opus 5.6 refused this. fx uses Opus 4.8 for this turn.", refusalFallbackNotice(&nbuf, .{ .from = 0, .to = 3, .active = true }).?);
    try testing.expectEqualStrings("Opus 5.5 refused this. fx uses Opus 5 for this turn.", refusalFallbackNotice(&nbuf, .{ .from = 1, .to = 2, .active = true }).?);
    try testing.expectEqualStrings("Opus 5 refused this. fx uses Opus 4.8 for this turn.", refusalFallbackNotice(&nbuf, .{ .from = 2, .to = 3, .active = true }).?);
    for ([_][]const u8{
        "Opus 5.6 refused · trying Opus 5.5",
        "Opus 5.5 refused · trying Opus 5",
        "Opus 5 refused · trying Opus 4.8",
        "Opus 5.6 refused · trying Opus 5",
    }) |live| try testing.expect(isRefusalFallbackStatus(live));
    for ([_][]const u8{
        "",
        "Blocked by the content filter · retrying (1/1)",
        "Opus 5.6 refused this. fx uses Opus 4.8 for this turn.",
        "Claude refused · trying Opus 5.5",
    }) |other| try testing.expect(!isRefusalFallbackStatus(other));
    const cases = [_]struct { seq: []const Failure.Refusal, sends: usize, sw: u8 }{
        .{ .seq = &.{ .fallback, .fallback, .fallback, .fallback, .fallback }, .sends = 5, .sw = 3 },
        .{ .seq = &.{ .retry_only, .retry_only }, .sends = 2, .sw = 0 },
        .{ .seq = &.{.stop}, .sends = 1, .sw = 0 },
        .{ .seq = &.{ .retry_only, .stop }, .sends = 2, .sw = 0 },
        .{ .seq = &.{ .fallback, .fallback, .stop }, .sends = 3, .sw = 1 },
        .{ .seq = &.{ .fallback, .fallback, .fallback, .stop }, .sends = 4, .sw = 2 },
        .{ .seq = &.{ .none, .none, .none, .none }, .sends = 4, .sw = 0 },
    };
    for (cases) |c| {
        var s: State = .{};
        try testing.expectEqual(@as(u2, 0), step(&s, .{ .start = .{} }, 0).send.?.fallback_switches);
        var sends: usize = 1;
        var sw: u8 = 0;
        for (c.seq, 0..) |ref, i| {
            try testing.expectEqual(sw < max_refusal_fallbacks and (sw > 0 or i >= 1), needsRefusalFallback(&s));
            const from: u2 = @intCast(@min(sw, 3));
            const to: u2 = @intCast(@min(sw + 1, 3));
            const p = step(&s, .{ .failed = .{ .kind = .content_filter, .refusal = ref, .refusal_from = from, .refusal_to = to } }, (i + 1) * 500);
            if (p.send) |send| {
                try testing.expect(p.save != null and decode(p.save.?) != null);
                sends += 1;
                sw = send.fallback_switches;
                if (ref == .fallback) {
                    const want = switch (i) {
                        0 => "Blocked by the content filter · retrying (1/1)",
                        1 => "Opus 5.6 refused · trying Opus 5.5",
                        2 => "Opus 5.5 refused · trying Opus 5",
                        else => "Opus 5 refused · trying Opus 4.8",
                    };
                    try testing.expectEqualStrings(want, p.status.?.text.slice());
                }
            } else try testing.expectEqual(Status.Need.content_filter, p.status.?.need.?);
        }
        try testing.expect(sends == c.sends and sw == c.sw and s.phase == .need_user);
    }
    // Skip unavailable (0 -> 3), start at later chain positions (5.5 / 5 / 4.8), and 500 mid-cascade.
    var skip_s: State = .{};
    _ = step(&skip_s, .{ .start = .{} }, 0);
    _ = step(&skip_s, .{ .failed = .{ .kind = .content_filter, .refusal = .retry_only, .refusal_from = 0, .refusal_to = 0 } }, 100);
    const jumped = step(&skip_s, .{ .failed = .{ .kind = .content_filter, .refusal = .fallback, .refusal_from = 0, .refusal_to = 3 } }, 200);
    try testing.expectEqual(@as(u2, 1), jumped.send.?.fallback_switches);
    try testing.expectEqualStrings("Opus 5.6 refused · trying Opus 4.8", jumped.status.?.text.slice());
    try testing.expect(step(&skip_s, .{ .failed = .{ .kind = .content_filter, .refusal = .retry_only, .refusal_from = 3, .refusal_to = 3 } }, 300).send == null);
    for ([_]struct { start: u2, hops: u8 }{ .{ .start = 1, .hops = 2 }, .{ .start = 2, .hops = 1 }, .{ .start = 3, .hops = 0 } }) |st_case| {
        var cs: State = .{};
        _ = step(&cs, .{ .start = .{} }, 0);
        try testing.expect(step(&cs, .{ .failed = .{ .kind = .content_filter, .refusal = .retry_only, .refusal_from = st_case.start, .refusal_to = st_case.start } }, 10).send != null);
        var pos: u2 = st_case.start;
        for (0..st_case.hops) |h| {
            const p = step(&cs, .{ .failed = .{ .kind = .content_filter, .refusal = .fallback, .refusal_from = pos, .refusal_to = pos + 1 } }, 20 + h * 10);
            try testing.expectEqual(@as(u2, @intCast(h + 1)), p.send.?.fallback_switches);
            pos += 1;
        }
        try testing.expectEqual(Status.Need.content_filter, step(&cs, .{ .failed = .{ .kind = .content_filter, .refusal = .retry_only, .refusal_from = pos, .refusal_to = pos } }, 90).status.?.need.?);
    }
    var mid_s: State = .{};
    _ = step(&mid_s, .{ .start = .{} }, 0);
    _ = step(&mid_s, .{ .failed = .{ .kind = .content_filter, .refusal = .retry_only } }, 10);
    _ = step(&mid_s, .{ .failed = .{ .kind = .content_filter, .refusal = .fallback, .refusal_from = 0, .refusal_to = 1 } }, 20);
    _ = fail(&mid_s, .server, 30);
    const after_500 = tickUntilSend(&mid_s, 30);
    try testing.expectEqual(@as(u2, 1), after_500.plan.send.?.fallback_switches);
    try testing.expect(needsRefusalFallback(&mid_s));
    try testing.expectEqual(@as(u2, 2), step(&mid_s, .{ .failed = .{ .kind = .content_filter, .refusal = .fallback, .refusal_from = 1, .refusal_to = 2 } }, after_500.at_ms + 10).send.?.fallback_switches);
    try testing.expectEqual(Status.Need.content_filter, step(&mid_s, .{ .failed = .{ .kind = .content_filter, .refusal = .retry_only, .refusal_from = 2, .refusal_to = 2 } }, after_500.at_ms + 20).status.?.need.?);
    var s: State = .{};
    _ = step(&s, .{ .start = .{} }, 0);
    _ = step(&s, .{ .failed = .{ .kind = .content_filter, .refusal = .retry_only } }, 100);
    _ = fail(&s, .offline, 200);
    var t = tickUntilSend(&s, 200).at_ms;
    try testing.expect(needsRefusalFallback(&s));
    _ = fail(&s, .server, t + 20);
    t = tickUntilSend(&s, t + 20).at_ms;
    try testing.expect(!needsRefusalFallback(&s));
    try testing.expectEqual(@as(u2, 3), step(&s, .{ .start = .{ .fallback_switches = 9 } }, t + 25).send.?.fallback_switches);
    try testing.expectEqual(@as(u2, 3), step(&s, .{ .start = .{ .fallback_switches = 3 } }, t + 30).send.?.fallback_switches);
    try testing.expectEqual(Status.Need.content_filter, step(&s, .{ .failed = .{ .kind = .content_filter, .refusal = .fallback } }, t + 40).status.?.need.?);
    try testing.expectEqual(@as(u2, 3), step(&s, .user_continue, t + 50).send.?.fallback_switches);
    _ = step(&s, .{ .failed = .{ .kind = .content_filter, .refusal = .stop } }, t + 60);
    try testing.expectEqual(@as(u2, 0), step(&s, .model_picked, t + 70).send.?.fallback_switches);
    const rec = step(&s, .{ .failed = .{ .kind = .content_filter, .refusal = .retry_only } }, t + 80).save.?;
    var r: State = .{};
    try testing.expect(rec.len == 32 and step(&r, .{ .start = .{ .resume_from = rec, .fallback_switches = 2 } }, 10).send.?.fallback_switches == 0);
    // Polled model pick + transient failure clears fallback_switches, and `.none` after fallback omits fallback status.
    var pstate: State = .{};
    _ = step(&pstate, .{ .start = .{ .fallback_switches = 2 } }, 0);
    _ = fail(&pstate, .sign_in, 1_000);
    try testing.expectEqual(@as(u2, 2), step(&pstate, .tick, 1_000 + sign_in_poll_ms).send.?.fallback_switches);
    _ = step(&pstate, .model_picked, 1_500 + sign_in_poll_ms);
    _ = fail(&pstate, .server, 2_000 + sign_in_poll_ms);
    try testing.expectEqual(@as(u2, 0), tickUntilSend(&pstate, 2_000 + sign_in_poll_ms).plan.send.?.fallback_switches);
    var nstate: State = .{};
    _ = step(&nstate, .{ .start = .{ .fallback_switches = 1 } }, 0);
    for ([_][]const u8{
        "Blocked by the content filter · retrying (1/3)",
        "Blocked by the content filter · retrying (2/3)",
        "Blocked by the content filter · retrying (3/3)",
    }, 0..) |want, i| {
        const np = step(&nstate, .{ .failed = .{ .kind = .content_filter, .refusal = .none } }, 100 + i * 10);
        try testing.expectEqual(@as(u2, 1), np.send.?.fallback_switches);
        try testing.expectEqualStrings(want, np.status.?.text.slice());
        try testing.expect(!isRefusalFallbackStatus(np.status.?.text.slice()));
    }
    try testing.expect(step(&nstate, .{ .failed = .{ .kind = .content_filter, .refusal = .none } }, 200).send == null);
}

// Simulation: random hosts that follow fx's side of the contract, with
// junk events mixed in, checked against the rules after every step.

const SimHost = struct {
    state: State = .{},
    now_ms: u64,
    fast: bool,
    saved: ?Record = null,
    outstanding: bool = false,
    flowing: bool = false,
    status: Status.Kind = .clear,
    need: ?Status.Need = null,
    finished: bool = false,
    /// Abrupt deaths of this turn so far, at any point in it. A close does
    /// not count; the host passes the count in every start.
    crashes: u8 = 0,
    /// When the latest transient failure happened; a retry must wait after it.
    transient_failure_ms: ?u64 = null,
    /// When the latest wait for a sign-in began; its own resend waits
    /// `sign_in_poll_ms` after it.
    sign_in_wait_ms: ?u64 = null,

    fn deliver(host: *SimHost, event: Event) !void {
        const was_outstanding = host.outstanding;
        const was_flowing = host.flowing;
        const was_sign_in_wait = !was_outstanding and host.status == .need_user and host.need == .sign_in;
        // A sign-in wait's own resend keeps the sign-in status until its
        // answer flows.
        const was_sign_in_resend = was_outstanding and !was_flowing and host.status == .need_user and host.need == .sign_in;
        const plan = step(&host.state, event, host.now_ms);
        const consumes_send = switch (event) {
            .succeeded, .failed => true,
            else => false,
        };
        const open = was_outstanding and !consumes_send;

        if (plan.save) |record| try testing.expect(decode(record) != null);
        if (plan.send != null) {
            // Every send goes out with a save, and never on top of another.
            try testing.expect(plan.save != null);
            try testing.expect(!open);
        }
        if (plan.finish) |finish| switch (finish) {
            .succeeded => try testing.expect(event == .succeeded and was_outstanding),
            .cancelled => try testing.expect(event == .user_cancel),
            .crash_loop => try testing.expect(event == .start),
            .failed => try testing.expect(event == .failed and was_outstanding),
        };
        if (!was_outstanding) switch (event) {
            .responding, .succeeded, .failed => try testing.expectEqual(Plan{}, plan),
            else => {},
        };
        if (event == .failed and was_outstanding) {
            switch (event.failed.kind) {
                .offline, .dropped, .unreadable, .server, .rate_limited, .refused => {
                    // Never a send at once: the turn loop takes a transient
                    // failure's send from the wait. A sign-in wait's own
                    // resend waits for the sign-in again, unless the user
                    // signed in while it was on the wire.
                    try testing.expect(plan.send == null);
                    if (was_sign_in_resend and plan.status.?.kind == .need_user) {
                        try testing.expectEqual(Status.Need.sign_in, plan.status.?.need.?);
                    } else {
                        try testing.expectEqual(Status.Kind.waiting, plan.status.?.kind);
                        host.transient_failure_ms = host.now_ms;
                    }
                },
                // A block resends at once, a bounded number of times in a
                // row, and then asks.
                .content_filter => {
                    try testing.expectEqual(@as(?Failure.Kind, .content_filter), host.state.streak_kind);
                    if (host.state.streak <= content_filter_resends) {
                        try testing.expect(plan.send != null);
                        try testing.expectEqual(Status.Kind.retrying, plan.status.?.kind);
                    } else {
                        try testing.expect(plan.send == null);
                        try testing.expectEqual(Status.Need.content_filter, plan.status.?.need.?);
                    }
                },
                // fx cannot tell when its own cause is gone, so it asks.
                .not_sent => {
                    try testing.expect(plan.send == null);
                    try testing.expectEqual(Status.Kind.need_user, plan.status.?.kind);
                },
                .too_long, .rejected, .sign_in, .quota, .daily_limit => {},
            }
        }
        if (plan.send != null and event == .tick) {
            if (was_sign_in_wait) {
                // A wait for a sign-in resends only at its end, and keeps
                // the sign-in status for that resend.
                const asked_at = host.sign_in_wait_ms orelse return error.TestUnexpectedResult;
                try testing.expect(host.now_ms - asked_at >= sign_in_poll_ms);
                try testing.expectEqual(Status.Need.sign_in, plan.status.?.need.?);
            } else {
                const failed_at = host.transient_failure_ms orelse return error.TestUnexpectedResult;
                try testing.expect(host.now_ms - failed_at >= 800);
            }
        }
        if (event == .sign_in_closed) {
            try testing.expectEqual(was_sign_in_wait, plan.send != null);
            if (plan.send != null) try testing.expectEqual(Status.Need.sign_in, plan.status.?.need.?);
        }
        if (plan.status) |status| {
            switch (status.kind) {
                .clear => {},
                .waiting, .retrying, .need_user => try testing.expect(status.text.len > 0),
            }
            try testing.expectEqual(status.kind == .need_user, status.need != null);
            try testing.expect(columns(status.short.slice()) <= 46);
            try testing.expect(std.mem.find(u8, status.text.slice(), "Failed") == null);
            try testing.expect(std.mem.findScalar(u8, status.text.slice(), '_') == null);
        }

        if (consumes_send) host.outstanding = false;
        if (event == .responding and was_outstanding) host.flowing = true;
        if (plan.save) |record| host.saved = record;
        if (plan.send != null) {
            host.outstanding = true;
            host.flowing = false;
            host.transient_failure_ms = null;
        }
        if (plan.status) |status| {
            host.status = status.kind;
            host.need = status.need;
            if (plan.send == null and status.need == .sign_in and !was_sign_in_wait) host.sign_in_wait_ms = host.now_ms;
        }
        if (plan.finish != null) {
            host.finished = true;
            host.saved = null;
            host.outstanding = false;
        }
        if (event == .responding and was_outstanding and !was_flowing) {
            try testing.expectEqual(Status.Kind.clear, host.status);
        }
        // A tick never clears a resend's retry status while it is silent
        // (`tests/tla/recovery/Recovery.tla` RetryStaysUntilAnswer).
        if (event == .tick and was_outstanding and !was_flowing) {
            if (plan.status) |status| try testing.expect(status.kind != .clear);
        }
    }

    fn userContinue(host: *SimHost) !void {
        if (host.status == .need_user and host.need == .daily_limit) {
            try host.deliver(.user_cancel);
            return;
        }
        try host.deliver(.user_continue);
    }

    /// The process dies, gracefully or not, and fx starts again.
    fn relaunch(host: *SimHost, graceful: bool) !void {
        if (graceful) {
            try host.deliver(.closing);
        } else {
            host.crashes +|= 1;
        }
        host.state = .{};
        host.outstanding = false;
        host.flowing = false;
        host.status = .clear;
        host.need = null;
        host.transient_failure_ms = null;
        host.sign_in_wait_ms = null;
        host.now_ms += 5_000;
        const record = host.saved orelse return;
        const resumes_send = if (decode(record)) |saved| saved.phase == .sending else false;
        try host.deliver(.{ .start = .{ .resume_from = record, .fast = host.fast, .crashes = host.crashes } });
        try testing.expectEqual(stopsTurn(host.crashes), host.finished);
        // A resume from a send in flight resends; it never asks the user.
        if (resumes_send and !host.finished) try testing.expect(host.status != .need_user);
    }
};

fn randomFailure(random: std.Random) Failure {
    const kinds = [_]Failure.Kind{
        .dropped,      .dropped,  .server,   .server,  .offline, .offline,     .unreadable,
        .rate_limited, .too_long, .rejected, .sign_in, .quota,   .daily_limit, .content_filter,
        .refused,      .sign_in,  .not_sent,
    };
    const kind = kinds[random.uintLessThan(usize, kinds.len)];
    const hint: ?u32 = if (kind == .rate_limited and random.boolean())
        random.intRangeAtMost(u32, 0, 20_000)
    else
        null;
    return .{ .kind = kind, .retry_after_ms = hint };
}

fn simulate(seed: u64) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    var host: SimHost = .{
        .now_ms = random.intRangeAtMost(u64, 0, 1 << 40),
        .fast = random.boolean(),
    };
    try host.deliver(.{ .start = .{ .fast = host.fast } });

    // Chaos: faults, deaths, junk, sleeps, and the user.
    var events: usize = 0;
    while (events < 48 and !host.finished) : (events += 1) {
        const roll = random.uintLessThan(u8, 100);
        switch (roll) {
            0...14 => try host.deliver(.responding),
            15...34 => try host.deliver(.{ .failed = randomFailure(random) }),
            35...38 => try host.deliver(.succeeded),
            39...68 => {
                host.now_ms += 1_000;
                try host.deliver(.tick);
            },
            69...72 => try host.userContinue(),
            73 => try host.deliver(.sign_in_closed),
            74...75 => try host.deliver(.user_cancel),
            76...83 => try host.relaunch(false),
            84...90 => try host.relaunch(true),
            else => {
                // The machine slept.
                host.now_ms += random.intRangeAtMost(u64, 1_000, 30 * 60 * 1_000);
                try host.deliver(.tick);
            },
        }
    }

    // Heal: the world works and the user does what is asked. Every request
    // must finish, and no wait may outlast its cap.
    var steps: usize = 0;
    var ticks_waiting: usize = 0;
    while (!host.finished) : (steps += 1) {
        try testing.expect(steps < 400);
        // A resend while waiting for a sign-in shows need_user too, so the
        // send on the wire is answered first.
        if (host.outstanding) {
            if (!host.flowing) try host.deliver(.responding);
            try host.deliver(.succeeded);
        } else if (host.status == .need_user) {
            try host.userContinue();
        } else {
            host.now_ms += 1_000;
            ticks_waiting += 1;
            try host.deliver(.tick);
            if (host.outstanding) ticks_waiting = 0;
            try testing.expect(ticks_waiting <= 31);
        }
    }
}

test "simulation: the rules hold across random hosts and faults" {
    var seed: u64 = 0;
    while (seed < 10_000) : (seed += 1) {
        simulate(seed) catch |err| {
            std.debug.print("recovery simulation failed with seed {d}\n", .{seed});
            return err;
        };
    }
}

test "simulation: refusal fallback invariants hold across seeded sequences" {
    const refs = [_]Failure.Refusal{ .none, .stop, .retry_only, .fallback };
    const trans = [_]Failure.Kind{ .server, .offline, .dropped };
    for (0..2_000) |run| {
        const seed: u64 = 0x5f42c1a9 +% run;
        errdefer std.debug.print("refusal fallback simulation failed seed={d}\n", .{seed});
        var prng = std.Random.DefaultPrng.init(seed);
        const rng = prng.random();
        var s: State = .{};
        var now: u64 = 1_000;
        var sw: u8 = if (run % 2 == 0) 0 else rng.uintLessThan(u8, 4);
        var saved = step(&s, .{ .start = .{ .fallback_switches = sw } }, now).save.?;
        var none_run: usize = 0;
        var ref_run: usize = 0;
        for (0..40) |_| {
            const was_send = s.phase == .sending;
            const was_need = s.phase == .need_user;
            const was_polled_pick = s.polling and s.pending_answer == .model_picked;
            const roll = rng.uintLessThan(u8, 14);
            now += if (was_need and s.need == .sign_in and roll == 9) sign_in_poll_ms else 1_000;
            const ev: Event = switch (roll) {
                0...4 => .{ .failed = .{ .kind = .content_filter, .refusal = refs[rng.uintLessThan(usize, 4)], .refusal_from = rng.int(u2), .refusal_to = rng.int(u2) } },
                5...6 => .{ .failed = .{ .kind = trans[rng.uintLessThan(usize, 3)] } },
                7 => .{ .failed = .{ .kind = .sign_in } },
                8 => .sign_in_closed,
                9 => .tick,
                10 => .user_continue,
                11 => .model_picked,
                12 => .user_cancel,
                else => .closing,
            };
            var p = step(&s, ev, now);
            if (p.save) |rec| {
                try testing.expect(rec.len == 32 and decode(rec) != null);
                saved = rec;
            }
            if (ev == .closing) {
                s = .{};
                sw = 0;
                now += 5_000;
                p = step(&s, .{ .start = .{ .resume_from = saved, .fallback_switches = rng.uintLessThan(u8, 6) } }, now);
                if (p.save) |rec| {
                    try testing.expect(rec.len == 32 and decode(rec) != null);
                    saved = rec;
                }
            }
            if (p.status) |st| try testing.expect(columns(st.short.slice()) <= 46 and std.mem.findScalar(u8, st.text.slice(), '_') == null);
            if (ev == .failed and was_send and ev.failed.kind == .content_filter and !was_polled_pick) {
                const r = ev.failed.refusal;
                if (r == .none) if (p.status) |st| try testing.expect(!isRefusalFallbackStatus(st.text.slice()));
                if (r == .stop or (r != .none and sw >= 3)) try testing.expect(p.send == null);
                if (r != .none and sw > 0) {
                    if (p.send) |send| try testing.expectEqual(sw + 1, send.fallback_switches);
                }
                if (r == .none) {
                    none_run += 1;
                    ref_run = 0;
                } else {
                    none_run = 0;
                    ref_run += 1;
                    if (sw == 0 and ref_run > 1) {
                        if (r != .fallback) try testing.expect(p.send == null) else try testing.expectEqual(@as(u2, 1), p.send.?.fallback_switches);
                    }
                }
                if (none_run > content_filter_resends) try testing.expect(p.send == null);
            } else if (ev == .failed and was_send and ev.failed.kind != .offline) {
                none_run = 0;
                ref_run = 0;
            }
            if ((ev == .model_picked and was_need) or (ev == .failed and was_send and was_polled_pick)) {
                sw = 0;
                none_run = 0;
                ref_run = 0;
            } else if (ev == .user_continue and was_need) {
                none_run = 0;
                ref_run = 0;
            }
            if (p.send) |send| {
                try testing.expect(p.save != null and send.fallback_switches >= sw);
                if (send.fallback_switches > sw) {
                    try testing.expect(ev == .failed and ev.failed.kind == .content_filter and ev.failed.refusal == .fallback);
                    try testing.expectEqual(sw + 1, send.fallback_switches);
                }
                sw = send.fallback_switches;
                try testing.expect(sw <= 3);
            }
            if (p.finish != null) break;
        }
    }
}

test "with a retry budget, transient failures end once the budget passes and keep the cause" {
    const causes = [_]Failure.Kind{ .offline, .dropped, .server, .rate_limited, .unreadable };
    for (causes) |kind| {
        var state: State = .{};
        const started = step(&state, .{ .start = .{ .retry_budget_ms = 1_500 } }, 10_000);
        try testing.expect(started.send != null);

        // First failure at 10_000: waits <= 1_000 ms, within the 1_500 ms budget.
        const first = step(&state, .{ .failed = .{ .kind = kind } }, 10_000);
        try testing.expect(first.finish == null);
        try testing.expectEqual(Phase.waiting, state.phase);
        try testing.expectEqual(@as(?Failure.Kind, kind), state.cause);

        const resend = tickUntilSend(&state, 10_000);
        try testing.expect(resend.plan.send != null);

        // Second failure at 11_000: elapsed 1_000 + next delay > 1_500, so it ends.
        const second = step(&state, .{ .failed = .{ .kind = kind } }, resend.at_ms);
        try testing.expectEqual(@as(?Finish, .failed), second.finish);
        try testing.expectEqual(Status.Kind.clear, second.status.?.kind);
        try testing.expectEqual(Phase.idle, state.phase);
    }

    // A Retry-After longer than the remaining budget ends at once with rate_limited.
    var rate_state: State = .{};
    _ = step(&rate_state, .{ .start = .{ .retry_budget_ms = 300_000 } }, 20_000);
    const over_budget = step(&rate_state, .{ .failed = .{ .kind = .rate_limited, .retry_after_ms = 300_001 } }, 20_000);
    try testing.expectEqual(@as(?Finish, .failed), over_budget.finish);
    try testing.expect(over_budget.status == null);
    try testing.expectEqual(Phase.idle, rate_state.phase);

    // A success resets the failure clock for the next request.
    var next_state: State = .{};
    _ = step(&next_state, .{ .start = .{ .retry_budget_ms = 1_500 } }, 30_000);
    _ = step(&next_state, .{ .failed = .{ .kind = .server } }, 30_000);
    const ok = tickUntilSend(&next_state, 30_000);
    try testing.expectEqual(@as(?Finish, .succeeded), step(&next_state, .succeeded, ok.at_ms).finish);
    _ = step(&next_state, .{ .start = .{ .retry_budget_ms = 1_500 } }, 100_000);
    const fresh_wait = step(&next_state, .{ .failed = .{ .kind = .server } }, 100_000);
    try testing.expect(fresh_wait.finish == null);
    try testing.expectEqual(Phase.waiting, next_state.phase);
}

test "a failure that names its own waits waits exactly those, then ends the request" {
    const waits = [_]u32{ 2_000, 4_000 };
    var state: State = .{};
    _ = step(&state, .{ .start = .{} }, 10_000);

    // The Retry-After hint and the jitter never change the provider's waits.
    const first = step(&state, .{ .failed = .{ .kind = .server, .retry_after_ms = 30_000, .resend_waits_ms = &waits } }, 10_000);
    try testing.expect(first.finish == null);
    try testing.expectEqual(@as(u64, 12_000), state.wait_until_ms);
    try testing.expect(step(&state, .tick, 11_999).send == null);
    try testing.expectEqual(Send{}, step(&state, .tick, 12_000).send.?);

    const second = step(&state, .{ .failed = .{ .kind = .server, .resend_waits_ms = &waits } }, 12_500);
    try testing.expect(second.finish == null);
    try testing.expectEqual(@as(u64, 16_500), state.wait_until_ms);
    try testing.expectEqual(Send{}, step(&state, .tick, 16_500).send.?);

    // A third failure has no wait left: the request ends on its error, on a
    // host that can ask the user too.
    const third = step(&state, .{ .failed = .{ .kind = .server, .resend_waits_ms = &waits } }, 17_000);
    try testing.expectEqual(@as(?Finish, .failed), third.finish);
    try testing.expectEqual(Status.Kind.clear, third.status.?.kind);
    try testing.expectEqual(Phase.idle, state.phase);
    try testing.expect(nextAutomaticTry(&state) == null);
}

test "a new request gets the provider's waits again, and failures without them keep the backoff" {
    const waits = [_]u32{ 2_000, 4_000 };
    var state: State = .{};
    _ = step(&state, .{ .start = .{} }, 0);
    _ = step(&state, .{ .failed = .{ .kind = .server, .resend_waits_ms = &waits } }, 0);
    var resend = tickUntilSend(&state, 0);
    _ = step(&state, .{ .failed = .{ .kind = .server, .resend_waits_ms = &waits } }, resend.at_ms);
    resend = tickUntilSend(&state, resend.at_ms);
    try testing.expectEqual(@as(?Finish, .succeeded), step(&state, .succeeded, resend.at_ms).finish);

    _ = step(&state, .{ .start = .{} }, 100_000);
    const fresh = step(&state, .{ .failed = .{ .kind = .server, .resend_waits_ms = &waits } }, 100_000);
    try testing.expect(fresh.finish == null);
    try testing.expectEqual(@as(u64, 102_000), state.wait_until_ms);

    // A plain 5xx in the same request waits on the module's backoff and never
    // spends the provider's waits.
    resend = tickUntilSend(&state, 100_000);
    for (0..10) |_| {
        const plain = step(&state, .{ .failed = .{ .kind = .server } }, resend.at_ms);
        try testing.expect(plain.finish == null);
        resend = tickUntilSend(&state, resend.at_ms);
    }
    const scheduled = step(&state, .{ .failed = .{ .kind = .server, .resend_waits_ms = &waits } }, resend.at_ms);
    try testing.expect(scheduled.finish == null);
    try testing.expectEqual(resend.at_ms + 4_000, state.wait_until_ms);
}

test "retryBudgetFromValue takes whole milliseconds in range" {
    try testing.expectEqual(default_retry_budget_ms, retryBudgetFromValue(null));
    try testing.expectEqual(default_retry_budget_ms, retryBudgetFromValue(""));
    try testing.expectEqual(default_retry_budget_ms, retryBudgetFromValue("fast"));
    try testing.expectEqual(default_retry_budget_ms, retryBudgetFromValue("-5"));
    try testing.expectEqual(default_retry_budget_ms, retryBudgetFromValue("99"));
    try testing.expectEqual(@as(u64, 100), retryBudgetFromValue("100"));
    try testing.expectEqual(@as(u64, 1_500), retryBudgetFromValue("1500"));
    try testing.expectEqual(default_retry_budget_ms, retryBudgetFromValue("300000"));
    try testing.expectEqual(default_retry_budget_ms, retryBudgetFromValue("300001"));
    try testing.expectEqual(default_retry_budget_ms, retryBudgetFromValue("18446744073709551616"));
}

test "without a retry budget, transient failures never end on time" {
    var state: State = .{};
    var now_ms: u64 = 10_000;
    _ = step(&state, .{ .start = .{} }, now_ms);
    const kinds = [_]Failure.Kind{ .offline, .dropped, .server, .rate_limited, .unreadable };
    for (0..50) |i| {
        const kind = kinds[i % kinds.len];
        const hint: ?u32 = if (kind == .rate_limited) 600_000 else null;
        const plan = step(&state, .{ .failed = .{ .kind = kind, .retry_after_ms = hint } }, now_ms);
        try testing.expect(plan.finish == null);
        try testing.expectEqual(Phase.waiting, state.phase);
        const resend = tickUntilSend(&state, now_ms);
        try testing.expect(resend.plan.send != null);
        now_ms = resend.at_ms;
    }
}

test "a sign-in wait names fx's own words for why, through its resends, in place of sign-in expired" {
    var state: State = .{};
    _ = step(&state, .{ .start = .{} }, 0);
    const plan = step(&state, .{ .failed = .{ .kind = .sign_in, .cause_text = "An older fx changed the login" } }, 1_000);
    try std.testing.expect(std.mem.startsWith(u8, plan.status.?.text.slice(), "An older fx changed the login · waiting 0s · next try in "));
    try std.testing.expectEqualStrings("An older fx changed the login · waiting 0s", plan.status.?.short.slice());
    // The wait's own resend that fails on the way keeps its words.
    _ = step(&state, .{ .tick = {} }, 1_000 + sign_in_poll_ms);
    const again = step(&state, .{ .failed = .{ .kind = .offline } }, 2_000 + sign_in_poll_ms);
    if (again.status) |status| try std.testing.expect(std.mem.startsWith(u8, status.text.slice(), "An older fx changed the login · waiting"));
    // A plain sign-in wait still says sign-in expired.
    var plain: State = .{};
    _ = step(&plain, .{ .start = .{} }, 0);
    const plain_plan = step(&plain, .{ .failed = .{ .kind = .sign_in } }, 1_000);
    try std.testing.expect(std.mem.startsWith(u8, plain_plan.status.?.text.slice(), "Sign-in expired · waiting"));
}

test "offline_step survives dropped and scheduled waits, and resets on responding, network_changed, and network_up" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    var now_ms: u64 = 0;

    // Advance offline_step to 2.
    for (0..2) |_| {
        _ = fail(&state, .offline, now_ms);
        now_ms = tickUntilSend(&state, now_ms).at_ms;
    }
    try testing.expectEqual(@as(u8, 2), backoffSteps(&state).offline);

    // A dropped failure leaves offline_step intact.
    _ = fail(&state, .dropped, now_ms);
    try testing.expectEqual(@as(u8, 2), backoffSteps(&state).offline);
    now_ms = tickUntilSend(&state, now_ms).at_ms;

    // A provider-scheduled wait leaves offline_step intact.
    const waits = [_]u32{ 1_000, 2_000 };
    _ = step(&state, .{ .failed = .{ .kind = .server, .resend_waits_ms = &waits } }, now_ms);
    try testing.expectEqual(@as(u8, 2), backoffSteps(&state).offline);
    now_ms = tickUntilSend(&state, now_ms).at_ms;

    // Next offline uses step 2 (5s slot).
    _ = fail(&state, .offline, now_ms);
    const step2_wait = state.wait_until_ms - now_ms;
    try testing.expect(step2_wait >= 4_000 and step2_wait <= 5_000);
    now_ms = tickUntilSend(&state, now_ms).at_ms;
    try testing.expectEqual(@as(u8, 3), backoffSteps(&state).offline);

    // network_changed resets both offline_step and backoff_step before delaying.
    _ = step(&state, .{ .failed = .{ .kind = .dropped, .network_changed = true } }, now_ms);
    try testing.expectEqual(@as(u8, 0), backoffSteps(&state).offline);
    try testing.expectEqual(@as(u8, 1), backoffSteps(&state).backoff);
    now_ms = tickUntilSend(&state, now_ms).at_ms;

    // responding resets offline_step.
    _ = fail(&state, .offline, now_ms);
    now_ms = tickUntilSend(&state, now_ms).at_ms;
    try testing.expectEqual(@as(u8, 1), backoffSteps(&state).offline);
    _ = step(&state, .responding, now_ms + 100);
    try testing.expectEqual(@as(u8, 0), backoffSteps(&state).offline);

    // network_up does not reset offline_step while sending or waiting on a server error.
    _ = fail(&state, .offline, now_ms + 200);
    now_ms = tickUntilSend(&state, now_ms + 200).at_ms;
    try testing.expectEqual(Phase.sending, state.phase);
    try testing.expectEqual(@as(u8, 1), backoffSteps(&state).offline);
    try testing.expectEqual(Plan{}, step(&state, .network_up, now_ms + 10));
    try testing.expectEqual(@as(u8, 1), backoffSteps(&state).offline);
    _ = fail(&state, .server, now_ms + 20);
    try testing.expectEqual(Plan{}, step(&state, .network_up, now_ms + 100));
    try testing.expectEqual(@as(u8, 1), backoffSteps(&state).offline);
}

test "network_changed resets high backoff_step to the first jittered slot" {
    var state: State = .{};
    _ = startNew(&state, 10_000, false);
    var now_ms: u64 = 10_000;
    for (0..5) |_| {
        _ = fail(&state, .dropped, now_ms);
        now_ms = tickUntilSend(&state, now_ms).at_ms;
    }
    try testing.expectEqual(@as(u8, 5), backoffSteps(&state).backoff);

    const changed = step(&state, .{ .failed = .{ .kind = .dropped, .network_changed = true } }, now_ms);
    try testing.expect(changed.send == null);
    const wait_ms = state.wait_until_ms - now_ms;
    try testing.expect(wait_ms >= 800 and wait_ms <= 1_000);
    try testing.expectEqual(@as(u8, 1), backoffSteps(&state).backoff);
}

test "network_up shortens offline and dropped waits with jitter and cooldown, ignoring other causes" {
    for ([_]Failure.Kind{ .offline, .dropped }) |kind| {
        var state: State = .{};
        _ = startNew(&state, 0, false);
        var now_ms: u64 = 0;
        for (0..4) |_| {
            _ = fail(&state, kind, now_ms);
            now_ms = tickUntilSend(&state, now_ms).at_ms;
        }
        _ = fail(&state, kind, now_ms);
        try testing.expectEqual(Phase.waiting, state.phase);
        const up_at = now_ms + 50;
        const woke = step(&state, .network_up, up_at);
        try testing.expect(woke.send == null);
        try testing.expectEqual(Phase.waiting, state.phase);
        try testing.expectEqual(Status.Kind.waiting, woke.status.?.kind);
        try testing.expect(state.wait_until_ms >= up_at + network_up_wake_delay_ms * jitter_floor_percent / 100);
        try testing.expect(state.wait_until_ms <= up_at + network_up_wake_delay_ms);
        try testing.expectEqual(@as(u8, 0), backoffSteps(&state).backoff);
        try testing.expectEqual(@as(u8, 0), backoffSteps(&state).offline);

        // Normal tick fires the shortened wait.
        const sent = step(&state, .tick, state.wait_until_ms);
        try testing.expect(sent.send != null);

        // A second network_up inside the 2 s cooldown is ignored and keeps steps/wait intact.
        const fail_at = state.wait_until_ms + 100;
        _ = fail(&state, kind, fail_at);
        const steps_before = backoffSteps(&state);
        const wait_before = state.wait_until_ms;
        try testing.expectEqual(Plan{}, step(&state, .network_up, fail_at + 10));
        try testing.expectEqual(steps_before, backoffSteps(&state));
        try testing.expectEqual(wait_before, state.wait_until_ms);

        // Once cooldown elapses, network_up applies again.
        const retry2 = tickUntilSend(&state, fail_at);
        const later_fail = retry2.at_ms + network_up_cooldown_ms;
        _ = fail(&state, kind, later_fail);
        const later_up = later_fail + 50;
        _ = step(&state, .network_up, later_up);
        try testing.expect(state.wait_until_ms <= later_up + network_up_wake_delay_ms);
        try testing.expectEqual(@as(u8, 0), backoffSteps(&state).backoff);
        try testing.expectEqual(@as(u8, 0), backoffSteps(&state).offline);
    }
    for ([_]Failure.Kind{ .rate_limited, .server, .refused, .unreadable }) |kind| {
        var state: State = .{};
        _ = startNew(&state, 0, false);
        _ = fail(&state, .offline, 1_000);
        const retry = tickUntilSend(&state, 1_000);
        _ = fail(&state, kind, retry.at_ms);
        try testing.expectEqual(Phase.waiting, state.phase);
        const steps_before = backoffSteps(&state);
        const wait_before = state.wait_until_ms;
        try testing.expectEqual(Plan{}, step(&state, .network_up, retry.at_ms + 100));
        try testing.expectEqual(Phase.waiting, state.phase);
        try testing.expectEqual(steps_before, backoffSteps(&state));
        try testing.expectEqual(wait_before, state.wait_until_ms);
    }
}

test "seed_salt differentiates jitter seeds started in the same millisecond" {
    var a: State = .{};
    var b: State = .{};
    var c: State = .{};
    _ = step(&a, .{ .start = .{ .seed_salt = 1 } }, 50_000);
    _ = step(&b, .{ .start = .{ .seed_salt = 2 } }, 50_000);
    _ = step(&c, .{ .start = .{ .seed_salt = 1 } }, 50_000);
    try testing.expect(a.seed != b.seed);
    try testing.expectEqual(a.seed, c.seed);
    try testing.expect(a.seed & 1 == 1);
    try testing.expect(b.seed & 1 == 1);
}

test "stage_changed formats retry transport stages with elapsed seconds and stays quiet on attempt 1" {
    var state: State = .{};
    _ = startNew(&state, 0, false);
    // Attempt 1 shows nothing (NoFalseAlarm).
    try testing.expectEqual(Plan{}, step(&state, .{ .stage_changed = .connecting }, 100));
    try testing.expectEqual(Plan{}, step(&state, .{ .stage_changed = .waiting_for_reply }, 2_000));
    try testing.expectEqual(Plan{}, step(&state, .tick, 3_000));

    _ = fail(&state, .dropped, 4_000);
    const retry = tickUntilSend(&state, 4_000);
    const t0 = retry.at_ms;
    try testing.expectEqualStrings("Connection lost · retrying (try 2)", retry.plan.status.?.text.slice());

    const conn = step(&state, .{ .stage_changed = .connecting }, t0 + 100);
    try testing.expectEqualStrings("Connecting (0s) · try 2", conn.status.?.text.slice());
    // Same second repeats produce no redraw and keep stage_started_ms.
    try testing.expectEqual(Plan{}, step(&state, .{ .stage_changed = .connecting }, t0 + 500));
    const conn_2s = step(&state, .{ .stage_changed = .connecting }, t0 + 2_100);
    try testing.expectEqualStrings("Connecting (2s) · try 2", conn_2s.status.?.text.slice());

    const sending = step(&state, .{ .stage_changed = .sending }, t0 + 2_500);
    try testing.expectEqualStrings("Sending (0s) · try 2", sending.status.?.text.slice());

    const waiting = step(&state, .{ .stage_changed = .waiting_for_reply }, t0 + 3_000);
    try testing.expectEqualStrings("Waiting for reply (0s) · try 2", waiting.status.?.text.slice());
    // tick updates elapsed seconds while stage is active.
    const ticked = step(&state, .tick, t0 + 45_000);
    try testing.expectEqualStrings("Waiting for reply (42s) · try 2", ticked.status.?.text.slice());
    try testing.expect(columns(ticked.status.?.text.slice()) <= 46);

    // First byte clears and suppresses later stage updates.
    const cleared = step(&state, .responding, t0 + 45_200);
    try testing.expectEqual(Status.Kind.clear, cleared.status.?.kind);
    try testing.expectEqual(Plan{}, step(&state, .{ .stage_changed = .waiting_for_reply }, t0 + 47_000));

    // Special retry labels keep their own wording.
    var compact: State = .{};
    _ = startNew(&compact, 0, false);
    _ = fail(&compact, .too_long, 1_000);
    try testing.expectEqual(Plan{}, step(&compact, .{ .stage_changed = .connecting }, 2_000));

    var filtered: State = .{};
    _ = startNew(&filtered, 0, false);
    _ = fail(&filtered, .content_filter, 1_000);
    try testing.expectEqual(Plan{}, step(&filtered, .{ .stage_changed = .connecting }, 2_000));

    var effort: State = .{};
    _ = startNew(&effort, 0, false);
    _ = step(&effort, .{ .failed = .{ .kind = .rejected, .updates_refused = true } }, 1_000);
    try testing.expectEqual(Plan{}, step(&effort, .{ .stage_changed = .connecting }, 2_000));
}
