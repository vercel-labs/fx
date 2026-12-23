//! Asks a model once for text: one system message and one user message, no
//! tools, or one more user message after a conversation sent exactly as the
//! agent was about to send it. Also offers a conversation's connection to
//! fx-compactor as its model caller.

const std = @import("std");
const observation = @import("observation.zig");
const model_call_record = @import("model_call_record.zig");
const agent_stream_provider = @import("../stream_provider.zig");
const runtime_gateway_step = @import("gateway_step.zig");
const compactor = @import("../../compactor/compactor.zig");
const experiment_build = @import("../../config/experiment_build.zig");
const experiments = @import("../../config/experiments.zig");
const model_capabilities = @import("../../config/model_capabilities.zig");
const model_provider = @import("../../config/model_provider.zig");
const token_pass_team = @import("../../gateway/token_pass_team.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const gateway_error_format = @import("../../shared/gateway_error_format.zig");
const text_utils = @import("../../shared/text_utils.zig");
const types = @import("../../shared/types.zig");
const io_mod = @import("../../shared/io.zig");
const session_usage = @import("../../session_usage/session_usage.zig");
const secret = @import("../../auth/secret.zig");
const runtime_deps = @import("deps.zig");
const credential_renewal = @import("credential_renewal.zig");

const Allocator = std.mem.Allocator;

pub const Request = struct {
    observer: ?*observation.Observer = null,
    purpose: observation.ModelPurpose = .auxiliary,
    /// Sent for the first step of a main turn the person started
    /// (`agent_stream_provider.ModelRequest.starts_user_turn`).
    starts_user_turn: bool = false,
    stream_provider: agent_stream_provider.Provider,
    cooperative_pulse: ?agent_stream_provider.CooperativePulse = null,
    credential: agent_stream_provider.CredentialLease,
    session_id: ?[]const u8 = null,
    agent_trace: ?agent_stream_provider.AgentTrace = null,
    model: []const u8,
    retry_count: usize,
    cancel_flag: *std.atomic.Value(bool),
    provider_options: model_capabilities.ResolvedProviderOptions = .{},
    max_output_tokens: ?u32 = null,
    /// Longest text kept; a longer reply counts as truncated.
    max_bytes: usize,
    trace_ctx: debug_trace.TraceContext,
    /// Receives the text kept, chunk by chunk, as it arrives.
    on_text: ?compactor.TextSink = null,
    system: []const u8,
    user: []const u8,
    /// When set, `user` follows this request's messages, sent with its
    /// instructions, tools and tool choice unchanged, so the provider can
    /// reuse what it cached of them; `system` is not sent. Borrowed.
    conversation: ?agent_stream_provider.RequestData = null,
    /// Receives the completed request's receipt when the provider finishes.
    receipt_out: ?*?session_usage.Receipt = null,
    /// Receives a stopped request's confirmed price receipt when a cancel ends
    /// the stream after finish (`tests/tla/gateway_charge/GatewayCharge.tla`
    /// StopKeepsConfirmed).
    stopped_receipt_out: ?*?session_usage.Receipt = null,
    /// Takes the request's record once it settles, for Ctrl+O.
    model_calls: ?model_call_record.Sink = null,
    /// The catalog gives `model` no context window.
    window_unknown: bool = false,
    /// The size of the last turn request `model` took, if known. With
    /// `window_unknown`, a refusal that names no cause of a larger request
    /// counts as too long (`agent_stream_provider.refusedForLength`).
    last_taken_bytes: ?usize = null,
};

/// The bytes of text `request` sends. Its serialized body is larger, so a
/// body this measures as larger than another is larger still.
fn requestTextBytes(request: Request) usize {
    var bytes = request.system.len + request.user.len;
    if (request.conversation) |sent| {
        for (sent.messages) |message| {
            if (message.content) |content| bytes += content.len;
        }
    }
    return bytes;
}

pub const Reason = enum {
    /// The request did not complete.
    transport,
    /// The provider answered with an error.
    provider,
    /// The model called a tool instead of answering.
    tool_call,
    /// The model stopped before finishing, for example at its output limit.
    incomplete,
    /// The reply was longer than `max_bytes`, or not valid UTF-8.
    truncated,
};

pub const Outcome = union(enum) {
    /// Allocated with the caller's allocator.
    text: []u8,
    /// No usable text. `detail` names the cause in `key=value` form, safe to
    /// trace; allocated with the caller's allocator. `unauthorized` when the
    /// provider rejected the credential with 401, `context_overflow` when it
    /// refused the request as longer than the model's context window,
    /// `offline` when the network path was down and nothing was sent, as the
    /// transport classes it (`NetworkFailureCause.connectivity_lost`).
    failed: struct {
        reason: Reason,
        detail: []u8,
        unauthorized: bool = false,
        renews_credential_on_replay: bool = false,
        context_overflow: bool = false,
        offline: bool = false,
    },
};

pub const Error = error{ Cancelled, OutOfMemory };

/// What a request was for, as its call record names it. Only the
/// compactor reports its requests (`CompactorCaller`).
fn callPurpose(purpose: observation.ModelPurpose) types.ModelCallPurpose {
    return if (purpose == .compaction) .compaction else .turn;
}

/// Sends `request` and waits for the whole reply. A reply that came back
/// whole stands even when a cancel came while it ended, since the compactor
/// keeps a finished summary; anything less under a cancel is cancelled.
pub fn complete(alloc: Allocator, request: Request) Error!Outcome {
    const outcome = try sendAndRead(alloc, request);
    if (outcome == .text or !request.cancel_flag.load(.seq_cst)) return outcome;
    alloc.free(outcome.failed.detail);
    return error.Cancelled;
}

fn sendAndRead(alloc: Allocator, request: Request) Error!Outcome {
    if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;
    const instructions = [_]types.ChatMessage{.{ .role = .system, .content = request.system }};
    const user: types.ChatMessage = .{ .role = .user, .content = request.user };
    const alone = [_]types.ChatMessage{user};
    const conversation = request.conversation;
    const messages: []const types.ChatMessage = if (conversation) |sent| joined: {
        const all = try alloc.alloc(types.ChatMessage, sent.messages.len + 1);
        @memcpy(all[0..sent.messages.len], sent.messages);
        all[sent.messages.len] = user;
        break :joined all;
    } else &alone;
    defer if (conversation != null) alloc.free(messages);
    var capture = StreamCapture{ .alloc = alloc, .max_bytes = request.max_bytes, .on_text = request.on_text };
    defer capture.deinit();
    var delivery = runtime_gateway_step.DeliveryCertainty.init();
    var attempt_evidence: agent_stream_provider.AttemptEvidence = .{};
    const started_ms = io_mod.milliTimestamp();
    var streamed = runtime_gateway_step.streamModelCompletion(
        request.stream_provider,
        alloc,
        .{
            .observer = request.observer,
            .purpose = request.purpose,
            .starts_user_turn = request.starts_user_turn,
            .credential = request.credential,
            .session_id = request.session_id,
            .agent_trace = request.agent_trace,
            .model = request.model,
            .retry_count = request.retry_count,
            .instructions = if (conversation) |sent| sent.instructions else &instructions,
            .messages = messages,
            .tools = if (conversation) |sent| sent.tools else .{},
            .tool_choice = if (conversation) |sent| sent.tool_choice else .none,
            .vision_mode = if (conversation) |sent| sent.vision_mode else .unavailable,
            .verified_images = if (conversation) |sent| sent.verified_images else null,
            .provider_options = request.provider_options,
            .max_output_tokens = request.max_output_tokens,
            .budget = .{ .cancel_flag = request.cancel_flag },
            .content_capture_limit = request.max_bytes,
            .delivery = &delivery,
            .attempt_evidence = &attempt_evidence,
            .events = .{ .context = &capture, .emit_fn = onEvent },
            .admission = .{},
            .cancel_flag = request.cancel_flag,
            .trace_ctx = request.trace_ctx,
            .cooperative_pulse = request.cooperative_pulse,
        },
    ) catch |err| {
        if (comptime experiment_build.included) {
            if (request.cancel_flag.load(.seq_cst)) {
                if (request.stopped_receipt_out) |out| {
                    if (attempt_evidence.stopped_receipt) |stopped| out.* = stopped;
                }
            }
        }
        if (request.model_calls) |sink| sink.record(model_call_record.ofError(
            sink.provider,
            request.model,
            callPurpose(request.purpose),
            started_ms,
            io_mod.milliTimestamp(),
            err == error.Cancelled,
            err,
        ));
        switch (err) {
            error.Cancelled => return error.Cancelled,
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                var outcome = try failed(alloc, .transport, "err={s}", .{@errorName(err)});
                if (attempt_evidence.network_failure) |evidence| outcome.failed.offline = evidence.cause == .connectivity_lost;
                return outcome;
            },
        }
    };
    defer streamed.deinit(alloc);
    if (request.model_calls) |sink| sink.record(model_call_record.ofSinkResult(
        sink,
        request.model,
        callPurpose(request.purpose),
        started_ms,
        io_mod.milliTimestamp(),
        &streamed,
        stoppedBeforeEnd(&streamed, request.cancel_flag, false),
    ));
    const completion = switch (streamed) {
        .failed => |failure| {
            // Provider error bodies are third-party text: mask secrets and
            // neutralize control bytes before the detail reaches /trace.
            const detail = failure.detail orelse "";
            // A provider can quote a key it cut short, which `maskSecrets`
            // finds only whole; the preview's cut could also drop its `...`.
            var mask_arena = std.heap.ArenaAllocator.init(alloc);
            defer mask_arena.deinit();
            const masked = try text_utils.maskSecretsCutShort(mask_arena.allocator(), detail);
            var detail_buf: [512]u8 = undefined;
            const safe_detail = debug_trace.preview(debug_trace.terminalPreview(&detail_buf, masked), 240);
            var outcome = try failed(alloc, .provider, "kind={s} detail={s}", .{ @tagName(failure.kind), safe_detail });
            outcome.failed.unauthorized = failure.kind == .unauthorized;
            outcome.failed.renews_credential_on_replay = failure.renews_credential_on_replay;
            outcome.failed.context_overflow = agent_stream_provider.isContextOverflow(failure) or
                agent_stream_provider.refusedForLength(failure, .{
                    .names_no_cause = gateway_error_format.namesNoCause(mask_arena.allocator(), detail),
                    .window_unknown = request.window_unknown,
                    .request_bytes = requestTextBytes(request),
                    .last_taken_bytes = request.last_taken_bytes,
                    .out_of_credits = gateway_error_format.namesOutOfCredits(mask_arena.allocator(), detail),
                });
            return outcome;
        },
        .completed => |completed| completed.completion,
    };
    if (request.receipt_out) |receipt| receipt.* = completion.receipt();
    if (capture.failed) return error.OutOfMemory;
    if (!capture.saw_content) if (completion.content) |content| capture.append(content) catch return error.OutOfMemory;
    if (capture.saw_tool_call or completion.tool_calls.len > 0) return failed(alloc, .tool_call, "", .{});
    if (completion.finish_reason != .stop) {
        return failed(alloc, .incomplete, "finish_reason={s} bytes={d}", .{ if (completion.finish_reason) |reason| @tagName(reason) else "missing", capture.text.items.len });
    }
    if (capture.observed_bytes > capture.text.items.len or !std.unicode.utf8ValidateSlice(capture.text.items)) {
        return failed(alloc, .truncated, "bytes={d}", .{capture.observed_bytes});
    }
    return .{ .text = try alloc.dupe(u8, capture.text.items) };
}

/// A cancel stopped the reply before the model ended it, so its call is a
/// cancelled one. A reply the model ended stays whole and is kept; a
/// provider's block may also end with `other` (`other_ends`).
fn stoppedBeforeEnd(streamed: *const agent_stream_provider.Result, cancel_flag: *std.atomic.Value(bool), other_ends: bool) bool {
    if (!cancel_flag.load(.seq_cst)) return false;
    const completed = switch (streamed.*) {
        .completed => |completed| completed,
        .failed => return true,
    };
    const finish = completed.completion.finish_reason orelse return true;
    return !(finish == .stop or (other_ends and finish == .other));
}

fn providerFailed(alloc: Allocator, reason: compactor.FailureReason, comptime fmt: []const u8, args: anytype) compactor.CallError!compactor.ProviderReply {
    return .{ .failed = .{ .reason = reason, .detail = try alloc.print(fmt, args) } };
}

/// The same message as the agent sends it: what the provider reads of it.
fn sameMessage(a: types.ChatMessage, b: types.ChatMessage) bool {
    if (a.role != b.role) return false;
    if (!std.mem.eql(u8, a.content orelse "", b.content orelse "")) return false;
    if (!std.mem.eql(u8, a.tool_call_id orelse "", b.tool_call_id orelse "")) return false;
    if (a.tool_calls.len != b.tool_calls.len or a.images.len != b.images.len) return false;
    for (a.tool_calls, b.tool_calls) |left, right| {
        if (!std.mem.eql(u8, left.id, right.id) or !std.mem.eql(u8, left.name, right.name) or !std.mem.eql(u8, left.arguments_json, right.arguments_json)) return false;
    }
    const left = a.provider_replay;
    const right = b.provider_replay;
    if ((left == null) != (right == null)) return false;
    if (left) |value| if (!std.mem.eql(u8, value.parts_json, right.?.parts_json)) return false;
    return true;
}

/// How many of the `sent` messages hold the request's first `older_count`
/// source messages (`ChatMessage.request_source`). A sent message with no
/// source was added by the request's projection and goes with the side it
/// sits in. Null when the sent messages do not keep the source order, or
/// when one with no source sits right at the cut, where its side is unknown.
fn sentPrefixEnd(sent: []const types.ChatMessage, older_count: usize) ?usize {
    var end: usize = 0;
    var kept_seen = false;
    for (sent, 0..) |message, index| {
        const source = message.request_source orelse continue;
        if (source >= older_count) {
            kept_seen = true;
            continue;
        }
        if (kept_seen) return null;
        end = index + 1;
    }
    if (end == 0) return null;
    if (end < sent.len and sent[end].request_source == null) return null;
    return end;
}

test "the sent prefix ends after the last message of the compacted turns" {
    const tool = types.ChatMessage{ .role = .tool, .content = "result and rules", .request_source = 2 };
    const sent = [_]types.ChatMessage{
        .{ .role = .user, .content = "read", .request_source = 0 },
        .{ .role = .assistant, .content = "reading", .request_source = 1 },
        // Source 3, a context note, joined the tool result before it.
        tool,
        .{ .role = .user, .content = "kept", .request_source = 4 },
        .{ .role = .user, .content = "now", .request_source = 5 },
    };
    try std.testing.expectEqual(@as(?usize, 3), sentPrefixEnd(&sent, 4));
    try std.testing.expectEqual(@as(?usize, 3), sentPrefixEnd(&sent, 3));
    try std.testing.expectEqual(@as(?usize, 1), sentPrefixEnd(&sent, 1));
}

test "a sent message with no source goes with the compacted turns only inside them" {
    const inside = [_]types.ChatMessage{
        .{ .role = .user, .content = "read", .request_source = 0 },
        .{ .role = .user, .content = "added" },
        .{ .role = .assistant, .content = "done", .request_source = 1 },
        .{ .role = .user, .content = "kept", .request_source = 2 },
    };
    try std.testing.expectEqual(@as(?usize, 3), sentPrefixEnd(&inside, 2));
    const at_cut = [_]types.ChatMessage{
        .{ .role = .user, .content = "read", .request_source = 0 },
        .{ .role = .user, .content = "added" },
        .{ .role = .user, .content = "kept", .request_source = 1 },
    };
    try std.testing.expectEqual(@as(?usize, null), sentPrefixEnd(&at_cut, 1));
}

test "the sent prefix is unknown when the sent messages leave the source order or name none of it" {
    const reordered = [_]types.ChatMessage{
        .{ .role = .user, .content = "read", .request_source = 0 },
        .{ .role = .user, .content = "kept", .request_source = 2 },
        .{ .role = .assistant, .content = "late", .request_source = 1 },
    };
    try std.testing.expectEqual(@as(?usize, null), sentPrefixEnd(&reordered, 2));
    const untagged = [_]types.ChatMessage{ .{ .role = .user, .content = "a" }, .{ .role = .user, .content = "b" } };
    try std.testing.expectEqual(@as(?usize, null), sentPrefixEnd(&untagged, 1));
}

fn failed(alloc: Allocator, reason: Reason, comptime fmt: []const u8, args: anytype) Error!Outcome {
    return .{ .failed = .{ .reason = reason, .detail = try alloc.print(fmt, args) } };
}

const StreamCapture = struct {
    alloc: Allocator,
    max_bytes: usize,
    text: std.ArrayList(u8) = .empty,
    observed_bytes: usize = 0,
    saw_content: bool = false,
    saw_tool_call: bool = false,
    failed: bool = false,
    on_text: ?compactor.TextSink = null,

    fn deinit(self: *StreamCapture) void {
        self.text.deinit(self.alloc);
    }

    fn append(self: *StreamCapture, chunk: []const u8) !void {
        self.saw_content = self.saw_content or chunk.len > 0;
        self.observed_bytes +|= chunk.len;
        const room = self.max_bytes -| self.text.items.len;
        const kept = chunk[0..@min(chunk.len, room)];
        try self.text.appendSlice(self.alloc, kept);
        if (self.on_text) |sink| if (kept.len > 0) sink.write(kept);
    }
};

fn onEvent(raw: *anyopaque, event: agent_stream_provider.Event) void {
    const capture: *StreamCapture = @ptrCast(@alignCast(raw));
    switch (event) {
        .content_delta => |chunk| capture.append(chunk) catch {
            capture.failed = true;
        },
        .tool_started => capture.saw_tool_call = true,
        .reasoning_delta, .reasoning_started, .tool_input_delta, .tool_input_progress, .provider_tool_result => {},
    }
}

/// Takes each completed compaction request's receipt as it arrives, and
/// optionally a confirmed price kept through a stop
/// (`tests/tla/gateway_charge/GatewayCharge.tla` StopKeepsConfirmed).
pub const UsageSink = struct {
    context: *anyopaque,
    record_fn: *const fn (context: *anyopaque, receipt: *const session_usage.Receipt) void,
    /// Records a stopped request's confirmed price into the session's providers
    /// record only; never adds to turn or prompt totals. Invoked only when
    /// `experimental.provider_usage` is included and enabled.
    record_stopped_fn: ?*const fn (context: *anyopaque, receipt: *const session_usage.Receipt) void = null,

    fn record(self: UsageSink, receipt: *const session_usage.Receipt) void {
        self.record_fn(self.context, receipt);
    }

    fn recordStopped(self: UsageSink, receipt: *const session_usage.Receipt) void {
        if (comptime !experiment_build.included) return;
        const callback = self.record_stopped_fn orelse return;
        if (!experiments.on(.provider_usage)) return;
        callback(self.context, receipt);
    }
};

/// A conversation's connection to its model, offered to fx-compactor. Its own
/// options and output limit apply to its own model; another model keeps the
/// provider routing and prompt caching but gets only the reasoning asked for
/// and its own output limit. A request after the conversation keeps the
/// conversation's options except Ultrafast, which is reserved for agent turns.
pub const CompactorCaller = struct {
    observer: ?*observation.Observer = null,
    stream_provider: agent_stream_provider.Provider,
    cooperative_transport_pulse: ?agent_stream_provider.CooperativePulse = null,
    provider: model_provider.ProviderId,
    /// The conversation's model.
    model: []const u8,
    api_key: []const u8,
    credential_source: ?types.CredentialSource = null,
    account_id: ?[]const u8 = null,
    gateway_team: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    agent_trace: ?agent_stream_provider.AgentTrace = null,
    /// The compaction makes room for the first step of a main turn the
    /// person started, so it is part of that turn's first request
    /// (`agent_stream_provider.ModelRequest.starts_user_turn`).
    starts_user_turn: bool = false,
    retry_count: usize,
    provider_options: model_capabilities.ResolvedProviderOptions = .{},
    max_output_tokens: ?u32 = null,
    /// What each model accepts.
    capabilities_context: *anyopaque,
    capabilities_fn: *const fn (context: *anyopaque, model: []const u8) model_capabilities.Capabilities,
    /// The request the agent was about to send. A request after the
    /// conversation repeats it unchanged before its own message. Borrowed.
    conversation: ?agent_stream_provider.RequestData = null,
    /// That request's messages before its own projection, each tagged with
    /// its index (`ChatMessage.request_source`); `conversation.messages` were
    /// made from them. Borrowed.
    conversation_source: []const types.ChatMessage = &.{},
    /// Takes each request's record once it settles, for Ctrl+O.
    model_calls: ?model_call_record.Sink = null,
    /// The size of the last turn request the conversation's model took
    /// (`runtime_agent.Agent.lastTakenRequestBytes`), if known.
    last_taken_bytes: ?usize = null,
    /// Accumulates reported token usage across compaction model calls when set.
    usage_total: ?*types.Usage = null,
    /// Takes each completed compaction request's receipt as it arrives.
    usage_sink: ?UsageSink = null,
    /// Renews the credential once after the provider rejects it with 401, as
    /// an agent turn does (`credential_renewal.renewRejected`). Null when the
    /// caller cannot renew it. Must outlive the compaction.
    renewal_deps: ?*const runtime_deps.AgentRuntimeDeps = null,
    /// The renewed credential `api_key` and `gateway_team` point to once
    /// renewed, in `std.heap.c_allocator`, and how it was renewed. `deinit`
    /// frees it unless `takeRenewed` took it.
    renewed: ?Renewed = null,
    renewal_tried: bool = false,

    pub const Renewed = struct {
        credential: runtime_deps.RefreshedGatewayCredential,
        mode: runtime_deps.CredentialRefreshMode,
    };

    fn noteReceipt(self: *const CompactorCaller, receipt: *const session_usage.Receipt) void {
        if (self.usage_total) |total| total.add(receipt.usage);
        if (self.usage_sink) |sink| sink.record(receipt);
    }

    fn noteStoppedReceipt(self: *const CompactorCaller, receipt: *const session_usage.Receipt) void {
        if (comptime !experiment_build.included) return;
        if (self.usage_sink) |sink| sink.recordStopped(receipt);
    }

    pub fn deinit(self: *CompactorCaller) void {
        if (self.renewed) |renewed| credential_renewal.free(std.heap.c_allocator, renewed.credential);
        self.renewed = null;
    }

    /// The renewed credential, now the caller's, in `std.heap.c_allocator`:
    /// an agent turn sends it from then on. `api_key` and `gateway_team` still
    /// point to it, so call this once the compaction is over.
    pub fn takeRenewed(self: *CompactorCaller) ?Renewed {
        const renewed = self.renewed orelse return null;
        self.renewed = null;
        return renewed;
    }

    /// Borrows `self`, which must outlive the compaction.
    pub fn caller(self: *CompactorCaller) compactor.ModelCaller {
        return .{
            .context = self,
            .vtable = &.{ .capabilities = capabilities, .send = send, .compact_with_provider = compactWithProvider, .binds_reasoning = bindsReasoning },
            .model = self.model,
            .provider = self.provider,
            .credential_source = self.credential_source,
            .sends_after_conversation = self.conversation != null,
            // A Token Pass conversation of a team with Token Pass retries its
            // summary on Token Pass.
            .fallback_model = if (self.provider == .gateway) token_pass_team.compactionFallback(self.model) else null,
            // The route's own policy is the one answer: only a route whose
            // provider writes compaction blocks has one
            // (`agent_stream_provider.Provider.providerCompaction`).
            .provider_compaction = self.stream_provider.providerCompaction(self.model),
            .keeps_turns_after_block = self.stream_provider.keepsTurnsAfterBlock(self.model),
        };
    }

    /// Every route's stream says which replies bind their reasoning, for any
    /// model whose replies a session on it may hold: fx's own summary over it
    /// keeps none of them raw.
    fn bindsReasoning(context: *anyopaque, model: []const u8) bool {
        const self: *CompactorCaller = @ptrCast(@alignCast(context));
        return self.stream_provider.bindsReasoning(model);
    }

    /// Sends the start of the request the agent was about to send, or all of
    /// it, to the conversation's own model with the provider's compaction
    /// option, and returns the block it writes. Never another model: only
    /// this one can read the block.
    fn compactWithProvider(context: *anyopaque, alloc: Allocator, call: compactor.ProviderCall) compactor.CallError!compactor.ProviderReply {
        const self: *CompactorCaller = @ptrCast(@alignCast(context));
        const sent = self.conversation orelse return providerFailed(alloc, .provider, "kind=no_conversation", .{});
        const kind = self.stream_provider.providerCompaction(self.model) orelse
            return providerFailed(alloc, .provider, "kind=unsupported model={s}", .{self.model});
        var conversation = sent;
        if (call.older) |older| {
            // The session's projection of the compacted turns must be where
            // the request starts, or the block would stand for something the
            // provider never read before the kept turns.
            const source = self.conversation_source;
            if (older.len > source.len) return providerFailed(alloc, .provider, "kind=prefix_mismatch older={d} sent={d}", .{ older.len, source.len });
            for (older, source[0..older.len], 0..) |projected, message, index| {
                if (!sameMessage(projected, message)) {
                    const left = projected.content orelse "";
                    const right = message.content orelse "";
                    return providerFailed(alloc, .provider, "kind=prefix_mismatch index={d} roles={s}/{s} content_bytes={d}/{d} first_diff={d} replay={}/{}", .{
                        index,                             @tagName(projected.role),        @tagName(message.role),
                        left.len,                          right.len,                       std.mem.findDiff(u8, left, right) orelse 0,
                        projected.provider_replay != null, message.provider_replay != null,
                    });
                }
            }
            // The provider compacts what the request sent for those turns,
            // with any context note joined to its tool result
            // (`tests/tla/compaction/ProviderCompaction.tla` KeepCompaction).
            const end = sentPrefixEnd(sent.messages, older.len) orelse
                return providerFailed(alloc, .provider, "kind=cut_unknown older={d} sent={d}", .{ older.len, sent.messages.len });
            conversation.messages = sent.messages[0..end];
        }
        conversation.provider_options.compaction = kind;
        conversation.provider_options.ultrafast = false;
        // Another fx process may have renewed the sign-in since the compaction
        // read it: one more send with the renewed credential, as `send` does.
        var attempt = try self.providerCompactionAttempt(alloc, call, conversation);
        // Keep the rejected token registered across any follow-up retry and
        // error formatting below so redaction still covers it.
        var rejected_key: ?[]u8 = null;
        defer if (rejected_key) |key| secret.zeroAndFree(alloc, key);
        defer secret.clearActiveHostManagedTokenFor(@intFromPtr(&rejected_key));
        if (attempt == .unauthorized) {
            rejected_key = try alloc.dupe(u8, self.api_key);
            if (try self.renewCredential(call.trace_ctx, attempt.unauthorized.renews_credential_on_replay)) {
                if (rejected_key.?.len > 0) secret.setActiveHostManagedTokenFor(@intFromPtr(&rejected_key), rejected_key.?);
                attempt = try self.providerCompactionAttempt(alloc, call, conversation);
            }
        }
        // When the model's own provider fails, the AI Gateway sends the
        // request on to a fallback, and one that takes no effort update
        // messages refuses it. One more send without them, with the same
        // `reasoning`, so the block saves the effort its request named and
        // the kept turns follow it unchanged (D106). If that fails too, fx
        // writes its own summary, as for any failed block.
        if (attempt == .updates_refused) {
            var labels_buffer: [256]u8 = undefined;
            var labels: std.Io.Writer = .fixed(&labels_buffer);
            const dropped = model_capabilities.sentEffortUpdates(conversation.provider_options, conversation.messages, &labels);
            debug_trace.logf("compaction", "effort updates dropped count={d} efforts={s} model={s} reason=the gateway's fallback refused them (HTTP 400 AI_UnsupportedFunctionalityError); the compaction request goes again once with the same reasoning", .{ dropped, labels.buffered(), self.model });
            conversation.provider_options.effort_updates = null;
            attempt = try self.providerCompactionAttempt(alloc, call, conversation);
        }
        return switch (attempt) {
            .reply => |reply| reply,
            .unauthorized => providerFailed(alloc, .unauthorized, "kind=unauthorized", .{}),
            .updates_refused => providerFailed(alloc, .provider, "kind=invalid_request effort_updates_refused", .{}),
        };
    }

    fn carriesEffortUpdates(conversation: agent_stream_provider.RequestData) bool {
        var discard: std.Io.Writer.Discarding = .init(&.{});
        return model_capabilities.sentEffortUpdates(conversation.provider_options, conversation.messages, &discard.writer) > 0;
    }

    /// One provider compaction request: the provider's reply, a 401 the
    /// sign-in can be renewed for, or a refusal of the effort update
    /// messages it carried.
    const ProviderAttempt = union(enum) {
        reply: compactor.ProviderReply,
        unauthorized: struct { renews_credential_on_replay: bool = false },
        updates_refused,
    };

    /// A block that came back whole stands even when a cancel came while it
    /// ended, as `complete` keeps a whole reply; anything less under a cancel
    /// is cancelled.
    fn providerCompactionAttempt(self: *CompactorCaller, alloc: Allocator, call: compactor.ProviderCall, conversation: agent_stream_provider.RequestData) compactor.CallError!ProviderAttempt {
        const attempt = try self.sendProviderCompaction(alloc, call, conversation);
        if (attempt == .reply and attempt.reply == .block) return attempt;
        if (!call.cancel_flag.load(.seq_cst)) return attempt;
        if (attempt == .reply) alloc.free(attempt.reply.failed.detail);
        return error.Cancelled;
    }

    fn sendProviderCompaction(self: *CompactorCaller, alloc: Allocator, call: compactor.ProviderCall, conversation: agent_stream_provider.RequestData) compactor.CallError!ProviderAttempt {
        var capture = StreamCapture{ .alloc = alloc, .max_bytes = types.ProviderReplay.max_bytes };
        defer capture.deinit();
        var delivery = runtime_gateway_step.DeliveryCertainty.init();
        var attempt_evidence: agent_stream_provider.AttemptEvidence = .{};
        const started_ms = io_mod.milliTimestamp();
        var streamed = runtime_gateway_step.streamModelCompletion(
            self.stream_provider,
            alloc,
            .{
                .observer = self.observer,
                .purpose = .compaction,
                .starts_user_turn = self.starts_user_turn,
                .credential = if (self.credential_source == .host_managed) .host_managed else .{ .direct = .{
                    .secret_bytes = self.api_key,
                    .source = self.credential_source,
                    .account_id = self.account_id,
                    .tenant_context = self.gateway_team,
                } },
                .session_id = self.session_id,
                .agent_trace = self.agent_trace,
                .model = self.model,
                .retry_count = self.retry_count,
                .instructions = conversation.instructions,
                .messages = conversation.messages,
                .tools = conversation.tools,
                .tool_choice = conversation.tool_choice,
                .vision_mode = conversation.vision_mode,
                .verified_images = conversation.verified_images,
                .provider_options = conversation.provider_options,
                .max_output_tokens = self.max_output_tokens,
                .budget = .{ .cancel_flag = call.cancel_flag },
                // No capture limit: the stream records the reply's provider
                // replay only without one, and that replay is the block. The
                // replay itself stops at `ProviderReplay.max_bytes`.
                .content_capture_limit = null,
                .delivery = &delivery,
                .attempt_evidence = &attempt_evidence,
                .events = .{ .context = &capture, .emit_fn = onEvent },
                .admission = .{},
                .cancel_flag = call.cancel_flag,
                .trace_ctx = call.trace_ctx,
                .cooperative_pulse = self.cooperative_transport_pulse,
            },
        ) catch |err| {
            if (comptime experiment_build.included) {
                if (call.cancel_flag.load(.seq_cst)) {
                    if (attempt_evidence.stopped_receipt) |*stopped| self.noteStoppedReceipt(stopped);
                }
            }
            if (self.model_calls) |sink| sink.record(model_call_record.ofError(sink.provider, self.model, .compaction, started_ms, io_mod.milliTimestamp(), err == error.Cancelled, err));
            return switch (err) {
                error.Cancelled => error.Cancelled,
                error.OutOfMemory => error.OutOfMemory,
                else => ProviderAttempt{ .reply = try providerFailed(alloc, .transport, "err={s}", .{@errorName(err)}) },
            };
        };
        defer streamed.deinit(alloc);
        if (self.model_calls) |sink| sink.record(model_call_record.ofSinkResult(sink, self.model, .compaction, started_ms, io_mod.milliTimestamp(), &streamed, stoppedBeforeEnd(&streamed, call.cancel_flag, true)));
        const completion = switch (streamed) {
            .failed => |failure| {
                if (failure.kind == .unauthorized) return .{ .unauthorized = .{ .renews_credential_on_replay = failure.renews_credential_on_replay } };
                if (failure.kind == .invalid_request and carriesEffortUpdates(conversation) and
                    gateway_error_format.refusesEffortUpdates(alloc, failure.detail orelse ""))
                {
                    return .updates_refused;
                }
                const reason: compactor.FailureReason = if (agent_stream_provider.isContextOverflow(failure)) .overflow else .provider;
                return .{ .reply = try providerFailed(alloc, reason, "kind={s}", .{@tagName(failure.kind)}) };
            },
            .completed => |completed| completed.completion,
        };
        const receipt = completion.receipt();
        self.noteReceipt(&receipt);
        if (capture.failed) return error.OutOfMemory;
        if (capture.saw_tool_call or completion.tool_calls.len > 0) return .{ .reply = try providerFailed(alloc, .tool_call, "", .{}) };
        // Anthropic ends a compaction with its own stop reason, which reads
        // as `other`; OpenAI's ends as a normal stop.
        if (completion.finish_reason != .stop and completion.finish_reason != .other) {
            return .{ .reply = try providerFailed(alloc, .incomplete, "finish_reason={s}", .{if (completion.finish_reason) |reason| @tagName(reason) else "missing"}) };
        }
        const parts = completion.provider_state_json orelse return .{ .reply = try providerFailed(alloc, .provider, "kind=no_block", .{}) };
        const text = completion.content orelse "";
        // Only a whole block of the provider the request asked goes back to
        // this model; the other provider's block, or one without its sealed
        // content or signed text, would fail every later request.
        const expected = conversation.provider_options.compaction orelse return .{ .reply = try providerFailed(alloc, .provider, "kind=unsupported model={s}", .{self.model}) };
        if (!self.stream_provider.holdsCompactionBlock(alloc, expected, parts, text)) {
            return .{ .reply = try providerFailed(alloc, .provider, "kind=no_block expected={s} parts_bytes={d} text_bytes={d}", .{ @tagName(expected), parts.len, text.len }) };
        }
        if (!std.unicode.utf8ValidateSlice(text)) return .{ .reply = try providerFailed(alloc, .truncated, "bytes={d}", .{text.len}) };
        compactor.traceLog(false, "provider compaction block model={s} text_bytes={d} parts_bytes={d} input_tokens={any} cache_read_tokens={any}", .{ self.model, text.len, parts.len, completion.usage.input_tokens, completion.usage.cache_read_tokens });
        const provider = try alloc.dupe(u8, self.provider.label());
        errdefer alloc.free(provider);
        const owned_text = try alloc.dupe(u8, text);
        errdefer alloc.free(owned_text);
        const parts_json = try alloc.dupe(u8, parts);
        return .{ .reply = .{ .block = .{ .provider = provider, .text = owned_text, .parts_json = parts_json } } };
    }

    fn capabilities(context: *anyopaque, model: []const u8) model_capabilities.Capabilities {
        const self: *CompactorCaller = @ptrCast(@alignCast(context));
        return self.capabilities_fn(self.capabilities_context, model);
    }

    fn completeCall(
        self: *CompactorCaller,
        alloc: Allocator,
        call: compactor.Call,
        conversation: ?agent_stream_provider.RequestData,
        options: model_capabilities.ResolvedProviderOptions,
        receipt: *?session_usage.Receipt,
        stopped_receipt: *?session_usage.Receipt,
    ) Error!Outcome {
        const own = std.mem.eql(u8, call.model, self.model);
        return complete(alloc, .{
            .observer = self.observer,
            .purpose = .compaction,
            .starts_user_turn = self.starts_user_turn,
            .stream_provider = self.stream_provider,
            .cooperative_pulse = self.cooperative_transport_pulse,
            .credential = if (self.credential_source == .host_managed) .host_managed else .{ .direct = .{
                .secret_bytes = self.api_key,
                .source = self.credential_source,
                .account_id = self.account_id,
                .tenant_context = self.gateway_team,
            } },
            .session_id = self.session_id,
            .agent_trace = self.agent_trace,
            .model = call.model,
            .retry_count = self.retry_count,
            .cancel_flag = call.cancel_flag,
            .provider_options = options,
            .max_output_tokens = if (own) self.max_output_tokens else model_capabilities.requestOutputTokens(self.capabilities_fn(self.capabilities_context, call.model)),
            .max_bytes = call.max_bytes,
            .trace_ctx = call.trace_ctx,
            .on_text = call.on_text,
            .system = call.system,
            .user = call.user,
            .conversation = conversation,
            .receipt_out = receipt,
            .stopped_receipt_out = stopped_receipt,
            .model_calls = self.model_calls,
            .window_unknown = self.capabilities_fn(self.capabilities_context, call.model).context_window == null,
            .last_taken_bytes = if (own) self.last_taken_bytes else null,
        });
    }

    fn optionalBytesEqual(left: ?[]const u8, right: ?[]const u8) bool {
        const left_bytes = left orelse return right == null;
        const right_bytes = right orelse return false;
        return std.mem.eql(u8, left_bytes, right_bytes);
    }

    /// After a 401: the stored credential, or a forced refresh while the store
    /// still holds the rejected one. Once per compaction. Returns whether the
    /// call can be sent again. Never switches teams silently on reload/refresh.
    fn renewCredential(self: *CompactorCaller, trace_ctx: debug_trace.TraceContext, renews_on_replay: bool) Error!bool {
        if (renews_on_replay) {
            if (self.renewal_tried) return false;
            self.renewal_tried = true;
            return true;
        }
        const deps = self.renewal_deps orelse return false;
        if (self.renewal_tried) return false;
        self.renewal_tried = true;
        const alloc = std.heap.c_allocator;
        const rejected = try alloc.dupe(u8, self.api_key);
        defer secret.zeroAndFree(alloc, rejected);
        const renewal = try credential_renewal.renewRejected(deps, alloc, .{ .source = self.credential_source, .account_id = self.account_id }, rejected, trace_ctx);
        if (renewal.failure) |err| {
            if (renewal.forced) |forced| credential_renewal.free(alloc, forced);
            if (renewal.stored) |stored| credential_renewal.free(alloc, stored);
            debug_trace.eventf("compaction", "credential_renewal_rejected", trace_ctx, "reason={s}", .{@errorName(err)});
            return false;
        }
        // Only the newest credential is kept. It is kept even when it is the
        // rejected token, as an agent turn keeps it: the host's reload can
        // free the credential this caller borrowed, as ACP's does, so a later
        // send must use bytes of its own.
        if (renewal.forced != null) if (renewal.stored) |stored| credential_renewal.free(alloc, stored);
        const newest = renewal.newest() orelse return false;
        // Per `deps.zig` `RefreshedGatewayCredential.gateway_team`, `null`
        // preserves the request's team (hosts that refuse team changes during
        // a request return `null`). Reject any non-null mismatch.
        if (newest.gateway_team) |team| if (!optionalBytesEqual(self.gateway_team, team)) {
            debug_trace.eventf("compaction", "credential_renewal_rejected", trace_ctx, "reason=team_mismatch", .{});
            credential_renewal.free(alloc, newest);
            return false;
        };
        self.renewed = .{ .credential = newest, .mode = if (renewal.forced != null) .force else .reload };
        self.api_key = newest.token;
        if (newest.gateway_team) |team| self.gateway_team = team;
        const token_changed = newest.token.len > 0 and !std.mem.eql(u8, newest.token, rejected);
        return renewal.resend and token_changed;
    }

    fn send(context: *anyopaque, alloc: Allocator, call: compactor.Call) compactor.CallError!compactor.Reply {
        const self: *CompactorCaller = @ptrCast(@alignCast(context));
        const own = std.mem.eql(u8, call.model, self.model);
        // Only the conversation's own model reads it; the request is built
        // for that model.
        var conversation: ?agent_stream_provider.RequestData = null;
        if (call.after_conversation) {
            if (!own or self.conversation == null) return .{ .failed = .{ .reason = .provider, .detail = try alloc.dupe(u8, "kind=no_conversation") } };
            conversation = self.conversation;
        }
        // After the conversation, the agent's own options, reasoning too: the
        // provider reuses its cache only for the same settings. Another model
        // keeps the user's provider routing but none of the options chosen
        // for this one.
        var options: model_capabilities.ResolvedProviderOptions = if (conversation) |sent| sent.provider_options else if (own) self.provider_options else .{
            .prompt_caching = self.provider_options.prompt_caching,
            .provider_order = self.provider_options.provider_order,
            .provider_strict = self.provider_options.provider_strict,
        };
        if (conversation == null) options.reasoning = call.reasoning;
        options.ultrafast = false;
        var receipt: ?session_usage.Receipt = null;
        var stopped_receipt: ?session_usage.Receipt = null;
        defer if (receipt) |*settled| self.noteReceipt(settled) else if (stopped_receipt) |*stopped| self.noteStoppedReceipt(stopped);
        var outcome = try self.completeCall(alloc, call, conversation, options, &receipt, &stopped_receipt);
        // Another fx process may have renewed the sign-in since the compaction
        // read it: one more send with the renewed credential.
        if (outcome == .failed and outcome.failed.unauthorized) {
            const rejected_key = try alloc.dupe(u8, self.api_key);
            defer secret.zeroAndFree(alloc, rejected_key);
            if (try self.renewCredential(call.trace_ctx, outcome.failed.renews_credential_on_replay)) {
                alloc.free(outcome.failed.detail);
                receipt = null;
                stopped_receipt = null;
                if (rejected_key.len > 0) secret.setActiveHostManagedTokenFor(@intFromPtr(&rejected_key), rejected_key);
                defer secret.clearActiveHostManagedTokenFor(@intFromPtr(&rejected_key));
                outcome = try self.completeCall(alloc, call, conversation, options, &receipt, &stopped_receipt);
            }
        }
        const usage: types.Usage = if (receipt) |settled| settled.usage else .{};
        compactor.traceLog(false, "compaction model call model={s} after_conversation={} input_tokens={any} cache_read_tokens={any} cache_write_tokens={any} output_tokens={any}", .{
            call.model,               call.after_conversation, usage.input_tokens, usage.cache_read_tokens,
            usage.cache_write_tokens, usage.output_tokens,
        });
        return switch (outcome) {
            .text => |text| .{ .text = text },
            .failed => |failure| .{ .failed = .{
                .reason = if (failure.context_overflow) .overflow else if (failure.unauthorized) .unauthorized else switch (failure.reason) {
                    .transport => .transport,
                    .provider => .provider,
                    .tool_call => .tool_call,
                    .incomplete => .incomplete,
                    .truncated => .truncated,
                },
                .detail = failure.detail,
                .offline = failure.offline,
            } },
        };
    }
};

test "a compactor request after the conversation sends it unchanged, then the request" {
    const testing = std.testing;
    const Fake = struct {
        instruction: []const u8 = "",
        instructions: usize = 0,
        messages: usize = 0,
        last_message: []const u8 = "",
        tools: usize = 0,
        tool_choice: types.ToolChoice = .required,
        reasoning: ?types.ReasoningEffort = null,
        ultrafast: bool = true,

        fn stream(raw: ?*anyopaque, alloc: Allocator, request: agent_stream_provider.ModelRequest) !runtime_gateway_step.StreamResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try request.admission.admit();
            self.reasoning = request.provider_options.reasoning;
            self.ultrafast = request.provider_options.ultrafast;
            self.instructions = request.instructions.len;
            self.instruction = request.instructions[0].content.?;
            self.messages = request.messages.len;
            self.last_message = request.messages[request.messages.len - 1].content.?;
            self.tools = request.tools.advertised_names.len;
            self.tool_choice = request.tool_choice;
            return .{ .completed = .{
                .completion = .{ .content = try alloc.dupe(u8, "notes"), .finish_reason = .stop },
                .ownership = .owned,
            } };
        }

        fn capabilities(_: *anyopaque, _: []const u8) model_capabilities.Capabilities {
            return .{};
        }
    };
    var fake: Fake = .{};
    const instructions = [_]types.ChatMessage{.{ .role = .system, .content = "the agent's instructions" }};
    const history = [_]types.ChatMessage{ .{ .role = .user, .content = "fix the build" }, .{ .role = .assistant, .content = "Fixed." } };
    var summary_model: CompactorCaller = .{
        .stream_provider = .{ .context = &fake, .stream_fn = Fake.stream },
        .provider = .gateway,
        .model = "m",
        .api_key = "fixture-key",
        .retry_count = 1,
        .capabilities_context = &fake,
        .capabilities_fn = Fake.capabilities,
        .provider_options = .{ .ultrafast = true },
        .conversation = .{ .model = "m", .instructions = &instructions, .messages = &history, .tools = .{ .advertised_names = &.{"shell"} }, .tool_choice = .auto, .provider_options = .{ .reasoning = types.ReasoningEffort.literal("high"), .ultrafast = true } },
    };
    const caller = summary_model.caller();
    try testing.expect(caller.sends_after_conversation);
    var cancel = std.atomic.Value(bool).init(false);
    var call: compactor.Call = .{ .model = "m", .reasoning = types.ReasoningEffort.literal("none"), .system = "the compactor's instructions", .user = "write the notes", .after_conversation = true, .max_bytes = 1024, .cancel_flag = &cancel, .trace_ctx = .{} };

    const after = try caller.vtable.send(caller.context, testing.allocator, call);
    defer testing.allocator.free(after.text);
    try testing.expectEqualStrings("notes", after.text);
    try testing.expectEqualStrings("the agent's instructions", fake.instruction);
    try testing.expectEqual(@as(usize, 3), fake.messages);
    try testing.expectEqualStrings("write the notes", fake.last_message);
    try testing.expectEqual(@as(usize, 1), fake.tools);
    try testing.expectEqual(types.ToolChoice.auto, fake.tool_choice);
    try testing.expect(!fake.ultrafast);
    // The provider reuses its cache only for the agent's own reasoning.
    try testing.expect(fake.reasoning.?.eql(types.ReasoningEffort.literal("high")));

    // Without it, one system message and one user message, no tools, at the
    // reasoning asked for.
    call.after_conversation = false;
    const alone = try caller.vtable.send(caller.context, testing.allocator, call);
    defer testing.allocator.free(alone.text);
    try testing.expectEqualStrings("the compactor's instructions", fake.instruction);
    try testing.expectEqual(@as(usize, 1), fake.messages);
    try testing.expectEqual(@as(usize, 0), fake.tools);
    try testing.expectEqual(types.ToolChoice.none, fake.tool_choice);
    try testing.expect(!fake.ultrafast);
    try testing.expect(fake.reasoning.?.eql(types.ReasoningEffort.literal("none")));

    // Another model never reads the conversation.
    call.after_conversation = true;
    call.model = "other";
    const other = try caller.vtable.send(caller.context, testing.allocator, call);
    defer testing.allocator.free(other.failed.detail);
    try testing.expect(other.failed.reason == .provider);
}

test "a compaction for the first step of the person's turn is sent as that turn's request, and any other is not" {
    const testing = std.testing;
    const Fake = struct {
        starts_user_turn: ?bool = null,
        purpose: ?observation.ModelPurpose = null,

        fn stream(raw: ?*anyopaque, alloc: Allocator, request: agent_stream_provider.ModelRequest) !runtime_gateway_step.StreamResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try request.admission.admit();
            self.starts_user_turn = request.starts_user_turn;
            self.purpose = request.purpose;
            return .{ .completed = .{
                .completion = .{ .content = try alloc.dupe(u8, "notes"), .finish_reason = .stop },
                .ownership = .owned,
            } };
        }

        fn capabilities(_: *anyopaque, _: []const u8) model_capabilities.Capabilities {
            return .{};
        }
    };
    for ([_]bool{ true, false }) |starts_user_turn| {
        var fake: Fake = .{};
        var summary_model: CompactorCaller = .{
            .stream_provider = .{ .context = &fake, .stream_fn = Fake.stream },
            .provider = .gateway,
            .model = "m",
            .api_key = "fixture-key",
            .retry_count = 1,
            .capabilities_context = &fake,
            .capabilities_fn = Fake.capabilities,
            .starts_user_turn = starts_user_turn,
        };
        const caller = summary_model.caller();
        var cancel = std.atomic.Value(bool).init(false);
        const call: compactor.Call = .{ .model = "m", .reasoning = types.ReasoningEffort.literal("none"), .system = "the compactor's instructions", .user = "write the notes", .after_conversation = false, .max_bytes = 1024, .cancel_flag = &cancel, .trace_ctx = .{} };
        const reply = try caller.vtable.send(caller.context, testing.allocator, call);
        defer testing.allocator.free(reply.text);
        try testing.expectEqual(@as(?bool, starts_user_turn), fake.starts_user_turn);
        try testing.expectEqual(@as(?observation.ModelPurpose, .compaction), fake.purpose);
    }
}

test "a compactor reply that came back whole stands after a cancel, and a cut one is cancelled" {
    const testing = std.testing;
    const Fake = struct {
        whole: bool,

        fn stream(raw: ?*anyopaque, alloc: Allocator, request: agent_stream_provider.ModelRequest) !runtime_gateway_step.StreamResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try request.admission.admit();
            // The person cancels while the reply ends.
            request.cancel_flag.store(true, .seq_cst);
            return .{ .completed = .{
                .completion = .{
                    .content = try alloc.dupe(u8, "notes"),
                    .finish_reason = if (self.whole) .stop else null,
                    .provider_state_json = try alloc.dupe(u8, "[{\"type\":\"text\"}]"),
                },
                .ownership = .owned,
            } };
        }

        fn capabilities(_: *anyopaque, _: []const u8) model_capabilities.Capabilities {
            return .{};
        }

        fn providerCompaction(_: []const u8) ?model_capabilities.ProviderCompaction {
            return .anthropic;
        }

        fn holdsBlock(_: Allocator, _: model_capabilities.ProviderCompaction, _: []const u8, _: []const u8) bool {
            return true;
        }
    };
    const instructions = [_]types.ChatMessage{.{ .role = .system, .content = "the agent's instructions" }};
    const history = [_]types.ChatMessage{ .{ .role = .user, .content = "fix the build" }, .{ .role = .assistant, .content = "Fixed." } };
    for ([_]bool{ true, false }) |whole| {
        var fake: Fake = .{ .whole = whole };
        var summary_model: CompactorCaller = .{
            .stream_provider = .{
                .context = &fake,
                .stream_fn = Fake.stream,
                .provider_compaction_fn = Fake.providerCompaction,
                .holds_compaction_block_fn = Fake.holdsBlock,
            },
            .provider = .gateway,
            .model = "m",
            .api_key = "fixture-key",
            .retry_count = 0,
            .capabilities_context = &fake,
            .capabilities_fn = Fake.capabilities,
            .conversation = .{ .model = "m", .instructions = &instructions, .messages = &history, .tools = .{ .advertised_names = &.{"shell"} }, .tool_choice = .auto, .provider_options = .{} },
        };
        defer summary_model.deinit();
        const caller = summary_model.caller();

        var cancel = std.atomic.Value(bool).init(false);
        const call: compactor.Call = .{ .model = "m", .reasoning = types.ReasoningEffort.literal("none"), .system = "s", .user = "write the notes", .max_bytes = 1024, .cancel_flag = &cancel, .trace_ctx = .{} };
        if (whole) {
            const reply = try caller.vtable.send(caller.context, testing.allocator, call);
            defer testing.allocator.free(reply.text);
            try testing.expectEqualStrings("notes", reply.text);
        } else {
            try testing.expectError(error.Cancelled, caller.vtable.send(caller.context, testing.allocator, call));
        }

        cancel.store(false, .seq_cst);
        const provider_call: compactor.ProviderCall = .{ .older = null, .cancel_flag = &cancel, .trace_ctx = .{} };
        if (whole) {
            const reply = try caller.vtable.compact_with_provider.?(caller.context, testing.allocator, provider_call);
            const block = reply.block;
            defer {
                testing.allocator.free(block.provider);
                testing.allocator.free(block.text);
                testing.allocator.free(block.parts_json);
            }
            try testing.expectEqualStrings("notes", block.text);
        } else {
            try testing.expectError(error.Cancelled, caller.vtable.compact_with_provider.?(caller.context, testing.allocator, provider_call));
        }
    }
}

test "a compactor request carries host-managed authority without secret bytes and the host's pulse" {
    const testing = std.testing;
    const Fake = struct {
        credential_source: ?types.CredentialSource = null,
        secret: ?[]const u8 = null,

        fn stream(raw: ?*anyopaque, alloc: Allocator, request: agent_stream_provider.ModelRequest) !runtime_gateway_step.StreamResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try request.admission.admit();
            if (request.cooperative_pulse) |pulse| try pulse.pulse();
            self.credential_source = request.credential.credentialSource();
            self.secret = request.credential.secret();
            return .{ .completed = .{
                .completion = .{ .content = try alloc.dupe(u8, "notes"), .finish_reason = .stop },
                .ownership = .owned,
            } };
        }

        fn capabilities(_: *anyopaque, _: []const u8) model_capabilities.Capabilities {
            return .{};
        }
    };
    const Pulse = struct {
        calls: usize = 0,

        fn run(raw: *anyopaque) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
        }
    };
    var fake: Fake = .{};
    var pulse: Pulse = .{};
    var summary_model: CompactorCaller = .{
        .stream_provider = .{ .context = &fake, .stream_fn = Fake.stream },
        .cooperative_transport_pulse = .{ .ctx = &pulse, .run = Pulse.run },
        .provider = .gateway,
        .model = "m",
        .api_key = "",
        .credential_source = .host_managed,
        .retry_count = 0,
        .capabilities_context = &fake,
        .capabilities_fn = Fake.capabilities,
    };
    const caller = summary_model.caller();
    try testing.expectEqual(types.CredentialSource.host_managed, caller.credential_source.?);
    var cancel = std.atomic.Value(bool).init(false);
    var call: compactor.Call = .{ .model = "m", .reasoning = types.ReasoningEffort.literal("none"), .system = "s", .user = "u", .max_bytes = 1024, .cancel_flag = &cancel, .trace_ctx = .{} };
    // The conversation's model and the fallback model alike.
    for ([_][]const u8{ "m", "other" }, 1..) |model, calls| {
        call.model = model;
        fake.credential_source = null;
        fake.secret = "unset";
        const reply = try caller.vtable.send(caller.context, testing.allocator, call);
        defer testing.allocator.free(reply.text);
        try testing.expectEqual(types.CredentialSource.host_managed, fake.credential_source.?);
        try testing.expect(fake.secret == null);
        try testing.expectEqual(calls, pulse.calls);
    }
}

test "a compaction request rejected with 401 is sent once more with the sign-in renewed as for an agent turn" {
    const testing = std.testing;
    const support = @import("tests/support.zig");
    const Fake = struct {
        sends: usize = 0,
        last_key: [32]u8 = undefined,
        last_key_len: usize = 0,
        reject_all: bool = false,

        fn stream(raw: ?*anyopaque, alloc: Allocator, request: agent_stream_provider.ModelRequest) !runtime_gateway_step.StreamResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try request.admission.admit();
            const key = request.credential.secret().?;
            @memcpy(self.last_key[0..key.len], key);
            self.last_key_len = key.len;
            self.sends += 1;
            if (self.reject_all or std.mem.eql(u8, key, "launch-key")) return .{ .failed = .{
                .kind = .unauthorized,
                .http_status = .unauthorized,
                .detail = try alloc.dupe(u8, "{\"error\":\"expired\"}"),
                .ownership = .owned,
            } };
            return .{ .completed = .{
                .completion = .{ .content = try alloc.dupe(u8, "notes"), .finish_reason = .stop },
                .ownership = .owned,
            } };
        }

        fn lastKey(self: *const @This()) []const u8 {
            return self.last_key[0..self.last_key_len];
        }

        fn capabilities(_: *anyopaque, _: []const u8) model_capabilities.Capabilities {
            return .{};
        }
    };
    const Case = struct {
        tokens: []const []const u8,
        modes: []const runtime_deps.CredentialRefreshMode,
        sends: usize,
        renewed: ?[]const u8,
        /// The credential the caller holds after the send, its own copy.
        kept: ?[]const u8 = null,
    };
    const cases = [_]Case{
        // Another fx renewed the sign-in: its stored token, and no refresh.
        .{ .tokens = &.{"stored-key"}, .modes = &.{.reload}, .sends = 2, .renewed = "stored-key" },
        // The store still holds the rejected token: one forced refresh.
        .{ .tokens = &.{ "launch-key", "forced-key" }, .modes = &.{ .reload, .force }, .sends = 2, .renewed = "forced-key" },
        // Nothing to renew to: the 401 stands after one send.
        .{ .tokens = &.{}, .modes = &.{.reload}, .sends = 1, .renewed = null },
        // The store holds the rejected token and the forced refresh gives
        // nothing: the 401 stands, and the caller keeps its own copy of the
        // stored token, since the host's reload can free the one it borrowed.
        .{ .tokens = &.{"launch-key"}, .modes = &.{ .reload, .force }, .sends = 1, .renewed = null, .kept = "launch-key" },
    };
    var cancel = std.atomic.Value(bool).init(false);
    const call: compactor.Call = .{ .model = "m", .reasoning = types.ReasoningEffort.literal("none"), .system = "s", .user = "u", .max_bytes = 1024, .cancel_flag = &cancel, .trace_ctx = .{} };
    for (cases) |case| {
        var fake: Fake = .{};
        var hooks = support.FakeAgentRuntimeDeps.init(testing.allocator);
        defer hooks.deinit();
        hooks.credential_refresh_tokens = case.tokens;
        const deps = hooks.deps();
        var summary_model: CompactorCaller = .{
            .stream_provider = .{ .context = &fake, .stream_fn = Fake.stream },
            .provider = .gateway,
            .model = "m",
            .api_key = "launch-key",
            .credential_source = .fx_login,
            .retry_count = 0,
            .capabilities_context = &fake,
            .capabilities_fn = Fake.capabilities,
            .renewal_deps = &deps,
        };
        defer summary_model.deinit();
        const caller = summary_model.caller();

        const reply = try caller.vtable.send(caller.context, testing.allocator, call);
        try testing.expectEqual(case.sends, fake.sends);
        try testing.expectEqualSlices(runtime_deps.CredentialRefreshMode, case.modes, hooks.credential_refresh_modes.items);
        if (case.renewed) |key| {
            defer testing.allocator.free(reply.text);
            try testing.expectEqualStrings("notes", reply.text);
            try testing.expectEqualStrings(key, fake.lastKey());
        } else {
            defer testing.allocator.free(reply.failed.detail);
            try testing.expect(reply.failed.reason == .unauthorized);
        }
        if (case.kept) |key| {
            const kept = summary_model.renewed.?;
            try testing.expectEqual(runtime_deps.CredentialRefreshMode.reload, kept.mode);
            try testing.expectEqualStrings(key, kept.credential.token);
            try testing.expectEqual(kept.credential.token.ptr, summary_model.api_key.ptr);
        }
    }

    // A compaction renews once: a later 401 is not renewed again.
    var fake: Fake = .{ .reject_all = true };
    var hooks = support.FakeAgentRuntimeDeps.init(testing.allocator);
    defer hooks.deinit();
    hooks.credential_refresh_tokens = &.{ "stored-key", "another-key" };
    const deps = hooks.deps();
    var summary_model: CompactorCaller = .{
        .stream_provider = .{ .context = &fake, .stream_fn = Fake.stream },
        .provider = .gateway,
        .model = "m",
        .api_key = "launch-key",
        .credential_source = .fx_login,
        .retry_count = 0,
        .capabilities_context = &fake,
        .capabilities_fn = Fake.capabilities,
        .renewal_deps = &deps,
    };
    defer summary_model.deinit();
    const caller = summary_model.caller();
    for (0..2) |_| {
        const reply = try caller.vtable.send(caller.context, testing.allocator, call);
        testing.allocator.free(reply.failed.detail);
    }
    try testing.expectEqual(@as(usize, 3), fake.sends);
    try testing.expectEqualSlices(runtime_deps.CredentialRefreshMode, &.{.reload}, hooks.credential_refresh_modes.items);
}

test "a provider compaction request rejected with 401 is sent once more with the sign-in renewed" {
    const testing = std.testing;
    const support = @import("tests/support.zig");
    const Fake = struct {
        sends: usize = 0,
        last_key: [32]u8 = undefined,
        last_key_len: usize = 0,

        fn stream(raw: ?*anyopaque, alloc: Allocator, request: agent_stream_provider.ModelRequest) !runtime_gateway_step.StreamResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try request.admission.admit();
            const key = request.credential.secret().?;
            @memcpy(self.last_key[0..key.len], key);
            self.last_key_len = key.len;
            self.sends += 1;
            if (std.mem.eql(u8, key, "launch-key")) return .{ .failed = .{
                .kind = .unauthorized,
                .http_status = .unauthorized,
                .detail = try alloc.dupe(u8, "{\"error\":\"expired\"}"),
                .ownership = .owned,
            } };
            return .{ .completed = .{
                .completion = .{
                    .content = try alloc.dupe(u8, "block summary"),
                    .finish_reason = .stop,
                    .provider_state_json = try alloc.dupe(u8, "[{\"type\":\"text\"}]"),
                },
                .ownership = .owned,
            } };
        }

        fn capabilities(_: *anyopaque, _: []const u8) model_capabilities.Capabilities {
            return .{};
        }

        fn providerCompaction(_: []const u8) ?model_capabilities.ProviderCompaction {
            return .anthropic;
        }

        fn holdsBlock(_: Allocator, _: model_capabilities.ProviderCompaction, _: []const u8, _: []const u8) bool {
            return true;
        }
    };
    const Case = struct { tokens: []const []const u8, sends: usize, block: bool };
    const cases = [_]Case{
        // Another fx renewed the sign-in: the block comes back on its token.
        .{ .tokens = &.{"stored-key"}, .sends = 2, .block = true },
        // Nothing to renew to: the 401 stands, and fx writes its own summary.
        .{ .tokens = &.{}, .sends = 1, .block = false },
    };
    const instructions = [_]types.ChatMessage{.{ .role = .system, .content = "the agent's instructions" }};
    const history = [_]types.ChatMessage{ .{ .role = .user, .content = "fix the build" }, .{ .role = .assistant, .content = "Fixed." } };
    var cancel = std.atomic.Value(bool).init(false);
    for (cases) |case| {
        var fake: Fake = .{};
        var hooks = support.FakeAgentRuntimeDeps.init(testing.allocator);
        defer hooks.deinit();
        hooks.credential_refresh_tokens = case.tokens;
        const deps = hooks.deps();
        var summary_model: CompactorCaller = .{
            .stream_provider = .{
                .context = &fake,
                .stream_fn = Fake.stream,
                .provider_compaction_fn = Fake.providerCompaction,
                .holds_compaction_block_fn = Fake.holdsBlock,
            },
            .provider = .gateway,
            .model = "m",
            .api_key = "launch-key",
            .credential_source = .fx_login,
            .retry_count = 0,
            .capabilities_context = &fake,
            .capabilities_fn = Fake.capabilities,
            .renewal_deps = &deps,
            .conversation = .{ .model = "m", .instructions = &instructions, .messages = &history, .tools = .{ .advertised_names = &.{"shell"} }, .tool_choice = .auto, .provider_options = .{} },
        };
        defer summary_model.deinit();
        const caller = summary_model.caller();
        const reply = try caller.vtable.compact_with_provider.?(caller.context, testing.allocator, .{ .older = null, .cancel_flag = &cancel, .trace_ctx = .{} });
        try testing.expectEqual(case.sends, fake.sends);
        switch (reply) {
            .block => |block| {
                defer {
                    testing.allocator.free(block.provider);
                    testing.allocator.free(block.text);
                    testing.allocator.free(block.parts_json);
                }
                try testing.expect(case.block);
                try testing.expectEqualStrings("block summary", block.text);
                try testing.expectEqualStrings("stored-key", fake.last_key[0..fake.last_key_len]);
            },
            .failed => |failure| {
                defer testing.allocator.free(failure.detail);
                try testing.expect(!case.block);
                try testing.expectEqual(compactor.FailureReason.unauthorized, failure.reason);
                try testing.expectEqualStrings("kind=unauthorized", failure.detail);
            },
        }
    }
}

test "a provider compaction request whose effort updates a fallback refuses goes again once without them, with the same reasoning (D106)" {
    const testing = std.testing;
    const refusal =
        \\{"error":{"message":"Configuration updates are only supported by GPT-6 and later models","type":"AI_UnsupportedFunctionalityError","param":{"functionality":"Message-level reasoningEffortUpdate"}}}
    ;
    const Fake = struct {
        refuses_all: bool,
        sends: usize = 0,
        with_updates: [3]bool = @splat(false),
        reasoning: [3]?types.ReasoningEffort = @splat(null),

        fn stream(raw: ?*anyopaque, alloc: Allocator, request: agent_stream_provider.ModelRequest) !runtime_gateway_step.StreamResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try request.admission.admit();
            self.with_updates[self.sends] = request.provider_options.effort_updates != null;
            self.reasoning[self.sends] = request.provider_options.reasoning;
            self.sends += 1;
            if (self.refuses_all or request.provider_options.effort_updates != null) return .{ .failed = .{
                .kind = .invalid_request,
                .http_status = .bad_request,
                .detail = try alloc.dupe(u8, refusal),
                .ownership = .owned,
            } };
            return .{ .completed = .{
                .completion = .{
                    .content = try alloc.dupe(u8, "block summary"),
                    .finish_reason = .stop,
                    .provider_state_json = try alloc.dupe(u8, "[{\"type\":\"text\"}]"),
                },
                .ownership = .owned,
            } };
        }

        fn capabilities(_: *anyopaque, _: []const u8) model_capabilities.Capabilities {
            return .{};
        }

        fn providerCompaction(_: []const u8) ?model_capabilities.ProviderCompaction {
            return .openai;
        }

        fn holdsBlock(_: Allocator, _: model_capabilities.ProviderCompaction, _: []const u8, _: []const u8) bool {
            return true;
        }
    };
    const effort = types.ReasoningEffort.literal;
    const listed = [_]types.ReasoningEffort{ effort("low"), effort("high") };
    const anchored: model_capabilities.ResolvedProviderOptions = .{ .reasoning = effort("high"), .effort_updates = .{ .listed = .fromSlice(&listed) } };
    const Case = struct { options: model_capabilities.ResolvedProviderOptions, refuses_all: bool, sends: usize, block: bool };
    const cases = [_]Case{
        // The request carried an update: once more without it, and the block.
        .{ .options = anchored, .refuses_all = false, .sends = 2, .block = true },
        // The request carried none: no second send, fx writes its own summary.
        .{ .options = .{ .reasoning = effort("high") }, .refuses_all = true, .sends = 1, .block = false },
        // The send without updates fails too: no third send.
        .{ .options = anchored, .refuses_all = true, .sends = 2, .block = false },
    };
    const instructions = [_]types.ChatMessage{.{ .role = .system, .content = "the agent's instructions" }};
    const history = [_]types.ChatMessage{
        .{ .role = .user, .content = "fix the build" },
        .{ .role = .assistant, .content = "Fixed." },
        .{ .role = .user, .content = "now quickly", .effort_update = effort("low") },
        .{ .role = .assistant, .content = "Done." },
    };
    var cancel = std.atomic.Value(bool).init(false);
    for (cases) |case| {
        var fake: Fake = .{ .refuses_all = case.refuses_all };
        var summary_model: CompactorCaller = .{
            .stream_provider = .{
                .context = &fake,
                .stream_fn = Fake.stream,
                .provider_compaction_fn = Fake.providerCompaction,
                .holds_compaction_block_fn = Fake.holdsBlock,
            },
            .provider = .gateway,
            .model = "openai/gpt-6.1-sol",
            .api_key = "key",
            .retry_count = 0,
            .capabilities_context = &fake,
            .capabilities_fn = Fake.capabilities,
            .conversation = .{ .model = "openai/gpt-6.1-sol", .instructions = &instructions, .messages = &history, .tools = .{ .advertised_names = &.{"shell"} }, .tool_choice = .auto, .provider_options = case.options },
        };
        defer summary_model.deinit();
        const caller = summary_model.caller();
        const reply = try caller.vtable.compact_with_provider.?(caller.context, testing.allocator, .{ .older = null, .cancel_flag = &cancel, .trace_ctx = .{} });
        try testing.expectEqual(case.sends, fake.sends);
        if (case.sends == 2) {
            // The second send leaves the updates out and names the same
            // reasoning, the anchor the block then saves.
            try testing.expect(fake.with_updates[0] and !fake.with_updates[1]);
            try testing.expect(fake.reasoning[1].?.eql(effort("high")));
        }
        switch (reply) {
            .block => |block| {
                defer {
                    testing.allocator.free(block.provider);
                    testing.allocator.free(block.text);
                    testing.allocator.free(block.parts_json);
                }
                try testing.expect(case.block);
                try testing.expectEqualStrings("block summary", block.text);
            },
            .failed => |failure| {
                defer testing.allocator.free(failure.detail);
                try testing.expect(!case.block);
                try testing.expectEqualStrings("kind=invalid_request", failure.detail);
            },
        }
    }
}

test "a provider compaction refused as too long reads as overflow, and any other refusal as the provider's" {
    const testing = std.testing;
    const Fake = struct {
        kind: agent_stream_provider.FailureKind,
        detail: []const u8,

        fn stream(raw: ?*anyopaque, alloc: Allocator, request: agent_stream_provider.ModelRequest) !runtime_gateway_step.StreamResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try request.admission.admit();
            return .{ .failed = .{ .kind = self.kind, .detail = try alloc.dupe(u8, self.detail), .ownership = .owned } };
        }

        fn capabilities(_: *anyopaque, _: []const u8) model_capabilities.Capabilities {
            return .{};
        }

        fn providerCompaction(_: []const u8) ?model_capabilities.ProviderCompaction {
            return .openai;
        }
    };
    const Case = struct { kind: agent_stream_provider.FailureKind, detail: []const u8, reason: compactor.FailureReason };
    const cases = [_]Case{
        .{ .kind = .request_too_large, .detail = "request entity too large", .reason = .overflow },
        .{ .kind = .invalid_request, .detail = "{\"error\":{\"code\":\"context_length_exceeded\"}}", .reason = .overflow },
        .{ .kind = .invalid_request, .detail = "{\"error\":{\"message\":\"bad input\"}}", .reason = .provider },
        .{ .kind = .server_error, .detail = "upstream failed", .reason = .provider },
    };
    const instructions = [_]types.ChatMessage{.{ .role = .system, .content = "the agent's instructions" }};
    const history = [_]types.ChatMessage{ .{ .role = .user, .content = "fix the build" }, .{ .role = .assistant, .content = "Fixed." } };
    var cancel = std.atomic.Value(bool).init(false);
    for (cases) |case| {
        var fake: Fake = .{ .kind = case.kind, .detail = case.detail };
        var summary_model: CompactorCaller = .{
            .stream_provider = .{ .context = &fake, .stream_fn = Fake.stream, .provider_compaction_fn = Fake.providerCompaction },
            .provider = .gateway,
            .model = "openai/gpt-6.3-astra",
            .api_key = "key",
            .retry_count = 0,
            .capabilities_context = &fake,
            .capabilities_fn = Fake.capabilities,
            .conversation = .{ .model = "openai/gpt-6.3-astra", .instructions = &instructions, .messages = &history, .tools = .{ .advertised_names = &.{"shell"} }, .tool_choice = .auto, .provider_options = .{} },
        };
        defer summary_model.deinit();
        const caller = summary_model.caller();
        const reply = try caller.vtable.compact_with_provider.?(caller.context, testing.allocator, .{ .older = null, .cancel_flag = &cancel, .trace_ctx = .{} });
        switch (reply) {
            .block => |block| {
                testing.allocator.free(block.provider);
                testing.allocator.free(block.text);
                testing.allocator.free(block.parts_json);
                return error.TestUnexpectedResult;
            },
            .failed => |failure| {
                defer testing.allocator.free(failure.detail);
                try testing.expectEqual(case.reason, failure.reason);
            },
        }
    }
}

test "a summary refused with no cause reads as overflow only when it outgrew what the model took and its window is unknown" {
    const testing = std.testing;
    const Fake = struct {
        window: ?u32,

        fn stream(_: ?*anyopaque, alloc: Allocator, request: agent_stream_provider.ModelRequest) !runtime_gateway_step.StreamResult {
            try request.admission.admit();
            return .{ .failed = .{ .kind = .invalid_request, .detail = try alloc.dupe(u8, "{\"error\":{\"message\":\"Bad Request\"}}"), .ownership = .owned } };
        }

        fn capabilities(raw: *anyopaque, _: []const u8) model_capabilities.Capabilities {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return .{ .context_window = self.window };
        }
    };
    const summary_text = text_utils.repeat("turn ", 2_000);
    const Case = struct { name: []const u8, window: ?u32 = null, last_taken_bytes: ?usize = 1_000, model: []const u8 = "private/model", reason: compactor.FailureReason };
    const cases = [_]Case{
        .{ .name = "outgrew what the model took", .reason = .overflow },
        .{ .name = "no larger than what the model took", .last_taken_bytes = 1_000_000, .reason = .provider },
        .{ .name = "nothing known to have worked", .last_taken_bytes = null, .reason = .provider },
        .{ .name = "known context window", .window = 1_000_000, .reason = .provider },
        .{ .name = "another model's summary", .model = "other/model", .reason = .provider },
    };
    var cancel = std.atomic.Value(bool).init(false);
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        var fake: Fake = .{ .window = case.window };
        var summary_model: CompactorCaller = .{
            .stream_provider = .{ .context = null, .stream_fn = Fake.stream },
            .provider = .gateway,
            .model = "private/model",
            .api_key = "key",
            .retry_count = 0,
            .capabilities_context = &fake,
            .capabilities_fn = Fake.capabilities,
            .last_taken_bytes = case.last_taken_bytes,
        };
        defer summary_model.deinit();
        const caller = summary_model.caller();
        const reply = try caller.vtable.send(caller.context, testing.allocator, .{
            .model = case.model,
            .reasoning = null,
            .system = "Summarize.",
            .user = summary_text,
            .max_bytes = 1024,
            .cancel_flag = &cancel,
            .trace_ctx = .{},
        });
        switch (reply) {
            .text => |text| {
                testing.allocator.free(text);
                return error.TestUnexpectedResult;
            },
            .failed => |failure| {
                defer testing.allocator.free(failure.detail);
                try testing.expectEqual(case.reason, failure.reason);
            },
        }
    }
}

test "a provider compaction sends the request's own messages for the compacted turns, with a folder's rules joined to its tool result" {
    const testing = std.testing;
    const Fake = struct {
        sent: [8]types.ChatMessage = undefined,
        sent_len: usize = 0,

        fn stream(raw: ?*anyopaque, alloc: Allocator, request: agent_stream_provider.ModelRequest) !runtime_gateway_step.StreamResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try request.admission.admit();
            self.sent_len = request.messages.len;
            @memcpy(self.sent[0..request.messages.len], request.messages);
            return .{ .completed = .{
                .completion = .{
                    .finish_reason = .stop,
                    .provider_state_json = try alloc.dupe(u8, "[{\"type\":\"custom\"}]"),
                },
                .ownership = .owned,
            } };
        }

        fn capabilities(_: *anyopaque, _: []const u8) model_capabilities.Capabilities {
            return .{};
        }

        fn providerCompaction(_: []const u8) ?model_capabilities.ProviderCompaction {
            return .openai;
        }

        fn holdsBlock(_: Allocator, _: model_capabilities.ProviderCompaction, _: []const u8, _: []const u8) bool {
            return true;
        }
    };
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const read = [_]types.ToolCall{.{ .id = "call_1", .name = "read_file", .arguments_json = "{\"path\":\"sub/notes.txt\"}" }};
    var source = [_]types.ChatMessage{
        .{ .role = .user, .content = "read the notes" },
        .{ .role = .assistant, .tool_calls = &read },
        .{ .role = .tool, .content = "notes", .tool_call_id = "call_1" },
        .{ .role = .system, .content = "<scoped-rules>Keep files short.</scoped-rules>", .context_note = true },
        .{ .role = .assistant, .content = "Read." },
        .{ .role = .user, .content = "continue" },
    };
    for (&source, 0..) |*message, index| message.request_source = @intCast(index);
    const sent = try agent_stream_provider.carryContextNotes(arena, &source);
    try testing.expectEqual(source.len - 1, sent.len);
    const instructions = [_]types.ChatMessage{.{ .role = .system, .content = "the agent's instructions" }};
    var fake: Fake = .{};
    var summary_model: CompactorCaller = .{
        .stream_provider = .{
            .context = &fake,
            .stream_fn = Fake.stream,
            .provider_compaction_fn = Fake.providerCompaction,
            .holds_compaction_block_fn = Fake.holdsBlock,
        },
        .provider = .gateway,
        .model = "openai/gpt-6.3-astra",
        .api_key = "key",
        .retry_count = 0,
        .capabilities_context = &fake,
        .capabilities_fn = Fake.capabilities,
        .conversation = .{ .model = "openai/gpt-6.3-astra", .instructions = &instructions, .messages = sent, .tools = .{ .advertised_names = &.{"read_file"} }, .tool_choice = .auto, .provider_options = .{} },
        .conversation_source = &source,
    };
    defer summary_model.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    const caller = summary_model.caller();
    const reply = try caller.vtable.compact_with_provider.?(caller.context, testing.allocator, .{ .older = source[0..5], .cancel_flag = &cancel, .trace_ctx = .{} });
    switch (reply) {
        .block => |block| {
            testing.allocator.free(block.provider);
            testing.allocator.free(block.text);
            testing.allocator.free(block.parts_json);
        },
        .failed => |failure| {
            defer testing.allocator.free(failure.detail);
            std.debug.print("provider compaction failed: {s}\n", .{failure.detail});
            return error.TestUnexpectedResult;
        },
    }
    try testing.expectEqual(@as(usize, 4), fake.sent_len);
    try testing.expectEqualStrings("Read.", fake.sent[3].content.?);
    try testing.expect(std.mem.find(u8, fake.sent[2].content.?, "Keep files short.") != null);
}

test "the summary caller asks its route's stream which replies bind their reasoning, even one that writes no compaction block" {
    const testing = std.testing;
    const Host = struct {
        fn stream(_: ?*anyopaque, _: Allocator, _: agent_stream_provider.ModelRequest) anyerror!agent_stream_provider.Result {
            return error.UnexpectedRequest;
        }
        fn binds(model: []const u8) bool {
            return std.mem.eql(u8, model, "anthropic/claude-opus-5.5");
        }
        fn capabilities(_: *anyopaque, _: []const u8) model_capabilities.Capabilities {
            return .{};
        }
    };
    var unused: u8 = 0;
    var summary_model: CompactorCaller = .{
        .stream_provider = .{ .stream_fn = Host.stream, .binds_reasoning_fn = Host.binds },
        .provider = .gateway,
        .model = "anthropic/claude-opus-5.5",
        .api_key = "key",
        .retry_count = 0,
        .capabilities_context = &unused,
        .capabilities_fn = Host.capabilities,
    };
    defer summary_model.deinit();
    const caller = summary_model.caller();
    // The libfx host writes no compaction block, so the conversation's own
    // model does not bind as a caller, but its replies still bind.
    try testing.expect(!caller.bindsReasoning());
    try testing.expect(caller.modelBindsReasoning("anthropic/claude-opus-5.5"));
    try testing.expect(!caller.modelBindsReasoning("google/gemini-3-flash"));
    // Another route takes its own stream's answer, and a stream without one
    // counts no reply as bound.
    summary_model.provider = .codex;
    try testing.expect(summary_model.caller().modelBindsReasoning("anthropic/claude-opus-5.5"));
    summary_model.stream_provider.binds_reasoning_fn = null;
    try testing.expect(!summary_model.caller().modelBindsReasoning("anthropic/claude-opus-5.5"));
}

test "a stream provider that sets only its compaction policy counts the replies of the models it compacts as bound" {
    const testing = std.testing;
    const Policy = struct {
        fn stream(_: ?*anyopaque, _: Allocator, _: agent_stream_provider.ModelRequest) anyerror!agent_stream_provider.Result {
            return error.UnexpectedRequest;
        }
        fn compaction(model: []const u8) ?model_capabilities.ProviderCompaction {
            return if (std.mem.startsWith(u8, model, "anthropic/")) .anthropic else null;
        }
        fn capabilities(_: *anyopaque, _: []const u8) model_capabilities.Capabilities {
            return .{};
        }
    };
    var unused: u8 = 0;
    var summary_model: CompactorCaller = .{
        .stream_provider = .{ .stream_fn = Policy.stream, .provider_compaction_fn = Policy.compaction },
        .provider = .gateway,
        .model = "google/gemini-3-flash",
        .api_key = "key",
        .retry_count = 0,
        .capabilities_context = &unused,
        .capabilities_fn = Policy.capabilities,
    };
    defer summary_model.deinit();
    const caller = summary_model.caller();
    try testing.expect(caller.modelBindsReasoning("anthropic/claude-opus-5.5"));
    try testing.expect(!caller.modelBindsReasoning("google/gemini-3-flash"));
}

test "a failed request's detail masks a key the provider cut short" {
    const testing = std.testing;
    const Fake = struct {
        fn stream(_: ?*anyopaque, alloc: Allocator, request: agent_stream_provider.ModelRequest) !runtime_gateway_step.StreamResult {
            try request.admission.admit();
            return .{ .failed = .{ .kind = .server_error, .detail = try alloc.dupe(u8, "Key ghp_SplitSecret123456... was rejected."), .ownership = .owned } };
        }
    };
    var cancel = std.atomic.Value(bool).init(false);
    const outcome = try complete(testing.allocator, .{
        .stream_provider = .{ .context = null, .stream_fn = Fake.stream },
        .credential = .{ .direct = .{ .secret_bytes = "key" } },
        .model = "m",
        .retry_count = 0,
        .cancel_flag = &cancel,
        .max_bytes = 1024,
        .trace_ctx = .{},
        .system = "s",
        .user = "u",
    });
    defer testing.allocator.free(outcome.failed.detail);
    try testing.expect(std.mem.find(u8, outcome.failed.detail, "ghp_Sp") == null);
    try testing.expect(std.mem.find(u8, outcome.failed.detail, "[redacted]") != null);
}

test "a marked 401 in the compactor replays once without loading a stored credential" {
    const testing = std.testing;
    const support = @import("tests/support.zig");
    const Fake = struct {
        sends: usize = 0,
        reject_all: bool = false,

        fn stream(raw: ?*anyopaque, alloc: Allocator, request: agent_stream_provider.ModelRequest) !runtime_gateway_step.StreamResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try request.admission.admit();
            self.sends += 1;
            if (self.reject_all or self.sends == 1) {
                return .{ .failed = .{
                    .kind = .unauthorized,
                    .http_status = .unauthorized,
                    .detail = try alloc.dupe(u8, "{\"error\":\"expired\"}"),
                    .renews_credential_on_replay = true,
                    .ownership = .owned,
                } };
            }
            return .{ .completed = .{
                .completion = .{ .content = try alloc.dupe(u8, "notes"), .finish_reason = .stop },
                .ownership = .owned,
            } };
        }

        fn capabilities(_: *anyopaque, _: []const u8) model_capabilities.Capabilities {
            return .{};
        }
    };

    var cancel = std.atomic.Value(bool).init(false);
    const call: compactor.Call = .{
        .model = "m",
        .reasoning = types.ReasoningEffort.literal("none"),
        .system = "s",
        .user = "u",
        .max_bytes = 1024,
        .cancel_flag = &cancel,
        .trace_ctx = .{},
    };

    {
        var fake: Fake = .{};
        var hooks = support.FakeAgentRuntimeDeps.init(testing.allocator);
        defer hooks.deinit();
        const deps = hooks.deps();
        var summary_model: CompactorCaller = .{
            .stream_provider = .{ .context = &fake, .stream_fn = Fake.stream },
            .provider = model_provider.parse("local").?,
            .model = "m",
            .api_key = "",
            .credential_source = .configured,
            .retry_count = 0,
            .capabilities_context = &fake,
            .capabilities_fn = Fake.capabilities,
            .renewal_deps = &deps,
        };
        defer summary_model.deinit();
        const caller = summary_model.caller();
        const reply = try caller.vtable.send(caller.context, testing.allocator, call);
        defer testing.allocator.free(reply.text);
        try testing.expectEqualStrings("notes", reply.text);
        try testing.expectEqual(@as(usize, 2), fake.sends);
        try testing.expectEqual(@as(usize, 0), hooks.credential_refresh_modes.items.len);
    }

    {
        var fake: Fake = .{ .reject_all = true };
        var hooks = support.FakeAgentRuntimeDeps.init(testing.allocator);
        defer hooks.deinit();
        const deps = hooks.deps();
        var summary_model: CompactorCaller = .{
            .stream_provider = .{ .context = &fake, .stream_fn = Fake.stream },
            .provider = model_provider.parse("local").?,
            .model = "m",
            .api_key = "",
            .credential_source = .configured,
            .retry_count = 0,
            .capabilities_context = &fake,
            .capabilities_fn = Fake.capabilities,
            .renewal_deps = &deps,
        };
        defer summary_model.deinit();
        const caller = summary_model.caller();
        const first = try caller.vtable.send(caller.context, testing.allocator, call);
        defer testing.allocator.free(first.failed.detail);
        try testing.expectEqual(compactor.FailureReason.unauthorized, first.failed.reason);
        try testing.expectEqual(@as(usize, 2), fake.sends);
        try testing.expectEqual(@as(usize, 0), hooks.credential_refresh_modes.items.len);
    }
}

test "CompactorCaller records completed usage once even when rejected or cancelled, and skips failed retries" {
    const testing = std.testing;
    const Fake = struct {
        mode: enum { send_retry_then_ok, send_cancel_after_incomplete, provider_retry_then_no_block },
        sends: usize = 0,

        fn stream(raw: ?*anyopaque, _: Allocator, request: agent_stream_provider.ModelRequest) !runtime_gateway_step.StreamResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try request.admission.admit();
            self.sends += 1;
            switch (self.mode) {
                .send_retry_then_ok => {
                    if (self.sends == 1) return .{ .failed = .{
                        .kind = .unauthorized,
                        .http_status = .unauthorized,
                        .renews_credential_on_replay = true,
                        .ownership = .borrowed,
                    } };
                    return .{ .completed = .{ .completion = .{
                        .content = "notes",
                        .finish_reason = .stop,
                        .generation_id = "gen_s1",
                        .usage = .{ .input_tokens = 500, .output_tokens = 40 },
                    }, .ownership = .borrowed } };
                },
                .send_cancel_after_incomplete => {
                    request.cancel_flag.store(true, .seq_cst);
                    return .{ .completed = .{ .completion = .{
                        .content = "cut",
                        .finish_reason = null,
                        .generation_id = "gen_s2",
                        .usage = .{ .input_tokens = 200, .output_tokens = 10 },
                    }, .ownership = .borrowed } };
                },
                .provider_retry_then_no_block => {
                    if (self.sends == 1) return .{ .failed = .{
                        .kind = .unauthorized,
                        .http_status = .unauthorized,
                        .renews_credential_on_replay = true,
                        .ownership = .borrowed,
                    } };
                    return .{ .completed = .{ .completion = .{
                        .content = "no block",
                        .finish_reason = .stop,
                        .generation_id = "gen_p1",
                        .usage = .{ .input_tokens = 700, .output_tokens = 20 },
                    }, .ownership = .borrowed } };
                },
            }
        }

        fn capabilities(_: *anyopaque, _: []const u8) model_capabilities.Capabilities {
            return .{};
        }

        fn providerCompaction(_: []const u8) ?model_capabilities.ProviderCompaction {
            return .anthropic;
        }
    };
    const SinkCapture = struct {
        count: usize = 0,
        last: session_usage.Receipt = .{},

        fn sink(self: *@This()) UsageSink {
            return .{ .context = self, .record_fn = record };
        }

        fn record(raw: *anyopaque, receipt: *const session_usage.Receipt) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.count += 1;
            self.last = receipt.*;
        }
    };
    const instructions = [_]types.ChatMessage{.{ .role = .system, .content = "sys" }};
    const history = [_]types.ChatMessage{.{ .role = .user, .content = "hi" }};

    {
        var fake: Fake = .{ .mode = .send_retry_then_ok };
        var cancel: std.atomic.Value(bool) = .init(false);
        var total: types.Usage = .{};
        var captured: SinkCapture = .{};
        var summary_model: CompactorCaller = .{
            .stream_provider = .{ .context = &fake, .stream_fn = Fake.stream },
            .provider = .gateway,
            .model = "m",
            .api_key = "k",
            .retry_count = 0,
            .capabilities_context = &fake,
            .capabilities_fn = Fake.capabilities,
            .usage_total = &total,
            .usage_sink = captured.sink(),
        };
        const caller = summary_model.caller();
        const reply = try caller.vtable.send(caller.context, testing.allocator, .{
            .model = "m",
            .reasoning = types.ReasoningEffort.literal("none"),
            .system = "s",
            .user = "u",
            .max_bytes = 256,
            .cancel_flag = &cancel,
            .trace_ctx = .{},
        });
        defer testing.allocator.free(reply.text);
        try testing.expectEqual(@as(usize, 2), fake.sends);
        try testing.expectEqual(types.Usage{ .input_tokens = 500, .output_tokens = 40 }, total);
        try testing.expectEqual(@as(usize, 1), captured.count);
        try testing.expectEqualStrings("gen_s1", captured.last.reply("gateway", .metered).source.?.request_id.?);
    }

    {
        var fake: Fake = .{ .mode = .send_cancel_after_incomplete };
        var cancel: std.atomic.Value(bool) = .init(false);
        var total: types.Usage = .{};
        var captured: SinkCapture = .{};
        var summary_model: CompactorCaller = .{
            .stream_provider = .{ .context = &fake, .stream_fn = Fake.stream },
            .provider = .gateway,
            .model = "m",
            .api_key = "k",
            .retry_count = 0,
            .capabilities_context = &fake,
            .capabilities_fn = Fake.capabilities,
            .usage_total = &total,
            .usage_sink = captured.sink(),
        };
        const caller = summary_model.caller();
        try testing.expectError(error.Cancelled, caller.vtable.send(caller.context, testing.allocator, .{
            .model = "m",
            .reasoning = types.ReasoningEffort.literal("none"),
            .system = "s",
            .user = "u",
            .max_bytes = 256,
            .cancel_flag = &cancel,
            .trace_ctx = .{},
        }));
        try testing.expectEqual(types.Usage{ .input_tokens = 200, .output_tokens = 10 }, total);
        try testing.expectEqual(@as(usize, 1), captured.count);
        try testing.expectEqualStrings("gen_s2", captured.last.reply("gateway", .metered).source.?.request_id.?);
    }

    {
        var fake: Fake = .{ .mode = .provider_retry_then_no_block };
        var cancel: std.atomic.Value(bool) = .init(false);
        var total: types.Usage = .{};
        var captured: SinkCapture = .{};
        var summary_model: CompactorCaller = .{
            .stream_provider = .{ .context = &fake, .stream_fn = Fake.stream, .provider_compaction_fn = Fake.providerCompaction },
            .provider = .gateway,
            .model = "m",
            .api_key = "k",
            .retry_count = 0,
            .capabilities_context = &fake,
            .capabilities_fn = Fake.capabilities,
            .conversation = .{ .model = "m", .instructions = &instructions, .messages = &history, .tools = .{}, .tool_choice = .none, .provider_options = .{} },
            .usage_total = &total,
            .usage_sink = captured.sink(),
        };
        const caller = summary_model.caller();
        const reply = try caller.vtable.compact_with_provider.?(caller.context, testing.allocator, .{
            .older = null,
            .cancel_flag = &cancel,
            .trace_ctx = .{},
        });
        defer testing.allocator.free(reply.failed.detail);
        try testing.expectEqual(@as(usize, 2), fake.sends);
        try testing.expectEqual(types.Usage{ .input_tokens = 700, .output_tokens = 20 }, total);
        try testing.expectEqual(@as(usize, 1), captured.count);
        try testing.expectEqualStrings("gen_p1", captured.last.reply("gateway", .metered).source.?.request_id.?);
    }
}

test "CompactorCaller forwards stopped confirmed price through record_stopped_fn only when cancelled and provider_usage is on" {
    const testing = std.testing;
    const debit = try session_usage.parseDecimal("0.012");
    const stopped_usage: types.Usage = .{ .input_tokens = 600, .output_tokens = 35 };
    const Fake = struct {
        set_cancel: bool = true,
        err: anyerror = error.Cancelled,
        receipt: session_usage.Receipt,

        fn stream(raw: ?*anyopaque, _: Allocator, request: agent_stream_provider.ModelRequest) !runtime_gateway_step.StreamResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try request.admission.admit();
            if (self.set_cancel) request.cancel_flag.store(true, .seq_cst);
            request.attempt_evidence.stopped_receipt = self.receipt;
            return self.err;
        }

        fn capabilities(_: *anyopaque, _: []const u8) model_capabilities.Capabilities {
            return .{};
        }

        fn providerCompaction(_: []const u8) ?model_capabilities.ProviderCompaction {
            return .anthropic;
        }
    };
    const SinkCapture = struct {
        record_count: usize = 0,
        stopped_count: usize = 0,
        last_stopped: session_usage.Receipt = .{},

        fn sink(self: *@This()) UsageSink {
            return .{
                .context = self,
                .record_fn = record,
                .record_stopped_fn = recordStopped,
            };
        }

        fn record(raw: *anyopaque, _: *const session_usage.Receipt) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.record_count += 1;
        }

        fn recordStopped(raw: *anyopaque, receipt: *const session_usage.Receipt) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.stopped_count += 1;
            self.last_stopped = receipt.*;
        }
    };
    const instructions = [_]types.ChatMessage{.{ .role = .system, .content = "sys" }};
    const history = [_]types.ChatMessage{.{ .role = .user, .content = "hi" }};
    defer experiments.forceForTest(.provider_usage, true);

    const cases = [_]struct {
        provider_usage_on: bool,
        set_cancel: bool,
        err: anyerror,
        expect_stopped: bool,
    }{
        .{ .provider_usage_on = true, .set_cancel = true, .err = error.Cancelled, .expect_stopped = true },
        .{ .provider_usage_on = false, .set_cancel = true, .err = error.Cancelled, .expect_stopped = false },
        .{ .provider_usage_on = true, .set_cancel = true, .err = error.ReadFailed, .expect_stopped = true },
        .{ .provider_usage_on = true, .set_cancel = false, .err = error.ReadFailed, .expect_stopped = false },
    };

    for (cases) |tc| {
        experiments.forceForTest(.provider_usage, tc.provider_usage_on);
        const expected_count: usize = if (tc.expect_stopped) 1 else 0;

        // Summary call (`send` -> `sendAndRead`).
        {
            var fake: Fake = .{
                .set_cancel = tc.set_cancel,
                .err = tc.err,
                .receipt = session_usage.Receipt.init(stopped_usage, .{ .reported = .{ .unit = .usd, .value = debit } }, "gen_stop_s1"),
            };
            var cancel: std.atomic.Value(bool) = .init(false);
            var total: types.Usage = .{};
            var captured: SinkCapture = .{};
            var summary_model: CompactorCaller = .{
                .stream_provider = .{ .context = &fake, .stream_fn = Fake.stream },
                .provider = .gateway,
                .model = "m",
                .api_key = "k",
                .retry_count = 0,
                .capabilities_context = &fake,
                .capabilities_fn = Fake.capabilities,
                .usage_total = &total,
                .usage_sink = captured.sink(),
            };
            const caller = summary_model.caller();
            const result = caller.vtable.send(caller.context, testing.allocator, .{
                .model = "m",
                .reasoning = types.ReasoningEffort.literal("none"),
                .system = "s",
                .user = "u",
                .max_bytes = 256,
                .cancel_flag = &cancel,
                .trace_ctx = .{},
            });
            if (tc.set_cancel) {
                try testing.expectError(error.Cancelled, result);
            } else {
                const reply = try result;
                defer testing.allocator.free(reply.failed.detail);
                try testing.expectEqual(compactor.FailureReason.transport, reply.failed.reason);
            }
            try testing.expectEqual(types.Usage{}, total);
            try testing.expectEqual(@as(usize, 0), captured.record_count);
            try testing.expectEqual(expected_count, captured.stopped_count);
            if (tc.expect_stopped) {
                const reply = captured.last_stopped.reply("gateway", .metered);
                try testing.expectEqual(stopped_usage, reply.usage);
                try testing.expectEqualStrings("gen_stop_s1", reply.source.?.request_id.?);
                try testing.expectEqual(session_usage.Price{ .reported = .{ .unit = .usd, .value = debit } }, reply.source.?.price);
            }
        }

        // Provider compaction call (`compactWithProvider` -> `sendProviderCompaction`).
        {
            var fake: Fake = .{
                .set_cancel = tc.set_cancel,
                .err = tc.err,
                .receipt = session_usage.Receipt.init(stopped_usage, .{ .reported = .{ .unit = .usd, .value = debit } }, "gen_stop_p1"),
            };
            var cancel: std.atomic.Value(bool) = .init(false);
            var total: types.Usage = .{};
            var captured: SinkCapture = .{};
            var summary_model: CompactorCaller = .{
                .stream_provider = .{ .context = &fake, .stream_fn = Fake.stream, .provider_compaction_fn = Fake.providerCompaction },
                .provider = .gateway,
                .model = "m",
                .api_key = "k",
                .retry_count = 0,
                .capabilities_context = &fake,
                .capabilities_fn = Fake.capabilities,
                .conversation = .{ .model = "m", .instructions = &instructions, .messages = &history, .tools = .{}, .tool_choice = .none, .provider_options = .{} },
                .usage_total = &total,
                .usage_sink = captured.sink(),
            };
            const caller = summary_model.caller();
            const result = caller.vtable.compact_with_provider.?(caller.context, testing.allocator, .{
                .older = null,
                .cancel_flag = &cancel,
                .trace_ctx = .{},
            });
            if (tc.set_cancel) {
                try testing.expectError(error.Cancelled, result);
            } else {
                const reply = try result;
                defer testing.allocator.free(reply.failed.detail);
                try testing.expectEqual(compactor.FailureReason.transport, reply.failed.reason);
            }
            try testing.expectEqual(types.Usage{}, total);
            try testing.expectEqual(@as(usize, 0), captured.record_count);
            try testing.expectEqual(expected_count, captured.stopped_count);
            if (tc.expect_stopped) {
                const reply = captured.last_stopped.reply("gateway", .metered);
                try testing.expectEqual(stopped_usage, reply.usage);
                try testing.expectEqualStrings("gen_stop_p1", reply.source.?.request_id.?);
                try testing.expectEqual(session_usage.Price{ .reported = .{ .unit = .usd, .value = debit } }, reply.source.?.price);
            }
        }
    }
}

test "CompactorCaller refuses 401 renewal when team mismatches and retries once when team matches" {
    const testing = std.testing;
    const support = @import("tests/support.zig");
    const Fake = struct {
        sends: usize = 0,

        fn stream(raw: ?*anyopaque, alloc: Allocator, request: agent_stream_provider.ModelRequest) !runtime_gateway_step.StreamResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try request.admission.admit();
            self.sends += 1;
            const key = request.credential.secret().?;
            if (std.mem.eql(u8, key, "launch-key")) return .{ .failed = .{
                .kind = .unauthorized,
                .http_status = .unauthorized,
                .detail = try alloc.dupe(u8, "{\"error\":\"expired\"}"),
                .ownership = .owned,
            } };
            return .{ .completed = .{
                .completion = .{ .content = try alloc.dupe(u8, "ok"), .finish_reason = .stop },
                .ownership = .owned,
            } };
        }

        fn capabilities(_: *anyopaque, _: []const u8) model_capabilities.Capabilities {
            return .{};
        }
    };
    const cases = [_]struct {
        initial_team: ?[]const u8,
        reloaded_team: ?[]const u8,
        reloaded_token: []const u8,
        want_sends: usize,
        want_adopted: bool,
    }{
        .{ .initial_team = "team_a", .reloaded_team = "team_b", .reloaded_token = "fresh-b", .want_sends = 1, .want_adopted = false },
        // `null` keeps the request's team per `deps.zig` `RefreshedGatewayCredential.gateway_team`.
        .{ .initial_team = "team_a", .reloaded_team = null, .reloaded_token = "fresh-none", .want_sends = 2, .want_adopted = true },
        .{ .initial_team = null, .reloaded_team = "team_b", .reloaded_token = "fresh-b", .want_sends = 1, .want_adopted = false },
        .{ .initial_team = "team_a", .reloaded_team = "team_a", .reloaded_token = "launch-key", .want_sends = 1, .want_adopted = true },
        .{ .initial_team = "team_a", .reloaded_team = "team_a", .reloaded_token = "fresh-a", .want_sends = 2, .want_adopted = true },
    };
    var cancel = std.atomic.Value(bool).init(false);
    const call: compactor.Call = .{ .model = "m", .reasoning = types.ReasoningEffort.literal("none"), .system = "s", .user = "u", .max_bytes = 256, .cancel_flag = &cancel, .trace_ctx = .{} };
    for (cases) |case| {
        var fake: Fake = .{};
        var hooks = support.FakeAgentRuntimeDeps.init(testing.allocator);
        defer hooks.deinit();
        const tokens = [_][]const u8{ case.reloaded_token, case.reloaded_token };
        const teams = [_]?[]const u8{ case.reloaded_team, case.reloaded_team };
        hooks.credential_refresh_tokens = &tokens;
        hooks.credential_refresh_teams = &teams;
        const deps = hooks.deps();
        var summary_model: CompactorCaller = .{
            .stream_provider = .{ .context = &fake, .stream_fn = Fake.stream },
            .provider = .gateway,
            .model = "m",
            .api_key = "launch-key",
            .credential_source = .fx_login,
            .gateway_team = case.initial_team,
            .retry_count = 0,
            .capabilities_context = &fake,
            .capabilities_fn = Fake.capabilities,
            .renewal_deps = &deps,
        };
        defer summary_model.deinit();
        const caller = summary_model.caller();
        const reply = try caller.vtable.send(caller.context, testing.allocator, call);
        switch (reply) {
            .text => |t| testing.allocator.free(t),
            .failed => |f| testing.allocator.free(f.detail),
        }
        try testing.expectEqual(case.want_sends, fake.sends);
        try testing.expectEqual(case.want_adopted, summary_model.renewed != null);
        try testing.expect(CompactorCaller.optionalBytesEqual(case.initial_team, summary_model.gateway_team));
    }
}

test "CompactorCaller refuses replay on fail-closed renewal errors and keeps rejected token guard across effort-update retry" {
    const testing = std.testing;
    const support = @import("tests/support.zig");
    const refusal =
        \\{"error":{"message":"Configuration updates are only supported by GPT-6 and later models","type":"AI_UnsupportedFunctionalityError","param":{"functionality":"Message-level reasoningEffortUpdate"}}}
    ;
    const FailClosedFake = struct {
        sends: usize = 0,

        fn stream(raw: ?*anyopaque, alloc: Allocator, request: agent_stream_provider.ModelRequest) !runtime_gateway_step.StreamResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try request.admission.admit();
            self.sends += 1;
            return .{ .failed = .{
                .kind = .unauthorized,
                .http_status = .unauthorized,
                .detail = try alloc.dupe(u8, "{\"error\":\"expired\"}"),
                .ownership = .owned,
            } };
        }

        fn capabilities(_: *anyopaque, _: []const u8) model_capabilities.Capabilities {
            return .{};
        }
    };
    var cancel = std.atomic.Value(bool).init(false);
    const call: compactor.Call = .{ .model = "m", .reasoning = types.ReasoningEffort.literal("none"), .system = "s", .user = "u", .max_bytes = 256, .cancel_flag = &cancel, .trace_ctx = .{} };
    {
        var fake: FailClosedFake = .{};
        var hooks = support.FakeAgentRuntimeDeps.init(testing.allocator);
        defer hooks.deinit();
        hooks.credential_refresh_error = error.FxLoginAccountChanged;
        const deps = hooks.deps();
        var summary_model: CompactorCaller = .{
            .stream_provider = .{ .context = &fake, .stream_fn = FailClosedFake.stream },
            .provider = .gateway,
            .model = "m",
            .api_key = "launch-key",
            .credential_source = .fx_login,
            .gateway_team = "team_a",
            .retry_count = 0,
            .capabilities_context = &fake,
            .capabilities_fn = FailClosedFake.capabilities,
            .renewal_deps = &deps,
        };
        defer summary_model.deinit();
        const caller = summary_model.caller();
        const reply = try caller.vtable.send(caller.context, testing.allocator, call);
        defer testing.allocator.free(reply.failed.detail);
        try testing.expectEqual(@as(usize, 1), fake.sends);
        try testing.expect(summary_model.renewed == null);
    }

    const GuardFake = struct {
        sends: usize = 0,
        saw_rejected_on_third: bool = false,

        fn hasToken(alloc: Allocator, needle: []const u8) !bool {
            const tokens = try secret.copyActiveHostManagedTokens(alloc);
            defer secret.freeActiveHostManagedTokens(alloc, tokens);
            for (tokens) |token| if (std.mem.eql(u8, token, needle)) return true;
            return false;
        }

        fn stream(raw: ?*anyopaque, alloc: Allocator, request: agent_stream_provider.ModelRequest) !runtime_gateway_step.StreamResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try request.admission.admit();
            self.sends += 1;
            if (self.sends == 1) return .{ .failed = .{
                .kind = .unauthorized,
                .http_status = .unauthorized,
                .detail = try alloc.dupe(u8, "{\"error\":\"expired\"}"),
                .ownership = .owned,
            } };
            if (self.sends == 2) return .{ .failed = .{
                .kind = .invalid_request,
                .http_status = .bad_request,
                .detail = try alloc.dupe(u8, refusal),
                .ownership = .owned,
            } };
            self.saw_rejected_on_third = try hasToken(alloc, "rejected-host-token");
            const content = try alloc.dupe(u8, "block summary");
            errdefer alloc.free(content);
            const state_json = try alloc.dupe(u8, "[{\"type\":\"text\"}]");
            return .{ .completed = .{
                .completion = .{
                    .content = content,
                    .finish_reason = .stop,
                    .provider_state_json = state_json,
                },
                .ownership = .owned,
            } };
        }

        fn capabilities(_: *anyopaque, _: []const u8) model_capabilities.Capabilities {
            return .{};
        }

        fn providerCompaction(_: []const u8) ?model_capabilities.ProviderCompaction {
            return .openai;
        }

        fn holdsBlock(_: Allocator, _: model_capabilities.ProviderCompaction, _: []const u8, _: []const u8) bool {
            return true;
        }
    };
    const effort = types.ReasoningEffort.literal;
    const listed = [_]types.ReasoningEffort{ effort("low"), effort("high") };
    const instructions = [_]types.ChatMessage{.{ .role = .system, .content = "sys" }};
    const history = [_]types.ChatMessage{
        .{ .role = .user, .content = "hi", .effort_update = effort("low") },
    };
    var guard_fake: GuardFake = .{};
    var hooks = support.FakeAgentRuntimeDeps.init(testing.allocator);
    defer hooks.deinit();
    const tokens = [_][]const u8{"fresh-host-token"};
    hooks.credential_refresh_tokens = &tokens;
    const deps = hooks.deps();
    var summary_model: CompactorCaller = .{
        .stream_provider = .{
            .context = &guard_fake,
            .stream_fn = GuardFake.stream,
            .provider_compaction_fn = GuardFake.providerCompaction,
            .holds_compaction_block_fn = GuardFake.holdsBlock,
        },
        .provider = .gateway,
        .model = "openai/gpt-6.1-sol",
        .api_key = "rejected-host-token",
        .credential_source = .fx_login,
        .gateway_team = "team_a",
        .retry_count = 0,
        .capabilities_context = &guard_fake,
        .capabilities_fn = GuardFake.capabilities,
        .renewal_deps = &deps,
        .conversation = .{
            .model = "openai/gpt-6.1-sol",
            .instructions = &instructions,
            .messages = &history,
            .tools = .{ .advertised_names = &.{"shell"} },
            .tool_choice = .auto,
            .provider_options = .{ .reasoning = effort("high"), .effort_updates = .{ .listed = .fromSlice(&listed) } },
        },
    };
    defer summary_model.deinit();
    const caller = summary_model.caller();
    const reply = try caller.vtable.compact_with_provider.?(caller.context, testing.allocator, .{ .older = null, .cancel_flag = &cancel, .trace_ctx = .{} });
    defer {
        testing.allocator.free(reply.block.provider);
        testing.allocator.free(reply.block.text);
        testing.allocator.free(reply.block.parts_json);
    }
    try testing.expectEqual(@as(usize, 3), guard_fake.sends);
    try testing.expect(guard_fake.saw_rejected_on_third);
    try testing.expect(!try GuardFake.hasToken(testing.allocator, "rejected-host-token"));
}
