//! Dev-only asynchronous background compaction (`-Dasync-compaction=true`).
//! Runs one `std.Io.Group.concurrent` task per session on a deep-copied snapshot,
//! staging record writes, call records, and usage receipts until the pre-send gate.

const std = @import("std");
const build_options = @import("build_options");
const builtin_gateway = if (enabled) @import("../../../builtins/gateway.zig") else struct {};
const agent_stream_provider = @import("../stream_provider.zig");
const worker_runtime = @import("../worker_runtime.zig");
const model_call_record = @import("model_call_record.zig");
const request_image_budget = @import("request_image_budget.zig");
const text_completion = @import("text_completion.zig");
const compactor = @import("../../compactor/compactor.zig");
const image_route = @import("../../images/image_route.zig");
const model_capabilities = @import("../../config/model_capabilities.zig");
const recovery = @import("../../recovery/recovery.zig");
const session_usage = @import("../../session_usage/session_usage.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const input_loop_guard = @import("../../shared/input_loop_guard.zig");
const io_mod = @import("../../shared/io.zig");
const mem_utils = @import("../../shared/mem_utils.zig");
const types = @import("../../shared/types.zig");

const Allocator = std.mem.Allocator;
const TraceCtx = debug_trace.TraceContext;
const FailInfo = text_completion.FailureInfo;
const c_alloc = std.heap.c_allocator;
const scope = "context_compaction";

pub const enabled = build_options.async_compaction;
const max_concurrent_jobs: usize = 4;
const max_staged_bytes: usize = 4 * 1024 * 1024;
const max_backoff_ms: u32 = 300_000;
const job_deadline_ms: i64 = 3_600_000;

const Outcome = enum { running, ready, failed, cancelled };
const CloseSink = struct { ctx: *anyopaque, push: *const fn (*anyopaque, worker_runtime.WorkerEvent) anyerror!void };
const UsageEntry = struct { stopped: bool, receipt: session_usage.Receipt };
const StagedEntry = struct { name: []u8, content: []u8 };
const SnapshotMeta = struct {
    capabilities: model_capabilities.Capabilities,
    raw_turns: usize,
    compaction_count: usize,
    rewrite_epoch: u64,
    early_key: u64,
    validation_key: u64,
    auth_key: u64,
};
const LaunchInput = struct {
    caller: text_completion.CompactorCaller,
    req: compactor.Request,
    meta: SnapshotMeta,
    close_sink: CloseSink,
};

pub const Job = if (enabled) struct {
    arena_state: std.heap.ArenaAllocator,
    caller: text_completion.CompactorCaller,
    req: compactor.Request,
    meta: SnapshotMeta,
    api_key_buf: []u8,
    billing: ?session_usage.Billing,
    has_records: bool,
    started_ms: i64,
    finished_at_ms: i64 = 0,
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    discarded: bool = false,
    live_shown_count: usize = 0,
    task_started: bool = false,
    limit_exceeded: bool = false,
    group: std.Io.Group = .init,
    left_next: ?*Job = null,
    existing_records: []const []const u8 = &.{},
    staged: std.ArrayList(StagedEntry) = .empty,
    staged_bytes: usize = 0,
    calls: std.ArrayList(types.ModelCallRecord) = .empty,
    usages: std.ArrayList(UsageEntry) = .empty,
    outcome: Outcome = .running,
    result: ?compactor.Result = null,
    failure: text_completion.FailureInfo = .{},
    failure_err: anyerror = error.ModelFailed,

    const store_vtable: compactor.Store.VTable = .{ .write = stageWrite, .list = stageList, .read = stageRead };
    fn from(ctx: *anyopaque) *Job {
        return @ptrCast(@alignCast(ctx));
    }
    pub noinline fn buildCancelledRecord(self: *const Job, now_ms: i64) types.ModelCallRecord {
        const c = &self.caller;
        const lbl = c.provider.label();
        return model_call_record.ofError(lbl, c.model, .compaction, self.started_ms, now_ms, true, error.Cancelled);
    }
    pub noinline fn rewriteCompleted(self: *Job, outcome: types.ModelCallOutcome, fail: ?[]const u8, clr: bool) void {
        var cur = outcome;
        var i = self.calls.items.len;
        while (i > 0) : (i -= 1) {
            const rec = &self.calls.items[i - 1];
            if (rec.purpose != .compaction or rec.outcome != .completed) continue;
            rec.outcome = cur;
            if (cur == outcome) {
                if (clr) rec.finish = null;
                if (fail) |t| rec.failure = dupeU8(self.arena_state.allocator(), t) catch t;
            } else rec.failure = null;
            if (cur == .failed) cur = .cancelled;
        }
    }
    pub fn flushStaged(self: *const Job, dest: compactor.Store, alloc: Allocator) compactor.Store.Error!void {
        for (self.staged.items) |e| try dest.write(alloc, e.name, e.content);
    }
    pub noinline fn destroy(self: *Job) void {
        if (self.result) |*r| r.deinit();
        std.crypto.secureZero(u8, self.api_key_buf);
        mem_utils.deinit_arena_ref(&self.arena_state);
        c_alloc.destroy(self);
    }
    fn capabilitiesFn(ctx: *anyopaque, _: []const u8) model_capabilities.Capabilities {
        return from(ctx).meta.capabilities;
    }
    fn recordCall(ctx: *anyopaque, value: types.ModelCallRecord) void {
        const self = from(ctx);
        const a = self.arena_state.allocator();
        if (types.dupeModelCallRecord(a, value)) |dup| self.calls.append(a, dup) catch {} else |_| {}
    }
    fn recordUsage(ctx: *anyopaque, r: *const session_usage.Receipt) void {
        const s = from(ctx);
        s.usages.append(s.arena_state.allocator(), .{ .stopped = false, .receipt = r.* }) catch {};
    }
    fn recordStoppedUsage(ctx: *anyopaque, r: *const session_usage.Receipt) void {
        const s = from(ctx);
        s.usages.append(s.arena_state.allocator(), .{ .stopped = true, .receipt = r.* }) catch {};
    }

    fn stageWrite(ctx: *anyopaque, _: Allocator, name: []const u8, content: []const u8) compactor.Store.Error!void {
        const self = from(ctx);
        if (self.staged_bytes +| content.len > max_staged_bytes) {
            self.limit_exceeded = true;
            return error.TooLarge;
        }
        self.staged_bytes += content.len;
        const a = self.arena_state.allocator();
        const owned = try dupeU8(a, content);
        for (self.staged.items) |*e| if (std.mem.eql(u8, e.name, name)) {
            e.content = owned;
            return;
        };
        try self.staged.append(a, .{ .name = try dupeU8(a, name), .content = owned });
    }

    fn stageList(ctx: *anyopaque, arena: Allocator) compactor.Store.Error![]const []const u8 {
        const self = from(ctx);
        var names: std.ArrayList([]const u8) = .empty;
        for (self.existing_records) |n| try names.append(arena, try dupeU8(arena, n));
        outer: for (self.staged.items) |e| {
            for (self.existing_records) |n| if (std.mem.eql(u8, n, e.name)) continue :outer;
            try names.append(arena, try dupeU8(arena, e.name));
        }
        return names.items;
    }

    fn stageRead(ctx: *anyopaque, arena: Allocator, name: []const u8, max_b: usize) compactor.Store.Error![]const u8 {
        const self = from(ctx);
        var i = self.staged.items.len;
        while (i > 0) : (i -= 1) if (std.mem.eql(u8, self.staged.items[i - 1].name, name)) {
            const c = self.staged.items[i - 1].content;
            return try dupeU8(arena, c[0..@min(c.len, max_b)]);
        };
        return error.FileNotFound;
    }
} else struct {};

const RetryState = struct {
    stage: u8 = 0,
    next_retry_at_ms: i64 = 0,
    blocked_auth_key: ?u64 = null,
    blocked_perm_count: ?usize = null,
    last_compaction_count: usize = 0,

    pub fn noteCompaction(self: *RetryState, count: usize) void {
        if (count != self.last_compaction_count) self.* = .{ .last_compaction_count = count };
    }
    pub noinline fn blockPermanent(self: *RetryState, count: usize) void {
        self.noteCompaction(count);
        self.blocked_perm_count = count;
    }
    pub noinline fn canLaunch(self: *RetryState, now_ms: i64, auth_key: u64, count: usize) bool {
        self.noteCompaction(count);
        if (self.blocked_perm_count != null) return false;
        if (self.blocked_auth_key) |k| {
            if (k == auth_key) return false;
            self.blocked_auth_key = null;
        }
        return now_ms >= self.next_retry_at_ms;
    }
    pub noinline fn recordFailure(self: *RetryState, f: *const FailInfo, fin_ms: i64, ak: u64, cc: usize) void {
        self.noteCompaction(cc);
        if (f.auth_or_quota) {
            self.blocked_auth_key = ak;
            return;
        }
        if (!f.retryable) {
            self.blocked_perm_count = cc;
            return;
        }
        const table = recovery.backoff_ms;
        const base: u32 = if (self.stage < table.len)
            table[self.stage]
        else
            @min(max_backoff_ms, @as(u32, 60_000) << @intCast(@min(self.stage - table.len, 3)));
        self.stage = @min(self.stage + 1, 9);
        const span: u64 = 100 - recovery.jitter_floor_percent + 1;
        const mix = std.hash.Wyhash.hash(self.stage, std.mem.asBytes(&fin_ms));
        const pct = recovery.jitter_floor_percent + (mix % span);
        const jittered: u32 = @intCast((@as(u64, base) * pct) / 100);
        const wait = if (f.retry_after_ms) |ra| @max(jittered, @min(ra, max_backoff_ms)) else jittered;
        self.next_retry_at_ms = fin_ms +| wait;
    }
};

const MismatchCheck = struct { cur_cc: usize, raw_turns: usize, epoch: u64, ekey: u64 };

const Global = if (enabled) struct {
    var mutex: std.Io.Mutex = .init;
    var drained: std.Io.Condition = .init;
    var first: ?*Job = null;
    var running: usize = 0;
    var draining: usize = 0;
} else struct {};

noinline fn lockGlobal() std.Io {
    const io = io_mod.getIo();
    Global.mutex.lockUncancelable(io);
    return io;
}
noinline fn unlockGlobal(io: std.Io) void {
    Global.mutex.unlock(io);
}

pub const Slot = if (enabled) struct {
    job: ?*Job = null,
    retry: RetryState = .{},
    close_sink: ?CloseSink = null,
    noinline fn peek(self: *const Slot, active_only: bool) bool {
        const io = lockGlobal();
        defer unlockGlobal(io);
        const j = self.job orelse return false;
        return !active_only or !j.done.load(.acquire);
    }
    pub inline fn hasJob(self: *const Slot) bool {
        return self.peek(false);
    }
    pub inline fn isActive(self: *const Slot) bool {
        return self.peek(true);
    }
    pub noinline fn clearCloseSink(self: *Slot) void {
        const io = lockGlobal();
        self.close_sink = null;
        unlockGlobal(io);
    }
    pub noinline fn takeDone(self: *Slot, check: ?*const MismatchCheck) ?*Job {
        const io = lockGlobal();
        const j = blk: {
            defer unlockGlobal(io);
            const cur = self.job orelse break :blk null;
            if (!cur.done.load(.acquire)) break :blk null;
            if (check) |c| {
                const bad = cur.discarded or cur.outcome != .ready or cur.meta.rewrite_epoch != c.epoch or
                    cur.meta.compaction_count != c.cur_cc or c.raw_turns < cur.meta.raw_turns or
                    cur.meta.early_key != c.ekey;
                if (!bad) break :blk null;
            }
            self.job = null;
            break :blk cur;
        } orelse return null;
        awaitFinished(j, io);
        return j;
    }
    pub noinline fn cancelMidSession(self: *Slot, ctx: *const debug_trace.TraceContext) ?*Job {
        const io = lockGlobal();
        var log_cancel = false;
        const done_job = blk: {
            defer unlockGlobal(io);
            const j = self.job orelse break :blk null;
            if (!j.discarded) {
                j.discarded = true;
                j.cancel.store(true, .seq_cst);
                log_cancel = true;
            }
            if (!j.done.load(.acquire)) break :blk null;
            self.job = null;
            break :blk j;
        };
        if (log_cancel) trace("bg_cancel", ctx.*);
        if (done_job) |dj| awaitFinished(dj, io);
        return done_job;
    }
    pub noinline fn pollLiveFailure(self: *Slot, alloc: Allocator, out: *types.ModelCallRecord) bool {
        const io = lockGlobal();
        defer unlockGlobal(io);
        const j = self.job orelse return false;
        const ready = !j.discarded and j.done.load(.acquire) and j.outcome == .failed;
        if (!ready or j.live_shown_count >= j.calls.items.len) return false;
        out.* = types.dupeModelCallRecord(alloc, j.calls.items[j.live_shown_count]) catch return false;
        j.live_shown_count += 1;
        return true;
    }
    pub noinline fn launch(self: *Slot, input: *const LaunchInput) void {
        drainLeft(false);
        const io = lockGlobal();
        if (Global.running >= max_concurrent_jobs) {
            unlockGlobal(io);
            return trace("bg_skip_cap", input.req.trace_ctx);
        }
        Global.running += 1;
        unlockGlobal(io);
        const job = createJob(input) catch return releaseRunning();
        trace("bg_snapshot", input.req.trace_ctx);
        // Keep raw marker uncompressed in stripped dev binaries (`debug_trace` phrase-compresses packed event names).
        std.mem.doNotOptimizeAway(@as([*:0]const u8, "bg_snapshot"));
        trace("bg_launch", input.req.trace_ctx);
        job.group.concurrent(io, jobMain, .{job}) catch {
            trace("bg_unavailable", input.req.trace_ctx);
            job.destroy();
            return releaseRunning();
        };
        _ = lockGlobal();
        job.task_started = true;
        self.job = job;
        self.close_sink = input.close_sink;
        unlockGlobal(io);
    }
    pub noinline fn retire(self: *Slot, wait: bool, now_ms: i64, out: ?*types.ModelCallRecord) bool {
        const io = lockGlobal();
        var sink: ?CloseSink = null;
        var has_rec = false;
        var rec: types.ModelCallRecord = undefined;
        var wrote = false;
        const j = blk: {
            defer unlockGlobal(io);
            sink = self.close_sink;
            self.close_sink = null;
            const cur = self.job orelse break :blk null;
            self.job = null;
            if (!wait and !cur.discarded and !cur.done.load(.acquire)) {
                rec = cur.buildCancelledRecord(now_ms);
                has_rec = true;
                if (out) |dst| if (types.dupeModelCallRecord(c_alloc, rec)) |dup| {
                    dst.* = dup;
                    wrote = true;
                } else |_| {};
            }
            cur.discarded = true;
            cur.cancel.store(true, .seq_cst);
            break :blk cur;
        } orelse return false;
        if (has_rec) if (sink) |s| emitCancelled(s, &rec);
        if (wait or !j.task_started or j.done.load(.acquire)) {
            if (wait) awaitGroup(j, io) else awaitFinished(j, io);
            j.destroy();
            return wrote;
        }
        _ = lockGlobal();
        j.left_next = Global.first;
        Global.first = j;
        unlockGlobal(io);
        return wrote;
    }
    pub noinline fn leave(self: *Slot) void {
        _ = self.retire(false, io_mod.milliTimestamp(), null);
    }
    pub noinline fn destroy(self: *Slot) void {
        _ = self.retire(true, 0, null);
    }
    pub noinline fn reset(self: *Slot) void {
        self.leave();
        const io = lockGlobal();
        self.retry = .{};
        unlockGlobal(io);
    }
} else struct {
    pub inline fn isActive(_: *const @This()) bool {
        return false;
    }
    pub inline fn hasJob(_: *const @This()) bool {
        return false;
    }
    pub inline fn clearCloseSink(_: *@This()) void {}
    pub inline fn leave(_: *@This()) void {}
    pub inline fn destroy(_: *@This()) void {}
    pub inline fn reset(_: *@This()) void {}
};

pub inline fn trace(comptime event: []const u8, ctx: debug_trace.TraceContext) void {
    debug_trace.eventf(scope, event, ctx, "", .{});
}
noinline fn awaitGroup(j: *Job, io: std.Io) void {
    if (!j.task_started) return;
    j.group.await(io) catch |err| if (err == error.Canceled) {
        j.group.cancel(io);
        io.recancel();
    };
}
noinline fn awaitFinished(j: *Job, io: std.Io) void {
    if (!j.task_started) return;
    const guard = input_loop_guard.beginFinishedWait(true);
    awaitGroup(j, io);
    guard.end();
}
fn emitCancelled(sink: CloseSink, record: *const types.ModelCallRecord) void {
    const owned = types.dupeModelCallRecord(c_alloc, record.*) catch return;
    const boxed = worker_runtime.box(c_alloc, owned) catch {
        types.freeModelCallRecordStrings(c_alloc, owned);
        return;
    };
    sink.push(sink.ctx, .{ .model_call = boxed }) catch {};
}
noinline fn releaseRunning() void {
    const io = lockGlobal();
    Global.running -= 1;
    unlockGlobal(io);
}
noinline fn dupeU8(a: Allocator, s: []const u8) ![]u8 {
    return a.dupe(u8, s);
}
noinline fn dupeOpt(a: Allocator, v: ?[]const u8) !?[]u8 {
    return if (v) |s| try dupeU8(a, s) else null;
}
noinline fn dupeStrings(a: Allocator, list: []const []const u8) ![]const []const u8 {
    if (list.len == 0) return &.{};
    const out = try a.alloc([]const u8, list.len);
    for (list, out) |s, *d| d.* = try dupeU8(a, s);
    return out;
}

noinline fn createJob(input: *const LaunchInput) !*Job {
    const job = try c_alloc.create(Job);
    job.* = .{
        .arena_state = .init(c_alloc),
        .caller = input.caller,
        .req = input.req,
        .meta = input.meta,
        .api_key_buf = &.{},
        .billing = types.billingOf(input.caller.credential_source),
        .has_records = input.req.records != null,
        .started_ms = io_mod.milliTimestamp(),
    };
    errdefer job.destroy();
    const a = job.arena_state.allocator();
    const c = &job.caller;
    const r = &job.req;
    if (c.stream_provider.stream_fn == builtin_gateway.agent_stream_provider.stream_fn) {
        c.stream_provider.context = null;
    }
    const tn = c.stream_provider.trace_name;
    if (tn.len > 0) c.stream_provider.trace_name = try dupeU8(a, tn);
    const api_key = try dupeU8(a, c.api_key);
    job.api_key_buf = api_key;
    c.api_key = api_key;
    c.model = try dupeU8(a, c.model);
    const opt_fields = [_]*?[]const u8{
        &c.account_id, &c.gateway_team, &c.session_id, &c.bg.prepared_body, &r.reasoning_anchor,
    };
    for (opt_fields) |p| p.* = try dupeOpt(a, p.*);
    if (c.agent_trace) |*at| at.parent_session_id = try dupeOpt(a, at.parent_session_id);
    c.provider_options.effort_updates = null;
    const order = try dupeStrings(a, c.provider_options.provider_order);
    const routing = model_capabilities.GatewayRouting.on(c.provider, order, c.provider_options.provider_strict);
    c.provider_options = routing.apply(c.provider_options, .agent);
    c.bg.allow_fallback = false;
    c.conversation = null;
    c.conversation_source = &.{};
    c.renewal_deps = null;
    c.observer = null;
    c.cooperative_transport_pulse = null;
    c.model_calls = null;
    c.renewed = null;
    c.renewal_tried = false;
    c.capabilities_context = job;
    c.capabilities_fn = Job.capabilitiesFn;
    const hist = try a.alloc(types.HistoryTurn, r.history.len);
    for (r.history, hist) |t, *d| d.* = try types.dupeHistoryTurn(a, t);
    r.history = hist;
    r.active = null;
    r.measure_rebuilt = null;
    r.progress = null;
    r.instructions = null;
    for ([_]*[]const []const u8{ &r.runtime_context, &r.summary_runtime_context }) |p| p.* = try dupeStrings(a, p.*);
    if (r.toolbox_menu) |*m| m.text = try dupeU8(a, m.text);
    r.background = true;
    // check_alloc_literals: all allocations above live in `job.arena_state` (freed on errdefer/destroy).
    if (r.records) |st| job.existing_records = try st.list(a);
    return job;
}

fn jobMain(job: *Job) void {
    const io = io_mod.getIo();
    defer trace("bg_done", job.req.trace_ctx);
    defer job.done.store(true, .release);
    defer releaseRunning();
    defer job.finished_at_ms = io_mod.awakeMilliTimestamp();
    const prev_debug = compactor.setDebugOnlyTrace(true);
    defer _ = compactor.setDebugOnlyTrace(prev_debug);
    if (!(text_completion.stillBound(job.arena_state.allocator(), job.caller.provider) catch false)) {
        job.outcome = .failed;
        job.failure = .{ .kind_name = "provider_unbound" };
        job.failure_err = error.ContextCompactionUnavailable;
        var rec = job.buildCancelledRecord(io_mod.milliTimestamp());
        rec.outcome = .failed;
        rec.failure = "provider_unbound";
        Job.recordCall(job, rec);
        return;
    }
    const c = &job.caller;
    const custom = std.meta.activeTag(c.provider) == .configured;
    const lbl = c.provider.label();
    c.model_calls = .{ .context = job, .record_fn = Job.recordCall, .provider = lbl, .custom_connection = custom };
    c.usage_sink = .{ .context = job, .record_fn = Job.recordUsage, .record_stopped_fn = Job.recordStoppedUsage };
    const raw_dl: std.Io.Duration = .fromMilliseconds(job_deadline_ms);
    job.caller.bg.deadline = std.Io.Clock.Timestamp.fromNow(io, .{ .clock = .awake, .raw = raw_dl });
    defer job.caller.deinit();
    job.req.caller = job.caller.caller();
    job.req.records = if (job.has_records) .{ .context = job, .vtable = &Job.store_vtable } else null;
    job.req.cancel_flag = &job.cancel;
    if (compactor.compact(c_alloc, c_alloc, job.req)) |maybe| {
        if (maybe) |res| {
            job.result = res;
            job.outcome = .ready;
        } else job.outcome = .cancelled;
    } else |err| {
        if (err == error.Cancelled) {
            job.outcome = .cancelled;
            return;
        }
        job.outcome = .failed;
        job.failure_err = err;
        const has_pb = job.caller.stream_provider.providerCompaction(job.caller.model) != null;
        const is_pb = has_pb and err == error.ContextCompactionUnavailable;
        const fallback_f: text_completion.FailureInfo = .{ .is_provider_block = is_pb, .kind_name = @errorName(err) };
        const bg_f = job.caller.bg.last_failure orelse fallback_f;
        job.failure = if (job.limit_exceeded) .{ .kind_name = "StagingLimitExceeded" } else bg_f;
        if (job.failure.is_provider_block or job.limit_exceeded) {
            job.rewriteCompleted(.failed, job.failure.kind_name, true);
        }
    }
}

pub inline fn drainLeft(wait_all: bool) void {
    if (comptime enabled) drainLeftImpl(wait_all);
}

noinline fn drainLeftImpl(wait_all: bool) void {
    while (true) {
        const io = lockGlobal();
        var waited = false;
        var batch: ?*Job = blk: {
            defer unlockGlobal(io);
            if (wait_all) {
                if (Global.first == null) {
                    if (Global.draining == 0) break :blk null;
                    Global.drained.waitUncancelable(io, &Global.mutex);
                    waited = true;
                    break :blk null;
                }
                const all = Global.first;
                Global.first = null;
                Global.draining += 1;
                break :blk all;
            }
            var ready: ?*Job = null;
            var link = &Global.first;
            while (link.*) |j| if (j.done.load(.acquire)) {
                link.* = j.left_next;
                j.left_next = ready;
                ready = j;
            } else {
                link = &j.left_next;
            };
            if (ready != null) Global.draining += 1;
            break :blk ready;
        };
        if (waited) continue;
        if (batch == null) return;
        while (batch) |j| {
            batch = j.left_next;
            if (wait_all) {
                j.cancel.store(true, .seq_cst);
                awaitGroup(j, io);
            } else awaitFinished(j, io);
            j.destroy();
        }
        _ = lockGlobal();
        Global.draining -= 1;
        if (Global.draining == 0) Global.drained.broadcast(io);
        unlockGlobal(io);
        if (!wait_all) return;
    }
}

pub inline fn hasLeftJobs() bool {
    return if (comptime enabled) hasLeftJobsImpl() else false;
}
fn hasLeftJobsImpl() bool {
    drainLeftImpl(false);
    const io = lockGlobal();
    defer unlockGlobal(io);
    return Global.first != null or Global.draining > 0;
}

pub noinline fn saveFailureText(buf: *[256]u8, err: anyerror) []const u8 {
    const prefix = "compaction not saved: ";
    const fallback = prefix ++ "could not write to disk";
    const cause = types.knownErrorText(@errorName(err)) orelse switch (err) {
        error.TooLarge, error.BlobTooLarge => types.knownErrorText("FileTooBig").?,
        error.OutOfMemory => "out of memory",
        error.BlobStoreClosed, error.SessionClosed => "session was closed",
        else => return fallback,
    };
    if (prefix.len + cause.len > buf.len) return fallback;
    @memcpy(buf[0..prefix.len], prefix);
    @memcpy(buf[prefix.len..][0..cause.len], cause);
    return buf[0 .. prefix.len + cause.len];
}

noinline fn hashSlice(h: *std.hash.Wyhash, s: []const u8) void {
    h.update(std.mem.asBytes(&s.len));
    h.update(s);
}
noinline fn hashOpt(h: *std.hash.Wyhash, s: ?[]const u8) void {
    h.update(&.{@intFromBool(s != null)});
    if (s) |v| hashSlice(h, v);
}
noinline fn hashRoute(h: *std.hash.Wyhash, job: *const worker_runtime.QueuedPrompt, model: []const u8) void {
    const p = job.provider;
    h.update(&.{@backingInt(p)});
    hashSlice(h, p.label());
    if (p == .configured) hashOpt(h, if (p.configured.binding) |*b| b else null);
    hashSlice(h, model);
    hashOpt(h, job.gateway_team);
    hashOpt(h, job.account_id);
    h.update(&.{if (job.credential_source) |s| @as(u8, @backingInt(s)) +% 1 else 0});
}
pub noinline fn authKey(job: *const worker_runtime.QueuedPrompt, model: []const u8, api_key: []const u8) u64 {
    var h = std.hash.Wyhash.init(1);
    hashRoute(&h, job, model);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(api_key, &digest, .{});
    h.update(&digest);
    return h.final();
}
pub noinline fn earlyKey(
    job: *const worker_runtime.QueuedPrompt,
    model: []const u8,
    has_records: bool,
    refusals: *const request_image_budget.ImageRefusals,
) u64 {
    var h = std.hash.Wyhash.init(2);
    hashRoute(&h, job, model);
    const s = job.agent_settings;
    h.update(&.{ @intFromBool(has_records), s.auto_compact_percent, @intFromBool(s.respond_style_short) });
    h.update(std.mem.asBytes(&s.max_tool_result_bytes));
    if (refusals.accepted.items.len > 0) hashSlice(&h, refusals.route[0..refusals.route_len]);
    hashSlice(&h, std.mem.sliceAsBytes(refusals.accepted.items));
    hashSlice(&h, std.mem.sliceAsBytes(refusals.refused[0..refusals.refused_len]));
    return h.final();
}
pub noinline fn validationKey(
    early: u64,
    fixed_body: []const u8,
    effort_anchor: ?[]const u8,
    no_effort_updates: bool,
    vm: agent_stream_provider.VisionMode,
    ch: image_route.Decision,
) u64 {
    var h = std.hash.Wyhash.init(early);
    hashSlice(&h, fixed_body);
    hashOpt(&h, effort_anchor);
    const tags = [_]u8{
        @intFromBool(no_effort_updates), @backingInt(vm), @backingInt(ch.route), @backingInt(ch.tool_images),
        @backingInt(ch.earlier_images),
    };
    h.update(&tags);
    return h.final();
}

pub noinline fn emitFailureTrace(ctx: *const TraceCtx, f: *const text_completion.FailureInfo, e: anyerror) void {
    const name = if (f.kind_name.len > 0) f.kind_name else @errorName(e);
    const kind: compactor.TraceKind = if (f.unauthorized)
        .credential_unauthorized
    else if (f.is_provider_block)
        .provider_block_failed
    else switch (f.reason) {
        .overflow => .summary_too_long,
        .incomplete => .summary_incomplete,
        .tool_call => .summary_tool_call_rejected,
        .truncated => .summary_truncated,
        .transport, .provider => .summary_transport_failed,
    };
    compactor.traceFailureKind(ctx, kind, name);
}
