const std = @import("std");
const text_utils = @import("../core/shared/text_utils.zig");
const stream_provider = @import("../core/agent/stream_provider.zig");
const io_mod = @import("../core/shared/io.zig");
const secret = @import("../core/auth/secret.zig");
const gateway_client = @import("client.zig");
const vercel_protocol = @import("vercel_protocol.zig");
const vercel_model_policy = @import("vercel_model_policy.zig");
const vercel_failure_diagnostics = @import("vercel_failure_diagnostics.zig");
const chat_completions_protocol = @import("chat_completions_protocol.zig");
const gateway_error_format = @import("../core/shared/gateway_error_format.zig");

const Allocator = std.mem.Allocator;
const max_error_body_bytes = 1024 * 1024;
const cooperative_pulse_interval_ms = 50;

pub const Transport = struct {
    context: ?*anyopaque,
    open_fn: *const fn (?*anyopaque, []const u8, []const u8, []const u8, []const u8) anyerror!i32,
    status_fn: *const fn (?*anyopaque, i32, *u16) i32,
    next_fn: *const fn (?*anyopaque, i32, []u8) i32,
    close_fn: *const fn (?*anyopaque, i32) void,
    // Optional logical-completion signal, independent of HTTP EOF or close.
    consumed_fn: ?*const fn (?*anyopaque, i32) void = null,
    // Optional: an opened response's Retry-After in whole seconds, or -1 when
    // it has none. Read once its status is ready; a host without it leaves
    // waits on fx's own backoff.
    retry_after_fn: ?*const fn (?*anyopaque, i32) i32 = null,

    fn open(self: Transport, method: []const u8, url: []const u8, headers: []const u8, body: []const u8) !i32 {
        return self.open_fn(self.context, method, url, headers, body);
    }

    fn status(self: Transport, handle: i32, status_out: *u16) i32 {
        return self.status_fn(self.context, handle, status_out);
    }

    fn next(self: Transport, handle: i32, out: []u8) i32 {
        return self.next_fn(self.context, handle, out);
    }

    pub fn close(self: Transport, handle: i32) void {
        self.close_fn(self.context, handle);
    }

    fn consumed(self: Transport, handle: i32) void {
        if (self.consumed_fn) |notify| notify(self.context, handle);
    }
};

/// The HTTP status a host reported, or null when `code` is outside 100 to 599.
/// A host can report any `u16`, and `std.http.Status` cannot hold most of them.
pub fn httpStatus(code: u16) ?std.http.Status {
    if (code < 100 or code > 599) return null;
    return @fromBackingInt(@intCast(code));
}

pub const ProviderContext = struct {
    build_fn: *const fn (Allocator, stream_provider.RequestData) anyerror![]u8,
    endpoint: Endpoint,
    transport: Transport,
};

pub const Endpoint = union(enum) {
    fixed: []const u8,
    resolve: *const fn () []const u8,

    fn url(self: Endpoint) []const u8 {
        return switch (self) {
            .fixed => |fixed| fixed,
            .resolve => |resolve| resolve(),
        };
    }
};

pub fn provider(context: *ProviderContext) stream_provider.Provider {
    return .{
        .context = context,
        .stream_fn = stream,
        .build_request_fn = buildRequest,
        .project_replay_fn = vercel_protocol.selectReplayParts,
        .split_terminal_replay_fn = vercel_protocol.splitTerminalReplay,
        // The host writes no compaction block, but its replies bind their
        // reasoning as the native Gateway's do.
        .binds_reasoning_fn = vercel_model_policy.bindsReasoningAnyForm,
        .from_openai_or_anthropic_fn = vercel_model_policy.fromOpenAIOrAnthropic,
        // The host sends the native Gateway's request body, so a GPT-6 turn
        // keeps the session's first effort and names a change as an update.
        .effort_updates_fn = vercel_model_policy.effortUpdates,
    };
}

pub fn initContext(
    build_fn: *const fn (Allocator, stream_provider.RequestData) anyerror![]u8,
    endpoint: Endpoint,
    transport: Transport,
) ProviderContext {
    return .{ .build_fn = build_fn, .endpoint = endpoint, .transport = transport };
}

test "host provider says which replies bind their reasoning and writes no compaction block" {
    var context: ProviderContext = undefined;
    const adapter = provider(&context);
    const binds = adapter.binds_reasoning_fn.?;
    try std.testing.expect(binds("anthropic/claude-opus-5.5"));
    try std.testing.expect(binds("openai/gpt-6.1-sol"));
    try std.testing.expect(!binds("google/gemini-3-flash"));
    try std.testing.expect(!binds("anthropic/claude-sonnet-4.5"));
    // A reply another route wrote names its model its own way.
    try std.testing.expect(binds("claude-opus-4-6"));
    try std.testing.expect(binds("gpt-6.1-sol"));
    try std.testing.expect(!binds("gemini-4-hydrogen"));
    try std.testing.expect(adapter.provider_compaction_fn == null);
    try std.testing.expect(adapter.providerCompaction("anthropic/claude-opus-5.5") == null);
}

test "host provider takes effort updates for GPT-6 models only" {
    var context: ProviderContext = undefined;
    const adapter = provider(&context);
    try std.testing.expect(adapter.effortUpdates("openai/gpt-6.1-sol"));
    try std.testing.expect(!adapter.effortUpdates("openai/gpt-5.6-sol"));
    try std.testing.expect(!adapter.effortUpdates("anthropic/claude-opus-5.5"));
    try std.testing.expect(!adapter.effortUpdates("google/gemini-3-flash"));
}

test "host provider selects replay without changing canonical input" {
    const Unused = struct {
        fn build(_: Allocator, _: stream_provider.RequestData) ![]u8 {
            return error.UnexpectedRequest;
        }
        fn open(_: ?*anyopaque, _: []const u8, _: []const u8, _: []const u8, _: []const u8) !i32 {
            return error.UnexpectedRequest;
        }
        fn status(_: ?*anyopaque, _: i32, _: *u16) i32 {
            return -1;
        }
        fn next(_: ?*anyopaque, _: i32, _: []u8) i32 {
            return -1;
        }
        fn close(_: ?*anyopaque, _: i32) void {}
    };
    const types = @import("../core/shared/types.zig");
    const alloc = std.testing.allocator;
    var context = initContext(Unused.build, .{ .fixed = "https://example.invalid" }, .{
        .context = null,
        .open_fn = Unused.open,
        .status_fn = Unused.status,
        .next_fn = Unused.next,
        .close_fn = Unused.close,
    });
    const adapter = provider(&context);
    const parts = "[{\"type\":\"reasoning\",\"text\":\"retained\"},{\"type\":\"tool-call\",\"toolCallId\":\"read\"},{\"type\":\"text\",\"offset\":0,\"length\":6}]";
    const replay = types.ProviderReplay{
        .source = .{ .provider = .gateway, .model = "fixture-model" },
        .parts_json = parts,
    };
    const calls = [_]types.ToolCall{.{ .id = "read", .name = "read_file", .arguments_json = "{}" }};
    const unchanged = (try adapter.projectReplay(alloc, replay, &calls, true, true)).?;
    try std.testing.expect(unchanged.parts_json.ptr == parts.ptr);

    const selected = (try adapter.projectReplay(alloc, replay, &calls, false, true)).?;
    defer alloc.free(selected.parts_json);
    try std.testing.expectEqualStrings("[{\"type\":\"reasoning\",\"text\":\"retained\"},{\"type\":\"tool-call\",\"toolCallId\":\"read\"}]", selected.parts_json);
    try std.testing.expectEqualStrings(parts, replay.parts_json);
    try std.testing.expect(selected.matches(replay.source));
    try std.testing.expectEqual(@as(?types.ProviderReplay, null), try adapter.projectReplay(alloc, replay, &.{}, false, false));
    try std.testing.expectEqual(@as(?types.ProviderReplay, null), try adapter.projectReplay(alloc, null, &.{}, true, true));
    try std.testing.expectError(error.InvalidProviderState, adapter.projectReplay(alloc, .{
        .source = replay.source,
        .parts_json = "{}",
    }, &.{}, false, true));
}

fn stream(raw: ?*anyopaque, alloc: Allocator, request: stream_provider.ModelRequest) anyerror!stream_provider.Result {
    if (deadlineExpired(request.deadline)) return error.Timeout;
    const context: *ProviderContext = @ptrCast(@alignCast(raw.?));
    const transport = context.transport;
    const payload = request.prepared_request_body orelse
        try context.build_fn(alloc, request.data());
    defer if (request.prepared_request_body == null) alloc.free(payload);
    const auth = if (request.credential.secret()) |credential|
        try secret.allocPrint(alloc, "Bearer {s}", .{credential})
    else
        null;
    defer if (auth) |value| secret.zeroAndFree(alloc, value);

    var headers: std.ArrayList(std.http.Header) = .empty;
    defer headers.deinit(alloc);
    try headers.appendSlice(alloc, &.{
        .{ .name = "content-type", .value = "application/json" },
        .{ .name = "HTTP-Referer", .value = "https://github.com/vercel-labs/fx" },
        .{ .name = "X-Title", .value = "fx" },
        .{ .name = "ai-gateway-protocol-version", .value = "0.0.1" },
        .{ .name = "ai-language-model-specification-version", .value = "4" },
        .{ .name = "ai-language-model-id", .value = request.model },
        .{ .name = "ai-language-model-streaming", .value = "true" },
    });
    if (auth) |value| try headers.append(alloc, .{ .name = "authorization", .value = value });
    if (request.credential.tenant()) |team| if (team.len > 0) try headers.append(alloc, .{ .name = "x-vercel-ai-gateway-team", .value = team });
    if (request.session_id) |session_id| if (session_id.len > 0) try headers.appendSlice(alloc, &.{
        .{ .name = "x-session-id", .value = session_id },
        .{ .name = "x-session-affinity", .value = session_id },
    });
    var trace_headers: [gateway_client.agent_trace_headers_max]std.http.Header = undefined;
    try headers.appendSlice(alloc, gateway_client.agentTraceHeaders(&trace_headers, request.session_id, request.agent_trace));

    const opened = try openPost(alloc, transport, request, context.endpoint.url(), headers.items, payload);
    defer transport.close(opened.handle);
    if (opened.status != .ok) {
        const body = try readErrorBody(alloc, transport, opened.handle, request);
        // Gateway reports the last provider it tried, so a provider's size
        // rejection can arrive as a 400 from a later fallback. A 429 whose
        // body names a used-up quota is not a rate limit a wait outlives.
        const kind = gateway_client.httpFailureKind(alloc, stream_provider.FailureKind.fromHttpStatus(opened.status), body);
        const size_rejected = kind == .invalid_request and vercel_failure_diagnostics.providerRejectedRequestSize(alloc, body);
        const detail = try chat_completions_protocol.redactOwnedErrorBody(alloc, body, request.credential.secret());
        return .{ .failed = .{
            .kind = if (size_rejected) .request_too_large else kind,
            .daily_limit = gateway_error_format.namesTokenPassWindowLimit(alloc, opened.status, detail),
            .http_status = opened.status,
            .detail = detail,
            .retry_after_seconds = opened.retry_after_seconds,
            .ownership = .owned,
        } };
    }

    var reader: HostStreamReader = undefined;
    reader.init(
        transport,
        opened.handle,
        request.cancel_flag,
        request.deadline,
        request.cooperative_pulse,
    );
    reader.stop_flag = request.stop_flag;
    defer reader.deinit();
    var events = request.events;
    const completion = gateway_client.consumeGatewaySseStream(
        alloc,
        &reader.interface,
        &events,
        stream_provider.EventSink.onContentChunk,
        stream_provider.EventSink.onToolStart,
        stream_provider.EventSink.onReasoningChunk,
        stream_provider.EventSink.onReasoningStart,
        stream_provider.EventSink.onProviderToolResult,
        stream_provider.EventSink.onProviderToolStart,
        request.cancel_flag,
        request.stop_flag,
        request.content_capture_limit,
        .{ .messages = request.messages, .current_turn_messages = request.current_turn_messages },
        request.credential.secret(),
        request.model,
        .{
            .relaxed = request.relaxed_repetition_limit,
            .fingerprint_out = &request.attempt_evidence.repetition_fingerprint,
        },
    ) catch |err| switch (err) {
        error.ReadFailed => return readFailure(&reader, request.cancel_flag),
        else => return err,
    };
    var completed: stream_provider.Result = .{ .completed = .{
        .completion = completion,
        .ownership = .owned,
    } };
    // An error event can quote the key this request sent, as an error body
    // can. A host-managed request carries no key here, and only tokens of a
    // known shape are masked; the host masks its own key.
    chat_completions_protocol.redactCompletionFailureDetail(alloc, &completed.completed.completion, request.credential.secret()) catch |err| {
        completed.deinit(alloc);
        return err;
    };
    signalConsumed(transport, opened.handle, request, completed.completed.completion);
    return completed.removedBlockAsRefusal(alloc);
}

pub const OpenedPost = struct {
    handle: i32,
    status: std.http.Status,
    retry_after_seconds: ?u64 = null,
};

/// Admits the request, sends one POST through the host and waits for its HTTP
/// status. On success the caller owns `handle` and must close it with
/// `transport.close`; on error the handle is already closed. Headers reach the
/// host as a JSON list of `{name, value}` objects.
pub fn openPost(
    alloc: Allocator,
    transport: Transport,
    request: stream_provider.ModelRequest,
    endpoint: []const u8,
    headers: []const std.http.Header,
    payload: []const u8,
) !OpenedPost {
    // The headers hold the request's `authorization`.
    var wiping: secret.Wiping = .init(alloc);
    var headers_json: std.Io.Writer.Allocating = .init(wiping.allocator());
    defer headers_json.deinit();
    try text_utils.writeJsonCompact(headers, &headers_json.writer);

    try refuseOnceCancelled(request.cancel_flag, request.cooperative_pulse);
    try request.admission.admit();
    if (!request.delivery.beginDelivery()) return error.Cancelled;
    const handle = try transport.open("POST", endpoint, headers_json.writer.buffered(), payload);
    if (handle < 0) return error.HostStreamFailed;
    errdefer transport.close(handle);

    var status_code: u16 = 0;
    while (true) {
        if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;
        if (deadlineExpired(request.deadline)) return error.Timeout;
        const status_result = transport.status(handle, &status_code);
        if (status_result == 1) break;
        if (status_result == -2) return error.Cancelled;
        if (status_result < 0) return error.HostStreamFailed;
        try pulse(request.cooperative_pulse);
    }
    request.delivery.confirmDelivery();
    const http_status = httpStatus(status_code) orelse return error.HostStreamFailed;
    const retry_after: ?u64 = if (transport.retry_after_fn) |read| blk: {
        const seconds = read(transport.context, handle);
        break :blk if (seconds < 0) null else @intCast(seconds);
    } else null;
    return .{ .handle = handle, .status = http_status, .retry_after_seconds = retry_after };
}

const GetResponse = struct {
    status: std.http.Status,
    /// Owned by the caller.
    body: []u8,
};

/// Sends one GET through the host and reads its whole body, up to
/// `max_body_bytes`. A body over the limit fails with `error.ResponseTooLarge`,
/// so a caller can tell a size cap from a failed stream. Checks `cancel_flag`
/// and `deadline` before every host call, and pulses while the host has nothing
/// ready, so a single-threaded runtime keeps serving input meanwhile. Headers
/// reach the host as a JSON list of `{name, value}` objects. The handle is
/// closed before returning.
pub fn getBounded(
    alloc: Allocator,
    transport: Transport,
    url: []const u8,
    headers: []const std.http.Header,
    max_body_bytes: usize,
    cancel_flag: *std.atomic.Value(bool),
    deadline: ?std.Io.Clock.Timestamp,
    cooperative_pulse: ?stream_provider.CooperativePulse,
) !GetResponse {
    // The headers hold the request's `authorization`.
    var wiping: secret.Wiping = .init(alloc);
    var headers_json: std.Io.Writer.Allocating = .init(wiping.allocator());
    defer headers_json.deinit();
    try text_utils.writeJsonCompact(headers, &headers_json.writer);

    try refuseOnceCancelled(cancel_flag, cooperative_pulse);
    const handle = try transport.open("GET", url, headers_json.writer.buffered(), "");
    if (handle < 0) return error.HostStreamFailed;
    defer transport.close(handle);

    var status_code: u16 = 0;
    while (true) {
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;
        if (deadlineExpired(deadline)) return error.Timeout;
        const status_result = transport.status(handle, &status_code);
        if (status_result == 1) break;
        if (status_result == -2) return error.Cancelled;
        if (status_result < 0) return error.HostStreamFailed;
        try pulse(cooperative_pulse);
    }
    const http_status = httpStatus(status_code) orelse return error.HostStreamFailed;
    const body = try readBoundedBody(alloc, transport, handle, max_body_bytes, cancel_flag, deadline, cooperative_pulse);
    return .{ .status = http_status, .body = body };
}

/// Reads a non-success response body, bounded. The caller owns the bytes.
pub fn readErrorBody(
    alloc: Allocator,
    transport: Transport,
    handle: i32,
    request: stream_provider.ModelRequest,
) ![]u8 {
    return readBody(alloc, transport, handle, max_error_body_bytes, request.cancel_flag, request.deadline, request.cooperative_pulse);
}

/// The failure for a request the provider refused, from the `body` that
/// `readErrorBody` read, which this takes over. The body can quote the
/// credential the request sent, so the detail masks it as the direct paths'
/// details do, and the raw body goes back wiped. The result owns the detail.
pub fn refusedFailure(alloc: Allocator, opened: OpenedPost, request: stream_provider.ModelRequest, body: []u8) Allocator.Error!stream_provider.Result {
    const kind = gateway_client.httpFailureKind(alloc, .fromHttpStatus(opened.status), body);
    return .{ .failed = .{
        .kind = kind,
        .http_status = opened.status,
        .detail = try chat_completions_protocol.redactOwnedErrorBody(alloc, body, request.credential.secret()),
        .retry_after_seconds = opened.retry_after_seconds,
        .ownership = .owned,
    } };
}

test "a refusal's detail masks the credential its body quotes, and the raw body goes back wiped" {
    const testing_allocator = @import("../core/shared/testing_allocator.zig");
    var fake = @import("host_transport_testing.zig").FakeTransport{ .responses = &.{} };
    defer fake.deinit();
    const request = fake.request(.{ .direct = .{ .secret_bytes = "SECRET_MARK", .source = .chatgpt_subscription } });
    for ([_][]const u8{
        "{\"error\":{\"message\":\"token SECRET_MARK was refused\"}}",
        "{\"error\":{\"message\":\"token \\u0053ECRET_MARK was refused\"}}",
        "token SECRET_MARK was refused",
    }) |raw| {
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        const alloc = scan.allocator();
        var result = try refusedFailure(alloc, .{ .handle = 1, .status = .unauthorized }, request, try alloc.dupe(u8, raw));
        try std.testing.expectEqual(stream_provider.FailureKind.unauthorized, result.failed.kind);
        try std.testing.expect(std.mem.find(u8, result.failed.detail.?, "was refused") != null);
        // Freed through the scan too: a detail that kept the token would count.
        result.deinit(alloc);
        try scan.expectWiped();
    }
}

/// Streams that end on an error event quoting `SECRET_MARK`, plain and as a
/// JSON escape that only the parse decodes.
const test_quoting_error_streams = [_][]const u8{
    "data: {\"type\":\"error\",\"error\":{\"code\":\"invalid_api_key\",\"message\":\"refused SECRET_MARK\"}}\n\n" ++ test_error_finish,
    "data: {\"type\":\"error\",\"error\":{\"code\":\"invalid_api_key\",\"message\":\"refused \\u0053ECRET_MARK\"}}\n\n" ++ test_error_finish,
};
const test_error_finish = "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"error\",\"raw\":\"provider_error\"}}\n\ndata: [DONE]\n\n";

fn refuseTestBuild(_: Allocator, _: stream_provider.RequestData) ![]u8 {
    return error.UnexpectedRequest;
}

test "a completed reply's detail masks the credential its error event quotes, and the unmasked copy goes back wiped" {
    const testing_allocator = @import("../core/shared/testing_allocator.zig");
    for (test_quoting_error_streams) |wire| {
        var fake = @import("host_transport_testing.zig").FakeTransport{ .responses = &.{.{ .status = 200, .body = wire }} };
        defer fake.deinit();
        var context = initContext(refuseTestBuild, .{ .fixed = "https://example.invalid" }, fake.transport());
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        const alloc = scan.allocator();
        var result = try stream(&context, alloc, fake.request(.{ .direct = .{ .secret_bytes = "SECRET_MARK", .source = .ai_gateway_api_key } }));
        const completion = result.completed.completion;
        const detail = completion.provider_failure_detail orelse "";
        const finished_failed = completion.finish_reason.? == .provider_error;
        const masked = std.mem.find(u8, detail, "invalid_api_key: refused") != null and std.mem.find(u8, detail, "SECRET_MARK") == null;
        result.deinit(alloc);
        try std.testing.expect(finished_failed);
        try std.testing.expect(masked);
        try scan.expectWiped();
    }
}

test "a host-managed completed reply keeps the detail its error event sent, which the host masks" {
    var fake = @import("host_transport_testing.zig").FakeTransport{ .responses = &.{.{ .status = 200, .body = test_quoting_error_streams[0] }} };
    defer fake.deinit();
    var context = initContext(refuseTestBuild, .{ .fixed = "https://example.invalid" }, fake.transport());
    var result = try stream(&context, std.testing.allocator, fake.request(.host_managed));
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@import("../core/shared/types.zig").ProviderFinishReason.provider_error, result.completed.completion.finish_reason.?);
    try std.testing.expectEqualStrings("invalid_api_key: refused SECRET_MARK", result.completed.completion.provider_failure_detail.?);
}

/// Where the Gateway client cuts a failure detail: its limit
/// (`types.provider_failure_detail_max_bytes`) less the "..." that marks the
/// cut. The tests below check that it stays.
const test_gateway_detail_limit = @import("../core/shared/types.zig").provider_failure_detail_max_bytes;
const test_gateway_detail_cut = test_gateway_detail_limit - "...".len;
const test_cut_key = "SECRET_MARK_0123456789";

/// The detail of a completed reply whose error event's message is `message`,
/// from a request that sent `test_cut_key`. The caller frees it.
fn testCompletedDetail(alloc: Allocator, message: []const u8) ![]u8 {
    const wire = try alloc.print("data: {{\"type\":\"error\",\"error\":{{\"code\":\"invalid_api_key\",\"message\":\"{s}\"}}}}\n\n{s}", .{ message, test_error_finish });
    defer alloc.free(wire);
    var fake = @import("host_transport_testing.zig").FakeTransport{ .responses = &.{.{ .status = 200, .body = wire }} };
    defer fake.deinit();
    var context = initContext(refuseTestBuild, .{ .fixed = "https://example.invalid" }, fake.transport());
    var result = try stream(&context, alloc, fake.request(.{ .direct = .{ .secret_bytes = test_cut_key, .source = .ai_gateway_api_key } }));
    defer result.deinit(alloc);
    return alloc.dupe(u8, result.completed.completion.provider_failure_detail.?);
}

test "a completed reply's detail cut inside the key it quotes shows none of the key's bytes" {
    const raw_answer_testing = @import("raw_answer_testing.zig");
    const alloc = std.testing.allocator;
    const stars: [test_cut_key.len]u8 = @splat('*');
    for ([_]bool{ false, true }) |escaped| for ([_]usize{ 1, 9, test_cut_key.len - 1 }) |before_cut| {
        // The detail reads `invalid_api_key: <message>`, and the key starts
        // `before_cut` bytes before the cut.
        const at = test_gateway_detail_cut - before_cut - "invalid_api_key: ".len;
        const message = try raw_answer_testing.messageQuotingAt(alloc, test_cut_key, at, escaped, 40);
        defer alloc.free(message);
        const detail = try testCompletedDetail(alloc, message);
        defer alloc.free(detail);
        try std.testing.expectEqual(@as(usize, test_gateway_detail_limit), detail.len);
        try std.testing.expect(std.mem.endsWith(u8, detail, "..."));
        // The cut keeps the key's first bytes as asterisks, as a whole key's mask shows them.
        try std.testing.expectEqualStrings(stars[0..before_cut], detail[test_gateway_detail_cut - before_cut .. test_gateway_detail_cut]);
        try std.testing.expectEqual(@as(u8, ' '), detail[test_gateway_detail_cut - before_cut - 1]);
    };
}

test "a completed reply's detail with no key near its cut keeps every byte it showed before" {
    const raw_answer_testing = @import("raw_answer_testing.zig");
    const alloc = std.testing.allocator;
    // The key sits near the start and the cut falls in the trailing words.
    const message = try raw_answer_testing.messageQuotingAt(alloc, test_cut_key, 40, false, 2000);
    defer alloc.free(message);
    const detail = try testCompletedDetail(alloc, message);
    defer alloc.free(detail);
    const filler: [39]u8 = @splat('x');
    const stars: [test_cut_key.len]u8 = @splat('*');
    const head = "invalid_api_key: " ++ &filler ++ " " ++ &stars ++ " ";
    const tail: [test_gateway_detail_cut - head.len]u8 = @splat('y');
    try std.testing.expectEqualStrings(head ++ &tail ++ "...", detail);
}

test "a 429 refusal that names a quota wipes every copy its parse decoded from the body" {
    const testing_allocator = @import("../core/shared/testing_allocator.zig");
    var fake = @import("host_transport_testing.zig").FakeTransport{ .responses = &.{} };
    defer fake.deinit();
    // The marker is not the token, so no mask removes it: only wipes keep it
    // out of the blocks given back. The escape makes the parse decode a copy.
    const request = fake.request(.{ .direct = .{ .secret_bytes = "token-not-quoted", .source = .chatgpt_subscription } });
    const raw = "{\"error\":{\"code\":\"insufficient_quota\",\"message\":\"\\u0053ECRET_MARK is out of credit\"}}";
    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    const alloc = scan.allocator();
    var result = try refusedFailure(alloc, .{ .handle = 1, .status = .too_many_requests }, request, try alloc.dupe(u8, raw));
    defer result.deinit(alloc);
    try std.testing.expectEqual(stream_provider.FailureKind.quota_exhausted, result.failed.kind);
    // The detail keeps the body's own text; every other block went back wiped.
    try scan.expectWiped();
}

test "a refusal keeps the response's Retry-After" {
    var fake = @import("host_transport_testing.zig").FakeTransport{ .responses = &.{} };
    defer fake.deinit();
    const alloc = std.testing.allocator;
    const opened: OpenedPost = .{ .handle = 1, .status = .too_many_requests, .retry_after_seconds = 30 };
    var result = try refusedFailure(alloc, opened, fake.request(.host_managed), try alloc.dupe(u8, "{\"error\":{\"message\":\"slow down\"}}"));
    defer result.deinit(alloc);
    try std.testing.expectEqual(stream_provider.FailureKind.rate_limited, result.failed.kind);
    try std.testing.expectEqual(@as(?u64, 30), result.failed.retry_after_seconds);
    try std.testing.expectEqual(@as(?std.http.Status, .too_many_requests), result.failed.http_status);
}

const ReadFailure = error{ Timeout, Cancelled, HostStreamFailed };

/// Names why a `HostStreamReader` stopped with `error.ReadFailed`.
pub fn readFailure(reader: *const HostStreamReader, cancel_flag: *std.atomic.Value(bool)) ReadFailure {
    if (reader.timed_out) return error.Timeout;
    if (cancel_flag.load(.seq_cst) or reader.isStopped() or reader.aborted) return error.Cancelled;
    return error.HostStreamFailed;
}

/// Tells the host a response was consumed in full, once the completion is valid
/// and uncancelled, so it may release the response before the stream closes.
pub fn signalConsumed(
    transport: Transport,
    handle: i32,
    request: stream_provider.ModelRequest,
    completion: @import("../core/shared/types.zig").ModelCompletion,
) void {
    const types = @import("../core/shared/types.zig");
    if (transport.consumed_fn != null and
        !stream_provider.isStopped(request.cancel_flag, request.stop_flag) and
        types.classifyProviderCompletion(completion) == .completed and
        types.authoritativeToolAdmission(completion) == .admitted and
        completion.provider_failure_cause == null)
    {
        transport.consumed(handle);
    }
}

test "host statuses outside 100 to 599 are not HTTP statuses" {
    for ([_]u16{ 0, 99, 600, 1023, 1024, 65535 }) |code| {
        try std.testing.expectEqual(@as(?std.http.Status, null), httpStatus(code));
    }
    try std.testing.expectEqual(@as(?std.http.Status, .@"continue"), httpStatus(100));
    try std.testing.expectEqual(@as(?std.http.Status, .ok), httpStatus(200));
    try std.testing.expectEqual(@as(u16, 599), @backingInt(httpStatus(599).?));
}

test "the host stream prices a Gateway request at its confirmed debit, as the native one does" {
    const Fake = struct {
        body: []const u8,
        offset: usize = 0,
        cancel_flag: std.atomic.Value(bool) = .init(false),

        fn build(_: Allocator, _: stream_provider.RequestData) ![]u8 {
            return error.UnexpectedRequest;
        }
        fn open(_: ?*anyopaque, _: []const u8, _: []const u8, _: []const u8, _: []const u8) !i32 {
            return 1;
        }
        fn status(_: ?*anyopaque, _: i32, status_out: *u16) i32 {
            status_out.* = 200;
            return 1;
        }
        fn next(raw: ?*anyopaque, _: i32, out: []u8) i32 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const len = @min(out.len, self.body.len - self.offset);
            @memcpy(out[0..len], self.body[self.offset..][0..len]);
            self.offset += len;
            return @intCast(len);
        }
        fn close(_: ?*anyopaque, _: i32) void {}
        fn emit(_: *anyopaque, _: stream_provider.Event) void {}
        fn admit(_: *anyopaque) !void {}
    };
    const body = "data: {\"type\":\"text-start\",\"id\":\"t\",\"providerMetadata\":{\"gateway\":{\"generationId\":\"gen_01ARZ3NDEKTSV4RRFFQ69G5FAV\"}}}\n\n" ++
        "data: {\"type\":\"text-delta\",\"id\":\"t\",\"delta\":\"answer\"}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"},\"providerMetadata\":{\"gateway\":{\"cost\":\"0.011\",\"surchargeCost\":\"0.001\",\"gatewayCost\":\"0.012\"}}}\n\n";
    var fake: Fake = .{ .body = body };
    var context = initContext(Fake.build, .{ .fixed = "https://example.invalid" }, .{
        .context = &fake,
        .open_fn = Fake.open,
        .status_fn = Fake.status,
        .next_fn = Fake.next,
        .close_fn = Fake.close,
    });
    var delivery: stream_provider.DeliveryCertainty = .init();
    var attempt: stream_provider.AttemptEvidence = .{};
    var result = try stream(&context, std.testing.allocator, .{
        .credential = .host_managed,
        .model = "fixture-model",
        .retry_count = 0,
        .messages = &.{},
        .tool_choice = .auto,
        .provider_options = .{},
        .prepared_request_body = "{}",
        .trace_ctx = .{},
        .content_capture_limit = null,
        .delivery = &delivery,
        .attempt_evidence = &attempt,
        .events = .{ .context = &fake, .emit_fn = Fake.emit },
        .admission = .{ .context = &fake, .admit_fn = Fake.admit },
        .cancel_flag = &fake.cancel_flag,
    });
    defer result.deinit(std.testing.allocator);
    const price = result.completed.completion.price;
    try std.testing.expectEqual(@as(u128, 12_000_000_000), price.reported.value.pico);
    try std.testing.expectEqualStrings("answer", result.completed.completion.content.?);
    try std.testing.expect(attempt.stopped_receipt == null);
}

test "host provider signals logical consumption only after valid uncancelled completion" {
    const FakeTransport = struct {
        body: []const u8,
        status_code: u16 = 200,
        offset: usize = 0,
        read_error: ?i32 = null,
        cancel_on_content: bool = false,
        cancel_flag: std.atomic.Value(bool) = .init(false),
        consumed_calls: usize = 0,
        consumed_handle: ?i32 = null,
        consumed_after_close: bool = false,
        eof_calls: usize = 0,
        close_calls: usize = 0,
        content_calls: usize = 0,
        content_calls_at_consumption: usize = 0,

        fn build(_: Allocator, _: stream_provider.RequestData) ![]u8 {
            return error.UnexpectedRequest;
        }
        fn open(_: ?*anyopaque, _: []const u8, _: []const u8, _: []const u8, _: []const u8) !i32 {
            return 7;
        }
        fn status(raw: ?*anyopaque, _: i32, status_out: *u16) i32 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            status_out.* = self.status_code;
            return 1;
        }
        fn next(raw: ?*anyopaque, _: i32, out: []u8) i32 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const len = @min(out.len, self.body.len - self.offset);
            if (len == 0) {
                if (self.read_error) |err| return err;
                self.eof_calls += 1;
                return 0;
            }
            @memcpy(out[0..len], self.body[self.offset..][0..len]);
            self.offset += len;
            return @intCast(len);
        }
        fn close(raw: ?*anyopaque, _: i32) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.close_calls += 1;
        }
        fn consumed(raw: ?*anyopaque, handle: i32) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.consumed_calls += 1;
            self.consumed_handle = handle;
            self.consumed_after_close = self.close_calls != 0;
            self.content_calls_at_consumption = self.content_calls;
        }
        fn emit(raw: *anyopaque, event: stream_provider.Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (event == .content_delta) {
                self.content_calls += 1;
                if (self.cancel_on_content) self.cancel_flag.store(true, .seq_cst);
            }
        }
        fn admit(_: *anyopaque) !void {}
    };
    const text = "data: {\"type\":\"text-delta\",\"id\":\"t\",\"delta\":\"answer\"}\n\n";
    const stop = "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n\n";
    const cases = [_]struct {
        body: []const u8,
        status: u16 = 200,
        read_error: ?i32 = null,
        cancel_on_content: bool = false,
        optional_callback: bool = true,
        expected_consumed: bool = false,
        expected_error: ?anyerror = null,
    }{
        .{ .body = text ++ stop, .expected_consumed = true },
        .{ .body = "data: {\"type\":\"tool-call\",\"toolCallId\":\"c\",\"toolName\":\"test_tool\",\"input\":{}}\n\n" ++
            "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"tool-calls\"}}\n\n", .expected_consumed = true },
        .{ .body = text ++ "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"other\"}}\n\n", .expected_consumed = true },
        .{ .body = text ++ stop, .optional_callback = false },
        .{ .body = text },
        .{ .body = "data: [DONE]\n\n" },
        .{ .body = text ++ "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"error\"}}\n\n" },
        .{ .body = text ++ "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"content-filter\"}}\n\n" },
        .{ .body = text ++ "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"length\"}}\n\n" },
        .{ .body = "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"tool-calls\"}}\n\n" },
        .{ .body = text ++ "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"},\"code\":\"gateway_stream_timeout\"}\n\n" },
        // A call with an empty id gets an fx id, so the reply is valid.
        .{ .body = "data: {\"type\":\"tool-call\",\"toolCallId\":\"\",\"toolName\":\"test_tool\",\"input\":{}}\n\n" ++
            "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"tool-calls\"}}\n\n", .expected_consumed = true },
        .{ .body = text ++ stop, .cancel_on_content = true },
        .{ .body = "upstream failure", .status = 500 },
        .{ .body = text ++ stop, .status = 0, .expected_error = error.HostStreamFailed },
        .{ .body = text ++ stop, .status = 1024, .expected_error = error.HostStreamFailed },
        .{ .body = text ++ stop, .status = 65535, .expected_error = error.HostStreamFailed },
        .{ .body = text, .read_error = -1, .expected_error = error.HostStreamFailed },
        .{ .body = "data: {not-json}\n\n", .expected_error = error.MalformedGatewaySseEvent },
    };
    for (cases, 0..) |case, index| {
        var fake: FakeTransport = .{
            .body = case.body,
            .status_code = case.status,
            .read_error = case.read_error,
            .cancel_on_content = case.cancel_on_content,
        };
        errdefer std.debug.print("failed case: {d}, consumed={d} eof={d} closed={d}\n", .{ index, fake.consumed_calls, fake.eof_calls, fake.close_calls });
        var context = initContext(FakeTransport.build, .{ .fixed = "https://example.invalid" }, .{
            .context = &fake,
            .open_fn = FakeTransport.open,
            .status_fn = FakeTransport.status,
            .next_fn = FakeTransport.next,
            .close_fn = FakeTransport.close,
            .consumed_fn = if (case.optional_callback) FakeTransport.consumed else null,
        });
        var delivery: stream_provider.DeliveryCertainty = .init();
        var attempt: stream_provider.AttemptEvidence = .{};
        const result = stream(&context, std.testing.allocator, .{
            .credential = .host_managed,
            .model = "fixture-model",
            .retry_count = 0,
            .messages = &.{},
            .tool_choice = .auto,
            .provider_options = .{},
            .prepared_request_body = "{}",
            .trace_ctx = .{},
            .content_capture_limit = null,
            .delivery = &delivery,
            .attempt_evidence = &attempt,
            .events = .{ .context = &fake, .emit_fn = FakeTransport.emit },
            .admission = .{ .context = &fake, .admit_fn = FakeTransport.admit },
            .cancel_flag = &fake.cancel_flag,
        });
        if (case.expected_error) |expected| {
            try std.testing.expectError(expected, result);
        } else {
            var owned = try result;
            defer owned.deinit(std.testing.allocator);
        }
        try std.testing.expectEqual(@as(usize, @intFromBool(case.expected_consumed)), fake.consumed_calls);
        try std.testing.expectEqual(if (case.expected_consumed) @as(?i32, 7) else null, fake.consumed_handle);
        try std.testing.expect(!fake.consumed_after_close);
        try std.testing.expectEqual(@as(usize, 1), fake.close_calls);
        if (case.expected_consumed) {
            try std.testing.expectEqual(fake.content_calls, fake.content_calls_at_consumption);
            try std.testing.expectEqual(@as(usize, 0), fake.eof_calls);
        }
    }
}

test "AI Gateway reasoning start: an encrypted or redacted reasoning-start with no text says so before the answer" {
    const FakeTransport = struct {
        body: []const u8,
        offset: usize = 0,
        cancel_flag: std.atomic.Value(bool) = .init(false),
        kinds: std.ArrayList(u8) = .empty,
        failed: bool = false,

        fn build(_: Allocator, _: stream_provider.RequestData) ![]u8 {
            return error.UnexpectedRequest;
        }
        fn open(_: ?*anyopaque, _: []const u8, _: []const u8, _: []const u8, _: []const u8) !i32 {
            return 7;
        }
        fn status(_: ?*anyopaque, _: i32, status_out: *u16) i32 {
            status_out.* = 200;
            return 1;
        }
        fn next(raw: ?*anyopaque, _: i32, out: []u8) i32 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const len = @min(out.len, self.body.len - self.offset);
            @memcpy(out[0..len], self.body[self.offset..][0..len]);
            self.offset += len;
            return @intCast(len);
        }
        fn close(_: ?*anyopaque, _: i32) void {}
        fn emit(raw: *anyopaque, event: stream_provider.Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.kinds.print(std.testing.allocator, "{s};", .{@tagName(event)}) catch {
                self.failed = true;
            };
        }
        fn admit(_: *anyopaque) !void {}
    };
    const body =
        "data: {\"type\":\"reasoning-start\",\"id\":\"r1\",\"providerMetadata\":{\"openai\":{\"itemId\":\"rs_1\",\"reasoningEncryptedContent\":\"opaque\"}}}\n\n" ++
        "data: {\"type\":\"reasoning-end\",\"id\":\"r1\"}\n\n" ++
        "data: {\"type\":\"reasoning-start\",\"id\":\"r2\",\"providerMetadata\":{\"anthropic\":{\"redactedData\":\"opaque\"}}}\n\n" ++
        "data: {\"type\":\"reasoning-end\",\"id\":\"r2\"}\n\n" ++
        "data: {\"type\":\"text-delta\",\"id\":\"t\",\"delta\":\"answer\"}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n\n";
    var fake: FakeTransport = .{ .body = body };
    defer fake.kinds.deinit(std.testing.allocator);
    var context = initContext(FakeTransport.build, .{ .fixed = "https://example.invalid" }, .{
        .context = &fake,
        .open_fn = FakeTransport.open,
        .status_fn = FakeTransport.status,
        .next_fn = FakeTransport.next,
        .close_fn = FakeTransport.close,
        .consumed_fn = null,
    });
    var delivery: stream_provider.DeliveryCertainty = .init();
    var attempt: stream_provider.AttemptEvidence = .{};
    var result = try stream(&context, std.testing.allocator, .{
        .credential = .host_managed,
        .model = "fixture-model",
        .retry_count = 0,
        .messages = &.{},
        .tool_choice = .auto,
        .provider_options = .{},
        .prepared_request_body = "{}",
        .trace_ctx = .{},
        .content_capture_limit = null,
        .delivery = &delivery,
        .attempt_evidence = &attempt,
        .events = .{ .context = &fake, .emit_fn = FakeTransport.emit },
        .admission = .{ .context = &fake, .admit_fn = FakeTransport.admit },
        .cancel_flag = &fake.cancel_flag,
    });
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(!fake.failed);
    try std.testing.expectEqualStrings("reasoning_started;reasoning_started;content_delta;", fake.kinds.items);
}

fn buildRequest(
    raw: ?*anyopaque,
    alloc: Allocator,
    request: stream_provider.RequestData,
) anyerror![]u8 {
    const context: *ProviderContext = @ptrCast(@alignCast(raw.?));
    return context.build_fn(alloc, request);
}

/// The check every request through the host makes before it opens, so no
/// request leaves after a cancel the pulse learns of, as `net_proxy.open`
/// holds every request once a close saved the turns
/// (`tests/tla/recovery/HeadlessClose.tla` NoStepAfterClose).
fn refuseOnceCancelled(cancel_flag: *std.atomic.Value(bool), cooperative_pulse: ?stream_provider.CooperativePulse) !void {
    if (try stream_provider.cancelledAfterPulse(cancel_flag, cooperative_pulse)) return error.Cancelled;
}

fn pulse(value: ?stream_provider.CooperativePulse) !void {
    if (value) |callback| try callback.pulse();
}

pub fn deadlineExpired(deadline: ?std.Io.Clock.Timestamp) bool {
    const value = deadline orelse return false;
    const now = std.Io.Clock.Timestamp.now(io_mod.getIo(), value.clock);
    return !std.Io.Clock.Timestamp.compare(now, .lt, value);
}

/// Reads a response body whole, failing once it exceeds `max_bytes`. The
/// caller owns the bytes.
fn readBody(
    alloc: Allocator,
    transport: Transport,
    handle: i32,
    max_bytes: usize,
    cancel_flag: *std.atomic.Value(bool),
    deadline: ?std.Io.Clock.Timestamp,
    cooperative_pulse: ?stream_provider.CooperativePulse,
) ![]u8 {
    return readBoundedBody(alloc, transport, handle, max_bytes, cancel_flag, deadline, cooperative_pulse) catch |err| switch (err) {
        error.ResponseTooLarge => error.HostStreamFailed,
        else => |other| other,
    };
}

/// `readBody`, but a body over `max_bytes` fails with `error.ResponseTooLarge`.
fn readBoundedBody(
    alloc: Allocator,
    transport: Transport,
    handle: i32,
    max_bytes: usize,
    cancel_flag: *std.atomic.Value(bool),
    deadline: ?std.Io.Clock.Timestamp,
    cooperative_pulse: ?stream_provider.CooperativePulse,
) ![]u8 {
    // A refusal's body can quote the key; each block it grows out of, and a
    // partial body on an error, goes back wiped.
    var wiping: secret.Wiping = .init(alloc);
    const wiped = wiping.allocator();
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(wiped);
    var chunk: [4096]u8 = undefined;
    defer std.crypto.secureZero(u8, &chunk);
    while (true) {
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;
        if (deadlineExpired(deadline)) return error.Timeout;
        const count = transport.next(handle, &chunk);
        if (count == -3) {
            try pulse(cooperative_pulse);
            continue;
        }
        if (count == -2) return error.Cancelled;
        if (count < 0) return error.HostStreamFailed;
        if (count == 0) break;
        const len: usize = @intCast(count);
        if (len > max_bytes - out.items.len) return error.ResponseTooLarge;
        try out.appendSlice(wiped, chunk[0..len]);
    }
    return out.toOwnedSlice(wiped);
}

/// Adapts one open host response into a `std.Io.Reader` that honors the
/// request's cancellation, deadline and cooperative pulses.
pub const HostStreamReader = struct {
    transport: Transport = undefined,
    handle: i32 = -1,
    cancel_flag: *std.atomic.Value(bool) = undefined,
    stop_flag: ?*const std.atomic.Value(bool) = null,
    deadline: ?std.Io.Clock.Timestamp = null,
    cooperative_pulse: ?stream_provider.CooperativePulse = null,
    last_cooperative_pulse: ?std.Io.Clock.Timestamp = null,
    aborted: bool = false,
    timed_out: bool = false,
    buffer: [16 * 1024]u8 = undefined,
    interface: std.Io.Reader = undefined,

    pub fn init(
        self: *@This(),
        transport: Transport,
        handle: i32,
        cancel_flag: *std.atomic.Value(bool),
        deadline: ?std.Io.Clock.Timestamp,
        cooperative_pulse: ?stream_provider.CooperativePulse,
    ) void {
        self.* = .{
            .transport = transport,
            .handle = handle,
            .cancel_flag = cancel_flag,
            .deadline = deadline,
            .cooperative_pulse = cooperative_pulse,
            .last_cooperative_pulse = if (cooperative_pulse != null)
                std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake)
            else
                null,
        };
        self.interface = .{ .vtable = &.{ .stream = streamReader, .readVec = readVec }, .buffer = &self.buffer, .seek = 0, .end = 0 };
    }

    /// Wipes the bytes it read: the stream, an error event's too, can quote
    /// the key the request sent.
    pub fn deinit(self: *@This()) void {
        std.crypto.secureZero(u8, &self.buffer);
    }

    fn isStopped(self: *const @This()) bool {
        return stream_provider.isStopped(self.cancel_flag, self.stop_flag);
    }

    fn readVec(reader: *std.Io.Reader, data: [][]u8) std.Io.Reader.Error!usize {
        const self: *@This() = @alignCast(@fieldParentPtr("interface", reader));
        if (self.isStopped()) return self.abortRead();
        for (data) |dest| if (dest.len > 0) return self.readHost(dest);
        const dest = reader.buffer[reader.end..];
        if (dest.len == 0) return 0;
        const count = try self.readHost(dest);
        reader.end += count;
        return 0;
    }

    fn abortRead(self: *@This()) std.Io.Reader.Error {
        self.aborted = true;
        return error.ReadFailed;
    }

    fn abortDeadline(self: *@This()) std.Io.Reader.Error {
        self.timed_out = true;
        return error.ReadFailed;
    }

    fn pulseAt(self: *@This(), now: std.Io.Clock.Timestamp) !void {
        if (self.cooperative_pulse == null) return;
        self.last_cooperative_pulse = now;
        try pulse(self.cooperative_pulse);
    }

    fn pulseIfDueAt(self: *@This(), now: std.Io.Clock.Timestamp) !void {
        if (self.cooperative_pulse == null) return;
        const last_pulse = self.last_cooperative_pulse orelse return;
        const elapsed_ms = last_pulse.durationTo(now).raw.toMilliseconds();
        if (elapsed_ms < cooperative_pulse_interval_ms) return;
        try self.pulseAt(now);
    }

    fn readHost(self: *@This(), dest: []u8) std.Io.Reader.Error!usize {
        while (true) {
            if (self.isStopped()) return self.abortRead();
            if (deadlineExpired(self.deadline)) return self.abortDeadline();
            if (self.cooperative_pulse != null) {
                self.pulseIfDueAt(std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake)) catch return error.ReadFailed;
            }
            if (self.isStopped()) return self.abortRead();
            const count = self.transport.next(self.handle, dest);
            if (count == -3) {
                if (self.cooperative_pulse != null) {
                    self.pulseAt(std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake)) catch return error.ReadFailed;
                }
                continue;
            }
            if (count == -2) return self.abortRead();
            if (count < 0) return error.ReadFailed;
            if (count == 0) return error.EndOfStream;
            return @intCast(count);
        }
    }

    fn streamReader(reader: *std.Io.Reader, writer: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const dest = limit.slice(try writer.writableSliceGreedy(1));
        var data: [1][]u8 = .{dest};
        const count = readVec(reader, &data) catch |err| return err;
        writer.advance(count);
        return count;
    }
};

/// A host whose one response is a 500 with `body`.
const ErrorBodyTransport = struct {
    body: []const u8,
    offset: usize = 0,

    fn transport(self: *ErrorBodyTransport) Transport {
        return .{ .context = self, .open_fn = open, .status_fn = status, .next_fn = next, .close_fn = close };
    }

    fn open(_: ?*anyopaque, _: []const u8, _: []const u8, _: []const u8, _: []const u8) anyerror!i32 {
        return 1;
    }

    fn status(_: ?*anyopaque, _: i32, status_out: *u16) i32 {
        status_out.* = 500;
        return 1;
    }

    fn next(raw: ?*anyopaque, _: i32, out: []u8) i32 {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        const len = @min(out.len, self.body.len - self.offset);
        if (len == 0) return 0;
        @memcpy(out[0..len], self.body[self.offset..][0..len]);
        self.offset += len;
        return @intCast(len);
    }

    fn close(_: ?*anyopaque, _: i32) void {}
};

test "error response bodies are bounded" {
    const body = try std.testing.allocator.alloc(u8, max_error_body_bytes + 1);
    defer std.testing.allocator.free(body);
    @memset(body, 'x');
    var fake = ErrorBodyTransport{ .body = body };
    var cancel_flag = std.atomic.Value(bool).init(false);

    try std.testing.expectError(
        error.HostStreamFailed,
        readBody(std.testing.allocator, fake.transport(), 1, max_error_body_bytes, &cancel_flag, null, null),
    );
}

test "an error body read through the host is wiped as it grows, over the limit too" {
    const testing_allocator = @import("../core/shared/testing_allocator.zig");
    const raw_answer_testing = @import("raw_answer_testing.zig");
    for ([_]usize{ 16 * 1024, max_error_body_bytes }) |pad| {
        const body = try raw_answer_testing.echoingErrorBody(std.testing.allocator, "SECRET_MARK", pad);
        defer std.testing.allocator.free(body);
        var fake = ErrorBodyTransport{ .body = body };
        var cancel_flag = std.atomic.Value(bool).init(false);
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        if (readBody(scan.allocator(), fake.transport(), 1, max_error_body_bytes, &cancel_flag, null, null)) |read| {
            // The caller owns the body it read and frees it wiped.
            try std.testing.expect(pad < max_error_body_bytes);
            std.crypto.secureZero(u8, read);
            std.testing.allocator.free(read);
        } else |err| try std.testing.expectEqual(error.HostStreamFailed, err);
        try scan.expectWiped();
    }
}

test "a host stream reader wipes the chunk it read, which quotes the key, at deinit" {
    const chunk = "data: {\"error\":{\"message\":\"refused SECRET_MARK\"}}\n\n";
    var fake = ErrorBodyTransport{ .body = chunk };
    var cancel_flag = std.atomic.Value(bool).init(false);
    var reader: HostStreamReader = undefined;
    reader.init(fake.transport(), 1, &cancel_flag, null, null);
    const read = try reader.interface.peek(chunk.len);
    // The chunk landed in the reader's own buffer, so only deinit can wipe it.
    try std.testing.expect(std.mem.find(u8, &reader.buffer, "SECRET_MARK") != null);
    try std.testing.expectEqualStrings(chunk, read);
    reader.deinit();
    try std.testing.expect(std.mem.allEqual(u8, &reader.buffer, 0));
}

/// A host that answers one GET as a test scripts it.
const ScriptedGet = struct {
    pending_statuses: usize = 0,
    status_result: i32 = 1,
    not_ready_reads: usize = 0,
    chunks: []const []const u8 = &.{},
    chunk: usize = 0,
    opens: usize = 0,
    closes: usize = 0,
    method: []const u8 = "",
    headers_buf: [256]u8 = undefined,
    headers: []const u8 = "",
    body_len: usize = 0,

    fn transport(self: *ScriptedGet) Transport {
        return .{ .context = self, .open_fn = open, .status_fn = status, .next_fn = next, .close_fn = close };
    }

    fn open(raw: ?*anyopaque, method: []const u8, _: []const u8, headers: []const u8, body: []const u8) anyerror!i32 {
        const self: *ScriptedGet = @ptrCast(@alignCast(raw.?));
        self.opens += 1;
        self.method = method;
        @memcpy(self.headers_buf[0..headers.len], headers);
        self.headers = self.headers_buf[0..headers.len];
        self.body_len = body.len;
        return 7;
    }

    fn status(raw: ?*anyopaque, _: i32, status_out: *u16) i32 {
        const self: *ScriptedGet = @ptrCast(@alignCast(raw.?));
        if (self.pending_statuses > 0) {
            self.pending_statuses -= 1;
            return 0;
        }
        status_out.* = 200;
        return self.status_result;
    }

    fn next(raw: ?*anyopaque, _: i32, out: []u8) i32 {
        const self: *ScriptedGet = @ptrCast(@alignCast(raw.?));
        if (self.not_ready_reads > 0) {
            self.not_ready_reads -= 1;
            return -3;
        }
        if (self.chunk == self.chunks.len) return 0;
        const bytes = self.chunks[self.chunk];
        self.chunk += 1;
        @memcpy(out[0..bytes.len], bytes);
        return @intCast(bytes.len);
    }

    fn close(raw: ?*anyopaque, _: i32) void {
        const self: *ScriptedGet = @ptrCast(@alignCast(raw.?));
        self.closes += 1;
    }
};

/// Counts pulses, and sets `cancel_flag` on pulse number `cancel_at` when a
/// flag is given.
const CountingPulse = struct {
    count: usize = 0,
    cancel_flag: ?*std.atomic.Value(bool) = null,
    cancel_at: usize = 1,

    fn run(raw: *anyopaque) anyerror!void {
        const self: *CountingPulse = @ptrCast(@alignCast(raw));
        self.count += 1;
        if (self.count != self.cancel_at) return;
        if (self.cancel_flag) |flag| flag.store(true, .seq_cst);
    }

    fn callback(self: *CountingPulse) stream_provider.CooperativePulse {
        return .{ .ctx = self, .run = run };
    }
};

test "a host GET waits for its status and body while pulsing, then closes" {
    var host: ScriptedGet = .{ .pending_statuses = 2, .not_ready_reads = 1, .chunks = &.{ "hello ", "world" } };
    var pulses: CountingPulse = .{};
    var cancel_flag = std.atomic.Value(bool).init(false);
    const response = try getBounded(
        std.testing.allocator,
        host.transport(),
        "https://usage.example.test/v1/report",
        &.{.{ .name = "authorization", .value = "Bearer test-key" }},
        64,
        &cancel_flag,
        null,
        pulses.callback(),
    );
    defer std.testing.allocator.free(response.body);

    try std.testing.expectEqual(std.http.Status.ok, response.status);
    try std.testing.expectEqualStrings("hello world", response.body);
    try std.testing.expectEqualStrings("GET", host.method);
    try std.testing.expectEqualStrings("[{\"name\":\"authorization\",\"value\":\"Bearer test-key\"}]", host.headers);
    try std.testing.expectEqual(@as(usize, 0), host.body_len);
    // One before the open, two pending statuses, and one read with nothing ready.
    try std.testing.expectEqual(@as(usize, 4), pulses.count);
    try std.testing.expectEqual(@as(usize, 1), host.closes);
}

test "a host GET stops on cancellation, on a failed status and at its deadline" {
    const io = std.testing.io;
    const Case = struct {
        name: []const u8,
        host: ScriptedGet,
        cancelled_before: bool = false,
        /// The pulse that cancels, counted from 1; 0 for none.
        cancel_on_pulse: usize = 0,
        expired: bool = false,
        expected: anyerror,

        fn opens(self: @This()) usize {
            return if (self.cancelled_before or self.cancel_on_pulse == 1) 0 else 1;
        }
    };
    const cases = [_]Case{
        .{ .name = "cancelled before the request", .host = .{}, .cancelled_before = true, .expected = error.Cancelled },
        .{ .name = "cancelled in the pulse before the request", .host = .{}, .cancel_on_pulse = 1, .expected = error.Cancelled },
        .{ .name = "cancelled while it waits", .host = .{ .pending_statuses = 1 }, .cancel_on_pulse = 2, .expected = error.Cancelled },
        .{ .name = "a failed status", .host = .{ .status_result = -1 }, .expected = error.HostStreamFailed },
        .{ .name = "a status the host cancelled", .host = .{ .status_result = -2 }, .expected = error.Cancelled },
        .{ .name = "past its deadline", .host = .{ .pending_statuses = 1 }, .expired = true, .expected = error.Timeout },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        var host = case.host;
        var cancel_flag = std.atomic.Value(bool).init(case.cancelled_before);
        var pulses: CountingPulse = .{ .cancel_flag = if (case.cancel_on_pulse > 0) &cancel_flag else null, .cancel_at = case.cancel_on_pulse };
        const deadline: ?std.Io.Clock.Timestamp = if (case.expired) std.Io.Clock.Timestamp.now(io, .awake) else null;
        try std.testing.expectError(case.expected, getBounded(
            std.testing.allocator,
            host.transport(),
            "https://usage.example.test/v1/report",
            &.{},
            64,
            &cancel_flag,
            deadline,
            pulses.callback(),
        ));
        // A request that was sent is always closed, once.
        try std.testing.expectEqual(host.opens, host.closes);
        try std.testing.expectEqual(case.opens(), host.opens);
    }
}

test "a model request through the host pulses first and never opens once that pulse cancelled" {
    for ([_]bool{ false, true }) |cancel_in_pulse| {
        errdefer std.debug.print("failed case: cancel_in_pulse={}\n", .{cancel_in_pulse});
        var fake = @import("host_transport_testing.zig").FakeTransport{ .responses = &.{.{ .status = 200, .body = "" }} };
        defer fake.deinit();
        // The browser terminal's pulse is where it learns of `abort()`.
        var pulses: CountingPulse = .{ .cancel_flag = if (cancel_in_pulse) &fake.cancel_flag else null };
        var request = fake.request(.{ .direct = .{ .secret_bytes = "test-key" } });
        request.cooperative_pulse = pulses.callback();
        const opened = openPost(std.testing.allocator, fake.transport(), request, "https://example.invalid", &.{}, "{}");
        if (cancel_in_pulse) {
            try std.testing.expectError(error.Cancelled, opened);
            try std.testing.expectEqual(@as(usize, 0), fake.calls);
            try std.testing.expect(fake.delivery.load() != .possibly_sent);
        } else {
            const value = try opened;
            fake.transport().close(value.handle);
            try std.testing.expectEqual(@as(usize, 1), fake.calls);
        }
        try std.testing.expectEqual(@as(usize, 1), pulses.count);
    }
}

/// A pulse whose host loop failed, such as a terminal that hung up.
const FailingPulse = struct {
    count: usize = 0,

    fn run(raw: *anyopaque) anyerror!void {
        const self: *FailingPulse = @ptrCast(@alignCast(raw));
        self.count += 1;
        return error.TestPulseFailed;
    }

    fn callback(self: *FailingPulse) stream_provider.CooperativePulse {
        return .{ .ctx = self, .run = run };
    }
};

test "a request through the host that is cancelled already, with no pulse, opens nothing and marks nothing sent" {
    // The Node addon has no pulse: its cancel comes from another thread.
    var fake = @import("host_transport_testing.zig").FakeTransport{ .responses = &.{.{ .status = 200, .body = "" }} };
    defer fake.deinit();
    fake.cancel_flag.store(true, .seq_cst);
    var request = fake.request(.{ .direct = .{ .secret_bytes = "test-key" } });
    request.cooperative_pulse = null;
    try std.testing.expectError(error.Cancelled, openPost(std.testing.allocator, fake.transport(), request, "https://example.invalid", &.{}, "{}"));
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try std.testing.expect(fake.delivery.load() != .possibly_sent);

    var host: ScriptedGet = .{};
    var cancel_flag = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.Cancelled, getBounded(std.testing.allocator, host.transport(), "https://usage.example.test/v1/report", &.{}, 64, &cancel_flag, null, null));
    try std.testing.expectEqual(@as(usize, 0), host.opens);
}

test "a pulse that fails before a request through the host opens stops it with that error and opens nothing" {
    var fake = @import("host_transport_testing.zig").FakeTransport{ .responses = &.{.{ .status = 200, .body = "" }} };
    defer fake.deinit();
    var pulses: FailingPulse = .{};
    var request = fake.request(.{ .direct = .{ .secret_bytes = "test-key" } });
    request.cooperative_pulse = pulses.callback();
    try std.testing.expectError(error.TestPulseFailed, openPost(std.testing.allocator, fake.transport(), request, "https://example.invalid", &.{}, "{}"));
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try std.testing.expect(fake.delivery.load() != .possibly_sent);
    try std.testing.expectEqual(@as(usize, 1), pulses.count);

    var host: ScriptedGet = .{};
    var cancel_flag = std.atomic.Value(bool).init(false);
    var get_pulses: FailingPulse = .{};
    try std.testing.expectError(error.TestPulseFailed, getBounded(std.testing.allocator, host.transport(), "https://usage.example.test/v1/report", &.{}, 64, &cancel_flag, null, get_pulses.callback()));
    try std.testing.expectEqual(@as(usize, 0), host.opens);
    try std.testing.expectEqual(@as(usize, 1), get_pulses.count);
}

test "a host GET over its limit reports ResponseTooLarge" {
    const url = "https://usage.example.test/v1/report";
    var cancel_flag = std.atomic.Value(bool).init(false);
    var bounded_host: ScriptedGet = .{ .chunks = &.{ "hello ", "world" } };
    try std.testing.expectError(error.ResponseTooLarge, getBounded(std.testing.allocator, bounded_host.transport(), url, &.{}, 5, &cancel_flag, null, null));
    try std.testing.expectEqual(bounded_host.opens, bounded_host.closes);
}

test "a host request gives back wiped every block that held its authorization header" {
    // Safe build modes overwrite every block `free` gives back, so this test
    // tells a wipe from that overwrite only in ReleaseFast and ReleaseSmall builds.
    const testing_allocator = @import("../core/shared/testing_allocator.zig");
    const Unbuilt = struct {
        fn build(_: Allocator, _: stream_provider.RequestData) ![]u8 {
            return error.UnexpectedRequest;
        }
    };
    const token = "SECRET_MARK-host-header";
    {
        // The refusal does not quote the token, so only the header's copies can hold it.
        var fake = @import("host_transport_testing.zig").FakeTransport{ .responses = &.{.{ .status = 401, .body = "{\"detail\":\"refused\"}" }} };
        defer fake.deinit();
        var context = initContext(Unbuilt.build, .{ .fixed = "https://example.invalid" }, fake.transport());
        var scan: testing_allocator.ReleaseScan = .{ .needle = token };
        const alloc = scan.allocator();
        var result = try stream(&context, alloc, fake.request(.{ .direct = .{ .secret_bytes = token } }));
        result.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, fake.headers[0], "Bearer " ++ token) != null);
        try scan.expectWiped();
    }
    {
        var host: ScriptedGet = .{ .chunks = &.{"{}"} };
        var cancel_flag = std.atomic.Value(bool).init(false);
        var scan: testing_allocator.ReleaseScan = .{ .needle = token };
        const alloc = scan.allocator();
        const response = try getBounded(alloc, host.transport(), "https://usage.example.test/v1/report", &.{
            .{ .name = "authorization", .value = "Bearer " ++ token },
            .{ .name = "x-vercel-ai-gateway-team", .value = "team-with-a-long-enough-name-to-grow-the-header-list" },
        }, 64, &cancel_flag, null, null);
        alloc.free(response.body);
        try std.testing.expect(std.mem.find(u8, host.headers, token) != null);
        try scan.expectWiped();
    }
}

test "a key quoted in a gateway error never reaches the failure detail" {
    const FakeTransport = struct {
        body: []const u8,
        offset: usize = 0,
        cancel_flag: std.atomic.Value(bool) = .init(false),

        fn build(_: Allocator, _: stream_provider.RequestData) ![]u8 {
            return error.UnexpectedRequest;
        }
        fn open(_: ?*anyopaque, _: []const u8, _: []const u8, _: []const u8, _: []const u8) !i32 {
            return 3;
        }
        fn status(_: ?*anyopaque, _: i32, status_out: *u16) i32 {
            status_out.* = 403;
            return 1;
        }
        fn next(raw: ?*anyopaque, _: i32, out: []u8) i32 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const len = @min(out.len, self.body.len - self.offset);
            @memcpy(out[0..len], self.body[self.offset..][0..len]);
            self.offset += len;
            return @intCast(len);
        }
        fn close(_: ?*anyopaque, _: i32) void {}
        fn emit(_: *anyopaque, _: stream_provider.Event) void {}
        fn admit(_: *anyopaque) !void {}
    };
    const key = "gw-key-0123456789";
    const cases = [_]struct {
        body: []const u8,
        credential: @import("../core/shared/types.zig").CredentialLease,
        expected: []const u8,
    }{
        .{
            .body = "{\"detail\":\"bad credential Bearer " ++ key ++ "\"}",
            .credential = .{ .direct = .{ .secret_bytes = key } },
            .expected = "{\"detail\":\"bad credential Bearer *****************\"}",
        },
        // An escaped copy decodes to the key, so it is masked once decoded.
        .{
            .body = "{\"detail\":\"\\u0067w-key-0123456789\"}",
            .credential = .{ .direct = .{ .secret_bytes = key } },
            .expected = "{\"detail\":\"*****************\"}",
        },
        .{
            .body = "rejected " ++ key,
            .credential = .{ .direct = .{ .secret_bytes = key } },
            .expected = "rejected *****************",
        },
        // A host-managed request carries no key here, so only tokens of a
        // known shape are masked, a bearer token among them.
        .{
            .body = "{\"detail\":\"bad credential Bearer " ++ key ++ "\"}",
            .credential = .host_managed,
            .expected = "{\"detail\":\"bad credential [redacted]\"}",
        },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: expected {s}\n", .{case.expected});
        var fake: FakeTransport = .{ .body = case.body };
        var context = initContext(FakeTransport.build, .{ .fixed = "https://example.invalid" }, .{
            .context = &fake,
            .open_fn = FakeTransport.open,
            .status_fn = FakeTransport.status,
            .next_fn = FakeTransport.next,
            .close_fn = FakeTransport.close,
        });
        var delivery: stream_provider.DeliveryCertainty = .init();
        var attempt: stream_provider.AttemptEvidence = .{};
        var result = try stream(&context, std.testing.allocator, .{
            .credential = case.credential,
            .model = "fixture-model",
            .retry_count = 0,
            .messages = &.{},
            .tool_choice = .auto,
            .provider_options = .{},
            .prepared_request_body = "{}",
            .trace_ctx = .{},
            .content_capture_limit = null,
            .delivery = &delivery,
            .attempt_evidence = &attempt,
            .events = .{ .context = &fake, .emit_fn = FakeTransport.emit },
            .admission = .{ .context = &fake, .admit_fn = FakeTransport.admit },
            .cancel_flag = &fake.cancel_flag,
        });
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(case.expected, result.failed.detail.?);
    }
}

test "host stream reader omits pulse timing state without callback" {
    const FakeTransport = struct {
        fn open(_: ?*anyopaque, _: []const u8, _: []const u8, _: []const u8, _: []const u8) anyerror!i32 {
            return 1;
        }

        fn status(_: ?*anyopaque, _: i32, _: *u16) i32 {
            return 1;
        }

        fn next(_: ?*anyopaque, _: i32, _: []u8) i32 {
            return 0;
        }

        fn close(_: ?*anyopaque, _: i32) void {}
    };

    var cancel_flag = std.atomic.Value(bool).init(false);
    var reader: HostStreamReader = undefined;
    reader.init(.{
        .context = null,
        .open_fn = FakeTransport.open,
        .status_fn = FakeTransport.status,
        .next_fn = FakeTransport.next,
        .close_fn = FakeTransport.close,
    }, 1, &cancel_flag, null, null);

    try std.testing.expect(reader.last_cooperative_pulse == null);
}

test "host stream reader stops at its provider deadline" {
    const FakeTransport = struct {
        fn open(_: ?*anyopaque, _: []const u8, _: []const u8, _: []const u8, _: []const u8) anyerror!i32 {
            return 1;
        }
        fn status(_: ?*anyopaque, _: i32, _: *u16) i32 {
            return 0;
        }
        fn next(_: ?*anyopaque, _: i32, _: []u8) i32 {
            return -3;
        }
        fn close(_: ?*anyopaque, _: i32) void {}
    };

    var cancel_flag = std.atomic.Value(bool).init(false);
    var reader: HostStreamReader = undefined;
    reader.init(.{
        .context = null,
        .open_fn = FakeTransport.open,
        .status_fn = FakeTransport.status,
        .next_fn = FakeTransport.next,
        .close_fn = FakeTransport.close,
    }, 1, &cancel_flag, std.Io.Clock.Timestamp.now(std.testing.io, .awake), null);
    var buffer: [1]u8 = undefined;
    try std.testing.expectError(error.ReadFailed, reader.readHost(&buffer));
    try std.testing.expect(reader.timed_out);
}

test "host stream reader throttles cooperative pulses" {
    const PulseTrace = struct {
        calls: usize = 0,

        fn run(raw: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
        }
    };
    const awake_timestamp = struct {
        fn at(milliseconds: i64) std.Io.Clock.Timestamp {
            return .{
                .clock = .awake,
                .raw = .fromNanoseconds(@as(i96, milliseconds) * std.time.ns_per_ms),
            };
        }
    }.at;

    var trace: PulseTrace = .{};
    var reader: HostStreamReader = .{
        .cooperative_pulse = .{ .ctx = &trace, .run = PulseTrace.run },
        .last_cooperative_pulse = awake_timestamp(100),
    };

    try reader.pulseIfDueAt(awake_timestamp(149));
    try std.testing.expectEqual(@as(usize, 0), trace.calls);
    try reader.pulseIfDueAt(awake_timestamp(150));
    try std.testing.expectEqual(@as(usize, 1), trace.calls);
    try reader.pulseIfDueAt(awake_timestamp(199));
    try std.testing.expectEqual(@as(usize, 1), trace.calls);
    try reader.pulseIfDueAt(awake_timestamp(200));
    try std.testing.expectEqual(@as(usize, 2), trace.calls);
}

test "a host's Retry-After and status reach the failure, and a host without one leaves the wait to fx" {
    const FakeTransport = struct {
        retry_after: i32,
        admitted: usize = 0,
        cancel_flag: std.atomic.Value(bool) = .init(false),

        fn build(_: Allocator, _: stream_provider.RequestData) ![]u8 {
            return error.UnexpectedRequest;
        }
        fn open(_: ?*anyopaque, _: []const u8, _: []const u8, _: []const u8, _: []const u8) !i32 {
            return 3;
        }
        fn status(_: ?*anyopaque, _: i32, status_out: *u16) i32 {
            status_out.* = 529;
            return 1;
        }
        fn next(_: ?*anyopaque, _: i32, out: []u8) i32 {
            _ = out;
            return 0;
        }
        fn close(_: ?*anyopaque, _: i32) void {}
        fn retryAfter(raw: ?*anyopaque, _: i32) i32 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            return self.retry_after;
        }
        fn emit(_: *anyopaque, _: stream_provider.Event) void {}
        fn admit(raw: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.admitted += 1;
        }
    };
    const cases = [_]struct { name: []const u8, retry_after: i32, callback: bool, expected: ?u64 }{
        .{ .name = "a wait of 7 seconds", .retry_after = 7, .callback = true, .expected = 7 },
        .{ .name = "a wait of 0 seconds", .retry_after = 0, .callback = true, .expected = 0 },
        .{ .name = "the largest wait", .retry_after = std.math.maxInt(i32), .callback = true, .expected = std.math.maxInt(i32) },
        .{ .name = "a negative wait", .retry_after = -1, .callback = true, .expected = null },
        .{ .name = "a host with no Retry-After callback", .retry_after = 7, .callback = false, .expected = null },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        var fake: FakeTransport = .{ .retry_after = case.retry_after };
        var context = initContext(FakeTransport.build, .{ .fixed = "https://example.invalid" }, .{
            .context = &fake,
            .open_fn = FakeTransport.open,
            .status_fn = FakeTransport.status,
            .next_fn = FakeTransport.next,
            .close_fn = FakeTransport.close,
            .retry_after_fn = if (case.callback) FakeTransport.retryAfter else null,
        });
        var delivery: stream_provider.DeliveryCertainty = .init();
        var attempt: stream_provider.AttemptEvidence = .{};
        var result = try stream(&context, std.testing.allocator, .{
            .credential = .host_managed,
            .model = "fixture-model",
            .retry_count = 0,
            .messages = &.{},
            .tool_choice = .auto,
            .provider_options = .{},
            .prepared_request_body = "{}",
            .trace_ctx = .{},
            .content_capture_limit = null,
            .delivery = &delivery,
            .attempt_evidence = &attempt,
            .events = .{ .context = &fake, .emit_fn = FakeTransport.emit },
            .admission = .{ .context = &fake, .admit_fn = FakeTransport.admit },
            .cancel_flag = &fake.cancel_flag,
        });
        defer result.deinit(std.testing.allocator);
        const failure = result.failed;
        try std.testing.expectEqual(stream_provider.FailureKind.server_error, failure.kind);
        try std.testing.expectEqual(@as(?std.http.Status, @fromBackingInt(529)), failure.http_status);
        try std.testing.expectEqual(case.expected, failure.retry_after_seconds);
    }
}

test "a host's AI Gateway 429 for a used-up Token Pass 5-hour limit is a usage limit, and another 429 stays a rate limit" {
    const FakeTransport = struct {
        body: []const u8,
        sent: bool = false,
        cancel_flag: std.atomic.Value(bool) = .init(false),

        fn build(_: Allocator, _: stream_provider.RequestData) ![]u8 {
            return error.UnexpectedRequest;
        }
        fn open(_: ?*anyopaque, _: []const u8, _: []const u8, _: []const u8, _: []const u8) !i32 {
            return 3;
        }
        fn status(_: ?*anyopaque, _: i32, status_out: *u16) i32 {
            status_out.* = 429;
            return 1;
        }
        fn next(raw: ?*anyopaque, _: i32, out: []u8) i32 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (self.sent) return 0;
            self.sent = true;
            @memcpy(out[0..self.body.len], self.body);
            return @intCast(self.body.len);
        }
        fn close(_: ?*anyopaque, _: i32) void {}
        fn retryAfter(_: ?*anyopaque, _: i32) i32 {
            return 11_580;
        }
        fn emit(_: *anyopaque, _: stream_provider.Event) void {}
        fn admit(_: *anyopaque) !void {}
    };
    const cases = [_]struct { body: []const u8, usage_limit: bool }{
        .{
            .body = "{\"error\":{\"message\":\"Your Vercel Token Pass 5-hour limit is used up. It resets in 3h 13m (2026-12-18T23:12:30Z).\",\"type\":\"rate_limit_exceeded\"}}",
            .usage_limit = true,
        },
        .{ .body = "{\"error\":{\"message\":\"Rate limit exceeded\",\"type\":\"rate_limit_exceeded\"}}", .usage_limit = false },
    };
    for (cases) |case| {
        var fake: FakeTransport = .{ .body = case.body };
        var context = initContext(FakeTransport.build, .{ .fixed = "https://example.invalid" }, .{
            .context = &fake,
            .open_fn = FakeTransport.open,
            .status_fn = FakeTransport.status,
            .next_fn = FakeTransport.next,
            .close_fn = FakeTransport.close,
            .retry_after_fn = FakeTransport.retryAfter,
        });
        var delivery: stream_provider.DeliveryCertainty = .init();
        var attempt: stream_provider.AttemptEvidence = .{};
        var result = try stream(&context, std.testing.allocator, .{
            .credential = .host_managed,
            .model = "fixture-model",
            .retry_count = 0,
            .messages = &.{},
            .tool_choice = .auto,
            .provider_options = .{},
            .prepared_request_body = "{}",
            .trace_ctx = .{},
            .content_capture_limit = null,
            .delivery = &delivery,
            .attempt_evidence = &attempt,
            .events = .{ .context = &fake, .emit_fn = FakeTransport.emit },
            .admission = .{ .context = &fake, .admit_fn = FakeTransport.admit },
            .cancel_flag = &fake.cancel_flag,
        });
        defer result.deinit(std.testing.allocator);
        const failure = result.failed;
        try std.testing.expectEqual(stream_provider.FailureKind.rate_limited, failure.kind);
        try std.testing.expectEqual(case.usage_limit, failure.daily_limit);
        try std.testing.expectEqual(@as(?u64, 11_580), failure.retry_after_seconds);
    }
}

test "host provider sends AI Gateway's agent trace headers" {
    const FakeTransport = struct {
        headers: ?[]u8 = null,
        cancel_flag: std.atomic.Value(bool) = .init(false),
        offset: usize = 0,

        const body = "data: {\"type\":\"text-delta\",\"id\":\"t\",\"delta\":\"answer\"}\n\n" ++
            "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n\n";

        fn build(_: Allocator, _: stream_provider.RequestData) ![]u8 {
            return error.UnexpectedRequest;
        }
        fn open(raw: ?*anyopaque, _: []const u8, _: []const u8, headers: []const u8, _: []const u8) !i32 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.headers = try std.testing.allocator.dupe(u8, headers);
            return 7;
        }
        fn status(_: ?*anyopaque, _: i32, status_out: *u16) i32 {
            status_out.* = 200;
            return 1;
        }
        fn next(raw: ?*anyopaque, _: i32, out: []u8) i32 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const len = @min(out.len, body.len - self.offset);
            @memcpy(out[0..len], body[self.offset..][0..len]);
            self.offset += len;
            return @intCast(len);
        }
        fn close(_: ?*anyopaque, _: i32) void {}
        fn emit(_: *anyopaque, _: stream_provider.Event) void {}
        fn admit(_: *anyopaque) !void {}
    };
    const cases = [_]struct {
        session_id: ?[]const u8,
        agent_trace: ?stream_provider.AgentTrace,
        present: []const []const u8,
        absent: []const []const u8,
    }{
        .{
            .session_id = "main_123",
            .agent_trace = .{ .kind = .main },
            .present = &.{ "{\"name\":\"x-ai-trace-id\",\"value\":\"main_123\"}", "{\"name\":\"x-ai-trace-kind\",\"value\":\"main\"}" },
            .absent = &.{"x-ai-parent-trace-id"},
        },
        .{
            .session_id = "child_456",
            .agent_trace = .{ .kind = .subagent, .parent_session_id = "main_123" },
            .present = &.{
                "{\"name\":\"x-ai-trace-id\",\"value\":\"child_456\"}",
                "{\"name\":\"x-ai-trace-kind\",\"value\":\"subagent\"}",
                "{\"name\":\"x-ai-parent-trace-id\",\"value\":\"main_123\"}",
            },
            .absent = &.{},
        },
        .{
            .session_id = "has space",
            .agent_trace = .{ .kind = .subagent, .parent_session_id = "has/slash" },
            .present = &.{"{\"name\":\"x-ai-trace-kind\",\"value\":\"subagent\"}"},
            .absent = &.{ "x-ai-trace-id", "x-ai-parent-trace-id" },
        },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {?s}\n", .{case.session_id});
        var fake: FakeTransport = .{};
        defer if (fake.headers) |headers| std.testing.allocator.free(headers);
        var context = initContext(FakeTransport.build, .{ .fixed = "https://example.invalid" }, .{
            .context = &fake,
            .open_fn = FakeTransport.open,
            .status_fn = FakeTransport.status,
            .next_fn = FakeTransport.next,
            .close_fn = FakeTransport.close,
        });
        var delivery: stream_provider.DeliveryCertainty = .init();
        var attempt: stream_provider.AttemptEvidence = .{};
        var owned = try stream(&context, std.testing.allocator, .{
            .credential = .host_managed,
            .session_id = case.session_id,
            .agent_trace = case.agent_trace,
            .model = "fixture-model",
            .retry_count = 0,
            .messages = &.{},
            .tool_choice = .auto,
            .provider_options = .{},
            .prepared_request_body = "{}",
            .trace_ctx = .{},
            .content_capture_limit = null,
            .delivery = &delivery,
            .attempt_evidence = &attempt,
            .events = .{ .context = &fake, .emit_fn = FakeTransport.emit },
            .admission = .{ .context = &fake, .admit_fn = FakeTransport.admit },
            .cancel_flag = &fake.cancel_flag,
        });
        defer owned.deinit(std.testing.allocator);
        const headers = fake.headers.?;
        for (case.present) |expected| {
            if (std.mem.find(u8, headers, expected) == null) {
                std.debug.print("missing {s} in {s}\n", .{ expected, headers });
                return error.TestExpectedEqual;
            }
        }
        for (case.absent) |name| try std.testing.expect(std.mem.find(u8, headers, name) == null);
    }
}

test "forged frame cutoff: host stream reader and signalConsumed obey stop_flag without cancel_flag" {
    const Fake = struct {
        reads: usize = 0,
        consumed: usize = 0,
        stop_flag: std.atomic.Value(bool) = .init(false),
        cancel_flag: std.atomic.Value(bool) = .init(false),
        fn open(_: ?*anyopaque, _: []const u8, _: []const u8, _: []const u8, _: []const u8) !i32 {
            return 1;
        }
        fn status(_: ?*anyopaque, _: i32, code: *u16) i32 {
            code.* = 200;
            return 1;
        }
        fn next(raw: ?*anyopaque, _: i32, dest: []u8) i32 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.reads += 1;
            const chunk = "data: {\"type\":\"text-delta\",\"id\":\"a\",\"delta\":\"hi\"}\n\n";
            @memcpy(dest[0..chunk.len], chunk);
            self.stop_flag.store(true, .seq_cst);
            return @intCast(chunk.len);
        }
        fn close(_: ?*anyopaque, _: i32) void {}
        fn onConsumed(raw: ?*anyopaque, _: i32) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.consumed += 1;
        }
    };
    var fake: Fake = .{};
    const transport: Transport = .{
        .context = &fake,
        .open_fn = Fake.open,
        .status_fn = Fake.status,
        .next_fn = Fake.next,
        .close_fn = Fake.close,
        .consumed_fn = Fake.onConsumed,
    };
    var reader: HostStreamReader = undefined;
    reader.init(transport, 1, &fake.cancel_flag, null, null);
    reader.stop_flag = &fake.stop_flag;
    defer reader.deinit();
    var buf: [64]u8 = undefined;
    var slices = [_][]u8{&buf};
    _ = try reader.interface.vtable.readVec(&reader.interface, &slices);
    try std.testing.expectEqual(@as(usize, 1), fake.reads);
    try std.testing.expectError(error.ReadFailed, reader.interface.vtable.readVec(&reader.interface, &slices));
    try std.testing.expectEqual(@as(usize, 1), fake.reads);
    try std.testing.expectEqual(error.Cancelled, readFailure(&reader, &fake.cancel_flag));
    try std.testing.expect(!fake.cancel_flag.load(.seq_cst));
    var delivery = stream_provider.DeliveryCertainty.init();
    var evidence: stream_provider.AttemptEvidence = .{};
    const Noop = struct {
        fn emit(_: *anyopaque, _: stream_provider.Event) void {}
    };
    const req: stream_provider.ModelRequest = .{
        .credential = .host_managed,
        .model = "fixture-model",
        .retry_count = 0,
        .messages = &.{},
        .tool_choice = .auto,
        .provider_options = .{},
        .trace_ctx = .{},
        .content_capture_limit = null,
        .delivery = &delivery,
        .attempt_evidence = &evidence,
        .events = .{ .context = &fake, .emit_fn = Noop.emit },
        .cancel_flag = &fake.cancel_flag,
        .stop_flag = &fake.stop_flag,
    };
    signalConsumed(transport, 1, req, .{ .finish_reason = .stop });
    try std.testing.expectEqual(@as(usize, 0), fake.consumed);
}
