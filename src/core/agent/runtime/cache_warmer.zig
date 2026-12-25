//! Keeps one conversation's Claude prompt cache entry alive: holds a copy of
//! the last real request, wakes when the planner in `cache_warming.zig` says
//! to, and sends each ping, the same request with a one-token reply, from its
//! own `std.Io` task. The conversation's `SessionRuntime` owns it; the agent loop
//! arms it after each completed request and disarms it before each send.
//!
//! Pings are best effort. A ping that fails or writes the entry instead of
//! reading it stops warming until the next real request. Their usage is held
//! here until the agent loop records it with the next request, and is traced
//! when the conversation closes first.

const std = @import("std");
const builtin = @import("builtin");
const cache_warming = @import("cache_warming.zig");
const gateway_step = @import("gateway_step.zig");
const auth_runtime = @import("../../auth/auth_runtime.zig");
const agent_stream_provider = @import("../stream_provider.zig");
const types = @import("../../shared/types.zig");
const io_mod = @import("../../shared/io.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const input_loop_guard = @import("../../shared/input_loop_guard.zig");

const Allocator = std.mem.Allocator;

/// The request to keep warm. Borrowed for the call; `arm` copies it.
const ArmInput = struct {
    provider: agent_stream_provider.Provider,
    model: []const u8,
    session_id: ?[]const u8,
    /// The agent that sent the request, so each ping names the same one.
    agent_trace: agent_stream_provider.AgentTrace,
    /// The chat whose request it was, which each ping's trace record carries.
    trace_chat: u64 = 0,
    /// The exact body the request sent.
    body: []const u8,
    api_key: []const u8,
    credential_source: ?types.CredentialSource,
    account_id: ?[]const u8,
    gateway_team: ?[]const u8,
    /// When the request started; the provider keeps the entry for its
    /// lifetime from then.
    started_ms: i64,
    /// `SessionRuntime.warmingEpoch` when the turn was snapshotted.
    epoch: u64 = 0,
};

/// One armed request, owned by the warmer.
const Snapshot = struct {
    provider: agent_stream_provider.Provider,
    model: []u8,
    session_id: ?[]u8,
    trace_kind: agent_stream_provider.AgentTrace.Kind,
    parent_session_id: ?[]u8,
    trace_chat: u64,
    ping_body: []u8,
    api_key: []u8,
    credential_source: ?types.CredentialSource,
    account_id: ?[]u8,
    gateway_team: ?[]u8,
    /// Set by `invalidate(..., true)` or `stop()` to abort this snapshot's
    /// in-flight ping without freeing the warmer or blocking later epochs.
    cancel: std.atomic.Value(bool) = .init(false),

    fn create(alloc: Allocator, input: ArmInput) !*Snapshot {
        const ping_body = try pingBody(alloc, input.body) orelse return error.NoReplyLimit;
        errdefer alloc.free(ping_body);
        const model = try alloc.dupe(u8, input.model);
        errdefer alloc.free(model);
        const session_id = if (input.session_id) |value| try alloc.dupe(u8, value) else null;
        errdefer if (session_id) |value| alloc.free(value);
        const parent_session_id = if (input.agent_trace.parent_session_id) |value| try alloc.dupe(u8, value) else null;
        errdefer if (parent_session_id) |value| alloc.free(value);
        const api_key = try alloc.dupe(u8, input.api_key);
        errdefer {
            std.crypto.secureZero(u8, api_key);
            alloc.free(api_key);
        }
        const account_id = if (input.account_id) |value| try alloc.dupe(u8, value) else null;
        errdefer if (account_id) |value| alloc.free(value);
        const gateway_team = if (input.gateway_team) |value| try alloc.dupe(u8, value) else null;
        errdefer if (gateway_team) |value| alloc.free(value);
        const snapshot = try alloc.create(Snapshot);
        snapshot.* = .{
            .provider = input.provider,
            .model = model,
            .session_id = session_id,
            .trace_kind = input.agent_trace.kind,
            .parent_session_id = parent_session_id,
            .trace_chat = input.trace_chat,
            .ping_body = ping_body,
            .api_key = api_key,
            .credential_source = input.credential_source,
            .account_id = account_id,
            .gateway_team = gateway_team,
        };
        return snapshot;
    }

    fn destroy(self: *Snapshot, alloc: Allocator) void {
        alloc.free(self.model);
        if (self.session_id) |value| alloc.free(value);
        if (self.parent_session_id) |value| alloc.free(value);
        alloc.free(self.ping_body);
        std.crypto.secureZero(u8, self.api_key);
        alloc.free(self.api_key);
        if (self.account_id) |value| alloc.free(value);
        if (self.gateway_team) |value| alloc.free(value);
        alloc.destroy(self);
    }
};

/// Pings run on the warmer's own concurrent task, so a build without threads,
/// such as libfx's WebAssembly core, keeps nothing warm.
const threads = !builtin.single_threaded;

/// The longest a ping may take before it counts as failed, which stops
/// warming. A ping reads a cached prefix and writes one token, but on a
/// conversation of several hundred thousand tokens the provider can take
/// 10 to 15 seconds or more to answer it. The deadline stays far below the
/// 270-second interval, so a slow ping still answers before the next is due
/// (`tests/tla/cache_warming/CacheWarming.tla` NoDeadlineOnLivePing).
const max_ping_ms: i64 = 60_000;

/// How long the process's end waits for the tasks of warmers that agents'
/// closes left (`finishLeftForExit`).
const exit_wait_ms: i64 = 2_000;

pub const Warmer = struct {
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    task: ?std.Io.Future(void) = null,
    closing: bool = false,
    timing: cache_warming.Timing,
    state: cache_warming.State = .{},
    plan: cache_warming.Plan = .idle,
    /// The request the planner holds.
    armed: ?*Snapshot = null,
    /// The request the ping on the wire was built from; it stays alive
    /// until the ping returns even if a newer arm replaced it.
    sending: ?*Snapshot = null,
    /// Ping usage the agent loop has not recorded yet.
    usage: ?types.Usage = null,
    /// Set by the task as its last step, so its await returns at once.
    finished: std.atomic.Value(bool) = .init(false),
    done: std.Io.Event = .unset,
    /// Test-only: set under `mutex` just before `taskMain` waits for the next ping.
    test_waiting: if (builtin.is_test) std.Io.Event else void = if (builtin.is_test) .unset else {},
    /// The next warmer in `left_warmers`, while this one is there.
    left_next: ?*Warmer = null,

    /// Uses c_allocator: the warmer and its task outlive any caller scope.
    pub fn create() !*Warmer {
        return createWithEpoch(0);
    }

    /// Creates a warmer initialized at `epoch` so invalidations recorded before
    /// first use are preserved.
    pub fn createWithEpoch(epoch: u64) !*Warmer {
        freeLeftWarmersDone();
        const warmer = try std.heap.c_allocator.create(Warmer);
        warmer.* = .{
            .timing = timingFromEnvironment(),
            .state = .{ .epoch = epoch },
        };
        return warmer;
    }

    /// Cancels the ping on the wire, awaits the task, and frees everything.
    /// Off the input loop only: an agent's close there calls `leave`.
    pub fn destroy(self: *Warmer) void {
        self.stop();
        if (self.task) |*task| task.await(io_mod.getIo());
        self.free();
    }

    /// An agent's close on the input loop: stops warming as `destroy` does,
    /// but never waits for the task (RULES.md H3). The ping on the wire is
    /// cancelled, and no ping starts after this returns, since the task
    /// decides each ping under the mutex where `closing` is now set. A task
    /// that has not ended joins `left_warmers`, owned there until the next
    /// warmer's start frees it once it ended, or the process's end awaits it
    /// (`finishLeftForExit`), so none is detached (RULES D7).
    pub fn leave(self: *Warmer) void {
        self.stop();
        if (self.task == null) return self.free();
        if (self.finished.load(.acquire)) return self.awaitFinished();
        const io = io_mod.getIo();
        left_warmers.mutex.lockUncancelable(io);
        defer left_warmers.mutex.unlock(io);
        self.left_next = left_warmers.first;
        left_warmers.first = self;
    }

    /// Ends warming: the task stops before its next ping, and the ping on
    /// the wire is cancelled.
    fn stop(self: *Warmer) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.closing = true;
        if (self.sending) |sending| sending.cancel.store(true, .release);
        self.changed.broadcast(io);
    }

    /// Awaits a task that has ended, which returns at once, and frees the
    /// warmer.
    fn awaitFinished(self: *Warmer) void {
        const finished_wait = input_loop_guard.beginFinishedWait(self.finished.load(.acquire));
        if (self.task) |*task| task.await(io_mod.getIo());
        finished_wait.end();
        self.free();
    }

    fn free(self: *Warmer) void {
        const alloc = std.heap.c_allocator;
        if (self.armed) |snapshot| snapshot.destroy(alloc);
        if (self.usage) |usage| {
            debug_trace.logf("cache_warming", "event=usage_dropped reason=closed read={d} write={d} output={d}", .{
                usage.cache_read_tokens orelse 0, usage.cache_write_tokens orelse 0, usage.output_tokens orelse 0,
            });
        }
        alloc.destroy(self);
    }

    /// Keeps the entry `input` touched warm. Copies `input`; a request the
    /// warmer cannot copy or ping exactly is traced and not kept warm.
    pub fn arm(self: *Warmer, input: ArmInput) void {
        if (comptime !threads) return;
        const alloc = std.heap.c_allocator;
        const snapshot = Snapshot.create(alloc, input) catch |err| {
            debug_trace.logf("cache_warming", "event=not_armed model={s} err={s}", .{ input.model, @errorName(err) });
            self.disarmIfEpoch("not_armed", input.epoch);
            return;
        };
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.closing) {
            snapshot.destroy(alloc);
            return;
        }
        const now_ms = io_mod.milliTimestamp();
        const previous_generation = self.state.generation;
        self.apply(.{ .armed = .{ .now_ms = now_ms, .started_ms = input.started_ms, .epoch = input.epoch } });
        if (self.state.generation == previous_generation) {
            debug_trace.logf("cache_warming", "event=not_armed model={s} reason=stale_epoch", .{input.model});
            snapshot.destroy(alloc);
            return;
        }
        if (self.state.armed) {
            self.replaceArmed(snapshot);
        } else {
            snapshot.destroy(alloc);
        }
        debug_trace.logf("cache_warming", "event=armed model={s} generation={d} body_bytes={d} started_ms={d} age_ms={d}", .{
            input.model, self.state.generation, input.body.len, input.started_ms, now_ms - input.started_ms,
        });
        if (self.task == null and self.state.armed) {
            self.task = std.Io.concurrent(io, taskMain, .{self}) catch |err| spawn: {
                debug_trace.logf("cache_warming", "event=task_unavailable err={s}", .{@errorName(err)});
                self.apply(.{ .disarmed = .{ .now_ms = now_ms } });
                break :spawn null;
            };
        }
        self.changed.signal(io);
    }

    /// The armed request no longer matches the next one: stop warming it.
    /// Never waits for a ping on the wire.
    pub fn disarm(self: *Warmer, why: []const u8) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const was_armed = self.state.armed;
        self.apply(.{ .disarmed = .{ .now_ms = io_mod.milliTimestamp() } });
        if (was_armed) debug_trace.logf("cache_warming", "event=disarmed why={s} pings={d}", .{ why, self.state.pings });
        self.changed.signal(io);
    }

    fn disarmIfEpoch(self: *Warmer, why: []const u8, epoch: u64) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.state.epoch != epoch) return;
        const was_armed = self.state.armed;
        self.apply(.{ .disarmed = .{ .now_ms = io_mod.milliTimestamp() } });
        if (was_armed) debug_trace.logf("cache_warming", "event=disarmed why={s} pings={d}", .{ why, self.state.pings });
        self.changed.signal(io);
    }

    /// Advances the epoch and drops any armed request without freeing or
    /// closing the warmer. When `cancel_in_flight` is true, also cancels the
    /// ping currently on the wire through its own `Snapshot.cancel`.
    /// (`tests/tla/cache_warming/CacheWarming.tla` NoStaleArm, NoUncanceledInflight).
    pub fn invalidate(self: *Warmer, why: []const u8, cancel_in_flight: bool) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const was_armed = self.state.armed;
        self.apply(.{ .invalidated = .{ .now_ms = io_mod.milliTimestamp() } });
        if (cancel_in_flight) {
            if (self.sending) |sending| sending.cancel.store(true, .release);
        }
        if (was_armed) debug_trace.logf("cache_warming", "event=disarmed why={s} pings={d}", .{ why, self.state.pings });
        self.changed.broadcast(io);
    }

    /// Ping usage not yet recorded, which the caller now owns.
    pub fn takeUsage(self: *Warmer) ?types.Usage {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        defer self.usage = null;
        return self.usage;
    }

    /// Steps the planner; holds the mutex.
    fn apply(self: *Warmer, event: cache_warming.Event) void {
        self.plan = cache_warming.step(&self.state, self.timing, event);
        switch (self.plan) {
            .stopped => |reason| {
                if (reason != .disarmed) debug_trace.logf("cache_warming", "event=stopped reason={s} pings={d}", .{ @tagName(reason), self.state.pings });
            },
            else => {},
        }
        if (!self.state.armed) self.replaceArmed(null);
    }

    /// Holds the mutex. Frees the replaced request unless a ping still uses it.
    fn replaceArmed(self: *Warmer, snapshot: ?*Snapshot) void {
        const old = self.armed;
        self.armed = snapshot;
        if (old) |replaced| if (replaced != self.sending) replaced.destroy(std.heap.c_allocator);
    }

    fn taskMain(self: *Warmer) void {
        const io = io_mod.getIo();
        defer {
            self.finished.store(true, .release);
            self.done.set(io);
        }
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (!self.closing) {
            switch (self.plan) {
                .wait_until => |at_ms| {
                    const now_ms = io_mod.milliTimestamp();
                    if (now_ms < at_ms) {
                        if (comptime builtin.is_test) self.test_waiting.set(io);
                        self.changed.waitTimeout(io, &self.mutex, .{ .duration = .{
                            .raw = .fromMilliseconds(at_ms - now_ms),
                            .clock = .awake,
                        } }) catch |err| switch (err) {
                            error.Timeout => {},
                            error.Canceled => return,
                        };
                        continue;
                    }
                    self.apply(.{ .woke = .{ .now_ms = now_ms } });
                },
                .ping => |generation| self.ping(generation),
                .idle, .wait_for_answer, .stopped => self.changed.waitUncancelable(io, &self.mutex),
            }
        }
    }

    /// Sends one ping without holding the mutex and steps the planner with
    /// its answer.
    fn ping(self: *Warmer, generation: u64) void {
        const io = io_mod.getIo();
        const snapshot = self.armed orelse {
            self.apply(.{ .answered = .{ .now_ms = io_mod.milliTimestamp(), .generation = generation, .outcome = .failed } });
            if (comptime builtin.is_test) self.changed.broadcast(io);
            return;
        };
        self.sending = snapshot;
        const started_ms = self.state.in_flight_started_ms;
        debug_trace.logf("cache_warming", "event=ping model={s} generation={d} ping={d}", .{ snapshot.model, generation, self.state.pings });
        self.mutex.unlock(io);
        const answer = self.sendPingWithStoredCredential(snapshot, generation);
        self.mutex.lockUncancelable(io);
        defer if (comptime builtin.is_test) self.changed.broadcast(io);
        self.sending = null;
        if (snapshot != self.armed) snapshot.destroy(std.heap.c_allocator);
        if (answer.usage) |usage| {
            if (self.usage) |*pending| pending.add(usage) else self.usage = usage;
        }
        const now_ms = io_mod.milliTimestamp();
        debug_trace.logf("cache_warming", "event=ping_answered outcome={s} read={d} write={d} output={d} ms={d} err={s}", .{
            @tagName(answer.outcome),
            if (answer.usage) |usage| usage.cache_read_tokens orelse 0 else 0,
            if (answer.usage) |usage| usage.cache_write_tokens orelse 0 else 0,
            if (answer.usage) |usage| usage.output_tokens orelse 0 else 0,
            now_ms - started_ms,
            answer.err,
        });
        if (self.closing) return;
        self.apply(.{ .answered = .{ .now_ms = now_ms, .generation = generation, .outcome = answer.outcome } });
    }

    /// Sends a ping without the mutex, and when the gateway refuses its
    /// credential, sends it once more with the login another fx stored after
    /// renewing it. The ping only reads the store, as a session title does,
    /// and never calls the issuer: only the main turn renews the login every
    /// fx shares, so a login that expired with no fx to renew it stops
    /// warming. The stored token replaces the snapshot's, so later pings send
    /// it. The planner allows the resend only for the request it still holds
    /// and before the late cutoff (`cache_warming.resend`); the session can
    /// move on while the store is read, so the check runs again just before
    /// the resend. Only the ping task reads or writes the snapshot on the wire.
    fn sendPingWithStoredCredential(self: *Warmer, snapshot: *Snapshot, generation: u64) Answer {
        const first = sendPing(snapshot, &snapshot.cancel);
        if (!first.unauthorized or !self.mayResend(snapshot, generation, .check)) return first;
        if (!adoptStoredCredential(snapshot)) return first;
        if (!self.mayResend(snapshot, generation, .commit)) return first;
        if (comptime builtin.is_test) if (test_after_resend_commit) |hook| hook(self);
        return sendPing(snapshot, &snapshot.cancel);
    }

    /// Whether the refused ping of `generation` may go out again now. A
    /// commit also records the resend's start, the ping's touch from then on.
    /// Takes the mutex.
    fn mayResend(self: *Warmer, snapshot: *const Snapshot, generation: u64, mode: enum { check, commit }) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.closing or snapshot.cancel.load(.acquire)) return false;
        const now_ms = io_mod.milliTimestamp();
        const skip = switch (mode) {
            .check => cache_warming.resendSkip(&self.state, self.timing, generation, now_ms),
            .commit => cache_warming.resend(&self.state, self.timing, generation, now_ms),
        };
        if (skip) |reason| {
            debug_trace.logf("cache_warming", "event=resend_skipped reason={s} generation={d}", .{ @tagName(reason), generation });
            return false;
        }
        if (mode == .commit) debug_trace.logf("cache_warming", "event=resend generation={d}", .{generation});
        return true;
    }
};

/// The warmers whose agent closed while their task ran (`Warmer.leave`),
/// owned here until each task is awaited.
var left_warmers: struct {
    mutex: std.Io.Mutex = .init,
    first: ?*Warmer = null,
} = .{};

/// Frees each left warmer whose task has ended. Its await returns at once.
fn freeLeftWarmersDone() void {
    const io = io_mod.getIo();
    var done: ?*Warmer = null;
    left_warmers.mutex.lockUncancelable(io);
    var link = &left_warmers.first;
    while (link.*) |warmer| {
        if (warmer.finished.load(.acquire)) {
            link.* = warmer.left_next;
            warmer.left_next = done;
            done = warmer;
        } else link = &warmer.left_next;
    }
    left_warmers.mutex.unlock(io);
    while (done) |warmer| {
        done = warmer.left_next;
        warmer.awaitFinished();
    }
}

/// The process's end, off the input loop: waits for the tasks of the warmers
/// that agents' closes left until `deadline_ms` on the awake clock, and at
/// most `exit_wait_ms`, then awaits and frees each that ended. Each has
/// stopped, so it ends once its cancelled ping returns. One that has not
/// ended by then stays listed and ends with the process.
pub fn finishLeftForExit(deadline_ms: i64) void {
    if (comptime !threads) return;
    const io = io_mod.getIo();
    const until_ms = @min(deadline_ms, io_mod.awakeMilliTimestamp() + exit_wait_ms);
    left_warmers.mutex.lockUncancelable(io);
    var left = left_warmers.first;
    left_warmers.first = null;
    left_warmers.mutex.unlock(io);
    while (left) |warmer| {
        left = warmer.left_next;
        while (!warmer.finished.load(.acquire)) {
            const remaining_ms = until_ms - io_mod.awakeMilliTimestamp();
            if (remaining_ms <= 0) break;
            warmer.done.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(remaining_ms), .clock = .awake } }) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => {
                    io.recancel();
                    break;
                },
            };
        }
        if (warmer.finished.load(.acquire)) {
            warmer.awaitFinished();
            continue;
        }
        debug_trace.logf("cache_warming", "event=left_task_running reason=exit_deadline", .{});
        left_warmers.mutex.lockUncancelable(io);
        warmer.left_next = left_warmers.first;
        left_warmers.first = warmer;
        left_warmers.mutex.unlock(io);
    }
}

/// A full teardown that the process outlives, such as `App.deinit`, off the
/// input loop: awaits the task of every warmer that agents' closes left and
/// frees each, as `Warmer.destroy` does, so no ping runs after the providers
/// it uses go.
pub fn awaitLeft() void {
    if (comptime !threads) return;
    const io = io_mod.getIo();
    left_warmers.mutex.lockUncancelable(io);
    var left = left_warmers.first;
    left_warmers.first = null;
    left_warmers.mutex.unlock(io);
    while (left) |warmer| {
        left = warmer.left_next;
        _ = left_awaits.fetchAdd(1, .release);
        if (warmer.task) |*task| task.await(io);
        warmer.free();
    }
}

/// The left warmers `awaitLeft` started to await. A test waits for one.
var left_awaits: std.atomic.Value(u32) = .init(0);

/// Tests only: how many left warmers `awaitLeft` started to await.
pub fn leftAwaitsForTest() u32 {
    if (comptime !builtin.is_test) @compileError("leftAwaitsForTest is for tests");
    return left_awaits.load(.acquire);
}

var test_adopt_credential: if (builtin.is_test) ?*const fn (*Snapshot) bool else void = if (builtin.is_test) null else {};
var test_after_resend_commit: if (builtin.is_test) ?*const fn (*Warmer) void else void = if (builtin.is_test) null else {};

/// Tests only: a closed agent's warmer whose ping holds on the wire until
/// `release`, whatever its cancel says, so a teardown's test sees whether the
/// teardown waits for it. The ping logs `event=held_ping_returned` as it
/// returns.
pub const LeftHeldPingForTest = struct {
    released: std.atomic.Value(bool) = .init(false),
    pinged: std.atomic.Value(bool) = .init(false),

    /// Arms a warmer whose first ping is due at once, returns once that ping
    /// holds, and leaves the warmer as an agent's close does (`Warmer.leave`).
    pub fn start(self: *LeftHeldPingForTest) !void {
        if (comptime !builtin.is_test) @compileError("LeftHeldPingForTest is for tests");
        const warmer = try Warmer.create();
        warmer.timing = .{ .ttl_ms = 2_000, .cap_ms = 12_000 };
        warmer.arm(.{
            .provider = .{ .context = self, .stream_fn = stream },
            .model = "anthropic/claude-opus-5.5",
            .session_id = "held",
            .agent_trace = .{ .kind = .main },
            .body = test_body,
            .api_key = "key",
            .credential_source = .ai_gateway_api_key,
            .account_id = null,
            .gateway_team = null,
            .started_ms = io_mod.milliTimestamp() - warmer.timing.interval(),
        });
        var spins: u64 = 0;
        while (!self.pinged.load(.acquire) and spins < 1 << 34) : (spins += 1) std.atomic.spinLoopHint();
        warmer.leave();
        if (!self.pinged.load(.acquire)) return error.TestUnexpectedResult;
    }

    pub fn release(self: *LeftHeldPingForTest) void {
        self.released.store(true, .release);
    }

    fn stream(context: ?*anyopaque, _: Allocator, request: agent_stream_provider.ModelRequest) anyerror!agent_stream_provider.Result {
        const self: *LeftHeldPingForTest = @ptrCast(@alignCast(context.?));
        try request.admission.admit();
        request.delivery.markPossiblySent();
        self.pinged.store(true, .release);
        while (!self.released.load(.acquire)) std.atomic.spinLoopHint();
        debug_trace.logf("cache_warming", "event=held_ping_returned", .{});
        return .{ .completed = .{ .completion = .{ .usage = .{ .cache_read_tokens = 1, .cache_write_tokens = 0, .output_tokens = 1 } } } };
    }
};

const Answer = struct {
    outcome: cache_warming.Outcome,
    usage: ?types.Usage = null,
    err: []const u8 = "",
    /// The gateway refused the ping's credential.
    unauthorized: bool = false,
};

fn ignoreEvent(_: *anyopaque, _: agent_stream_provider.Event) void {}

fn sendPing(snapshot: *const Snapshot, cancel: *std.atomic.Value(bool)) Answer {
    const alloc = std.heap.c_allocator;
    const deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = .awake,
        .raw = .fromMilliseconds(max_ping_ms),
    });
    var delivery = agent_stream_provider.DeliveryCertainty.init();
    var attempt_evidence: agent_stream_provider.AttemptEvidence = .{};
    var callback_context: u8 = 0;
    var result = gateway_step.streamModelCompletion(snapshot.provider, alloc, .{
        .purpose = .auxiliary,
        .credential = .{ .direct = .{
            .secret_bytes = snapshot.api_key,
            .source = snapshot.credential_source,
            .account_id = snapshot.account_id,
            .tenant_context = snapshot.gateway_team,
        } },
        .session_id = snapshot.session_id,
        .agent_trace = .{ .kind = snapshot.trace_kind, .parent_session_id = snapshot.parent_session_id },
        .model = snapshot.model,
        // One attempt: a ping that fails is not worth a second.
        .retry_count = 1,
        .messages = &.{},
        .tool_choice = .none,
        .provider_options = .{},
        .max_output_tokens = 1,
        .prepared_request_body = snapshot.ping_body,
        .trace_ctx = .{ .chat = snapshot.trace_chat },
        .content_capture_limit = 64,
        .deadline = deadline,
        .delivery = &delivery,
        .attempt_evidence = &attempt_evidence,
        .events = .{ .context = &callback_context, .emit_fn = ignoreEvent },
        .cancel_flag = cancel,
    }) catch |err| return .{ .outcome = .failed, .err = @errorName(err) };
    defer result.deinit(alloc);
    return switch (result) {
        .failed => |failure| .{ .outcome = .failed, .err = @tagName(failure.kind), .unauthorized = failure.kind == .unauthorized },
        .completed => |completed| .{ .outcome = outcomeOf(completed.completion.usage), .usage = completed.completion.usage },
    };
}

/// Replaces the snapshot's token with the stored one of the same sign-in:
/// the same source, account, and team. False when the store holds none, the
/// refused token, or another team's sign-in.
fn adoptStoredCredential(snapshot: *Snapshot) bool {
    if (comptime builtin.is_test) if (test_adopt_credential) |hook| return hook(snapshot);
    const alloc = std.heap.c_allocator;
    const sign_in = auth_runtime.SharedSignIn.forSource(snapshot.credential_source, snapshot.account_id, snapshot.gateway_team) orelse {
        debug_trace.logf("cache_warming", "event=credential_not_renewed reason=not_shared", .{});
        return false;
    };
    var stored = (auth_runtime.storedReplacement(alloc, sign_in, snapshot.api_key) catch |err| {
        debug_trace.logf("cache_warming", "event=credential_not_renewed reason={s}", .{@errorName(err)});
        return false;
    }) orelse {
        debug_trace.logf("cache_warming", "event=credential_not_renewed reason=no_stored_replacement", .{});
        return false;
    };
    defer stored.deinit(alloc);
    const api_key = alloc.dupe(u8, stored.token) catch {
        debug_trace.logf("cache_warming", "event=credential_not_renewed reason=OutOfMemory", .{});
        return false;
    };
    std.crypto.secureZero(u8, snapshot.api_key);
    alloc.free(snapshot.api_key);
    snapshot.api_key = api_key;
    debug_trace.logf("cache_warming", "event=credential_renewed from=store", .{});
    return true;
}

/// A ping read the entry when the provider served most of it from the
/// cache; a ping that wrote more than it read rebuilt the entry, which only
/// happens when the provider lost it or the ping no longer matches.
fn outcomeOf(usage: types.Usage) cache_warming.Outcome {
    const read = usage.cache_read_tokens orelse 0;
    const write = usage.cache_write_tokens orelse 0;
    return if (read > 0 and write <= read) .read else .missed;
}

/// `body` with its top-level `maxOutputTokens` set to 1, or added when the
/// body has none, and every other byte unchanged: the reply limit is not
/// part of the provider's cache key, so the ping matches the cached prefix
/// exactly. Null when the body is not one JSON object with at most one
/// numeric top-level `maxOutputTokens`. Caller owns the result.
pub fn pingBody(alloc: Allocator, body: []const u8) !?[]u8 {
    var scanner = std.json.Scanner.initCompleteInput(alloc, body);
    defer scanner.deinit();
    const limit = findReplyLimit(alloc, &scanner) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    } orelse return null;
    switch (limit) {
        .value => |value| {
            const start = @intFromPtr(value.ptr) - @intFromPtr(body.ptr);
            return try std.mem.concat(alloc, u8, &.{ body[0..start], "1", body[start + value.len ..] });
        },
        .absent => |absent| {
            const field = if (absent.members) ",\"maxOutputTokens\":1" else "\"maxOutputTokens\":1";
            return try std.mem.concat(alloc, u8, &.{ body[0..absent.close], field, body[absent.close..] });
        },
    }
}

const ReplyLimit = union(enum) {
    /// The value's bytes, borrowed from the body.
    value: []const u8,
    /// The body has no reply limit: where its top-level object closes.
    absent: struct { close: usize, members: bool },
};

fn findReplyLimit(alloc: Allocator, scanner: *std.json.Scanner) !?ReplyLimit {
    if (try scanner.next() != .object_begin) return null;
    var found: ?[]const u8 = null;
    var members = false;
    const close = while (true) {
        const key_token = try scanner.nextAlloc(alloc, .alloc_if_needed);
        const key = switch (key_token) {
            .object_end => break scanner.cursor - 1,
            .string => |key| key,
            .allocated_string => |key| key,
            else => return null,
        };
        defer if (key_token == .allocated_string) alloc.free(key_token.allocated_string);
        members = true;
        if (!std.mem.eql(u8, key, "maxOutputTokens")) {
            try scanner.skipValue();
            continue;
        }
        switch (try scanner.next()) {
            .number => |number| {
                if (found != null) return null;
                found = number;
            },
            else => return null,
        }
    };
    if (try scanner.next() != .end_of_document) return null;
    if (found) |value| return .{ .value = value };
    if (scanner.input[close] != '}') return null;
    return .{ .absent = .{ .close = close, .members = members } };
}

/// Claude's timing, or a shorter one the end-to-end tests set with
/// `FX_TEST_CACHE_WARMING_TTL_MS`: the cap stays six lifetimes.
fn timingFromEnvironment() cache_warming.Timing {
    const value = io_mod.getenv("FX_TEST_CACHE_WARMING_TTL_MS") orelse return .claude;
    const ttl_ms = std.fmt.parseInt(i64, value, 10) catch return .claude;
    if (ttl_ms < 500 or ttl_ms > cache_warming.Timing.claude.ttl_ms) return .claude;
    return .{ .ttl_ms = ttl_ms, .cap_ms = ttl_ms * @divTrunc(cache_warming.Timing.claude.cap_ms, cache_warming.Timing.claude.ttl_ms) };
}

const testing = std.testing;
const testing_event = @import("../../shared/testing_event.zig");

test "a ping changes only the top-level reply limit" {
    const body =
        \\{"prompt":[{"role":"user","content":[{"type":"text","text":"say \"maxOutputTokens\":9"}]}],"tools":[{"name":"t","inputSchema":{"properties":{"maxOutputTokens":{"type":"number"}}}}],"maxOutputTokens":128000,"providerOptions":{"gateway":{"caching":"auto"}}}
    ;
    const ping_body = (try pingBody(testing.allocator, body)).?;
    defer testing.allocator.free(ping_body);
    try testing.expectEqualStrings(
        \\{"prompt":[{"role":"user","content":[{"type":"text","text":"say \"maxOutputTokens\":9"}]}],"tools":[{"name":"t","inputSchema":{"properties":{"maxOutputTokens":{"type":"number"}}}}],"maxOutputTokens":1,"providerOptions":{"gateway":{"caching":"auto"}}}
    , ping_body);
}

test "a body without a reply limit gets one, and nothing else changes" {
    const cases = [_][2][]const u8{
        .{ "{\"prompt\":[],\"tools\":[]}", "{\"prompt\":[],\"tools\":[],\"maxOutputTokens\":1}" },
        .{ "{}", "{\"maxOutputTokens\":1}" },
        .{ "{\"a\":{\"maxOutputTokens\":3}} \n", "{\"a\":{\"maxOutputTokens\":3},\"maxOutputTokens\":1} \n" },
    };
    for (cases) |case| {
        const ping_body = (try pingBody(testing.allocator, case[0])).?;
        defer testing.allocator.free(ping_body);
        try testing.expectEqualStrings(case[1], ping_body);
    }
}

test "a body that is not one object with a single numeric reply limit is not pinged" {
    const cases = [_][]const u8{
        \\{"maxOutputTokens":10,"maxOutputTokens":20}
        ,
        \\{"maxOutputTokens":"10"}
        ,
        \\{"maxOutputTokens":10
        ,
        \\[{"maxOutputTokens":10}]
        ,
        \\{"maxOutputTokens":10} trailing
        ,
    };
    for (cases) |body| try testing.expectEqual(@as(?[]u8, null), try pingBody(testing.allocator, body));
}

test "a reply limit after an escaped key is still found" {
    const body =
        \\{"k\u0065y":{"maxOutputTokens":5},"maxOutputTokens":64}
    ;
    const ping_body = (try pingBody(testing.allocator, body)).?;
    defer testing.allocator.free(ping_body);
    try testing.expectEqualStrings(
        \\{"k\u0065y":{"maxOutputTokens":5},"maxOutputTokens":1}
    , ping_body);
}

test "pingBody frees everything on allocation failure" {
    const body =
        \\{"k\u0065y":1,"maxOutputTokens":64}
    ;
    try testing.checkAllAllocationFailures(@import("../../shared/testing_allocator.zig").no_resize, struct {
        fn run(alloc: Allocator, input: []const u8) !void {
            const out = (try pingBody(alloc, input)).?;
            alloc.free(out);
        }
    }.run, .{body});
}

test "a ping that wrote more than it read missed the entry" {
    try testing.expectEqual(cache_warming.Outcome.read, outcomeOf(.{ .cache_read_tokens = 9_530, .cache_write_tokens = 0 }));
    try testing.expectEqual(cache_warming.Outcome.read, outcomeOf(.{ .cache_read_tokens = 9_530, .cache_write_tokens = 12 }));
    try testing.expectEqual(cache_warming.Outcome.missed, outcomeOf(.{ .cache_read_tokens = 0, .cache_write_tokens = 9_530 }));
    try testing.expectEqual(cache_warming.Outcome.missed, outcomeOf(.{}));
}

/// A provider that records each ping and answers as told. `block` holds a
/// ping on the wire until the warmer cancels it.
const FakeProvider = struct {
    mutex: std.Io.Mutex = .init,
    bodies: std.ArrayList([]u8) = .empty,
    models: std.ArrayList([]u8) = .empty,
    session_ids: std.ArrayList(?[]u8) = .empty,
    /// The last ping's agent trace; its parent id is owned.
    trace_kind: ?agent_stream_provider.AgentTrace.Kind = null,
    parent_session_id: ?[]u8 = null,
    max_output_tokens: ?u32 = null,
    retry_count: usize = 0,
    /// How long the last ping had left before its deadline when it arrived,
    /// and the clock that deadline runs on.
    deadline_left_ms: ?i64 = null,
    deadline_clock: ?std.Io.Clock = null,
    usage: types.Usage = .{ .cache_read_tokens = 9_530, .cache_write_tokens = 0, .output_tokens = 1 },
    fail: bool = false,
    block: bool = false,
    warmer: ?*Warmer = null,
    ping_seen: std.Io.Event = .unset,
    /// The pings that have returned.
    returned: std.atomic.Value(usize) = .init(0),

    fn provider(self: *FakeProvider) agent_stream_provider.Provider {
        return .{ .context = self, .stream_fn = stream };
    }

    fn stream(context: ?*anyopaque, _: Allocator, request: agent_stream_provider.ModelRequest) anyerror!agent_stream_provider.Result {
        const self: *FakeProvider = @ptrCast(@alignCast(context.?));
        defer _ = self.returned.fetchAdd(1, .release);
        const io = io_mod.getIo();
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            try self.bodies.append(testing.allocator, try testing.allocator.dupe(u8, request.prepared_request_body.?));
            try self.models.append(testing.allocator, try testing.allocator.dupe(u8, request.model));
            try self.session_ids.append(testing.allocator, if (request.session_id) |id| try testing.allocator.dupe(u8, id) else null);
            const trace = request.agent_trace.?;
            self.trace_kind = trace.kind;
            if (self.parent_session_id) |old| testing.allocator.free(old);
            self.parent_session_id = if (trace.parent_session_id) |id| try testing.allocator.dupe(u8, id) else null;
            self.max_output_tokens = request.max_output_tokens;
            self.retry_count = request.retry_count;
            if (request.deadline) |deadline| {
                self.deadline_left_ms = @intCast(@divTrunc(deadline.durationFromNow(io).raw.nanoseconds, std.time.ns_per_ms));
                self.deadline_clock = deadline.clock;
            }
        }
        self.ping_seen.set(io);
        try request.admission.admit();
        request.delivery.markPossiblySent();
        if (self.block) {
            const warmer = self.warmer.?;
            warmer.mutex.lockUncancelable(io);
            defer warmer.mutex.unlock(io);
            while (!request.cancel_flag.load(.acquire)) {
                warmer.changed.waitTimeout(io, &warmer.mutex, .{ .duration = .{
                    .clock = .awake,
                    .raw = .fromSeconds(5),
                } }) catch return error.TestTimedOut;
            }
            return error.Cancelled;
        }
        if (self.fail) return agent_stream_provider.failResult(error.TestPingFailed);
        return .{ .completed = .{ .completion = .{ .usage = self.usage } } };
    }

    fn pings(self: *FakeProvider) usize {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.bodies.items.len;
    }

    fn deinit(self: *FakeProvider) void {
        for (self.bodies.items) |body| testing.allocator.free(body);
        self.bodies.deinit(testing.allocator);
        for (self.models.items) |model| testing.allocator.free(model);
        self.models.deinit(testing.allocator);
        for (self.session_ids.items) |id| if (id) |value| testing.allocator.free(value);
        self.session_ids.deinit(testing.allocator);
        if (self.parent_session_id) |id| testing.allocator.free(id);
    }
};

const test_body =
    \\{"prompt":[{"role":"user","content":[{"type":"text","text":"hi"}]}],"maxOutputTokens":128000,"providerOptions":{"gateway":{"caching":"auto"}}}
;

/// A warmer with a two-second lifetime whose first ping is due at once.
fn armedForTest(fake: *FakeProvider) !*Warmer {
    return armedForTestAs(fake, "s1", .{ .kind = .main });
}

/// The same, for the agent `agent_trace` names with session `session_id`.
fn armedForTestAs(fake: *FakeProvider, session_id: []const u8, agent_trace: agent_stream_provider.AgentTrace) !*Warmer {
    const warmer = try Warmer.create();
    fake.warmer = warmer;
    warmer.timing = .{ .ttl_ms = 2_000, .cap_ms = 12_000 };
    warmer.arm(.{
        .provider = fake.provider(),
        .model = "anthropic/claude-opus-5.5",
        .session_id = session_id,
        .agent_trace = agent_trace,
        .body = test_body,
        .api_key = "key",
        .credential_source = .ai_gateway_api_key,
        .account_id = null,
        .gateway_team = null,
        .started_ms = io_mod.milliTimestamp() - warmer.timing.interval(),
    });
    return warmer;
}

fn waitForPing(fake: *FakeProvider) !void {
    if (!testing_event.setInTime(&fake.ping_seen)) return error.TestTimedOut;
}

fn waitForSettled(warmer: *Warmer) !void {
    const io = io_mod.getIo();
    const deadline = io_mod.awakeMilliTimestamp() + 5_000;
    warmer.mutex.lockUncancelable(io);
    defer warmer.mutex.unlock(io);
    while (warmer.state.in_flight != null or warmer.sending != null) {
        const left = deadline - io_mod.awakeMilliTimestamp();
        if (left <= 0) return error.TestTimedOut;
        warmer.changed.waitTimeout(io, &warmer.mutex, .{ .duration = .{
            .clock = .awake,
            .raw = .fromMilliseconds(left),
        } }) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => |e| return e,
        };
    }
}

test "a due ping resends the exact request with a one-token reply and keeps its usage" {
    var fake: FakeProvider = .{};
    defer fake.deinit();
    const warmer = try armedForTest(&fake);
    defer warmer.destroy();
    try waitForPing(&fake);
    try waitForSettled(warmer);
    try testing.expectEqualStrings(
        \\{"prompt":[{"role":"user","content":[{"type":"text","text":"hi"}]}],"maxOutputTokens":1,"providerOptions":{"gateway":{"caching":"auto"}}}
    , fake.bodies.items[0]);
    try testing.expectEqualStrings("anthropic/claude-opus-5.5", fake.models.items[0]);
    try testing.expectEqualStrings("s1", fake.session_ids.items[0].?);
    try testing.expectEqual(@as(?u32, 1), fake.max_output_tokens);
    try testing.expectEqual(@as(usize, 1), fake.retry_count);
    // A ping on a conversation of several hundred thousand tokens can take
    // 10 to 15 seconds or more, so it gets 60 on the awake clock
    // (`tests/e2e/tui-gateway-stream-lifecycle.test.ts` "a ping slower than
    // 15 seconds that reads the entry keeps warming").
    const deadline_left_ms = fake.deadline_left_ms.?;
    try testing.expect(deadline_left_ms > 55_000 and deadline_left_ms <= 60_000);
    try testing.expectEqual(std.Io.Clock.awake, fake.deadline_clock.?);
    // The ping read the entry, so the next one waits a full interval.
    try testing.expect(warmer.state.armed);
    try testing.expectEqual(@as(usize, 1), fake.pings());
    const usage = warmer.takeUsage().?;
    try testing.expectEqual(@as(?u64, 9_530), usage.cache_read_tokens);
    try testing.expectEqual(@as(?types.Usage, null), warmer.takeUsage());
    // A real request disarms it; no ping follows.
    warmer.disarm("request");
    try testing.expect(!warmer.state.armed);
    try testing.expectEqual(@as(?*Snapshot, null), warmer.armed);
}

test "a ping names the agent whose request it keeps warm" {
    var fake: FakeProvider = .{};
    defer fake.deinit();
    var parent_buf = "main_1".*;
    const warmer = try armedForTestAs(&fake, "child_1", .{ .kind = .subagent, .parent_session_id = &parent_buf });
    defer warmer.destroy();
    // `arm` keeps its own copy, so the caller's buffer may change before the ping.
    parent_buf = "xxxxxx".*;
    // The fake records the trace before setting `ping_seen`.
    try waitForPing(&fake);
    try testing.expectEqualStrings("child_1", fake.session_ids.items[0].?);
    try testing.expectEqual(agent_stream_provider.AgentTrace.Kind.subagent, fake.trace_kind.?);
    try testing.expectEqualStrings("main_1", fake.parent_session_id.?);
}
test "a failed ping stops warming until the next arm" {
    var fake: FakeProvider = .{ .fail = true };
    defer fake.deinit();
    const warmer = try armedForTest(&fake);
    defer warmer.destroy();
    try waitForPing(&fake);
    try waitForSettled(warmer);
    try testing.expect(!warmer.state.armed);
    try testing.expectEqual(@as(?cache_warming.Stop, .failed), warmer.state.stopped);
    try testing.expectEqual(@as(?*Snapshot, null), warmer.armed);
}

test "a ping that wrote the entry stops warming" {
    var fake: FakeProvider = .{ .usage = .{ .cache_read_tokens = 0, .cache_write_tokens = 9_530 } };
    defer fake.deinit();
    const warmer = try armedForTest(&fake);
    defer warmer.destroy();
    try waitForPing(&fake);
    try waitForSettled(warmer);
    try testing.expectEqual(@as(?cache_warming.Stop, .missed), warmer.state.stopped);
    // The write is still paid for, so it is still recorded.
    try testing.expectEqual(@as(?u64, 9_530), warmer.takeUsage().?.cache_write_tokens);
}

test "closing cancels a ping on the wire and joins at once" {
    var fake: FakeProvider = .{ .block = true };
    defer fake.deinit();
    const warmer = try armedForTest(&fake);
    var destroyed = false;
    defer if (!destroyed) warmer.destroy();
    try waitForPing(&fake);
    const started = io_mod.milliTimestamp();
    warmer.destroy();
    destroyed = true;
    try testing.expect(io_mod.milliTimestamp() - started < 1_000);
}

test "closing while waiting for the next ping does not wait for it" {
    var fake: FakeProvider = .{};
    defer fake.deinit();
    const warmer = try Warmer.create();
    var destroyed = false;
    defer if (!destroyed) warmer.destroy();
    warmer.arm(.{
        .provider = fake.provider(),
        .model = "anthropic/claude-opus-5.5",
        .session_id = null,
        .agent_trace = .{ .kind = .main },
        .body = test_body,
        .api_key = "key",
        .credential_source = .ai_gateway_api_key,
        .account_id = null,
        .gateway_team = null,
        .started_ms = io_mod.milliTimestamp(),
    });
    try testing.expect(warmer.state.armed);
    if (!testing_event.setInTime(&warmer.test_waiting)) return error.TestTimedOut;
    const started = io_mod.milliTimestamp();
    warmer.destroy();
    destroyed = true;
    try testing.expect(io_mod.milliTimestamp() - started < 1_000);
    try testing.expectEqual(@as(usize, 0), fake.pings());
}

/// A warmer armed by a request that just started, so its task waits a whole
/// interval for the first ping.
fn waitingForTest(fake: *FakeProvider) !*Warmer {
    const warmer = try Warmer.create();
    warmer.arm(.{
        .provider = fake.provider(),
        .model = "anthropic/claude-opus-5.5",
        .session_id = null,
        .agent_trace = .{ .kind = .main },
        .body = test_body,
        .api_key = "key",
        .credential_source = .ai_gateway_api_key,
        .account_id = null,
        .gateway_team = null,
        .started_ms = io_mod.milliTimestamp(),
    });
    return warmer;
}

test "an agent's close on the input loop leaves its armed warmer's task without awaiting it, and no ping follows" {
    if (comptime !threads) return error.SkipZigTest;
    var fake: FakeProvider = .{};
    defer fake.deinit();
    const warmer = try waitingForTest(&fake);
    try testing.expect(warmer.task != null);

    input_loop_guard.enter();
    const reports = input_loop_guard.reportCountForTest();
    warmer.leave();
    const after = input_loop_guard.reportCountForTest();
    input_loop_guard.leave();
    finishLeftForExit(io_mod.awakeMilliTimestamp() + exit_wait_ms);
    try testing.expectEqual(reports, after);
    try testing.expectEqual(@as(?*Warmer, null), left_warmers.first);
    try testing.expectEqual(@as(usize, 0), fake.pings());
}

test "the process's end awaits a left warmer whose ping is on the wire, and leaves nothing running" {
    if (comptime !threads) return error.SkipZigTest;
    var fake: FakeProvider = .{ .block = true };
    defer fake.deinit();
    const warmer = try armedForTest(&fake);
    try waitForPing(&fake);
    warmer.leave();
    try testing.expect(left_warmers.first == warmer);
    const started = io_mod.milliTimestamp();
    finishLeftForExit(io_mod.awakeMilliTimestamp() + exit_wait_ms);
    try testing.expect(io_mod.milliTimestamp() - started < 1_000);
    try testing.expectEqual(@as(?*Warmer, null), left_warmers.first);
    // The cancelled ping was the only one.
    try testing.expectEqual(@as(usize, 1), fake.pings());
}

test "a full teardown awaits a left warmer whose ping is on the wire before the providers go" {
    if (comptime !threads) return error.SkipZigTest;
    var fake: FakeProvider = .{ .block = true };
    defer fake.deinit();
    const warmer = try armedForTest(&fake);
    try waitForPing(&fake);
    warmer.leave();
    try testing.expect(left_warmers.first == warmer);
    awaitLeft();
    try testing.expectEqual(@as(?*Warmer, null), left_warmers.first);
    // The ping returned, so nothing uses the provider once `awaitLeft` returns.
    try testing.expectEqual(@as(usize, 1), fake.returned.load(.acquire));
    try testing.expectEqual(@as(usize, 1), fake.pings());
}

test "the next warmer's start frees a left warmer whose task has ended" {
    if (comptime !threads) return error.SkipZigTest;
    var fake: FakeProvider = .{};
    defer fake.deinit();
    const warmer = try waitingForTest(&fake);
    warmer.leave();
    try testing.expect(left_warmers.first == warmer);
    if (!testing_event.setInTime(&warmer.done)) return error.TestTimedOut;
    try testing.expect(warmer.finished.load(.acquire));
    const next = try Warmer.create();
    defer next.destroy();
    try testing.expectEqual(@as(?*Warmer, null), left_warmers.first);
}

test "a request whose body is not a JSON object is not armed" {
    var fake: FakeProvider = .{};
    defer fake.deinit();
    const warmer = try Warmer.create();
    defer warmer.destroy();
    warmer.arm(.{
        .provider = fake.provider(),
        .model = "anthropic/claude-opus-5.5",
        .session_id = null,
        .agent_trace = .{ .kind = .main },
        .body = "[{\"maxOutputTokens\":10}]",
        .api_key = "key",
        .credential_source = .ai_gateway_api_key,
        .account_id = null,
        .gateway_team = null,
        .started_ms = io_mod.milliTimestamp(),
    });
    try testing.expect(!warmer.state.armed);
    try testing.expect(warmer.task == null);
}

test "cache warming stop: invalidate cancels in-flight ping and keeps warmer reusable for newer epoch" {
    if (comptime !threads) return error.SkipZigTest;
    var fake: FakeProvider = .{ .block = true };
    defer fake.deinit();
    const warmer = try armedForTest(&fake);
    defer warmer.destroy();
    try waitForPing(&fake);

    // Hard invalidate cancels the in-flight snapshot without closing the warmer.
    warmer.invalidate("logout", true);
    try waitForSettled(warmer);
    try testing.expect(!warmer.closing);
    try testing.expectEqual(@as(u64, 1), warmer.state.epoch);
    try testing.expectEqual(@as(usize, 1), fake.pings());

    // Stale epoch 0 arm is ignored.
    warmer.arm(.{
        .provider = fake.provider(),
        .model = "anthropic/claude-opus-5.5",
        .session_id = "s1",
        .agent_trace = .{ .kind = .main },
        .body = test_body,
        .api_key = "tok-old",
        .credential_source = .ai_gateway_api_key,
        .account_id = null,
        .gateway_team = null,
        .started_ms = io_mod.milliTimestamp() - warmer.timing.interval(),
        .epoch = 0,
    });
    try testing.expect(!warmer.state.armed);
    try testing.expectEqual(@as(?*Snapshot, null), warmer.armed);

    // Soft invalidate does not cancel an in-flight snapshot.
    const Probe = struct {
        seen: std.Io.Event = .unset,
        release: std.Io.Event = .unset,
        canceled_at_release: bool = false,
        fn stream(ctx: ?*anyopaque, _: Allocator, request: agent_stream_provider.ModelRequest) anyerror!agent_stream_provider.Result {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const io = io_mod.getIo();
            self.seen.set(io);
            _ = testing_event.setInTime(&self.release);
            self.canceled_at_release = request.cancel_flag.load(.acquire);
            return .{ .completed = .{ .completion = .{ .usage = .{ .cache_read_tokens = 100 } } } };
        }
    };
    var probe: Probe = .{};
    warmer.arm(.{
        .provider = .{ .context = &probe, .stream_fn = Probe.stream },
        .model = "anthropic/claude-opus-5.5",
        .session_id = "s1",
        .agent_trace = .{ .kind = .main },
        .body = test_body,
        .api_key = "tok-new",
        .credential_source = .ai_gateway_api_key,
        .account_id = null,
        .gateway_team = null,
        .started_ms = io_mod.milliTimestamp() - warmer.timing.interval(),
        .epoch = 1,
    });
    try testing.expect(testing_event.setInTime(&probe.seen));
    warmer.invalidate("model", false);
    probe.release.set(io_mod.getIo());
    try waitForSettled(warmer);
    try testing.expect(!probe.canceled_at_release);
    try testing.expectEqual(@as(u64, 2), warmer.state.epoch);

    // Stale arm (valid or invalid body) does not overwrite or disarm a live newer arm.
    warmer.arm(.{
        .provider = fake.provider(),
        .model = "anthropic/claude-opus-5.5",
        .session_id = "s1",
        .agent_trace = .{ .kind = .main },
        .body = test_body,
        .api_key = "tok-2",
        .credential_source = .ai_gateway_api_key,
        .account_id = null,
        .gateway_team = null,
        .started_ms = io_mod.milliTimestamp(),
        .epoch = 2,
    });
    try testing.expect(warmer.state.armed);
    warmer.arm(.{
        .provider = fake.provider(),
        .model = "anthropic/claude-opus-5.5",
        .session_id = "s1",
        .agent_trace = .{ .kind = .main },
        .body = test_body,
        .api_key = "tok-stale",
        .credential_source = .ai_gateway_api_key,
        .account_id = null,
        .gateway_team = null,
        .started_ms = io_mod.milliTimestamp(),
        .epoch = 1,
    });
    try testing.expect(warmer.state.armed);
    warmer.arm(.{
        .provider = fake.provider(),
        .model = "anthropic/claude-opus-5.5",
        .session_id = "s1",
        .agent_trace = .{ .kind = .main },
        .body = "[]",
        .api_key = "tok-stale",
        .credential_source = .ai_gateway_api_key,
        .account_id = null,
        .gateway_team = null,
        .started_ms = io_mod.milliTimestamp(),
        .epoch = 1,
    });
    try testing.expect(warmer.state.armed);
    try testing.expectEqual(@as(u64, 2), warmer.state.epoch);

    // Reuse with fresh epoch 2 actually fires and completes with cancel=false.
    fake.block = false;
    fake.ping_seen.reset();
    warmer.arm(.{
        .provider = fake.provider(),
        .model = "anthropic/claude-opus-5.5",
        .session_id = "s1",
        .agent_trace = .{ .kind = .main },
        .body = test_body,
        .api_key = "tok-2",
        .credential_source = .ai_gateway_api_key,
        .account_id = null,
        .gateway_team = null,
        .started_ms = io_mod.milliTimestamp() - warmer.timing.interval(),
        .epoch = 2,
    });
    try waitForPing(&fake);
    try waitForSettled(warmer);
    try testing.expectEqual(@as(usize, 2), fake.pings());
}

test "cache warming stop: 401 resend stops when invalidated before check, during adopt, before commit, or before second send" {
    if (comptime !threads) return error.SkipZigTest;
    const Mode = enum { before_check, during_adopt_cancel, during_adopt_disarm, after_commit };
    const Harness = struct {
        var active_warmer: ?*Warmer = null;
        var mode: Mode = .before_check;
        var calls: std.atomic.Value(usize) = .init(0);
        var adopt_calls: std.atomic.Value(usize) = .init(0);
        var after_commit_calls: std.atomic.Value(usize) = .init(0);

        fn stream(_: ?*anyopaque, alloc: Allocator, request: agent_stream_provider.ModelRequest) anyerror!agent_stream_provider.Result {
            const n = calls.fetchAdd(1, .acq_rel);
            try request.admission.admit();
            if (n == 0) {
                if (mode == .before_check) active_warmer.?.invalidate("logout", true);
                const detail = try alloc.dupe(u8, "unauthorized");
                return .{ .failed = .{ .kind = .unauthorized, .http_status = .unauthorized, .detail = detail, .ownership = .owned } };
            }
            return error.TestUnexpectedResult;
        }

        fn adopt(snapshot: *Snapshot) bool {
            _ = adopt_calls.fetchAdd(1, .acq_rel);
            switch (mode) {
                .during_adopt_cancel => active_warmer.?.invalidate("logout", true),
                .during_adopt_disarm => active_warmer.?.invalidate("model", false),
                else => {},
            }
            const next_key = std.heap.c_allocator.dupe(u8, "tok-replaced") catch return false;
            std.crypto.secureZero(u8, snapshot.api_key);
            std.heap.c_allocator.free(snapshot.api_key);
            snapshot.api_key = next_key;
            return true;
        }

        fn afterCommit(warmer: *Warmer) void {
            _ = after_commit_calls.fetchAdd(1, .acq_rel);
            if (mode == .after_commit) warmer.invalidate("logout", true);
        }
    };
    defer {
        test_adopt_credential = null;
        test_after_resend_commit = null;
        Harness.active_warmer = null;
    }
    test_adopt_credential = Harness.adopt;
    test_after_resend_commit = Harness.afterCommit;

    for (std.enums.values(Mode)) |case| {
        Harness.mode = case;
        Harness.calls.store(0, .release);
        Harness.adopt_calls.store(0, .release);
        Harness.after_commit_calls.store(0, .release);
        const warmer = try Warmer.create();
        defer warmer.destroy();
        Harness.active_warmer = warmer;
        warmer.timing = .{ .ttl_ms = 2_000, .cap_ms = 12_000 };
        warmer.arm(.{
            .provider = .{ .context = null, .stream_fn = Harness.stream },
            .model = "anthropic/claude-opus-5.5",
            .session_id = "s-401",
            .agent_trace = .{ .kind = .main },
            .body = test_body,
            .api_key = "tok-old",
            .credential_source = .fx_login,
            .account_id = "acct-1",
            .gateway_team = "team-1",
            .started_ms = io_mod.milliTimestamp() - warmer.timing.interval(),
        });
        // Wait until first call ran and the ping settled.
        while (Harness.calls.load(.acquire) == 0) std.atomic.spinLoopHint();
        try waitForSettled(warmer);
        switch (case) {
            .before_check => {
                try testing.expectEqual(@as(usize, 1), Harness.calls.load(.acquire));
                try testing.expectEqual(@as(usize, 0), Harness.adopt_calls.load(.acquire));
            },
            .during_adopt_cancel, .during_adopt_disarm => {
                try testing.expectEqual(@as(usize, 1), Harness.calls.load(.acquire));
                try testing.expectEqual(@as(usize, 1), Harness.adopt_calls.load(.acquire));
            },
            .after_commit => {
                // gateway_step aborts the second sendPing before calling provider.stream when Snapshot.cancel is set.
                try testing.expectEqual(@as(usize, 1), Harness.calls.load(.acquire));
                try testing.expectEqual(@as(usize, 1), Harness.adopt_calls.load(.acquire));
                try testing.expectEqual(@as(usize, 1), Harness.after_commit_calls.load(.acquire));
            },
        }
    }
}

test "cache warming stop: concurrent arm and invalidate stress loop stays race-free" {
    if (comptime !threads) return error.SkipZigTest;
    const io = io_mod.getIo();
    const warmer = try Warmer.create();
    defer warmer.destroy();
    const FastProvider = struct {
        fn stream(_: ?*anyopaque, _: Allocator, request: agent_stream_provider.ModelRequest) anyerror!agent_stream_provider.Result {
            if (request.cancel_flag.load(.acquire)) return error.Cancelled;
            return .{ .completed = .{ .completion = .{ .usage = .{ .cache_read_tokens = 10 } } } };
        }
    };
    const Runner = struct {
        fn armer(w: *Warmer) void {
            for (0..64) |i| {
                w.arm(.{
                    .provider = .{ .context = null, .stream_fn = FastProvider.stream },
                    .model = "anthropic/claude-opus-5.5",
                    .session_id = "stress",
                    .agent_trace = .{ .kind = .main },
                    .body = test_body,
                    .api_key = "tok",
                    .credential_source = .ai_gateway_api_key,
                    .account_id = null,
                    .gateway_team = null,
                    .started_ms = io_mod.milliTimestamp(),
                    .epoch = i,
                });
            }
        }
        fn invalidator(w: *Warmer) void {
            for (0..64) |i| w.invalidate("stress", i % 2 == 0);
        }
    };
    var f1 = try std.Io.concurrent(io, Runner.armer, .{warmer});
    var f2 = try std.Io.concurrent(io, Runner.invalidator, .{warmer});
    f1.await(io);
    f2.await(io);
    warmer.invalidate("done", true);
    try testing.expectEqual(@as(u64, 65), warmer.state.epoch);
    try testing.expect(!warmer.state.armed);
}
