//! Inside fixed-seed and `std.testing.fuzz` harness for background compaction
//! timing interleavings. Runs purely in memory against `orchestrator.processAgentPrompt`,
//! `SessionRuntime`, and `support.FakeGateway` with `std.Io.Event` gates, zero sleeps
//! (`RULES V6`), zero network, and zero disk.
//!
//! Invariants checked after every opcode:
//! - S6: at most 1 concurrent background compaction call in flight per session.
//! - S2: zero history or compaction commit mutation while a turn is not splicing.
//! - S3: no stale compaction block sent after a model switch or `clearHistory`,
//!   and no stale uncommitted background summary committed after either.
//! - C1: all post-snapshot user turns stay present in order without loss or duplication.
//! - RULES H1: after `error.SessionPersistenceUncertain`, the session stops cleanly
//!   and never silently commits more turns.
//! - Zero memory leaks under `std.testing.allocator` (including close mid-job).

const std = @import("std");
const build_options = @import("build_options");
const agent_stream_provider = @import("../../stream_provider.zig");
const builtin_tools = @import("../../../../builtins/tools.zig");
const history_range = @import("../../../shared/history_range.zig");
const io_mod = @import("../../../shared/io.zig");
const lifecycle_hooks = @import("../../../hooks/hooks.zig");
const model_capabilities = @import("../../../config/model_capabilities.zig");
const runtime_orchestrator = @import("../orchestrator.zig");
const runtime_tool_contracts = @import("../tool_contracts.zig");
const session_runtime = @import("../../../session/session.zig");
const support = @import("support.zig");
const testing_event = @import("../../../shared/testing_event.zig");
const token_estimate = @import("../../../shared/token_estimate.zig");
const types = @import("../../../shared/types.zig");

const Allocator = std.mem.Allocator;
const FakeCompletion = support.FakeCompletion;
const HistoryTurn = types.HistoryTurn;
const ModelCapabilityOverride = support.ModelCapabilityOverride;
const ToolCall = types.ToolCall;

const fixed_seed: u64 = 0xB6_C0_49_AC_71_04;
const fixed_seed_runs: usize = 20;
const max_opcodes_per_run: usize = 60;
const max_turns_per_run: usize = 8;

/// Maximum opcode bytes read from a single `std.testing.fuzz` input.
const max_fuzz_input_bytes: usize = 60;

/// Small synthetic context window shared by all test models:
/// usable input = 16_000 - 4_000 = 12_000 tokens;
/// soft threshold (~72%) = 8_640 tokens; hard limit (80%) = 9_600 tokens.
const test_context_window: u32 = 16_000;
const test_max_output_tokens: u32 = 4_000;
const usable_input_tokens: usize = test_context_window - test_max_output_tokens;
const soft_target_tokens: usize = usable_input_tokens * 72 / 100;
const hard_target_tokens: usize = usable_input_tokens * 85 / 100;
const framing_overhead_tokens: usize = 650;
const max_filler_bytes: usize = 44_000;

const filler_buf: [max_filler_bytes]u8 = @splat('a');

const models = [_][]const u8{
    "private/bg-fuzz-alpha",
    "openai/gpt-6.1-sol",
    "anthropic/claude-opus-4.6",
    "private/bg-fuzz-beta",
};

const max_main_slots: usize = 64;
const max_compaction_slots: usize = 128;
const max_bg_gates: usize = 64;
const max_compaction_tags: usize = 128;
const max_expected_turns: usize = 64;

const user_turn_prefix = "USER_TURN_";

const Opcode = enum(u8) {
    small_turn = 0,
    soft_turn = 1,
    hard_turn = 2,
    release_bg_ready = 3,
    fail_bg_503 = 4,
    fail_bg_401 = 5,
    fail_bg_400 = 6,
    fail_commit_no_space = 7,
    fail_commit_uncertain = 8,
    switch_model_or_config = 9,
    clear_history = 10,
    take_newest_turn = 11,
    close_reinit = 12,
};

const opcode_count: usize = std.enums.values(Opcode).len;

const BgOutcome = enum(u8) {
    ready = 0,
    http_503 = 1,
    http_401 = 2,
    http_400 = 3,
    cancelled = 4,
};

const TurnKind = enum { small, soft, hard };

const BgGate = struct {
    entered: std.Io.Event = .unset,
    release: std.Io.Event = .unset,
    exited: std.Io.Event = .unset,
    outcome: std.atomic.Value(u8) = .init(@backingInt(BgOutcome.ready)),
    has_explicit_outcome: std.atomic.Value(bool) = .init(false),
};

const CompactionTag = struct {
    writer_model: []const u8 = "",
    clear_epoch: u64 = 0,
    model_epoch: u64 = 0,
    snapshot_seq: u32 = 0,
    is_bg: bool = false,
    committed: bool = false,
    committed_before_model_switch: bool = false,
    block_id_buf: [24]u8 = undefined,
    block_id_len: usize = 0,
    block_secret_buf: [24]u8 = undefined,
    block_secret_len: usize = 0,
    summary_marker_buf: [24]u8 = undefined,
    summary_marker_len: usize = 0,
    content_buf: [64]u8 = undefined,
    content_len: usize = 0,
    provider_json_buf: [192]u8 = undefined,
    provider_json_len: usize = 0,

    fn blockId(self: *const CompactionTag) []const u8 {
        return self.block_id_buf[0..self.block_id_len];
    }

    fn blockSecret(self: *const CompactionTag) []const u8 {
        return self.block_secret_buf[0..self.block_secret_len];
    }

    fn summaryMarker(self: *const CompactionTag) []const u8 {
        return self.summary_marker_buf[0..self.summary_marker_len];
    }

    fn content(self: *const CompactionTag) []const u8 {
        return self.content_buf[0..self.content_len];
    }

    fn providerJson(self: *const CompactionTag) ?[]const u8 {
        if (self.provider_json_len == 0) return null;
        return self.provider_json_buf[0..self.provider_json_len];
    }
};

const MainSlotStorage = struct {
    call_id_buf: [24]u8 = undefined,
    calls: [1]ToolCall = undefined,
};

const RunStats = struct {
    bg_launches: usize = 0,
    sync_compactions: usize = 0,
    soft_turn_sync_compactions: usize = 0,
    turns_run: usize = 0,
    soft_turns: usize = 0,
    hard_turns: usize = 0,
    no_space_triggered: usize = 0,
    uncertain_triggered: usize = 0,
};

const Host = struct {
    alloc: Allocator,
    driver_thread_id: std.Thread.Id,
    fake: support.FakeAgentRuntimeDeps,
    gateway: support.FakeGateway,
    base_provider: agent_stream_provider.Provider,
    session: session_runtime.SessionRuntime,
    fixture: support.PromptFixture = .{},
    overrides: [models.len]ModelCapabilityOverride = undefined,

    /// Leaf lock for state snapshots, tags, and history mutations.
    state_mutex: std.Io.Mutex = .init,
    /// Leaf lock for pairing slot writes with `FakeGateway.stream`.
    dispatch_mutex: std.Io.Mutex = .init,
    /// Leaf lock for active gate index tracking.
    gate_mutex: std.Io.Mutex = .init,

    main_slots: [max_main_slots]FakeCompletion = @splat(.{}),
    main_storage: [max_main_slots]MainSlotStorage = undefined,
    compaction_slots: [max_compaction_slots]FakeCompletion = @splat(.{}),
    gates: [max_bg_gates]BgGate = @splat(.{}),
    tags: [max_compaction_tags]CompactionTag = undefined,
    tag_count: usize = 0,
    next_compaction_seq: u32 = 0,
    next_turn_seq: u32 = 0,

    // Per-turn plan consumed by `stream` on the driver thread.
    plan_needs_tool: bool = false,
    plan_filler_bytes: usize = 0,
    plan_step: usize = 0,

    // Configuration / epochs.
    model_index: usize = 0,
    config_variant: u8 = 0,
    clear_epoch: u64 = 0,
    model_epoch: u64 = 0,

    // Gate state.
    next_bg_gate: usize = 0,
    active_bg_gate: ?usize = null,
    hold_enabled: std.atomic.Value(bool) = .init(true),
    closing: std.atomic.Value(bool) = .init(false),
    driver_blocked_in_call: std.atomic.Value(bool) = .init(false),
    default_bg_outcome: std.atomic.Value(u8) = .init(@backingInt(BgOutcome.ready)),

    // Atomic counters & concurrency tracking (S6, S2).
    in_turn_splice_window: std.atomic.Value(bool) = .init(false),
    bg_in_flight: std.atomic.Value(usize) = .init(0),
    max_bg_in_flight: std.atomic.Value(usize) = .init(0),
    bg_launches: std.atomic.Value(usize) = .init(0),
    sync_compactions: std.atomic.Value(usize) = .init(0),
    compaction_hook_calls: std.atomic.Value(usize) = .init(0),
    illegal_mutation_count: std.atomic.Value(usize) = .init(0),
    commit_count: std.atomic.Value(usize) = .init(0),
    history_mutation_count: std.atomic.Value(usize) = .init(0),
    stale_block_violations: std.atomic.Value(usize) = .init(0),
    stale_commit_violations: std.atomic.Value(usize) = .init(0),
    post_snapshot_loss_violations: std.atomic.Value(usize) = .init(0),

    // Fault injection & persistence certainty (RULES H1).
    pending_commit_error: ?anyerror = null,
    persistence_uncertain: std.atomic.Value(bool) = .init(false),
    no_space_triggered_in_turn: bool = false,
    committed_history_turns: usize = 0,
    committed_compactions: usize = 0,
    committed_turns_at_uncertain: usize = 0,
    committed_compactions_at_uncertain: usize = 0,
    history_digest_at_uncertain: u64 = 0,
    rejected_writes_after_uncertain: usize = 0,
    uncertain_triggered_count: usize = 0,

    // Ground-truth user turn sequence for C1 (within the current clear_epoch).
    expected_turns: [max_expected_turns]u32 = undefined,
    expected_len: usize = 0,
    last_sync_compaction_snapshot_seq: u32 = 0,
    last_bg_compaction_snapshot_seq: u32 = 0,
    sync_compaction_since_bg: bool = true,
    compaction_committed_in_turn: bool = false,

    // Diagnostics for failure output.
    last_violation_buf: [256]u8 = undefined,
    last_violation_len: usize = 0,

    fn initInPlace(self: *Host, alloc: Allocator) void {
        self.* = .{
            .alloc = alloc,
            .driver_thread_id = std.Thread.getCurrentId(),
            .fake = support.FakeAgentRuntimeDeps.init(alloc),
            .gateway = support.FakeGateway.init(alloc, &.{}),
            .base_provider = undefined,
            .session = session_runtime.SessionRuntime.init(max_expected_turns),
        };
        for (models, 0..) |model, i| {
            self.overrides[i] = .{
                .model = model,
                .capabilities = model_capabilities.resolveCapabilities(model, .{
                    .context_window = test_context_window,
                    .max_output_tokens = test_max_output_tokens,
                }),
            };
        }
        self.fake.available_capability_overrides = &self.overrides;
        self.fake.default_model_capabilities = .{
            .context_window = test_context_window,
            .max_output_tokens = test_max_output_tokens,
        };
        self.fake.tool_execution_override = .{
            .context = self,
            .execute_fn = executeTool,
        };
        self.gateway.completions = &self.main_slots;
        self.gateway.compaction_completions = &self.compaction_slots;
        self.gateway.repeat_last_compaction_completion = true;
        self.gateway.allow_compaction_reply_tail = true;
        self.gateway.on_compaction_request = onCompactionRequest;
        self.gateway.on_compaction_ctx = self;
        self.base_provider = self.gateway.provider();
    }

    fn deinit(self: *Host) void {
        // Stop and join any in-flight background compaction inside `session`
        // before freeing `gateway`, `fake`, or `self`.
        self.closing.store(true, .seq_cst);
        self.hold_enabled.store(false, .seq_cst);
        self.releaseAllGates(.cancelled);
        self.driver_blocked_in_call.store(true, .seq_cst);
        self.session.deinit(self.alloc);
        self.driver_blocked_in_call.store(false, .seq_cst);
        self.gateway.deinit();
        self.fake.deinit();
    }

    fn fromFake(raw: *anyopaque) *Host {
        const fake: *support.FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        return @alignCast(@fieldParentPtr("fake", fake));
    }

    fn noteViolationLocked(self: *Host, comptime fmt: []const u8, args: anytype) void {
        if (self.last_violation_len != 0) return;
        const written = std.fmt.bufPrint(&self.last_violation_buf, fmt, args) catch
            self.last_violation_buf[0..self.last_violation_buf.len];
        self.last_violation_len = written.len;
    }

    fn currentModel(self: *const Host) []const u8 {
        return models[self.model_index % models.len];
    }

    fn onCompactionRequest(
        ctx: *anyopaque,
        _: usize,
        _: []const u8,
        _: ?*const std.atomic.Value(bool),
    ) void {
        const self: *Host = @ptrCast(@alignCast(ctx));
        _ = self.compaction_hook_calls.fetchAdd(1, .monotonic);
    }

    fn executeTool(_: *anyopaque, _: runtime_tool_contracts.ToolExecutionRequest) anyerror!runtime_tool_contracts.ToolExecutionResult {
        return .{ .model_output = "ok" };
    }

    fn acquireBgGate(self: *Host) ?usize {
        const io = io_mod.getIo();
        self.gate_mutex.lockUncancelable(io);
        defer self.gate_mutex.unlock(io);
        if (self.next_bg_gate >= max_bg_gates) return null;
        const idx = self.next_bg_gate;
        self.next_bg_gate += 1;
        self.active_bg_gate = idx;
        return idx;
    }

    fn finishBgGate(self: *Host, idx: usize) void {
        const io = io_mod.getIo();
        self.gate_mutex.lockUncancelable(io);
        if (self.active_bg_gate == idx) self.active_bg_gate = null;
        self.gate_mutex.unlock(io);
        self.gates[idx].exited.set(io);
    }

    fn releaseHeldBg(self: *Host, outcome: BgOutcome) void {
        const io = io_mod.getIo();
        self.default_bg_outcome.store(@backingInt(outcome), .release);
        self.gate_mutex.lockUncancelable(io);
        const maybe_idx = self.active_bg_gate;
        self.gate_mutex.unlock(io);
        const idx = maybe_idx orelse return;
        const gate = &self.gates[idx];
        gate.outcome.store(@backingInt(outcome), .release);
        gate.has_explicit_outcome.store(true, .release);
        gate.release.set(io);
        _ = testing_event.setInTime(&gate.exited);
    }

    fn releaseAllGates(self: *Host, outcome: BgOutcome) void {
        const io = io_mod.getIo();
        self.gate_mutex.lockUncancelable(io);
        const count = self.next_bg_gate;
        self.gate_mutex.unlock(io);
        for (0..count) |idx| {
            const gate = &self.gates[idx];
            if (!gate.has_explicit_outcome.load(.acquire)) {
                gate.outcome.store(@backingInt(outcome), .release);
            }
            gate.release.set(io);
        }
    }

    /// Parks a background compaction request on its `std.Io.Event` gate until
    /// released by the driver, cancelled, or auto-released if the driver thread
    /// is synchronously blocked waiting for it (e.g. hard-limit join or close).
    fn waitBgGate(self: *Host, idx: usize, cancel_flag: *const std.atomic.Value(bool)) BgOutcome {
        const io = io_mod.getIo();
        const gate = &self.gates[idx];
        gate.entered.set(io);
        var blocked_ticks: usize = 0;
        var total_ticks: usize = 0;
        while (total_ticks < 200) : (total_ticks += 1) {
            if (cancel_flag.load(.acquire)) return .cancelled;
            if (gate.release.isSet()) {
                return @fromBackingInt(@intCast(gate.outcome.load(.acquire)));
            }
            if (!self.hold_enabled.load(.acquire)) {
                return if (self.closing.load(.acquire))
                    .cancelled
                else
                    @fromBackingInt(@intCast(self.default_bg_outcome.load(.acquire)));
            }
            gate.release.waitTimeout(io, .{ .duration = .{
                .clock = .awake,
                .raw = .fromMilliseconds(5),
            } }) catch |err| switch (err) {
                error.Canceled => return .cancelled,
                error.Timeout => {
                    if (cancel_flag.load(.acquire)) return .cancelled;
                    if (self.driver_blocked_in_call.load(.acquire)) {
                        blocked_ticks += 1;
                        if (blocked_ticks >= 4) {
                            return @fromBackingInt(@intCast(self.default_bg_outcome.load(.acquire)));
                        }
                    } else {
                        blocked_ticks = 0;
                    }
                    continue;
                },
            };
            return @fromBackingInt(@intCast(gate.outcome.load(.acquire)));
        }
        return if (cancel_flag.load(.acquire) or self.closing.load(.acquire))
            .cancelled
        else
            @fromBackingInt(@intCast(self.default_bg_outcome.load(.acquire)));
    }

    fn checkPayloadForStaleTagsLocked(
        self: *Host,
        payload: []const u8,
        request_model: []const u8,
        cur_clear_epoch: u64,
        cur_model_epoch: u64,
    ) void {
        if (payload.len == 0) return;
        for (self.tags[0..self.tag_count]) |*tag| {
            const block_id = tag.blockId();
            const block_secret = tag.blockSecret();
            const summary_marker = tag.summaryMarker();

            // After clearHistory/reinit, neither provider blocks nor summary
            // markers from an older clear epoch may be sent.
            if (tag.clear_epoch != cur_clear_epoch) {
                if ((block_id.len > 0 and std.mem.find(u8, payload, block_id) != null) or
                    (block_secret.len > 0 and std.mem.find(u8, payload, block_secret) != null) or
                    (summary_marker.len > 0 and std.mem.find(u8, payload, summary_marker) != null))
                {
                    _ = self.stale_block_violations.fetchAdd(1, .seq_cst);
                    self.noteViolationLocked(
                        "S3: stale tag from clear_epoch={d} sent at clear_epoch={d} model={s}",
                        .{ tag.clear_epoch, cur_clear_epoch, request_model },
                    );
                }
                continue;
            }

            // An uncommitted background compaction started before a model switch
            // must never be sent after the switch.
            if (tag.is_bg and !tag.committed_before_model_switch and tag.model_epoch != cur_model_epoch) {
                if ((block_id.len > 0 and std.mem.find(u8, payload, block_id) != null) or
                    (block_secret.len > 0 and std.mem.find(u8, payload, block_secret) != null) or
                    (summary_marker.len > 0 and std.mem.find(u8, payload, summary_marker) != null))
                {
                    _ = self.stale_block_violations.fetchAdd(1, .seq_cst);
                    self.noteViolationLocked(
                        "S3: uncommitted bg compaction from model_epoch={d} sent at model_epoch={d}",
                        .{ tag.model_epoch, cur_model_epoch },
                    );
                }
                continue;
            }

            // A provider-specific compaction block may only go back to the
            // exact model that produced it.
            if (!std.mem.eql(u8, tag.writer_model, request_model)) {
                if ((block_id.len > 0 and std.mem.find(u8, payload, block_id) != null) or
                    (block_secret.len > 0 and std.mem.find(u8, payload, block_secret) != null))
                {
                    _ = self.stale_block_violations.fetchAdd(1, .seq_cst);
                    self.noteViolationLocked(
                        "S3: provider block from {s} sent to {s}",
                        .{ tag.writer_model, request_model },
                    );
                }
            }
        }
    }

    fn makeCompactionCompletionLocked(
        self: *Host,
        request: agent_stream_provider.ModelRequest,
        outcome: BgOutcome,
        is_bg: bool,
        start_clear_epoch: u64,
        start_model_epoch: u64,
        snapshot_seq: u32,
    ) FakeCompletion {
        return switch (outcome) {
            .http_503 => .{ .status = .service_unavailable, .err_body = "{\"error\":\"transient 503\"}" },
            .http_401 => .{ .status = .unauthorized, .err_body = "{\"error\":\"permanent 401\"}" },
            .http_400 => .{ .status = .bad_request, .err_body = "{\"error\":\"permanent 400\"}" },
            .cancelled => .{ .pre_admission_error = error.Cancelled },
            .ready => blk: {
                if (self.tag_count >= max_compaction_tags) {
                    break :blk .{ .content = "Turn 1\nIn between: Compacted." };
                }
                const seq = self.next_compaction_seq;
                self.next_compaction_seq += 1;
                const tag = &self.tags[self.tag_count];
                self.tag_count += 1;
                tag.* = .{
                    .writer_model = internModel(request.model),
                    .clear_epoch = start_clear_epoch,
                    .model_epoch = start_model_epoch,
                    .snapshot_seq = snapshot_seq,
                    .is_bg = is_bg,
                };
                if (request.provider_options.compaction) |kind| switch (kind) {
                    .openai => {
                        const id = std.fmt.bufPrint(&tag.block_id_buf, "BGCMP_ID_{d:0>4}", .{seq}) catch unreachable;
                        const secret = std.fmt.bufPrint(&tag.block_secret_buf, "BGCMP_ENC_{d:0>4}", .{seq}) catch unreachable;
                        const content = std.fmt.bufPrint(&tag.content_buf, "Compacted.", .{}) catch unreachable;
                        const json = std.fmt.bufPrint(
                            &tag.provider_json_buf,
                            "[{{\"type\":\"custom\",\"kind\":\"openai.compaction\",\"providerOptions\":{{\"openai\":{{\"itemId\":\"{s}\",\"encryptedContent\":\"{s}\"}}}}}}]",
                            .{ id, secret },
                        ) catch unreachable;
                        @memcpy(tag.summary_marker_buf[0..id.len], id);
                        tag.block_id_len = id.len;
                        tag.block_secret_len = secret.len;
                        tag.summary_marker_len = id.len;
                        tag.content_len = content.len;
                        tag.provider_json_len = json.len;
                        break :blk .{
                            .content = tag.content(),
                            .provider_state_json = tag.providerJson(),
                        };
                    },
                    .anthropic => {
                        const sig = std.fmt.bufPrint(&tag.block_id_buf, "BGCMP_SIG_{d:0>4}", .{seq}) catch unreachable;
                        const marker = std.fmt.bufPrint(&tag.summary_marker_buf, "BGCMP_ANT_{d:0>4}", .{seq}) catch unreachable;
                        const content = std.fmt.bufPrint(&tag.content_buf, "{s}", .{marker}) catch unreachable;
                        const json = std.fmt.bufPrint(
                            &tag.provider_json_buf,
                            "[{{\"type\":\"text\",\"offset\":0,\"length\":{d},\"providerOptions\":{{\"anthropic\":{{\"type\":\"compaction\",\"signature\":\"{s}\"}}}}}}]",
                            .{ content.len, sig },
                        ) catch unreachable;
                        tag.block_id_len = sig.len;
                        tag.summary_marker_len = marker.len;
                        tag.content_len = content.len;
                        tag.provider_json_len = json.len;
                        break :blk .{
                            .content = tag.content(),
                            .provider_state_json = tag.providerJson(),
                        };
                    },
                };
                const marker = std.fmt.bufPrint(&tag.summary_marker_buf, "BGCMP_SUM_{d:0>4}", .{seq}) catch unreachable;
                const content = std.fmt.bufPrint(&tag.content_buf, "Turn 1\nIn between: {s}.", .{marker}) catch unreachable;
                tag.summary_marker_len = marker.len;
                tag.content_len = content.len;
                break :blk .{ .content = tag.content() };
            },
        };
    }

    fn stream(raw: ?*anyopaque, alloc: Allocator, request: agent_stream_provider.ModelRequest) !agent_stream_provider.Result {
        const self: *Host = @ptrCast(@alignCast(raw.?));
        const io = io_mod.getIo();
        const is_compaction = request.purpose == .compaction;
        const is_driver_thread = std.Thread.getCurrentId() == self.driver_thread_id;
        const is_bg = is_compaction and !is_driver_thread;

        const built = if (request.prepared_request_body == null)
            try self.base_provider.buildRequest(alloc, request.data())
        else
            null;
        defer if (built) |bytes| alloc.free(bytes);
        const payload = request.prepared_request_body orelse built orelse "";

        var start_clear_epoch: u64 = 0;
        var start_model_epoch: u64 = 0;
        var snapshot_seq: u32 = 0;
        var needs_tool = false;
        var filler_bytes: usize = 0;
        {
            self.state_mutex.lockUncancelable(io);
            defer self.state_mutex.unlock(io);
            start_clear_epoch = self.clear_epoch;
            start_model_epoch = self.model_epoch;
            snapshot_seq = if (self.expected_len > 0) self.expected_turns[self.expected_len - 1] else 0;
            self.checkPayloadForStaleTagsLocked(payload, request.model, start_clear_epoch, start_model_epoch);
            if (!is_compaction) {
                if (self.plan_step == 0 and self.plan_needs_tool and self.plan_filler_bytes > 0) {
                    needs_tool = true;
                    filler_bytes = self.plan_filler_bytes;
                }
                self.plan_step += 1;
            } else if (!is_bg) {
                self.last_sync_compaction_snapshot_seq = snapshot_seq;
                self.sync_compaction_since_bg = true;
            } else {
                self.last_bg_compaction_snapshot_seq = snapshot_seq;
                self.sync_compaction_since_bg = false;
            }
        }

        var outcome: BgOutcome = .ready;
        if (is_bg) {
            _ = self.bg_launches.fetchAdd(1, .seq_cst);
            const cur_bg = self.bg_in_flight.fetchAdd(1, .seq_cst) + 1;
            updateAtomicMax(&self.max_bg_in_flight, cur_bg);
            defer _ = self.bg_in_flight.fetchSub(1, .seq_cst);
            if (cur_bg == 1) {
                if (self.acquireBgGate()) |gate_idx| {
                    defer self.finishBgGate(gate_idx);
                    outcome = self.waitBgGate(gate_idx, request.cancel_flag);
                } else {
                    outcome = @fromBackingInt(@intCast(self.default_bg_outcome.load(.acquire)));
                }
            } else {
                // S6 violation already recorded in `max_bg_in_flight`; return
                // without parking so the harness fails promptly.
                outcome = .cancelled;
            }
        } else if (is_compaction) {
            _ = self.sync_compactions.fetchAdd(1, .seq_cst);
        }

        if (is_bg and outcome == .cancelled) return error.Cancelled;

        const est_tokens: u64 = @max(@as(u64, 16), token_estimate.textTokens(payload));

        var completion: FakeCompletion = undefined;
        if (is_compaction) {
            self.state_mutex.lockUncancelable(io);
            defer self.state_mutex.unlock(io);
            completion = self.makeCompactionCompletionLocked(
                request,
                outcome,
                is_bg,
                start_clear_epoch,
                start_model_epoch,
                snapshot_seq,
            );
        } else {
            completion = .{
                .content = "Done.",
                .usage = .{ .input_tokens = est_tokens, .output_tokens = 32 },
            };
        }

        var forwarded = request;
        if (payload.len > 0) forwarded.prepared_request_body = payload;

        self.dispatch_mutex.lockUncancelable(io);
        defer self.dispatch_mutex.unlock(io);
        if (is_compaction) {
            const slot = @min(self.gateway.compaction_index, max_compaction_slots - 1);
            self.compaction_slots[slot] = completion;
        } else {
            if (self.gateway.index >= max_main_slots) return error.TestUnexpectedGatewayRequest;
            const slot = self.gateway.index;
            if (needs_tool) {
                const storage = &self.main_storage[slot];
                const id = std.fmt.bufPrint(&storage.call_id_buf, "bg_call_{d:0>4}", .{slot}) catch unreachable;
                storage.calls[0] = support.toolCall(id, "read_file", "{\"path\":\"note.txt\"}");
                completion = .{
                    .content = filler_buf[0..filler_bytes],
                    .tool_calls = &storage.calls,
                    .usage = .{ .input_tokens = est_tokens, .output_tokens = 64 },
                };
            }
            self.main_slots[slot] = completion;
        }
        return self.base_provider.stream_fn(self.base_provider.context, alloc, forwarded);
    }

    fn commitContextCompaction(
        raw: *anyopaque,
        summary: types.CompactedSummaryHistoryTurn,
        _: ?types.AssistantHistoryTurn,
        retained_from: ?types.ContextHistoryCut,
    ) !void {
        const self = fromFake(raw);
        const io = io_mod.getIo();
        _ = self.commit_count.fetchAdd(1, .seq_cst);
        if (!self.in_turn_splice_window.load(.seq_cst)) {
            _ = self.illegal_mutation_count.fetchAdd(1, .seq_cst);
            self.state_mutex.lockUncancelable(io);
            defer self.state_mutex.unlock(io);
            self.noteViolationLocked("S2: commitContextCompaction called outside turn splice window", .{});
            return error.ContextCompactionUnavailable;
        }
        self.state_mutex.lockUncancelable(io);
        defer self.state_mutex.unlock(io);

        if (self.persistence_uncertain.load(.acquire)) {
            self.rejected_writes_after_uncertain += 1;
            return error.SessionPersistenceUncertain;
        }
        if (self.pending_commit_error) |err| {
            self.pending_commit_error = null;
            if (err == error.SessionPersistenceUncertain) {
                self.latchPersistenceUncertainLocked();
            } else if (err == error.NoSpaceLeft) {
                self.no_space_triggered_in_turn = true;
            }
            return err;
        }

        // Check S3 against compaction tags embedded in the committed summary,
        // and mark newly committed matching tags.
        var matched_new_bg_snapshot: ?u32 = null;
        var matched_new_sync = false;
        for (self.tags[0..self.tag_count]) |*tag| {
            const marker = tag.summaryMarker();
            const block_id = tag.blockId();
            const block_secret = tag.blockSecret();
            const matches = (marker.len > 0 and std.mem.find(u8, summary.summary, marker) != null) or
                (block_id.len > 0 and std.mem.find(u8, summary.summary, block_id) != null) or
                (block_secret.len > 0 and std.mem.find(u8, summary.summary, block_secret) != null);
            if (!matches) continue;
            if (tag.clear_epoch != self.clear_epoch or (tag.is_bg and !tag.committed_before_model_switch and tag.model_epoch != self.model_epoch)) {
                _ = self.stale_commit_violations.fetchAdd(1, .seq_cst);
                self.noteViolationLocked(
                    "S3: stale compaction committed clear={d}/{d} model={d}/{d} bg={}",
                    .{ tag.clear_epoch, self.clear_epoch, tag.model_epoch, self.model_epoch, tag.is_bg },
                );
            }
            if (!tag.committed) {
                tag.committed = true;
                if (tag.model_epoch == self.model_epoch and tag.clear_epoch == self.clear_epoch) {
                    tag.committed_before_model_switch = true;
                }
                if (tag.is_bg) {
                    matched_new_bg_snapshot = tag.snapshot_seq;
                } else {
                    matched_new_sync = true;
                }
            }
        }

        const raw_count = history_range.rawHistoryTurnCount(self.session.agent.history.items);
        const cut = retained_from orelse types.ContextHistoryCut{ .turns = raw_count };
        if (cut.turns > raw_count) {
            _ = self.post_snapshot_loss_violations.fetchAdd(1, .seq_cst);
            self.noteViolationLocked("C1: cut.turns={d} exceeds raw_count={d}", .{ cut.turns, raw_count });
            return error.ContextCompactionUnavailable;
        }

        const prepared = try session_runtime.prepareCompactedHistory(
            self.alloc,
            self.session.agent.history.items,
            summary,
            cut,
        );
        errdefer types.freeHistoryTurnSlice(self.alloc, prepared);
        self.session.commitCompactedHistory(self.alloc, prepared);
        self.committed_compactions += 1;
        self.compaction_committed_in_turn = true;
        _ = self.history_mutation_count.fetchAdd(1, .seq_cst);

        // C1: if a background compaction (not superseded by a newly committed
        // sync compaction) committed, every committed user turn strictly newer
        // than its snapshot must still be present in `session.agent.history`.
        if (!matched_new_sync) {
            if (matched_new_bg_snapshot) |snap| {
                self.verifyPostSnapshotPreservedLocked(snap);
            } else if (!self.sync_compaction_since_bg) {
                self.verifyPostSnapshotPreservedLocked(self.last_bg_compaction_snapshot_seq);
            }
        }
    }

    fn propagateHistoryTurn(raw: *anyopaque, turn: HistoryTurn) !void {
        const self = fromFake(raw);
        const io = io_mod.getIo();
        if (!self.in_turn_splice_window.load(.seq_cst)) {
            _ = self.illegal_mutation_count.fetchAdd(1, .seq_cst);
            self.state_mutex.lockUncancelable(io);
            defer self.state_mutex.unlock(io);
            self.noteViolationLocked("S2: propagateHistoryTurn called outside turn splice window", .{});
            return error.SessionCommitFailed;
        }
        self.state_mutex.lockUncancelable(io);
        defer self.state_mutex.unlock(io);

        if (self.persistence_uncertain.load(.acquire)) {
            self.rejected_writes_after_uncertain += 1;
            return error.SessionPersistenceUncertain;
        }
        try self.session.appendHistoryEntry(self.alloc, turn);
        self.committed_history_turns += 1;
        _ = self.history_mutation_count.fetchAdd(1, .seq_cst);
        if (extractUserTurnSeq(turn)) |seq| {
            if (self.expected_len < max_expected_turns) {
                self.expected_turns[self.expected_len] = seq;
                self.expected_len += 1;
            }
        }
    }

    fn latchPersistenceUncertainLocked(self: *Host) void {
        if (self.persistence_uncertain.load(.acquire)) return;
        self.persistence_uncertain.store(true, .release);
        self.fake.history_propagation_error = error.SessionPersistenceUncertain;
        self.committed_turns_at_uncertain = self.committed_history_turns;
        self.committed_compactions_at_uncertain = self.committed_compactions;
        self.history_digest_at_uncertain = historyDigest(self.session.agent.history.items);
        self.uncertain_triggered_count += 1;
    }

    fn verifyPostSnapshotPreservedLocked(self: *Host, snapshot_seq: u32) void {
        var actual: [max_expected_turns]u32 = undefined;
        const actual_len = collectRawUserSeqs(self.session.agent.history.items, &actual);
        for (self.expected_turns[0..self.expected_len]) |seq| {
            if (seq <= snapshot_seq) continue;
            var found = false;
            for (actual[0..actual_len]) |seen| {
                if (seen == seq) {
                    found = true;
                    break;
                }
            }
            if (!found) {
                _ = self.post_snapshot_loss_violations.fetchAdd(1, .seq_cst);
                self.noteViolationLocked(
                    "C1: post-snapshot user turn {d} (snap={d}) missing after compaction",
                    .{ seq, snapshot_seq },
                );
                return;
            }
        }
    }

    fn checkInvariants(self: *Host, prev_expected_raw_len: usize, allow_shrink: bool) !void {
        const io = io_mod.getIo();
        if (self.max_bg_in_flight.load(.seq_cst) > 1) {
            std.debug.print("bg_compaction_fuzz: S6 violation max_bg_in_flight={d}\n", .{self.max_bg_in_flight.load(.seq_cst)});
            return error.ConcurrentBackgroundCompaction;
        }
        if (self.illegal_mutation_count.load(.seq_cst) != 0) {
            self.printLastViolation("S2");
            return error.MutationOutsideSpliceWindow;
        }
        if (self.stale_block_violations.load(.seq_cst) != 0 or self.stale_commit_violations.load(.seq_cst) != 0) {
            self.printLastViolation("S3");
            return error.StaleCompactionBlock;
        }
        if (self.post_snapshot_loss_violations.load(.seq_cst) != 0) {
            self.printLastViolation("C1");
            return error.PostSnapshotTurnLost;
        }

        self.state_mutex.lockUncancelable(io);
        defer self.state_mutex.unlock(io);

        if (self.persistence_uncertain.load(.acquire)) {
            if (self.committed_history_turns != self.committed_turns_at_uncertain or
                self.committed_compactions != self.committed_compactions_at_uncertain or
                historyDigest(self.session.agent.history.items) != self.history_digest_at_uncertain)
            {
                std.debug.print("bg_compaction_fuzz: RULES H1 violation: history mutated after SessionPersistenceUncertain\n", .{});
                return error.CommitAfterPersistenceUncertain;
            }
        }

        // At most one compacted_summary, and only at index 0.
        for (self.session.agent.history.items, 0..) |turn, i| {
            if (turn == .compacted_summary and i != 0) {
                std.debug.print("bg_compaction_fuzz: C1 violation: compacted_summary at index {d}\n", .{i});
                return error.MisplacedCompactionSummary;
            }
        }

        // Raw user turns must be strictly increasing, duplicate-free, and an
        // exact contiguous suffix of `expected_turns`.
        var actual: [max_expected_turns]u32 = undefined;
        const actual_len = collectRawUserSeqs(self.session.agent.history.items, &actual);
        if (!allow_shrink and actual_len < prev_expected_raw_len) {
            std.debug.print("bg_compaction_fuzz: C1 violation: raw turns shrank {d} -> {d} without compaction\n", .{ prev_expected_raw_len, actual_len });
            return error.UnexpectedHistoryShrink;
        }
        if (actual_len > self.expected_len) {
            std.debug.print("bg_compaction_fuzz: C1 violation: actual_len={d} > expected_len={d}\n", .{ actual_len, self.expected_len });
            return error.UnexpectedExtraTurn;
        }
        const suffix_start = self.expected_len - actual_len;
        for (actual[0..actual_len], 0..) |seq, i| {
            if (i > 0 and seq <= actual[i - 1]) {
                std.debug.print("bg_compaction_fuzz: C1 violation: duplicate/out-of-order turn {d} after {d}\n", .{ seq, actual[i - 1] });
                return error.DuplicateOrReorderedTurn;
            }
            const expected_seq = self.expected_turns[suffix_start + i];
            if (seq != expected_seq) {
                std.debug.print("bg_compaction_fuzz: C1 violation: expected turn {d}, got {d}\n", .{ expected_seq, seq });
                return error.TurnSequenceMismatch;
            }
        }
    }

    fn printLastViolation(self: *Host, tag: []const u8) void {
        const io = io_mod.getIo();
        self.state_mutex.lockUncancelable(io);
        defer self.state_mutex.unlock(io);
        if (self.last_violation_len > 0) {
            std.debug.print("bg_compaction_fuzz: {s}\n", .{self.last_violation_buf[0..self.last_violation_len]});
        } else {
            std.debug.print("bg_compaction_fuzz: {s} invariant violation\n", .{tag});
        }
    }

    fn estimateCurrentHistoryTokens(self: *Host) usize {
        const io = io_mod.getIo();
        self.state_mutex.lockUncancelable(io);
        defer self.state_mutex.unlock(io);
        var total: usize = 0;
        for (self.session.agent.history.items) |turn| switch (turn) {
            .compacted_summary => |entry| total += token_estimate.textTokens(entry.summary),
            .assistant => |entry| {
                total += token_estimate.textTokens(entry.user.text);
                total += token_estimate.textTokens(entry.assistant);
                for (entry.execution.tool_steps) |step| {
                    total += token_estimate.textTokens(step.assistant orelse "");
                }
            },
            .interrupted => |entry| {
                total += token_estimate.textTokens(entry.user.text);
                total += token_estimate.textTokens(entry.assistant orelse "");
                for (entry.execution.tool_steps) |step| {
                    total += token_estimate.textTokens(step.assistant orelse "");
                }
            },
        };
        return total;
    }

    fn runTurn(self: *Host, kind: TurnKind) !void {
        const io = io_mod.getIo();
        const was_uncertain = self.persistence_uncertain.load(.acquire);
        if (was_uncertain) {
            // Once uncertain, run at most one guarded check per session to
            // confirm the orchestrator rejects further writes cleanly.
            if (self.rejected_writes_after_uncertain > 0) return;
        }

        const seq = self.next_turn_seq;
        self.next_turn_seq += 1;
        var prompt_buf: [64]u8 = undefined;
        const prompt_text = std.fmt.bufPrint(&prompt_buf, "{s}{d:0>4} please respond briefly.", .{ user_turn_prefix, seq }) catch unreachable;

        const cur_tokens = self.estimateCurrentHistoryTokens();
        var filler_bytes: usize = 0;
        switch (kind) {
            .small => {},
            .soft => {
                const baseline = cur_tokens + framing_overhead_tokens;
                if (baseline < soft_target_tokens) {
                    const needed_tokens = soft_target_tokens - baseline;
                    filler_bytes = @min(max_filler_bytes, needed_tokens * 4);
                }
            },
            .hard => {
                const baseline = cur_tokens + framing_overhead_tokens;
                if (baseline < hard_target_tokens) {
                    const needed_tokens = hard_target_tokens - baseline;
                    filler_bytes = @min(max_filler_bytes, needed_tokens * 4);
                }
            },
        }

        {
            self.state_mutex.lockUncancelable(io);
            defer self.state_mutex.unlock(io);
            self.plan_needs_tool = filler_bytes > 0;
            self.plan_filler_bytes = filler_bytes;
            self.plan_step = 0;
            self.no_space_triggered_in_turn = false;
            self.compaction_committed_in_turn = false;
        }

        self.fixture.cancel_flag.store(false, .seq_cst);
        var config = self.fixture.config();
        config.system_prompt = if (self.config_variant % 2 == 0) "system" else "system alt";
        config.gateway_retry_count = 0;
        config.agent_step_limit = 6;
        config.tool_result_dir = null;
        config.session_child_capability = null;
        const advertised_names = [_][]const u8{"read_file"};
        const advertised_functions = [_]@TypeOf(builtin_tools.read_file.model_schema){builtin_tools.read_file.model_schema};
        config.advertised_tool_names = &advertised_names;
        config.advertised_functions = &advertised_functions;

        const history_snapshot = blk: {
            self.state_mutex.lockUncancelable(io);
            defer self.state_mutex.unlock(io);
            break :blk try self.session.snapshotHistory(self.alloc);
        };
        defer types.freeHistoryTurnSlice(self.alloc, history_snapshot);

        var job = self.fixture.job();
        job.prompt = @constCast(prompt_text);
        job.model = @constCast(self.currentModel());
        job.history = history_snapshot;
        job.agent_settings.auto_compact_percent = 80;

        var deps = self.fake.deps();
        deps.agent_stream_provider = self.base_provider;
        deps.agent_stream_provider.context = self;
        deps.agent_stream_provider.stream_fn = stream;
        deps.commit_context_compaction = .{ .commit = commitContextCompaction };
        deps.propagate_history_turn = propagateHistoryTurn;

        const lifecycle = support.testLifecycleContext(
            lifecycle_hooks.RuntimeView.empty(),
            self.alloc,
            config.workspace_root,
        );

        self.in_turn_splice_window.store(true, .seq_cst);
        self.driver_blocked_in_call.store(true, .seq_cst);
        const result = runtime_orchestrator.processAgentPrompt(
            &self.session.agent,
            &deps,
            null,
            lifecycle,
            config,
            job,
        );
        self.driver_blocked_in_call.store(false, .seq_cst);
        self.in_turn_splice_window.store(false, .seq_cst);

        const now_uncertain = self.persistence_uncertain.load(.acquire);
        if (result) |_| {
            if (was_uncertain or now_uncertain) {
                std.debug.print("bg_compaction_fuzz: RULES H1 violation: turn returned ok after SessionPersistenceUncertain\n", .{});
                return error.UncertainPersistenceSwallowed;
            }
        } else |err| {
            if (was_uncertain or now_uncertain) {
                if (err != error.SessionPersistenceUncertain) {
                    std.debug.print("bg_compaction_fuzz: RULES H1 violation: expected SessionPersistenceUncertain, got {s}\n", .{@errorName(err)});
                    return err;
                }
                return;
            }
            if (self.no_space_triggered_in_turn and err == error.NoSpaceLeft) return;
            if (err == error.ContextCapacityExceeded) return;
            std.debug.print("bg_compaction_fuzz: unexpected turn error: {s}\n", .{@errorName(err)});
            return err;
        }
    }

    fn closeAndReinitSession(self: *Host) !void {
        const io = io_mod.getIo();
        // Enter `deinit` while any in-flight bg compaction is still mid-job so
        // cancellation and join are exercised; `waitBgGate` wakes on cancel or
        // once `driver_blocked_in_call` confirms `deinit` is waiting.
        self.driver_blocked_in_call.store(true, .seq_cst);
        self.session.deinit(self.alloc);
        self.driver_blocked_in_call.store(false, .seq_cst);
        self.releaseAllGates(.cancelled);
        self.session = session_runtime.SessionRuntime.init(max_expected_turns);

        self.state_mutex.lockUncancelable(io);
        defer self.state_mutex.unlock(io);
        self.clear_epoch += 1;
        self.model_epoch += 1;
        self.expected_len = 0;
        self.pending_commit_error = null;
        self.persistence_uncertain.store(false, .release);
        self.fake.history_propagation_error = null;
        self.committed_history_turns = 0;
        self.committed_compactions = 0;
        self.rejected_writes_after_uncertain = 0;
        self.sync_compaction_since_bg = true;
    }

    fn rawHistoryLen(self: *Host) usize {
        const io = io_mod.getIo();
        self.state_mutex.lockUncancelable(io);
        defer self.state_mutex.unlock(io);
        return history_range.rawHistoryTurnCount(self.session.agent.history.items);
    }

    fn snapshotDigest(self: *Host) u64 {
        const io = io_mod.getIo();
        self.state_mutex.lockUncancelable(io);
        defer self.state_mutex.unlock(io);
        return historyDigest(self.session.agent.history.items);
    }
};

fn internModel(model: []const u8) []const u8 {
    for (models) |known| {
        if (std.mem.eql(u8, known, model)) return known;
    }
    return "other";
}

fn updateAtomicMax(target: *std.atomic.Value(usize), value: usize) void {
    var current = target.load(.monotonic);
    while (value > current) {
        current = target.cmpxchgWeak(current, value, .seq_cst, .monotonic) orelse return;
    }
}

fn extractUserTurnSeq(turn: HistoryTurn) ?u32 {
    const text = switch (turn) {
        .assistant => |entry| entry.user.text,
        .interrupted => |entry| entry.user.text,
        .compacted_summary => return null,
    };
    const pos = std.mem.find(u8, text, user_turn_prefix) orelse return null;
    const start = pos + user_turn_prefix.len;
    if (start + 4 > text.len) return null;
    return std.fmt.parseUnsigned(u32, text[start .. start + 4], 10) catch null;
}

fn collectRawUserSeqs(history: []const HistoryTurn, out: *[max_expected_turns]u32) usize {
    var count: usize = 0;
    for (history) |turn| {
        if (turn == .compacted_summary) continue;
        if (count >= out.len) break;
        out[count] = extractUserTurnSeq(turn) orelse std.math.maxInt(u32);
        count += 1;
    }
    return count;
}

fn historyDigest(history: []const HistoryTurn) u64 {
    var hasher = std.hash.Wyhash.init(0x5A_17);
    hasher.update(std.mem.asBytes(&history.len));
    for (history) |turn| switch (turn) {
        .compacted_summary => |entry| {
            hasher.update(&.{1});
            hasher.update(entry.summary);
        },
        .assistant => |entry| {
            hasher.update(&.{2});
            hasher.update(entry.user.text);
            hasher.update(entry.assistant);
        },
        .interrupted => |entry| {
            hasher.update(&.{3});
            hasher.update(entry.user.text);
            hasher.update(entry.assistant orelse "");
        },
    };
    return hasher.final();
}

fn runOpcodeSequenceWithAllocator(alloc: Allocator, opcodes: []const u8) !RunStats {
    const host = try alloc.create(Host);
    host.initInPlace(alloc);
    defer {
        host.deinit();
        alloc.destroy(host);
    }

    const io = io_mod.getIo();
    var stats: RunStats = .{};
    const count = @min(opcodes.len, max_opcodes_per_run);

    for (opcodes[0..count]) |raw_op| {
        const op: Opcode = @fromBackingInt(@intCast(raw_op % opcode_count));
        const before_raw = host.rawHistoryLen();
        const before_commits = host.commit_count.load(.seq_cst);
        const before_mutations = host.history_mutation_count.load(.seq_cst);
        const before_digest = host.snapshotDigest();
        var allow_shrink = false;
        var expect_no_mutation = true;

        switch (op) {
            .small_turn => {
                if (stats.turns_run >= max_turns_per_run) continue;
                stats.turns_run += 1;
                expect_no_mutation = false;
                try host.runTurn(.small);
                if (host.no_space_triggered_in_turn) stats.no_space_triggered += 1;
                allow_shrink = host.compaction_committed_in_turn;
            },
            .soft_turn => {
                if (stats.turns_run >= max_turns_per_run) continue;
                stats.turns_run += 1;
                stats.soft_turns += 1;
                expect_no_mutation = false;
                const before_sync = host.sync_compactions.load(.seq_cst);
                const started_below_soft = host.estimateCurrentHistoryTokens() + framing_overhead_tokens < soft_target_tokens;
                try host.runTurn(.soft);
                if (started_below_soft and host.sync_compactions.load(.seq_cst) > before_sync) {
                    stats.soft_turn_sync_compactions += 1;
                }
                if (host.no_space_triggered_in_turn) stats.no_space_triggered += 1;
                allow_shrink = host.compaction_committed_in_turn;
            },
            .hard_turn => {
                if (stats.turns_run >= max_turns_per_run) continue;
                stats.turns_run += 1;
                stats.hard_turns += 1;
                expect_no_mutation = false;
                try host.runTurn(.hard);
                if (host.no_space_triggered_in_turn) stats.no_space_triggered += 1;
                allow_shrink = host.compaction_committed_in_turn;
            },
            .release_bg_ready => host.releaseHeldBg(.ready),
            .fail_bg_503 => host.releaseHeldBg(.http_503),
            .fail_bg_401 => host.releaseHeldBg(.http_401),
            .fail_bg_400 => host.releaseHeldBg(.http_400),
            .fail_commit_no_space => {
                host.state_mutex.lockUncancelable(io);
                if (!host.persistence_uncertain.load(.acquire)) {
                    host.pending_commit_error = error.NoSpaceLeft;
                }
                host.state_mutex.unlock(io);
            },
            .fail_commit_uncertain => {
                host.state_mutex.lockUncancelable(io);
                if (!host.persistence_uncertain.load(.acquire)) {
                    host.pending_commit_error = error.SessionPersistenceUncertain;
                }
                host.state_mutex.unlock(io);
            },
            .switch_model_or_config => {
                host.state_mutex.lockUncancelable(io);
                host.model_index = (host.model_index + 1) % models.len;
                host.config_variant +%= 1;
                host.model_epoch += 1;
                host.state_mutex.unlock(io);
            },
            .clear_history => {
                if (!host.persistence_uncertain.load(.acquire)) {
                    expect_no_mutation = false;
                    allow_shrink = true;
                    host.driver_blocked_in_call.store(true, .seq_cst);
                    host.session.agent.clearHistory(alloc);
                    host.session.unversioned_history_len = 0;
                    host.driver_blocked_in_call.store(false, .seq_cst);
                    host.state_mutex.lockUncancelable(io);
                    host.clear_epoch += 1;
                    host.model_epoch += 1;
                    host.expected_len = 0;
                    host.sync_compaction_since_bg = true;
                    host.state_mutex.unlock(io);
                }
            },
            .take_newest_turn => {
                if (!host.persistence_uncertain.load(.acquire)) {
                    expect_no_mutation = false;
                    allow_shrink = true;
                    if (host.session.takeNewestTurn()) |taken| {
                        defer types.freeHistoryTurn(alloc, taken.turn);
                        host.state_mutex.lockUncancelable(io);
                        if (taken.turn == .compacted_summary) {
                            host.expected_len = 0;
                        } else if (host.expected_len > 0) {
                            host.expected_len -= 1;
                        }
                        host.state_mutex.unlock(io);
                    }
                }
            },
            .close_reinit => {
                expect_no_mutation = false;
                allow_shrink = true;
                try host.closeAndReinitSession();
            },
        }

        if (expect_no_mutation) {
            if (host.commit_count.load(.seq_cst) != before_commits or
                host.history_mutation_count.load(.seq_cst) != before_mutations or
                host.snapshotDigest() != before_digest)
            {
                std.debug.print("bg_compaction_fuzz: S2 violation during non-turn opcode {s}\n", .{@tagName(op)});
                return error.MutationOutsideSpliceWindow;
            }
        }
        try host.checkInvariants(before_raw, allow_shrink);
    }

    stats.bg_launches = host.bg_launches.load(.seq_cst);
    stats.sync_compactions = host.sync_compactions.load(.seq_cst);
    stats.uncertain_triggered = host.uncertain_triggered_count;
    return stats;
}

fn runOpcodeSequence(opcodes: []const u8) !RunStats {
    const saved = std.testing.allocator_instance;
    std.testing.allocator_instance = .init(std.heap.page_allocator, .{
        .canary = 0x51f00d02,
        .check_write_after_free = true,
        .bucket_size_log2 = 18,
        .block_size_log2 = 13,
    });
    const outcome = runOpcodeSequenceWithAllocator(std.testing.allocator, opcodes);
    const leaks = std.testing.allocator_instance.deinit();
    std.testing.allocator_instance = saved;
    if (leaks != 0) {
        std.debug.print("bg_compaction_fuzz: {d} leaked allocation(s)\n", .{leaks});
        return error.LeakedAllocation;
    }
    return outcome;
}

test "bg_compaction_fuzz: fixed seed timing interleavings" {
    if (comptime @hasDecl(build_options, "async_compaction")) {
        if (!build_options.async_compaction) return error.SkipZigTest;
    }

    var prng = std.Random.DefaultPrng.init(fixed_seed);
    const random = prng.random();
    var opcodes: [max_opcodes_per_run]u8 = undefined;
    var total_bg_launches: usize = 0;
    var total_sync_compactions: usize = 0;
    var total_soft_sync: usize = 0;
    var total_turns: usize = 0;
    var total_soft: usize = 0;
    var total_hard: usize = 0;
    var total_no_space: usize = 0;
    var total_uncertain: usize = 0;

    for (0..fixed_seed_runs) |run_idx| {
        for (&opcodes) |*slot| slot.* = random.int(u8);
        const stats = runOpcodeSequence(&opcodes) catch |err| {
            std.debug.print("bg_compaction_fuzz: fixed seed run {d} failed: {s}\n", .{ run_idx, @errorName(err) });
            return err;
        };
        total_bg_launches += stats.bg_launches;
        total_sync_compactions += stats.sync_compactions;
        total_soft_sync += stats.soft_turn_sync_compactions;
        total_turns += stats.turns_run;
        total_soft += stats.soft_turns;
        total_hard += stats.hard_turns;
        total_no_space += stats.no_space_triggered;
        total_uncertain += stats.uncertain_triggered;
    }

    if (total_bg_launches == 0) {
        std.debug.print(
            "bg_compaction_fuzz: expected >= 1 bg launch across {d} fixed-seed runs, got 0 bg launches (turns={d}, soft={d}, hard={d}, sync={d}, soft_sync={d}, no_space={d}, uncertain={d})\n",
            .{ fixed_seed_runs, total_turns, total_soft, total_hard, total_sync_compactions, total_soft_sync, total_no_space, total_uncertain },
        );
        return error.TestExpectedBackgroundCompactionLaunch;
    }
}

fn fuzzBgCompactionTiming(_: void, smith: *std.testing.Smith) !void {
    var buffer: [max_fuzz_input_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    _ = try runOpcodeSequence(buffer[0..len]);
}

test "bg_compaction_fuzz: std.testing.fuzz target" {
    try std.testing.fuzz({}, fuzzBgCompactionTiming, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "\x01\x03\x00",
            "\x01\x09\x03\x00",
            "\x01\x04\x05\x06\x02",
            "\x01\x07\x02\x08\x02\x00",
            "\x01\x0a\x0b\x0c\x01\x03",
        }) ++ @import("fuzz_corpus").bg_compaction_timing.*),
    });
}

test "bg_compaction_fuzz: saved corpus slices fit within buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(
        @import("fuzz_corpus").bg_compaction_timing,
        max_fuzz_input_bytes,
    );
}
