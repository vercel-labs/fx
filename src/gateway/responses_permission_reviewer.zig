const std = @import("std");
const permission_auto_classifier = @import("../core/permissions/auto_classifier.zig");
const stream_provider = @import("../core/agent/stream_provider.zig");
const types = @import("../core/shared/types.zig");
const io_mod = @import("../core/shared/io.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const vercel_protocol = @import("vercel_protocol.zig");
const gateway_client = @import("client.zig");
const model_provider = @import("../core/config/model_provider.zig");

const Allocator = std.mem.Allocator;

const BuildFn = *const fn (Allocator, stream_provider.RequestData) anyerror![]u8;
pub const SendFn = *const fn (
    Allocator,
    stream_provider.ModelRequest,
    []const u8,
) anyerror!stream_provider.Result;
pub const ValidateFn = *const fn (
    Allocator,
    permission_auto_classifier.ProviderInput,
) anyerror!void;

pub const Adapter = struct {
    /// The provider whose sign-ins this reviewer takes.
    provider: model_provider.ProviderId,
    source: types.CredentialSource,
    model: []const u8,
    require_account: bool = false,
    validate_fn: ValidateFn,
    build_fn: BuildFn,
    send_fn: SendFn,
};

const Runtime = struct {
    input: permission_auto_classifier.ProviderInput,
    adapter: Adapter,
};

pub fn review(
    alloc: Allocator,
    input: permission_auto_classifier.ProviderInput,
    request: permission_auto_classifier.ReviewRequest,
    adapter: Adapter,
) !permission_auto_classifier.ParseOutcome {
    // The send below labels the credential with `adapter.source`, so a
    // sign-in for another provider is refused here, before any request (RULES S3).
    if (permission_auto_classifier.refusedSignIn(adapter.provider, input.credential_source)) |refused| return refused;
    if (reviewInputFailure(input, adapter.require_account)) |reason| {
        return .{ .invalid = reason };
    }
    if (input.credential_source != .host_managed) {
        adapter.validate_fn(alloc, input) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return .{ .invalid = .provider_failed };
        };
    }
    var runtime = Runtime{ .input = input, .adapter = adapter };
    return permission_auto_classifier.Reviewer.withTransportModel(
        .{
            .context = &runtime,
            .build_fn = buildReviewPayload,
            .send_fn = sendReview,
        },
        input.cancel_flag,
        permission_auto_classifier.Reviewer.default_timeout_ms,
        adapter.model,
    ).review(alloc, request);
}

fn reviewInputFailure(
    input: permission_auto_classifier.ProviderInput,
    require_account: bool,
) ?permission_auto_classifier.InvalidReason {
    if (input.credential_source == .host_managed) return null;
    if (input.credential.len == 0) return .provider_context_missing;
    if (require_account and input.account_id == null) return .provider_context_missing;
    return null;
}

fn buildReviewPayload(
    raw: *anyopaque,
    alloc: Allocator,
    model: []const u8,
    _: []const u8,
    instructions: []const types.ChatMessage,
    messages: []const types.ChatMessage,
    follow_up: []const types.ChatMessage,
    target_call_id: []const u8,
    deadline: std.Io.Clock.Timestamp,
    cancel_flag: *std.atomic.Value(bool),
) ![]u8 {
    // This reviewer does not read stored answers, so it never gets read turns.
    if (follow_up.len > 0) return error.ReadTurnsUnsupported;
    const runtime: *Runtime = @ptrCast(@alignCast(raw));
    const expanded = try vercel_protocol.expandPendingToolReviewMessages(
        alloc,
        messages,
        target_call_id,
        deadline,
        cancel_flag,
    );
    defer alloc.free(expanded);
    return runtime.adapter.build_fn(alloc, .{
        .model = model,
        .instructions = instructions,
        .messages = expanded,
        .tools = .{ .additional_functions = &.{permission_auto_classifier.function_schema} },
        .tool_choice = .required,
        .provider_options = .{},
        .max_output_tokens = 2048,
        .budget = .{ .deadline = deadline, .cancel_flag = cancel_flag },
    });
}

pub fn buildPayloadForTest(
    alloc: Allocator,
    model: []const u8,
    instructions: []const types.ChatMessage,
    messages: []const types.ChatMessage,
    target_call_id: []const u8,
    deadline: std.Io.Clock.Timestamp,
    cancel_flag: *std.atomic.Value(bool),
    build_fn: BuildFn,
) ![]u8 {
    var runtime = Runtime{
        .input = .{},
        .adapter = .{
            .provider = .gateway,
            .source = .ai_gateway_api_key,
            .model = model,
            .build_fn = build_fn,
            .validate_fn = validateUnavailable,
            .send_fn = undefined,
        },
    };
    return buildReviewPayload(
        &runtime,
        alloc,
        model,
        "",
        instructions,
        messages,
        &.{},
        target_call_id,
        deadline,
        cancel_flag,
    );
}

fn validateUnavailable(_: Allocator, _: permission_auto_classifier.ProviderInput) !void {}

test "host-managed permission review accepts absent local credential metadata" {
    try std.testing.expect(reviewInputFailure(.{
        .credential_source = .host_managed,
    }, true) == null);
}

test "a Responses reviewer sends nothing with a sign-in its provider does not take" {
    const Fake = struct {
        var sends: usize = 0;

        fn build(alloc: Allocator, _: stream_provider.RequestData) ![]u8 {
            return alloc.dupe(u8, "payload");
        }

        fn send(_: Allocator, request: stream_provider.ModelRequest, _: []const u8) anyerror!stream_provider.Result {
            try request.admission.admit();
            sends += 1;
            return .{ .failed = .{ .kind = .unauthorized } };
        }
    };
    const pending = types.ChatMessage{ .role = .assistant, .tool_calls = &.{.{ .id = "call_review", .name = "write_file", .arguments_json = "{}" }} };
    const request: permission_auto_classifier.ReviewRequest = .{
        .review_turn = .{ .model = "model", .pending_assistant = pending, .target_call_id = "call_review", .origin = .root },
        .targets = &.{},
        .action = .{ .tool = .{ .tool_name = "write_file", .arguments_json = "{}" } },
    };
    const Case = struct { name: []const u8, provider: model_provider.ProviderId, source: types.CredentialSource, sends: usize };
    // Grok's checks pass a ChatGPT token with an account, so only the
    // provider's rule keeps it from xAI. Each reviewer's own sign-in, and
    // one the host manages, are still sent.
    const cases = [_]Case{
        .{ .name = "a ChatGPT sign-in sent to Grok", .provider = .grok, .source = .chatgpt_subscription, .sends = 0 },
        .{ .name = "a Grok sign-in sent to Codex", .provider = .codex, .source = .grok_subscription, .sends = 0 },
        .{ .name = "an AI Gateway key sent to Codex", .provider = .codex, .source = .ai_gateway_api_key, .sends = 0 },
        .{ .name = "an fx login sent to Google", .provider = .google, .source = .fx_login, .sends = 0 },
        .{ .name = "Grok's own sign-in", .provider = .grok, .source = .grok_subscription, .sends = 1 },
        .{ .name = "Codex's own sign-in", .provider = .codex, .source = .chatgpt_subscription, .sends = 1 },
        .{ .name = "a sign-in the host manages", .provider = .codex, .source = .host_managed, .sends = 1 },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        Fake.sends = 0;
        var outcome = try review(std.testing.allocator, .{
            .credential = "tok_test_123",
            .credential_source = case.source,
            .account_id = "acct_test_123",
        }, request, .{
            .provider = case.provider,
            .source = .grok_subscription,
            .model = "model",
            .require_account = true,
            .validate_fn = validateUnavailable,
            .build_fn = Fake.build,
            .send_fn = Fake.send,
        });
        defer outcome.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.sends, Fake.sends);
        if (case.sends == 0) try std.testing.expectEqual(permission_auto_classifier.ParseOutcome{ .invalid = .provider_context_missing }, outcome);
    }
}

test "permission review separates instructions from tool conversation" {
    const Capture = struct {
        fn build(alloc: Allocator, request: stream_provider.RequestData) ![]u8 {
            try std.testing.expectEqual(@as(usize, 1), request.instructions.len);
            try std.testing.expectEqual(types.ChatRole.system, request.instructions[0].role);
            try std.testing.expectEqualStrings("Review only install.", request.instructions[0].content.?);
            try std.testing.expectEqual(@as(usize, 3), request.messages.len);
            for (request.messages) |message| try std.testing.expect(message.role != .system);
            return alloc.dupe(u8, "payload");
        }
    };

    var cancel = std.atomic.Value(bool).init(false);
    const deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = .awake,
        .raw = .fromSeconds(1),
    });
    const instructions = [_]types.ChatMessage{.{ .role = .system, .content = "Review only install." }};
    const messages = [_]types.ChatMessage{
        .{ .role = .user, .content = "Install dependencies." },
        .{ .role = .assistant, .tool_calls = &.{.{
            .id = "install",
            .name = "run_command",
            .arguments_json = "{\"command\":\"pnpm install\"}",
        }} },
    };
    const payload = try buildPayloadForTest(
        std.testing.allocator,
        "gpt-review",
        &instructions,
        &messages,
        "install",
        deadline,
        &cancel,
        Capture.build,
    );
    defer std.testing.allocator.free(payload);
    try std.testing.expectEqualStrings("payload", payload);
}

const OwnedResult = struct {
    result: stream_provider.Result,
};

/// The provider admits the review exactly once, before it can be sent.
const ReviewAdmission = struct {
    evidence: *stream_provider.AttemptEvidence,
    admitted: bool = false,

    fn admit(raw: *anyopaque) !void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (self.admitted) return error.ProviderAdmissionRepeated;
        self.admitted = true;
        self.evidence.provider_admitted = true;
    }
};

fn deinitOwnedResult(raw: *anyopaque, alloc: Allocator) void {
    const owned: *OwnedResult = @ptrCast(@alignCast(raw));
    owned.result.deinit(alloc);
    alloc.destroy(owned);
}

fn ignoreEvent(_: *anyopaque, _: stream_provider.Event) void {}

fn sendReview(
    raw: *anyopaque,
    alloc: Allocator,
    model: []const u8,
    payload: []const u8,
    deadline: std.Io.Clock.Timestamp,
    cancel_flag: *std.atomic.Value(bool),
) !permission_auto_classifier.TransportOutcome {
    const runtime: *Runtime = @ptrCast(@alignCast(raw));
    if (cancel_flag.load(.seq_cst)) return .cancelled;
    if (!std.Io.Clock.Timestamp.compare(
        std.Io.Clock.Timestamp.now(io_mod.getIo(), deadline.clock),
        .lt,
        deadline,
    )) return .{ .failed = .{ .kind = .timed_out, .error_name = "deadline_passed" } };

    var delivery = stream_provider.DeliveryCertainty.init();
    var evidence: stream_provider.AttemptEvidence = .{};
    var admission = ReviewAdmission{
        .evidence = &evidence,
    };
    var callback_context: u8 = 0;
    var result = runtime.adapter.send_fn(alloc, .{
        .credential = if (runtime.input.credential_source == .host_managed)
            .host_managed
        else
            .{ .direct = .{
                .secret_bytes = runtime.input.credential,
                .source = runtime.adapter.source,
                .account_id = runtime.input.account_id,
                .tenant_context = runtime.input.tenant,
            } },
        .model = model,
        .retry_count = 1,
        .messages = &.{},
        .tool_choice = .required,
        .provider_options = .{},
        .trace_ctx = .{},
        .content_capture_limit = 16 * 1024,
        .deadline = deadline,
        .delivery = &delivery,
        .attempt_evidence = &evidence,
        .events = .{ .context = &callback_context, .emit_fn = ignoreEvent },
        .admission = .{ .context = &admission, .admit_fn = ReviewAdmission.admit },
        .cancel_flag = cancel_flag,
        .provider_attempt_owner = .transport,
    }, payload) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        // A proxy that rejects its credentials (407) is no network failure,
        // so the review is not sent again through the same refused tunnel.
        const cause = if (gateway_client.networkFailureEvidence(err, delivery.load())) |network| network.cause else null;
        const outcome = permission_auto_classifier.TransportOutcome.ofSendError(err, cancel_flag.load(.seq_cst), cause);
        const failure = switch (outcome) {
            .failed => |failure| failure,
            else => return outcome,
        };
        debug_trace.logf(
            "permission",
            "event=auto_review_transport result=failed kind={s} reason=transport_error error={s}",
            .{ @tagName(failure.kind), @errorName(err) },
        );
        return .{ .failed = failure };
    };
    var result_owned = true;
    defer if (result_owned) result.deinit(alloc);
    if (!admission.admitted) {
        debug_trace.logf(
            "permission",
            "event=auto_review_transport result=failed kind=rejected reason={s}",
            .{@errorName(error.ProviderAdmissionMissing)},
        );
        return .{ .failed = .{ .kind = .rejected, .error_name = @errorName(error.ProviderAdmissionMissing) } };
    }
    if (cancel_flag.load(.seq_cst)) return .cancelled;
    if (std.meta.activeTag(result) == .failed) {
        const failure = permission_auto_classifier.TransportFailure.ofProvider(result.failed);
        debug_trace.logf(
            "permission",
            "event=auto_review_transport result=failed kind={s} reason=provider_failure failure_kind={s}",
            .{ @tagName(failure.kind), @tagName(result.failed.kind) },
        );
        return .{ .failed = failure };
    }
    if (permission_auto_classifier.TransportFailure.ofFinishReason(result.completed.completion.finish_reason)) |failure| {
        debug_trace.logf(
            "permission",
            "event=auto_review_transport result=failed kind={s} reason={s}",
            .{ @tagName(failure.kind), failure.error_name },
        );
        return .{ .failed = failure };
    }
    debug_trace.logf(
        "permission",
        "event=auto_review_transport result=completion finish_reason={s} tool_calls={d} content_bytes={d}",
        .{
            if (result.completed.completion.finish_reason) |reason| @tagName(reason) else "absent",
            result.completed.completion.tool_calls.len,
            if (result.completed.completion.content) |content| content.len else 0,
        },
    );
    const owned = try alloc.create(OwnedResult);
    owned.* = .{ .result = result };
    result_owned = false;
    return .{ .completion = .{
        .completion = owned.result.completed.completion,
        .context = owned,
        .deinit_fn = deinitOwnedResult,
    } };
}

test "direct review maps every post-admission outcome" {
    const Fake = struct {
        fn validate(_: Allocator, _: permission_auto_classifier.ProviderInput) !void {}

        fn build(_: Allocator, _: stream_provider.RequestData) ![]u8 {
            return error.TestUnexpectedBuild;
        }

        fn exactCompletion() stream_provider.Result {
            return .{ .completed = .{
                .completion = .{
                    .generation_id = "response-review-outcome",
                    .finish_reason = .stop,
                },
            } };
        }

        fn send(
            _: Allocator,
            request: stream_provider.ModelRequest,
            payload: []const u8,
        ) !stream_provider.Result {
            try request.admission.admit();
            if (std.mem.eql(u8, payload, "cancelled")) {
                request.delivery.markPossiblySent();
                return error.Cancelled;
            }
            if (std.mem.eql(u8, payload, "timed_out")) {
                request.delivery.markPossiblySent();
                return error.Timeout;
            }
            if (std.mem.eql(u8, payload, "proxy_407")) {
                request.delivery.markPossiblySent();
                return error.ProxyAuthenticationRequired;
            }
            if (std.mem.eql(u8, payload, "proxy_407_after_cancel")) {
                request.cancel_flag.store(true, .seq_cst);
                return error.ProxyAuthenticationRequired;
            }
            if (std.mem.eql(u8, payload, "proxy_canceled")) {
                request.delivery.markPossiblySent();
                return error.Canceled;
            }
            if (std.mem.eql(u8, payload, "content_filter")) {
                var result = exactCompletion();
                result.completed.completion.finish_reason = .content_filter;
                return result;
            }
            if (std.mem.eql(u8, payload, "proxy_refused")) {
                request.delivery.markPossiblySent();
                return error.ProxyConnectFailed;
            }
            if (std.mem.eql(u8, payload, "unsent_timeout")) {
                return error.ConnectionTimedOut;
            }
            if (std.mem.eql(u8, payload, "post_send_timeout")) {
                request.delivery.markPossiblySent();
                return error.ConnectionTimedOut;
            }
            if (std.mem.eql(u8, payload, "provider_failure")) {
                return .{ .failed = .{ .kind = .unauthorized } };
            }
            if (std.mem.eql(u8, payload, "malformed")) {
                return .{ .completed = .{
                    .completion = .{ .finish_reason = .stop },
                } };
            }
            if (std.mem.eql(u8, payload, "cancel_after_completion")) {
                request.cancel_flag.store(true, .seq_cst);
                return exactCompletion();
            }
            if (std.mem.eql(u8, payload, "provider_error")) {
                var result = exactCompletion();
                result.completed.completion.finish_reason = .provider_error;
                return result;
            }
            return error.TestUnexpectedPayload;
        }
    };

    const cases = [_]struct {
        payload: []const u8,
        outcome: std.meta.Tag(permission_auto_classifier.TransportOutcome),
        kind: ?permission_auto_classifier.TransportFailure.Kind = null,
    }{
        .{ .payload = "cancelled", .outcome = .cancelled },
        .{ .payload = "timed_out", .outcome = .failed, .kind = .timed_out },
        // The proxy rejects the same credentials again, so a 407 is not sent
        // again, while a refused tunnel still is.
        .{ .payload = "proxy_407", .outcome = .failed, .kind = .rejected },
        .{ .payload = "proxy_407_after_cancel", .outcome = .cancelled },
        // The proxy tunnel spells a cancel `Canceled`.
        .{ .payload = "proxy_canceled", .outcome = .cancelled },
        .{ .payload = "content_filter", .outcome = .failed, .kind = .content_filter },
        .{ .payload = "proxy_refused", .outcome = .failed, .kind = .dropped },
        .{ .payload = "unsent_timeout", .outcome = .failed, .kind = .offline },
        .{ .payload = "post_send_timeout", .outcome = .failed, .kind = .dropped },
        .{ .payload = "provider_failure", .outcome = .failed, .kind = .sign_in },
        .{ .payload = "malformed", .outcome = .completion },
        .{ .payload = "cancel_after_completion", .outcome = .cancelled },
        .{ .payload = "provider_error", .outcome = .failed, .kind = .server },
    };

    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.payload});
        var runtime = Runtime{
            .input = .{},
            .adapter = .{
                .provider = .codex,
                .source = .chatgpt_subscription,
                .model = "gpt-review",
                .validate_fn = Fake.validate,
                .build_fn = Fake.build,
                .send_fn = Fake.send,
            },
        };
        var cancelled = std.atomic.Value(bool).init(false);
        var outcome = try sendReview(
            &runtime,
            std.testing.allocator,
            "gpt-review",
            case.payload,
            std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
                .clock = .awake,
                .raw = .fromSeconds(5),
            }),
            &cancelled,
        );
        defer if (outcome == .completion) outcome.completion.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.outcome, std.meta.activeTag(outcome));
        if (case.kind) |kind| try std.testing.expectEqual(kind, outcome.failed.kind);
    }
}
