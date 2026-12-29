//! Phase 2 T5 unit, sequence, white-box, and 5-provider deadline tests for
//! background compaction.
//!
//! Strictly uses existing runtime, compactor (front door `compactor.zig`),
//! session, output, and gateway modules so it compiles on `b3e6502eb9` without
//! importing `background_compaction.zig`.
//!
//! Rules:
//! - Zero sleeps (`RULES V6`): all synchronization uses `std.Io.Event`,
//!   `std.Io.Condition`, and `TraceClockIo` (`io_mod.replaceIoForTest`).
//! - Zero live network or real credentials: uses `FakeGateway` and loopback
//!   `responses_test_server.Server` sockets only.
//! - Zero `background_compaction.zig` or inner `compactor/*` imports.
//! - Gated via `@hasDecl(build_options, "async_compaction")`: runs and fails on
//!   `b3e6502eb9`, runs and passes with `-Dasync-compaction=true`, skips cleanly
//!   when the flag exists and is `false` (except the `D-3` 5-provider deadline
//!   test and the `E14` flag-off `writeModelCallText` assertion, which always run).
//!
//! Sizing note: `compactor.default_percent` is 80% (`window.Size.due`) and
//! `window.Size.required` is `request > usable`. Soft-threshold helpers target
//! 74% of usable input (strictly between the `7/8 * 80% = 70%` soft threshold
//! and the 80% hard `duePoint = fixed + 0.8 * (usable - fixed)`), while
//! hard-limit helpers push requests past `duePoint` / `usable`.

const std = @import("std");
const build_options = @import("build_options");

const agent_stream_provider = @import("../../stream_provider.zig");
const builtin_gateway = @import("../../../../builtins/gateway.zig");
const compactor = @import("../../../compactor/compactor.zig");
const compaction_activity = @import("../../../output/compaction_activity.zig");
const cond_wait = @import("../../../shared/cond_wait.zig");
const configured_provider = @import("../../../config/configured_provider.zig");
const configured_transport = @import("../../../../gateway/configured_transport.zig");
const debug_trace = @import("../../../shared/debug_trace.zig");
const full_transcript_metadata = @import("../../../output/full_transcript_metadata.zig");
const google_gemini = @import("../../../../gateway/google_gemini.zig");
const io_mod = @import("../../../shared/io.zig");
const lifecycle_hooks = @import("../../../hooks/hooks.zig");
const model_capabilities = @import("../../../config/model_capabilities.zig");
const model_catalog = @import("../../../gateway/model_catalog.zig");
const model_provider = @import("../../../config/model_provider.zig");
const openai_codex = @import("../../../../gateway/openai_codex.zig");
const raw_answer_testing = @import("../../../../gateway/raw_answer_testing.zig");
const responses_test_server = @import("../../../../gateway/responses_test_server.zig");
const runtime_agent = @import("../agent.zig");
const runtime_config = @import("../config.zig");
const runtime_deps = @import("../deps.zig");
const runtime_orchestrator = @import("../orchestrator.zig");
const runtime_tool_contracts = @import("../tool_contracts.zig");
const session_adapter = @import("../../../session/session_adapter.zig");
const session_child_store = @import("../../../session/session_child_store.zig");
const session_runtime = @import("../../../session/session.zig");
const session_usage = @import("../../../session_usage/session_usage.zig");
const sse = @import("../../../../gateway/sse.zig");
const test_support = @import("support.zig");
const text_utils = @import("../../../shared/text_utils.zig");
const token_estimate = @import("../../../shared/token_estimate.zig");
const token_pass_team = @import("../../../gateway/token_pass_team.zig");
const types = @import("../../../shared/types.zig");
const worker_runtime = @import("../../worker_runtime.zig");
const xai_grok = @import("../../../../gateway/xai_grok.zig");

const Allocator = std.mem.Allocator;
const FakeAgentRuntimeDeps = test_support.FakeAgentRuntimeDeps;
const FakeCompletion = test_support.FakeCompletion;
const FakeGateway = test_support.FakeGateway;
const HistoryTurn = types.HistoryTurn;
const ModelCapabilityOverride = test_support.ModelCapabilityOverride;
const PromptFixture = test_support.PromptFixture;
const ToolCall = types.ToolCall;

const async_flag_exists = @hasDecl(build_options, "async_compaction");

fn requireAsyncCompaction() !void {
    if (async_flag_exists and !build_options.async_compaction) return error.SkipZigTest;
}

const default_model = "provider/bg-compact-test";
const alt_model = "provider/bg-compact-other";
const valid_summary = "Turn 1\nIn between: Earlier work established the project facts.\nT1: Read fixture file with baseline payload.\n";
const after_conversation_marker = "Write the compaction notes for the turns of the conversation above";
const quota_error_body = "{\"error\":{\"message\":\"You exceeded your current quota\",\"type\":\"insufficient_quota\",\"code\":\"insufficient_quota\"}}";
const uncertain_error_text = "compaction could not confirm saved context; reopen the session before retrying";
const wait_limit_ms: i64 = 5_000;

const WatchEvent = enum(usize) {
    bg_snapshot,
    bg_launch,
    bg_done,
    bg_validate,
    bg_discard,
    bg_cancel,
    bg_stage_flush,
    bg_persist,
    bg_splice,
    bg_skip_cap,
    bg_unavailable,

    fn needle(self: WatchEvent) []const u8 {
        return switch (self) {
            .bg_snapshot => "event=bg_snapshot",
            .bg_launch => "event=bg_launch",
            .bg_done => "event=bg_done",
            .bg_validate => "event=bg_validate",
            .bg_discard => "event=bg_discard",
            .bg_cancel => "event=bg_cancel",
            .bg_stage_flush => "event=bg_stage_flush",
            .bg_persist => "event=bg_persist",
            .bg_splice => "event=bg_splice",
            .bg_skip_cap => "event=bg_skip_cap",
            .bg_unavailable => "event=bg_unavailable",
        };
    }
};

const watch_event_count = @typeInfo(WatchEvent).@"enum".field_names.len;

/// Intercepts `io_mod.getIo()` to:
/// 1. Advance `now` deterministically via `offset_ns` (no sleeps).
/// 2. Optionally intercept `vtable.sleep` to return immediately (used in S5).
/// 3. Observe `debug_trace` writes through `vtable.operate(.file_write_streaming)`
///    and wake `std.Io.Condition` waiters when frozen `bg_*` trace events land.
///
/// One instance may be active at a time (mirrors `FakeAwakeClock`).
const TraceClockIo = struct {
    previous: ?std.Io,
    base_io: std.Io,

    var vtable: std.Io.VTable = undefined;
    var base: std.Io = undefined;
    var offset_ns: std.atomic.Value(i64) = .init(0);
    var instant_pause_calls: std.atomic.Value(usize) = .init(0);
    var mutex: std.Io.Mutex = .init;
    var cond: std.Io.Condition = .init;
    var counts: [watch_event_count]usize = @splat(0);

    fn install(instant_pause: bool) TraceClockIo {
        base = io_mod.getIo();
        vtable = base.vtable.*;
        vtable.now = shiftedNow;
        vtable.operate = observedOperate;
        if (instant_pause) vtable.sleep = instantPause;
        offset_ns.store(0, .seq_cst);
        instant_pause_calls.store(0, .seq_cst);
        mutex.lockUncancelable(base);
        counts = @splat(0);
        mutex.unlock(base);
        return .{
            .previous = io_mod.replaceIoForTest(.{ .userdata = base.userdata, .vtable = &vtable }),
            .base_io = base,
        };
    }

    fn deinit(self: *TraceClockIo) void {
        io_mod.restoreIoForTest(self.previous);
    }

    fn advanceMs(ms: i64) void {
        _ = offset_ns.fetchAdd(ms * std.time.ns_per_ms, .seq_cst);
    }

    fn waitFor(ev: WatchEvent, min_count: usize, timeout_ms: i64) bool {
        const Ready = struct {
            idx: usize,
            want: usize,
            pub fn done(self: @This()) bool {
                return counts[self.idx] >= self.want;
            }
        };
        mutex.lockUncancelable(base);
        defer mutex.unlock(base);
        return cond_wait.waitUntil(
            base,
            &cond,
            &mutex,
            .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(timeout_ms) } },
            Ready{ .idx = @backingInt(ev), .want = min_count },
        ) catch false;
    }

    fn waitForAny(events: []const WatchEvent, min_total: usize, timeout_ms: i64) bool {
        const Ready = struct {
            list: []const WatchEvent,
            want: usize,
            pub fn done(self: @This()) bool {
                var total: usize = 0;
                for (self.list) |ev| total += counts[@backingInt(ev)];
                return total >= self.want;
            }
        };
        mutex.lockUncancelable(base);
        defer mutex.unlock(base);
        return cond_wait.waitUntil(
            base,
            &cond,
            &mutex,
            .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(timeout_ms) } },
            Ready{ .list = events, .want = min_total },
        ) catch false;
    }

    fn shiftedNow(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
        const raw = base.vtable.now(userdata, clock);
        const delta: i96 = offset_ns.load(.seq_cst);
        if (delta == 0) return raw;
        return .fromNanoseconds(raw.nanoseconds + delta);
    }

    fn instantPause(_: ?*anyopaque, _: std.Io.Timeout) std.Io.Cancelable!void {
        _ = instant_pause_calls.fetchAdd(1, .seq_cst);
    }

    fn observedOperate(userdata: ?*anyopaque, op: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
        const result = try base.vtable.operate(userdata, op);
        if (op == .file_write_streaming) {
            const ws = op.file_write_streaming;
            var hit_mask: u32 = 0;
            inline for (@typeInfo(WatchEvent).@"enum".field_values, 0..) |val, idx| {
                const ev: WatchEvent = @fromBackingInt(val);
                const needle = ev.needle();
                if (sliceContains(ws.header, ws.data, needle)) {
                    hit_mask |= (@as(u32, 1) << @intCast(idx));
                }
            }
            if (hit_mask != 0) {
                mutex.lockUncancelable(base);
                inline for (0..watch_event_count) |idx| {
                    if ((hit_mask & (@as(u32, 1) << @intCast(idx))) != 0) {
                        counts[idx] += 1;
                    }
                }
                mutex.unlock(base);
                cond.broadcast(base);
            }
        }
        return result;
    }

    fn sliceContains(header: []const u8, data: []const []const u8, needle: []const u8) bool {
        if (header.len >= needle.len and std.mem.find(u8, header, needle) != null) return true;
        for (data) |chunk| {
            if (chunk.len >= needle.len and std.mem.find(u8, chunk, needle) != null) return true;
        }
        return false;
    }
};

const TraceSession = struct {
    alloc: Allocator,
    tmp: std.testing.TmpDir,
    root: []u8,
    path: []u8,
    clock: TraceClockIo,
    shut_down: bool = false,

    fn init(alloc: Allocator, instant_pause: bool) !TraceSession {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        errdefer alloc.free(root);
        const path = try std.Io.Dir.path.join(alloc, &.{ root, "bg-compaction-trace.log" });
        errdefer alloc.free(path);

        var clock = TraceClockIo.install(instant_pause);
        errdefer clock.deinit();

        debug_trace.resetForTest();
        errdefer debug_trace.resetForTest();
        try debug_trace.configureForTestWithScopes(alloc, path, "context_compaction");

        return .{
            .alloc = alloc,
            .tmp = tmp,
            .root = root,
            .path = path,
            .clock = clock,
        };
    }

    fn read(self: *TraceSession, alloc: Allocator) ![]u8 {
        return test_support.readTraceFile(alloc, self.path, 2 * 1024 * 1024);
    }

    fn deinit(self: *TraceSession) void {
        if (!self.shut_down) {
            debug_trace.shutdown();
            debug_trace.resetForTest();
            self.shut_down = true;
        }
        self.clock.deinit();
        self.alloc.free(self.path);
        self.alloc.free(self.root);
        self.tmp.cleanup();
    }
};

/// Synchronizes background compaction requests deterministically via `std.Io.Event`.
/// Never blocks `main_thread_id` so sync compaction on `b3e6502eb9` (or intentional
/// sync compaction at hard limit) cannot deadlock.
const CompactionGate = struct {
    main_thread_id: std.Thread.Id,
    base_io: std.Io,
    hold_enabled: std.atomic.Value(bool) = .init(true),
    entered: std.Io.Event = .unset,
    release: std.Io.Event = .unset,
    exited: std.Io.Event = .unset,
    total_calls: std.atomic.Value(usize) = .init(0),
    main_thread_calls: std.atomic.Value(usize) = .init(0),
    bg_thread_calls: std.atomic.Value(usize) = .init(0),
    has_after_conversation: std.atomic.Value(bool) = .init(false),
    has_old_sentinel_in_body: std.atomic.Value(bool) = .init(false),
    prompt_msg_count: std.atomic.Value(usize) = .init(0),
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    bg_cancel_flag: ?*const std.atomic.Value(bool) = null,
    bg_cancel_seen_after_wait: bool = false,

    fn init(base_io: std.Io, hold: bool) CompactionGate {
        return .{
            .main_thread_id = std.Thread.getCurrentId(),
            .base_io = base_io,
            .hold_enabled = .init(hold),
        };
    }

    fn attach(self: *CompactionGate, gateway: *FakeGateway) void {
        gateway.on_compaction_request = onRequest;
        gateway.on_compaction_ctx = self;
    }

    fn waitEntered(self: *CompactionGate, timeout_ms: i64) bool {
        self.entered.waitTimeout(self.base_io, .{ .duration = .{
            .clock = .awake,
            .raw = .fromMilliseconds(timeout_ms),
        } }) catch return false;
        return true;
    }

    fn waitExited(self: *CompactionGate, timeout_ms: i64) bool {
        self.exited.waitTimeout(self.base_io, .{ .duration = .{
            .clock = .awake,
            .raw = .fromMilliseconds(timeout_ms),
        } }) catch return false;
        return true;
    }

    fn setRelease(self: *CompactionGate) void {
        self.release.set(self.base_io);
    }

    fn cancelFlagIsSet(self: *CompactionGate) bool {
        self.mutex.lockUncancelable(self.base_io);
        defer self.mutex.unlock(self.base_io);
        if (self.bg_cancel_seen_after_wait) return true;
        if (self.bg_cancel_flag) |flag| return flag.load(.seq_cst);
        return false;
    }

    fn onRequest(
        ctx: *anyopaque,
        _: usize,
        body: []const u8,
        cancel_flag: ?*const std.atomic.Value(bool),
    ) void {
        const self: *CompactionGate = @ptrCast(@alignCast(ctx));
        _ = self.total_calls.fetchAdd(1, .seq_cst);
        if (std.Thread.getCurrentId() == self.main_thread_id) {
            _ = self.main_thread_calls.fetchAdd(1, .seq_cst);
            return;
        }
        if (std.mem.find(u8, body, after_conversation_marker) != null) {
            self.has_after_conversation.store(true, .seq_cst);
        }
        if (std.mem.find(u8, body, "OLDER_HISTORY_SENTINEL") != null) {
            self.has_old_sentinel_in_body.store(true, .seq_cst);
        }
        self.prompt_msg_count.store(countJsonRoleEntries(body), .seq_cst);
        {
            self.mutex.lockUncancelable(self.base_io);
            defer self.mutex.unlock(self.base_io);
            self.bg_cancel_flag = cancel_flag;
        }
        _ = self.bg_thread_calls.fetchAdd(1, .seq_cst);
        self.entered.set(self.base_io);
        self.cond.broadcast(self.base_io);
        if (self.hold_enabled.load(.acquire)) {
            self.release.waitTimeout(self.base_io, .{ .duration = .{
                .clock = .awake,
                .raw = .fromMilliseconds(wait_limit_ms),
            } }) catch {};
        }
        {
            self.mutex.lockUncancelable(self.base_io);
            defer self.mutex.unlock(self.base_io);
            if (cancel_flag) |flag| {
                if (flag.load(.seq_cst)) self.bg_cancel_seen_after_wait = true;
            }
            // Clear borrowed pointer before returning because caller may drop the flag.
            self.bg_cancel_flag = null;
        }
        self.exited.set(self.base_io);
    }
};

fn countJsonRoleEntries(body: []const u8) usize {
    return test_support.countNeedle(body, "\"role\":\"user\"") +
        test_support.countNeedle(body, "\"role\":\"assistant\"") +
        test_support.countNeedle(body, "\"role\":\"tool\"");
}

/// Wraps `MemoryBlobsForTesting` to inspect record writes, thread affinity, and
/// inject `RecordError` faults on `put_record` (for `S2` and `E13`).
const SpyBlobs = struct {
    inner: session_child_store.MemoryBlobsForTesting,
    inner_iface: session_child_store.Blobs = undefined,
    base_io: std.Io,
    main_thread_id: std.Thread.Id,
    mutex: std.Io.Mutex = .init,
    put_record_error: ?session_child_store.RecordError = null,
    put_record_attempts: usize = 0,
    put_record_successes: usize = 0,
    compacted_record_count: usize = 0,
    writes_off_main_thread: usize = 0,
    total_record_bytes: usize = 0,
    /// Optional parent `SpyDeps` to latch on `error.SessionPersistenceUncertain`
    /// (matching `session_adapter.zig` `BlobHost.putRecord` / D40).
    latch: ?*SpyDeps = null,

    const vtable: session_child_store.Blobs.VTable = .{
        .put = put,
        .put_file = putFile,
        .put_record = putRecord,
        .record_names = recordNames,
        .resolve = resolve,
        .get = get,
        .path = path,
        .retain = retain,
        .release = release,
    };

    fn init(alloc: Allocator, base_io: std.Io) SpyBlobs {
        return .{
            .inner = session_child_store.MemoryBlobsForTesting.init(alloc),
            .base_io = base_io,
            .main_thread_id = std.Thread.getCurrentId(),
        };
    }

    fn deinit(self: *SpyBlobs) void {
        self.inner.deinit();
    }

    fn capability(self: *SpyBlobs, alloc: Allocator) !session_child_store.SessionChildCapability {
        self.inner_iface = self.inner.blobs();
        return session_child_store.SessionChildCapability.initBlobs(
            alloc,
            .{ .ctx = self, .vtable = &vtable },
            "",
            .writable,
        );
    }

    fn setError(self: *SpyBlobs, err: ?session_child_store.RecordError) void {
        self.mutex.lockUncancelable(self.base_io);
        defer self.mutex.unlock(self.base_io);
        self.put_record_error = err;
    }

    fn compactedCount(self: *SpyBlobs) usize {
        self.mutex.lockUncancelable(self.base_io);
        defer self.mutex.unlock(self.base_io);
        return self.compacted_record_count;
    }

    fn attempts(self: *SpyBlobs) usize {
        self.mutex.lockUncancelable(self.base_io);
        defer self.mutex.unlock(self.base_io);
        return self.put_record_attempts;
    }

    fn offMainWrites(self: *SpyBlobs) usize {
        self.mutex.lockUncancelable(self.base_io);
        defer self.mutex.unlock(self.base_io);
        return self.writes_off_main_thread;
    }

    fn from(ctx: *anyopaque) *SpyBlobs {
        return @ptrCast(@alignCast(ctx));
    }

    fn put(ctx: *anyopaque, bytes: []const u8) session_child_store.BlobError!session_child_store.Blobs.Hash {
        const self = from(ctx);
        return self.inner_iface.vtable.put(self.inner_iface.ctx, bytes);
    }

    fn putFile(ctx: *anyopaque, file: std.Io.File, len: u64) session_child_store.BlobError!session_child_store.Blobs.Hash {
        const self = from(ctx);
        return self.inner_iface.vtable.put_file(self.inner_iface.ctx, file, len);
    }

    fn putRecord(ctx: *anyopaque, name: []const u8, bytes: []const u8) session_child_store.RecordError!void {
        const self = from(ctx);
        const latch = self.latch;
        const already_uncertain = if (latch) |l| l.persistence_uncertain.load(.seq_cst) else false;
        const injected = blk: {
            self.mutex.lockUncancelable(self.base_io);
            defer self.mutex.unlock(self.base_io);
            self.put_record_attempts += 1;
            if (std.Thread.getCurrentId() != self.main_thread_id) self.writes_off_main_thread += 1;
            break :blk self.put_record_error;
        };
        if (already_uncertain) return error.SessionPersistenceUncertain;
        if (injected) |err| {
            if (err == error.SessionPersistenceUncertain) {
                if (latch) |l| l.latchPersistenceUncertain();
            }
            return err;
        }
        try self.inner_iface.vtable.put_record(self.inner_iface.ctx, name, bytes);
        self.mutex.lockUncancelable(self.base_io);
        defer self.mutex.unlock(self.base_io);
        self.put_record_successes += 1;
        self.total_record_bytes += bytes.len;
        if (std.mem.startsWith(u8, name, "compacted-")) self.compacted_record_count += 1;
    }

    fn recordNames(ctx: *anyopaque, arena: Allocator) session_child_store.BlobError![]const []const u8 {
        const self = from(ctx);
        return self.inner_iface.vtable.record_names(self.inner_iface.ctx, arena);
    }

    fn resolve(ctx: *anyopaque, kind: session_child_store.ManagedChildKind, name: []const u8) session_child_store.BlobError!session_child_store.Blobs.Hash {
        const self = from(ctx);
        return self.inner_iface.vtable.resolve(self.inner_iface.ctx, kind, name);
    }

    fn get(ctx: *anyopaque, alloc: Allocator, hash: []const u8, max_bytes: usize) session_child_store.BlobError![]u8 {
        const self = from(ctx);
        return self.inner_iface.vtable.get(self.inner_iface.ctx, alloc, hash, max_bytes);
    }

    fn path(ctx: *anyopaque, alloc: Allocator, hash: []const u8) session_child_store.BlobError![]u8 {
        const self = from(ctx);
        return self.inner_iface.vtable.path(self.inner_iface.ctx, alloc, hash);
    }

    fn retain(ctx: *anyopaque) void {
        const self = from(ctx);
        self.inner_iface.vtable.retain(self.inner_iface.ctx);
    }

    fn release(ctx: *anyopaque) void {
        const self = from(ctx);
        self.inner_iface.vtable.release(self.inner_iface.ctx);
    }
};

/// Wraps `FakeAgentRuntimeDeps` via `@fieldParentPtr` so individual callbacks
/// (commit, usage, push_event, append_turn_piece, compaction_activity) can be
/// observed and fault-injected without modifying `support.zig` or using globals.
const SpyDeps = struct {
    hooks: FakeAgentRuntimeDeps,
    main_thread_id: std.Thread.Id,
    commit_count: std.atomic.Value(usize) = .init(0),
    commit_attempts: std.atomic.Value(usize) = .init(0),
    commit_error: ?anyerror = null,
    /// Latches once `error.SessionPersistenceUncertain` fires, mirroring
    /// `session_adapter.Session` / `session_manager` (D40) refusing all later writes.
    persistence_uncertain: std.atomic.Value(bool) = .init(false),
    commit_off_main: std.atomic.Value(usize) = .init(0),
    usage_off_main: std.atomic.Value(usize) = .init(0),
    model_call_off_main: std.atomic.Value(usize) = .init(0),
    last_compaction_failure: ?compaction_activity.ErrorProvenance = null,
    enable_activity: bool = false,
    next_op_id: u64 = 1,
    last_activity_feedback: ?compaction_activity.Feedback = null,
    // Optional ordering probe for E14 between-turn (0,0) drain.
    turn_piece_count: usize = 0,
    compaction_calls_at_first_piece: usize = 0,
    first_piece_saved_model_calls: usize = 0,
    first_piece_captured: bool = false,
    // Optional mirror into a real child `session_adapter.Session` for E12.
    child_session: ?*session_adapter.Session = null,
    // Saved originals from `FakeAgentRuntimeDeps.deps()`.
    orig_commit: *const fn (*anyopaque, types.CompactedSummaryHistoryTurn, ?types.AssistantHistoryTurn, ?types.ContextHistoryCut) anyerror!void = undefined,
    orig_record_usage: ?*const fn (*anyopaque, session_usage.Reply) anyerror!void = null,
    orig_push_event: *const fn (*anyopaque, worker_runtime.WorkerEvent) anyerror!void = undefined,
    orig_append_turn_piece: ?*const fn (*anyopaque, runtime_deps.TurnProgress) anyerror!void = null,
    /// Last committed summary (owned by `hooks.history_turns`).
    last_compaction_count: usize = 0,

    fn init(alloc: Allocator) SpyDeps {
        return .{
            .hooks = FakeAgentRuntimeDeps.init(alloc),
            .main_thread_id = std.Thread.getCurrentId(),
        };
    }

    fn deinit(self: *SpyDeps) void {
        self.hooks.deinit();
    }

    fn buildDeps(self: *SpyDeps, gateway: *FakeGateway, workspace_root: []const u8) runtime_deps.AgentRuntimeDeps {
        self.hooks.workspace_root = workspace_root;
        var d = self.hooks.deps();
        d.agent_stream_provider = gateway.provider();
        if (self.hooks.observer) |obs| d.observer = obs;
        self.orig_commit = d.commit_context_compaction.?.commit;
        d.commit_context_compaction = .{ .commit = onCommit };
        self.orig_record_usage = d.record_usage;
        if (d.record_usage != null) d.record_usage = onRecordUsage;
        self.orig_push_event = d.push_event;
        d.push_event = onPushEvent;
        self.orig_append_turn_piece = d.append_turn_piece;
        if (d.append_turn_piece != null) d.append_turn_piece = onAppendTurnPiece;
        d.compaction_failure = &self.last_compaction_failure;
        if (self.enable_activity) {
            d.compaction_activity = .{
                .begin = activityBegin,
                .running = activityRunning,
                .settle = activitySettle,
            };
        }
        return d;
    }

    fn resetTurnPieceProbe(self: *SpyDeps) void {
        self.turn_piece_count = 0;
        self.compaction_calls_at_first_piece = 0;
        self.first_piece_saved_model_calls = 0;
        self.first_piece_captured = false;
    }

    fn countCompactionModelCalls(self: *const SpyDeps) usize {
        var n: usize = 0;
        for (self.hooks.model_calls.items) |call| {
            if (call.purpose == .compaction) n += 1;
        }
        return n;
    }

    fn latchPersistenceUncertain(self: *SpyDeps) void {
        self.persistence_uncertain.store(true, .seq_cst);
        self.hooks.history_propagation_error = error.SessionPersistenceUncertain;
    }

    fn from(raw: *anyopaque) *SpyDeps {
        const hooks: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        return @fieldParentPtr("hooks", hooks);
    }

    fn onCommit(
        raw: *anyopaque,
        summary: types.CompactedSummaryHistoryTurn,
        active_prefix: ?types.AssistantHistoryTurn,
        retained_from: ?types.ContextHistoryCut,
    ) anyerror!void {
        const self = from(raw);
        _ = self.commit_attempts.fetchAdd(1, .seq_cst);
        if (std.Thread.getCurrentId() != self.main_thread_id) {
            _ = self.commit_off_main.fetchAdd(1, .seq_cst);
        }
        if (self.persistence_uncertain.load(.seq_cst)) return error.SessionPersistenceUncertain;
        if (self.commit_error) |err| {
            if (err == error.SessionPersistenceUncertain) self.latchPersistenceUncertain();
            return err;
        }
        if (self.child_session) |child| {
            try child.commitCompaction(summary, active_prefix != null, retained_from);
        }
        try self.orig_commit(raw, summary, active_prefix, retained_from);
        self.last_compaction_count = summary.compaction_count;
        _ = self.commit_count.fetchAdd(1, .seq_cst);
    }

    fn onRecordUsage(raw: *anyopaque, reply: session_usage.Reply) anyerror!void {
        const self = from(raw);
        if (std.Thread.getCurrentId() != self.main_thread_id) {
            _ = self.usage_off_main.fetchAdd(1, .seq_cst);
            return;
        }
        if (self.orig_record_usage) |orig| try orig(raw, reply);
    }

    fn onPushEvent(raw: *anyopaque, event: worker_runtime.WorkerEvent) anyerror!void {
        const self = from(raw);
        if (event == .model_call and std.Thread.getCurrentId() != self.main_thread_id) {
            _ = self.model_call_off_main.fetchAdd(1, .seq_cst);
            worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
            return;
        }
        try self.orig_push_event(raw, event);
    }

    fn onAppendTurnPiece(raw: *anyopaque, progress: runtime_deps.TurnProgress) anyerror!void {
        const self = from(raw);
        if (self.persistence_uncertain.load(.seq_cst)) return error.SessionPersistenceUncertain;
        self.turn_piece_count += 1;
        if (!self.first_piece_captured) {
            self.first_piece_captured = true;
            self.first_piece_saved_model_calls = progress.execution.model_calls.len;
            var calls = self.countCompactionModelCalls();
            for (progress.execution.model_calls) |call| {
                if (call.purpose == .compaction and calls == 0) calls += 1;
            }
            self.compaction_calls_at_first_piece = calls;
        }
        if (self.orig_append_turn_piece) |orig| try orig(raw, progress);
    }

    fn activityBegin(raw: *anyopaque, _: compaction_activity.Origin, _: ?u64) compaction_activity.OperationId {
        const self = from(raw);
        const id: compaction_activity.OperationId = @fromBackingInt(self.next_op_id);
        self.next_op_id += 1;
        return id;
    }

    fn activityRunning(_: *anyopaque, _: compaction_activity.OperationId, _: compaction_activity.Stage) void {}

    fn activitySettle(raw: *anyopaque, _: compaction_activity.OperationId, feedback: compaction_activity.Feedback) void {
        const self = from(raw);
        self.last_activity_feedback = feedback;
    }
};

fn estimateTextTokens(text: []const u8) usize {
    var estimator = token_estimate.StreamingEstimator{};
    estimator.consume(text);
    return @intCast(estimator.estimate());
}

/// Computes a `(context_window, max_output_tokens)` pair so `old_tokens` falls
/// at roughly `target_percent` of `usableInputTokens` (verified via `compactor.Size`).
fn capabilitiesForTargetPercent(old_tokens: usize, target_percent: usize) model_capabilities.Capabilities {
    const usable = @max(old_tokens * 100 / target_percent, 4_000);
    const max_out = usable / 4;
    const raw_window = usable + max_out;
    return .{
        .context_window = @intCast(raw_window),
        .max_output_tokens = @intCast(max_out),
    };
}

const OwnedHistory = struct {
    alloc: Allocator,
    turns: std.ArrayList(HistoryTurn) = .empty,

    fn deinit(self: *OwnedHistory) void {
        for (self.turns.items) |turn| types.freeHistoryTurn(self.alloc, turn);
        self.turns.deinit(self.alloc);
    }

    fn append(self: *OwnedHistory, turn: HistoryTurn) !void {
        try self.turns.append(self.alloc, try types.dupeHistoryTurn(self.alloc, turn));
    }

    /// Appends a large turn (optionally with a real tool call/result so compactor
    /// writes `compacted-T1.txt` / `compacted-M1.txt`) plus a small recent turn.
    fn initCompactable(alloc: Allocator, tool_output_bytes: usize) !OwnedHistory {
        return initCompactableMode(alloc, tool_output_bytes, true);
    }

    fn initCompactableAssistantOnly(alloc: Allocator, payload_bytes: usize) !OwnedHistory {
        return initCompactableMode(alloc, payload_bytes, false);
    }

    fn initCompactableMode(alloc: Allocator, tool_output_bytes: usize, with_tool: bool) !OwnedHistory {
        var self = OwnedHistory{ .alloc = alloc };
        errdefer self.deinit();

        const sentinel = "OLDER_HISTORY_SENTINEL ";
        const buf = try alloc.alloc(u8, sentinel.len + tool_output_bytes);
        defer alloc.free(buf);
        @memcpy(buf[0..sentinel.len], sentinel);
        @memset(buf[sentinel.len..], 'o');

        if (with_tool) {
            var calls = [_]ToolCall{test_support.toolCall("call-old-1", "read_file", "{\"path\":\"fixture.txt\"}")};
            var results = [_]types.PersistedToolResult{.{
                .tool_call_id = @constCast("call-old-1"),
                .tool_name = @constCast("read_file"),
                .status = .success,
                .output = buf,
                .output_bytes = buf.len,
                .stored_output_bytes = buf.len,
            }};
            var steps = [_]types.ToolExecutionStep{.{
                .assistant = @constCast("Reading fixture."),
                .tool_calls = &calls,
                .tool_results = &results,
            }};
            try self.append(.{ .assistant = .{
                .user = .{ .text = @constCast("Inspect the older fixture file.") },
                .assistant = @constCast("Done reading the older fixture."),
                .execution = .{ .tool_steps = &steps },
            } });
        } else {
            var steps = [_]types.ToolExecutionStep{.{
                .assistant = buf,
            }};
            try self.append(.{ .assistant = .{
                .user = .{ .text = @constCast("Inspect the older fixture file.") },
                .assistant = @constCast("Done reading the older fixture."),
                .execution = .{ .tool_steps = &steps },
            } });
        }
        try self.append(.{ .assistant = .{
            .user = .{ .text = @constCast("recent user question") },
            .assistant = @constCast("recent assistant answer"),
        } });
        return self;
    }

    /// Mirrors newly committed turns from `hooks.history_turns` starting at `from_index`.
    fn syncFromHooks(self: *OwnedHistory, hooks: *const FakeAgentRuntimeDeps, from_index: usize) !usize {
        var i = from_index;
        while (i < hooks.history_turns.items.len) : (i += 1) {
            const turn = hooks.history_turns.items[i];
            if (turn == .compacted_summary) {
                const kept = turn.compacted_summary.kept_turns;
                const keep_start = self.turns.items.len -| kept;
                for (self.turns.items[0..keep_start]) |old| types.freeHistoryTurn(self.alloc, old);
                std.mem.copyForwards(HistoryTurn, self.turns.items[0 .. self.turns.items.len - keep_start], self.turns.items[keep_start..]);
                self.turns.items.len -= keep_start;
                try self.turns.insert(self.alloc, 0, try types.dupeHistoryTurn(self.alloc, turn));
            } else {
                try self.append(turn);
            }
        }
        return i;
    }
};

fn runTurn(
    alloc: Allocator,
    agent: *runtime_agent.Agent,
    gateway: *FakeGateway,
    spy: *SpyDeps,
    config: runtime_config.Config,
    job: worker_runtime.QueuedPrompt,
) !void {
    var deps = spy.buildDeps(gateway, config.workspace_root);
    const lifecycle = test_support.testLifecycleContext(
        lifecycle_hooks.RuntimeView.empty(),
        alloc,
        config.workspace_root,
    );
    try runtime_orchestrator.processAgentPrompt(agent, &deps, null, lifecycle, config, job);
}

fn expectTraceEventsInOrder(trace: []const u8, events: []const WatchEvent) !void {
    var cursor: usize = 0;
    for (events) |ev| {
        const needle = ev.needle();
        const found = std.mem.findPos(u8, trace, cursor, needle) orelse {
            std.debug.print("missing or out-of-order trace event: {s}\ntrace:\n{s}\n", .{ needle, trace });
            return error.TestExpectedTraceEvent;
        };
        cursor = found + needle.len;
    }
}

fn formatModelCallText(alloc: Allocator, record: types.ModelCallRecord) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try full_transcript_metadata.writeModelCallText(&out.writer, record);
    return out.toOwnedSlice();
}

fn gatewayCompactionCount(gateway: *FakeGateway) usize {
    const io = io_mod.getIo();
    gateway.mutex.lockUncancelable(io);
    defer gateway.mutex.unlock(io);
    return gateway.compaction_index;
}

fn hasCompactedSummary(turns: []const HistoryTurn) bool {
    for (turns) |turn| {
        if (turn == .compacted_summary) return true;
    }
    return false;
}

fn makeSoftCaps(history_payload_bytes: usize) [1]ModelCapabilityOverride {
    const tokens = estimateTextTokens("OLDER_HISTORY_SENTINEL ") + history_payload_bytes / 4;
    // Target 74% of usable so `softDue` (`7/8 * 80% = 70%`) fires while `due()`
    // (`duePoint = fixed + 0.8 * (usable - fixed)`) stays false.
    return .{.{ .model = default_model, .capabilities = capabilitiesForTargetPercent(tokens, 74) }};
}

// ============================================================================
// S1: Exact lifecycle order
// ============================================================================

test "bg_compaction: S1 exact lifecycle order from bg_snapshot to splice and next send" {
    try requireAsyncCompaction();
    const alloc = std.testing.allocator;
    compactor.resetTraceForTest();
    defer compactor.resetTraceForTest();

    var trace = try TraceSession.init(alloc, false);
    defer trace.deinit();

    const payload_bytes: usize = 32_000;
    var history = try OwnedHistory.initCompactable(alloc, payload_bytes);
    defer history.deinit();

    var spy_blobs = SpyBlobs.init(alloc, trace.clock.base_io);
    defer spy_blobs.deinit();
    var cap = try spy_blobs.capability(alloc);
    defer cap.deinit();

    const main_replies = [_]FakeCompletion{
        .{ .content = "Turn 1 reply" },
        .{ .content = "Turn 2 reply" },
    };
    const compact_replies = [_]FakeCompletion{
        .{ .content = valid_summary },
    };
    var gateway = FakeGateway.init(alloc, &main_replies);
    defer gateway.deinit();
    gateway.compaction_completions = &compact_replies;
    var gate = CompactionGate.init(trace.clock.base_io, true);
    defer gate.setRelease();
    gate.attach(&gateway);

    const overrides = makeSoftCaps(payload_bytes);
    var spy = SpyDeps.init(alloc);
    defer spy.deinit();
    spy.hooks.available_capability_overrides = &overrides;

    var fixture = PromptFixture{ .workspace_root = trace.root };
    var config = fixture.config();
    config.session_child_capability = &cap;
    config.trace_chat = 1;
    config.gateway_retry_count = 1;

    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(alloc);
    try agent.restoreHistory(alloc, history.turns.items);

    var job1 = fixture.job();
    job1.model = @constCast(default_model);
    job1.prompt = @constCast("turn one");
    job1.history = history.turns.items;
    job1.agent_settings.max_tool_result_bytes = 256 * 1024;
    try runTurn(alloc, &agent, &gateway, &spy, config, job1);

    // Main turn must finish while bg compaction runs off-thread and is held on Event.
    try std.testing.expectEqual(@as(usize, 0), gate.main_thread_calls.load(.seq_cst));
    try std.testing.expect(gate.waitEntered(wait_limit_ms));
    try std.testing.expectEqualStrings("Turn 1 reply", spy.hooks.finish_assistant_text.?);
    try std.testing.expect(!gate.release.isSet());

    // Release bg compaction and wait for bg_done.
    gate.setRelease();
    try std.testing.expect(TraceClockIo.waitFor(.bg_done, 1, wait_limit_ms));

    const synced = try history.syncFromHooks(&spy.hooks, 0);
    _ = synced;

    var job2 = job1;
    job2.prompt = @constCast("turn two follow-up");
    job2.history = history.turns.items;
    try runTurn(alloc, &agent, &gateway, &spy, config, job2);

    const log_bytes = try trace.read(alloc);
    defer alloc.free(log_bytes);
    try expectTraceEventsInOrder(log_bytes, &.{
        .bg_snapshot,
        .bg_launch,
        .bg_done,
        .bg_validate,
        .bg_stage_flush,
        .bg_persist,
        .bg_splice,
    });

    // Next send (Turn 2 main request) must use the spliced summary and retain Turn 1's post-snapshot turn.
    const last_idx = gateway.request_bodies.items.len - 1;
    try test_support.expectBodyContains(&gateway, last_idx, "compacted_conversation");
    try test_support.expectBodyNotContains(&gateway, last_idx, "OLDER_HISTORY_SENTINEL");
    try test_support.expectBodyContains(&gateway, last_idx, "turn one");
    try test_support.expectBodyContains(&gateway, last_idx, "Turn 1 reply");
    try std.testing.expectEqualStrings("Turn 2 reply", spy.hooks.finish_assistant_text.?);
}

// ============================================================================
// S2: No history/record/checkpoint write outside splice; worker-thread emission
// ============================================================================

test "bg_compaction: S2 no history, record, or checkpoint write outside splice and worker-thread emission" {
    try requireAsyncCompaction();
    const alloc = std.testing.allocator;
    compactor.resetTraceForTest();
    defer compactor.resetTraceForTest();

    var trace = try TraceSession.init(alloc, false);
    defer trace.deinit();

    const payload_bytes: usize = 32_000;
    var history = try OwnedHistory.initCompactable(alloc, payload_bytes);
    defer history.deinit();

    var spy_blobs = SpyBlobs.init(alloc, trace.clock.base_io);
    defer spy_blobs.deinit();
    var cap = try spy_blobs.capability(alloc);
    defer cap.deinit();

    const bg_usage: types.Usage = .{ .input_tokens = 1_234, .output_tokens = 56, .cache_read_tokens = 800 };
    var gateway = FakeGateway.init(alloc, &.{
        .{ .content = "Turn 1", .usage = .{ .input_tokens = 9_000, .output_tokens = 20 } },
        .{ .content = "Turn 2", .usage = .{ .input_tokens = 1_000, .output_tokens = 20 } },
    });
    defer gateway.deinit();
    gateway.compaction_completions = &.{.{
        .content = valid_summary,
        .generation_id = "gen_bg_s2",
        .usage = bg_usage,
    }};
    var gate = CompactionGate.init(trace.clock.base_io, true);
    defer gate.setRelease();
    gate.attach(&gateway);

    const overrides = makeSoftCaps(payload_bytes);
    var spy = SpyDeps.init(alloc);
    defer spy.deinit();
    spy.hooks.available_capability_overrides = &overrides;
    spy.hooks.record_usages = true;

    var fixture = PromptFixture{ .workspace_root = trace.root };
    var config = fixture.config();
    config.session_child_capability = &cap;
    config.gateway_retry_count = 1;

    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(alloc);
    try agent.restoreHistory(alloc, history.turns.items);
    const initial_agent_history_len = agent.history.items.len;

    var job1 = fixture.job();
    job1.model = @constCast(default_model);
    job1.history = history.turns.items;
    job1.agent_settings.max_tool_result_bytes = 256 * 1024;
    try runTurn(alloc, &agent, &gateway, &spy, config, job1);

    try std.testing.expectEqual(@as(usize, 0), gate.main_thread_calls.load(.seq_cst));
    try std.testing.expect(gate.waitEntered(wait_limit_ms));

    // While held: zero writes, zero commits, history untouched, zero off-thread emissions.
    try std.testing.expectEqual(@as(usize, 0), spy_blobs.compactedCount());
    try std.testing.expectEqual(@as(usize, 0), spy_blobs.attempts());
    try std.testing.expectEqual(@as(usize, 0), spy.commit_count.load(.seq_cst));
    try std.testing.expectEqual(initial_agent_history_len, agent.history.items.len);
    try std.testing.expectEqual(@as(usize, 0), spy.countCompactionModelCalls());

    // After bg_done, still before next pre-send gate: still zero writes/commits/emissions.
    gate.setRelease();
    try std.testing.expect(TraceClockIo.waitFor(.bg_done, 1, wait_limit_ms));
    try std.testing.expectEqual(@as(usize, 0), spy_blobs.compactedCount());
    try std.testing.expectEqual(@as(usize, 0), spy_blobs.attempts());
    try std.testing.expectEqual(@as(usize, 0), spy.commit_count.load(.seq_cst));
    try std.testing.expectEqual(initial_agent_history_len, agent.history.items.len);
    try std.testing.expectEqual(@as(usize, 0), spy.usage_off_main.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), spy.model_call_off_main.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), spy.countCompactionModelCalls());

    _ = try history.syncFromHooks(&spy.hooks, 0);
    var job2 = job1;
    job2.prompt = @constCast("turn two");
    job2.history = history.turns.items;
    try runTurn(alloc, &agent, &gateway, &spy, config, job2);

    // After splice: records flushed, checkpoint committed, usage & Ctrl+O emitted on worker thread.
    try std.testing.expect(spy_blobs.compactedCount() > 0);
    try std.testing.expectEqual(@as(usize, 0), spy_blobs.offMainWrites());
    try std.testing.expectEqual(@as(usize, 1), spy.commit_count.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), spy.commit_off_main.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), spy.usage_off_main.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), spy.model_call_off_main.load(.seq_cst));
    try std.testing.expect(hasCompactedSummary(spy.hooks.history_turns.items));

    var found_bg_call = false;
    for (spy.hooks.model_calls.items) |call| {
        if (call.purpose == .compaction and call.generation_id != null and std.mem.eql(u8, call.generation_id.?, "gen_bg_s2")) {
            found_bg_call = true;
            try std.testing.expectEqual(@as(?u64, 1_234), call.input_tokens);
            try std.testing.expectEqual(@as(?u64, 56), call.output_tokens);
        }
    }
    try std.testing.expect(found_bg_call);

    var found_bg_usage = false;
    for (spy.hooks.recorded_usages.items) |u| {
        if (u.input_tokens == bg_usage.input_tokens and u.output_tokens == bg_usage.output_tokens) {
            found_bg_usage = true;
        }
    }
    try std.testing.expect(found_bg_usage);
}

// ============================================================================
// S3: Validate mismatch -> bg_discard, zero writes
// ============================================================================

const ValidationMutation = enum {
    model_change,
    provider_change,
    team_change,
    fixed_body_change,
    clear_history,
    take_newest_turn,
    vision_mode,
    image_choice,
    respond_style_short,
    image_refusals,
    max_tool_result_bytes,
};

fn expectDiscardOnMutation(alloc: Allocator, mutation: ValidationMutation) !void {
    errdefer std.debug.print("S3 failed mutation: {s}\n", .{@tagName(mutation)});
    compactor.resetTraceForTest();
    defer compactor.resetTraceForTest();

    var trace = try TraceSession.init(alloc, false);
    defer trace.deinit();

    const payload_bytes: usize = 32_000;
    var history = try OwnedHistory.initCompactable(alloc, payload_bytes);
    defer history.deinit();

    // For `image_choice`, seed a tiny placeholder image attachment in history so
    // flipping `image_input_support` from `.unknown` to `.non_native` with
    // `vision_fallback = false` changes only `image_route.Decision.earlier_images`
    // (`.withheld_unknown` -> `.withheld_dead_end`), leaving `vision_mode` and
    // `fixed_body_opt` unchanged.
    if (mutation == .image_choice) {
        const png_b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";
        const png_len = try std.base64.standard.Decoder.calcSizeForSlice(png_b64);
        const png_bytes = try alloc.alloc(u8, png_len);
        defer alloc.free(png_bytes);
        try std.base64.standard.Decoder.decode(png_bytes, png_b64);
        var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(png_bytes, &digest, .{});
        var digest_hex = std.fmt.bytesToHex(digest, .lower);
        var imgs = [_]types.ImageAttachment{.{
            .id = 1,
            .path = @constCast("inline://image-1"),
            .media_type = @constCast("image/png"),
            .snapshot_sha256 = &digest_hex,
            .inline_data = png_bytes,
        }};
        try history.append(.{ .assistant = .{
            .user = .{ .text = @constCast("look at image"), .images = &imgs },
            .assistant = @constCast("noted"),
        } });
    }

    var spy_blobs = SpyBlobs.init(alloc, trace.clock.base_io);
    defer spy_blobs.deinit();
    var cap = try spy_blobs.capability(alloc);
    defer cap.deinit();

    var gateway = FakeGateway.init(alloc, &.{
        .{ .content = "Turn 1" },
        .{ .content = "Turn 2" },
    });
    defer gateway.deinit();
    gateway.compaction_completions = &.{.{ .content = valid_summary }};
    var gate = CompactionGate.init(trace.clock.base_io, true);
    defer gate.setRelease();
    gate.attach(&gateway);

    var soft = makeSoftCaps(payload_bytes)[0].capabilities;
    if (mutation == .vision_mode) soft.image_input_support = .non_native;
    if (mutation == .image_choice) soft.image_input_support = .unknown;
    var overrides = [_]ModelCapabilityOverride{
        .{ .model = default_model, .capabilities = soft },
        .{ .model = alt_model, .capabilities = .{ .context_window = 1_000_000, .max_output_tokens = 16_000 } },
    };
    var spy = SpyDeps.init(alloc);
    defer spy.deinit();
    spy.hooks.available_capability_overrides = &overrides;
    spy.hooks.capability_overrides = &overrides;
    const vision_test_tools = test_support.test_tools ++ test_support.vision_agent_test_tools;
    if (mutation == .vision_mode) spy.hooks.tool_registry = .{ .tools = &vision_test_tools };

    var fixture = PromptFixture{ .workspace_root = trace.root };
    var config = fixture.config();
    config.session_child_capability = &cap;
    config.gateway_retry_count = 1;
    if (mutation == .image_choice) config.provider_capabilities.vision_fallback = false;

    var session_rt = session_runtime.SessionRuntime.init(64);
    defer session_rt.deinit(alloc);
    const agent = &session_rt.agent;
    try agent.restoreHistory(alloc, history.turns.items);

    var job1 = fixture.job();
    job1.model = @constCast(default_model);
    job1.gateway_team = @constCast("team_initial");
    job1.history = history.turns.items;
    job1.agent_settings.max_tool_result_bytes = 256 * 1024;
    try runTurn(alloc, agent, &gateway, &spy, config, job1);

    try std.testing.expectEqual(@as(usize, 0), gate.main_thread_calls.load(.seq_cst));
    try std.testing.expect(gate.waitEntered(wait_limit_ms));
    gate.setRelease();
    try std.testing.expect(TraceClockIo.waitFor(.bg_done, 1, wait_limit_ms));

    _ = try history.syncFromHooks(&spy.hooks, 0);
    // Keep Turn 2 comfortably below compaction threshold on the default model once
    // mutation runs (unless the mutation itself changes model), so only validation
    // of the finished bg job is exercised.
    var job2 = job1;
    job2.prompt = @constCast("turn two");
    var huge_caps = soft;
    huge_caps.context_window = 1_000_000;
    // Keep `max_output_tokens` equal to `soft` so `fixed_body_opt` stays
    // identical across Turn 1 and Turn 2 and does not mask the mutation.
    huge_caps.max_output_tokens = soft.max_output_tokens;

    switch (mutation) {
        .model_change => job2.model = @constCast(alt_model),
        .provider_change => {
            job2.provider = .codex;
            overrides[0].capabilities = huge_caps;
        },
        .team_change => {
            job2.gateway_team = @constCast("team_switched");
            overrides[0].capabilities = huge_caps;
        },
        .fixed_body_change => {
            config.system_prompt = "updated system prompt changing fixed body";
            overrides[0].capabilities = huge_caps;
        },
        .clear_history => {
            agent.clearHistory(alloc);
            for (history.turns.items) |t| types.freeHistoryTurn(alloc, t);
            history.turns.clearRetainingCapacity();
        },
        .take_newest_turn => {
            if (session_rt.takeNewestTurn()) |taken| types.freeHistoryTurn(alloc, taken.turn);
            if (history.turns.items.len > 0) {
                types.freeHistoryTurn(alloc, history.turns.pop().?);
            }
            overrides[0].capabilities = huge_caps;
        },
        .vision_mode => {
            config.provider_capabilities.vision_fallback = false;
            overrides[0].capabilities = huge_caps;
        },
        .image_choice => {
            huge_caps.image_input_support = .non_native;
            overrides[0].capabilities = huge_caps;
        },
        .respond_style_short => {
            job2.agent_settings.respond_style_short = true;
            overrides[0].capabilities = huge_caps;
        },
        .image_refusals => {
            agent.image_refusals.noteRefused(&.{0xdead_beef_cafe_0001});
            overrides[0].capabilities = huge_caps;
        },
        .max_tool_result_bytes => {
            job2.agent_settings.max_tool_result_bytes = 16 * 1024;
            overrides[0].capabilities = huge_caps;
        },
    }
    job2.history = history.turns.items;
    try runTurn(alloc, agent, &gateway, &spy, config, job2);

    const log_bytes = try trace.read(alloc);
    defer alloc.free(log_bytes);
    try std.testing.expect(std.mem.find(u8, log_bytes, WatchEvent.bg_discard.needle()) != null);
    try std.testing.expect(std.mem.find(u8, log_bytes, WatchEvent.bg_splice.needle()) == null);
    try std.testing.expectEqual(@as(usize, 0), spy_blobs.compactedCount());
    try std.testing.expectEqual(@as(usize, 0), spy.commit_count.load(.seq_cst));
    try std.testing.expect(!hasCompactedSummary(spy.hooks.history_turns.items));
}

test "bg_compaction: S3 validate mismatch discards bg result with zero writes" {
    try requireAsyncCompaction();
    const alloc = std.testing.allocator;
    inline for (@typeInfo(ValidationMutation).@"enum".field_values) |val| {
        const mutation: ValidationMutation = @fromBackingInt(val);
        try expectDiscardOnMutation(alloc, mutation);
    }
}

// ============================================================================
// S4: Hard limit while running -> bg_cancel + sync; already-ready -> splice
// ============================================================================

test "bg_compaction: S4 hard limit while running cancels bg and runs sync; already-ready splices" {
    try requireAsyncCompaction();
    const alloc = std.testing.allocator;

    const payload_bytes: usize = 32_000;
    const huge_prompt = try alloc.alloc(u8, 10_000);
    defer alloc.free(huge_prompt);
    @memset(huge_prompt, 'p');

    // Subcase A: hard limit while bg job is running -> bg_cancel + sync compaction.
    {
        compactor.resetTraceForTest();
        defer compactor.resetTraceForTest();
        var trace = try TraceSession.init(alloc, false);
        defer trace.deinit();
        var history = try OwnedHistory.initCompactable(alloc, payload_bytes);
        defer history.deinit();

        var gateway = FakeGateway.init(alloc, &.{ .{ .content = "Turn 1" }, .{ .content = "Turn 2" } });
        defer gateway.deinit();
        gateway.compaction_completions = &.{
            .{ .content = "Turn 1\nIn between: BG_SHOULD_BE_CANCELLED.\n" },
            .{ .content = "Turn 1\nIn between: SYNC_SUMMARY_WINNER.\n" },
        };
        var gate = CompactionGate.init(trace.clock.base_io, true);
        defer gate.setRelease();
        gate.attach(&gateway);

        const overrides = makeSoftCaps(payload_bytes);
        var spy = SpyDeps.init(alloc);
        defer spy.deinit();
        spy.hooks.available_capability_overrides = &overrides;

        var fixture = PromptFixture{ .workspace_root = trace.root };
        var config = fixture.config();
        config.gateway_retry_count = 1;

        var agent: runtime_agent.Agent = .{};
        defer agent.deinit(alloc);
        try agent.restoreHistory(alloc, history.turns.items);

        var job1 = fixture.job();
        job1.model = @constCast(default_model);
        job1.history = history.turns.items;
        job1.agent_settings.max_tool_result_bytes = 256 * 1024;
        try runTurn(alloc, &agent, &gateway, &spy, config, job1);
        try std.testing.expectEqual(@as(usize, 0), gate.main_thread_calls.load(.seq_cst));
        try std.testing.expect(gate.waitEntered(wait_limit_ms));

        _ = try history.syncFromHooks(&spy.hooks, 0);
        var job2 = job1;
        job2.prompt = huge_prompt;
        job2.history = history.turns.items;
        try runTurn(alloc, &agent, &gateway, &spy, config, job2);

        const log_bytes = try trace.read(alloc);
        defer alloc.free(log_bytes);
        try std.testing.expect(std.mem.find(u8, log_bytes, WatchEvent.bg_cancel.needle()) != null);
        try std.testing.expect(std.mem.find(u8, log_bytes, WatchEvent.bg_splice.needle()) == null);
        try std.testing.expectEqual(@as(usize, 1), spy.commit_count.load(.seq_cst));
        try std.testing.expect(gate.cancelFlagIsSet());
        const last_idx = gateway.request_bodies.items.len - 1;
        try test_support.expectBodyContains(&gateway, last_idx, "SYNC_SUMMARY_WINNER");
        try test_support.expectBodyNotContains(&gateway, last_idx, "BG_SHOULD_BE_CANCELLED");

        gate.setRelease();
        try std.testing.expect(gate.waitExited(wait_limit_ms));
        try std.testing.expectEqual(@as(usize, 1), spy.commit_count.load(.seq_cst));
    }

    // Subcase B: already-ready bg job at hard limit -> splice without running sync.
    {
        compactor.resetTraceForTest();
        defer compactor.resetTraceForTest();
        var trace = try TraceSession.init(alloc, false);
        defer trace.deinit();
        var history = try OwnedHistory.initCompactable(alloc, payload_bytes);
        defer history.deinit();

        var gateway = FakeGateway.init(alloc, &.{ .{ .content = "Turn 1" }, .{ .content = "Turn 2" } });
        defer gateway.deinit();
        gateway.compaction_completions = &.{
            .{ .content = "Turn 1\nIn between: BG_READY_WINNER.\n" },
        };
        var gate = CompactionGate.init(trace.clock.base_io, true);
        defer gate.setRelease();
        gate.attach(&gateway);

        const overrides = makeSoftCaps(payload_bytes);
        var spy = SpyDeps.init(alloc);
        defer spy.deinit();
        spy.hooks.available_capability_overrides = &overrides;

        var fixture = PromptFixture{ .workspace_root = trace.root };
        var config = fixture.config();
        config.gateway_retry_count = 1;

        var agent: runtime_agent.Agent = .{};
        defer agent.deinit(alloc);
        try agent.restoreHistory(alloc, history.turns.items);

        var job1 = fixture.job();
        job1.model = @constCast(default_model);
        job1.history = history.turns.items;
        job1.agent_settings.max_tool_result_bytes = 256 * 1024;
        try runTurn(alloc, &agent, &gateway, &spy, config, job1);
        try std.testing.expectEqual(@as(usize, 0), gate.main_thread_calls.load(.seq_cst));
        try std.testing.expect(gate.waitEntered(wait_limit_ms));
        gate.setRelease();
        try std.testing.expect(TraceClockIo.waitFor(.bg_done, 1, wait_limit_ms));

        _ = try history.syncFromHooks(&spy.hooks, 0);
        var job2 = job1;
        job2.prompt = huge_prompt;
        job2.history = history.turns.items;
        try runTurn(alloc, &agent, &gateway, &spy, config, job2);

        const log_bytes = try trace.read(alloc);
        defer alloc.free(log_bytes);
        try std.testing.expect(std.mem.find(u8, log_bytes, WatchEvent.bg_splice.needle()) != null);
        try std.testing.expect(std.mem.find(u8, log_bytes, WatchEvent.bg_cancel.needle()) == null);
        try std.testing.expectEqual(@as(usize, 1), spy.commit_count.load(.seq_cst));
        try std.testing.expectEqual(@as(usize, 1), gatewayCompactionCount(&gateway));
        try std.testing.expectEqual(@as(usize, 0), gate.main_thread_calls.load(.seq_cst));
        const last_idx = gateway.request_bodies.items.len - 1;
        try test_support.expectBodyContains(&gateway, last_idx, "BG_READY_WINNER");
    }
}

// ============================================================================
// S5: Endless transient 503 retries with capped backoff + Retry-After
// ============================================================================

test "bg_compaction: S5 transient 503 endless retries respect capped backoff and Retry-After" {
    try requireAsyncCompaction();
    const alloc = std.testing.allocator;

    const schedule_ms = [_]i64{
        1_000,  2_000,   4_000,   8_000,   16_000,  30_000,
        60_000, 120_000, 240_000, 300_000, 300_000, 300_000,
    };

    // Part A: 13 total transient attempts (past 6!) following exact capped schedule
    // with 80-100% jitter tolerance.
    {
        compactor.resetTraceForTest();
        defer compactor.resetTraceForTest();
        var trace = try TraceSession.init(alloc, true);
        defer trace.deinit();

        const payload_bytes: usize = 32_000;
        var history = try OwnedHistory.initCompactable(alloc, payload_bytes);
        defer history.deinit();

        var main_replies: [schedule_ms.len * 2 + 2]FakeCompletion = undefined;
        for (&main_replies) |*slot| slot.* = .{ .content = "ok" };
        var gateway = FakeGateway.init(alloc, &main_replies);
        defer gateway.deinit();
        gateway.compaction_completions = &.{.{
            .status = .service_unavailable,
            .err_body = "{\"error\":\"overloaded\"}",
        }};
        gateway.repeat_last_compaction_completion = true;
        var gate = CompactionGate.init(trace.clock.base_io, false);
        gate.attach(&gateway);

        const overrides = makeSoftCaps(payload_bytes);
        var spy = SpyDeps.init(alloc);
        defer spy.deinit();
        spy.hooks.available_capability_overrides = &overrides;

        var fixture = PromptFixture{ .workspace_root = trace.root };
        var config = fixture.config();
        config.gateway_retry_count = 1;

        var agent: runtime_agent.Agent = .{};
        defer agent.deinit(alloc);
        try agent.restoreHistory(alloc, history.turns.items);

        var job = fixture.job();
        job.model = @constCast(default_model);
        job.history = history.turns.items;
        job.agent_settings.max_tool_result_bytes = 256 * 1024;

        // Initial attempt (1).
        try runTurn(alloc, &agent, &gateway, &spy, config, job);
        try std.testing.expectEqual(@as(usize, 0), gate.main_thread_calls.load(.seq_cst));
        try std.testing.expect(TraceClockIo.waitFor(.bg_done, 1, wait_limit_ms));
        try std.testing.expectEqual(@as(usize, 1), gatewayCompactionCount(&gateway));

        for (schedule_ms, 0..) |wait_ms, i| {
            errdefer std.debug.print("S5 backoff step {d} (wait_ms={d})\n", .{ i, wait_ms });
            const early_ms = @divTrunc(wait_ms * 75, 100);
            TraceClockIo.advanceMs(early_ms);
            try runTurn(alloc, &agent, &gateway, &spy, config, job);
            // Strictly before 80% jitter floor: must not retry yet.
            try std.testing.expectEqual(i + 1, gatewayCompactionCount(&gateway));

            TraceClockIo.advanceMs(wait_ms - early_ms + 1);
            try runTurn(alloc, &agent, &gateway, &spy, config, job);
            try std.testing.expect(TraceClockIo.waitFor(.bg_done, i + 2, wait_limit_ms));
            try std.testing.expectEqual(i + 2, gatewayCompactionCount(&gateway));
        }
        try std.testing.expect(gatewayCompactionCount(&gateway) >= 13);
    }

    // Part B: Retry-After is honored and capped at 300 s.
    {
        compactor.resetTraceForTest();
        defer compactor.resetTraceForTest();
        var trace = try TraceSession.init(alloc, true);
        defer trace.deinit();

        const payload_bytes: usize = 32_000;
        var history = try OwnedHistory.initCompactable(alloc, payload_bytes);
        defer history.deinit();

        var gateway = FakeGateway.init(alloc, &.{ .{ .content = "ok" }, .{ .content = "ok" }, .{ .content = "ok" } });
        defer gateway.deinit();
        gateway.compaction_completions = &.{.{
            .status = .service_unavailable,
            .retry_after_seconds = 900,
            .err_body = "{\"error\":\"overloaded\"}",
        }};
        gateway.repeat_last_compaction_completion = true;
        var gate = CompactionGate.init(trace.clock.base_io, false);
        gate.attach(&gateway);

        const overrides = makeSoftCaps(payload_bytes);
        var spy = SpyDeps.init(alloc);
        defer spy.deinit();
        spy.hooks.available_capability_overrides = &overrides;

        var fixture = PromptFixture{ .workspace_root = trace.root };
        var config = fixture.config();
        config.gateway_retry_count = 1;

        var agent: runtime_agent.Agent = .{};
        defer agent.deinit(alloc);
        try agent.restoreHistory(alloc, history.turns.items);

        var job = fixture.job();
        job.model = @constCast(default_model);
        job.history = history.turns.items;
        job.agent_settings.max_tool_result_bytes = 256 * 1024;

        try runTurn(alloc, &agent, &gateway, &spy, config, job);
        try std.testing.expectEqual(@as(usize, 0), gate.main_thread_calls.load(.seq_cst));
        try std.testing.expect(TraceClockIo.waitFor(.bg_done, 1, wait_limit_ms));
        try std.testing.expectEqual(@as(usize, 1), gatewayCompactionCount(&gateway));

        TraceClockIo.advanceMs(200_000);
        try runTurn(alloc, &agent, &gateway, &spy, config, job);
        try std.testing.expectEqual(@as(usize, 1), gatewayCompactionCount(&gateway));

        TraceClockIo.advanceMs(101_000);
        try runTurn(alloc, &agent, &gateway, &spy, config, job);
        try std.testing.expect(TraceClockIo.waitFor(.bg_done, 2, wait_limit_ms));
        try std.testing.expectEqual(@as(usize, 2), gatewayCompactionCount(&gateway));
    }
}

test "bg_compaction: S5 2-tier auth/quota and 400/413 blocks, 408 non-retryable, and passive turn end" {
    try requireAsyncCompaction();
    const alloc = std.testing.allocator;

    // 408 stays non-retryable.
    try std.testing.expectEqual(
        agent_stream_provider.FailureKind.provider_error,
        agent_stream_provider.FailureKind.fromHttpStatus(.request_timeout),
    );
    try std.testing.expect(!agent_stream_provider.FailureKind.fromHttpStatus(.request_timeout).resendable());

    const payload_bytes: usize = 32_000;
    const huge_prompt = try alloc.alloc(u8, 10_000);
    defer alloc.free(huge_prompt);
    @memset(huge_prompt, 'q');

    const BlockCase = struct {
        status: std.http.Status,
        body: []const u8,
        lifts_on_config_change: bool,
    };
    const cases = [_]BlockCase{
        .{ .status = .unauthorized, .body = "{\"error\":\"unauthorized\"}", .lifts_on_config_change = true },
        .{ .status = .forbidden, .body = "{\"error\":\"forbidden\"}", .lifts_on_config_change = true },
        .{ .status = .too_many_requests, .body = quota_error_body, .lifts_on_config_change = true },
        .{ .status = .bad_request, .body = "{\"error\":\"invalid\"}", .lifts_on_config_change = false },
        .{ .status = .payload_too_large, .body = "{\"error\":\"too_large\"}", .lifts_on_config_change = false },
    };

    for (cases) |c| {
        errdefer std.debug.print("S5 block case status={d}\n", .{@backingInt(c.status)});
        // (a) Probe after new message + config/key/model/team change.
        {
            compactor.resetTraceForTest();
            defer compactor.resetTraceForTest();
            var trace = try TraceSession.init(alloc, true);
            defer trace.deinit();
            var history = try OwnedHistory.initCompactable(alloc, payload_bytes);
            defer history.deinit();

            var gateway = FakeGateway.init(alloc, &.{ .{ .content = "t1" }, .{ .content = "t2" }, .{ .content = "t3" } });
            defer gateway.deinit();
            gateway.compaction_completions = &.{.{ .status = c.status, .err_body = c.body }};
            gateway.repeat_last_compaction_completion = true;
            var gate = CompactionGate.init(trace.clock.base_io, false);
            gate.attach(&gateway);

            const soft = makeSoftCaps(payload_bytes)[0].capabilities;
            const overrides = [_]ModelCapabilityOverride{
                .{ .model = default_model, .capabilities = soft },
                .{ .model = alt_model, .capabilities = soft },
            };
            var spy = SpyDeps.init(alloc);
            defer spy.deinit();
            spy.hooks.available_capability_overrides = &overrides;

            var fixture = PromptFixture{ .workspace_root = trace.root };
            var config = fixture.config();
            config.gateway_retry_count = 1;

            var agent: runtime_agent.Agent = .{};
            defer agent.deinit(alloc);
            try agent.restoreHistory(alloc, history.turns.items);

            var job = fixture.job();
            job.model = @constCast(default_model);
            job.api_key = @constCast("key-1");
            job.gateway_team = @constCast("team-1");
            job.history = history.turns.items;
            job.agent_settings.max_tool_result_bytes = 256 * 1024;

            try runTurn(alloc, &agent, &gateway, &spy, config, job);
            try std.testing.expectEqual(@as(usize, 0), gate.main_thread_calls.load(.seq_cst));
            try std.testing.expect(TraceClockIo.waitFor(.bg_done, 1, wait_limit_ms));
            try std.testing.expectEqual(@as(usize, 1), gatewayCompactionCount(&gateway));

            // New message well past 300 s backoff: 0 retries while blocked.
            TraceClockIo.advanceMs(600_000);
            job.prompt = @constCast("brand new message while blocked");
            try runTurn(alloc, &agent, &gateway, &spy, config, job);
            try std.testing.expectEqual(@as(usize, 1), gatewayCompactionCount(&gateway));

            // Switch credential/model/team: tier 1 (401/403/quota) lifts; tier 2 (400/413) stays blocked.
            job.api_key = @constCast("key-2");
            job.model = @constCast(alt_model);
            job.gateway_team = @constCast("team-2");
            job.prompt = @constCast("after credential change");
            try runTurn(alloc, &agent, &gateway, &spy, config, job);
            if (c.lifts_on_config_change) {
                try std.testing.expect(TraceClockIo.waitFor(.bg_done, 2, wait_limit_ms));
                try std.testing.expectEqual(@as(usize, 2), gatewayCompactionCount(&gateway));
            } else {
                try std.testing.expectEqual(@as(usize, 1), gatewayCompactionCount(&gateway));
            }
        }

        // (b) Block lifts without changing credentials when sync compaction succeeds (`compaction_count` advances).
        {
            compactor.resetTraceForTest();
            defer compactor.resetTraceForTest();
            var trace = try TraceSession.init(alloc, true);
            defer trace.deinit();
            var history = try OwnedHistory.initCompactable(alloc, payload_bytes);
            defer history.deinit();

            var gateway = FakeGateway.init(alloc, &.{ .{ .content = "t1" }, .{ .content = "t2" }, .{ .content = "t3" } });
            defer gateway.deinit();
            gateway.compaction_completions = &.{
                .{ .status = c.status, .err_body = c.body },
                .{ .content = valid_summary },
                .{ .content = valid_summary },
            };
            var gate = CompactionGate.init(trace.clock.base_io, false);
            gate.attach(&gateway);

            const overrides = makeSoftCaps(payload_bytes);
            var spy = SpyDeps.init(alloc);
            defer spy.deinit();
            spy.hooks.available_capability_overrides = &overrides;

            var fixture = PromptFixture{ .workspace_root = trace.root };
            var config = fixture.config();
            config.gateway_retry_count = 1;

            var agent: runtime_agent.Agent = .{};
            defer agent.deinit(alloc);
            try agent.restoreHistory(alloc, history.turns.items);

            var job = fixture.job();
            job.model = @constCast(default_model);
            job.history = history.turns.items;
            job.agent_settings.max_tool_result_bytes = 256 * 1024;

            try runTurn(alloc, &agent, &gateway, &spy, config, job);
            try std.testing.expectEqual(@as(usize, 0), gate.main_thread_calls.load(.seq_cst));
            try std.testing.expect(TraceClockIo.waitFor(.bg_done, 1, wait_limit_ms));
            const synced1 = try history.syncFromHooks(&spy.hooks, 0);

            // Cross hard limit -> sync compaction succeeds and advances `compaction_count`.
            var job_hard = job;
            job_hard.prompt = huge_prompt;
            job_hard.history = history.turns.items;
            try runTurn(alloc, &agent, &gateway, &spy, config, job_hard);
            try std.testing.expect(spy.commit_count.load(.seq_cst) >= 1);
            _ = try history.syncFromHooks(&spy.hooks, synced1);

            // Grow history back into the 70%–80% soft band (~8,050 tokens on top of
            // retained post-compaction Turn 2 history) with unchanged credentials -> bg lifts.
            const refill_bytes: usize = 20_000;
            var refill = try OwnedHistory.initCompactable(alloc, refill_bytes);
            defer refill.deinit();
            for (refill.turns.items) |t| try history.append(t);
            const before_count = gatewayCompactionCount(&gateway);
            var job_after = job;
            job_after.prompt = @constCast("after sync compaction");
            job_after.history = history.turns.items;
            try runTurn(alloc, &agent, &gateway, &spy, config, job_after);
            try std.testing.expect(TraceClockIo.waitFor(.bg_done, 2, wait_limit_ms));
            try std.testing.expect(gatewayCompactionCount(&gateway) > before_count);
        }
    }

    // Passive turn end: 503 then end turn -> no live background task remains, no sleeps scheduled.
    {
        compactor.resetTraceForTest();
        defer compactor.resetTraceForTest();
        var trace = try TraceSession.init(alloc, true);
        defer trace.deinit();
        var history = try OwnedHistory.initCompactable(alloc, payload_bytes);
        defer history.deinit();

        var gateway = FakeGateway.init(alloc, &.{.{ .content = "done" }});
        defer gateway.deinit();
        gateway.compaction_completions = &.{.{ .status = .service_unavailable, .err_body = "{\"error\":\"down\"}" }};
        gateway.repeat_last_compaction_completion = true;
        var gate = CompactionGate.init(trace.clock.base_io, false);
        gate.attach(&gateway);

        const overrides = makeSoftCaps(payload_bytes);
        var spy = SpyDeps.init(alloc);
        defer spy.deinit();
        spy.hooks.available_capability_overrides = &overrides;

        var fixture = PromptFixture{ .workspace_root = trace.root };
        var config = fixture.config();
        config.gateway_retry_count = 1;

        var agent: runtime_agent.Agent = .{};
        var agent_closed = false;
        defer if (!agent_closed) agent.deinit(alloc);
        try agent.restoreHistory(alloc, history.turns.items);
        var job = fixture.job();
        job.model = @constCast(default_model);
        job.history = history.turns.items;
        job.agent_settings.max_tool_result_bytes = 256 * 1024;

        try runTurn(alloc, &agent, &gateway, &spy, config, job);
        try std.testing.expectEqual(@as(usize, 0), gate.main_thread_calls.load(.seq_cst));
        try std.testing.expect(TraceClockIo.waitFor(.bg_done, 1, wait_limit_ms));
        try std.testing.expectEqual(@as(usize, 0), TraceClockIo.instant_pause_calls.load(.seq_cst));
        agent_closed = true;
        agent.deinit(alloc);
    }
}

// ============================================================================
// S6: At most 1 bg job per session at any time
// ============================================================================

test "bg_compaction: S6 at most one bg job per session at any time" {
    try requireAsyncCompaction();
    const alloc = std.testing.allocator;
    compactor.resetTraceForTest();
    defer compactor.resetTraceForTest();

    var trace = try TraceSession.init(alloc, false);
    defer trace.deinit();

    const payload_bytes: usize = 32_000;
    var history = try OwnedHistory.initCompactable(alloc, payload_bytes);
    defer history.deinit();

    const calls = [_]ToolCall{test_support.toolCall("step-1", "read_file", "{\"path\":\"a.txt\"}")};
    var gateway = FakeGateway.init(alloc, &.{
        .{ .content = "Turn 1" },
        .{ .tool_calls = &calls },
        .{ .content = "Turn 2 step 2" },
    });
    defer gateway.deinit();
    gateway.compaction_completions = &.{
        .{ .content = valid_summary },
        .{ .content = valid_summary },
    };
    var gate = CompactionGate.init(trace.clock.base_io, true);
    defer gate.setRelease();
    gate.attach(&gateway);

    const overrides = makeSoftCaps(payload_bytes);
    var spy = SpyDeps.init(alloc);
    defer spy.deinit();
    spy.hooks.available_capability_overrides = &overrides;
    spy.hooks.permission_decisions = &.{.once};
    spy.hooks.exec_plans = &.{.{ .result = .{ .model_output = "tiny" } }};

    var fixture = PromptFixture{ .workspace_root = trace.root };
    var config = fixture.config();
    config.gateway_retry_count = 1;

    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(alloc);
    try agent.restoreHistory(alloc, history.turns.items);

    var job1 = fixture.job();
    job1.model = @constCast(default_model);
    job1.history = history.turns.items;
    job1.agent_settings.max_tool_result_bytes = 256 * 1024;
    try runTurn(alloc, &agent, &gateway, &spy, config, job1);
    try std.testing.expectEqual(@as(usize, 0), gate.main_thread_calls.load(.seq_cst));
    try std.testing.expect(gate.waitEntered(wait_limit_ms));

    // While job 1 is still held, run a 2-step Turn 2 -> still at most 1 bg job.
    var job2 = job1;
    job2.prompt = @constCast("turn two multi-step");
    try runTurn(alloc, &agent, &gateway, &spy, config, job2);

    try std.testing.expectEqual(@as(usize, 1), gatewayCompactionCount(&gateway));
    try std.testing.expectEqual(@as(usize, 1), gate.bg_thread_calls.load(.seq_cst));
    const log_bytes = try trace.read(alloc);
    defer alloc.free(log_bytes);
    try std.testing.expectEqual(@as(usize, 1), test_support.countNeedle(log_bytes, WatchEvent.bg_launch.needle()));

    gate.setRelease();
    try std.testing.expect(TraceClockIo.waitFor(.bg_done, 1, wait_limit_ms));
}

// ============================================================================
// S7: /trace compaction section & cross-chat isolation
// ============================================================================

test "bg_compaction: S7 trace compaction section, origin=background, cross-chat isolation, and frozen Kind" {
    try requireAsyncCompaction();
    const alloc = std.testing.allocator;

    // Zero new `trace.Kind` variants beyond the 21 existing ones.
    const TraceKind = @FieldType(compactor.TraceEvent, "kind");
    try std.testing.expectEqual(@as(usize, 21), @typeInfo(TraceKind).@"enum".field_names.len);

    const payload_bytes: usize = 32_000;

    // (a) Swap records .committed / .installed with origin=background and chat=1; no chat=2 leak.
    {
        compactor.resetTraceForTest();
        defer compactor.resetTraceForTest();
        compactor.openTraceChat(1);
        defer compactor.closeTraceChat(1);
        compactor.openTraceChat(2);
        defer compactor.closeTraceChat(2);

        var trace = try TraceSession.init(alloc, false);
        defer trace.deinit();
        var history = try OwnedHistory.initCompactable(alloc, payload_bytes);
        defer history.deinit();
        var gateway = FakeGateway.init(alloc, &.{ .{ .content = "t1" }, .{ .content = "t2" } });
        defer gateway.deinit();
        gateway.compaction_completions = &.{.{ .content = valid_summary }};
        var gate = CompactionGate.init(trace.clock.base_io, false);
        gate.attach(&gateway);

        const overrides = makeSoftCaps(payload_bytes);
        var spy = SpyDeps.init(alloc);
        defer spy.deinit();
        spy.hooks.available_capability_overrides = &overrides;

        var fixture = PromptFixture{ .workspace_root = trace.root };
        var config = fixture.config();
        config.trace_chat = 1;
        config.gateway_retry_count = 1;

        var agent: runtime_agent.Agent = .{};
        defer agent.deinit(alloc);
        try agent.restoreHistory(alloc, history.turns.items);
        var job = fixture.job();
        job.model = @constCast(default_model);
        job.history = history.turns.items;
        job.agent_settings.max_tool_result_bytes = 256 * 1024;
        try runTurn(alloc, &agent, &gateway, &spy, config, job);
        try std.testing.expectEqual(@as(usize, 0), gate.main_thread_calls.load(.seq_cst));
        try std.testing.expect(TraceClockIo.waitFor(.bg_done, 1, wait_limit_ms));
        _ = try history.syncFromHooks(&spy.hooks, 0);
        job.history = history.turns.items;
        try runTurn(alloc, &agent, &gateway, &spy, config, job);

        var events: [compactor.trace_ring_capacity]compactor.TraceEvent = undefined;
        const n = compactor.snapshotTrace(&events);
        var saw_bg_commit_or_install = false;
        for (events[0..n]) |ev| {
            try std.testing.expect(ev.chat != 2);
            if ((ev.kind == .committed or ev.kind == .installed) and std.mem.find(u8, ev.detail(), "origin=background") != null) {
                try std.testing.expectEqual(@as(u64, 1), ev.chat);
                saw_bg_commit_or_install = true;
            }
            if (ev.kind == .log) {
                try std.testing.expect(std.mem.find(u8, ev.detail(), "origin=background") == null);
            }
        }
        try std.testing.expect(saw_bg_commit_or_install);
    }

    // (b) Failed save records failure with origin=background, exact @errorName, chat=1; chat=2 stays 0.
    {
        compactor.resetTraceForTest();
        defer compactor.resetTraceForTest();
        compactor.openTraceChat(1);
        defer compactor.closeTraceChat(1);
        compactor.openTraceChat(2);
        defer compactor.closeTraceChat(2);

        var trace = try TraceSession.init(alloc, false);
        defer trace.deinit();
        var history = try OwnedHistory.initCompactable(alloc, payload_bytes);
        defer history.deinit();
        var spy_blobs = SpyBlobs.init(alloc, trace.clock.base_io);
        defer spy_blobs.deinit();
        var cap = try spy_blobs.capability(alloc);
        defer cap.deinit();

        var gateway = FakeGateway.init(alloc, &.{ .{ .content = "t1" }, .{ .content = "t2" } });
        defer gateway.deinit();
        gateway.compaction_completions = &.{.{ .content = valid_summary }};
        var gate = CompactionGate.init(trace.clock.base_io, false);
        gate.attach(&gateway);

        const overrides = makeSoftCaps(payload_bytes);
        var spy = SpyDeps.init(alloc);
        defer spy.deinit();
        spy.hooks.available_capability_overrides = &overrides;

        var fixture = PromptFixture{ .workspace_root = trace.root };
        var config = fixture.config();
        config.trace_chat = 1;
        config.session_child_capability = &cap;
        config.gateway_retry_count = 1;

        var agent: runtime_agent.Agent = .{};
        defer agent.deinit(alloc);
        try agent.restoreHistory(alloc, history.turns.items);
        var job = fixture.job();
        job.model = @constCast(default_model);
        job.history = history.turns.items;
        job.agent_settings.max_tool_result_bytes = 256 * 1024;
        try runTurn(alloc, &agent, &gateway, &spy, config, job);
        try std.testing.expectEqual(@as(usize, 0), gate.main_thread_calls.load(.seq_cst));
        try std.testing.expect(TraceClockIo.waitFor(.bg_done, 1, wait_limit_ms));
        spy_blobs.setError(error.NoSpaceLeft);
        _ = try history.syncFromHooks(&spy.hooks, 0);
        job.history = history.turns.items;
        runTurn(alloc, &agent, &gateway, &spy, config, job) catch {};

        var failures: [compactor.trace_failure_capacity]compactor.TraceEvent = undefined;
        const fn_count = compactor.snapshotTraceFailures(&failures);
        var saw_failure = false;
        for (failures[0..fn_count]) |ev| {
            try std.testing.expect(ev.chat != 2);
            if (std.mem.find(u8, ev.detail(), "origin=background") != null and
                std.mem.find(u8, ev.detail(), @errorName(error.NoSpaceLeft)) != null)
            {
                try std.testing.expectEqual(@as(u64, 1), ev.chat);
                saw_failure = true;
            }
        }
        try std.testing.expect(saw_failure);
        try std.testing.expectEqual(@as(u64, 0), compactor.traceChatFailureCount(2));
    }

    // (c) Discarded bg job emits no committed/installed/failure entries into trace.
    {
        compactor.resetTraceForTest();
        defer compactor.resetTraceForTest();
        compactor.openTraceChat(1);
        defer compactor.closeTraceChat(1);
        compactor.openTraceChat(2);
        defer compactor.closeTraceChat(2);

        var trace = try TraceSession.init(alloc, false);
        defer trace.deinit();
        var history = try OwnedHistory.initCompactable(alloc, payload_bytes);
        defer history.deinit();
        var gateway = FakeGateway.init(alloc, &.{ .{ .content = "t1" }, .{ .content = "t2" } });
        defer gateway.deinit();
        gateway.compaction_completions = &.{.{ .content = valid_summary }};
        var gate = CompactionGate.init(trace.clock.base_io, false);
        gate.attach(&gateway);

        var overrides = makeSoftCaps(payload_bytes);
        var spy = SpyDeps.init(alloc);
        defer spy.deinit();
        spy.hooks.available_capability_overrides = &overrides;

        var fixture = PromptFixture{ .workspace_root = trace.root };
        var config = fixture.config();
        config.trace_chat = 1;
        config.gateway_retry_count = 1;

        var agent: runtime_agent.Agent = .{};
        defer agent.deinit(alloc);
        try agent.restoreHistory(alloc, history.turns.items);
        var job = fixture.job();
        job.model = @constCast(default_model);
        job.history = history.turns.items;
        job.agent_settings.max_tool_result_bytes = 256 * 1024;
        try runTurn(alloc, &agent, &gateway, &spy, config, job);
        try std.testing.expectEqual(@as(usize, 0), gate.main_thread_calls.load(.seq_cst));
        try std.testing.expect(TraceClockIo.waitFor(.bg_done, 1, wait_limit_ms));
        config.system_prompt = "mutated to discard";
        overrides[0].capabilities.context_window = 1_000_000;
        _ = try history.syncFromHooks(&spy.hooks, 0);
        job.history = history.turns.items;
        try runTurn(alloc, &agent, &gateway, &spy, config, job);

        var events: [compactor.trace_ring_capacity]compactor.TraceEvent = undefined;
        const n = compactor.snapshotTrace(&events);
        for (events[0..n]) |ev| {
            try std.testing.expect(ev.chat != 2);
            try std.testing.expect(ev.kind != .committed and ev.kind != .installed);
            try std.testing.expect(ev.kind != .log);
        }
        try std.testing.expectEqual(@as(u64, 0), compactor.traceFailureCount());
    }

    // (d) Cancelled bg job (hit hard limit while held) emits no background failure/log entry and no chat=2 leak.
    {
        compactor.resetTraceForTest();
        defer compactor.resetTraceForTest();
        compactor.openTraceChat(1);
        defer compactor.closeTraceChat(1);
        compactor.openTraceChat(2);
        defer compactor.closeTraceChat(2);

        var trace = try TraceSession.init(alloc, false);
        defer trace.deinit();
        var history = try OwnedHistory.initCompactable(alloc, payload_bytes);
        defer history.deinit();
        const huge_prompt = try alloc.alloc(u8, 10_000);
        defer alloc.free(huge_prompt);
        @memset(huge_prompt, 'c');

        var gateway = FakeGateway.init(alloc, &.{ .{ .content = "t1" }, .{ .content = "t2" } });
        defer gateway.deinit();
        gateway.compaction_completions = &.{
            .{ .content = valid_summary },
            .{ .content = valid_summary },
        };
        var gate = CompactionGate.init(trace.clock.base_io, true);
        defer gate.setRelease();
        gate.attach(&gateway);

        const overrides = makeSoftCaps(payload_bytes);
        var spy = SpyDeps.init(alloc);
        defer spy.deinit();
        spy.hooks.available_capability_overrides = &overrides;

        var fixture = PromptFixture{ .workspace_root = trace.root };
        var config = fixture.config();
        config.trace_chat = 1;
        config.gateway_retry_count = 1;

        var agent: runtime_agent.Agent = .{};
        defer agent.deinit(alloc);
        try agent.restoreHistory(alloc, history.turns.items);
        var job = fixture.job();
        job.model = @constCast(default_model);
        job.history = history.turns.items;
        job.agent_settings.max_tool_result_bytes = 256 * 1024;
        try runTurn(alloc, &agent, &gateway, &spy, config, job);
        try std.testing.expectEqual(@as(usize, 0), gate.main_thread_calls.load(.seq_cst));
        try std.testing.expect(gate.waitEntered(wait_limit_ms));

        _ = try history.syncFromHooks(&spy.hooks, 0);
        var job_hard = job;
        job_hard.prompt = huge_prompt;
        job_hard.history = history.turns.items;
        try runTurn(alloc, &agent, &gateway, &spy, config, job_hard);

        gate.setRelease();
        try std.testing.expect(gate.waitExited(wait_limit_ms));

        var events: [compactor.trace_ring_capacity]compactor.TraceEvent = undefined;
        const n = compactor.snapshotTrace(&events);
        for (events[0..n]) |ev| {
            try std.testing.expect(ev.chat != 2);
            try std.testing.expect(std.mem.find(u8, ev.detail(), "origin=background") == null);
        }
        try std.testing.expectEqual(@as(u64, 0), compactor.traceFailureCount());
    }
}

// ============================================================================
// E9: Zero-wait close
// ============================================================================

test "bg_compaction: E9 zero-wait close records cancelled Ctrl+O row and drains without leaks" {
    try requireAsyncCompaction();
    const alloc = std.testing.allocator;
    compactor.resetTraceForTest();
    defer compactor.resetTraceForTest();

    var trace = try TraceSession.init(alloc, false);
    defer trace.deinit();

    const payload_bytes: usize = 32_000;
    var history = try OwnedHistory.initCompactable(alloc, payload_bytes);
    defer history.deinit();

    // Keep gateway and spy alive until after the retired bg task exits.
    var gateway = FakeGateway.init(alloc, &.{.{ .content = "Turn 1" }});
    defer gateway.deinit();
    gateway.compaction_completions = &.{.{ .content = valid_summary }};
    var gate = CompactionGate.init(trace.clock.base_io, true);
    defer {
        gate.setRelease();
        if (gate.bg_thread_calls.load(.seq_cst) > 0) _ = gate.waitExited(wait_limit_ms);
    }
    gate.attach(&gateway);

    const overrides = makeSoftCaps(payload_bytes);
    var spy = SpyDeps.init(alloc);
    defer spy.deinit();
    spy.hooks.available_capability_overrides = &overrides;

    var fixture = PromptFixture{ .workspace_root = trace.root };
    var config = fixture.config();
    config.gateway_retry_count = 1;

    {
        var agent: runtime_agent.Agent = .{};
        var agent_closed = false;
        defer if (!agent_closed) agent.deinit(alloc);
        try agent.restoreHistory(alloc, history.turns.items);

        var job = fixture.job();
        job.model = @constCast(default_model);
        job.history = history.turns.items;
        job.agent_settings.max_tool_result_bytes = 256 * 1024;
        try runTurn(alloc, &agent, &gateway, &spy, config, job);
        try std.testing.expectEqual(@as(usize, 0), gate.main_thread_calls.load(.seq_cst));
        try std.testing.expect(gate.waitEntered(wait_limit_ms));

        // Close while `gate.release` stays UNSET.
        const started = std.Io.Clock.Timestamp.now(trace.clock.base_io, .awake);
        if (@hasDecl(runtime_agent.Agent, "closeBgCompaction")) {
            agent.closeBgCompaction(alloc);
        } else if (@hasDecl(runtime_agent.Agent, "leaveBgCompaction")) {
            agent.leaveBgCompaction(alloc);
        }
        agent_closed = true;
        agent.deinit(alloc);
        const elapsed_ms = started.durationTo(std.Io.Clock.Timestamp.now(trace.clock.base_io, .awake)).raw.toMilliseconds();
        try std.testing.expect(!gate.release.isSet());
        try std.testing.expect(elapsed_ms < 2_000);
    }

    // A "cancelled" Ctrl+O row must have been recorded before retiring.
    var saw_cancelled = false;
    for (spy.hooks.model_calls.items) |call| {
        if (call.purpose == .compaction and call.outcome == .cancelled) saw_cancelled = true;
    }
    try std.testing.expect(saw_cancelled);

    // Release and drain; `std.testing.allocator` checks for zero leaks on return.
    gate.setRelease();
    try std.testing.expect(gate.waitExited(wait_limit_ms));
    _ = TraceClockIo.waitForAny(&.{ .bg_done, .bg_cancel }, 1, wait_limit_ms);
}

// ============================================================================
// E12: Child subagent splice
// ============================================================================

test "bg_compaction: E12 child subagent splice preserves work_id, final answer, and changed files" {
    try requireAsyncCompaction();
    const alloc = std.testing.allocator;
    compactor.resetTraceForTest();
    defer compactor.resetTraceForTest();

    var trace = try TraceSession.init(alloc, false);
    defer trace.deinit();

    var store_tmp = std.testing.tmpDir(.{});
    defer store_tmp.cleanup();
    const store_home = try io_mod.dirRealpathAlloc(alloc, store_tmp.dir, ".");
    defer alloc.free(store_home);

    var store = try session_adapter.Store.open(alloc, store_home);
    defer store.deinit(alloc);
    const seed: session_adapter.Seed = .{
        .preferences = .{ .model = @constCast(default_model), .effort = .auto, .fast_mode = false },
        .language = types.ConversationLanguage.default(),
        .permission_state = .{},
        .instructions = "",
    };
    const parent = try session_adapter.Session.create(alloc, &store, store_home, .ask, seed);
    defer parent.close();
    try parent.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("delegate") }, .assistant = @constCast("ok") } }, types.ConversationLanguage.default());
    try parent.appendChildLines(&.{.{ .spawned = .{ .child = "child-e12", .work_id = "work-e12", .data = "{\"kind\":\"persistent\"}" } }});
    const child = try session_adapter.Session.openChild(alloc, &store, parent.id(), "child-e12", store_home, seed);
    defer child.close();

    const payload_bytes: usize = 32_000;
    var history = try OwnedHistory.initCompactableAssistantOnly(alloc, payload_bytes);
    defer history.deinit();
    for (history.turns.items) |turn| try child.commitTurn(turn, types.ConversationLanguage.default());

    var gateway = FakeGateway.init(alloc, &.{ .{ .content = "child turn 1" }, .{ .content = "child final answer" } });
    defer gateway.deinit();
    gateway.compaction_completions = &.{.{ .content = valid_summary }};
    var gate = CompactionGate.init(trace.clock.base_io, false);
    gate.attach(&gateway);

    const overrides = makeSoftCaps(payload_bytes);
    var spy = SpyDeps.init(alloc);
    defer spy.deinit();
    spy.hooks.available_capability_overrides = &overrides;
    spy.child_session = child;

    var fixture = PromptFixture{ .workspace_root = trace.root };
    var config = fixture.config();
    config.origin = .subagent;
    config.subagent_id = 42;
    config.subagent_name = "worker-e12";
    config.gateway_retry_count = 1;

    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(alloc);
    try agent.restoreHistory(alloc, history.turns.items);

    var job1 = fixture.job();
    job1.model = @constCast(default_model);
    job1.work_id = @constCast("work-e12");
    job1.prompt = @constCast("do subagent work");
    job1.history = history.turns.items;
    job1.agent_settings.max_tool_result_bytes = 256 * 1024;
    try runTurn(alloc, &agent, &gateway, &spy, config, job1);
    try std.testing.expectEqual(@as(usize, 0), gate.main_thread_calls.load(.seq_cst));
    try std.testing.expect(TraceClockIo.waitFor(.bg_done, 1, wait_limit_ms));
    const synced = try history.syncFromHooks(&spy.hooks, 0);
    _ = synced;

    var job2 = job1;
    job2.prompt = @constCast("finish subagent work");
    job2.history = history.turns.items;
    try runTurn(alloc, &agent, &gateway, &spy, config, job2);

    const log_bytes = try trace.read(alloc);
    defer alloc.free(log_bytes);
    try expectTraceEventsInOrder(log_bytes, &.{ .bg_launch, .bg_splice });

    // Commit final child turn with work_id, final answer, and changed files after splice.
    var files = [_]types.FileEvidence{.{
        .path = @constCast("src/edited_by_child.zig"),
        .tool_call_id = @constCast("tc-edit-1"),
        .tool_name = @constCast("edit_file"),
        .action = .edit,
        .status = .success,
    }};
    try child.commitTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("finish subagent work"), .work_id = @constCast("work-e12") },
        .assistant = @constCast("child final answer"),
        .execution = .{ .files = &files },
    } }, types.ConversationLanguage.default());

    const persisted = try store.childHistory(alloc, "child-e12");
    defer types.freeHistoryTurnSlice(alloc, persisted);
    var found_work = false;
    for (persisted) |turn| switch (turn) {
        .assistant => |entry| if (entry.user.work_id) |wid| if (std.mem.eql(u8, wid, "work-e12")) {
            found_work = true;
            try std.testing.expectEqualStrings("child final answer", entry.assistant);
            try std.testing.expectEqual(@as(usize, 1), entry.execution.files.len);
            try std.testing.expectEqualStrings("src/edited_by_child.zig", entry.execution.files[0].path);
            try std.testing.expectEqual(types.FileEvidenceAction.edit, entry.execution.files[0].action);
        },
        else => {},
    };
    try std.testing.expect(found_work);
}

// ============================================================================
// E13: P1227-save errors & SessionPersistenceUncertain loud stop (RULES H1)
// ============================================================================

test "bg_compaction: E13 non-latching flush save errors surface T-B text and trace error name" {
    try requireAsyncCompaction();
    const alloc = std.testing.allocator;

    const SaveCase = struct {
        blob_err: session_child_store.RecordError,
        store_err_name: []const u8,
        expected_text: []const u8,
    };
    const cases = [_]SaveCase{
        .{ .blob_err = error.NoSpaceLeft, .store_err_name = "NoSpaceLeft", .expected_text = "compaction not saved: the disk is full" },
        .{ .blob_err = error.DiskQuota, .store_err_name = "DiskQuota", .expected_text = "compaction not saved: disk quota reached" },
        .{ .blob_err = error.AccessDenied, .store_err_name = "AccessDenied", .expected_text = "compaction not saved: permission denied" },
        .{ .blob_err = error.ReadOnlyFileSystem, .store_err_name = "ReadOnlyFileSystem", .expected_text = "compaction not saved: the disk is read-only" },
        .{ .blob_err = error.FileTooBig, .store_err_name = "FileTooBig", .expected_text = "compaction not saved: a file-size limit was reached" },
        .{ .blob_err = error.BlobTooLarge, .store_err_name = "TooLarge", .expected_text = "compaction not saved: a file-size limit was reached" },
        .{ .blob_err = error.InputOutput, .store_err_name = "InputOutput", .expected_text = "compaction not saved: a disk read or write failed" },
        .{ .blob_err = error.OutOfMemory, .store_err_name = "OutOfMemory", .expected_text = "compaction not saved: out of memory" },
        .{ .blob_err = error.BlobStoreClosed, .store_err_name = "BlobStoreClosed", .expected_text = "compaction not saved: session was closed" },
        .{ .blob_err = error.BlobStoreFailed, .store_err_name = "StoreFailed", .expected_text = "compaction not saved: could not write to disk" },
    };

    const payload_bytes: usize = 32_000;
    for (cases) |c| {
        errdefer std.debug.print("E13 save error case: {s}\n", .{c.store_err_name});
        compactor.resetTraceForTest();
        defer compactor.resetTraceForTest();
        compactor.openTraceChat(1);
        defer compactor.closeTraceChat(1);

        var trace = try TraceSession.init(alloc, false);
        defer trace.deinit();
        var history = try OwnedHistory.initCompactable(alloc, payload_bytes);
        defer history.deinit();
        var spy_blobs = SpyBlobs.init(alloc, trace.clock.base_io);
        defer spy_blobs.deinit();
        var cap = try spy_blobs.capability(alloc);
        defer cap.deinit();

        var gateway = FakeGateway.init(alloc, &.{ .{ .content = "t1" }, .{ .content = "t2" } });
        defer gateway.deinit();
        gateway.compaction_completions = &.{.{ .content = valid_summary }};
        var gate = CompactionGate.init(trace.clock.base_io, false);
        gate.attach(&gateway);

        const overrides = makeSoftCaps(payload_bytes);
        var spy = SpyDeps.init(alloc);
        defer spy.deinit();
        spy.hooks.available_capability_overrides = &overrides;

        var fixture = PromptFixture{ .workspace_root = trace.root };
        var config = fixture.config();
        config.session_child_capability = &cap;
        config.trace_chat = 1;
        config.gateway_retry_count = 1;

        var agent: runtime_agent.Agent = .{};
        defer agent.deinit(alloc);
        try agent.restoreHistory(alloc, history.turns.items);

        var job = fixture.job();
        job.model = @constCast(default_model);
        job.history = history.turns.items;
        job.agent_settings.max_tool_result_bytes = 256 * 1024;
        try runTurn(alloc, &agent, &gateway, &spy, config, job);
        try std.testing.expectEqual(@as(usize, 0), gate.main_thread_calls.load(.seq_cst));
        try std.testing.expect(TraceClockIo.waitFor(.bg_done, 1, wait_limit_ms));

        spy_blobs.setError(c.blob_err);
        _ = try history.syncFromHooks(&spy.hooks, 0);
        job.history = history.turns.items;
        try runTurn(alloc, &agent, &gateway, &spy, config, job);

        try std.testing.expectEqual(@as(usize, 0), spy.commit_count.load(.seq_cst));
        try std.testing.expect(!hasCompactedSummary(spy.hooks.history_turns.items));

        var saw_tb_text = false;
        for (spy.hooks.model_calls.items) |call| {
            if (call.purpose != .compaction) continue;
            const rendered = try formatModelCallText(alloc, call);
            defer alloc.free(rendered);
            if (std.mem.find(u8, rendered, c.expected_text) != null and
                std.mem.find(u8, rendered, "(compaction)") != null)
            {
                saw_tb_text = true;
            }
        }
        try std.testing.expect(saw_tb_text);

        var failures: [compactor.trace_failure_capacity]compactor.TraceEvent = undefined;
        const n = compactor.snapshotTraceFailures(&failures);
        var saw_trace_err = false;
        for (failures[0..n]) |ev| {
            if (std.mem.find(u8, ev.detail(), "origin=background") != null and
                std.mem.find(u8, ev.detail(), c.store_err_name) != null)
            {
                saw_trace_err = true;
            }
        }
        try std.testing.expect(saw_trace_err);
    }
}

test "bg_compaction: E13 2-call flush save error marks only last call failed and earlier cancelled" {
    try requireAsyncCompaction();
    const alloc = std.testing.allocator;
    compactor.resetTraceForTest();
    defer compactor.resetTraceForTest();
    compactor.openTraceChat(1);
    defer compactor.closeTraceChat(1);

    const payload_bytes: usize = 32_000;
    var trace = try TraceSession.init(alloc, false);
    defer trace.deinit();
    var history = try OwnedHistory.initCompactable(alloc, payload_bytes);
    defer history.deinit();
    var spy_blobs = SpyBlobs.init(alloc, trace.clock.base_io);
    defer spy_blobs.deinit();
    var cap = try spy_blobs.capability(alloc);
    defer cap.deinit();

    var gateway = FakeGateway.init(alloc, &.{ .{ .content = "t1" }, .{ .content = "t2" } });
    defer gateway.deinit();
    // Call 1 writes only a Facts entry (no Turn 1 heading) so compactor runs a follow-up call; both complete.
    gateway.compaction_completions = &.{
        .{ .content = "Facts:\nF1 (T1): read baseline fixture file.\n", .generation_id = "gen-bg-1" },
        .{ .content = valid_summary, .generation_id = "gen-bg-2" },
    };
    var gate = CompactionGate.init(trace.clock.base_io, false);
    gate.attach(&gateway);

    const overrides = makeSoftCaps(payload_bytes);
    var spy = SpyDeps.init(alloc);
    defer spy.deinit();
    spy.hooks.available_capability_overrides = &overrides;

    var fixture = PromptFixture{ .workspace_root = trace.root };
    var config = fixture.config();
    config.session_child_capability = &cap;
    config.trace_chat = 1;
    config.gateway_retry_count = 1;

    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(alloc);
    try agent.restoreHistory(alloc, history.turns.items);

    var job = fixture.job();
    job.model = @constCast(default_model);
    job.history = history.turns.items;
    job.agent_settings.max_tool_result_bytes = 256 * 1024;
    try runTurn(alloc, &agent, &gateway, &spy, config, job);
    try std.testing.expectEqual(@as(usize, 0), gate.main_thread_calls.load(.seq_cst));
    try std.testing.expect(TraceClockIo.waitFor(.bg_done, 1, wait_limit_ms));
    try std.testing.expectEqual(@as(usize, 2), gatewayCompactionCount(&gateway));

    spy_blobs.setError(error.AccessDenied);
    _ = try history.syncFromHooks(&spy.hooks, 0);
    job.history = history.turns.items;
    try runTurn(alloc, &agent, &gateway, &spy, config, job);

    var comp_calls: [4]types.ModelCallRecord = undefined;
    var comp_len: usize = 0;
    for (spy.hooks.model_calls.items) |call| {
        if (call.purpose != .compaction) continue;
        try std.testing.expect(comp_len < comp_calls.len);
        comp_calls[comp_len] = call;
        comp_len += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), comp_len);

    // Earlier call is cancelled with finish preserved ("not used (compaction)"), no failure text.
    try std.testing.expectEqual(types.ModelCallOutcome.cancelled, comp_calls[0].outcome);
    try std.testing.expectEqual(@as(?[]const u8, null), comp_calls[0].failure);
    try std.testing.expectEqualStrings("stop", comp_calls[0].finish.?);
    try std.testing.expectEqualStrings("gen-bg-1", comp_calls[0].generation_id.?);
    const earlier_row = try formatModelCallText(alloc, comp_calls[0]);
    defer alloc.free(earlier_row);
    try std.testing.expect(std.mem.find(u8, earlier_row, " · not used (compaction)") != null);
    try std.testing.expect(std.mem.find(u8, earlier_row, "gen-bg-1") != null);

    // Only the last call is marked failed with the concrete save error cause and cleared finish.
    try std.testing.expectEqual(types.ModelCallOutcome.failed, comp_calls[1].outcome);
    try std.testing.expectEqual(@as(?[]const u8, null), comp_calls[1].finish);
    try std.testing.expectEqualStrings("compaction not saved: permission denied", comp_calls[1].failure.?);
    try std.testing.expectEqualStrings("gen-bg-2", comp_calls[1].generation_id.?);
    const last_row = try formatModelCallText(alloc, comp_calls[1]);
    defer alloc.free(last_row);
    try std.testing.expect(std.mem.find(u8, last_row, "compaction not saved: permission denied") != null);
    try std.testing.expect(std.mem.find(u8, last_row, "(compaction)") != null);
}

test "bg_compaction: E13 SessionPersistenceUncertain stops loudly and latches session (RULES H1)" {
    try requireAsyncCompaction();
    const alloc = std.testing.allocator;

    var err_buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(uncertain_error_text, types.plainErrorText("SessionPersistenceUncertain", &err_buf));

    const payload_bytes: usize = 32_000;
    inline for (.{ true, false }) |fail_at_flush| {
        compactor.resetTraceForTest();
        defer compactor.resetTraceForTest();

        var trace = try TraceSession.init(alloc, false);
        defer trace.deinit();
        var history = try OwnedHistory.initCompactable(alloc, payload_bytes);
        defer history.deinit();
        var spy_blobs = SpyBlobs.init(alloc, trace.clock.base_io);
        defer spy_blobs.deinit();
        var cap = try spy_blobs.capability(alloc);
        defer cap.deinit();

        var gateway = FakeGateway.init(alloc, &.{ .{ .content = "t1" }, .{ .content = "t2" }, .{ .content = "t3" } });
        defer gateway.deinit();
        gateway.compaction_completions = &.{.{ .content = valid_summary }};
        var gate = CompactionGate.init(trace.clock.base_io, false);
        gate.attach(&gateway);

        const overrides = makeSoftCaps(payload_bytes);
        var spy = SpyDeps.init(alloc);
        defer spy.deinit();
        spy.hooks.available_capability_overrides = &overrides;
        spy.enable_activity = true;
        spy_blobs.latch = &spy;

        var fixture = PromptFixture{ .workspace_root = trace.root };
        var config = fixture.config();
        config.session_child_capability = &cap;
        config.trace_chat = 1;
        config.gateway_retry_count = 1;

        var agent: runtime_agent.Agent = .{};
        defer agent.deinit(alloc);
        try agent.restoreHistory(alloc, history.turns.items);

        var job = fixture.job();
        job.model = @constCast(default_model);
        job.history = history.turns.items;
        job.agent_settings.max_tool_result_bytes = 256 * 1024;
        try runTurn(alloc, &agent, &gateway, &spy, config, job);
        try std.testing.expectEqual(@as(usize, 0), gate.main_thread_calls.load(.seq_cst));
        try std.testing.expect(TraceClockIo.waitFor(.bg_done, 1, wait_limit_ms));

        if (fail_at_flush) {
            spy_blobs.setError(error.SessionPersistenceUncertain);
        } else {
            spy.commit_error = error.SessionPersistenceUncertain;
        }
        _ = try history.syncFromHooks(&spy.hooks, 0);
        job.history = history.turns.items;

        const main_calls_before_t2 = blk: {
            gateway.mutex.lockUncancelable(trace.clock.base_io);
            defer gateway.mutex.unlock(trace.clock.base_io);
            break :blk gateway.index;
        };
        try std.testing.expectError(error.SessionPersistenceUncertain, runTurn(alloc, &agent, &gateway, &spy, config, job));
        const main_calls_after_t2 = blk: {
            gateway.mutex.lockUncancelable(trace.clock.base_io);
            defer gateway.mutex.unlock(trace.clock.base_io);
            break :blk gateway.index;
        };
        // Swap failure must stop Turn 2 immediately without issuing a main request or swallowing the error.
        try std.testing.expectEqual(main_calls_before_t2, main_calls_after_t2);
        try std.testing.expect(spy.persistence_uncertain.load(.seq_cst));
        try std.testing.expect(spy.last_compaction_failure != null);
        try std.testing.expectEqual(error.SessionPersistenceUncertain, spy.last_compaction_failure.?.err);
        try std.testing.expect(!hasCompactedSummary(spy.hooks.history_turns.items));
        try std.testing.expectEqual(@as(usize, 0), spy.commit_count.load(.seq_cst));

        // Clear the one-shot injected fault; like `session_adapter.Session` (D40)
        // and `BlobHost.putRecord`, the latched session keeps refusing later writes,
        // so Turn 3 must return `SessionPersistenceUncertain` without committing.
        spy_blobs.setError(null);
        spy.commit_error = null;
        const history_len_after_t2 = spy.hooks.history_turns.items.len;
        const turn3_res = runTurn(alloc, &agent, &gateway, &spy, config, job);
        try std.testing.expectError(error.SessionPersistenceUncertain, turn3_res);
        try std.testing.expectEqual(history_len_after_t2, spy.hooks.history_turns.items.len);
        try std.testing.expectEqual(@as(usize, 0), spy.commit_count.load(.seq_cst));
    }
}

// ============================================================================
// E14: Snapshot usage, "not used" Ctrl+O text, (0,0) drain, and calibration
// ============================================================================

test "bg_compaction: E14 writeModelCallText formats not used only when async_compaction is enabled" {
    const alloc = std.testing.allocator;
    const base: types.ModelCallRecord = .{
        .at_ms = 1_700_000_000_000,
        .elapsed_ms = 2_140,
        .purpose = .compaction,
        .outcome = .cancelled,
        .provider = "gateway",
        .model = "anthropic/claude-opus-4.6",
        .finish = "stop",
        .input_tokens = 12_340,
        .output_tokens = 456,
    };

    if (async_flag_exists and !build_options.async_compaction) {
        for ([_]?[]const u8{ "stop", "other", null, "length" }) |finish| {
            var rec = base;
            rec.finish = finish;
            const rendered = try formatModelCallText(alloc, rec);
            defer alloc.free(rendered);
            try std.testing.expect(std.mem.find(u8, rendered, "not used") == null);
            try std.testing.expect(std.mem.endsWith(u8, rendered, " · cancelled (compaction)"));
        }
        return;
    }

    // Flag enabled (or absent on b3e6502eb9, where this intentionally fails).
    {
        const rendered = try formatModelCallText(alloc, base);
        defer alloc.free(rendered);
        try std.testing.expect(std.mem.endsWith(u8, rendered, " · not used (compaction)"));
    }
    {
        var rec = base;
        rec.finish = "other";
        const rendered = try formatModelCallText(alloc, rec);
        defer alloc.free(rendered);
        try std.testing.expect(std.mem.endsWith(u8, rendered, " · not used (compaction)"));
    }
    {
        var rec = base;
        rec.generation_id = "gen_01";
        const rendered = try formatModelCallText(alloc, rec);
        defer alloc.free(rendered);
        try std.testing.expect(std.mem.endsWith(u8, rendered, " · gen_01 · not used (compaction)"));
    }
    for ([_]?[]const u8{ null, "length", "tool_calls", "content_filter" }) |finish| {
        var rec = base;
        rec.finish = finish;
        const rendered = try formatModelCallText(alloc, rec);
        defer alloc.free(rendered);
        try std.testing.expect(std.mem.endsWith(u8, rendered, " · cancelled (compaction)"));
    }
}

test "bg_compaction: E14 snapshot usage, no empty receipt, between-turn (0,0) drain, and calibration" {
    try requireAsyncCompaction();
    const alloc = std.testing.allocator;
    const payload_bytes: usize = 32_000;

    // Part A: Snapshot (provider, billing) preserved on discard/reap after switching route,
    // between-turn drain places record at (0, 0) before Turn N+1's first save,
    // and discarded .cancelled .compaction record does not clear calibration.
    {
        compactor.resetTraceForTest();
        defer compactor.resetTraceForTest();
        var trace = try TraceSession.init(alloc, false);
        defer trace.deinit();
        var history = try OwnedHistory.initCompactable(alloc, payload_bytes);
        defer history.deinit();

        var gateway = FakeGateway.init(alloc, &.{
            .{ .content = "t1", .generation_id = "gen_m1", .usage = .{ .input_tokens = 8_200, .output_tokens = 10 } },
            .{ .content = "t2", .generation_id = "gen_m2", .usage = .{ .input_tokens = 8_300, .output_tokens = 10 } },
        });
        defer gateway.deinit();
        gateway.compaction_completions = &.{.{
            .content = valid_summary,
            .generation_id = "gen_bg_snap",
            .usage = .{ .input_tokens = 777, .output_tokens = 88 },
        }};
        var gate = CompactionGate.init(trace.clock.base_io, true);
        defer gate.setRelease();
        gate.attach(&gateway);

        const soft = makeSoftCaps(payload_bytes)[0].capabilities;
        var overrides = [_]ModelCapabilityOverride{.{ .model = default_model, .capabilities = soft }};
        var spy = SpyDeps.init(alloc);
        defer spy.deinit();
        spy.hooks.available_capability_overrides = &overrides;
        spy.hooks.record_usages = true;
        spy.hooks.enable_session_log = true;

        var fixture = PromptFixture{ .workspace_root = trace.root };
        var config = fixture.config();
        config.gateway_retry_count = 1;

        var agent: runtime_agent.Agent = .{};
        defer agent.deinit(alloc);
        try agent.restoreHistory(alloc, history.turns.items);

        var job1 = fixture.job();
        job1.provider = .gateway;
        job1.credential_source = .ai_gateway_api_key;
        job1.model = @constCast(default_model);
        job1.history = history.turns.items;
        job1.agent_settings.max_tool_result_bytes = 256 * 1024;
        try runTurn(alloc, &agent, &gateway, &spy, config, job1);
        try std.testing.expectEqual(@as(usize, 0), gate.main_thread_calls.load(.seq_cst));
        try std.testing.expect(gate.waitEntered(wait_limit_ms));

        // Finish bg job between Turn 1 and Turn 2.
        gate.setRelease();
        try std.testing.expect(TraceClockIo.waitFor(.bg_done, 1, wait_limit_ms));

        // Switch provider & billing before Turn 2 (causes discard + reap).
        _ = try history.syncFromHooks(&spy.hooks, 0);
        overrides[0].capabilities.context_window = 1_000_000;
        var job2 = job1;
        job2.provider = .codex;
        job2.credential_source = .chatgpt_subscription;
        job2.history = history.turns.items;
        spy.resetTurnPieceProbe();
        try runTurn(alloc, &agent, &gateway, &spy, config, job2);

        // Snapshot (gateway, metered) was recorded, not (codex, subscription).
        var found_snap = false;
        for (spy.hooks.recorded_sources.items) |maybe_src| {
            const src = maybe_src orelse continue;
            if (src.request_id != null and std.mem.eql(u8, src.request_id.?, "gen_bg_snap")) {
                found_snap = true;
                try std.testing.expectEqualStrings("gateway", src.provider);
                try std.testing.expectEqual(@as(?session_usage.Billing, .metered), src.billing);
            }
        }
        try std.testing.expect(found_snap);

        // Drained live before Turn 2's first prompt save, while kept out of the pre-step-0
        // prompt piece so step 0 `runtime_context`/`context_note` can precede it without
        // triggering `sessions_v2_stream_mismatch`, then persisted at (0, 0) on commit.
        try std.testing.expect(spy.first_piece_captured);
        try std.testing.expect(spy.compaction_calls_at_first_piece >= 1);
        try std.testing.expectEqual(@as(usize, 0), spy.first_piece_saved_model_calls);
        const committed_turn = spy.hooks.history_turns.items[spy.hooks.history_turns.items.len - 1].assistant;
        var persisted_discard = false;
        for (committed_turn.execution.model_calls) |call| {
            if (call.purpose == .compaction and call.generation_id != null and std.mem.eql(u8, call.generation_id.?, "gen_bg_snap")) {
                try std.testing.expectEqual(@as(usize, 0), call.after_tool_step_count);
                try std.testing.expectEqual(@as(usize, 0), call.after_steering_count);
                try std.testing.expectEqual(types.ModelCallOutcome.cancelled, call.outcome);
                persisted_discard = true;
            }
        }
        try std.testing.expect(persisted_discard);
        var discarded_call: ?types.ModelCallRecord = null;
        for (spy.hooks.model_calls.items) |call| {
            if (call.purpose == .compaction and call.generation_id != null and std.mem.eql(u8, call.generation_id.?, "gen_bg_snap")) {
                discarded_call = call;
                try std.testing.expectEqual(@as(usize, 0), call.after_tool_step_count);
                try std.testing.expectEqual(@as(usize, 0), call.after_steering_count);
                try std.testing.expectEqual(types.ModelCallOutcome.cancelled, call.outcome);
            }
        }
        try std.testing.expect(discarded_call != null);

        // Discarded completed .compaction record (outcome == .cancelled) must not clear calibration.
        const route = try model_provider.routeKey(alloc, .gateway, default_model);
        defer alloc.free(route);
        var calls = [_]types.ModelCallRecord{
            .{
                .at_ms = 1_000,
                .purpose = .turn,
                .outcome = .completed,
                .provider = "gateway",
                .model = default_model,
                .finish = "stop",
                .input_tokens = 8_200,
                .output_tokens = 10,
                .request_estimate = .{ .serialized_bytes = 32_000, .text_tokens = 8_000, .estimated_input_tokens = 8_000 },
            },
            discarded_call.?,
        };
        const replay_history = [_]HistoryTurn{.{ .assistant = .{
            .user = .{ .text = @constCast("u") },
            .assistant = @constCast("a"),
            .execution = .{ .model_calls = &calls },
        } }};
        var resumed: runtime_agent.Agent = .{};
        defer resumed.deinit(alloc);
        resumed.restoreRequestTokenCalibration(&replay_history, route);
        try std.testing.expect(resumed.request_token_calibration != null);
        try std.testing.expectEqual(@as(usize, 8_200), resumed.request_token_calibration.?.cost.exact_input_tokens);
    }

    // Part B: Failed bg call with no receipt emits 0 `record_usage` entries (no synthetic Receipt{}).
    {
        compactor.resetTraceForTest();
        defer compactor.resetTraceForTest();
        var trace = try TraceSession.init(alloc, true);
        defer trace.deinit();
        var history = try OwnedHistory.initCompactable(alloc, payload_bytes);
        defer history.deinit();

        var gateway = FakeGateway.init(alloc, &.{
            .{ .content = "t1", .generation_id = "gen_m1", .usage = .{ .input_tokens = 500, .output_tokens = 10 } },
            .{ .content = "t2", .generation_id = "gen_m2", .usage = .{ .input_tokens = 600, .output_tokens = 10 } },
        });
        defer gateway.deinit();
        gateway.compaction_completions = &.{.{ .status = .service_unavailable, .err_body = "{\"error\":\"down\"}" }};
        gateway.repeat_last_compaction_completion = true;
        var gate = CompactionGate.init(trace.clock.base_io, false);
        gate.attach(&gateway);

        var overrides = makeSoftCaps(payload_bytes);
        var spy = SpyDeps.init(alloc);
        defer spy.deinit();
        spy.hooks.available_capability_overrides = &overrides;
        spy.hooks.record_usages = true;

        var fixture = PromptFixture{ .workspace_root = trace.root };
        var config = fixture.config();
        config.gateway_retry_count = 1;

        var agent: runtime_agent.Agent = .{};
        defer agent.deinit(alloc);
        try agent.restoreHistory(alloc, history.turns.items);

        var job = fixture.job();
        job.model = @constCast(default_model);
        job.history = history.turns.items;
        job.agent_settings.max_tool_result_bytes = 256 * 1024;
        try runTurn(alloc, &agent, &gateway, &spy, config, job);
        try std.testing.expectEqual(@as(usize, 0), gate.main_thread_calls.load(.seq_cst));
        try std.testing.expect(TraceClockIo.waitFor(.bg_done, 1, wait_limit_ms));
        overrides[0].capabilities.context_window = 1_000_000;
        try runTurn(alloc, &agent, &gateway, &spy, config, job);

        // Only the 2 main-turn usages; zero compaction/empty receipts.
        try std.testing.expectEqual(@as(usize, 2), spy.hooks.recorded_usages.items.len);
        for (spy.hooks.recorded_usages.items) |u| {
            try std.testing.expect((u.input_tokens orelse 0) > 0 or (u.output_tokens orelse 0) > 0);
        }
    }
}

// ============================================================================
// E15: Flag declaration check (cwd-independent)
// ============================================================================

test "bg_compaction: E15 build_options exposes async_compaction flag" {
    try requireAsyncCompaction();
    try std.testing.expect(async_flag_exists);
    if (comptime async_flag_exists) {
        try std.testing.expect(build_options.async_compaction);
    }
}

// ============================================================================
// E16: Process cap = 4 & 4 MiB per-job staged cap
// ============================================================================

test "bg_compaction: E16 process cap 4 skips 5th session and launches after release" {
    try requireAsyncCompaction();
    const alloc = std.testing.allocator;
    compactor.resetTraceForTest();
    defer compactor.resetTraceForTest();

    var trace = try TraceSession.init(alloc, false);
    defer trace.deinit();

    const payload_bytes: usize = 32_000;
    const overrides = makeSoftCaps(payload_bytes);
    const main_replies = [_]FakeCompletion{ .{ .content = "t1" }, .{ .content = "t2" } };
    const compact_replies = [_]FakeCompletion{.{ .content = valid_summary }};

    const Session = struct {
        history: OwnedHistory,
        gateway: FakeGateway,
        gate: CompactionGate,
        spy: SpyDeps,
        fixture: PromptFixture,
        agent: runtime_agent.Agent = .{},
    };

    var sessions = try alloc.alloc(Session, 5);
    defer alloc.free(sessions);
    var initialized: usize = 0;
    defer {
        for (sessions[0..initialized]) |*s| s.gate.setRelease();
        for (sessions[0..initialized]) |*s| {
            if (s.gate.bg_thread_calls.load(.seq_cst) > 0) _ = s.gate.waitExited(wait_limit_ms);
        }
        for (sessions[0..initialized]) |*s| {
            s.agent.deinit(alloc);
            s.spy.deinit();
            s.gateway.deinit();
            s.history.deinit();
        }
    }

    for (sessions) |*s| {
        s.* = .{
            .history = try OwnedHistory.initCompactable(alloc, payload_bytes),
            .gateway = FakeGateway.init(alloc, &main_replies),
            .gate = CompactionGate.init(trace.clock.base_io, true),
            .spy = SpyDeps.init(alloc),
            .fixture = .{ .workspace_root = trace.root },
        };
        initialized += 1;
        s.gateway.compaction_completions = &compact_replies;
        s.gate.attach(&s.gateway);
        s.spy.hooks.available_capability_overrides = &overrides;
        try s.agent.restoreHistory(alloc, s.history.turns.items);
    }

    // Launch 4 concurrent bg jobs.
    for (sessions[0..4]) |*s| {
        var config = s.fixture.config();
        config.gateway_retry_count = 1;
        var job = s.fixture.job();
        job.model = @constCast(default_model);
        job.history = s.history.turns.items;
        job.agent_settings.max_tool_result_bytes = 256 * 1024;
        try runTurn(alloc, &s.agent, &s.gateway, &s.spy, config, job);
        try std.testing.expectEqual(@as(usize, 0), s.gate.main_thread_calls.load(.seq_cst));
        try std.testing.expect(s.gate.waitEntered(wait_limit_ms));
    }

    // 5th session must skip launch with bg_skip_cap and no Ctrl+O error.
    {
        const s = &sessions[4];
        var config = s.fixture.config();
        config.gateway_retry_count = 1;
        var job = s.fixture.job();
        job.model = @constCast(default_model);
        job.history = s.history.turns.items;
        job.agent_settings.max_tool_result_bytes = 256 * 1024;
        try runTurn(alloc, &s.agent, &s.gateway, &s.spy, config, job);
        try std.testing.expectEqual(@as(usize, 0), gatewayCompactionCount(&s.gateway));
        for (s.spy.hooks.model_calls.items) |call| {
            try std.testing.expect(!(call.purpose == .compaction and call.outcome == .failed));
        }
        const log_bytes = try trace.read(alloc);
        defer alloc.free(log_bytes);
        try std.testing.expect(std.mem.find(u8, log_bytes, WatchEvent.bg_skip_cap.needle()) != null);
    }

    // Release 1 -> 5th session can now launch.
    sessions[0].gate.setRelease();
    try std.testing.expect(TraceClockIo.waitFor(.bg_done, 1, wait_limit_ms));
    {
        const s = &sessions[4];
        var config = s.fixture.config();
        config.gateway_retry_count = 1;
        var job = s.fixture.job();
        job.model = @constCast(default_model);
        job.history = s.history.turns.items;
        job.agent_settings.max_tool_result_bytes = 256 * 1024;
        try runTurn(alloc, &s.agent, &s.gateway, &s.spy, config, job);
        try std.testing.expect(s.gate.waitEntered(wait_limit_ms));
        try std.testing.expectEqual(@as(usize, 1), gatewayCompactionCount(&s.gateway));
    }
}

test "bg_compaction: E16 per-job 4 MiB staged cap aborts cleanly" {
    try requireAsyncCompaction();
    const alloc = std.testing.allocator;
    compactor.resetTraceForTest();
    defer compactor.resetTraceForTest();

    var trace = try TraceSession.init(alloc, false);
    defer trace.deinit();

    const oversized_bytes: usize = 4 * 1024 * 1024 + 4 * 1024;
    var history = try OwnedHistory.initCompactable(alloc, oversized_bytes);
    defer history.deinit();

    var spy_blobs = SpyBlobs.init(alloc, trace.clock.base_io);
    defer spy_blobs.deinit();
    var cap = try spy_blobs.capability(alloc);
    defer cap.deinit();

    var gateway = FakeGateway.init(alloc, &.{ .{ .content = "t1" }, .{ .content = "t2" } });
    defer gateway.deinit();
    gateway.compaction_completions = &.{.{ .content = valid_summary }};
    var gate = CompactionGate.init(trace.clock.base_io, false);
    gate.attach(&gateway);

    var overrides = makeSoftCaps(oversized_bytes);
    var spy = SpyDeps.init(alloc);
    defer spy.deinit();
    spy.hooks.available_capability_overrides = &overrides;

    var fixture = PromptFixture{ .workspace_root = trace.root };
    var config = fixture.config();
    config.session_child_capability = &cap;
    config.gateway_retry_count = 1;

    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(alloc);
    try agent.restoreHistory(alloc, history.turns.items);

    var job = fixture.job();
    job.model = @constCast(default_model);
    job.history = history.turns.items;
    job.agent_settings.max_tool_result_bytes = oversized_bytes + 64 * 1024;
    try runTurn(alloc, &agent, &gateway, &spy, config, job);
    try std.testing.expectEqual(@as(usize, 0), gate.main_thread_calls.load(.seq_cst));
    try std.testing.expect(TraceClockIo.waitForAny(&.{ .bg_done, .bg_discard, .bg_unavailable }, 1, wait_limit_ms));

    overrides[0].capabilities.context_window = 20_000_000;
    try runTurn(alloc, &agent, &gateway, &spy, config, job);
    try std.testing.expectEqual(@as(usize, 0), spy.commit_count.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), spy_blobs.compactedCount());
}

// ============================================================================
// E17: after_conversation (B2), Token Pass no-switch (B3), Headway (G2), Astra skip
// ============================================================================

test "bg_compaction: E17 after_conversation, Token Pass no-switch, Headway like-for-like, and Astra skip" {
    try requireAsyncCompaction();
    const alloc = std.testing.allocator;
    const payload_bytes: usize = 32_000;

    // B2: Local bg call 1 sends `after_conversation` messages (not isolated 2-message transcript).
    {
        compactor.resetTraceForTest();
        defer compactor.resetTraceForTest();
        var trace = try TraceSession.init(alloc, false);
        defer trace.deinit();
        var history = try OwnedHistory.initCompactable(alloc, payload_bytes);
        defer history.deinit();

        var gateway = FakeGateway.init(alloc, &.{.{ .content = "t1" }});
        defer gateway.deinit();
        gateway.compaction_completions = &.{.{ .content = valid_summary }};
        var gate = CompactionGate.init(trace.clock.base_io, false);
        gate.attach(&gateway);

        const overrides = makeSoftCaps(payload_bytes);
        var spy = SpyDeps.init(alloc);
        defer spy.deinit();
        spy.hooks.available_capability_overrides = &overrides;

        var fixture = PromptFixture{ .workspace_root = trace.root };
        var config = fixture.config();
        config.gateway_retry_count = 1;

        var agent: runtime_agent.Agent = .{};
        defer agent.deinit(alloc);
        try agent.restoreHistory(alloc, history.turns.items);
        var job = fixture.job();
        job.model = @constCast(default_model);
        job.history = history.turns.items;
        job.agent_settings.max_tool_result_bytes = 256 * 1024;
        try runTurn(alloc, &agent, &gateway, &spy, config, job);
        try std.testing.expectEqual(@as(usize, 0), gate.main_thread_calls.load(.seq_cst));
        try std.testing.expect(TraceClockIo.waitFor(.bg_done, 1, wait_limit_ms));
        try std.testing.expect(gate.has_after_conversation.load(.seq_cst));
        try std.testing.expect(gate.has_old_sentinel_in_body.load(.seq_cst));
        try std.testing.expect(gate.prompt_msg_count.load(.seq_cst) > 2);
    }

    // B3: On `.gateway` with active Token Pass fallback, primary failure sends 0 requests with model != job.model.
    {
        token_pass_team.clear();
        defer token_pass_team.clear();
        const catalog = [_]model_catalog.ModelCatalogEntry{
            .{ .id = @constCast("zai/glm-5.3"), .model_type = @constCast("language"), .token_pass = true },
            .{ .id = @constCast("deepseek/deepseek-v4.1-flash"), .model_type = @constCast("language"), .token_pass = true },
        };
        token_pass_team.publishCatalog(&catalog);
        token_pass_team.publishAnswer(.has_pass, true);
        try std.testing.expect(token_pass_team.compactionFallback("zai/glm-5.3") != null);

        compactor.resetTraceForTest();
        defer compactor.resetTraceForTest();
        var trace = try TraceSession.init(alloc, true);
        defer trace.deinit();
        var history = try OwnedHistory.initCompactable(alloc, payload_bytes);
        defer history.deinit();

        var gateway = FakeGateway.init(alloc, &.{.{ .content = "t1" }});
        defer gateway.deinit();
        gateway.compaction_completions = &.{.{ .status = .internal_server_error, .err_body = "{\"error\":\"boom\"}" }};
        gateway.repeat_last_compaction_completion = true;
        var gate = CompactionGate.init(trace.clock.base_io, false);
        gate.attach(&gateway);

        const soft = makeSoftCaps(payload_bytes)[0].capabilities;
        const overrides = [_]ModelCapabilityOverride{.{ .model = "zai/glm-5.3", .capabilities = soft }};
        var spy = SpyDeps.init(alloc);
        defer spy.deinit();
        spy.hooks.available_capability_overrides = &overrides;

        var fixture = PromptFixture{ .workspace_root = trace.root };
        var config = fixture.config();
        config.gateway_retry_count = 1;

        var agent: runtime_agent.Agent = .{};
        defer agent.deinit(alloc);
        try agent.restoreHistory(alloc, history.turns.items);
        var job = fixture.job();
        job.provider = .gateway;
        job.model = @constCast("zai/glm-5.3");
        job.history = history.turns.items;
        job.agent_settings.max_tool_result_bytes = 256 * 1024;
        try runTurn(alloc, &agent, &gateway, &spy, config, job);
        try std.testing.expectEqual(@as(usize, 0), gate.main_thread_calls.load(.seq_cst));
        try std.testing.expect(TraceClockIo.waitFor(.bg_done, 1, wait_limit_ms));
        try std.testing.expect(gatewayCompactionCount(&gateway) >= 1);
        for (gateway.request_models.items) |m| {
            try std.testing.expectEqualStrings("zai/glm-5.3", m);
        }
    }

    // G2: Mid-turn splice after delta appended avoids false no-progress hold when
    // [C, delta, active] < 90% of [H[0..k], delta, active] even if >= 90% of earlier sent_tokens.
    {
        compactor.resetTraceForTest();
        defer compactor.resetTraceForTest();
        var trace = try TraceSession.init(alloc, false);
        defer trace.deinit();
        var history = try OwnedHistory.initCompactable(alloc, payload_bytes);
        defer history.deinit();

        const delta_text = try alloc.alloc(u8, 24_000);
        defer alloc.free(delta_text);
        @memset(delta_text, 'd');
        const medium_summary = try std.mem.concat(alloc, u8, &.{
            "Turn 1\nIn between: ",
            text_utils.repeat("s", 12_000),
            "\nT1: summary note.\n",
        });
        defer alloc.free(medium_summary);

        const calls = [_]ToolCall{test_support.toolCall("g2-call", "read_file", "{\"path\":\"delta.txt\"}")};
        var gateway = FakeGateway.init(alloc, &.{
            .{ .tool_calls = &calls },
            .{ .content = "Done after splice" },
        });
        defer gateway.deinit();
        gateway.compaction_completions = &.{.{ .content = medium_summary }};
        var gate = CompactionGate.init(trace.clock.base_io, false);
        gate.attach(&gateway);

        // With `auto_compact_percent = 40` and usable = 22_000 (`compact_at = 8_800`,
        // soft = `7/8 * 8_800 = 7_700`), initial ~8_200 sits strictly in the soft
        // band (below `duePoint`). Adding ~6_000 delta yields ~14_200 (< 22_000).
        // After splice, ~3_000 + 6_000 = 9_000 >= 90% of 8_200, yet < 90% of 14_200.
        const overrides = [_]ModelCapabilityOverride{.{
            .model = default_model,
            .capabilities = .{ .context_window = 27_000, .max_output_tokens = 5_000 },
        }};
        const WaitForBgDoneExec = struct {
            gate: *CompactionGate,
            delta: []const u8,
            fn run(ctx: *anyopaque, _: runtime_tool_contracts.ToolExecutionRequest) anyerror!runtime_tool_contracts.ToolExecutionResult {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                if (self.gate.main_thread_calls.load(.seq_cst) == 0) {
                    _ = TraceClockIo.waitFor(.bg_done, 1, wait_limit_ms);
                }
                return .{ .model_output = self.delta };
            }
        };
        var exec_wait: WaitForBgDoneExec = .{ .gate = &gate, .delta = delta_text };

        var spy = SpyDeps.init(alloc);
        defer spy.deinit();
        spy.hooks.available_capability_overrides = &overrides;
        spy.hooks.permission_decisions = &.{.once};
        spy.hooks.exec_plans = &.{.{ .result = .{ .model_output = delta_text } }};
        spy.hooks.execute_delegate = .{ .ctx = &exec_wait, .run = WaitForBgDoneExec.run };

        var fixture = PromptFixture{ .workspace_root = trace.root };
        var config = fixture.config();
        config.gateway_retry_count = 1;

        var agent: runtime_agent.Agent = .{};
        defer agent.deinit(alloc);
        try agent.restoreHistory(alloc, history.turns.items);
        var job = fixture.job();
        job.model = @constCast(default_model);
        job.history = history.turns.items;
        job.agent_settings.auto_compact_percent = 40;
        job.agent_settings.max_tool_result_bytes = 256 * 1024;
        try runTurn(alloc, &agent, &gateway, &spy, config, job);
        try std.testing.expectEqual(@as(usize, 0), gate.main_thread_calls.load(.seq_cst));

        const log_bytes = try trace.read(alloc);
        defer alloc.free(log_bytes);
        try std.testing.expect(std.mem.find(u8, log_bytes, WatchEvent.bg_splice.needle()) != null);
        try std.testing.expect(std.mem.find(u8, log_bytes, "automatic compaction held") == null);
    }

    // GPT-6.3 Astra skips bg launch (stays sync).
    {
        compactor.resetTraceForTest();
        defer compactor.resetTraceForTest();
        var trace = try TraceSession.init(alloc, false);
        defer trace.deinit();
        var history = try OwnedHistory.initCompactable(alloc, payload_bytes);
        defer history.deinit();

        var gateway = FakeGateway.init(alloc, &.{.{ .content = "astra done" }});
        defer gateway.deinit();
        gateway.allow_compaction_reply_tail = true;
        gateway.compaction_completions = &.{.{ .content = valid_summary }};
        gateway.repeat_last_compaction_completion = true;
        var gate = CompactionGate.init(trace.clock.base_io, false);
        gate.attach(&gateway);

        const soft = makeSoftCaps(payload_bytes)[0].capabilities;
        const overrides = [_]ModelCapabilityOverride{.{ .model = "openai/gpt-6.3-astra", .capabilities = soft }};
        var spy = SpyDeps.init(alloc);
        defer spy.deinit();
        spy.hooks.available_capability_overrides = &overrides;
        spy.hooks.capability_overrides = &overrides;

        var fixture = PromptFixture{ .workspace_root = trace.root };
        var config = fixture.config();
        config.gateway_retry_count = 1;

        var agent: runtime_agent.Agent = .{};
        defer agent.deinit(alloc);
        try agent.restoreHistory(alloc, history.turns.items);
        var job = fixture.job();
        job.model = @constCast("openai/gpt-6.3-astra");
        job.history = history.turns.items;
        job.agent_settings.max_tool_result_bytes = 256 * 1024;
        try runTurn(alloc, &agent, &gateway, &spy, config, job);

        const log_bytes = try trace.read(alloc);
        defer alloc.free(log_bytes);
        try std.testing.expect(std.mem.find(u8, log_bytes, WatchEvent.bg_snapshot.needle()) == null);
        try std.testing.expect(std.mem.find(u8, log_bytes, WatchEvent.bg_launch.needle()) == null);
        try std.testing.expectEqual(@as(usize, 0), gate.bg_thread_calls.load(.seq_cst));
    }
}

// ============================================================================
// D-3: 5-provider response-head deadline expiry (runs on ALL builds!)
// ============================================================================

const DeadlineCallbacks = struct {
    fn ignore(_: *anyopaque, _: agent_stream_provider.Event) void {}
    fn admit(_: *anyopaque) anyerror!void {}
    fn unexpectedConsume(
        _: Allocator,
        _: *std.Io.Reader,
        _: agent_stream_provider.ModelRequest,
        _: ?sse.Progress,
        _: []const []const u8,
    ) anyerror!agent_stream_provider.Result {
        return error.TestUnexpectedResponse;
    }
};

fn expectStreamTimeout(alloc: Allocator, result: anyerror!agent_stream_provider.Result) !void {
    if (result) |ok| {
        var owned = ok;
        owned.deinit(alloc);
        return error.TestExpectedTimeout;
    } else |err| {
        try std.testing.expectEqual(error.Timeout, err);
    }
}

test "bg_compaction: D-3 all 5 native providers enforce response-head deadline" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    const short_deadline_ms: i64 = 150;
    const max_elapsed_ms: i64 = 2_000;
    const silent = [_]responses_test_server.Reply{.silent};

    // 1. gateway
    {
        errdefer std.debug.print("D-3 failed provider: gateway\n", .{});
        const server = try responses_test_server.Server.start(alloc, io, &silent);
        defer server.stop();
        const url = try server.url(alloc, "/v4/ai/language-model");
        defer alloc.free(url);
        const env = try raw_answer_testing.Env.install(alloc, &.{.{ "FX_GATEWAY_CHAT_URL", url }});
        defer env.deinit();

        var cancelled = std.atomic.Value(bool).init(false);
        var delivery = agent_stream_provider.DeliveryCertainty.init();
        var evidence: agent_stream_provider.AttemptEvidence = .{};
        var ctx: u8 = 0;
        const started = std.Io.Clock.Timestamp.now(io, .awake);
        const deadline = std.Io.Clock.Timestamp.fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(short_deadline_ms) });
        const res = builtin_gateway.agent_stream_provider.stream(alloc, .{
            .credential = .{ .direct = .{ .secret_bytes = "test-key", .source = .ai_gateway_api_key } },
            .model = "test/model",
            .retry_count = 1,
            .messages = &.{},
            .tool_choice = .none,
            .provider_options = .{},
            .prepared_request_body = "{}",
            .trace_ctx = .{},
            .content_capture_limit = 16 * 1024,
            .deadline = deadline,
            .delivery = &delivery,
            .attempt_evidence = &evidence,
            .events = .{ .context = &ctx, .emit_fn = DeadlineCallbacks.ignore },
            .admission = .{ .context = &ctx, .admit_fn = DeadlineCallbacks.admit },
            .cancel_flag = &cancelled,
        });
        const elapsed_ms = started.durationTo(std.Io.Clock.Timestamp.now(io, .awake)).raw.toMilliseconds();
        try expectStreamTimeout(alloc, res);
        try std.testing.expectEqual(@as(usize, 1), server.received().len);
        try std.testing.expect(elapsed_ms < max_elapsed_ms);
    }

    // 2. openai_codex
    {
        errdefer std.debug.print("D-3 failed provider: openai_codex\n", .{});
        const server = try responses_test_server.Server.start(alloc, io, &silent);
        defer server.stop();
        const url = try server.url(alloc, "/responses");
        defer alloc.free(url);
        const env = try raw_answer_testing.Env.install(alloc, &.{.{ "FX_TEST_OPENAI_CODEX_RESPONSES_URL", url }});
        defer env.deinit();

        var cancelled = std.atomic.Value(bool).init(false);
        var delivery = agent_stream_provider.DeliveryCertainty.init();
        var evidence: agent_stream_provider.AttemptEvidence = .{};
        var ctx: u8 = 0;
        const started = std.Io.Clock.Timestamp.now(io, .awake);
        const deadline = std.Io.Clock.Timestamp.fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(short_deadline_ms) });
        const res = openai_codex.streamPrepared(alloc, .{
            .credential = .{ .direct = .{ .secret_bytes = "test-token", .source = .chatgpt_subscription, .account_id = "acct_codex_test" } },
            .model = "gpt-5.6-luna",
            .retry_count = 1,
            .messages = &.{},
            .tool_choice = .none,
            .provider_options = .{},
            .trace_ctx = .{},
            .content_capture_limit = 16 * 1024,
            .deadline = deadline,
            .delivery = &delivery,
            .attempt_evidence = &evidence,
            .events = .{ .context = &ctx, .emit_fn = DeadlineCallbacks.ignore },
            .admission = .{ .context = &ctx, .admit_fn = DeadlineCallbacks.admit },
            .cancel_flag = &cancelled,
        }, "{\"model\":\"gpt-5.6-luna\",\"input\":[]}");
        const elapsed_ms = started.durationTo(std.Io.Clock.Timestamp.now(io, .awake)).raw.toMilliseconds();
        try expectStreamTimeout(alloc, res);
        try std.testing.expectEqual(@as(usize, 1), server.received().len);
        try std.testing.expect(elapsed_ms < max_elapsed_ms);
    }

    // 3. xai_grok
    {
        errdefer std.debug.print("D-3 failed provider: xai_grok\n", .{});
        const server = try responses_test_server.Server.start(alloc, io, &silent);
        defer server.stop();
        const url = try server.url(alloc, "/responses");
        defer alloc.free(url);
        const env = try raw_answer_testing.Env.install(alloc, &.{.{ "FX_TEST_XAI_GROK_RESPONSES_URL", url }});
        defer env.deinit();

        var cancelled = std.atomic.Value(bool).init(false);
        var delivery = agent_stream_provider.DeliveryCertainty.init();
        var evidence: agent_stream_provider.AttemptEvidence = .{};
        var ctx: u8 = 0;
        const started = std.Io.Clock.Timestamp.now(io, .awake);
        const deadline = std.Io.Clock.Timestamp.fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(short_deadline_ms) });
        const res = xai_grok.streamPrepared(alloc, .{
            .credential = .{ .direct = .{ .secret_bytes = "test-token", .source = .grok_subscription, .account_id = "acct_grok_test" } },
            .model = "grok-4.20",
            .retry_count = 1,
            .messages = &.{},
            .tool_choice = .none,
            .provider_options = .{},
            .trace_ctx = .{},
            .content_capture_limit = 16 * 1024,
            .deadline = deadline,
            .delivery = &delivery,
            .attempt_evidence = &evidence,
            .events = .{ .context = &ctx, .emit_fn = DeadlineCallbacks.ignore },
            .admission = .{ .context = &ctx, .admit_fn = DeadlineCallbacks.admit },
            .cancel_flag = &cancelled,
        }, "{\"model\":\"grok-4.20\",\"input\":[]}");
        const elapsed_ms = started.durationTo(std.Io.Clock.Timestamp.now(io, .awake)).raw.toMilliseconds();
        try expectStreamTimeout(alloc, res);
        try std.testing.expectEqual(@as(usize, 1), server.received().len);
        try std.testing.expect(elapsed_ms < max_elapsed_ms);
    }

    // 4. google_gemini
    {
        errdefer std.debug.print("D-3 failed provider: google_gemini\n", .{});
        const server = try responses_test_server.Server.start(alloc, io, &silent);
        defer server.stop();
        const base_url = try server.url(alloc, "");
        defer alloc.free(base_url);
        const env = try raw_answer_testing.Env.install(alloc, &.{.{ google_gemini.base_url_env, base_url }});
        defer env.deinit();

        var cancelled = std.atomic.Value(bool).init(false);
        var delivery = agent_stream_provider.DeliveryCertainty.init();
        var evidence: agent_stream_provider.AttemptEvidence = .{};
        var ctx: u8 = 0;
        const started = std.Io.Clock.Timestamp.now(io, .awake);
        const deadline = std.Io.Clock.Timestamp.fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(short_deadline_ms) });
        const res = google_gemini.streamPrepared(alloc, .{
            .credential = .{ .direct = .{ .secret_bytes = "test-gemini-key", .source = .gemini_api_key } },
            .model = "gemini-3-flash",
            .retry_count = 1,
            .messages = &.{},
            .tool_choice = .none,
            .provider_options = .{},
            .trace_ctx = .{},
            .content_capture_limit = 16 * 1024,
            .deadline = deadline,
            .delivery = &delivery,
            .attempt_evidence = &evidence,
            .events = .{ .context = &ctx, .emit_fn = DeadlineCallbacks.ignore },
            .admission = .{ .context = &ctx, .admit_fn = DeadlineCallbacks.admit },
            .cancel_flag = &cancelled,
        }, "{\"model\":\"gemini-3-flash\",\"input\":\"hi\"}");
        const elapsed_ms = started.durationTo(std.Io.Clock.Timestamp.now(io, .awake)).raw.toMilliseconds();
        try expectStreamTimeout(alloc, res);
        try std.testing.expectEqual(@as(usize, 1), server.received().len);
        try std.testing.expect(elapsed_ms < max_elapsed_ms);
    }

    // 5. configured_transport (short deadline < default first_response_ms)
    {
        errdefer std.debug.print("D-3 failed provider: configured_transport (short deadline)\n", .{});
        const server = try responses_test_server.Server.start(alloc, io, &silent);
        defer server.stop();
        const base_url = try server.url(alloc, "");
        defer alloc.free(base_url);
        const def: configured_provider.Definition = .{
            .id = "local-silent-deadline",
            .base_url = base_url,
            .protocol = .@"openai-chat-completions",
            .auth = .none,
        };

        var cancelled = std.atomic.Value(bool).init(false);
        var delivery = agent_stream_provider.DeliveryCertainty.init();
        var evidence: agent_stream_provider.AttemptEvidence = .{};
        var ctx: u8 = 0;
        const started = std.Io.Clock.Timestamp.now(io, .awake);
        const deadline = std.Io.Clock.Timestamp.fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(short_deadline_ms) });
        const res = configured_transport.send(alloc, &def, .{
            .credential = .{ .direct = .{ .secret_bytes = "", .source = .configured } },
            .model = "local-model",
            .retry_count = 1,
            .messages = &.{},
            .tool_choice = .none,
            .provider_options = .{},
            .trace_ctx = .{},
            .content_capture_limit = 16 * 1024,
            .deadline = deadline,
            .delivery = &delivery,
            .attempt_evidence = &evidence,
            .events = .{ .context = &ctx, .emit_fn = DeadlineCallbacks.ignore },
            .admission = .{ .context = &ctx, .admit_fn = DeadlineCallbacks.admit },
            .cancel_flag = &cancelled,
        }, "{}", DeadlineCallbacks.unexpectedConsume);
        const elapsed_ms = started.durationTo(std.Io.Clock.Timestamp.now(io, .awake)).raw.toMilliseconds();
        try expectStreamTimeout(alloc, res);
        try std.testing.expectEqual(@as(usize, 1), server.received().len);
        try std.testing.expect(elapsed_ms < max_elapsed_ms);
    }

    // 6. configured_transport (60 min deadline, 20 ms first_response_ms -> ends at 20 ms)
    {
        errdefer std.debug.print("D-3 failed provider: configured_transport (first_response_ms)\n", .{});
        const server = try responses_test_server.Server.start(alloc, io, &silent);
        defer server.stop();
        const base_url = try server.url(alloc, "");
        defer alloc.free(base_url);
        const def: configured_provider.Definition = .{
            .id = "local-silent-first-response",
            .base_url = base_url,
            .protocol = .@"openai-chat-completions",
            .auth = .none,
            .timeouts = .{ .first_response_ms = 20 },
        };

        var cancelled = std.atomic.Value(bool).init(false);
        var delivery = agent_stream_provider.DeliveryCertainty.init();
        var evidence: agent_stream_provider.AttemptEvidence = .{};
        var ctx: u8 = 0;
        const started = std.Io.Clock.Timestamp.now(io, .awake);
        const deadline = std.Io.Clock.Timestamp.fromNow(io, .{ .clock = .awake, .raw = .fromSeconds(60 * 60) });
        const res = configured_transport.send(alloc, &def, .{
            .credential = .{ .direct = .{ .secret_bytes = "", .source = .configured } },
            .model = "local-model",
            .retry_count = 1,
            .messages = &.{},
            .tool_choice = .none,
            .provider_options = .{},
            .trace_ctx = .{},
            .content_capture_limit = 16 * 1024,
            .deadline = deadline,
            .delivery = &delivery,
            .attempt_evidence = &evidence,
            .events = .{ .context = &ctx, .emit_fn = DeadlineCallbacks.ignore },
            .admission = .{ .context = &ctx, .admit_fn = DeadlineCallbacks.admit },
            .cancel_flag = &cancelled,
        }, "{}", DeadlineCallbacks.unexpectedConsume);
        const elapsed_ms = started.durationTo(std.Io.Clock.Timestamp.now(io, .awake)).raw.toMilliseconds();
        try expectStreamTimeout(alloc, res);
        try std.testing.expectEqual(@as(usize, 1), server.received().len);
        try std.testing.expect(elapsed_ms < max_elapsed_ms);
    }
}
