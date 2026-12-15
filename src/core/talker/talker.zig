//! The Fast Talker's requests for live steering v2: one request of its own
//! for each message a person sends while the main agent works, answered from
//! a copy of the task's facts while the main model and its tools stay busy.
//!
//! Live steering decides when a request starts (`live_steering.zig`
//! `consult`), and the host hands it here as an `Ask` with the route the
//! person's settings chose (`src/core/config/fast_talker.zig` `resolve`).
//! `Attempts` runs each ask as its own `std.Io` task with its own deadline
//! and cancel flag, holds at most `max_attempts` at once, and reports each
//! outcome once through the host's `Sink`; `Report.event` turns it into the
//! live steering event.
//!
//! What a request sends, on any provider:
//!   - the route's model and effort, or no effort; never the safety
//!     reviewer's model, its `review_model` override, or a Token Pass model;
//!   - the session's credential, and its AI Gateway routing for a request
//!     beside the agent's (`GatewayRouting.apply` `.side`), so a strict
//!     provider list stays strict;
//!   - fixed instructions and one user message with the person's text and
//!     the facts (`request.zig`), never the session's history;
//!   - `ask_user_question` as its only tool.
//! The provider owns the wire, so a provider's own rules, such as which
//! efforts a model takes, stay in its adapter.
//!
//! What a reply may be (`reply.zig`): a status or redirect object, or one
//! `ask_user_question` call, which asks the person (`clarify`).
//!
//! Each attempt ends in one outcome: a reply; `malformed`; `unavailable` for
//! a route with no usable model, a refused or failed request, or a broken
//! connection; `timeout` past `attempt_timeout_ms`; `busy` when every slot
//! is held, cancelled attempts whose transport has not returned included; or
//! `cancelled`, which gives live steering no event. Live steering answers a
//! failure with one notice and one post of the original message, so no
//! attempt is sent again, and none moves to another model, provider, or
//! credential.
//!
//! `tests/tla/talker/TalkerAttempts.tla` models the attempts, and
//! `tests/tla/drivers/talker/driver.ts` walks this module and live steering
//! along it. Outside code imports only this file.

const std = @import("std");
const types = @import("../shared/types.zig");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const stream_provider = @import("../agent/stream_provider.zig");
const gateway_step = @import("../agent/runtime/gateway_step.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const model_provider = @import("../config/model_provider.zig");
const talker_settings = @import("../config/fast_talker.zig");
const task_snapshot = @import("../task_snapshot/task_snapshot.zig");
const live_steering = @import("../live_steering/live_steering.zig");
const tools = @import("../../builtins/tools.zig");
const reply = @import("reply.zig");
const request = @import("request.zig");

/// Fake transports for Talker tests on every provider.
pub const fixtures = @import("fixtures.zig");

const Allocator = std.mem.Allocator;

pub const Reply = reply.Reply;

/// Attempts out at once: as many as live steering consults.
pub const max_attempts = live_steering.max_talker_requests;
/// How long one attempt may take, from its start to its reply.
pub const attempt_timeout_ms: u64 = 20_000;
/// The reply's length cap, reasoning included where a provider counts it.
pub const max_output_tokens: u32 = 1024;

/// What every attempt of one conversation sends with. Borrowed: it must
/// outlive every attempt that uses it.
pub const Session = struct {
    provider: stream_provider.Provider,
    /// The active provider, whose AI Gateway routing a request takes.
    provider_id: model_provider.ProviderId,
    credential: types.CredentialLease,
    session_id: ?[]const u8 = null,
    provider_order: []const []const u8 = &.{},
    provider_strict: bool = false,
};

/// One consult of live steering. Borrowed for the call that takes it.
pub const Ask = struct {
    turn: u64,
    input: live_steering.Id,
    attempt: live_steering.Id,
    /// The facts revision of the consult.
    revision: u64,
    text: []const u8,
    snapshot: ?*const task_snapshot.Snapshot = null,
    route: talker_settings.Route,
};

pub const Outcome = union(enum) {
    reply: Reply,
    failed: live_steering.Reason,
    /// The host cancelled the attempt before its outcome came.
    cancelled,
};

pub const Report = struct {
    turn: u64,
    input: live_steering.Id,
    attempt: live_steering.Id,
    /// The facts revision the request carried, never a newer one.
    revision: u64,
    outcome: Outcome,
    /// What the provider counted for the reply, zero without one. A reply
    /// that came after a cancel still counts, since the provider billed it.
    usage: types.Usage = .{},

    /// Frees the reply's text, which the attempts' allocator owns.
    pub fn deinit(self: *Report, alloc: Allocator) void {
        switch (self.outcome) {
            .reply => |*value| value.deinit(alloc),
            .failed, .cancelled => {},
        }
    }

    /// The live steering event for the report, or null for a cancelled
    /// attempt. `reply_id` names the reply text the host keeps; a failure
    /// ignores it.
    pub fn event(self: *const Report, reply_id: live_steering.Id) ?live_steering.Event {
        return .{ .turn = self.turn, .input = self.input, .payload = switch (self.outcome) {
            .reply => |value| .{ .reviewed = .{
                .attempt = self.attempt,
                .intent = value.intent,
                .reply = reply_id,
                .revision = self.revision,
            } },
            .failed => |reason| .{ .failed = .{ .attempt = self.attempt, .reason = reason } },
            .cancelled => return null,
        } };
    }
};

fn failure(ask: Ask, reason: live_steering.Reason) Report {
    return .{
        .turn = ask.turn,
        .input = ask.input,
        .attempt = ask.attempt,
        .revision = ask.revision,
        .outcome = .{ .failed = reason },
    };
}

const ask_tools = [_]@TypeOf(tools.ask_user_question.model_schema){tools.ask_user_question.model_schema};

/// Sends one attempt and waits for its outcome, at most
/// `attempt_timeout_ms`. The outcome is `cancelled` when `cancel_flag` was
/// set before it came. The caller owns the report.
pub fn run(alloc: Allocator, session: Session, ask: Ask, cancel_flag: *std.atomic.Value(bool)) Allocator.Error!Report {
    var report = failure(ask, .unavailable);
    const ready = switch (ask.route) {
        .ready => |ready| ready,
        .fallback => return report,
    };
    if (cancel_flag.load(.seq_cst)) {
        report.outcome = .cancelled;
        return report;
    }
    const message = try request.userMessage(alloc, ask.input, ask.text, ask.revision, ask.snapshot);
    defer alloc.free(message);
    const instructions = [_]types.ChatMessage{.{ .role = .system, .content = request.instructions }};
    const messages = [_]types.ChatMessage{.{ .role = .user, .content = message }};
    const deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = .awake,
        .raw = .fromMilliseconds(attempt_timeout_ms),
    });
    var delivery = stream_provider.DeliveryCertainty.init();
    var evidence: stream_provider.AttemptEvidence = .{};
    var events_context: u8 = 0;
    const routing = model_capabilities.GatewayRouting.on(session.provider_id, session.provider_order, session.provider_strict);
    var result = gateway_step.streamModelCompletion(session.provider, alloc, .{
        .purpose = .auxiliary,
        .credential = session.credential,
        .session_id = session.session_id,
        .model = ready.model,
        .retry_count = 1,
        .instructions = &instructions,
        .messages = &messages,
        .tools = .{ .additional_functions = &ask_tools },
        .tool_choice = .auto,
        .provider_options = routing.apply(.{ .reasoning = ready.effort }, .side),
        .max_output_tokens = max_output_tokens,
        .budget = .{ .cancel_flag = cancel_flag, .deadline = deadline },
        .deadline = deadline,
        .trace_ctx = .{},
        // One byte past the longest reply object, so a longer one stays malformed.
        .content_capture_limit = reply.max_reply_json_bytes + 1,
        .delivery = &delivery,
        .attempt_evidence = &evidence,
        .events = .{ .context = &events_context, .emit_fn = ignoreEvent },
        .cancel_flag = cancel_flag,
    }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        report.outcome = if (cancel_flag.load(.seq_cst) or err == error.Cancelled or err == error.Canceled)
            .cancelled
        else
            .{ .failed = if (err == error.Timeout) .timeout else .unavailable };
        trace(report, @errorName(err));
        return report;
    };
    defer result.deinit(alloc);
    switch (result) {
        .failed => |failed| {
            if (cancel_flag.load(.seq_cst)) report.outcome = .cancelled;
            trace(report, @tagName(failed.kind));
        },
        .completed => |completed| {
            report.usage = completed.completion.usage;
            report.outcome = if (cancel_flag.load(.seq_cst))
                .cancelled
            else if (try reply.decode(alloc, completed.completion)) |value|
                .{ .reply = value }
            else
                .{ .failed = .malformed };
            trace(report, "completed");
        },
    }
    return report;
}

fn ignoreEvent(_: *anyopaque, _: stream_provider.Event) void {}

/// Traces how an attempt ended: its ids, outcome, and cause, never its text.
fn trace(report: Report, cause: []const u8) void {
    const outcome = switch (report.outcome) {
        .reply => |value| @tagName(value.intent),
        .failed => |reason| @tagName(reason),
        .cancelled => "cancelled",
    };
    debug_trace.logf("talker", "event=attempt_end input={d} attempt={d} outcome={s} cause={s}", .{ report.input, report.attempt, outcome, cause });
}

/// Takes each attempt's report, on the attempt's task: one for each attempt
/// that started, a cancelled one included, after its slot is free. The sink
/// owns the report and frees it with `Report.deinit` and the attempts'
/// allocator. It may start another attempt.
pub const Sink = struct {
    context: *anyopaque,
    report_fn: *const fn (context: *anyopaque, report: Report) void,
};

/// The Talker attempts of one conversation, each its own task. Every method
/// returns without waiting for a provider, so a host calls them from its
/// input path (RULES.md R2.1). `destroy` cancels every attempt and waits for
/// each task to end (R3.9).
pub const Attempts = struct {
    alloc: Allocator,
    io: std.Io,
    session: Session,
    sink: Sink,
    group: std.Io.Group = .init,
    mutex: std.Io.Mutex = .init,
    slots: [max_attempts]Slot = @splat(.{}),
    /// `destroy` began, so no attempt starts.
    closing: bool = false,

    /// The caller owns the result and frees it with `destroy`. `alloc` must
    /// be safe to use from several threads.
    pub fn create(alloc: Allocator, io: std.Io, session: Session, sink: Sink) Allocator.Error!*Attempts {
        const self = try alloc.create(Attempts);
        self.* = .{ .alloc = alloc, .io = io, .session = session, .sink = sink };
        return self;
    }

    pub fn destroy(self: *Attempts) void {
        self.mutex.lockUncancelable(self.io);
        self.closing = true;
        for (&self.slots) |*slot| slot.cancel_flag.store(true, .seq_cst);
        self.mutex.unlock(self.io);
        self.group.cancel(self.io);
        self.alloc.destroy(self);
    }

    /// Starts `ask` as its own task and returns null; its report reaches the
    /// sink. Returns the failure at once, with no request, for a route with
    /// no usable model, when every slot is held, or when no task can start,
    /// such as once `destroy` began. The caller owns that report.
    pub fn start(self: *Attempts, ask: Ask) Allocator.Error!?Report {
        const ready = switch (ask.route) {
            .ready => |ready| ready,
            .fallback => return failure(ask, .unavailable),
        };
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closing) return failure(ask, .unavailable);
        const slot = self.freeSlot() orelse return failure(ask, .busy);
        try slot.take(self.alloc, ask, ready);
        self.group.concurrent(self.io, runSlot, .{ self, slot }) catch {
            slot.release(self.alloc);
            return failure(ask, .unavailable);
        };
        return null;
    }

    /// Cancels one attempt; the others go on. Its report says `cancelled`
    /// once its transport returns and its slot is free.
    pub fn cancel(self: *Attempts, attempt: live_steering.Id) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (&self.slots) |*slot| {
            if (slot.running and slot.attempt == attempt) slot.cancel_flag.store(true, .seq_cst);
        }
    }

    /// Cancels the attempts of `turn` and every earlier turn, as live
    /// steering's `cancel_owned` asks.
    pub fn cancelTurn(self: *Attempts, turn: u64) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (&self.slots) |*slot| {
            if (slot.running and slot.turn <= turn) slot.cancel_flag.store(true, .seq_cst);
        }
    }

    fn freeSlot(self: *Attempts) ?*Slot {
        for (&self.slots) |*slot| if (!slot.running) return slot;
        return null;
    }

    fn runSlot(self: *Attempts, slot: *Slot) void {
        const ask = slot.asked();
        var report = run(self.alloc, self.session, ask, &slot.cancel_flag) catch failure(ask, .unavailable);
        self.mutex.lockUncancelable(self.io);
        // A cancel after this point finds the slot free: live steering has
        // already forgotten the input, so it refuses the report as stale.
        if (slot.cancel_flag.load(.seq_cst) and report.outcome != .cancelled) {
            report.deinit(self.alloc);
            report.outcome = .cancelled;
        }
        slot.release(self.alloc);
        self.mutex.unlock(self.io);
        self.sink.report_fn(self.sink.context, report);
    }
};

/// One attempt's copy of its ask, owned while it runs.
const Slot = struct {
    running: bool = false,
    turn: u64 = 0,
    input: live_steering.Id = 0,
    attempt: live_steering.Id = 0,
    revision: u64 = 0,
    text: []u8 = &.{},
    model: []u8 = &.{},
    effort: ?types.ReasoningEffort = null,
    snapshot: ?*task_snapshot.Snapshot = null,
    cancel_flag: std.atomic.Value(bool) = .init(false),

    fn take(self: *Slot, alloc: Allocator, ask: Ask, ready: talker_settings.Ready) Allocator.Error!void {
        const text = try alloc.dupe(u8, ask.text);
        errdefer alloc.free(text);
        const model = try alloc.dupe(u8, ready.model);
        errdefer alloc.free(model);
        const snapshot: ?*task_snapshot.Snapshot = if (ask.snapshot) |facts| copy: {
            const owned = try alloc.create(task_snapshot.Snapshot);
            owned.* = facts.*;
            break :copy owned;
        } else null;
        self.* = .{
            .running = true,
            .turn = ask.turn,
            .input = ask.input,
            .attempt = ask.attempt,
            .revision = ask.revision,
            .text = text,
            .model = model,
            .effort = ready.effort,
            .snapshot = snapshot,
        };
    }

    fn asked(self: *const Slot) Ask {
        return .{
            .turn = self.turn,
            .input = self.input,
            .attempt = self.attempt,
            .revision = self.revision,
            .text = self.text,
            .snapshot = self.snapshot,
            .route = .{ .ready = .{ .model = self.model, .effort = self.effort } },
        };
    }

    fn release(self: *Slot, alloc: Allocator) void {
        alloc.free(self.text);
        alloc.free(self.model);
        if (self.snapshot) |facts| alloc.destroy(facts);
        self.* = .{};
    }
};

const testing = std.testing;
const effort = types.ReasoningEffort.literal;

const test_lease: types.CredentialLease = .{ .direct = .{
    .secret_bytes = "test-key",
    .source = .ai_gateway_api_key,
    .tenant_context = "team-example",
} };

/// Takes the reports a test's attempts send, and wakes the test on each.
const Collector = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    reports: [8]Report = undefined,
    count: usize = 0,

    fn sink(self: *Collector) Sink {
        return .{ .context = self, .report_fn = take };
    }

    fn take(context: *anyopaque, report: Report) void {
        const self: *Collector = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.reports[self.count] = report;
        self.count += 1;
        self.changed.broadcast(self.io);
    }

    /// Waits until `count` reports came, and returns them.
    fn waitFor(self: *Collector, count: usize) []Report {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (self.count < count) self.changed.waitUncancelable(self.io, &self.mutex);
        return self.reports[0..self.count];
    }

    fn deinit(self: *Collector, alloc: Allocator) void {
        for (self.reports[0..self.count]) |*report| report.deinit(alloc);
    }
};

fn testAsk(input: live_steering.Id, model: []const u8, chosen: ?types.ReasoningEffort) Ask {
    return .{
        .turn = 1,
        .input = input,
        .attempt = input,
        .revision = 0,
        .text = "Use Postgres instead.",
        .route = .{ .ready = .{ .model = model, .effort = chosen } },
    };
}

fn testSession(transport: *fixtures.FakeTransport, order: []const []const u8, strict: bool) Session {
    return .{
        .provider = transport.provider(),
        .provider_id = .gateway,
        .credential = test_lease,
        .session_id = "session-1",
        .provider_order = order,
        .provider_strict = strict,
    };
}

fn expectStarted(immediate: ?Report) !void {
    if (immediate) |report| {
        std.debug.print("started with an immediate {any}\n", .{report.outcome});
        return error.TestExpectedStart;
    }
}

fn reportOf(reports: []const Report, input: live_steering.Id) !*const Report {
    for (reports) |*report| if (report.input == input) return report;
    return error.TestReportMissing;
}

test "each ask sends a request of its own with the Talker's model, effort, routing, and account" {
    const alloc = testing.allocator;
    var transport = fixtures.FakeTransport.init(alloc, testing.io);
    defer transport.deinit();
    // The AI Gateway's own serializer writes the body each request would send.
    transport.build_fn = @import("../../builtins/gateway.zig").agent_stream_provider.build_request_fn.?;
    transport.answer(1, fixtures.answers.status);
    transport.answer(2, fixtures.answers.redirect);
    var collector: Collector = .{ .io = testing.io };
    defer collector.deinit(alloc);
    const order = [_][]const u8{"azure"};
    const attempts = try Attempts.create(alloc, testing.io, testSession(&transport, &order, true), collector.sink());
    defer attempts.destroy();

    // A model a Token Pass team could pay for: the request keeps it.
    try expectStarted(try attempts.start(testAsk(1, "zai/glm-5.3", effort("minimal"))));
    try expectStarted(try attempts.start(testAsk(2, "zai/glm-5.3", null)));
    const reports = collector.waitFor(2);

    const seen = transport.requests();
    try testing.expectEqual(@as(usize, 2), seen.len);
    for (seen) |*request_seen| {
        try testing.expectEqualStrings("zai/glm-5.3", request_seen.model);
        try testing.expectEqualDeep(@as([]const []const u8, &order), request_seen.provider_order);
        try testing.expect(request_seen.provider_strict);
        try testing.expectEqual(@as(usize, 1), request_seen.toolNames().len);
        try testing.expectEqualStrings("ask_user_question", request_seen.toolNames()[0]);
        try testing.expectEqual(types.ToolChoice.auto, request_seen.tool_choice);
        try testing.expectEqual(@as(?u32, max_output_tokens), request_seen.max_output_tokens);
        try testing.expect(request_seen.has_deadline);
        try testing.expectEqualStrings("test-key", request_seen.secret.?);
        try testing.expectEqualStrings("team-example", request_seen.tenant.?);
        try testing.expectEqualStrings("session-1", request_seen.session_id.?);
        try testing.expectEqualStrings(request.instructions, request_seen.instructions);
        const wire = request_seen.wire.?;
        try testing.expect(std.mem.find(u8, wire, "\"only\":[\"azure\"]") != null);
        try testing.expect(std.mem.find(u8, wire, "\"name\":\"ask_user_question\"") != null);
        try testing.expect(std.mem.find(u8, wire, "permission_decision") == null);
        try testing.expect(std.mem.find(u8, wire, "\"tool_choice\"") == null or std.mem.find(u8, wire, "\"required\"") == null);
    }
    // Each request carries its own input, and the effort its route chose.
    for (seen) |*request_seen| {
        if (request_seen.input == 1) {
            try testing.expectEqualStrings("minimal", request_seen.effort.?.label());
            try testing.expect(std.mem.find(u8, request_seen.wire.?, "\"reasoning\":\"minimal\"") != null);
            try testing.expect(std.mem.startsWith(u8, request_seen.message, "{\"input\":1,\"text\":\"Use Postgres instead.\""));
        } else {
            try testing.expectEqual(@as(?types.ReasoningEffort, null), request_seen.effort);
            try testing.expect(std.mem.find(u8, request_seen.wire.?, "\"reasoning\"") == null);
        }
    }
    const status = try reportOf(reports, 1);
    try testing.expectEqual(live_steering.Intent.status, status.outcome.reply.intent);
    try testing.expectEqualStrings("It's still running.", status.outcome.reply.text);
    try testing.expectEqual(fixtures.sample_usage.output_tokens, status.usage.output_tokens);
    try testing.expectEqual(live_steering.Intent.redirect, (try reportOf(reports, 2)).outcome.reply.intent);
}

test "a request off a strict list sends no list, as every request beside the agent's" {
    const alloc = testing.allocator;
    var transport = fixtures.FakeTransport.init(alloc, testing.io);
    defer transport.deinit();
    transport.answer(1, fixtures.answers.status);
    var collector: Collector = .{ .io = testing.io };
    defer collector.deinit(alloc);
    const order = [_][]const u8{"azure"};
    const attempts = try Attempts.create(alloc, testing.io, testSession(&transport, &order, false), collector.sink());
    defer attempts.destroy();
    try expectStarted(try attempts.start(testAsk(1, "openai/gpt-6-mini", null)));
    _ = collector.waitFor(1);
    const seen = transport.requests()[0];
    try testing.expectEqual(@as(usize, 0), seen.provider_order.len);
    try testing.expect(!seen.provider_strict);
}

test "a held first reply never holds back the next attempt" {
    const alloc = testing.allocator;
    var transport = fixtures.FakeTransport.init(alloc, testing.io);
    defer transport.deinit();
    var collector: Collector = .{ .io = testing.io };
    defer collector.deinit(alloc);
    const attempts = try Attempts.create(alloc, testing.io, testSession(&transport, &.{}, false), collector.sink());
    defer attempts.destroy();

    try expectStarted(try attempts.start(testAsk(1, "talker/model", null)));
    transport.waitHeld(1);
    transport.answer(2, fixtures.answers.status);
    try expectStarted(try attempts.start(testAsk(2, "talker/model", null)));
    // Input 2's reply comes while input 1's request still waits.
    const first = collector.waitFor(1);
    try testing.expectEqual(@as(live_steering.Id, 2), first[0].input);

    transport.answer(1, fixtures.answers.redirect);
    const both = collector.waitFor(2);
    try testing.expectEqual(@as(live_steering.Id, 1), both[1].input);
    try testing.expectEqual(live_steering.Intent.redirect, both[1].outcome.reply.intent);
}

test "a failed attempt leads live steering to one notice and one post, and a late reply to nothing" {
    const alloc = testing.allocator;
    var transport = fixtures.FakeTransport.init(alloc, testing.io);
    defer transport.deinit();
    var collector: Collector = .{ .io = testing.io };
    defer collector.deinit(alloc);
    const attempts = try Attempts.create(alloc, testing.io, testSession(&transport, &.{}, false), collector.sink());
    defer attempts.destroy();

    var state: live_steering.State = .{};
    _ = state.step(.{ .turn = 1, .input = 1, .payload = .{ .accept = .{ .text = 101, .bytes = 21 } } });
    const consulted = state.step(.{ .turn = 1, .input = 1, .payload = .{ .admit = .{ .route = 1 } } });
    const consult = consulted.effects[0].consult;
    try expectStarted(try attempts.start(.{
        .turn = 1,
        .input = consult.input,
        .attempt = consult.attempt,
        .revision = consult.revision,
        .text = "Use Postgres instead.",
        .route = .{ .ready = .{ .model = "talker/model", .effort = null } },
    }));
    transport.answer(1, fixtures.answers.timeout);
    const reports = collector.waitFor(1);
    try testing.expectEqual(Outcome{ .failed = .timeout }, reports[0].outcome);

    const decided = state.step(reports[0].event(0).?);
    try testing.expectEqual(@as(?live_steering.Error, null), decided.@"error");
    try testing.expectEqual(@as(usize, 2), decided.effect_count);
    try testing.expectEqual(live_steering.Reason.timeout, decided.effects[0].notice.reason);
    try testing.expectEqual(@as(live_steering.Id, 1), decided.effects[1].post.input);

    // A reply that comes after the failure changes nothing.
    var late: Report = .{ .turn = 1, .input = 1, .attempt = consult.attempt, .revision = 0, .outcome = .{ .reply = .{ .intent = .redirect, .text = &.{} } } };
    try testing.expectEqual(@as(?live_steering.Error, .stale), state.step(late.event(201).?).@"error");
    _ = &late;
}

test "every failure kind reports once, counts a reply's usage, and sends nothing for a fallback route" {
    const alloc = testing.allocator;
    var transport = fixtures.FakeTransport.init(alloc, testing.io);
    defer transport.deinit();
    var collector: Collector = .{ .io = testing.io };
    defer collector.deinit(alloc);
    const attempts = try Attempts.create(alloc, testing.io, testSession(&transport, &.{}, false), collector.sink());
    defer attempts.destroy();

    const cases = [_]struct { answer: fixtures.Answer, outcome: live_steering.Reason, usage: bool }{
        .{ .answer = fixtures.answers.bad, .outcome = .malformed, .usage = true },
        .{ .answer = fixtures.answers.other_tool, .outcome = .malformed, .usage = true },
        .{ .answer = fixtures.answers.unavailable, .outcome = .unavailable, .usage = false },
        .{ .answer = .{ .send_error = error.ConnectionResetByPeer }, .outcome = .unavailable, .usage = false },
    };
    for (cases, 1..) |case, input| {
        transport.answer(input, case.answer);
        try expectStarted(try attempts.start(testAsk(input, "talker/model", null)));
        const reports = collector.waitFor(input);
        const report = reports[input - 1];
        try testing.expectEqual(Outcome{ .failed = case.outcome }, report.outcome);
        try testing.expectEqual(case.usage, (report.usage.output_tokens orelse 0) > 0);
    }

    var fallback = testAsk(9, "unused", null);
    fallback.route = .fallback;
    const immediate = (try attempts.start(fallback)).?;
    try testing.expectEqual(Outcome{ .failed = .unavailable }, immediate.outcome);
    try testing.expectEqual(@as(usize, cases.len), transport.requests().len);
}

test "a cancelled attempt holds its slot until its transport returns, then reports only that it was cancelled" {
    const alloc = testing.allocator;
    var transport = fixtures.FakeTransport.init(alloc, testing.io);
    defer transport.deinit();
    var collector: Collector = .{ .io = testing.io };
    defer collector.deinit(alloc);
    const attempts = try Attempts.create(alloc, testing.io, testSession(&transport, &.{}, false), collector.sink());
    defer attempts.destroy();

    for (1..max_attempts + 1) |input| {
        try expectStarted(try attempts.start(testAsk(input, "talker/model", null)));
        transport.waitHeld(input);
    }
    attempts.cancel(1);
    // Every slot is still held, the cancelled one included: busy, at once.
    const busy = (try attempts.start(testAsk(max_attempts + 1, "talker/model", null))).?;
    try testing.expectEqual(Outcome{ .failed = .busy }, busy.outcome);

    // The cancelled attempt's reply never reaches live steering, but the
    // provider billed it, so its usage still counts.
    for (1..max_attempts + 1) |input| transport.answer(input, fixtures.answers.status);
    const reports = collector.waitFor(max_attempts);
    const cancelled = try reportOf(reports, 1);
    try testing.expectEqual(Outcome.cancelled, cancelled.outcome);
    try testing.expectEqual(@as(?live_steering.Event, null), cancelled.event(0));
    try testing.expectEqual(fixtures.sample_usage.output_tokens, cancelled.usage.output_tokens);
    for (2..max_attempts + 1) |input| {
        try testing.expectEqual(live_steering.Intent.status, (try reportOf(reports, input)).outcome.reply.intent);
    }
    // Its slot is free again.
    transport.answer(max_attempts + 2, fixtures.answers.status);
    try expectStarted(try attempts.start(testAsk(max_attempts + 2, "talker/model", null)));
    _ = collector.waitFor(max_attempts + 1);
}

test "a turn's cancel stops its attempts, and destroy waits for every task" {
    const alloc = testing.allocator;
    var transport = fixtures.FakeTransport.init(alloc, testing.io);
    defer transport.deinit();
    var collector: Collector = .{ .io = testing.io };
    defer collector.deinit(alloc);
    const attempts = try Attempts.create(alloc, testing.io, testSession(&transport, &.{}, false), collector.sink());

    var later = testAsk(2, "talker/model", null);
    later.turn = 2;
    try expectStarted(try attempts.start(testAsk(1, "talker/model", null)));
    try expectStarted(try attempts.start(later));
    transport.waitHeld(1);
    transport.waitHeld(2);
    attempts.cancelTurn(1);
    transport.answer(1, fixtures.answers.status);
    transport.answer(2, fixtures.answers.status);
    const reports = collector.waitFor(2);
    try testing.expectEqual(Outcome.cancelled, (try reportOf(reports, 1)).outcome);
    try testing.expectEqual(live_steering.Intent.status, (try reportOf(reports, 2)).outcome.reply.intent);
    // A held request ends when its owner goes, and reports it was cancelled.
    try expectStarted(try attempts.start(testAsk(3, "talker/model", null)));
    transport.waitHeld(3);
    attempts.destroy();
    try testing.expectEqual(@as(usize, 3), collector.count);
    try testing.expectEqual(Outcome.cancelled, collector.reports[2].outcome);
}

test "a sink that starts an attempt while its owner goes gets a refusal at once" {
    const alloc = testing.allocator;
    var transport = fixtures.FakeTransport.init(alloc, testing.io);
    defer transport.deinit();
    const Restarter = struct {
        attempts: ?*Attempts = null,
        refused: ?Outcome = null,

        fn take(context: *anyopaque, report_value: Report) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            var report = report_value;
            report.deinit(testing.allocator);
            const immediate = self.attempts.?.start(testAsk(2, "talker/model", null)) catch return;
            if (immediate) |refusal| self.refused = refusal.outcome;
        }
    };
    var restarter: Restarter = .{};
    const attempts = try Attempts.create(alloc, testing.io, testSession(&transport, &.{}, false), .{ .context = &restarter, .report_fn = Restarter.take });
    restarter.attempts = attempts;
    try expectStarted(try attempts.start(testAsk(1, "talker/model", null)));
    transport.waitHeld(1);
    attempts.destroy();
    try testing.expectEqual(@as(?Outcome, .{ .failed = .unavailable }), restarter.refused);
    try testing.expectEqual(@as(usize, 1), transport.requests().len);
}
