//! Step-scoped worker pool for speculative automatic permission reviews.
//!
//! Workers run strictly pure copies (`auto_classifier.CapturedPacket`) with no
//! observer, status line, or credential refresher. Concurrency is capped at
//! `max_concurrent_reviews`, and each dispatched slot atomically reserves from
//! `TurnReviewCache` only when `unavailable + reserved + 1 < 64` so at least
//! one turn-thread slot remains available (`tests/tla/auto_classifier/ParallelReview.tla`
//! CapBounded, TurnBounded, TurnThreadSlotReserved, NoInFlightAfterSave).
//!
//! Callers must invoke `cancelAndJoin` before any closing save and keep a
//! `defer` safety net (`RULES.md` R3.9). `cancelAndJoin` is idempotent.

const std = @import("std");
const builtin = @import("builtin");
const agent_stream_provider = @import("../stream_provider.zig");
const cond_wait = @import("../../shared/cond_wait.zig");
const credentials = @import("../../auth/credentials.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const io_mod = @import("../../shared/io.zig");
const permission_auto_classifier = @import("../../permissions/auto_classifier.zig");
const runtime_tool_admission = @import("tool_admission.zig");
const testing_allocator = @import("../../shared/testing_allocator.zig");
const types = @import("../../shared/types.zig");

const preflight_enabled = permission_auto_classifier.preflight_enabled;
const Allocator = std.mem.Allocator;
const CapturedPacket = permission_auto_classifier.CapturedPacket;
const CapturedReview = permission_auto_classifier.CapturedReview;
const SharedCaptureContext = permission_auto_classifier.SharedCaptureContext;

/// Maximum in-flight speculative safety review workers per step.
const max_concurrent_reviews: usize = 8;
/// Maximum speculative review packets queued for one step; remaining calls run synchronously.
pub const max_capture_slots: usize = 128;
/// Poll interval while waiting for a slot so cancel, yield, and cooperative
/// pulses wake promptly (`cond_wait.waitUntil`).
const review_wait_poll_ms: i64 = 10;

const SlotState = enum { empty, queued, running, ready, cancelled, skipped };

/// Predicate checked before and during `waitSlot` to abort waiting immediately
/// when permission mode or policy epoch changes mid-step.
const WaitGuard = struct {
    ctx: *const anyopaque,
    still_valid_fn: *const fn (*const anyopaque) bool,
};

const Slot = struct {
    call_index: usize = 0,
    state: SlotState = .empty,
    cancel_flag: std.atomic.Value(bool) = .init(false),
    reserved: bool = false,
    packet: ?CapturedPacket = null,
    captured: ?CapturedReview = null,
    attempt_log: permission_auto_classifier.AttemptLog = .{},
};

/// Owned pool of pre-step speculative review tasks. Default-initializes to an
/// inactive, closed pool so single-call and non-auto steps pay zero allocation.
pub const StepReviewPool = if (preflight_enabled) struct {
    io: ?std.Io = null,
    backing_alloc: ?Allocator = null,
    cache: ?*runtime_tool_admission.TurnReviewCache = null,
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    group: std.Io.Group = .init,
    slots: []Slot = &.{},
    slot_len: usize = 0,
    next_queue_index: usize = 0,
    started: bool = false,
    closed: bool = true,
    shared_context: SharedCaptureContext = .{},

    pub fn init(self: *StepReviewPool, io: std.Io, backing_alloc: Allocator, cache: *runtime_tool_admission.TurnReviewCache, capacity: usize) Allocator.Error!void {
        std.debug.assert(self.slots.len == 0 and !self.started);
        const slots = try backing_alloc.alloc(Slot, capacity);
        @memset(slots, .{});
        self.* = .{ .io = io, .backing_alloc = backing_alloc, .cache = cache, .slots = slots, .closed = false };
    }

    pub fn isInitialized(self: *const StepReviewPool) bool {
        return self.slots.len > 0 and !self.closed;
    }

    pub fn isFull(self: *const StepReviewPool) bool {
        return self.slots.len > 0 and self.slot_len >= self.slots.len;
    }

    /// Transfers ownership of step-invariant capture memory to the pool before `start`.
    pub fn attachSharedContext(self: *StepReviewPool, ctx: SharedCaptureContext) void {
        std.debug.assert(!self.started and !self.closed and !self.shared_context.isPopulated());
        self.shared_context = ctx;
    }

    pub fn enqueue(self: *StepReviewPool, call_index: usize, packet: CapturedPacket) void {
        std.debug.assert(!self.started and !self.closed and self.slot_len < self.slots.len);
        self.slots[self.slot_len] = .{ .call_index = call_index, .state = .queued, .packet = packet };
        self.slot_len += 1;
    }

    pub fn shouldStart(self: *const StepReviewPool) bool {
        return self.slot_len > 1 or (self.slot_len == 1 and self.slots[0].call_index > 0);
    }

    pub fn start(self: *StepReviewPool) void {
        if (self.started or self.closed or self.slot_len == 0) return;
        const io = self.io orelse return;
        var launched: usize = 0;
        for (0..@min(self.slot_len, max_concurrent_reviews)) |_| {
            self.group.concurrent(io, workerMain, .{self}) catch |err| {
                debug_trace.logf("permission", "event=step_review_worker_spawn_failed launched={d} err={s}", .{ launched, @errorName(err) });
                break;
            };
            launched += 1;
        }
        if (launched == 0) {
            self.cancelAndJoin();
            return;
        }
        self.started = true;
    }

    /// Cancels a single call's speculative slot without altering the turn cancel flag.
    pub fn cancelSlot(self: *StepReviewPool, call_index: usize) void {
        if (self.closed) return;
        const io = self.io orelse return;
        const idx = self.findSlotIndex(call_index) orelse return;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const slot = &self.slots[idx];
        slot.cancel_flag.store(true, .seq_cst);
        if (slot.state == .queued) slot.state = .cancelled;
        self.cond.broadcast(io);
    }

    pub fn waitSlot(self: *StepReviewPool, call_index: usize, turn_cancel: *std.atomic.Value(bool), yield_flag: ?*const std.atomic.Value(bool), cooperative_pulse: ?agent_stream_provider.CooperativePulse, guard: ?WaitGuard) anyerror!?*const CapturedReview {
        if (!self.started or self.closed) return null;
        if (guard) |g| if (!g.still_valid_fn(g.ctx)) {
            self.cancelAndJoin();
            return null;
        };
        const io = self.io orelse return null;
        const slot = &self.slots[self.findSlotIndex(call_index) orelse return null];
        const Ready = struct {
            slot: *const Slot,
            closed: *const bool,
            pub fn done(r: @This()) bool {
                return r.closed.* or (r.slot.state != .queued and r.slot.state != .running);
            }
        };
        const limit: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(review_wait_poll_ms), .clock = .awake } };
        while (true) {
            if (guard) |g| if (!g.still_valid_fn(g.ctx)) {
                self.cancelAndJoin();
                return null;
            };
            self.mutex.lockUncancelable(io);
            if (self.closed or slot.state == .ready or (slot.state != .queued and slot.state != .running)) {
                const res = if (!self.closed and slot.state == .ready) (if (slot.captured) |*c| c else null) else null;
                self.mutex.unlock(io);
                return res;
            }
            var ready = false;
            const canceled = if (turn_cancel.load(.seq_cst)) false else if (cond_wait.waitUntil(io, &self.cond, &self.mutex, limit, Ready{ .slot = slot, .closed = &self.closed })) |r| blk: {
                ready = r;
                break :blk false;
            } else |_| true;
            self.mutex.unlock(io);
            if (canceled) return self.abortWait(error.Cancelled);
            if (ready) continue;
            if (agent_stream_provider.cancelledAfterPulse(turn_cancel, cooperative_pulse) catch |err| return self.abortWait(err)) return self.abortWait(error.Cancelled);
            if (yield_flag) |flag| if (flag.load(.seq_cst)) {
                self.cancelAndJoin();
                return null;
            };
        }
    }

    fn abortWait(self: *StepReviewPool, err: anyerror) anyerror {
        self.cancelAndJoin();
        return err;
    }

    pub fn cancelAndJoin(self: *StepReviewPool) void {
        if (self.closed) return;
        const io = self.io orelse {
            self.closed = true;
            return;
        };
        self.mutex.lockUncancelable(io);
        self.closed = true;
        for (self.slots[0..self.slot_len]) |*slot| {
            slot.cancel_flag.store(true, .seq_cst);
            if (slot.state == .queued) slot.state = .cancelled;
        }
        self.cond.broadcast(io);
        self.mutex.unlock(io);
        if (self.started) {
            // `std.Io.Group.cancel` requests cancelation and joins every member task.
            self.group.cancel(io);
            self.started = false;
        }
        for (self.slots[0..self.slot_len]) |*slot| {
            if (slot.reserved) if (self.cache) |cache| cache.releaseSlot();
            slot.reserved = false;
            if (slot.packet) |*pkt| pkt.deinit();
            slot.packet = null;
            slot.captured = null;
        }
        if (self.slots.len > 0) self.backing_alloc.?.free(self.slots);
        self.slots = &.{};
        self.slot_len = 0;
        self.shared_context.deinit();
    }

    fn findSlotIndex(self: *const StepReviewPool, call_index: usize) ?usize {
        for (self.slots[0..self.slot_len], 0..) |*slot, idx| {
            if (slot.call_index == call_index) return idx;
        }
        return null;
    }

    fn workerMain(self: *StepReviewPool) void {
        while (true) {
            const slot_index = self.claimNextSlot() orelse return;
            self.runSlot(slot_index);
        }
    }

    fn claimNextSlot(self: *StepReviewPool) ?usize {
        const io = self.io.?;
        const cache = self.cache.?;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (self.next_queue_index < self.slot_len) {
            if (self.closed) return null;
            const idx = self.next_queue_index;
            self.next_queue_index += 1;
            const slot = &self.slots[idx];
            if (slot.state != .queued) continue;
            if (slot.cancel_flag.load(.acquire)) {
                slot.state = .cancelled;
                self.cond.broadcast(io);
                continue;
            }
            if (!cache.tryReserveSlot()) {
                slot.state = .skipped;
                self.cond.broadcast(io);
                continue;
            }
            slot.reserved = true;
            slot.state = .running;
            return idx;
        }
        return null;
    }

    fn runSlot(self: *StepReviewPool, slot_index: usize) void {
        const cache = self.cache.?;
        const backing = self.backing_alloc.?;
        const slot = &self.slots[slot_index];
        const pkt = &slot.packet.?;
        defer pkt.clearCredential();

        const started_ms = io_mod.milliTimestamp();
        var classifier = pkt.classifier;
        classifier.provider_input.cancel_flag = &slot.cancel_flag;
        var request = pkt.request;
        slot.attempt_log = .{};
        request.attempt_log = &slot.attempt_log;
        var caution_confirm_deferred = false;
        request.caution_confirmation = .{ .defer_confirm = &caution_confirm_deferred };
        const refreshable_source = if (classifier.provider_input.credential_source) |src| credentials.sourceRenewsAfterRejection(src) else false;

        var call_arena = std.heap.ArenaAllocator.init(backing);
        defer call_arena.deinit();
        const raw_outcome = classifier.review(call_arena.allocator(), request) catch |err| return self.releaseAndFinish(slot, if (err == error.Cancelled) .cancelled else .skipped);
        const finished_ms = io_mod.milliTimestamp();
        if (slot.cancel_flag.load(.acquire)) return self.releaseAndFinish(slot, .cancelled);
        const stored_outcome: permission_auto_classifier.ParseOutcome = switch (raw_outcome) {
            .valid => |res| .{ .valid = .{ .risk = res.risk, .decision = res.decision, .rationale = pkt.arena.allocator().dupe(u8, res.rationale) catch return self.releaseAndFinish(slot, .skipped) } },
            .evidence_incomplete => .evidence_incomplete,
            .invalid => |reason| .{ .invalid = reason },
        };
        const is_401 = refreshable_source and permission_auto_classifier.isAuthenticationRejected(stored_outcome, &slot.attempt_log);
        const is_unavailable = !is_401 and stored_outcome != .evidence_incomplete and permission_auto_classifier.hostDisposition(stored_outcome) == .unavailable;
        if (is_unavailable) cache.commitUnavailableSlot() else cache.releaseSlot();
        self.finishSlot(slot, .ready, .{
            .evidence_digest = pkt.evidence_digest,
            .started_ms = started_ms,
            .finished_ms = finished_ms,
            .attempt_log = slot.attempt_log,
            .result = if (is_401)
                .{ .needs_auth_refresh = .{ .outcome = stored_outcome, .credential_digest = pkt.credential_digest } }
            else
                .{ .completed = .{ .outcome = stored_outcome, .caution_confirm_deferred = caution_confirm_deferred, .unavailable_committed = is_unavailable } },
        });
    }

    fn releaseAndFinish(self: *StepReviewPool, slot: *Slot, next_state: SlotState) void {
        self.cache.?.releaseSlot();
        self.finishSlot(slot, next_state, null);
    }

    fn finishSlot(self: *StepReviewPool, slot: *Slot, next_state: SlotState, captured: ?CapturedReview) void {
        const io = self.io.?;
        self.mutex.lockUncancelable(io);
        slot.reserved = false;
        slot.captured = captured;
        slot.state = next_state;
        self.cond.broadcast(io);
        self.mutex.unlock(io);
    }
} else struct {
    pub fn cancelAndJoin(_: *@This()) void {}
};

const TestPacket = struct {
    fn make(
        backing: Allocator,
        call_id: []const u8,
        credential: []const u8,
        classifier: permission_auto_classifier.Classifier,
        capability: ?permission_auto_classifier.OwnedCapability,
    ) !CapturedPacket {
        var arena = std.heap.ArenaAllocator.init(backing);
        errdefer arena.deinit();
        const a = arena.allocator();
        const owned_cred = try backing.dupe(u8, credential);
        errdefer backing.free(owned_cred);
        const dup_id = try a.dupe(u8, call_id);
        const calls = try a.alloc(types.ToolCall, 1);
        calls[0] = .{ .id = dup_id, .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"echo hi\"}" };
        var cls = classifier;
        cls.provider_input.credential = owned_cred;
        return .{
            .backing_alloc = backing,
            .arena = arena,
            .classifier = cls,
            .request = .{
                .review_turn = .{
                    .model = "openai/gpt-test",
                    .pending_assistant = .{ .role = .assistant, .tool_calls = calls },
                    .target_call_id = dup_id,
                    .origin = .root,
                },
                .targets = &.{},
                .action = .{ .tool = .{ .tool_name = "shell", .arguments_json = calls[0].arguments_json } },
            },
            .owned_credential = owned_cred,
            .credential_digest = @splat(1),
            .evidence_digest = @splat(2),
            .owned_capability = capability,
        };
    }
};

test "StepReviewPool runs N=4 concurrently via barrier and caps N=10 at max_concurrent_reviews" {
    if (comptime builtin.single_threaded) return;
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    const Barrier = struct {
        target: usize,
        mutex: std.Io.Mutex = .init,
        cond: std.Io.Condition = .init,
        arrived: usize = 0,
        in_flight: usize = 0,
        max_in_flight: usize = 0,
        released: bool = false,

        fn review(raw: ?*anyopaque, a: Allocator, _: permission_auto_classifier.ProviderInput, _: permission_auto_classifier.ReviewRequest) anyerror!permission_auto_classifier.ParseOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const tio = std.testing.io;
            self.mutex.lockUncancelable(tio);
            self.arrived += 1;
            self.in_flight += 1;
            if (self.in_flight > self.max_in_flight) self.max_in_flight = self.in_flight;
            if (self.arrived >= self.target) {
                self.released = true;
                self.cond.broadcast(tio);
            }
            const Done = struct {
                released: *const bool,
                pub fn done(d: @This()) bool {
                    return d.released.*;
                }
            };
            while (!self.released) {
                _ = cond_wait.waitUntil(tio, &self.cond, &self.mutex, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }, Done{ .released = &self.released }) catch break;
            }
            self.in_flight -= 1;
            self.mutex.unlock(tio);
            return .{ .valid = .{ .risk = .low, .decision = .clear, .rationale = try a.dupe(u8, "ok") } };
        }
    };

    for ([_]struct { n: usize, expected_max: usize }{
        .{ .n = 4, .expected_max = 4 },
        .{ .n = 10, .expected_max = max_concurrent_reviews },
    }) |case| {
        var cache: runtime_tool_admission.TurnReviewCache = .{};
        defer cache.deinit(alloc);
        var barrier: Barrier = .{ .target = case.expected_max };
        var pool: StepReviewPool = .{};
        try pool.init(io, alloc, &cache, case.n);
        defer pool.cancelAndJoin();
        for (0..case.n) |i| {
            var id_buf: [16]u8 = undefined;
            const id = try std.mem.print(&id_buf, "c{d}", .{i});
            pool.enqueue(i, try TestPacket.make(alloc, id, "tok", .{
                .provider = .{ .context = &barrier, .review_fn = Barrier.review },
            }, null));
        }
        pool.start();
        var cancel: std.atomic.Value(bool) = .init(false);
        for (0..case.n) |i| {
            const cap = (try pool.waitSlot(i, &cancel, null, null, null)).?;
            try std.testing.expectEqual(permission_auto_classifier.Decision.clear, cap.result.completed.outcome.valid.decision);
        }
        try std.testing.expectEqual(case.expected_max, barrier.max_in_flight);
        try std.testing.expectEqual(@as(usize, 0), cache.reserved_reviews);
    }
}

test "StepReviewPool streams call 0 while slot 1 blocks and cancelSlot preserves turn flag" {
    if (comptime builtin.single_threaded) return;
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    const Gate = struct {
        slot1_entered: std.Io.Event = .unset,
        slot1_saw_cancel: std.atomic.Value(bool) = .init(false),
        mutex: std.Io.Mutex = .init,
        cond: std.Io.Condition = .init,

        fn review(raw: ?*anyopaque, a: Allocator, input: permission_auto_classifier.ProviderInput, req: permission_auto_classifier.ReviewRequest) anyerror!permission_auto_classifier.ParseOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (std.mem.eql(u8, req.review_turn.target_call_id, "c0")) {
                return .{ .valid = .{ .risk = .low, .decision = .clear, .rationale = try a.dupe(u8, "fast") } };
            }
            const flag = input.cancel_flag.?;
            self.slot1_entered.set(std.testing.io);
            const Done = struct {
                flag: *const std.atomic.Value(bool),
                pub fn done(d: @This()) bool {
                    return d.flag.load(.seq_cst);
                }
            };
            self.mutex.lockUncancelable(std.testing.io);
            defer self.mutex.unlock(std.testing.io);
            while (!flag.load(.seq_cst)) {
                _ = cond_wait.waitUntil(std.testing.io, &self.cond, &self.mutex, .{ .duration = .{ .raw = .fromMilliseconds(5), .clock = .awake } }, Done{ .flag = flag }) catch break;
            }
            self.slot1_saw_cancel.store(flag.load(.seq_cst), .seq_cst);
            return error.Cancelled;
        }
    };

    var cache: runtime_tool_admission.TurnReviewCache = .{};
    defer cache.deinit(alloc);
    var gate: Gate = .{};
    var pool: StepReviewPool = .{};
    try pool.init(io, alloc, &cache, 2);
    defer pool.cancelAndJoin();
    const cls: permission_auto_classifier.Classifier = .{ .provider = .{ .context = &gate, .review_fn = Gate.review } };
    pool.enqueue(0, try TestPacket.make(alloc, "c0", "tok0", cls, null));
    pool.enqueue(1, try TestPacket.make(alloc, "c1", "tok1", cls, null));
    pool.start();

    var turn_cancel: std.atomic.Value(bool) = .init(false);
    const first = (try pool.waitSlot(0, &turn_cancel, null, null, null)).?;
    try std.testing.expectEqualStrings("fast", first.result.completed.outcome.valid.rationale);

    try gate.slot1_entered.wait(io);
    pool.cancelSlot(1);
    try std.testing.expect(!turn_cancel.load(.seq_cst));
    try std.testing.expect((try pool.waitSlot(1, &turn_cancel, null, null, null)) == null);
    try std.testing.expect(gate.slot1_saw_cancel.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), cache.reserved_reviews);
}

test "StepReviewPool cancelAndJoin zeroes secrets, destroys capabilities, releases reservations, and is idempotent" {
    if (comptime builtin.single_threaded) return;
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    const Cap = struct {
        destroyed: *std.atomic.Value(usize),
        fn destroy(a: Allocator, raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            _ = self.destroyed.fetchAdd(1, .seq_cst);
            a.destroy(self);
        }
    };
    const Hold = struct {
        entered: std.Io.Event = .unset,
        fn review(raw: ?*anyopaque, _: Allocator, input: permission_auto_classifier.ProviderInput, _: permission_auto_classifier.ReviewRequest) anyerror!permission_auto_classifier.ParseOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.entered.set(std.testing.io);
            var m: std.Io.Mutex = .init;
            var c: std.Io.Condition = .init;
            const Done = struct {
                flag: *const std.atomic.Value(bool),
                pub fn done(d: @This()) bool {
                    return d.flag.load(.seq_cst);
                }
            };
            m.lockUncancelable(std.testing.io);
            defer m.unlock(std.testing.io);
            while (!input.cancel_flag.?.load(.seq_cst)) {
                _ = cond_wait.waitUntil(std.testing.io, &c, &m, .{ .duration = .{ .raw = .fromMilliseconds(5), .clock = .awake } }, Done{ .flag = input.cancel_flag.? }) catch break;
            }
            return error.Cancelled;
        }
    };

    var scan: testing_allocator.ReleaseScan = .{ .needle = "TOP_SECRET_REVIEW_KEY" };
    var cache: runtime_tool_admission.TurnReviewCache = .{};
    defer cache.deinit(alloc);
    var destroyed: std.atomic.Value(usize) = .init(0);
    const cap_ptr = try scan.allocator().create(Cap);
    cap_ptr.* = .{ .destroyed = &destroyed };
    var hold: Hold = .{};
    var pool: StepReviewPool = .{};
    try pool.init(io, scan.allocator(), &cache, 1);
    pool.enqueue(0, try TestPacket.make(scan.allocator(), "c0", "TOP_SECRET_REVIEW_KEY", .{
        .provider = .{ .context = &hold, .review_fn = Hold.review },
    }, .{ .ptr = cap_ptr, .destroy_fn = Cap.destroy }));
    pool.start();
    try hold.entered.wait(io);

    pool.cancelAndJoin();
    pool.cancelAndJoin();
    try std.testing.expectEqual(@as(usize, 1), destroyed.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), cache.reserved_reviews);
    try scan.expectWiped();
}

test "StepReviewPool returns needs_auth_refresh on refreshable 401 and releases reservation" {
    if (comptime builtin.single_threaded) return;
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    const Unauth = struct {
        fn review(_: ?*anyopaque, _: Allocator, _: permission_auto_classifier.ProviderInput, req: permission_auto_classifier.ReviewRequest) anyerror!permission_auto_classifier.ParseOutcome {
            const log = req.attempt_log.?;
            log.items[0] = .{ .result = .permanent_failure, .elapsed_ms = 1, .http_status = 401, .authentication_rejected = true };
            log.len = 1;
            return .{ .invalid = .transport_permanent };
        }
    };
    var cache: runtime_tool_admission.TurnReviewCache = .{};
    defer cache.deinit(alloc);
    var pool: StepReviewPool = .{};
    try pool.init(io, alloc, &cache, 1);
    defer pool.cancelAndJoin();
    pool.enqueue(0, try TestPacket.make(alloc, "c0", "stale", .{
        .provider = .{ .review_fn = Unauth.review },
        .provider_input = .{ .credential_source = .fx_login },
    }, null));
    pool.start();
    var cancel: std.atomic.Value(bool) = .init(false);
    const cap = (try pool.waitSlot(0, &cancel, null, null, null)).?;
    try std.testing.expect(cap.result == .needs_auth_refresh);
    try std.testing.expectEqual(@as(usize, 0), cache.reserved_reviews);
    try std.testing.expectEqual(@as(usize, 0), cache.unavailable_reviews);

    // Static API key 401 is not refreshable and commits unavailable immediately.
    var static_pool: StepReviewPool = .{};
    try static_pool.init(io, alloc, &cache, 1);
    defer static_pool.cancelAndJoin();
    static_pool.enqueue(0, try TestPacket.make(alloc, "c1", "static", .{
        .provider = .{ .review_fn = Unauth.review },
        .provider_input = .{ .credential_source = .ai_gateway_api_key },
    }, null));
    static_pool.start();
    const static_cap = (try static_pool.waitSlot(0, &cancel, null, null, null)).?;
    try std.testing.expect(static_cap.result == .completed);
    try std.testing.expect(static_cap.result.completed.unavailable_committed);
    try std.testing.expectEqual(@as(usize, 1), cache.unavailable_reviews);
}

test "StepReviewPool waitSlot exits and cancels pool on mid-wait guard flip, and cancelAndJoin reclaims turn budget" {
    if (comptime builtin.single_threaded) return;
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    const Blocker = struct {
        entered: std.Io.Event = .unset,
        fn review(raw: ?*anyopaque, _: Allocator, input: permission_auto_classifier.ProviderInput, _: permission_auto_classifier.ReviewRequest) anyerror!permission_auto_classifier.ParseOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.entered.set(std.testing.io);
            var m: std.Io.Mutex = .init;
            var c: std.Io.Condition = .init;
            const Done = struct {
                flag: *const std.atomic.Value(bool),
                pub fn done(d: @This()) bool {
                    return d.flag.load(.seq_cst);
                }
            };
            m.lockUncancelable(std.testing.io);
            defer m.unlock(std.testing.io);
            while (!input.cancel_flag.?.load(.seq_cst)) {
                _ = cond_wait.waitUntil(std.testing.io, &c, &m, .{ .duration = .{ .raw = .fromMilliseconds(5), .clock = .awake } }, Done{ .flag = input.cancel_flag.? }) catch break;
            }
            return error.Cancelled;
        }
    };
    const GuardState = struct {
        valid: std.atomic.Value(bool) = .init(true),
        fn check(raw: *const anyopaque) bool {
            const self: *const @This() = @ptrCast(@alignCast(raw));
            return self.valid.load(.seq_cst);
        }
    };

    var cache: runtime_tool_admission.TurnReviewCache = .{};
    defer cache.deinit(alloc);
    // Start at unavailable=62: worker c0 reserves slot 63, leaving 1 slot for turn thread.
    cache.unavailable_reviews = 62;
    var blocker: Blocker = .{};
    var guard_state: GuardState = .{};
    var pool: StepReviewPool = .{};
    try pool.init(io, alloc, &cache, 2);
    defer pool.cancelAndJoin();
    const cls: permission_auto_classifier.Classifier = .{ .provider = .{ .context = &blocker, .review_fn = Blocker.review } };
    pool.enqueue(0, try TestPacket.make(alloc, "c0", "tok", cls, null));
    pool.enqueue(1, try TestPacket.make(alloc, "c1", "tok", cls, null));
    pool.start();
    try blocker.entered.wait(io);
    // An uncaptured turn-thread failure pushes unavailable+reserved to 64 (starving next uncaptured call).
    try std.testing.expect(cache.reviewAttemptAvailable());
    cache.budget_mutex.lockUncancelable(io);
    cache.unavailable_reviews = 63;
    cache.budget_mutex.unlock(io);
    try std.testing.expect(!cache.reviewAttemptAvailable());

    var seen: cond_wait.TestWaker = .{ .condition = &pool.cond, .mutex = &pool.mutex };
    seen.watch();
    defer seen.unwatch();
    const Flipper = struct {
        waiting: *std.Io.Event,
        state: *GuardState,
        fn run(self: @This()) void {
            self.waiting.wait(std.testing.io) catch return;
            self.state.valid.store(false, .seq_cst);
        }
    };
    const thread = try std.Thread.spawn(.{}, Flipper.run, .{Flipper{ .waiting = &seen.waiting, .state = &guard_state }});
    defer thread.join();
    var cancel: std.atomic.Value(bool) = .init(false);
    const res = try pool.waitSlot(0, &cancel, null, null, .{ .ctx = &guard_state, .still_valid_fn = GuardState.check });
    try std.testing.expect(res == null);
    try std.testing.expect(!cancel.load(.seq_cst));
    // Reclaiming canceled the speculative worker, restoring the turn-thread slot (63 < 64).
    try std.testing.expectEqual(@as(usize, 0), cache.reserved_reviews);
    try std.testing.expect(cache.reviewAttemptAvailable());
}

test "StepReviewPool workers read attached SharedCaptureContext after CaptureBudget exits scope" {
    if (comptime !preflight_enabled or builtin.single_threaded) return;
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    const Reader = struct {
        seen: std.atomic.Value(usize) = .init(0),
        fn review(raw: ?*anyopaque, a: Allocator, _: permission_auto_classifier.ProviderInput, req: permission_auto_classifier.ReviewRequest) anyerror!permission_auto_classifier.ParseOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (!std.mem.eql(u8, req.review_turn.model, "shared/model")) return error.TestExpectedEqual;
            if (!std.mem.eql(u8, req.review_turn.trusted_root_context, "shared root")) return error.TestExpectedEqual;
            _ = self.seen.fetchAdd(1, .seq_cst);
            const rationale = try a.alloc(u8, 512);
            @memset(rationale, 'r');
            return .{ .valid = .{ .risk = .low, .decision = .clear, .rationale = rationale } };
        }
    };

    var cache: runtime_tool_admission.TurnReviewCache = .{};
    defer cache.deinit(alloc);
    var reader: Reader = .{};
    const cls: permission_auto_classifier.Classifier = .{ .provider = .{ .context = &reader, .review_fn = Reader.review } };
    var pool: StepReviewPool = .{};
    try pool.init(io, alloc, &cache, 2);
    defer pool.cancelAndJoin();
    {
        var budget: permission_auto_classifier.CaptureBudget = .{ .child = alloc, .limit = 4096 };
        const ba = budget.allocator();
        var shared_arena = std.heap.ArenaAllocator.init(ba);
        errdefer shared_arena.deinit();
        const sa = shared_arena.allocator();
        const s_model = try sa.dupe(u8, "shared/model");
        const s_root = try sa.dupe(u8, "shared root");
        shared_arena.child_allocator = alloc;
        var shared: SharedCaptureContext = .{ .arena = shared_arena, .model = s_model, .trusted_root_context = s_root };
        errdefer shared.deinit();
        for ([_][]const u8{ "c0", "c1" }, 0..) |id, i| {
            var pkt_arena = std.heap.ArenaAllocator.init(ba);
            errdefer pkt_arena.deinit();
            const pa = pkt_arena.allocator();
            const dup_id = try pa.dupe(u8, id);
            const calls = try pa.alloc(types.ToolCall, 1);
            calls[0] = .{ .id = dup_id, .name = "shell", .arguments_json = "{}" };
            pkt_arena.child_allocator = alloc;
            pool.enqueue(i, .{
                .backing_alloc = alloc,
                .arena = pkt_arena,
                .classifier = cls,
                .request = .{
                    .review_turn = .{ .model = shared.model, .pending_assistant = .{ .role = .assistant, .tool_calls = calls }, .target_call_id = dup_id, .origin = .root, .trusted_root_context = shared.trusted_root_context },
                    .targets = &.{},
                    .action = .{ .tool = .{ .tool_name = "shell", .arguments_json = calls[0].arguments_json } },
                },
                .owned_credential = &.{},
                .credential_digest = @splat(0),
                .evidence_digest = @splat(0),
            });
        }
        try std.testing.expect(pool.isFull());
        pool.attachSharedContext(shared);
    }
    pool.start();
    var cancel: std.atomic.Value(bool) = .init(false);
    for (0..2) |i| {
        const cap = (try pool.waitSlot(i, &cancel, null, null, null)).?;
        try std.testing.expectEqual(@as(usize, 512), cap.result.completed.outcome.valid.rationale.len);
    }
    try std.testing.expectEqual(@as(usize, 2), reader.seen.load(.seq_cst));
    pool.cancelAndJoin();
    pool.cancelAndJoin();

    var unstarted: StepReviewPool = .{};
    try unstarted.init(io, alloc, &cache, 1);
    defer unstarted.cancelAndJoin();
    var u_arena = std.heap.ArenaAllocator.init(alloc);
    errdefer u_arena.deinit();
    const u_model = try u_arena.allocator().dupe(u8, "m");
    unstarted.attachSharedContext(.{ .arena = u_arena, .model = u_model });
    unstarted.cancelAndJoin();
    unstarted.cancelAndJoin();
}

test "StepReviewPool supports sparse call_index at or above capacity for waitSlot and cancelSlot" {
    if (comptime !preflight_enabled or builtin.single_threaded) return;
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    const Echo = struct {
        fn review(_: ?*anyopaque, a: Allocator, _: permission_auto_classifier.ProviderInput, req: permission_auto_classifier.ReviewRequest) anyerror!permission_auto_classifier.ParseOutcome {
            return .{ .valid = .{ .risk = .low, .decision = .clear, .rationale = try a.dupe(u8, req.review_turn.target_call_id) } };
        }
    };

    var cache: runtime_tool_admission.TurnReviewCache = .{};
    defer cache.deinit(alloc);
    var pool: StepReviewPool = .{};
    try pool.init(io, alloc, &cache, 2);
    defer pool.cancelAndJoin();
    const cls: permission_auto_classifier.Classifier = .{ .provider = .{ .review_fn = Echo.review } };
    pool.enqueue(128, try TestPacket.make(alloc, "c128", "tok", cls, null));
    pool.enqueue(200, try TestPacket.make(alloc, "c200", "tok", cls, null));
    try std.testing.expect(pool.isFull());
    pool.cancelSlot(200);
    pool.start();

    var cancel: std.atomic.Value(bool) = .init(false);
    try std.testing.expect((try pool.waitSlot(0, &cancel, null, null, null)) == null);
    const cap = (try pool.waitSlot(128, &cancel, null, null, null)).?;
    try std.testing.expectEqualStrings("c128", cap.result.completed.outcome.valid.rationale);
    try std.testing.expect((try pool.waitSlot(200, &cancel, null, null, null)) == null);
}
