//! Live steering v2: what fx does with each message a person sends while the
//! main agent works.
//!
//! Each conversation owns one `State`, initialized with `.{}`. The host
//! reports what happened as an `Event` through `State.step`, the only
//! operation, and carries out the `Decision` it returns: the effects in
//! order, or nothing when the decision names an error. A step performs no
//! I/O, reads no clock, never allocates, keeps no global state, and never
//! waits, so the host calls it on any thread that holds the conversation and
//! never waits on an effect before it reports the next event.
//!
//! The host owns every text, snapshot, reply, question, answer, route, and
//! request; events and effects name them by `Id`, and an effect needs no
//! cleanup. Steering never decides when a tool, a model request, or a
//! subagent starts: no event reports one, and no effect holds one back.
//!
//! One input moves through these stages, and a step that leaves it in no
//! stage forgets it:
//!
//!   unchecked   accepted, with a receipt shown, before the host's submit checks
//!   consulting  a Fast Talker request is out for it
//!   asking      the Talker asked a question; work and later inputs go on
//!   ready       due to reach the worker once every earlier input is decided
//!   held        a post that did not reach the worker; kept for the next launch
//!   posted      handed to the worker
//!   taken       in a Reasoner request, until the worker confirms it
//!
//! Each stage says only how far the input got, never that fx acted on it: a
//! receipt says fx has the text, `taken` that a model request carries it,
//! and `confirmed` that the provider has that request. The worker side
//! (`WorkerRuntime.postCorrection`, `src/core/agent/correction_delivery.zig`)
//! reports both, and frames the input with fx's note to recheck the work
//! done meanwhile; whether the model applied it shows only in what it does
//! next.
//!
//! Posts keep the order of the instructions: an input posts only after every
//! input accepted before it is decided, and an answer counts as new input at
//! the time it comes. An open question never holds a later input back. A
//! close saves only the inputs the worker has not received, since the worker
//! keeps what it took, and a resume restores them before any new input. The
//! limits below match ACP's steering queue (`src/acp/libfx_steering.zig`).
//!
//! `tests/tla/live_steering/LiveSteering.tla` models the stages, and
//! `tests/tla/drivers/live_steering/driver.ts` walks this file along it.
//! Outside code imports only this file, and this file imports only `std`;
//! `scripts/check-live-steering-boundary.sh` enforces both, and that `step` is
//! the only public operation.

const std = @import("std");

/// A local name the host gives to an input, text, attempt, reply, question,
/// answer, route, snapshot, request, or checkpoint.
pub const Id = u64;

pub const max_message_bytes: usize = 64 * 1024;
/// Inputs the state holds at once, from acceptance until the worker confirms
/// them or they end another way.
pub const max_inputs: usize = 64;
pub const max_queued_bytes: usize = 1024 * 1024;
/// Fast Talker requests out at once. An input admitted past it goes to the
/// worker without a reply rather than waiting behind an earlier request.
pub const max_talker_requests: usize = 4;
/// The most effects one step returns: a close saves every input, and a step
/// that decides one input can post every input after it.
pub const max_effects: usize = max_inputs + 1;

pub const Event = struct {
    /// The turn the host is in. An accepted input belongs to it, and `cancel`
    /// and `close` name it.
    turn: u64,
    /// The input an event is about. The host gives each accepted input an id
    /// larger than any before it.
    input: ?Id = null,
    payload: Payload,
};

pub const Payload = union(enum) {
    /// The worker published bounded, confirmed facts about the task.
    observe: Observe,
    /// The host accepted the person's text.
    accept: Text,
    /// The host's submit checks passed for the input.
    admit: Admit,
    /// The host's submit checks refused the input.
    refuse,
    /// The person recalled the input, or an ACP client withdrew it.
    withdraw,
    /// The provider adapter read a valid Talker reply.
    reviewed: Reviewed,
    /// The person answered a question the Talker asked.
    answer: Answer,
    /// The person closed a question the Talker asked; the value is its id.
    dismiss: Id,
    /// A Talker request failed, or, with no attempt, the input's post did not
    /// reach the worker.
    failed: Failed,
    /// The worker put the input in a Reasoner request.
    taken: Request,
    /// The Reasoner request that carried the input was delivered.
    confirmed: Request,
    /// The person cancelled the turn: the turn and every input of it, or of
    /// an earlier turn, end.
    cancel,
    /// fx is closing; the inputs the worker has not received are saved.
    close,
    /// The turn ended. Undelivered inputs stay and start follow-up work.
    finish,
    /// One input a close saved, restored before any new input.
    @"resume": Resume,
};

pub const Observe = struct { snapshot: Id, revision: u64 };
pub const Text = struct { text: Id, bytes: usize };
/// `route` names the connection, Talker model, and effort the host chose.
pub const Admit = struct { route: Id };
pub const Intent = enum { status, redirect, clarify };
pub const Reviewed = struct {
    attempt: Id,
    intent: Intent,
    /// The reply to show, or with `clarify` the question to ask.
    reply: Id,
    /// The facts revision the Talker read; never newer than the consult's.
    revision: u64,
};
pub const Answer = struct { question: Id, answer: Id };
pub const Failed = struct { attempt: ?Id = null, reason: Reason };
pub const Request = struct { request: Id };
pub const Stage = enum { unchecked, checked, asking };
pub const Resume = struct {
    checkpoint: Id,
    text: Id,
    bytes: usize,
    stage: Stage,
    /// The open question with `asking`, or the answered one with `checked`.
    question: ?Id = null,
    answer: ?Id = null,
};

pub const Reason = enum { unavailable, timeout, malformed, storage, busy };

pub const Effect = union(enum) {
    /// Show a local acknowledgement beside the input on the next paint or
    /// outbound ACP update. No provider call is needed.
    receipt: Id,
    /// Start an independent Talker request with the facts at hand.
    consult: Consult,
    /// Replace the input's receipt with the Talker's reply.
    show: Show,
    /// Ask the question directly, or in chat when another prompt owns input.
    ask: Ask,
    /// Hand the exact text, and any question and answer, to the worker
    /// without cancelling generation or asking a tool to return.
    post: Post,
    /// Explain why the input has no reply, or why its delivery is pending.
    notice: Notice,
    /// Cancel the Talker requests and questions of this turn and earlier.
    cancel_owned: u64,
    /// Save one input the worker has not received, for `resume`.
    save: Save,
};

pub const Consult = struct { input: Id, attempt: Id, snapshot: ?Id, revision: u64, route: Id };
pub const Show = struct { input: Id, reply: Id };
pub const Ask = struct { input: Id, question: Id };
pub const Post = struct { input: Id, text: Id, question: ?Id, answer: ?Id };
pub const Notice = struct { input: Id, reason: Reason };
pub const Save = struct {
    turn: u64,
    input: Id,
    text: Id,
    bytes: usize,
    stage: Stage,
    question: ?Id,
    answer: ?Id,
};

pub const Error = enum {
    empty,
    /// The event does not fit the state, such as an id out of order or an
    /// input in the wrong stage. The host has a bug.
    invalid,
    too_large,
    full,
    /// The event is about an input, attempt, question, or fact the state no
    /// longer holds, such as a late reply. Ignore it.
    stale,
    /// The worker already has the input, so it cannot be withdrawn.
    already_posted,
    closed,
};

/// With an error, nothing changed and `effect_count` is zero.
pub const Decision = struct {
    @"error": ?Error = null,
    effects: [max_effects]Effect = undefined,
    effect_count: usize = 0,
};

pub const State = struct {
    slots: [max_inputs]Slot = @splat(.{}),
    last_input: Id = 0,
    next_attempt: Id = 1,
    next_order: u64 = 1,
    snapshot: ?Id = null,
    revision: u64 = 0,
    checkpoint: ?Id = null,
    accepted_any: bool = false,
    closed: bool = false,

    pub fn step(self: *State, event: Event) Decision {
        var decision: Decision = .{};
        if (self.closed) return reject(.closed);
        const refusal: ?Error = switch (event.payload) {
            .observe => |facts| self.onObserve(facts),
            .accept => |text| self.onAccept(event, text, &decision),
            .admit => |admitted| self.onAdmit(event.input, admitted, &decision),
            .refuse => self.onRefuse(event.input),
            .withdraw => self.onWithdraw(event.input),
            .reviewed => |reply| self.onReviewed(event.input, reply, &decision),
            .answer => |answered| self.onAnswer(answered),
            .dismiss => |question| self.onDismiss(question),
            .failed => |failure| self.onFailed(event.input, failure, &decision),
            .taken => |request| self.onTaken(event.input, request),
            .confirmed => |request| self.onConfirmed(event.input, request),
            .cancel => self.onCancel(event.turn, &decision),
            .close => self.onClose(&decision),
            .finish => null,
            .@"resume" => |restored| self.onResume(event, restored, &decision),
        };
        if (refusal) |kind| return reject(kind);
        if (!self.closed) self.postDecided(&decision);
        return decision;
    }

    fn onObserve(self: *State, facts: Observe) ?Error {
        if (facts.revision <= self.revision) return .stale;
        self.snapshot = facts.snapshot;
        self.revision = facts.revision;
        return null;
    }

    fn onAccept(self: *State, event: Event, text: Text, decision: *Decision) ?Error {
        const input = event.input orelse return .invalid;
        if (checkText(text.bytes)) |refusal| return refusal;
        if (input <= self.last_input) return .invalid;
        const slot = self.roomFor(text.bytes) orelse return .full;
        slot.* = .{
            .phase = .unchecked,
            .input = input,
            .turn = event.turn,
            .text = text.text,
            .bytes = text.bytes,
            .order = self.takeOrder(),
        };
        self.last_input = input;
        self.accepted_any = true;
        emit(decision, .{ .receipt = input });
        return null;
    }

    fn onAdmit(self: *State, input: ?Id, admitted: Admit, decision: *Decision) ?Error {
        const slot = self.slotOf(input orelse return .invalid) orelse return .stale;
        if (slot.phase != .unchecked) return .invalid;
        if (self.countIn(.consulting) >= max_talker_requests) {
            slot.phase = .ready;
            emit(decision, .{ .notice = .{ .input = slot.input, .reason = .busy } });
            return null;
        }
        slot.phase = .consulting;
        slot.attempt = self.next_attempt;
        slot.revision = self.revision;
        self.next_attempt += 1;
        emit(decision, .{ .consult = .{
            .input = slot.input,
            .attempt = slot.attempt,
            .snapshot = self.snapshot,
            .revision = self.revision,
            .route = admitted.route,
        } });
        return null;
    }

    fn onRefuse(self: *State, input: ?Id) ?Error {
        const slot = self.slotOf(input orelse return .invalid) orelse return .stale;
        if (slot.phase != .unchecked) return .invalid;
        slot.* = .{};
        return null;
    }

    fn onWithdraw(self: *State, input: ?Id) ?Error {
        const slot = self.slotOf(input orelse return .invalid) orelse return .stale;
        if (slot.phase == .posted or slot.phase == .taken) return .already_posted;
        slot.* = .{};
        return null;
    }

    fn onReviewed(self: *State, input: ?Id, reply: Reviewed, decision: *Decision) ?Error {
        const slot = self.slotOfAttempt(reply.attempt) orelse return .stale;
        if (input) |named| if (named != slot.input) return .invalid;
        if (reply.revision > slot.revision) return .invalid;
        switch (reply.intent) {
            .status => {
                emit(decision, .{ .show = .{ .input = slot.input, .reply = reply.reply } });
                slot.* = .{};
            },
            .redirect => {
                emit(decision, .{ .show = .{ .input = slot.input, .reply = reply.reply } });
                slot.phase = .ready;
            },
            .clarify => {
                emit(decision, .{ .ask = .{ .input = slot.input, .question = reply.reply } });
                slot.phase = .asking;
                slot.question = reply.reply;
            },
        }
        return null;
    }

    fn onAnswer(self: *State, answered: Answer) ?Error {
        const slot = self.slotOfQuestion(answered.question) orelse return .stale;
        // An answer is new input at the time it comes, so it posts after
        // everything sent before it.
        slot.phase = .ready;
        slot.answer = answered.answer;
        slot.order = self.takeOrder();
        return null;
    }

    fn onDismiss(self: *State, question: Id) ?Error {
        const slot = self.slotOfQuestion(question) orelse return .stale;
        slot.* = .{};
        return null;
    }

    fn onFailed(self: *State, input: ?Id, failure: Failed, decision: *Decision) ?Error {
        if (failure.attempt) |attempt| {
            const slot = self.slotOfAttempt(attempt) orelse return .stale;
            if (input) |named| if (named != slot.input) return .invalid;
            slot.phase = .ready;
            emit(decision, .{ .notice = .{ .input = slot.input, .reason = failure.reason } });
            return null;
        }
        const slot = self.slotOf(input orelse return .invalid) orelse return .stale;
        if (slot.phase != .posted) return .invalid;
        slot.phase = .held;
        emit(decision, .{ .notice = .{ .input = slot.input, .reason = failure.reason } });
        return null;
    }

    fn onTaken(self: *State, input: ?Id, request: Request) ?Error {
        const slot = self.slotOf(input orelse return .invalid) orelse return .stale;
        // A retried Reasoner request takes the input again under a new id.
        if (slot.phase != .posted and slot.phase != .taken) return .invalid;
        slot.phase = .taken;
        slot.request = request.request;
        return null;
    }

    fn onConfirmed(self: *State, input: ?Id, request: Request) ?Error {
        const slot = self.slotOf(input orelse return .invalid) orelse return .stale;
        if (slot.phase != .taken or slot.request != request.request) return .invalid;
        slot.* = .{};
        return null;
    }

    fn onCancel(self: *State, turn: u64, decision: *Decision) ?Error {
        for (&self.slots) |*slot| {
            if (slot.phase != .free and slot.turn <= turn) slot.* = .{};
        }
        emit(decision, .{ .cancel_owned = turn });
        return null;
    }

    fn onClose(self: *State, decision: *Decision) ?Error {
        var saved_through: u64 = 0;
        while (self.nextAfter(saved_through, isUnreceived)) |slot| {
            saved_through = slot.order;
            emit(decision, .{ .save = .{
                .turn = slot.turn,
                .input = slot.input,
                .text = slot.text,
                .bytes = slot.bytes,
                .stage = saveStage(slot.phase) orelse continue,
                .question = slot.question,
                .answer = slot.answer,
            } });
        }
        self.closed = true;
        return null;
    }

    fn onResume(self: *State, event: Event, restored: Resume, decision: *Decision) ?Error {
        const input = event.input orelse return .invalid;
        if (self.accepted_any) return .invalid;
        if (self.checkpoint) |checkpoint| if (checkpoint != restored.checkpoint) return .invalid;
        if (checkText(restored.bytes)) |refusal| return refusal;
        if (self.slotOf(input) != null) return .invalid;
        const phase: Phase = switch (restored.stage) {
            .unchecked => if (restored.question == null and restored.answer == null) .unchecked else return .invalid,
            .checked => if ((restored.question == null) == (restored.answer == null)) .ready else return .invalid,
            .asking => if (restored.question != null and restored.answer == null) .asking else return .invalid,
        };
        const slot = self.roomFor(restored.bytes) orelse return .full;
        slot.* = .{
            .phase = phase,
            .input = input,
            .turn = event.turn,
            .text = restored.text,
            .bytes = restored.bytes,
            .order = self.takeOrder(),
            .question = restored.question,
            .answer = restored.answer,
        };
        self.checkpoint = restored.checkpoint;
        self.last_input = @max(self.last_input, input);
        if (phase == .asking) emit(decision, .{ .ask = .{ .input = input, .question = restored.question.? } });
        return null;
    }

    /// Posts every ready input, in order, until one sent before it still
    /// waits for its decision (`tests/tla/live_steering/LiveSteering.tla`
    /// OrderKept, NothingReadyWaits). An open question waits for no one and
    /// holds no one back.
    fn postDecided(self: *State, decision: *Decision) void {
        while (self.nextAfter(0, isReady)) |slot| {
            if (self.undecidedBefore(slot.order)) return;
            slot.phase = .posted;
            emit(decision, .{ .post = .{
                .input = slot.input,
                .text = slot.text,
                .question = slot.question,
                .answer = slot.answer,
            } });
        }
    }

    fn undecidedBefore(self: *const State, order: u64) bool {
        for (self.slots) |slot| {
            if ((slot.phase == .unchecked or slot.phase == .consulting) and slot.order < order) return true;
        }
        return false;
    }

    /// The slot with the smallest order above `after` that `wanted` picks.
    fn nextAfter(self: *State, after: u64, comptime wanted: fn (Phase) bool) ?*Slot {
        var found: ?*Slot = null;
        for (&self.slots) |*slot| {
            if (!wanted(slot.phase) or slot.order <= after) continue;
            if (found == null or slot.order < found.?.order) found = slot;
        }
        return found;
    }

    fn roomFor(self: *State, bytes: usize) ?*Slot {
        var queued_bytes: usize = 0;
        var free: ?*Slot = null;
        for (&self.slots) |*slot| {
            if (slot.phase == .free) {
                if (free == null) free = slot;
            } else {
                queued_bytes += slot.bytes;
            }
        }
        if (queued_bytes + bytes > max_queued_bytes) return null;
        return free;
    }

    fn slotOf(self: *State, input: Id) ?*Slot {
        for (&self.slots) |*slot| {
            if (slot.phase != .free and slot.input == input) return slot;
        }
        return null;
    }

    fn slotOfAttempt(self: *State, attempt: Id) ?*Slot {
        for (&self.slots) |*slot| {
            if (slot.phase == .consulting and slot.attempt == attempt) return slot;
        }
        return null;
    }

    fn slotOfQuestion(self: *State, question: Id) ?*Slot {
        for (&self.slots) |*slot| {
            if (slot.phase == .asking and slot.question == question) return slot;
        }
        return null;
    }

    fn countIn(self: *const State, phase: Phase) usize {
        var count: usize = 0;
        for (self.slots) |slot| {
            if (slot.phase == phase) count += 1;
        }
        return count;
    }

    fn takeOrder(self: *State) u64 {
        const order = self.next_order;
        self.next_order += 1;
        return order;
    }
};

fn reject(kind: Error) Decision {
    return .{ .@"error" = kind };
}

fn checkText(bytes: usize) ?Error {
    if (bytes == 0) return .empty;
    if (bytes > max_message_bytes) return .too_large;
    return null;
}

fn emit(decision: *Decision, effect: Effect) void {
    std.debug.assert(decision.effect_count < max_effects);
    decision.effects[decision.effect_count] = effect;
    decision.effect_count += 1;
}

fn isReady(phase: Phase) bool {
    return phase == .ready;
}

/// How a close saves an input in `phase`: null for an input the worker has
/// received, which the worker keeps.
fn saveStage(phase: Phase) ?Stage {
    return switch (phase) {
        .unchecked => .unchecked,
        .asking => .asking,
        .consulting, .ready, .held => .checked,
        .free, .posted, .taken => null,
    };
}

fn isUnreceived(phase: Phase) bool {
    return saveStage(phase) != null;
}

const Phase = enum { free, unchecked, consulting, asking, ready, held, posted, taken };

const Slot = struct {
    phase: Phase = .free,
    input: Id = 0,
    turn: u64 = 0,
    text: Id = 0,
    bytes: usize = 0,
    order: u64 = 0,
    attempt: Id = 0,
    revision: u64 = 0,
    question: ?Id = null,
    answer: ?Id = null,
    request: Id = 0,
};

/// Event scripts and the decisions each step must get, for this file's tests
/// and for host tests that replay them through a host. Each starts from a
/// new `State`. Ids follow one pattern: input n has text 100 + n, reply
/// 200 + n, question 300 + n, answer 400 + n, and request 500 + n; attempts
/// count from 1 in the order of their consults.
pub const Fixture = struct { name: []const u8, steps: []const FixtureStep };
pub const FixtureStep = struct { event: Event, @"error": ?Error = null, effects: []const Effect = &.{} };

pub const fixtures = [_]Fixture{
    .{ .name = "a second input gets its receipt while the first waits for its reply", .steps = &.{
        .{ .event = accept(1), .effects = &.{.{ .receipt = 1 }} },
        .{ .event = admit(1), .effects = &.{consult(1, 1, null, 0)} },
        .{ .event = accept(2), .effects = &.{.{ .receipt = 2 }} },
        .{ .event = admit(2), .effects = &.{consult(2, 2, null, 0)} },
    } },
    .{ .name = "a status question shows its reply and reaches no worker", .steps = &.{
        .{ .event = accept(1), .effects = &.{.{ .receipt = 1 }} },
        .{ .event = observe(9, 1) },
        .{ .event = admit(1), .effects = &.{consult(1, 1, 9, 1)} },
        .{ .event = reviewed(1, 1, .status, 1), .effects = &.{show(1)} },
    } },
    .{ .name = "corrections reach the worker in the order they were sent when their replies cross", .steps = &.{
        .{ .event = accept(1), .effects = &.{.{ .receipt = 1 }} },
        .{ .event = admit(1), .effects = &.{consult(1, 1, null, 0)} },
        .{ .event = accept(2), .effects = &.{.{ .receipt = 2 }} },
        .{ .event = admit(2), .effects = &.{consult(2, 2, null, 0)} },
        .{ .event = reviewed(2, 2, .redirect, 0), .effects = &.{show(2)} },
        .{ .event = reviewed(1, 1, .redirect, 0), .effects = &.{ show(1), post(1), post(2) } },
    } },
    .{ .name = "an open question never holds back a new instruction, and its answer posts once", .steps = &.{
        .{ .event = accept(1), .effects = &.{.{ .receipt = 1 }} },
        .{ .event = admit(1), .effects = &.{consult(1, 1, null, 0)} },
        .{ .event = reviewed(1, 1, .clarify, 0), .effects = &.{ask(1)} },
        .{ .event = accept(2), .effects = &.{.{ .receipt = 2 }} },
        .{ .event = admit(2), .effects = &.{consult(2, 2, null, 0)} },
        .{ .event = reviewed(2, 2, .redirect, 0), .effects = &.{ show(2), post(2) } },
        .{ .event = answer(1), .effects = &.{postAnswered(1)} },
        .{ .event = answer(1), .@"error" = .stale },
    } },
    .{ .name = "a failed reply gives one notice and one post, and a late reply changes nothing", .steps = &.{
        .{ .event = accept(1), .effects = &.{.{ .receipt = 1 }} },
        .{ .event = admit(1), .effects = &.{consult(1, 1, null, 0)} },
        .{ .event = failed(1, 1, .timeout), .effects = &.{ notice(1, .timeout), post(1) } },
        .{ .event = reviewed(1, 1, .redirect, 0), .@"error" = .stale },
    } },
    .{ .name = "a withdrawn input lets later corrections go and ignores its own reply", .steps = &.{
        .{ .event = accept(1), .effects = &.{.{ .receipt = 1 }} },
        .{ .event = admit(1), .effects = &.{consult(1, 1, null, 0)} },
        .{ .event = accept(2), .effects = &.{.{ .receipt = 2 }} },
        .{ .event = admit(2), .effects = &.{consult(2, 2, null, 0)} },
        .{ .event = reviewed(2, 2, .redirect, 0), .effects = &.{show(2)} },
        .{ .event = inputEvent(1, .withdraw), .effects = &.{post(2)} },
        .{ .event = reviewed(1, 1, .redirect, 0), .@"error" = .stale },
    } },
    .{ .name = "an input past the Talker limit reaches the worker without waiting for a reply", .steps = &.{
        .{ .event = accept(1), .effects = &.{.{ .receipt = 1 }} },
        .{ .event = admit(1), .effects = &.{consult(1, 1, null, 0)} },
        .{ .event = accept(2), .effects = &.{.{ .receipt = 2 }} },
        .{ .event = admit(2), .effects = &.{consult(2, 2, null, 0)} },
        .{ .event = accept(3), .effects = &.{.{ .receipt = 3 }} },
        .{ .event = admit(3), .effects = &.{consult(3, 3, null, 0)} },
        .{ .event = accept(4), .effects = &.{.{ .receipt = 4 }} },
        .{ .event = admit(4), .effects = &.{consult(4, 4, null, 0)} },
        .{ .event = accept(5), .effects = &.{.{ .receipt = 5 }} },
        .{ .event = admit(5), .effects = &.{notice(5, .busy)} },
        .{ .event = reviewed(1, 1, .status, 0), .effects = &.{show(1)} },
        .{ .event = reviewed(2, 2, .status, 0), .effects = &.{show(2)} },
        .{ .event = reviewed(3, 3, .status, 0), .effects = &.{show(3)} },
        .{ .event = reviewed(4, 4, .status, 0), .effects = &.{ show(4), post(5) } },
    } },
    .{ .name = "a cancel ends the turn's inputs and its late replies change nothing", .steps = &.{
        .{ .event = accept(1), .effects = &.{.{ .receipt = 1 }} },
        .{ .event = admit(1), .effects = &.{consult(1, 1, null, 0)} },
        .{ .event = turnEvent(1, .cancel), .effects = &.{.{ .cancel_owned = 1 }} },
        .{ .event = reviewed(1, 1, .redirect, 0), .@"error" = .stale },
        .{ .event = accept(2), .effects = &.{.{ .receipt = 2 }} },
    } },
    .{ .name = "a close saves only the inputs the worker has not received", .steps = &.{
        .{ .event = accept(1), .effects = &.{.{ .receipt = 1 }} },
        .{ .event = admit(1), .effects = &.{consult(1, 1, null, 0)} },
        .{ .event = reviewed(1, 1, .redirect, 0), .effects = &.{ show(1), post(1) } },
        .{ .event = accept(2), .effects = &.{.{ .receipt = 2 }} },
        .{ .event = accept(3), .effects = &.{.{ .receipt = 3 }} },
        .{ .event = admit(3), .effects = &.{consult(3, 2, null, 0)} },
        .{ .event = accept(4), .effects = &.{.{ .receipt = 4 }} },
        .{ .event = admit(4), .effects = &.{consult(4, 3, null, 0)} },
        .{ .event = reviewed(4, 3, .clarify, 0), .effects = &.{ask(4)} },
        .{ .event = turnEvent(1, .close), .effects = &.{ save(2, .unchecked, null), save(3, .checked, null), save(4, .asking, 304) } },
        .{ .event = accept(5), .@"error" = .closed },
    } },
    .{ .name = "a resume restores the saved inputs and posts them in order once decided", .steps = &.{
        .{ .event = restore(2, .unchecked, null) },
        .{ .event = restore(3, .checked, null) },
        .{ .event = restore(4, .asking, 304), .effects = &.{ask(4)} },
        .{ .event = admit(2), .effects = &.{consult(2, 1, null, 0)} },
        .{ .event = accept(5), .effects = &.{.{ .receipt = 5 }} },
        .{ .event = restore(6, .checked, null), .@"error" = .invalid },
        .{ .event = failed(2, 1, .unavailable), .effects = &.{ notice(2, .unavailable), post(2), post(3) } },
    } },
    .{ .name = "a post that does not reach the worker is held and saved for the next launch", .steps = &.{
        .{ .event = accept(1), .effects = &.{.{ .receipt = 1 }} },
        .{ .event = admit(1), .effects = &.{consult(1, 1, null, 0)} },
        .{ .event = reviewed(1, 1, .redirect, 0), .effects = &.{ show(1), post(1) } },
        .{ .event = .{ .turn = 1, .input = 1, .payload = .{ .failed = .{ .reason = .storage } } }, .effects = &.{notice(1, .storage)} },
        .{ .event = turnEvent(1, .close), .effects = &.{save(1, .checked, null)} },
    } },
    .{ .name = "the worker takes and confirms a correction, which then cannot be withdrawn", .steps = &.{
        .{ .event = accept(1), .effects = &.{.{ .receipt = 1 }} },
        .{ .event = admit(1), .effects = &.{consult(1, 1, null, 0)} },
        .{ .event = reviewed(1, 1, .redirect, 0), .effects = &.{ show(1), post(1) } },
        .{ .event = take(1, .taken) },
        .{ .event = inputEvent(1, .withdraw), .@"error" = .already_posted },
        .{ .event = take(1, .confirmed) },
        .{ .event = take(1, .confirmed), .@"error" = .stale },
    } },
};

const fixture_turn: u64 = 1;
const fixture_route: Id = 7;

fn accept(input: Id) Event {
    return .{ .turn = fixture_turn, .input = input, .payload = .{ .accept = .{ .text = 100 + input, .bytes = 20 } } };
}

fn admit(input: Id) Event {
    return .{ .turn = fixture_turn, .input = input, .payload = .{ .admit = .{ .route = fixture_route } } };
}

fn observe(snapshot: Id, revision: u64) Event {
    return .{ .turn = fixture_turn, .payload = .{ .observe = .{ .snapshot = snapshot, .revision = revision } } };
}

fn reviewed(input: Id, attempt: Id, intent: Intent, revision: u64) Event {
    const reply = if (intent == .clarify) 300 + input else 200 + input;
    return .{ .turn = fixture_turn, .payload = .{ .reviewed = .{ .attempt = attempt, .intent = intent, .reply = reply, .revision = revision } } };
}

fn answer(input: Id) Event {
    return .{ .turn = fixture_turn, .payload = .{ .answer = .{ .question = 300 + input, .answer = 400 + input } } };
}

fn failed(input: Id, attempt: Id, reason: Reason) Event {
    return .{ .turn = fixture_turn, .input = input, .payload = .{ .failed = .{ .attempt = attempt, .reason = reason } } };
}

fn take(input: Id, comptime kind: std.meta.Tag(Payload)) Event {
    return .{ .turn = fixture_turn, .input = input, .payload = @unionInit(Payload, @tagName(kind), .{ .request = 500 + input }) };
}

fn inputEvent(input: Id, comptime kind: std.meta.Tag(Payload)) Event {
    return .{ .turn = fixture_turn, .input = input, .payload = kind };
}

fn turnEvent(turn: u64, comptime kind: std.meta.Tag(Payload)) Event {
    return .{ .turn = turn, .payload = kind };
}

fn restore(input: Id, stage: Stage, question: ?Id) Event {
    return .{ .turn = fixture_turn, .input = input, .payload = .{ .@"resume" = .{
        .checkpoint = 1,
        .text = 100 + input,
        .bytes = 20,
        .stage = stage,
        .question = question,
    } } };
}

fn consult(input: Id, attempt: Id, snapshot: ?Id, revision: u64) Effect {
    return .{ .consult = .{ .input = input, .attempt = attempt, .snapshot = snapshot, .revision = revision, .route = fixture_route } };
}

fn show(input: Id) Effect {
    return .{ .show = .{ .input = input, .reply = 200 + input } };
}

fn ask(input: Id) Effect {
    return .{ .ask = .{ .input = input, .question = 300 + input } };
}

fn post(input: Id) Effect {
    return .{ .post = .{ .input = input, .text = 100 + input, .question = null, .answer = null } };
}

fn postAnswered(input: Id) Effect {
    return .{ .post = .{ .input = input, .text = 100 + input, .question = 300 + input, .answer = 400 + input } };
}

fn notice(input: Id, reason: Reason) Effect {
    return .{ .notice = .{ .input = input, .reason = reason } };
}

fn save(input: Id, stage: Stage, question: ?Id) Effect {
    return .{ .save = .{ .turn = fixture_turn, .input = input, .text = 100 + input, .bytes = 20, .stage = stage, .question = question, .answer = null } };
}

fn effectsOf(decision: *const Decision) []const Effect {
    return decision.effects[0..decision.effect_count];
}

test "every fixture gets the decisions it lists" {
    for (fixtures) |fixture| {
        var state: State = .{};
        for (fixture.steps, 0..) |fixture_step, index| {
            const decision = state.step(fixture_step.event);
            errdefer std.debug.print("fixture \"{s}\", step {d}\n", .{ fixture.name, index });
            try std.testing.expectEqual(fixture_step.@"error", decision.@"error");
            try std.testing.expectEqualDeep(fixture_step.effects, effectsOf(&decision));
        }
    }
}

fn expectRejected(state: *State, event: Event, expected: Error) !void {
    const before = state.*;
    const decision = state.step(event);
    try std.testing.expectEqual(@as(?Error, expected), decision.@"error");
    try std.testing.expectEqual(@as(usize, 0), decision.effect_count);
    try std.testing.expectEqualDeep(before, state.*);
}

fn acceptBytes(input: ?Id, bytes: usize) Event {
    return .{ .turn = fixture_turn, .input = input, .payload = .{ .accept = .{ .text = 1, .bytes = bytes } } };
}

test "an empty, oversized, unnamed, or out-of-order input is refused and changes nothing" {
    var state: State = .{};
    try expectRejected(&state, acceptBytes(1, 0), .empty);
    try expectRejected(&state, acceptBytes(1, max_message_bytes + 1), .too_large);
    try expectRejected(&state, acceptBytes(null, 10), .invalid);
    try std.testing.expectEqual(@as(?Error, null), state.step(acceptBytes(5, max_message_bytes)).@"error");
    try expectRejected(&state, acceptBytes(5, 10), .invalid);
    try expectRejected(&state, acceptBytes(4, 10), .invalid);
}

test "the queue is full at its input count and at its byte total" {
    var by_count: State = .{};
    for (1..max_inputs + 1) |input| {
        try std.testing.expectEqual(@as(?Error, null), by_count.step(acceptBytes(input, 1)).@"error");
    }
    try expectRejected(&by_count, acceptBytes(max_inputs + 1, 1), .full);

    var by_bytes: State = .{};
    const per_input = max_queued_bytes / 16;
    for (1..17) |input| {
        try std.testing.expectEqual(@as(?Error, null), by_bytes.step(acceptBytes(input, per_input)).@"error");
    }
    try expectRejected(&by_bytes, acceptBytes(17, 1), .full);
    // A refused input frees its room.
    try std.testing.expectEqual(@as(?Error, null), by_bytes.step(inputEvent(16, .refuse)).@"error");
    try std.testing.expectEqual(@as(?Error, null), by_bytes.step(acceptBytes(17, 1)).@"error");
}

test "events about inputs, attempts, and questions the state does not hold are stale" {
    var state: State = .{};
    try expectRejected(&state, admit(1), .stale);
    try expectRejected(&state, reviewed(1, 1, .status, 0), .stale);
    try expectRejected(&state, answer(1), .stale);
    try expectRejected(&state, .{ .turn = 1, .payload = .{ .dismiss = 301 } }, .stale);
    try expectRejected(&state, failed(1, 1, .timeout), .stale);
    try expectRejected(&state, take(1, .taken), .stale);
    try expectRejected(&state, inputEvent(1, .withdraw), .stale);
    _ = state.step(observe(3, 2));
    try expectRejected(&state, observe(4, 2), .stale);
    try expectRejected(&state, observe(4, 1), .stale);
}

test "an event in the wrong stage for its input is invalid and changes nothing" {
    var state: State = .{};
    _ = state.step(accept(1));
    try expectRejected(&state, take(1, .taken), .invalid);
    try expectRejected(&state, take(1, .confirmed), .invalid);
    _ = state.step(admit(1));
    try expectRejected(&state, admit(1), .invalid);
    try expectRejected(&state, inputEvent(1, .refuse), .invalid);
    // A reply that read facts newer than its consult carried, or that names
    // another input, does not belong to this attempt.
    try expectRejected(&state, reviewed(1, 1, .status, 1), .invalid);
    try expectRejected(&state, .{ .turn = 1, .input = 2, .payload = .{ .reviewed = .{ .attempt = 1, .intent = .status, .reply = 1, .revision = 0 } } }, .invalid);
    _ = state.step(reviewed(1, 1, .redirect, 0));
    _ = state.step(take(1, .taken));
    try expectRejected(&state, .{ .turn = 1, .input = 1, .payload = .{ .confirmed = .{ .request = 9 } } }, .invalid);
}

test "a dismissed question posts nothing, and a later answer to it is stale" {
    var state: State = .{};
    _ = state.step(accept(1));
    _ = state.step(admit(1));
    _ = state.step(reviewed(1, 1, .clarify, 0));
    _ = state.step(accept(2));
    const dismissed = state.step(.{ .turn = 1, .payload = .{ .dismiss = 301 } });
    try std.testing.expectEqual(@as(usize, 0), dismissed.effect_count);
    try expectRejected(&state, answer(1), .stale);
}

test "a cancel ends only the inputs of its turn and earlier" {
    var state: State = .{};
    _ = state.step(accept(1));
    _ = state.step(.{ .turn = 2, .input = 2, .payload = .{ .accept = .{ .text = 102, .bytes = 1 } } });
    const cancelled = state.step(turnEvent(1, .cancel));
    try std.testing.expectEqualDeep(@as([]const Effect, &.{.{ .cancel_owned = 1 }}), effectsOf(&cancelled));
    try expectRejected(&state, admit(1), .stale);
    try std.testing.expectEqualDeep(@as([]const Effect, &.{consult(2, 1, null, 0)}), effectsOf(&state.step(admit(2))));
}

test "an input still waiting for its reply when the turn ends stays and posts later" {
    var state: State = .{};
    _ = state.step(accept(1));
    _ = state.step(admit(1));
    try std.testing.expectEqual(@as(usize, 0), state.step(turnEvent(1, .finish)).effect_count);
    try std.testing.expectEqualDeep(@as([]const Effect, &.{ show(1), post(1) }), effectsOf(&state.step(reviewed(1, 1, .redirect, 0))));
}

test "a resume is refused from a second checkpoint, for a held id, or with a question out of place" {
    var state: State = .{};
    try std.testing.expectEqual(@as(?Error, null), state.step(restore(1, .checked, null)).@"error");
    var other = restore(2, .checked, null);
    other.payload.@"resume".checkpoint = 2;
    try expectRejected(&state, other, .invalid);
    try expectRejected(&state, restore(1, .checked, null), .invalid);
    try expectRejected(&state, restore(3, .asking, null), .invalid);
    var answered_without_question = restore(3, .checked, null);
    answered_without_question.payload.@"resume".answer = 9;
    try expectRejected(&state, answered_without_question, .invalid);
    var too_large = restore(3, .checked, null);
    too_large.payload.@"resume".bytes = max_message_bytes + 1;
    try expectRejected(&state, too_large, .too_large);
}

test "every event after a close is refused" {
    var state: State = .{};
    _ = state.step(accept(1));
    _ = state.step(turnEvent(1, .close));
    try expectRejected(&state, admit(1), .closed);
    try expectRejected(&state, turnEvent(1, .close), .closed);
    try expectRejected(&state, restore(2, .checked, null), .closed);
}

/// A random event about an id the stream already used, or the next one, so
/// streams hit live inputs, attempts, and questions often.
fn randomEvent(random: std.Random, next_input: *Id) Event {
    const id = random.intRangeAtMost(Id, 1, next_input.* + 1);
    const turn = random.intRangeAtMost(u64, 1, 2);
    return switch (random.uintLessThan(u8, 16)) {
        0, 1, 2 => blk: {
            next_input.* += 1;
            break :blk .{ .turn = turn, .input = next_input.*, .payload = .{ .accept = .{ .text = next_input.*, .bytes = random.intRangeAtMost(usize, 0, 40_000) } } };
        },
        3, 4 => admit(id),
        5 => inputEvent(id, .refuse),
        6 => inputEvent(id, .withdraw),
        7, 8 => reviewed(id, random.intRangeAtMost(Id, 1, next_input.* + 1), random.enumValue(Intent), 0),
        9 => .{ .turn = turn, .payload = .{ .answer = .{ .question = 300 + id, .answer = 1 } } },
        10 => .{ .turn = turn, .payload = .{ .dismiss = 300 + id } },
        11 => failed(id, random.intRangeAtMost(Id, 1, next_input.* + 1), random.enumValue(Reason)),
        12 => if (random.boolean()) take(id, .taken) else take(id, .confirmed),
        13 => observe(id, random.intRangeAtMost(u64, 0, 4)),
        14 => if (random.uintLessThan(u8, 4) == 0) turnEvent(turn, .cancel) else turnEvent(turn, .finish),
        else => .{ .turn = turn, .input = id, .payload = .{ .failed = .{ .reason = .storage } } },
    };
}

test "laws: a refused event changes nothing, a receipt comes first, an input posts once, and posts keep order" {
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();
    var seen_posts: usize = 0;
    var seen_asks: usize = 0;
    for (0..300) |_| {
        var state: State = .{};
        var next_input: Id = 0;
        var posted: [256]bool = @splat(false);
        for (0..80) |_| {
            const event = randomEvent(random, &next_input);
            const before = state;
            const decision = state.step(event);
            try std.testing.expect(decision.effect_count <= max_effects);
            if (decision.@"error" != null) {
                try std.testing.expectEqual(@as(usize, 0), decision.effect_count);
                try std.testing.expectEqualDeep(before, state);
                continue;
            }
            const effects = effectsOf(&decision);
            if (event.payload == .accept) try std.testing.expectEqualDeep(Effect{ .receipt = event.input.? }, effects[0]);
            for (effects) |effect| switch (effect) {
                .ask => seen_asks += 1,
                .post => |handed| {
                    seen_posts += 1;
                    try std.testing.expect(!posted[handed.input]);
                    posted[handed.input] = true;
                    // Nothing sent before a posted input still waits for its
                    // decision (`tests/tla/live_steering/LiveSteering.tla`
                    // OrderKept).
                    const order = orderOf(&state, handed.input).?;
                    for (state.slots) |slot| {
                        if (slot.phase == .unchecked or slot.phase == .consulting) {
                            try std.testing.expect(slot.order > order);
                        }
                    }
                },
                else => {},
            };
        }
    }
    // The streams reach the stages the laws are about.
    try std.testing.expect(seen_posts > 40);
    try std.testing.expect(seen_asks > 40);
}

fn orderOf(state: *const State, input: Id) ?u64 {
    for (state.slots) |slot| {
        if (slot.phase != .free and slot.input == input) return slot.order;
    }
    return null;
}

test "measured limits: a state and a decision stay small enough to keep one per conversation" {
    // Each conversation holds one State, and every step returns a Decision
    // by value on the caller's stack.
    try std.testing.expect(@sizeOf(State) <= 8 * 1024);
    try std.testing.expect(@sizeOf(Decision) <= 6 * 1024);
}
