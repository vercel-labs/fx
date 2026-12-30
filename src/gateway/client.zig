const std = @import("std");
const collections = @import("../core/shared/collections.zig");
const testing_allocator = @import("../core/shared/testing_allocator.zig");
const testing_listener = @import("../core/shared/testing_listener.zig");
const builtin = @import("builtin");
const build_options = @import("build_options");
const experiment_build = @import("../core/config/experiment_build.zig");
const secret = @import("../core/auth/secret.zig");
const oauth_transport = @import("../core/auth/oauth_transport.zig");
const agent_stream_provider = @import("../core/agent/stream_provider.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const local_address = @import("../core/shared/local_address.zig");
const network_watch = @import("../core/network_watch/network_watch.zig");
const os_errors = @import("../core/shared/os_errors.zig");
const http_pool = @import("../core/shared/http_pool.zig");
const http_decompress = @import("../core/shared/http_decompress.zig");
const tls_roots = @import("../core/shared/tls_roots.zig");
const net_proxy = @import("../core/shared/net_proxy.zig");
const input_loop_guard = @import("../core/shared/input_loop_guard.zig");
const io_mod = @import("../core/shared/io.zig");
const select_watch = @import("../core/shared/select_watch.zig");
const mem_utils = @import("../core/shared/mem_utils.zig");
const types = @import("../core/shared/types.zig");
const error_codes = @import("error_codes.zig");
const atomic_value = @import("../core/mcp/atomic_value.zig");
const json_comparison = @import("../core/shared/json_comparison.zig");
const sse = @import("sse.zig");
const gateway_charge = @import("gateway_charge.zig");
const session_usage = @import("../core/session_usage/session_usage.zig");
const tool_call_ids = @import("tool_call_ids.zig");
const request_deadlines = @import("request_deadlines.zig");
const json_depth = @import("../core/shared/json_depth.zig");
const host_stream_provider = @import("host_stream_provider.zig");
const chat_completions_protocol = @import("chat_completions_protocol.zig");
const open_job = @import("../core/shared/open_job.zig");
const net_steps = @import("../core/net_steps/net_steps.zig");
const text_utils = @import("../core/shared/text_utils.zig");
const durable_model = @import("../core/shared/durable_model.zig");
const served_model = @import("../core/config/served_model.zig");
const token_pass = @import("../core/gateway/token_pass.zig");
const vercel_model_policy = @import("vercel_model_policy.zig");
const vercel_protocol = @import("vercel_protocol.zig");
const vercel_failure_diagnostics = @import("vercel_failure_diagnostics.zig");
const gateway_base_url = @import("../core/shared/gateway_base_url.zig");
const gateway_endpoint = @import("../core/gateway_endpoint/gateway_endpoint.zig");
const raw_answer_testing = @import("raw_answer_testing.zig");
const host_transport_testing = @import("host_transport_testing.zig");

pub fn isRetryableGatewayError(err: anyerror) bool {
    return err == error.HttpConnectionClosing or
        err == error.ConnectionResetByPeer or
        // ENOTCONN or EPIPE: the connection closed under the request.
        err == error.SocketUnconnected or
        err == error.ConnectionTimedOut or
        err == error.LocalAddressGone;
}

pub fn networkFailureEvidence(
    err: anyerror,
    delivery: DeliveryCertainty.State,
) ?agent_stream_provider.NetworkFailureEvidence {
    const raw = networkFailureCause(err) orelse return null;
    // `isConnectivityFailure` holds only before a request leaves; a dead-peer
    // timeout or link drop after `beginDelivery` stays `.transport_interrupted`
    // so retry backoff and `unreachable_text` treat it as a dropped stream.
    const cause: agent_stream_provider.NetworkFailureCause = if (raw == .connectivity_lost and delivery != .definitely_unsent)
        .transport_interrupted
    else
        raw;
    return .{ .cause = cause, .delivery = delivery };
}

/// How a send that ended on `err` failed on the network, or null when `err`
/// is no network failure. The main chat and the safety review both class
/// errors through it.
fn networkFailureCause(err: anyerror) ?agent_stream_provider.NetworkFailureCause {
    return if (err == error.StreamStalled)
        .stream_stalled
    else if (isConnectivityFailure(err))
        .connectivity_lost
    else if (isUnreadableReply(err))
        .unreadable_reply
    else if (err == error.Unexpected)
        // A socket or resolver call returns it for an errno that Zig has no
        // name for.
        .unnamed_os_error
    else if (isRetryableAgentNetworkError(err))
        .transport_interrupted
    else
        null;
}

/// Errors that prove the network path itself is down: nothing reached a
/// server, or no connection opened within the setup budget, so no request
/// was sent and no generation exists. Distinct from
/// connected-but-failed errors (reset mid-stream, closed connection), which
/// carry delivery ambiguity and belong to the retry class.
fn isConnectivityFailure(err: anyerror) bool {
    return err == error.UnknownHostName or
        err == error.NameServerFailure or
        err == error.NoAddressReturned or
        err == error.DetectingNetworkConfigurationFailed or
        err == error.AddressUnavailable or
        err == error.ConnectionRefused or
        err == error.ConnectionTimedOut or
        err == error.ConnectionSetupTimedOut or
        err == error.HostUnreachable or
        err == error.NetworkUnreachable or
        err == error.NetworkDown or
        err == error.Timeout or
        err == error.OpenJobLimitReached;
}

pub fn isDnsLookupError(err: anyerror) bool {
    return err == error.UnknownHostName or
        err == error.NameServerFailure or
        err == error.NoAddressReturned or
        err == error.DetectingNetworkConfigurationFailed;
}

fn bootMilliTimestamp(zio: std.Io) i64 {
    return @intCast(@divFloor(std.Io.Clock.Timestamp.now(zio, .boot).raw.nanoseconds, std.time.ns_per_ms));
}

fn isRetryableAgentNetworkError(err: anyerror) bool {
    // A proxy that refuses a tunnel, such as with 502 when it cannot reach
    // the host, can pass on the next try; a 407 (ProxyAuthenticationRequired)
    // cannot, so it is not here.
    return err == error.TlsInitializationFailed or
        err == error.ProxyConnectFailed or
        err == error.ConnectionSetupTimedOut or
        err == error.UnknownHostName or
        err == error.NameServerFailure or
        err == error.NoAddressReturned or
        err == error.DetectingNetworkConfigurationFailed or
        err == error.AddressUnavailable or
        err == error.ConnectionRefused or
        err == error.HostUnreachable or
        err == error.NetworkUnreachable or
        err == error.NetworkDown or
        err == error.Timeout or
        err == error.OpenJobLimitReached or
        err == error.WouldBlock or
        err == error.WriteFailed or
        err == error.ReadFailed or
        err == error.HttpChunkTruncated or
        err == error.TlsAlert or
        err == error.TlsBadLength or
        err == error.TlsBadRecordMac or
        err == error.TlsConnectionTruncated or
        err == error.TlsDecodeError or
        err == error.TlsRecordOverflow or
        err == error.TlsUnexpectedMessage or
        err == error.TlsIllegalParameter or
        err == error.TlsSequenceOverflow or
        isRetryableGatewayError(err);
}

/// A reply damaged on the way (malformed HTTP chunk framing or a stream event
/// that was not JSON at all): the server answered, so this is not a lost
/// connection.
fn isUnreadableReply(err: anyerror) bool {
    return err == error.HttpChunkInvalid or
        err == error.MalformedGatewaySseEvent or
        err == error.MalformedOpenAICodexSseEvent or
        err == error.MalformedXaiGrokSseEvent or
        err == error.MalformedChatCompletionsChunk or
        err == error.MalformedResponsesEvent or
        err == error.MalformedMessagesEvent;
}

fn connectedIoFailure(
    cancelled: bool,
    transport_error: anyerror,
) anyerror {
    if (cancelled) return error.Cancelled;
    return transport_error;
}

fn connectedIoFailureWithWatch(
    watch: ?*ConnectedRequestWatch,
    cancelled: bool,
    transport_error: anyerror,
) anyerror {
    const mapped = connectedIoFailure(cancelled, transport_error);
    return if (watch) |state| state.finish_error(mapped) else mapped;
}

/// Only call immediately after `error.ReadFailed` from `req.receiveHead` or
/// `response.reader` (with `bodyErr() == null` and any decompressor error
/// already ruled out); Zig 0.17.1 `Connection.getReadError` unwraps `.?`.
fn connectionReadError(conn: *const std.http.Client.Connection) ?anyerror {
    if (conn.protocol == .tls) return conn.getReadError();
    return conn.stream_reader.err;
}

fn readPendingSocketErrno(fd: std.Io.net.Socket.Handle) ?std.posix.E {
    if (comptime builtin.target.os.tag != .macos and builtin.target.os.tag != .linux) return null;
    var value: c_int = 0;
    var length: std.posix.socklen_t = @sizeOf(c_int);
    if (std.posix.errno(std.posix.system.getsockopt(
        fd,
        std.posix.SOL.SOCKET,
        std.posix.SO.ERROR,
        @ptrCast(&value),
        &length,
    )) != .SUCCESS or value == 0) return null;
    const Backing = @typeInfo(std.posix.E).@"enum".tag_type;
    const backing = std.math.cast(Backing, value) orelse return null;
    return std.enums.fromInt(std.posix.E, backing);
}

fn formatErrnoName(sock_err: std.posix.E, buf: *[24]u8) ?[]const u8 {
    if (comptime builtin.target.os.tag != .macos and builtin.target.os.tag != .linux) return null;
    const tag = std.enums.tagName(std.posix.E, sock_err) orelse return null;
    if (1 + tag.len > buf.len) return null;
    buf[0] = 'E';
    @memcpy(buf[1..][0..tag.len], tag);
    return buf[0 .. 1 + tag.len];
}

fn knownSocketErrnoName(err: anyerror) ?[]const u8 {
    if (err == error.ConnectionResetByPeer) return "ECONNRESET";
    if (err == error.ConnectionTimedOut) return "ETIMEDOUT";
    if (err == error.AddressUnavailable or err == error.LocalAddressGone) return "EADDRNOTAVAIL";
    if (err == error.ConnectionRefused) return "ECONNREFUSED";
    if (err == error.HostUnreachable) return "EHOSTUNREACH";
    if (err == error.NetworkUnreachable) return "ENETUNREACH";
    if (err == error.NetworkDown) return "ENETDOWN";
    return null;
}

fn recordSocketErrorEvidence(
    evidence: ?*agent_stream_provider.AttemptEvidence,
    req: *const std.http.Client.Request,
    socket_error: ?anyerror,
    reported: anyerror,
) void {
    const ev = evidence orelse return;
    if (comptime builtin.target.os.tag == .macos or builtin.target.os.tag == .linux) {
        if (req.connection) |conn| {
            if (readPendingSocketErrno(conn.stream_writer.stream.socket.handle)) |sock_err| {
                var buf: [24]u8 = undefined;
                if (formatErrnoName(sock_err, &buf)) |name| {
                    ev.setSoError(name);
                    return;
                }
            }
        }
    }
    if (socket_error) |detail| {
        if (knownSocketErrnoName(detail)) |name| {
            ev.setSoError(name);
            return;
        }
    }
    if (knownSocketErrnoName(reported)) |name| ev.setSoError(name);
}

/// Checks `SO_ERROR` for `ECONNRESET` after a write returned `EPIPE`
/// (`error.SocketUnconnected`). On BSD/macOS, `send()` checks `SS_CANTSENDMORE`
/// before consuming `so_error`, so a peer TCP RST that arrived before `send()`
/// returns `EPIPE` while leaving `ECONNRESET` pending on the socket.
fn pendingSocketResetError(fd: std.Io.net.Socket.Handle) ?anyerror {
    if (comptime builtin.target.os.tag != .macos and builtin.target.os.tag != .linux) return null;
    const sock_err = readPendingSocketErrno(fd) orelse return null;
    return switch (sock_err) {
        .CONNRESET => error.ConnectionResetByPeer,
        else => null,
    };
}

fn connectionWriteError(conn: *const std.http.Client.Connection) ?anyerror {
    const err = conn.stream_writer.err orelse return null;
    if (err == error.SocketUnconnected) {
        if (pendingSocketResetError(conn.stream_writer.stream.socket.handle)) |reset_err| {
            return reset_err;
        }
    }
    return err;
}

/// Extracts the underlying socket, TLS-record, or chunk-framing error after
/// `ReadFailed` / `WriteFailed`. Pass `response` only for body reads so a
/// `WriteFailed` from a downstream callback never inspects `stream_writer.err`.
fn transportErrorDetail(
    req: *const std.http.Client.Request,
    response: ?*const std.http.Client.Response,
    err: anyerror,
) ?anyerror {
    if (response) |resp| {
        if (err != error.ReadFailed) return null;
        const resolved = bodyReadError(resp);
        return if (resolved == error.ReadFailed) null else resolved;
    }
    const conn = req.connection orelse return null;
    return switch (err) {
        error.ReadFailed => connectionReadError(conn),
        error.WriteFailed => connectionWriteError(conn),
        else => null,
    };
}

/// Logs `socket_err=` for a provider adapter's failed send, head read, or
/// stream body read, applies `watch.failure(err)`, and unwraps classified
/// underlying errors.
pub fn resolveTransportFailure(
    watch: *ConnectionWatch,
    req: *const std.http.Client.Request,
    response: ?*const std.http.Client.Response,
    err: anyerror,
    event: []const u8,
    trace_ctx: debug_trace.TraceContext,
) anyerror {
    const detail = transportErrorDetail(req, response, err);
    if (err != error.OutOfMemory) {
        debug_trace.eventfDynamic("gateway", event, trace_ctx, "err={s} socket_err={s}", .{
            @errorName(err),
            errorNameOrNone(detail),
        });
    }
    return unwrapTransportError(watch.failure(err), detail);
}

/// Unwraps Zig's generic `ReadFailed` / `WriteFailed` to the underlying socket
/// or body-framing error once watch overrides, stale-connection checks, and
/// transport-owned retries have inspected the raw error. Leaves `Canceled`
/// (single-L `std.Io.Cancelable`) and unclassified errors wrapped so
/// cancellation and retryability contracts cannot regress.
fn unwrapTransportError(reported: anyerror, detail: ?anyerror) anyerror {
    if (reported != error.ReadFailed and reported != error.WriteFailed) return reported;
    const cause = detail orelse return reported;
    if (cause == error.Canceled) return reported;
    return if (networkFailureCause(cause) != null) cause else reported;
}

test "connected request failures prefer cancellation" {
    try std.testing.expectEqual(
        error.Cancelled,
        connectedIoFailure(true, error.WriteFailed),
    );
    try std.testing.expectEqual(
        error.WriteFailed,
        connectedIoFailure(false, error.WriteFailed),
    );
}

test "unwrapTransportError exposes classified causes without overriding watch or dropping retries" {
    try std.testing.expectEqual(error.ConnectionResetByPeer, unwrapTransportError(error.ReadFailed, error.ConnectionResetByPeer));
    try std.testing.expectEqual(error.SocketUnconnected, unwrapTransportError(error.WriteFailed, error.SocketUnconnected));
    try std.testing.expectEqual(error.ConnectionTimedOut, unwrapTransportError(error.ReadFailed, error.ConnectionTimedOut));
    try std.testing.expectEqual(error.HttpChunkTruncated, unwrapTransportError(error.ReadFailed, error.HttpChunkTruncated));
    try std.testing.expectEqual(error.HttpChunkInvalid, unwrapTransportError(error.ReadFailed, error.HttpChunkInvalid));
    try std.testing.expectEqual(error.Unexpected, unwrapTransportError(error.ReadFailed, error.Unexpected));
    try std.testing.expectEqual(error.ReadFailed, unwrapTransportError(error.ReadFailed, null));
    try std.testing.expectEqual(error.ReadFailed, unwrapTransportError(error.ReadFailed, error.Canceled));
    try std.testing.expectEqual(error.ReadFailed, unwrapTransportError(error.ReadFailed, error.SystemResources));
    try std.testing.expectEqual(error.WriteFailed, unwrapTransportError(error.WriteFailed, error.AccessDenied));
    try std.testing.expectEqual(error.ReadFailed, unwrapTransportError(error.ReadFailed, error.HttpHeadersOversize));
    // Watch overrides win over any underlying socket error.
    try std.testing.expectEqual(error.Cancelled, unwrapTransportError(error.Cancelled, error.ConnectionResetByPeer));
    try std.testing.expectEqual(error.StreamStalled, unwrapTransportError(error.StreamStalled, error.ConnectionResetByPeer));
    try std.testing.expectEqual(error.Timeout, unwrapTransportError(error.Timeout, error.ConnectionTimedOut));
    try std.testing.expectEqual(error.LocalAddressGone, unwrapTransportError(error.LocalAddressGone, error.SocketUnconnected));
}

test "transportErrorDetail promotes SocketUnconnected to ConnectionResetByPeer when SO_ERROR is ECONNRESET" {
    const io = std.testing.io;
    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const addr = server.socket.address;

    // 1. Peer closes with SO_LINGER(1, 0) TCP RST while client writer holds
    // SocketUnconnected (matching BSD/macOS send() returning EPIPE before
    // consuming SO_ERROR = ECONNRESET).
    {
        var client_stream = try addr.connect(io, .{ .mode = .stream });
        defer client_stream.close(io);
        var server_stream = try server.accept(io);
        const reset_on_close: std.posix.linger = .{ .onoff = 1, .linger = 0 };
        try std.posix.setsockopt(
            server_stream.socket.handle,
            std.posix.SOL.SOCKET,
            std.posix.SO.LINGER,
            std.mem.asBytes(&reset_on_close),
        );
        server_stream.close(io);

        var pfd = [_]std.posix.pollfd{.{
            .fd = client_stream.socket.handle,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&pfd, 2_000));

        var conn: std.http.Client.Connection = undefined;
        conn.protocol = .plain;
        conn.stream_writer.stream = client_stream;
        conn.stream_writer.err = error.SocketUnconnected;
        var req: std.http.Client.Request = undefined;
        req.connection = &conn;

        try std.testing.expectEqual(
            @as(?anyerror, error.ConnectionResetByPeer),
            transportErrorDetail(&req, null, error.WriteFailed),
        );
    }

    // 2. Plain close (TCP FIN, SO_ERROR == 0) keeps SocketUnconnected so
    // callers still report "Connection closed".
    {
        var client_stream = try addr.connect(io, .{ .mode = .stream });
        defer client_stream.close(io);
        var server_stream = try server.accept(io);
        server_stream.close(io);

        var pfd = [_]std.posix.pollfd{.{
            .fd = client_stream.socket.handle,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&pfd, 2_000));

        var conn: std.http.Client.Connection = undefined;
        conn.protocol = .plain;
        conn.stream_writer.stream = client_stream;
        conn.stream_writer.err = error.SocketUnconnected;
        var req: std.http.Client.Request = undefined;
        req.connection = &conn;

        try std.testing.expectEqual(
            @as(?anyerror, error.SocketUnconnected),
            transportErrorDetail(&req, null, error.WriteFailed),
        );
    }

    // 3. Cancellation on the writer is never overwritten by a pending RST.
    {
        var client_stream = try addr.connect(io, .{ .mode = .stream });
        defer client_stream.close(io);
        var server_stream = try server.accept(io);
        const reset_on_close: std.posix.linger = .{ .onoff = 1, .linger = 0 };
        try std.posix.setsockopt(
            server_stream.socket.handle,
            std.posix.SOL.SOCKET,
            std.posix.SO.LINGER,
            std.mem.asBytes(&reset_on_close),
        );
        server_stream.close(io);

        var pfd = [_]std.posix.pollfd{.{
            .fd = client_stream.socket.handle,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&pfd, 2_000));

        var conn: std.http.Client.Connection = undefined;
        conn.protocol = .plain;
        conn.stream_writer.stream = client_stream;
        conn.stream_writer.err = error.Canceled;
        var req: std.http.Client.Request = undefined;
        req.connection = &conn;

        try std.testing.expectEqual(
            @as(?anyerror, error.Canceled),
            transportErrorDetail(&req, null, error.WriteFailed),
        );
    }
}

test "all TLS ReadError variants unwrap as retryable agent errors without altering gateway or stale-pool retries" {
    const tls_errors = [_]std.crypto.tls.Client.ReadError{
        error.TlsAlert,
        error.TlsBadLength,
        error.TlsBadRecordMac,
        error.TlsConnectionTruncated,
        error.TlsDecodeError,
        error.TlsRecordOverflow,
        error.TlsUnexpectedMessage,
        error.TlsIllegalParameter,
        error.TlsSequenceOverflow,
    };
    try std.testing.expectEqual(@as(usize, tls_errors.len), @typeInfo(std.crypto.tls.Client.ReadError).error_set.error_names.?.len);
    inline for (tls_errors) |tls_err| {
        try std.testing.expectEqual(@as(anyerror, tls_err), unwrapTransportError(error.ReadFailed, tls_err));
        const evidence = networkFailureEvidence(tls_err, .possibly_sent) orelse return error.TestExpectedNetworkFailureEvidence;
        try std.testing.expectEqual(agent_stream_provider.NetworkFailureCause.transport_interrupted, evidence.cause);
        try std.testing.expect(!isRetryableGatewayError(tls_err));
        try std.testing.expect(!isStaleConnectionFailure(.{
            .stage = .head,
            .reused = true,
            .transport_error = error.ReadFailed,
            .reported_error = error.ReadFailed,
            .socket_error = tls_err,
        }));
    }
}

test "isRetryableGatewayError matches active retryable transport errors" {
    try std.testing.expect(isRetryableGatewayError(error.HttpConnectionClosing));
    try std.testing.expect(isRetryableGatewayError(error.ConnectionResetByPeer));
    try std.testing.expect(isRetryableGatewayError(error.SocketUnconnected));
    try std.testing.expect(isRetryableGatewayError(error.ConnectionTimedOut));
    try std.testing.expect(isRetryableGatewayError(error.LocalAddressGone));
    try std.testing.expect(!isRetryableGatewayError(error.AccessDenied));
    try std.testing.expect(!isRetryableAgentNetworkError(error.TlsCertificateKeyUsageNotAllowed));
    try std.testing.expect(!isRetryableConnectionSetupError(error.TlsCertificateKeyUsageNotAllowed));
}

test "native network failure evidence covers setup send read and resume failures" {
    const Cases = struct {
        err: anyerror,
        cause: agent_stream_provider.NetworkFailureCause = .transport_interrupted,
    };
    const cases = [_]Cases{
        .{ .err = error.TlsInitializationFailed },
        .{ .err = error.ConnectionSetupTimedOut, .cause = .connectivity_lost },
        .{ .err = error.UnknownHostName, .cause = .connectivity_lost },
        .{ .err = error.NameServerFailure, .cause = .connectivity_lost },
        .{ .err = error.NoAddressReturned, .cause = .connectivity_lost },
        .{ .err = error.DetectingNetworkConfigurationFailed, .cause = .connectivity_lost },
        .{ .err = error.AddressUnavailable, .cause = .connectivity_lost },
        .{ .err = error.ConnectionRefused, .cause = .connectivity_lost },
        .{ .err = error.ConnectionResetByPeer },
        .{ .err = error.ConnectionTimedOut, .cause = .connectivity_lost },
        .{ .err = error.HostUnreachable, .cause = .connectivity_lost },
        .{ .err = error.NetworkUnreachable, .cause = .connectivity_lost },
        .{ .err = error.NetworkDown, .cause = .connectivity_lost },
        .{ .err = error.Timeout, .cause = .connectivity_lost },
        .{ .err = error.OpenJobLimitReached, .cause = .connectivity_lost },
        .{ .err = error.WouldBlock },
        .{ .err = error.HttpConnectionClosing },
        .{ .err = error.WriteFailed },
        .{ .err = error.ReadFailed },
        .{ .err = error.HttpChunkTruncated },
        .{ .err = error.HttpChunkInvalid, .cause = .unreadable_reply },
        .{ .err = error.StreamStalled, .cause = .stream_stalled },
        .{ .err = error.LocalAddressGone },
        .{ .err = error.SocketUnconnected },
        .{ .err = error.Unexpected, .cause = .unnamed_os_error },
    };

    for (cases) |case| {
        errdefer std.debug.print("failed case: {t}\n", .{case.err});
        const unsent = networkFailureEvidence(
            case.err,
            .definitely_unsent,
        ) orelse return error.TestExpectedNetworkFailureEvidence;
        try std.testing.expectEqual(case.cause, unsent.cause);
        try std.testing.expectEqual(
            DeliveryCertainty.State.definitely_unsent,
            unsent.delivery,
        );

        const expected_after_send: agent_stream_provider.NetworkFailureCause = if (case.cause == .connectivity_lost)
            .transport_interrupted
        else
            case.cause;
        const after_send = networkFailureEvidence(
            case.err,
            .possibly_sent,
        ) orelse return error.TestExpectedNetworkFailureEvidence;
        try std.testing.expectEqual(expected_after_send, after_send.cause);
        try std.testing.expectEqual(
            DeliveryCertainty.State.possibly_sent,
            after_send.delivery,
        );
    }

    const pre_send = networkFailureEvidence(
        error.ConnectionRefused,
        .definitely_unsent,
    ).?;
    try std.testing.expectEqual(
        DeliveryCertainty.State.definitely_unsent,
        pre_send.delivery,
    );
}

test "native network failure evidence excludes opaque and configuration failures" {
    const excluded = [_]anyerror{
        error.JsHostStreamFailed,
        error.OutOfMemory,
        error.AccessDenied,
        error.UnsupportedUriScheme,
        error.ProtocolUnsupportedBySystem,
        error.ResolvConfParseFailed,
        error.InvalidDnsARecord,
    };

    for (excluded) |err| {
        errdefer std.debug.print("failed case: {t}\n", .{err});
        try std.testing.expectEqual(
            @as(?agent_stream_provider.NetworkFailureEvidence, null),
            networkFailureEvidence(err, .definitely_unsent),
        );
    }
}

const HttpResult = struct {
    status: std.http.Status,
    /// A refusal's body can quote the key the request sent, so it is freed wiped.
    body: []u8,

    pub fn deinit(self: *HttpResult, alloc: std.mem.Allocator) void {
        secret.zeroAndFree(alloc, self.body);
        self.* = undefined;
    }
};

pub const GetResult = HttpResult;

pub const GatewayJsonResult = union(enum) {
    /// Owned response body, which can quote the key the request sent; the
    /// caller frees it with `secret.zeroAndFree` and the request allocator.
    success: []u8,
    http_status: std.http.Status,

    fn deinit(self: *@This(), alloc: std.mem.Allocator) void {
        switch (self.*) {
            .success => |body| secret.zeroAndFree(alloc, body),
            .http_status => {},
        }
        self.* = undefined;
    }
};

const StreamCallback = agent_stream_provider.StreamCallback;
const ToolStartCallback = agent_stream_provider.ToolStartCallback;
const StreamToolStartCallback = agent_stream_provider.StreamToolStartCallback;
const ToolInputProgressCallback = agent_stream_provider.ToolInputProgressCallback;
const ProviderToolResultCallback = agent_stream_provider.ProviderToolResultCallback;
const ReasoningStartCallback = agent_stream_provider.ReasoningStartCallback;

const gateway_retry_base_delay_ns: u64 = 150 * std.time.ns_per_ms;
/// Max time the post-stream body drain may take before the pooled connection
/// is abandoned instead of reused. The response is already complete at this
/// point; only connection reuse is at stake.
pub const default_pool_drain_budget_ms: i64 = 2_000;
/// Shorter post-stream drain budget for side calls (safety reviews, session
/// titles) so a slow-closing response does not stall them.
pub const side_call_pool_drain_budget_ms: i64 = 200;
const gateway_connection_setup_timeout_ms: i64 = 30_000;
const gateway_retry_after_max_ns: u64 = 5 * std.time.ns_per_s;
const gateway_transfer_buffer_bytes: usize = 256 * 1024;
const provider_failure_detail_max_bytes = types.provider_failure_detail_max_bytes;
// Covers a 4 MiB string at worst-case JSON escaping plus SSE framing.
const max_sse_event_line_bytes: usize = 32 * 1024 * 1024;
/// Aggregate wire byte cap for one AI Gateway SSE stream (`RULES.md` D8).
const max_sse_aggregate_bytes: usize = 64 * 1024 * 1024;
const e2e_gateway_chat_url_env = "FX_TEST_GATEWAY_CHAT_URL";
const e2e_gateway_models_url_env = "FX_TEST_GATEWAY_MODELS_URL";
const e2e_gateway_credits_url_env = "FX_TEST_GATEWAY_CREDITS_URL";
const default_gateway_base_url = gateway_endpoint.public_origin;
pub const vercel_ai_gateway_team_header = "x-vercel-ai-gateway-team";
const vercel_gateway_extended_time_header = "x-vercel-gateway-extended-time";
const vercel_gateway_extended_time_value = "true";
/// Identifies fx on every AI Gateway request; the zig std.http default
/// (`zig/<version> (std.http)`) is never sent to the gateway.
pub const user_agent = "fx/" ++ build_options.app_version;
var resolved_model_trace_emitted = std.atomic.Value(bool).init(false);
var test_cancel_watcher_spawn_error: ?anyerror = null;
var test_cancel_watcher_poll_ms: ?i64 = null;
var test_cancel_watcher_waiting: ?*std.Io.Event = null;
/// Runs after a pooled stream's finish, before its body drains.
var test_before_pool_drain: ?*const fn () void = null;
var test_open_poll_ms: ?i64 = null;
/// Waits `waitForOpen` began while its open still ran.
var test_open_waits_while_running: std.atomic.Value(u32) = .init(0);
/// How long a test waits for a wait it expects to begin or end before it fails.
const test_open_wait_limit_ms: i64 = 3_000;
const test_open_wait_limit: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(test_open_wait_limit_ms), .clock = .awake } };

/// Yields until `OpenJob.waitForOpen` began a wait, for at most
/// `test_open_wait_limit_ms`. Returns whether it began one.
fn openWaitBeganForTest() bool {
    const zio = io_mod.getIo();
    const started = std.Io.Clock.Timestamp.now(zio, .awake);
    while (test_open_waits_while_running.load(.monotonic) == 0) {
        if (started.durationTo(std.Io.Clock.Timestamp.now(zio, .awake)).raw.toMilliseconds() >= test_open_wait_limit_ms) return false;
        // A failed yield only checks the count once more.
        std.Thread.yield() catch {};
    }
    return true;
}

/// The most of a failed answer's body a Gateway stream keeps (RULES D8). A longer
/// body is dropped, and `err_body` holds `oversized_gateway_error_body`.
const max_gateway_error_body_bytes: usize = 1024 * 1024;
const oversized_gateway_error_body = "AI Gateway error response exceeded the local limit";

pub const StreamResult = struct {
    status: std.http.Status,
    completion: types.ModelCompletion = .{},
    /// Can quote the key the request sent, so it is freed wiped. At most
    /// `max_gateway_error_body_bytes`.
    err_body: ?[]u8 = null,
    retry_after_seconds: ?u64 = null,

    /// Frees all owned response buffers allocated for this stream result.
    pub fn deinit(self: *StreamResult, alloc: std.mem.Allocator) void {
        if (self.err_body) |body| secret.zeroAndFree(alloc, body);
        deinitGatewayCompletion(alloc, &self.completion);
        const status = self.status;
        self.* = .{ .status = status };
    }
};

/// Possibly-sent model requests are retried by the agent so transport retries
/// cannot multiply the logical response budget. Other gateway consumers keep
/// their existing bounded transport retry behavior.
pub const ProviderAttemptOwner = agent_stream_provider.ProviderAttemptOwner;

const usage_response_max_bytes: usize = 1024 * 1024;
const usage_request_timeout_ms: i64 = 15_000;

/// The provider account a usage GET names, with the headers that provider
/// expects.
pub const UsageAccount = union(enum) {
    none,
    /// ChatGPT, for Codex: `chatgpt-account-id`.
    chatgpt: []const u8,
    /// The Grok CLI proxy: `x-userid`.
    grok: []const u8,
};

/// One bounded GET for usage. `gateway_team` sends the AI Gateway team
/// header; `account` sends a provider's account headers. Redirects are
/// refused, so the bearer never leaves the URL's origin.
pub fn fetchUsageGet(
    alloc: std.mem.Allocator,
    bearer: []const u8,
    gateway_team: ?[]const u8,
    account: UsageAccount,
    url: []const u8,
    cancel_flag: *std.atomic.Value(bool),
) !GetResult {
    var operation = UsageGetOperation{
        .alloc = alloc,
        .bearer = bearer,
        .gateway_team = gateway_team,
        .account = account,
        .url = url,
    };
    return runBoundedHttpOperation(
        GetResult,
        alloc,
        cancel_flag,
        std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
            .clock = .awake,
            .raw = .fromMilliseconds(usage_request_timeout_ms),
        }),
        &operation,
    );
}

/// The same GET as `fetchUsageGet`, through a host transport instead of
/// fx's own HTTP client: the JS host in WebAssembly, which cannot open
/// sockets. Pulses `cooperative_pulse` while the host has nothing ready.
/// Redirects are refused here too: the JS host sends the GET with
/// `redirect: "manual"` and reports a redirect as its 3xx or as status 0,
/// never as the answer (`sdk/wasm-runtime.js` `streamOpen`).
pub fn fetchUsageGetThroughHost(
    alloc: std.mem.Allocator,
    transport: host_stream_provider.Transport,
    bearer: []const u8,
    gateway_team: ?[]const u8,
    account: UsageAccount,
    url: []const u8,
    cancel_flag: *std.atomic.Value(bool),
    cooperative_pulse: ?agent_stream_provider.CooperativePulse,
) !GetResult {
    const authorization = try secret.allocPrint(alloc, "Bearer {s}", .{bearer});
    defer secret.zeroAndFree(alloc, authorization);
    var headers_buf: [5]std.http.Header = undefined;
    headers_buf[0] = .{ .name = "authorization", .value = authorization };
    const extra = usageExtraHeaders(headers_buf[1..5], gateway_team, account);
    const response = host_stream_provider.getBounded(
        alloc,
        transport,
        url,
        headers_buf[0 .. 1 + extra.len],
        usage_response_max_bytes,
        cancel_flag,
        std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
            .clock = .awake,
            .raw = .fromMilliseconds(usage_request_timeout_ms),
        }),
        cooperative_pulse,
    ) catch |err| switch (err) {
        error.ResponseTooLarge => return error.UsageResponseTooLarge,
        else => return err,
    };
    return .{ .status = response.status, .body = response.body };
}

/// The headers a usage GET sends besides `authorization`: the AI Gateway
/// team, or the provider account. Borrows from the arguments.
fn usageExtraHeaders(buf: *[4]std.http.Header, gateway_team: ?[]const u8, account: UsageAccount) []const std.http.Header {
    var count = gatewayModelCatalogExtraHeaders(buf, gateway_team).len;
    switch (account) {
        .none => {},
        .chatgpt => |id| {
            buf[count] = .{ .name = "chatgpt-account-id", .value = id };
            buf[count + 1] = .{ .name = "originator", .value = "fx" };
            count += 2;
        },
        // The proxy reads a subscription token only with the Grok CLI's
        // token-auth marker, the same one fx's Grok requests send.
        .grok => |id| {
            buf[count] = .{ .name = "X-XAI-Token-Auth", .value = "xai-grok-cli" };
            buf[count + 1] = .{ .name = "x-userid", .value = id };
            buf[count + 2] = .{ .name = "x-grok-client-identifier", .value = "fx" };
            count += 3;
        },
    }
    return buf[0..count];
}

test "usage GETs send the team or provider account headers, whichever transport carries them" {
    var buf: [4]std.http.Header = undefined;
    try std.testing.expectEqual(@as(usize, 0), usageExtraHeaders(&buf, null, .none).len);
    try std.testing.expectEqual(@as(usize, 0), usageExtraHeaders(&buf, "", .none).len);

    const team = usageExtraHeaders(&buf, "team_example", .none);
    try std.testing.expectEqual(@as(usize, 1), team.len);
    try std.testing.expectEqualStrings(vercel_ai_gateway_team_header, team[0].name);
    try std.testing.expectEqualStrings("team_example", team[0].value);

    const chatgpt = usageExtraHeaders(&buf, null, .{ .chatgpt = "account-example" });
    try std.testing.expectEqual(@as(usize, 2), chatgpt.len);
    try std.testing.expectEqualStrings("chatgpt-account-id", chatgpt[0].name);
    try std.testing.expectEqualStrings("account-example", chatgpt[0].value);
    try std.testing.expectEqualStrings("originator", chatgpt[1].name);

    const grok = usageExtraHeaders(&buf, null, .{ .grok = "user-example" });
    try std.testing.expectEqual(@as(usize, 3), grok.len);
    try std.testing.expectEqualStrings("X-XAI-Token-Auth", grok[0].name);
    try std.testing.expectEqualStrings("x-userid", grok[1].name);
    try std.testing.expectEqualStrings("user-example", grok[1].value);
    try std.testing.expectEqualStrings("x-grok-client-identifier", grok[2].name);
}

const UsageGetOperation = struct {
    alloc: std.mem.Allocator,
    bearer: []const u8,
    gateway_team: ?[]const u8,
    account: UsageAccount,
    url: []const u8,

    fn run(self: *@This()) !GetResult {
        const uri = try std.Uri.parse(self.url);
        const auth_header = try secret.allocPrint(self.alloc, "Bearer {s}", .{self.bearer});
        defer secret.zeroAndFree(self.alloc, auth_header);
        var extra_headers_buf: [4]std.http.Header = undefined;
        var opened = try openRequestOnJob(.GET, uri, .{
            .headers = .{
                .accept_encoding = .omit,
                .user_agent = .{ .override = user_agent },
                .authorization = .{ .override = auth_header },
            },
            .extra_headers = usageExtraHeaders(&extra_headers_buf, self.gateway_team, self.account),
            .redirect_behavior = .unhandled,
        });
        defer opened.deinit();
        const req = &opened.request;
        try req.sendBodiless();
        if (req.connection) |conn| try conn.flush();

        var response = try req.receiveHead(&.{});
        // A refusal's body can quote the bearer, so it is read and freed
        // wiped, and the transfer buffer that held it is wiped too.
        var transfer_buffer: [16 * 1024]u8 = undefined;
        defer std.crypto.secureZero(u8, &transfer_buffer);
        const reader = response.reader(&transfer_buffer);
        const body = secret.allocRemaining(
            self.alloc,
            reader,
            .limited(usage_response_max_bytes),
        ) catch |err| switch (err) {
            error.StreamTooLong => return error.UsageResponseTooLarge,
            error.ReadFailed => return bodyReadError(&response),
            else => return err,
        };
        if (plainBodyCutOff(&response, body.len)) {
            secret.zeroAndFree(self.alloc, body);
            return error.HttpBodyCutOff;
        }
        return .{ .status = response.head.status, .body = body };
    }
};

pub fn fetchGatewayGetResult(alloc: std.mem.Allocator, api_key: ?[]const u8, path: []const u8) !GetResult {
    // The client's connection holds the Authorization head, so its blocks go back wiped.
    var wiping: secret.Wiping = .init(alloc);
    var client = net_proxy.newClient(wiping.allocator());
    defer client.deinit();
    // Its one caller checks a key against `/v1/models`, which answers with
    // the whole catalog, so it takes the catalog reader's cap.
    return fetchGatewayGet(alloc, api_key, path, &client, max_gateway_json_bytes);
}

/// The largest `/v1/credits` answer fx reads. The answer is a few numbers,
/// well under 1 KiB, and a refusal is a short error; 1 MiB matches the
/// `/usage` reader's cap and leaves room for a proxy's error page.
const credits_response_max_bytes: usize = 1024 * 1024;

/// The GET of `fetchGatewayGetResult`, on `client`, or with no client on an
/// open job, where a body shorter than its Content-Length is
/// `error.HttpBodyCutOff`. A body longer than `max_bytes` is
/// `error.GatewayJsonResponseTooLarge`, as in the catalog reader.
fn fetchGatewayGet(alloc: std.mem.Allocator, api_key: ?[]const u8, path: []const u8, client: ?*std.http.Client, max_bytes: usize) !GetResult {
    const default_url = try alloc.print("{s}{s}", .{ gatewayBaseUrl(), path });
    defer alloc.free(default_url);
    const url = try resolveE2eGatewayUrl(e2e_gateway_credits_url_env, default_url);

    var auth_header: ?[]u8 = null;
    defer if (auth_header) |value| secret.zeroAndFree(alloc, value);

    var headers: std.http.Client.Request.Headers = .{};
    headers.user_agent = .{ .override = user_agent };
    if (api_key) |key| {
        auth_header = try secret.allocPrint(alloc, "Bearer {s}", .{key});
        headers.authorization = .{ .override = auth_header.? };
    }

    const uri = try std.Uri.parse(url);
    const request_options: std.http.Client.RequestOptions = .{ .headers = headers, .redirect_behavior = .unhandled };
    if (client) |own| {
        try tls_roots.prepareClient(own, uri);
        var req = try net_proxy.open(own, .GET, uri, request_options);
        defer req.deinit();
        return readGatewayGet(alloc, &req, max_bytes, false);
    }
    var opened = try openRequestOnJob(.GET, uri, request_options);
    defer opened.deinit();
    return readGatewayGet(alloc, &opened.request, max_bytes, true);
}

/// Sends the GET on `req` and reads its whole answer, up to `max_bytes`.
fn readGatewayGet(alloc: std.mem.Allocator, req: *std.http.Client.Request, max_bytes: usize, require_whole_body: bool) !GetResult {
    try req.sendBodiless();
    if (req.connection) |conn| try conn.flush();
    var response = try req.receiveHead(&.{});
    // The request carried the key, and its answer can quote it: the body
    // grows through `secret.Wiping`, and the transfer buffer is wiped too.
    var transfer_buffer: [16 * 1024]u8 = undefined;
    defer std.crypto.secureZero(u8, &transfer_buffer);
    const body = decodeGatewayJsonBody(alloc, response.head.content_encoding, response.reader(&transfer_buffer), max_bytes) catch |err| {
        return if (err == error.ReadFailed) bodyReadError(&response) else err;
    };
    if (require_whole_body and plainBodyCutOff(&response, body.len)) {
        secret.zeroAndFree(alloc, body);
        return error.HttpBodyCutOff;
    }
    return .{ .status = response.head.status, .body = body };
}

/// `fetchGatewayGetResult` with bounds: it fails with `error.Cancelled` once
/// `cancel_flag` is set and with `error.Timeout` after
/// `gateway_json_fetch_timeout_ms`, so a stalled endpoint cannot hold the
/// caller. It reads at most `credits_response_max_bytes`.
pub fn fetchGatewayGetResultCancellable(
    alloc: std.mem.Allocator,
    api_key: ?[]const u8,
    path: []const u8,
    cancel_flag: *std.atomic.Value(bool),
) !GetResult {
    var operation = GatewayGetOperation{ .alloc = alloc, .api_key = api_key, .path = path };
    const deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = .awake,
        .raw = .fromMilliseconds(gateway_json_fetch_timeout_ms),
    });
    return runBoundedHttpOperation(GetResult, alloc, cancel_flag, deadline, &operation);
}

const GatewayGetOperation = struct {
    alloc: std.mem.Allocator,
    api_key: ?[]const u8,
    path: []const u8,

    fn run(self: *@This()) !GetResult {
        // Its one caller reads `/v1/credits`.
        return fetchGatewayGet(self.alloc, self.api_key, self.path, null, credits_response_max_bytes);
    }
};

/// Sets `connected`, when given, once the request has a connection: the DNS
/// lookup, connect, and any TLS handshake are done.
pub fn fetchGatewayJsonCancellable(
    alloc: std.mem.Allocator,
    api_key: ?[]const u8,
    gateway_team: ?[]const u8,
    url: []const u8,
    cancel_flag: *std.atomic.Value(bool),
    connected: ?*std.atomic.Value(bool),
) !GatewayJsonResult {
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;

    const request_url = try resolveE2eGatewayUrl(e2e_gateway_models_url_env, url);
    return fetchGatewayJsonAtUrlCancellable(alloc, api_key, gateway_team, request_url, cancel_flag, gateway_json_fetch_timeout_ms, connected);
}

/// A stalled catalog request fails with `error.Timeout` after this long, so a
/// hung endpoint cannot hold a background refresh or an ACP options request.
const gateway_json_fetch_timeout_ms: i64 = 30_000;

fn fetchGatewayJsonAtUrlCancellable(
    alloc: std.mem.Allocator,
    api_key: ?[]const u8,
    gateway_team: ?[]const u8,
    url: []const u8,
    cancel_flag: *std.atomic.Value(bool),
    timeout_ms: i64,
    connected: ?*std.atomic.Value(bool),
) !GatewayJsonResult {
    var operation = GatewayJsonFetchOperation{
        .alloc = alloc,
        .api_key = api_key,
        .gateway_team = gateway_team,
        .url = url,
        .cancel_flag = cancel_flag,
        .connected = connected,
    };
    const deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = .awake,
        .raw = .fromMilliseconds(timeout_ms),
    });
    return runBoundedHttpOperation(GatewayJsonResult, alloc, cancel_flag, deadline, &operation);
}

const GatewayJsonFetchOperation = struct {
    alloc: std.mem.Allocator,
    api_key: ?[]const u8,
    gateway_team: ?[]const u8,
    url: []const u8,
    cancel_flag: *std.atomic.Value(bool),
    connected: ?*std.atomic.Value(bool),

    fn run(self: *@This()) !GatewayJsonResult {
        return fetchGatewayJsonAtUrlCore(
            self.alloc,
            self.api_key,
            self.gateway_team,
            self.url,
            self.cancel_flag,
            self.connected,
        );
    }
};

fn fetchGatewayJsonAtUrlCore(
    alloc: std.mem.Allocator,
    api_key: ?[]const u8,
    gateway_team: ?[]const u8,
    url: []const u8,
    cancel_flag: *std.atomic.Value(bool),
    connected: ?*std.atomic.Value(bool),
) !GatewayJsonResult {
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;

    const uri = try std.Uri.parse(url);

    var auth_header: ?[]u8 = null;
    defer if (auth_header) |value| secret.zeroAndFree(alloc, value);

    var headers: std.http.Client.Request.Headers = .{};
    headers.user_agent = .{ .override = user_agent };
    if (api_key) |key| {
        auth_header = try secret.allocPrint(alloc, "Bearer {s}", .{key});
        headers.authorization = .{ .override = auth_header.? };
    }
    var extra_headers_buf: [1]std.http.Header = undefined;
    const extra_headers = gatewayModelCatalogExtraHeaders(&extra_headers_buf, gateway_team);

    var opened = openRequestOnJob(.GET, uri, .{
        .headers = headers,
        .extra_headers = extra_headers,
        .redirect_behavior = .unhandled,
    }) catch |err| {
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;
        return err;
    };
    defer opened.deinit();
    const req = &opened.request;
    // The open returns once the connection is open, TLS included.
    if (connected) |flag| flag.store(true, .release);
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;

    var cancel_watch_done: std.Io.Event = .unset;
    var cancel_watcher = if (req.connection) |conn|
        try spawn_gateway_cancel_watcher(&cancel_watch_done, cancel_flag, null, null, conn.stream_writer.stream)
    else
        null;
    defer {
        cancel_watch_done.set(io_mod.getIo());
        if (cancel_watcher) |*watcher| {
            if (watcher.await(io_mod.getIo())) {
                if (req.connection) |conn| conn.closing = true;
            }
        }
    }
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;

    req.sendBodiless() catch |err| {
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;
        return err;
    };
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;
    if (req.connection) |conn| {
        conn.flush() catch |err| {
            if (cancel_flag.load(.seq_cst)) return error.Cancelled;
            return err;
        };
    }
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;

    var response = req.receiveHead(&.{}) catch |err| {
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;
        return err;
    };
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;
    if (failedGatewayJsonStatus(response.head.status)) |status| return .{ .http_status = status };

    // The request carried the key, and its answer can quote it.
    var transfer_buffer: [64 * 1024]u8 = undefined;
    defer std.crypto.secureZero(u8, &transfer_buffer);
    const raw_reader = response.reader(&transfer_buffer);
    const body = decodeGatewayJsonBody(alloc, response.head.content_encoding, raw_reader, max_gateway_json_bytes) catch |err| {
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;
        return if (err == error.ReadFailed) bodyReadError(&response) else err;
    };
    errdefer secret.zeroAndFree(alloc, body);
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;
    if (plainBodyCutOff(&response, body.len)) return error.HttpBodyCutOff;
    return .{ .success = body };
}

/// About fifty times today's model catalog. A larger response fails rather
/// than growing memory without bound.
const max_gateway_json_bytes: usize = 16 * 1024 * 1024;

/// The compact zstd decoder partitions one caller buffer into the window plus
/// block and literal scratch without heap allocation.
const zstd_decompress_buffer_bytes: usize = http_decompress.zstd_decompress_buffer_bytes;

/// Transfer buffer for streaming zstd HTTP responses.
const zstd_transfer_buffer_bytes: usize = 64 * 1024;

fn decodeGatewayJsonBody(
    alloc: std.mem.Allocator,
    encoding: std.http.ContentEncoding,
    raw_reader: *std.Io.Reader,
    max_bytes: usize,
) ![]u8 {
    if (encoding == .identity) return readGatewayJsonBody(alloc, raw_reader, max_bytes);
    const decompress_buffer: []u8 = switch (encoding) {
        .identity => unreachable,
        .zstd => try alloc.alloc(u8, zstd_decompress_buffer_bytes),
        .deflate, .gzip => try alloc.alloc(u8, std.compress.flate.max_window_len),
        .compress => return error.UnsupportedCompressionMethod,
    };
    // The window holds the body as it decodes.
    defer secret.zeroAndFree(alloc, decompress_buffer);

    var decompress: http_decompress.Decompress = undefined;
    const reader = http_decompress.Decompress.init(&decompress, raw_reader, decompress_buffer, encoding);
    // ReadFailed alone hides why the body failed; the decoder's error says whether it was cut off or broken.
    return readGatewayJsonBody(alloc, reader, max_bytes) catch |err| {
        if (err == error.ReadFailed) {
            if (decompressError(encoding, &decompress)) |decoded| return decoded;
        }
        return err;
    };
}

/// Returns the caller-owned body, or `error.GatewayJsonResponseTooLarge` when
/// it exceeds `max_bytes`. The request carried the key, and the body can
/// quote it, so the caller frees it with `secret.zeroAndFree`.
fn readGatewayJsonBody(alloc: std.mem.Allocator, reader: *std.Io.Reader, max_bytes: usize) ![]u8 {
    return secret.allocRemaining(alloc, reader, .limited(max_bytes)) catch |err| switch (err) {
        error.StreamTooLong => error.GatewayJsonResponseTooLarge,
        else => |e| e,
    };
}

test "gateway JSON bodies past the size cap fail instead of growing" {
    var at_cap = std.Io.Reader.fixed("12345678");
    const body = try readGatewayJsonBody(std.testing.allocator, &at_cap, 8);
    defer std.testing.allocator.free(body);
    try std.testing.expectEqualStrings("12345678", body);

    var over_cap = std.Io.Reader.fixed("123456789");
    try std.testing.expectError(
        error.GatewayJsonResponseTooLarge,
        readGatewayJsonBody(std.testing.allocator, &over_cap, 8),
    );
}

test "gateway JSON body decode rejects malformed gzip and enforces size cap" {
    const alloc = std.testing.allocator;
    const sample = "{\"object\":\"list\",\"data\":[{\"id\":\"fx/test-model\"}]}";

    var compressed_out = try std.Io.Writer.Allocating.initCapacity(alloc, 64);
    defer compressed_out.deinit();
    var flate_scratch: [std.compress.flate.max_window_len]u8 = undefined;
    var compressor = try std.compress.flate.Compress.init(&compressed_out.writer, &flate_scratch, .gzip, .fastest);
    try compressor.writer.writeAll(sample);
    try compressor.finish();
    const gzip_bytes = compressed_out.written();

    var valid_reader = std.Io.Reader.fixed(gzip_bytes);
    const decoded = try decodeGatewayJsonBody(alloc, .gzip, &valid_reader, max_gateway_json_bytes);
    defer alloc.free(decoded);
    try std.testing.expectEqualStrings(sample, decoded);

    var truncated_reader = std.Io.Reader.fixed(gzip_bytes[0 .. gzip_bytes.len - 4]);
    try std.testing.expectError(error.EndOfStream, decodeGatewayJsonBody(alloc, .gzip, &truncated_reader, max_gateway_json_bytes));

    // The fixture ends inside a deflate block header, so the decoder reports the end of its input.
    var corrupt_reader = std.Io.Reader.fixed("\x1f\x8b\x08\x00bad-gzip");
    try std.testing.expectError(error.EndOfStream, decodeGatewayJsonBody(alloc, .gzip, &corrupt_reader, max_gateway_json_bytes));

    var not_gzip_reader = std.Io.Reader.fixed(sample);
    try std.testing.expectError(error.BadGzipHeader, decodeGatewayJsonBody(alloc, .gzip, &not_gzip_reader, max_gateway_json_bytes));

    var compress_reader = std.Io.Reader.fixed(sample);
    try std.testing.expectError(
        error.UnsupportedCompressionMethod,
        decodeGatewayJsonBody(alloc, .compress, &compress_reader, max_gateway_json_bytes),
    );

    var cap_reader = std.Io.Reader.fixed(gzip_bytes);
    try std.testing.expectError(
        error.GatewayJsonResponseTooLarge,
        decodeGatewayJsonBody(alloc, .gzip, &cap_reader, sample.len - 1),
    );
}

/// Serves `answer` once, then reads it with the AI Gateway catalog reader.
fn readGatewayJsonFromLoopbackAnswer(answer: []const u8) !GatewayJsonResult {
    const alloc = std.testing.allocator;
    var server = try raw_answer_testing.AnswerServer.start(alloc, answer);
    const url = try server.url(alloc, "/v1/models");
    defer alloc.free(url);
    var cancel = std.atomic.Value(bool).init(false);
    const result = fetchGatewayJsonAtUrlCancellable(alloc, null, null, url, &cancel, gateway_json_fetch_timeout_ms, null);
    try server.finish();
    return result;
}

test "gateway JSON reader reports a 200 body cut inside its Content-Length as cut off" {
    try std.testing.expectError(error.HttpBodyCutOff, readGatewayJsonFromLoopbackAnswer(
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 4096\r\nConnection: close\r\n\r\n{\"data\":[]}",
    ));
}

test "gateway JSON reader returns the gzip decoder's error for a body marked gzip that is not gzip" {
    try std.testing.expectError(error.BadGzipHeader, readGatewayJsonFromLoopbackAnswer(
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Encoding: gzip\r\nContent-Length: 11\r\nConnection: close\r\n\r\n{\"data\":[]}",
    ));
}

// --- Wiped catalog bodies (RULES S3, `tests/tla/secret/SecretWipe.tla` NoSecretReleased) ---
// A `ReleaseScan` tells a wipe from a free only in ReleaseFast and ReleaseSmall, where a free
// does not overwrite the block.

/// A catalog answer that quotes the key first, then pads past the reader's
/// buffer, so the body grows after it holds the key. The caller frees it.
fn catalogQuotingKey(alloc: std.mem.Allocator) ![]u8 {
    const padding: [20_000]u8 = @splat('x');
    return alloc.print("{{\"note\":\"refused SECRET_MARK\",\"pad\":\"{s}\",\"data\":[]}}", .{&padding});
}

test "the gateway JSON reader gives back no block of a catalog answer that quotes the key as the body grows" {
    const body_text = try catalogQuotingKey(std.testing.allocator);
    defer std.testing.allocator.free(body_text);
    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    // A small buffer hands the body over in pieces, so the read grows it.
    var fixed = std.Io.Reader.fixed(body_text);
    var buffer: [64]u8 = undefined;
    var source = fixed.limited(.unlimited, &buffer);
    const body = try decodeGatewayJsonBody(scan.allocator(), .identity, &source.interface, max_gateway_json_bytes);
    const read_back = std.mem.eql(u8, body_text, body);
    secret.zeroAndFree(scan.allocator(), body);
    try std.testing.expect(read_back);
    try scan.expectWiped();
}

test "the gateway JSON reader gives back no block of a gzip catalog answer that quotes the key, its window included" {
    const alloc = std.testing.allocator;
    const body_text = try catalogQuotingKey(alloc);
    defer alloc.free(body_text);
    var compressed = try std.Io.Writer.Allocating.initCapacity(alloc, 64);
    defer compressed.deinit();
    var flate_scratch: [std.compress.flate.max_window_len]u8 = undefined;
    var compressor = try std.compress.flate.Compress.init(&compressed.writer, &flate_scratch, .gzip, .fastest);
    try compressor.writer.writeAll(body_text);
    try compressor.finish();

    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    var reader = std.Io.Reader.fixed(compressed.written());
    const body = try decodeGatewayJsonBody(scan.allocator(), .gzip, &reader, max_gateway_json_bytes);
    const read_back = std.mem.eql(u8, body_text, body);
    secret.zeroAndFree(scan.allocator(), body);
    try std.testing.expect(read_back);
    try scan.expectWiped();
}

test "the gateway JSON reader gives back no block of a cut-off catalog answer that quotes the key" {
    const alloc = std.testing.allocator;
    const answer = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 4096\r\nConnection: close\r\n\r\n{\"note\":\"refused SECRET_MARK\",\"data\":[";
    var server = try raw_answer_testing.AnswerServer.start(alloc, answer);
    const url = try server.url(alloc, "/v1/models");
    defer alloc.free(url);
    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    var cancel = std.atomic.Value(bool).init(false);
    const result = fetchGatewayJsonAtUrlCancellable(scan.allocator(), null, null, url, &cancel, gateway_json_fetch_timeout_ms, null);
    try server.finish();
    try std.testing.expectError(error.HttpBodyCutOff, result);
    try scan.expectWiped();
}

test "a gateway JSON result gives back its body wiped" {
    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    var result: GatewayJsonResult = .{ .success = try scan.allocator().dupe(u8, "{\"note\":\"refused SECRET_MARK\"}") };
    result.deinit(scan.allocator());
    try scan.expectWiped();
}

/// The most bytes of an input that `fuzzGatewayJsonDecode` reads. A saved input past it
/// reads as empty.
const gateway_json_decode_buffer_bytes = 4096;

fn fuzzGatewayJsonDecode(_: void, smith: *std.testing.Smith) !void {
    const alloc = std.testing.allocator;
    var buf: [gateway_json_decode_buffer_bytes]u8 = undefined;
    const raw = buf[0..smith.slice(&buf)];
    const max_bytes: usize = 4096;

    if (raw.len > 0) {
        const encoding: std.http.ContentEncoding = switch (raw[0] % 5) {
            0 => .identity,
            1 => .gzip,
            2 => .deflate,
            3 => .zstd,
            4 => .compress,
            else => unreachable,
        };
        var reader = std.Io.Reader.fixed(raw[1..]);
        if (decodeGatewayJsonBody(alloc, encoding, &reader, max_bytes)) |decoded| {
            defer alloc.free(decoded);
            try std.testing.expect(decoded.len <= max_bytes);
            try std.testing.expect(encoding != .compress);
        } else |err| {
            if (encoding == .compress) try std.testing.expectEqual(error.UnsupportedCompressionMethod, err);
            if (encoding == .identity) return err;
        }
    }

    const plain = raw[0..@min(raw.len, max_bytes)];
    var compressed_out = try std.Io.Writer.Allocating.initCapacity(alloc, 64);
    defer compressed_out.deinit();
    var flate_scratch: [std.compress.flate.max_window_len]u8 = undefined;
    var compressor = try std.compress.flate.Compress.init(&compressed_out.writer, &flate_scratch, .gzip, .fastest);
    try compressor.writer.writeAll(plain);
    try compressor.finish();

    var gzip_reader = std.Io.Reader.fixed(compressed_out.written());
    const round_tripped = try decodeGatewayJsonBody(alloc, .gzip, &gzip_reader, max_bytes);
    defer alloc.free(round_tripped);
    try std.testing.expectEqualSlices(u8, plain, round_tripped);
}

test "gateway JSON body decode stays bounded and round-trips gzip on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzGatewayJsonDecode, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "\x00{\"object\":\"list\",\"data\":[]}",
            "\x01\x1f\x8b\x08\x00bad",
            "\x02bad-zlib",
            "\x03bad-zstd",
            "\x04payload",
        }) ++ @import("fuzz_corpus").gateway_json_decode.*),
    });
}

test "every saved input of the gateway_json_decode fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").gateway_json_decode, gateway_json_decode_buffer_bytes);
}

fn failedGatewayJsonStatus(status: std.http.Status) ?std.http.Status {
    return if (status == .ok) null else status;
}

test "gateway JSON transport preserves non-success HTTP status" {
    try std.testing.expect(failedGatewayJsonStatus(.ok) == null);
    try std.testing.expectEqual(std.http.Status.unauthorized, failedGatewayJsonStatus(.unauthorized).?);
    try std.testing.expectEqual(std.http.Status.too_many_requests, failedGatewayJsonStatus(.too_many_requests).?);
    try std.testing.expectEqual(std.http.Status.service_unavailable, failedGatewayJsonStatus(.service_unavailable).?);
}

pub fn gatewayBaseUrl() []const u8 {
    // A refused value falls back to the gateway endpoint or the default
    // gateway; startup names it.
    return switch (gateway_base_url.decide(io_mod.getenv(gateway_base_url.env_name))) {
        .accepted => |url| url,
        .unset => gateway_endpoint.baseUrl() orelse default_gateway_base_url,
        .refused => |refusal| {
            debug_trace.logf("stream", "ignoring {s}: {s}", .{ gateway_base_url.env_name, @tagName(refusal) });
            return gateway_endpoint.baseUrl() orelse default_gateway_base_url;
        },
    };
}

/// Monotonic request-delivery evidence. It becomes possibly sent before the
/// first body write so any later transport failure is treated as potentially billed.
pub const DeliveryCertainty = agent_stream_provider.DeliveryCertainty;

const ConnectionSetupOutcome = union(enum) {
    request_succeeded,
    request_failed: anyerror,
};

const ConnectionSetupAction = union(enum) {
    succeed,
    retry,
    fail: anyerror,
    cancelled,
};

const ConnectionSetupSnapshot = struct {
    attempt: usize,
    attempt_limit: usize,
    now: std.Io.Clock.Timestamp,
    deadline: std.Io.Clock.Timestamp,
    cancelled: bool,
    delivery: DeliveryCertainty.State,
    outcome: ConnectionSetupOutcome,
};

const ConnectionSetupDecision = struct {
    action: ConnectionSetupAction,
};

fn decideConnectionSetup(snapshot: ConnectionSetupSnapshot) ConnectionSetupDecision {
    if (snapshot.cancelled) return .{ .action = .cancelled };
    if (!std.Io.Clock.Timestamp.compare(snapshot.now, .lt, snapshot.deadline)) {
        return .{ .action = .{ .fail = error.ConnectionSetupTimedOut } };
    }

    return switch (snapshot.outcome) {
        .request_succeeded => .{ .action = .succeed },
        .request_failed => |err| if (isRetryableConnectionSetupError(err) and
            snapshot.delivery == .definitely_unsent and
            snapshot.attempt < snapshot.attempt_limit)
            .{ .action = .retry }
        else
            .{ .action = .{ .fail = err } },
    };
}

fn isRetryableConnectionSetupError(err: anyerror) bool {
    return err == error.TlsInitializationFailed or isRetryableGatewayError(err);
}

/// std.http.Client does not mark a connection closing when the body write or
/// flush fails, so deinit would release a poisoned connection (with possibly
/// buffered unsent bytes) back to the pool. Mark it ourselves so a send
/// failure can never hand a dirty connection to the next borrower.
fn markPooledConnectionClosing(req: *std.http.Client.Request, request: StreamRequest) void {
    if (request.shared_pool == null) return;
    if (req.connection) |conn| conn.closing = true;
}

/// Writes the request head and body and flushes them to the connection.
pub fn sendRequestBody(req: *std.http.Client.Request, payload: []const u8, send_buf: []u8) std.Io.Writer.Error!void {
    var body_writer = try req.sendBodyUnflushed(send_buf);
    try body_writer.writer.writeAll(payload);
    try body_writer.end();
    if (req.connection) |conn| try conn.flush();
}

/// Traces a stale-connection retry. Only the failed socket is marked closing
/// (`markPooledConnectionClosing`); healthy sibling idle sockets remain pooled,
/// and the retry opens fresh (`force_fresh`).
fn prepareFreshConnectionRetry(
    trace_ctx: debug_trace.TraceContext,
    attempt: usize,
    evidence: StaleConnectionEvidence,
) void {
    traceReusedConnectionFailure("stale_connection_retry", trace_ctx, attempt, evidence, 0);
}

fn errorNameOrNone(err: ?anyerror) []const u8 {
    return if (err) |cause| @errorName(cause) else "none";
}

/// Records what a failure on a reused connection looked like, whether it was
/// resent or reported, so a "Network interrupted" report can be explained
/// from the trace.
fn traceReusedConnectionFailure(
    event: []const u8,
    trace_ctx: debug_trace.TraceContext,
    attempt: usize,
    evidence: StaleConnectionEvidence,
    idle_closed: usize,
) void {
    const socket_err = errorNameOrNone(evidence.socket_error);
    switch (evidence.stage) {
        .send => debug_trace.eventfDynamic("gateway", event, trace_ctx, "attempt={d} stage=send err={s} socket_err={s} idle_closed={d}", .{
            attempt + 1,
            @errorName(evidence.transport_error),
            socket_err,
            idle_closed,
        }),
        .head => debug_trace.eventfDynamic("gateway", event, trace_ctx, "attempt={d} stage=head err={s} socket_err={s} received_bytes={d} elapsed_ms={d} idle_closed={d}", .{
            attempt + 1,
            @errorName(evidence.transport_error),
            socket_err,
            evidence.received_bytes,
            evidence.elapsed_ms,
            idle_closed,
        }),
    }
}

const StaleConnectionStage = enum { send, head };

/// A connection the server closed while idle fails within one round trip of
/// the write. A head failure later than this may follow a request the server
/// read, so it is reported instead of resent.
const stale_connection_head_window_ms: i64 = 5_000;

/// What one failed request on a pooled connection looked like.
const StaleConnectionEvidence = struct {
    stage: StaleConnectionStage,
    reused: bool,
    /// The error the request failed with.
    transport_error: anyerror,
    /// The same failure after cancellation, wake, and watchdog evidence.
    reported_error: anyerror,
    /// The error the socket stored. std reports every socket error as
    /// `ReadFailed` or `WriteFailed`, including a cancelled read or write.
    socket_error: ?anyerror = null,
    /// Response bytes already received, decoded or still undecrypted.
    received_bytes: usize = 0,
    /// Time from the end of the send to the head failure, including sleep.
    elapsed_ms: i64 = 0,
};

/// A pooled connection that the server closed while it sat idle fails as
/// soon as fx writes the request or reads the response head, before any
/// response byte arrives, and the socket says the peer closed it. Servers
/// close idle connections without reading what arrives next, so the request
/// goes out once more on a fresh connection and the failure is never
/// reported. Everything else is reported as before: a fresh connection, a
/// cancelled read or write such as a request deadline, any other socket or
/// TLS error, any received response byte, a head failure outside the window,
/// and failures that cancellation, a wake from sleep, or a watchdog overrode.
fn isStaleConnectionFailure(evidence: StaleConnectionEvidence) bool {
    if (!evidence.reused or evidence.reported_error != evidence.transport_error) return false;
    const peer_closed = if (evidence.socket_error) |cause| isPeerClosedError(cause) else false;
    return switch (evidence.stage) {
        .send => peer_closed,
        .head => evidence.received_bytes == 0 and
            evidence.elapsed_ms <= stale_connection_head_window_ms and
            ((evidence.transport_error == error.ReadFailed and peer_closed) or
                (evidence.transport_error == error.HttpConnectionClosing and evidence.socket_error == null)),
    };
}

fn isPeerClosedError(err: anyerror) bool {
    return err == error.ConnectionResetByPeer or err == error.SocketUnconnected;
}

test "only a reused connection the peer closed before the first response byte is stale" {
    const stale = [_]StaleConnectionEvidence{
        .{ .stage = .send, .reused = true, .transport_error = error.WriteFailed, .reported_error = error.WriteFailed, .socket_error = error.ConnectionResetByPeer },
        .{ .stage = .send, .reused = true, .transport_error = error.WriteFailed, .reported_error = error.WriteFailed, .socket_error = error.SocketUnconnected },
        .{ .stage = .head, .reused = true, .transport_error = error.HttpConnectionClosing, .reported_error = error.HttpConnectionClosing },
        .{ .stage = .head, .reused = true, .transport_error = error.ReadFailed, .reported_error = error.ReadFailed, .socket_error = error.ConnectionResetByPeer, .elapsed_ms = 4_999 },
    };
    for (stale) |evidence| try std.testing.expect(isStaleConnectionFailure(evidence));

    const reported = [_]StaleConnectionEvidence{
        // A fresh connection failing is a real network problem.
        .{ .stage = .send, .reused = false, .transport_error = error.WriteFailed, .reported_error = error.WriteFailed, .socket_error = error.ConnectionResetByPeer },
        .{ .stage = .head, .reused = false, .transport_error = error.HttpConnectionClosing, .reported_error = error.HttpConnectionClosing },
        // A request deadline cancels the socket read or write in place.
        .{ .stage = .send, .reused = true, .transport_error = error.WriteFailed, .reported_error = error.WriteFailed, .socket_error = error.Canceled },
        .{ .stage = .head, .reused = true, .transport_error = error.ReadFailed, .reported_error = error.ReadFailed, .socket_error = error.Canceled },
        // Other socket errors, and TLS errors that leave no socket error.
        .{ .stage = .head, .reused = true, .transport_error = error.ReadFailed, .reported_error = error.ReadFailed, .socket_error = error.NetworkDown },
        .{ .stage = .head, .reused = true, .transport_error = error.ReadFailed, .reported_error = error.ReadFailed },
        .{ .stage = .send, .reused = true, .transport_error = error.WriteFailed, .reported_error = error.WriteFailed },
        // Cancellation evidence outranks the socket error.
        .{ .stage = .send, .reused = true, .transport_error = error.WriteFailed, .reported_error = error.Cancelled, .socket_error = error.ConnectionResetByPeer },
        // Once the server has started answering, resending could run the request twice.
        .{ .stage = .head, .reused = true, .transport_error = error.ReadFailed, .reported_error = error.ReadFailed, .socket_error = error.ConnectionResetByPeer, .received_bytes = 17 },
        .{ .stage = .head, .reused = true, .transport_error = error.HttpRequestTruncated, .reported_error = error.HttpRequestTruncated },
        .{ .stage = .head, .reused = true, .transport_error = error.HttpHeadersInvalid, .reported_error = error.HttpHeadersInvalid },
        // A head that dies long after the send may follow a request the server read.
        .{ .stage = .head, .reused = true, .transport_error = error.HttpConnectionClosing, .reported_error = error.HttpConnectionClosing, .elapsed_ms = 5_001 },
    };
    for (reported) |evidence| try std.testing.expect(!isStaleConnectionFailure(evidence));
}

const ConnectionSetupTiming = struct {
    timeout_ms: i64 = gateway_connection_setup_timeout_ms,
};

const ResponseHeadTiming = struct {
    timeout_ms: i64 = 120_000,
    /// Patient head-wait (agent streaming path): a long-thinking model and a
    /// hung gateway are byte-identical on the wire, and the gateway sends no
    /// heartbeat. Never abort a sent request on head silence alone; only a dead
    /// socket, which the dead-peer probes find, or cancellation ends the wait.
    patient: bool = false,
    /// Mid-stream stall watchdog: once the head has arrived, a stream that
    /// produces no bytes for this long is treated as dead (positive evidence,
    /// unlike silence before the head).
    stall_timeout_ms: i64 = 60_000,
};

test "connection setup keeps the production timeout" {
    const timing = ConnectionSetupTiming{};

    try std.testing.expectEqual(@as(i64, 30_000), timing.timeout_ms);
}

test "response head wait keeps the production timeout" {
    const timing = ResponseHeadTiming{};

    try std.testing.expectEqual(@as(i64, 120_000), timing.timeout_ms);
    try std.testing.expect(!timing.patient);
}

const ConnectionSetupEpoch = struct {
    deadline: std.Io.Clock.Timestamp,
    /// Static `EAI_*` name captured on the open job thread when DNS fails.
    last_dns_error: ?[]const u8 = null,

    fn init(timing: ConnectionSetupTiming) ConnectionSetupEpoch {
        const started = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
        return .{
            .deadline = .{
                .clock = .awake,
                .raw = started.raw.addDuration(.fromMilliseconds(timing.timeout_ms)),
            },
        };
    }
};

const RequestOpenOverride = struct {
    ctx: *anyopaque,
    run: *const fn (
        ctx: *anyopaque,
        client: *std.http.Client,
        method: std.http.Method,
        uri: std.Uri,
        options: std.http.Client.RequestOptions,
    ) anyerror!std.http.Client.Request,
};

const StreamCoreOptions = struct {
    setup_timing: ConnectionSetupTiming = .{},
    response_head_timing: ResponseHeadTiming = .{},
    request_open_override: ?RequestOpenOverride = null,
};

const ConnectedRequestWatch = struct {
    const Phase = enum(u8) {
        sending,
        awaiting_head,
        streaming,
        completed,
        timed_out,
        cancelled,
        stalled,
        /// The connection's local address left the machine.
        address_gone,
    };

    phase: std.atomic.Value(Phase) = .init(.sending),
    response_head_deadline: std.Io.Clock.Timestamp = undefined,
    /// Last byte progress in the streaming phase (awake clock, ms). Written by
    /// the consume loop, read by the watcher thread. wasm32-safe via the
    /// project's portable atomic wrapper (wide atomics do not exist there);
    /// millisecond precision is ample for second-scale stall thresholds.
    last_progress_ms: atomic_value.Value(i64) = .init(0),
    /// Boot-clock timestamp (ms) of the latest request send or received bytes,
    /// used to size macOS keepalive probes after a route or wake event.
    last_activity_boot_ms: atomic_value.Value(i64) = .init(0),
    /// Number of stream progress callbacks recorded on the consume thread.
    progress_marks: usize = 0,
    stage_sink: ?agent_stream_provider.StageSink = null,
    stage: std.atomic.Value(agent_stream_provider.TransportStage) = .init(.sending),
    timing: ResponseHeadTiming,

    fn init(timing: ResponseHeadTiming) ConnectedRequestWatch {
        return .{
            .timing = timing,
            .last_activity_boot_ms = .init(bootMilliTimestamp(io_mod.getIo())),
        };
    }

    fn activityBootMs(self: *const ConnectedRequestWatch) i64 {
        return self.last_activity_boot_ms.load(.acquire);
    }

    fn noteActivityBoot(self: *ConnectedRequestWatch) void {
        self.last_activity_boot_ms.store(bootMilliTimestamp(io_mod.getIo()), .release);
    }

    fn setStage(self: *ConnectedRequestWatch, next: agent_stream_provider.TransportStage) void {
        self.stage.store(next, .release);
        if (self.stage_sink) |sink| sink.emit(next);
    }

    fn emitStage(self: *const ConnectedRequestWatch) void {
        if (self.stage_sink) |sink| sink.emit(self.stage.load(.acquire));
    }

    fn arm_response_head(self: *ConnectedRequestWatch) ?anyerror {
        self.noteActivityBoot();
        self.response_head_deadline = std.Io.Clock.Timestamp.fromNow(
            io_mod.getIo(),
            .{
                .clock = .awake,
                .raw = .fromMilliseconds(self.timing.timeout_ms),
            },
        );
        if (self.phase.cmpxchgStrong(
            .sending,
            .awaiting_head,
            .seq_cst,
            .seq_cst,
        )) |winner| return phase_error(winner);
        return null;
    }

    fn commit_response_head(self: *ConnectedRequestWatch) ?anyerror {
        if (self.phase.cmpxchgStrong(
            .awaiting_head,
            .streaming,
            .seq_cst,
            .seq_cst,
        )) |winner| return phase_error(winner);
        self.markStreamProgress();
        return null;
    }

    fn finish(self: *ConnectedRequestWatch) ?anyerror {
        var current = self.phase.load(.seq_cst);
        while (is_active(current)) {
            if (self.phase.cmpxchgWeak(
                current,
                .completed,
                .seq_cst,
                .seq_cst,
            )) |observed| {
                current = observed;
                continue;
            }
            return null;
        }
        return phase_error(current);
    }

    fn finish_error(
        self: *ConnectedRequestWatch,
        transport_error: anyerror,
    ) anyerror {
        return self.finish() orelse transport_error;
    }

    fn win(self: *ConnectedRequestWatch, winner: Phase) bool {
        std.debug.assert(!is_active(winner));
        std.debug.assert(winner != .completed);
        var current = self.phase.load(.seq_cst);
        while (is_active(current)) {
            if (self.phase.cmpxchgWeak(
                current,
                winner,
                .seq_cst,
                .seq_cst,
            )) |observed| {
                current = observed;
                continue;
            }
            return true;
        }
        return false;
    }

    fn win_response_head_timeout(self: *ConnectedRequestWatch) bool {
        return self.phase.cmpxchgStrong(
            .awaiting_head,
            .timed_out,
            .seq_cst,
            .seq_cst,
        ) == null;
    }

    fn markStreamProgress(self: *ConnectedRequestWatch) void {
        // Both writer and reader use the monotonic awake clock; mixing in the
        // wall clock would make the elapsed subtraction permanently negative.
        const zio = io_mod.getIo();
        const now_ns = std.Io.Clock.Timestamp.now(zio, .awake).raw.toNanoseconds();
        self.last_progress_ms.store(@intCast(@divFloor(now_ns, std.time.ns_per_ms)), .seq_cst);
        self.last_activity_boot_ms.store(bootMilliTimestamp(zio), .release);
    }

    const max_logged_stream_progress: usize = 64;

    fn progress(self: *ConnectedRequestWatch) sse.Progress {
        return .{ .context = self, .mark_fn = markProgress };
    }

    fn markProgress(context: *anyopaque) void {
        const state: *ConnectedRequestWatch = @ptrCast(@alignCast(context));
        state.markStreamProgress();
        state.progress_marks +|= 1;
        if (state.progress_marks <= max_logged_stream_progress) {
            debug_trace.logf("sse", "event=stream_progress count={d}", .{state.progress_marks});
        }
    }

    /// Positive-evidence stall: the head arrived, then the stream went silent
    /// past the stall threshold. Wins `.stalled` so the caller can distinguish
    /// it from a pre-head timeout (which stays patient).
    fn stream_stall_expired(
        self: *const ConnectedRequestWatch,
        now: std.Io.Clock.Timestamp,
    ) bool {
        if (self.phase.load(.seq_cst) != .streaming) return false;
        const last = self.last_progress_ms.load(.seq_cst);
        if (last == 0) return false;
        const since: u64 = @intCast(@max(last, 0));
        const deadlines: request_deadlines.Deadlines = .{
            .bounds = .{ .stall_ms = boundMs(self.timing.stall_timeout_ms) },
            .wait = .streaming,
            .wait_started_ms = since,
            .last_bytes_ms = since,
        };
        return deadlines.expired(awakeMs(now)) != null;
    }

    /// A timing value as a bound: the largest value means no bound.
    fn boundMs(timeout_ms: i64) u64 {
        if (timeout_ms == std.math.maxInt(i64)) return request_deadlines.never;
        return @intCast(@max(timeout_ms, 0));
    }

    fn awakeMs(now: std.Io.Clock.Timestamp) u64 {
        return @intCast(@max(@divFloor(now.raw.toNanoseconds(), std.time.ns_per_ms), 0));
    }

    fn win_stall_timeout(self: *ConnectedRequestWatch) bool {
        return self.phase.cmpxchgStrong(
            .streaming,
            .stalled,
            .seq_cst,
            .seq_cst,
        ) == null;
    }

    fn response_head_expired(
        self: *ConnectedRequestWatch,
        now: std.Io.Clock.Timestamp,
    ) bool {
        if (self.timing.patient) {
            // Patient head-wait never aborts. The wait ends only with data,
            // a dead socket, or cancel.
            if (self.phase.load(.seq_cst) != .awaiting_head) return false;
            if (std.Io.Clock.Timestamp.compare(now, .lt, self.response_head_deadline)) return false;
            return false;
        }
        if (self.phase.load(.seq_cst) != .awaiting_head) return false;
        // The wait began `timeout_ms` before its deadline.
        const bound_ms = boundMs(self.timing.timeout_ms);
        const armed_ms = awakeMs(self.response_head_deadline) -| bound_ms;
        const deadlines: request_deadlines.Deadlines = .{
            .bounds = .{ .first_response_ms = bound_ms },
            .wait = .awaiting_head,
            .wait_started_ms = armed_ms,
            .last_bytes_ms = armed_ms,
        };
        return deadlines.expired(awakeMs(now)) != null;
    }

    fn is_active(phase: Phase) bool {
        return switch (phase) {
            .sending, .awaiting_head, .streaming => true,
            .completed, .timed_out, .cancelled, .stalled, .address_gone => false,
        };
    }

    fn phase_error(phase: Phase) ?anyerror {
        return switch (phase) {
            .timed_out => error.Timeout,
            .cancelled => error.Cancelled,
            .stalled => error.StreamStalled,
            .address_gone => error.LocalAddressGone,
            .sending, .awaiting_head, .streaming, .completed => null,
        };
    }
};

const RequestOpenOperation = struct {
    client: *std.http.Client,
    /// Set when `client` is the pool's shared client.
    pool: ?*http_pool.HttpPool,
    method: std.http.Method,
    uri: std.Uri,
    options: std.http.Client.RequestOptions,
    request_open_override: ?RequestOpenOverride,
    force_fresh: bool = false,
    /// Set by `run` when the request reuses an idle pooled connection.
    reused: bool = false,
    /// Static `EAI_*` name captured on the lookup thread when `open` fails with DNS error.
    dns_error: ?[]const u8 = null,

    /// Opens the request, timed as an `open` step for `/trace`.
    fn run(self: *@This()) anyerror!std.http.Client.Request {
        const zio = io_mod.getIo();
        var host_buffer: [std.Io.net.HostName.max_len]u8 = undefined;
        const host = if (std.Io.net.HostName.fromUri(self.uri, &host_buffer)) |name| name.bytes else |_| "";
        const open_started_boot_ms = bootMilliTimestamp(zio);
        const step = net_steps.begin(zio, .open, host);
        const result = self.open();
        if (result) |_| {
            net_steps.finish(zio, step, null);
        } else |err| {
            if (isDnsLookupError(err) and host.len > 0) {
                self.dns_error = os_errors.lastDnsErrorNameForHost(zio, host, open_started_boot_ms);
            }
            net_steps.finish(zio, step, err);
        }
        return result;
    }

    fn open(self: *@This()) anyerror!std.http.Client.Request {
        if (self.request_open_override) |request_open| {
            return request_open.run(
                request_open.ctx,
                self.client,
                self.method,
                self.uri,
                self.options,
            );
        }
        if (self.pool) |pool| {
            const opened = if (self.force_fresh)
                try pool.openRequestFresh(self.method, self.uri, self.options)
            else
                try pool.openRequest(self.method, self.uri, self.options);
            self.reused = opened.reused;
            return opened.request;
        }
        try tls_roots.prepareClient(self.client, self.uri);
        return net_proxy.open(self.client, self.method, self.uri, self.options);
    }
};

/// A request's connection open, on a thread of its own so the request can
/// walk away from a DNS lookup or connect that hangs (`src/core/shared/open_job.zig`).
///
/// A pooled open runs on the pool's client, which the pool keeps until its
/// jobs are gone (`HttpPool.deinit`). Any other open runs on a client the job
/// makes for it, because the caller's own client and allocator end with its
/// attempt, which can come while the job still waits for a lookup. Whichever
/// side owns the result frees that client: the request once it is done with
/// the connection, or the job when the request walked away.
///
/// The job owns a copy of the URI, which `client.request` reads while it
/// connects. Headers are only stored in the request, so the job opens
/// without them and the request puts its own back when it takes the result.
const OpenJob = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    /// The pool whose client the open runs on, or null for the job's own
    /// client, which is `operation.client`.
    pool: ?*http_pool.HttpPool,
    operation: RequestOpenOperation,
    handoff: open_job.Handoff = .{},
    /// Set by `run` before its publish, to wake `waitForOpen`.
    finished: std.Io.Event = .unset,
    result: anyerror!std.http.Client.Request = error.ConnectionSetupTimedOut,

    fn start(
        pool: ?*http_pool.HttpPool,
        method: std.http.Method,
        uri: std.Uri,
        options: std.http.Client.RequestOptions,
        request_open_override: ?RequestOpenOverride,
        force_fresh: bool,
    ) !*OpenJob {
        // OpenJob clears headers before net_proxy.open and reattaches them on take,
        // so validate here before allocating or spawning the connect thread.
        if (!net_proxy.headersAreSendable(options)) return error.InvalidHttpHeader;
        try reserveOpenJobSlot();
        errdefer releaseOpenJobSlot();
        const bypass_pool = request_open_override == null and
            std.ascii.eqlIgnoreCase(uri.scheme, "https") and
            if (pool) |shared| shared.tlsClockStale(io_mod.milliTimestamp()) else false;
        const effective_pool = if (bypass_pool) null else pool;
        if (bypass_pool) {
            debug_trace.logf("gateway", "event=pool_bypass_stale_tls_clock", .{});
        }
        const gpa = if (effective_pool) |shared| shared.client.allocator else own_client_gpa;
        const job = try gpa.create(OpenJob);
        job.* = .{ .gpa = gpa, .arena = .init(gpa), .pool = effective_pool, .operation = undefined };
        errdefer job.destroy();
        const client = if (effective_pool) |shared| &shared.client else try createOwnClient();
        errdefer if (effective_pool == null) destroyOwnClient(client);
        var job_options = options;
        if (bypass_pool) job_options.keep_alive = false;
        job_options.headers = .{};
        job_options.extra_headers = &.{};
        job_options.privileged_headers = &.{};
        job.operation = .{
            .client = client,
            .pool = effective_pool,
            .method = method,
            .uri = try dupeUri(job.arena.allocator(), uri),
            .options = job_options,
            .request_open_override = request_open_override,
            .force_fresh = force_fresh,
        };
        beginOpenJob(effective_pool);
        errdefer endOpenJob(effective_pool);
        // A detached thread, not an Io task: std.Io cannot cancel a lookup
        // stuck in getaddrinfo, so the job has to be able to outlive the
        // request that started it. It is not unowned: a counter tracks it
        // from here to its last touch in `run`, the pool's or
        // `own_client_open_jobs`, and `HttpPool.deinit` waits for the pool's
        // before freeing the client.
        const thread = try std.Thread.spawn(.{}, run, .{job});
        thread.detach();
        return job;
    }

    fn run(self: *OpenJob) void {
        const pool = self.pool;
        self.result = self.openUnlessAbandoned();
        // Set before publish: after `.hand_over` the request may already have freed the job.
        self.finished.set(io_mod.getIo());
        switch (self.handoff.publish()) {
            // The request may free the job from here on.
            .hand_over => {},
            .close_late => {
                if (self.result) |request| {
                    // Nothing was sent on it; stamp idle time when returning to
                    // the pool, or wipe and close on an own client below.
                    var late = request;
                    http_pool.endPooledRequest(pool, &late);
                    debug_trace.logf("gateway", "open_job late connection {s}", .{if (pool == null) "closed" else "released"});
                } else |err| {
                    debug_trace.logf("gateway", "open_job late open failed err={t}", .{err});
                }
                if (pool == null) destroyOwnClient(self.operation.client);
                self.destroy();
            },
        }
        releaseOpenJobSlot();
        endOpenJob(pool);
    }

    /// Runs the open as an Io task, so the job can cancel it once the
    /// request walked away. That ends a connect or TLS setup at once, which
    /// closes the half-open connection; a lookup cannot be cancelled and
    /// runs to its end first. With no Io task to spare, the job opens on its
    /// own thread, where only std ends a stalled connect.
    fn openUnlessAbandoned(self: *OpenJob) anyerror!std.http.Client.Request {
        const Event = union(enum) {
            request: anyerror!std.http.Client.Request,
            watch: std.Io.Cancelable!select_watch.Outcome,
        };
        const Cancel = struct {
            /// Cancels the open and returns what it ended with: a request
            /// that finished first, or its error.
            fn open(select: *std.Io.Select(Event), watch: *RequestGoneWatch) anyerror!std.http.Client.Request {
                watch.stop(select.io);
                var result: anyerror!std.http.Client.Request = error.Canceled;
                while (select.cancel()) |item| switch (item) {
                    .request => |late| result = late,
                    .watch => {},
                };
                return result;
            }
        };
        var watch: RequestGoneWatch = .{};
        var buffer: [2]Event = undefined;
        var select: std.Io.Select(Event) = .init(io_mod.getIo(), &buffer);
        select.concurrent(.watch, RequestGoneWatch.run, .{ &watch, select.io, RequestGone{ .handoff = &self.handoff } }) catch
            return self.operation.run();
        select.concurrent(.request, RequestOpenOperation.run, .{&self.operation}) catch {
            watch.finish(&select);
            return self.operation.run();
        };
        const event = select.await() catch return Cancel.open(&select, &watch);
        switch (event) {
            .request => |result| {
                watch.finish(&select);
                return result;
            },
            .watch => {
                debug_trace.logf("gateway", "open_job stopping its open after the request walked away", .{});
                return Cancel.open(&select, &watch);
            },
        }
    }

    /// Waits for the open, or walks away from it on Esc, at `deadline`, or
    /// when the task the request runs in is cancelled. Returns the request
    /// with the caller's URI and headers.
    fn waitForOpen(
        self: *OpenJob,
        uri: std.Uri,
        options: std.http.Client.RequestOptions,
        deadline: std.Io.Clock.Timestamp,
        cancel_flag: *std.atomic.Value(bool),
        reused: *bool,
    ) anyerror!OpenedRequest {
        const zio = io_mod.getIo();
        var task_cancelled = false;
        while (true) {
            const now = std.Io.Clock.Timestamp.now(zio, deadline.clock);
            const stop_reason: ?anyerror = if (task_cancelled)
                error.Canceled
            else if (cancel_flag.load(.seq_cst))
                error.Cancelled
            else if (!std.Io.Clock.Timestamp.compare(now, .lt, deadline))
                error.ConnectionSetupTimedOut
            else
                null;
            const stopped = stop_reason orelse switch (self.handoff.poll()) {
                .wait => {
                    if (builtin.is_test and !self.finished.isSet()) _ = test_open_waits_while_running.fetchAdd(1, .monotonic);
                    // Once `run` set the event, this wait returns at once until
                    // publish lands: a short spin.
                    self.finished.waitTimeout(zio, .{ .duration = .{ .raw = .fromMilliseconds(openPollMs()), .clock = .awake } }) catch |err| switch (err) {
                        error.Timeout => {},
                        error.Canceled => task_cancelled = true,
                    };
                    continue;
                },
                .take => return self.take(uri, options, reused),
            };
            switch (self.handoff.stop()) {
                .walk_away => debug_trace.logf("gateway", "open_job walked away err={t}", .{stopped}),
                .close_handed => {
                    // The open finished as the request stopped, so it closes
                    // the connection itself.
                    if (self.take(uri, options, reused)) |handed| {
                        var closing = handed;
                        closing.deinit();
                        debug_trace.logf("gateway", "open_job closed a handed connection err={t}", .{stopped});
                    } else |err| {
                        debug_trace.logf("gateway", "open_job handed open failed err={t} stopped={t}", .{ err, stopped });
                    }
                },
            }
            return stopped;
        }
    }

    /// Takes the handed-over result and frees the job. An own client goes
    /// with the request, or is freed with a failed open.
    fn take(
        self: *OpenJob,
        uri: std.Uri,
        options: std.http.Client.RequestOptions,
        reused: *bool,
    ) anyerror!OpenedRequest {
        const own_client: ?*std.http.Client = if (self.pool == null) self.operation.client else null;
        const shared_pool = self.pool;
        defer self.destroy();
        var request = self.result catch |err| {
            if (own_client) |client| destroyOwnClient(client);
            return err;
        };
        request.uri = uri;
        request.headers = options.headers;
        request.extra_headers = options.extra_headers;
        request.privileged_headers = options.privileged_headers;
        reused.* = self.operation.reused;
        return .{ .request = request, .own_client = own_client, .shared_pool = shared_pool };
    }

    fn destroy(self: *OpenJob) void {
        const gpa = self.gpa;
        self.arena.deinit();
        gpa.destroy(self);
    }

    fn beginOpenJob(pool: ?*http_pool.HttpPool) void {
        if (pool) |shared| return shared.beginOpenJob();
        if (builtin.is_test) _ = own_client_open_jobs.fetchAdd(1, .acq_rel);
    }

    /// A job's last touch of anything it shares.
    fn endOpenJob(pool: ?*http_pool.HttpPool) void {
        if (pool) |shared| return shared.endOpenJob();
        if (builtin.is_test) _ = own_client_open_jobs.fetchSub(1, .acq_rel);
    }
};

/// How often a request checks cancel and its deadline while it waits for its
/// open job. A finished open wakes the wait at once.
const open_poll_ms = 2;

fn openPollMs() i64 {
    if (builtin.is_test) {
        if (test_open_poll_ms) |ms| return ms;
    }
    return open_poll_ms;
}

/// Fires once the request walked away from its open job.
const RequestGone = struct {
    handoff: *const open_job.Handoff,

    pub fn cancelled(condition: RequestGone) bool {
        return condition.handoff.abandoned();
    }

    pub fn expired(_: RequestGone, _: std.Io) bool {
        return false;
    }
};

const RequestGoneWatch = select_watch.Watch(RequestGone);

/// Where an open job on a client of its own allocates the job and that
/// client. Not the caller's allocator: that is the attempt's arena
/// (`gateway_step.zig`), freed when the attempt returns, which can come
/// while the job still waits for a lookup. Tests use the testing allocator,
/// so its leak check covers every job.
/// Every block of an own client, and of the job that opens it, is wiped before
/// it goes back to the child, because a request head holds its secrets.
var own_client_wiping: secret.Wiping = .init(if (builtin.is_test) std.testing.allocator else std.heap.c_allocator);
const own_client_gpa = own_client_wiping.allocator();

/// Tests only: swaps the child that own clients free through, and returns the
/// one it had, so a test restores it with `defer`. Callers must drain
/// `waitForOwnClientOpenJobs` before swapping so no detached open job frees
/// through a changed or stack-local child allocator.
pub fn swapOwnClientChildForTest(child: std.mem.Allocator) std.mem.Allocator {
    std.debug.assert(own_client_open_jobs.load(.acquire) == 0);
    const previous = own_client_wiping.child;
    own_client_wiping.child = child;
    return previous;
}

/// Open jobs on clients of their own that are still running. A request may
/// have walked away from one that waits for a lookup.
var own_client_open_jobs: if (builtin.is_test) std.atomic.Value(u32) else void = if (builtin.is_test) .init(0) else {};

const max_concurrent_open_jobs: u32 = 32;
var test_max_concurrent_open_jobs: ?u32 = null;
var active_open_jobs: std.atomic.Value(u32) = .init(0);

fn maxConcurrentOpenJobs() u32 {
    if (builtin.is_test) {
        if (test_max_concurrent_open_jobs) |limit| return limit;
    }
    return max_concurrent_open_jobs;
}

fn reserveOpenJobSlot() error{OpenJobLimitReached}!void {
    const limit = maxConcurrentOpenJobs();
    var current = active_open_jobs.load(.acquire);
    while (true) {
        if (current >= limit) {
            debug_trace.logf("gateway", "open_job rejected reason=cap_reached active={d} limit={d}", .{ current, limit });
            return error.OpenJobLimitReached;
        }
        if (active_open_jobs.cmpxchgWeak(current, current + 1, .acq_rel, .acquire)) |observed| {
            current = observed;
            continue;
        }
        return;
    }
}

fn releaseOpenJobSlot() void {
    const previous = active_open_jobs.fetchSub(1, .acq_rel);
    std.debug.assert(previous > 0);
}

fn createOwnClient() !*std.http.Client {
    const client = try own_client_gpa.create(std.http.Client);
    client.* = net_proxy.newClient(own_client_gpa);
    return client;
}

fn destroyOwnClient(client: *std.http.Client) void {
    client.deinit();
    own_client_gpa.destroy(client);
}

/// A request an open job handed over, with the client it runs on when that
/// client is the job's own. `deinit` ends the request, wiping spent buffers and
/// stamping monotonic idle time before release (`http_pool.endPooledRequest`),
/// then frees the client.
pub const OpenedRequest = struct {
    request: std.http.Client.Request,
    own_client: ?*std.http.Client = null,
    shared_pool: ?*http_pool.HttpPool = null,

    pub fn deinit(self: *OpenedRequest) void {
        http_pool.endPooledRequest(self.shared_pool, &self.request);
        if (self.own_client) |client| destroyOwnClient(client);
        self.* = undefined;
    }
};

fn dupeUri(arena: std.mem.Allocator, uri: std.Uri) !std.Uri {
    const Dupe = struct {
        fn component(alloc: std.mem.Allocator, value: std.Uri.Component) !std.Uri.Component {
            return switch (value) {
                .raw => |text| .{ .raw = try alloc.dupe(u8, text) },
                .percent_encoded => |text| .{ .percent_encoded = try alloc.dupe(u8, text) },
            };
        }
    };
    var copy = uri;
    copy.scheme = try arena.dupe(u8, uri.scheme);
    copy.path = try Dupe.component(arena, uri.path);
    inline for (.{ "user", "password", "host", "query", "fragment" }) |field| {
        if (@field(uri, field)) |value| @field(copy, field) = try Dupe.component(arena, value);
    }
    return copy;
}

/// When each open of a race starts, in milliseconds from the start of the
/// first. A healthy open takes well under a second, so one still running
/// after these waits has most likely lost a packet or sits in a stalled
/// handshake, and a fresh open often connects at once. Only the setup
/// races: nothing is sent until one open wins, so no request goes out twice.
/// The setup deadline still bounds the whole race.
const open_race_start_ms = [_]i64{ 0, 2_000, 6_000 };

/// When the open after `launched` opens starts, in milliseconds from the
/// first open's start, or null when the race has all its opens.
fn openRaceNextStartMs(launched: usize) ?i64 {
    const starts: []const i64 = if (builtin.is_test) test_open_race_start_ms orelse &open_race_start_ms else &open_race_start_ms;
    return if (launched < starts.len) starts[launched] else null;
}

/// Tests only: replaces `open_race_start_ms`, so a race test need not wait
/// seconds for its next open. At most `open_race_start_ms.len` entries.
var test_open_race_start_ms: ?[]const i64 = null;

test "an open race starts each later open after a longer wait, and stops at its limit" {
    try std.testing.expectEqual(@as(?i64, 0), openRaceNextStartMs(0));
    var previous: i64 = 0;
    for (1..open_race_start_ms.len) |launched| {
        const start_ms = openRaceNextStartMs(launched).?;
        try std.testing.expect(start_ms > previous);
        previous = start_ms;
    }
    try std.testing.expectEqual(@as(?i64, null), openRaceNextStartMs(open_race_start_ms.len));
}

/// The opens one request races (`open_race_start_ms`). The first that opens
/// wins. The race stops the others, and each one closes, or gives back to
/// the pool, what it opened when it finishes (`OpenJob.run`).
const OpenRace = struct {
    jobs: [open_race_start_ms.len]?*OpenJob = @splat(null),
    launched: usize = 0,
    /// The error of the newest open that failed.
    last_error: ?anyerror = null,
    /// Static `EAI_*` name captured on the thread of `last_error`, if any.
    last_dns_error: ?[]const u8 = null,

    fn launch(
        self: *OpenRace,
        pool: ?*http_pool.HttpPool,
        uri: std.Uri,
        options: std.http.Client.RequestOptions,
        request_open_override: ?RequestOpenOverride,
        force_fresh: bool,
    ) !void {
        const attempt = self.launched;
        // Counted before the start, so a start that fails is not tried again
        // in every poll.
        self.launched += 1;
        self.jobs[attempt] = try OpenJob.start(pool, .POST, uri, options, request_open_override, force_fresh);
        if (attempt > 0) debug_trace.logf("gateway", "open_race attempt={d} started", .{attempt + 1});
    }

    fn liveCount(self: *const OpenRace) usize {
        var count: usize = 0;
        for (self.jobs) |slot| {
            if (slot != null) count += 1;
        }
        return count;
    }

    /// The first open that finished with a connection, or null while every
    /// open still runs. An open that failed leaves the race, and its error
    /// becomes `last_error`.
    fn takeOpened(self: *OpenRace, uri: std.Uri, options: std.http.Client.RequestOptions, reused: *bool) ?OpenedRequest {
        for (&self.jobs, 0..) |*slot, index| {
            const job = slot.* orelse continue;
            switch (job.handoff.poll()) {
                .wait => {},
                .take => {
                    slot.* = null;
                    const job_dns_error = job.operation.dns_error;
                    if (job.take(uri, options, reused)) |opened| {
                        if (self.launched > 1) debug_trace.logf("gateway", "open_race attempt={d} won of {d}", .{ index + 1, self.launched });
                        return opened;
                    } else |err| {
                        if (self.launched > 1) debug_trace.logf("gateway", "open_race attempt={d} failed err={t}", .{ index + 1, err });
                        self.last_error = err;
                        self.last_dns_error = job_dns_error;
                    }
                },
            }
        }
        return null;
    }

    /// Stops every open still in the race. An open that finished as it was
    /// stopped hands its connection over, and the race closes it here.
    fn stopAll(self: *OpenRace, uri: std.Uri, options: std.http.Client.RequestOptions, reason: []const u8) void {
        for (&self.jobs, 0..) |*slot, index| {
            const job = slot.* orelse continue;
            slot.* = null;
            switch (job.handoff.stop()) {
                .walk_away => debug_trace.logf("gateway", "open_job walked away attempt={d} reason={s}", .{ index + 1, reason }),
                .close_handed => {
                    var unused_reused = false;
                    if (job.take(uri, options, &unused_reused)) |handed| {
                        var closing = handed;
                        closing.deinit();
                        debug_trace.logf("gateway", "open_job closed a handed connection attempt={d} reason={s}", .{ index + 1, reason });
                    } else |err| {
                        debug_trace.logf("gateway", "open_job handed open failed attempt={d} err={t} reason={s}", .{ index + 1, err, reason });
                    }
                },
            }
        }
    }

    /// Waits one poll slice for an open to finish, on the newest open's
    /// event; an older open that finishes is seen at the next poll. Returns
    /// true when the task the request runs in was cancelled.
    fn waitSlice(self: *OpenRace) bool {
        var newest: ?*OpenJob = null;
        for (self.jobs) |slot| {
            if (slot) |job| newest = job;
        }
        const job = newest orelse return false;
        if (builtin.is_test and !job.finished.isSet()) _ = test_open_waits_while_running.fetchAdd(1, .monotonic);
        // Once `run` set the event, this wait returns at once until publish
        // lands: a short spin.
        job.finished.waitTimeout(io_mod.getIo(), .{ .duration = .{ .raw = .fromMilliseconds(openPollMs()), .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => return true,
        };
        return false;
    }
};

/// Races opens of one request's connection (`OpenRace`) and returns the
/// first that opens, with the caller's URI and headers. Esc, a cancelled
/// task, and `deadline` stop every open at once. When every open fails, the
/// newest open's error is returned, as a single open would.
fn raceOpens(
    pool: ?*http_pool.HttpPool,
    uri: std.Uri,
    options: std.http.Client.RequestOptions,
    request_open_override: ?RequestOpenOverride,
    force_fresh: bool,
    started: std.Io.Clock.Timestamp,
    deadline: std.Io.Clock.Timestamp,
    cancel_flag: *std.atomic.Value(bool),
    reused: *bool,
    dns_error: *?[]const u8,
) anyerror!OpenedRequest {
    const zio = io_mod.getIo();
    var race: OpenRace = .{};
    try race.launch(pool, uri, options, request_open_override, force_fresh);
    var task_cancelled = false;
    while (true) {
        const now = std.Io.Clock.Timestamp.now(zio, deadline.clock);
        const stop_reason: ?anyerror = if (task_cancelled)
            error.Canceled
        else if (cancel_flag.load(.seq_cst))
            error.Cancelled
        else if (!std.Io.Clock.Timestamp.compare(now, .lt, deadline))
            error.ConnectionSetupTimedOut
        else
            null;
        if (stop_reason) |err| {
            race.stopAll(uri, options, @errorName(err));
            return err;
        }
        if (race.takeOpened(uri, options, reused)) |opened| {
            race.stopAll(uri, options, "lost the race");
            return opened;
        }
        if (race.liveCount() == 0) {
            dns_error.* = race.last_dns_error;
            return race.last_error orelse error.ConnectionSetupTimedOut;
        }
        // Proxy 407 requires different credentials; do not keep launching later
        // race attempts while an earlier attempt is still stalled.
        if (race.last_error) |err| if (err == error.ProxyAuthenticationRequired or err == error.TlsCertificateKeyUsageNotAllowed) {
            race.stopAll(uri, options, @errorName(err));
            return err;
        };
        if (openRaceNextStartMs(race.launched)) |start_ms| {
            const elapsed_now = if (started.clock == deadline.clock)
                now
            else
                std.Io.Clock.Timestamp.now(zio, started.clock);
            if (started.raw.durationTo(elapsed_now.raw).toMilliseconds() >= start_ms) {
                race.launch(pool, uri, options, request_open_override, force_fresh) catch |err| {
                    debug_trace.logf("gateway", "open_race attempt={d} not started err={t}", .{ race.launched, err });
                };
                continue;
            }
        }
        task_cancelled = race.waitSlice();
    }
}

/// Opens a request's connection on racing jobs (`raceOpens`): on the pool's
/// client when `pool` is set, and otherwise on clients of the jobs' own.
/// Esc and the setup deadline return at once, however long a lookup takes.
fn openGatewayRequestBoundedWithFresh(
    pool: ?*http_pool.HttpPool,
    uri: std.Uri,
    options: std.http.Client.RequestOptions,
    request_open_override: ?RequestOpenOverride,
    epoch: *ConnectionSetupEpoch,
    cancel_flag: *std.atomic.Value(bool),
    /// Set when the returned request reuses an idle pooled connection.
    reused: *bool,
    force_fresh: bool,
) anyerror!OpenedRequest {
    reused.* = false;
    epoch.last_dns_error = null;
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;

    const now = std.Io.Clock.Timestamp.now(io_mod.getIo(), epoch.deadline.clock);
    if (!std.Io.Clock.Timestamp.compare(now, .lt, epoch.deadline)) {
        return error.ConnectionSetupTimedOut;
    }

    if (comptime !builtin.single_threaded) {
        var opened = try raceOpens(pool, uri, options, request_open_override, force_fresh, now, epoch.deadline, cancel_flag, reused, &epoch.last_dns_error);
        if (cancel_flag.load(.seq_cst)) {
            opened.deinit();
            return error.Cancelled;
        }
        const result_now = std.Io.Clock.Timestamp.now(io_mod.getIo(), epoch.deadline.clock);
        if (!std.Io.Clock.Timestamp.compare(result_now, .lt, epoch.deadline)) {
            opened.deinit();
            return error.ConnectionSetupTimedOut;
        }
        return opened;
    }
    // std.Io.Threaded runs no task without threads, so these builds never
    // had a native open.
    return error.ConcurrencyUnavailable;
}

fn sleepGatewaySetupRetry(
    delay_ns: u64,
    epoch: *ConnectionSetupEpoch,
    cancel_flag: *std.atomic.Value(bool),
) anyerror!void {
    const retry_deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = epoch.deadline.clock,
        .raw = .fromNanoseconds(@intCast(delay_ns)),
    });

    while (true) {
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;

        const now = std.Io.Clock.Timestamp.now(io_mod.getIo(), epoch.deadline.clock);
        if (!std.Io.Clock.Timestamp.compare(now, .lt, epoch.deadline)) {
            return error.ConnectionSetupTimedOut;
        }
        if (!std.Io.Clock.Timestamp.compare(now, .lt, retry_deadline)) return;

        var sleep_ns: i96 = 10 * std.time.ns_per_ms;
        sleep_ns = @min(sleep_ns, now.raw.durationTo(retry_deadline.raw).toNanoseconds());
        sleep_ns = @min(sleep_ns, now.raw.durationTo(epoch.deadline.raw).toNanoseconds());
        if (sleep_ns <= 0) continue;
        try io_mod.getIo().sleep(.fromNanoseconds(sleep_ns), .awake);
    }
}

fn testAwakeTimestamp(milliseconds: i64) std.Io.Clock.Timestamp {
    return .{
        .clock = .awake,
        .raw = .fromNanoseconds(@as(i96, milliseconds) * std.time.ns_per_ms),
    };
}

fn expectConnectionSetupActionTag(
    expected: std.meta.Tag(ConnectionSetupAction),
    action: ConnectionSetupAction,
) !void {
    try std.testing.expectEqual(expected, std.meta.activeTag(action));
}

test "connection setup policy makes cancellation absorbing" {
    const outcomes = [_]ConnectionSetupOutcome{
        .request_succeeded,
        .{ .request_failed = error.TlsInitializationFailed },
    };
    for (outcomes) |outcome| {
        errdefer std.debug.print("failed case: {t}\n", .{outcome});
        const decision = decideConnectionSetup(.{
            .attempt = 1,
            .attempt_limit = 3,
            .now = testAwakeTimestamp(10),
            .deadline = testAwakeTimestamp(30_000),
            .cancelled = true,
            .delivery = .definitely_unsent,
            .outcome = outcome,
        });
        try expectConnectionSetupActionTag(.cancelled, decision.action);
    }
}

test "connection setup policy bounds retry by deadline attempts and delivery" {
    const retry = decideConnectionSetup(.{
        .attempt = 1,
        .attempt_limit = 3,
        .now = testAwakeTimestamp(10),
        .deadline = testAwakeTimestamp(30_000),
        .cancelled = false,
        .delivery = .definitely_unsent,
        .outcome = .{ .request_failed = error.TlsInitializationFailed },
    });
    try expectConnectionSetupActionTag(.retry, retry.action);

    const exhausted = decideConnectionSetup(.{
        .attempt = 3,
        .attempt_limit = 3,
        .now = testAwakeTimestamp(10),
        .deadline = testAwakeTimestamp(30_000),
        .cancelled = false,
        .delivery = .definitely_unsent,
        .outcome = .{ .request_failed = error.TlsInitializationFailed },
    });
    try expectConnectionSetupActionTag(.fail, exhausted.action);

    const possibly_sent = decideConnectionSetup(.{
        .attempt = 1,
        .attempt_limit = 3,
        .now = testAwakeTimestamp(10),
        .deadline = testAwakeTimestamp(30_000),
        .cancelled = false,
        .delivery = .possibly_sent,
        .outcome = .{ .request_failed = error.TlsInitializationFailed },
    });
    try expectConnectionSetupActionTag(.fail, possibly_sent.action);

    const timed_out = decideConnectionSetup(.{
        .attempt = 1,
        .attempt_limit = 3,
        .now = testAwakeTimestamp(30_000),
        .deadline = testAwakeTimestamp(30_000),
        .cancelled = false,
        .delivery = .definitely_unsent,
        .outcome = .{ .request_failed = error.TlsInitializationFailed },
    });
    try expectConnectionSetupActionTag(.fail, timed_out.action);
    switch (timed_out.action) {
        .fail => |err| try std.testing.expectEqual(error.ConnectionSetupTimedOut, err),
        else => return error.TestExpectedConnectionTimeout,
    }
}

pub const StreamRequest = struct {
    api_key: ?[]const u8,
    model: []const u8,
    retry_count: usize,
    chat_url: []const u8,
    payload: []const u8,
    team: ?[]const u8 = null,
    /// Borrowed until `streamGatewayCompletion` returns.
    session_id: ?[]const u8 = null,
    agent_trace: ?agent_stream_provider.AgentTrace = null,
    trace_ctx: debug_trace.TraceContext = .{},
    content_capture_limit: ?usize = null,
    delivery: ?*DeliveryCertainty = null,
    admission: ?agent_stream_provider.Admission = null,
    on_reasoning_chunk: ?StreamCallback = null,
    on_reasoning_start: ?ReasoningStartCallback = null,
    /// Optional separate callback for standalone `tool-call` notices that had
    /// no prior `tool-input-start`. Falls back to `on_tool_start` when null.
    on_early_tool_start: ?ToolStartCallback = null,
    /// Optional atomic replacement for `on_tool_start`/`on_early_tool_start`
    /// carrying `early_request` and wire `providerExecuted` provenance.
    on_stream_tool_start: ?StreamToolStartCallback = null,
    on_tool_input_chunk: ?StreamCallback = null,
    on_tool_input_progress: ?ToolInputProgressCallback = null,
    on_provider_tool_result: ?ProviderToolResultCallback = null,
    on_provider_tool_start: ?StreamCallback = null,
    relaxed_repetition_limit: bool = false,
    provider_attempt_owner: ProviderAttemptOwner = .transport,
    /// The conversation the reply answers, borrowed until the stream returns:
    /// the reply's calls may not take its call ids.
    conversation: tool_call_ids.Conversation = .{},
    /// Long-lived pooled HTTP client owned by the provider runtime. When set,
    /// requests reuse pooled keep-alive connections instead of dialing per
    /// attempt. Borrowed; must outlive every in-flight stream.
    shared_pool: ?*http_pool.HttpPool = null,
    /// Max time to drain an already-finished pooled SSE body before closing the
    /// socket instead of returning it to the pool.
    pool_drain_budget_ms: i64 = default_pool_drain_budget_ms,
    /// Where a stop that comes after the reply's finish leaves the request's
    /// confirmed price, which the stop's `error.Cancelled` would otherwise
    /// drop with the reply (`tests/tla/gateway_charge/GatewayCharge.tla`
    /// StopKeepsConfirmed).
    stopped_receipt: ?*?session_usage.Receipt = null,
    stage: ?agent_stream_provider.StageSink = null,
    attempt_evidence: ?*agent_stream_provider.AttemptEvidence = null,
};

/// A stop that comes after the reply's finish drops the reply, but a price
/// the reply confirmed stays in `kept` for fx to record. A request with no
/// confirmed price keeps nothing: a later lookup owns it.
pub fn keepStoppedReceipt(kept: ?*?session_usage.Receipt, completion: *const types.ModelCompletion) void {
    const out = kept orelse return;
    if (completion.price != .reported) return;
    out.* = completion.receipt();
}

pub fn streamGatewayCompletion(
    alloc: std.mem.Allocator,
    request: StreamRequest,
    callback_ctx: *anyopaque,
    on_content_chunk: StreamCallback,
    on_tool_start: ?ToolStartCallback,
    cancel_flag: *std.atomic.Value(bool),
) !StreamResult {
    input_loop_guard.noteBlockingWork(.gateway_stream);
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;
    const expected_provider_tool_name = try expectedProviderToolName(alloc, request.payload);
    return streamGatewayCompletionCore(
        alloc,
        request,
        callback_ctx,
        on_content_chunk,
        on_tool_start,
        cancel_flag,
        expected_provider_tool_name,
        true,
    );
}

pub fn streamGatewayCompletionBounded(
    alloc: std.mem.Allocator,
    request: StreamRequest,
    callback_ctx: *anyopaque,
    on_content_chunk: StreamCallback,
    on_tool_start: ?ToolStartCallback,
    deadline: std.Io.Clock.Timestamp,
    cancel_flag: *std.atomic.Value(bool),
) !StreamResult {
    input_loop_guard.noteBlockingWork(.gateway_stream);
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;
    const expected_provider_tool_name = try expectedProviderToolName(alloc, request.payload);
    var operation = BoundedStreamingGatewayOperation{
        .alloc = alloc,
        .request = request,
        .callback_ctx = callback_ctx,
        .on_content_chunk = on_content_chunk,
        .on_tool_start = on_tool_start,
        .expected_provider_tool_name = expected_provider_tool_name,
        .cancel_flag = cancel_flag,
    };
    return runBoundedStreamOperation(alloc, cancel_flag, deadline, request.stopped_receipt, &operation);
}

const ScannedString = struct {
    slice: []const u8,
    owned: bool,

    fn deinit(self: ScannedString, alloc: std.mem.Allocator) void {
        if (self.owned) alloc.free(self.slice);
    }
};

fn expectedProviderToolName(alloc: std.mem.Allocator, payload: []const u8) !?[]const u8 {
    var scanner = std.json.Scanner.initCompleteInput(alloc, payload);
    defer scanner.deinit();
    switch (try scanner.peekNextTokenType()) {
        .object_begin => _ = try scanner.next(),
        .end_of_document, .object_end, .array_end => return error.UnexpectedEndOfInput,
        else => {
            try scanner.skipValue();
            if (try scanner.next() != .end_of_document) return error.SyntaxError;
            return null;
        },
    }

    while (true) {
        const key_token = try scanner.nextAlloc(alloc, .alloc_if_needed);
        const key: ScannedString = switch (key_token) {
            .object_end => break,
            .string => |s| .{ .slice = s, .owned = false },
            .allocated_string => |s| .{ .slice = s, .owned = true },
            else => return error.UnexpectedToken,
        };
        defer key.deinit(alloc);

        if (!std.mem.eql(u8, key.slice, "tools")) {
            try scanner.skipValue();
            continue;
        }
        if (try scanner.peekNextTokenType() != .array_begin) {
            try scanner.skipValue();
            continue;
        }
        _ = try scanner.next();
        while (true) {
            const elem_type = try scanner.peekNextTokenType();
            if (elem_type == .array_end) {
                _ = try scanner.next();
                break;
            }
            if (elem_type != .object_begin) {
                try scanner.skipValue();
                continue;
            }
            _ = try scanner.next();
            if (try matchProviderToolObject(alloc, &scanner)) |matched| return matched;
        }
    }
    if (try scanner.next() != .end_of_document) return error.SyntaxError;
    return null;
}

fn matchProviderToolObject(alloc: std.mem.Allocator, scanner: *std.json.Scanner) !?[]const u8 {
    var tool_type: ?ScannedString = null;
    defer if (tool_type) |v| v.deinit(alloc);
    var id: ?ScannedString = null;
    defer if (id) |v| v.deinit(alloc);
    var name: ?ScannedString = null;
    defer if (name) |v| v.deinit(alloc);

    while (true) {
        const key_token = try scanner.nextAlloc(alloc, .alloc_if_needed);
        const key: ScannedString = switch (key_token) {
            .object_end => break,
            .string => |s| .{ .slice = s, .owned = false },
            .allocated_string => |s| .{ .slice = s, .owned = true },
            else => return error.UnexpectedToken,
        };
        defer key.deinit(alloc);

        const target: ?*?ScannedString = if (std.mem.eql(u8, key.slice, "type"))
            &tool_type
        else if (std.mem.eql(u8, key.slice, "id"))
            &id
        else if (std.mem.eql(u8, key.slice, "name"))
            &name
        else
            null;

        const slot = target orelse {
            try scanner.skipValue();
            continue;
        };
        if (slot.*) |prev| {
            prev.deinit(alloc);
            slot.* = null;
        }
        if (try scanner.peekNextTokenType() != .string) {
            try scanner.skipValue();
            continue;
        }
        slot.* = switch (try scanner.nextAlloc(alloc, .alloc_if_needed)) {
            .string => |s| .{ .slice = s, .owned = false },
            .allocated_string => |s| .{ .slice = s, .owned = true },
            else => unreachable,
        };
    }

    const t = (tool_type orelse return null).slice;
    const i = (id orelse return null).slice;
    const n = (name orelse return null).slice;
    if (!std.mem.eql(u8, t, "provider")) return null;
    if (std.mem.eql(u8, i, "gateway.exa_search") and std.mem.eql(u8, n, "exa_search")) return "exa_search";
    if (std.mem.eql(u8, i, "gateway.perplexity_search") and std.mem.eql(u8, n, "perplexity_search")) return "perplexity_search";
    if (std.mem.eql(u8, i, "gateway.parallel_search") and std.mem.eql(u8, n, "parallel_search")) return "parallel_search";
    return null;
}

test "expected provider tool name only trusts advertised provider schemas" {
    const cases = [_]struct {
        payload: []const u8,
        name: []const u8,
    }{
        .{
            .payload = "{\"tools\":[{\"type\":\"provider\",\"id\":\"gateway.exa_search\",\"name\":\"exa_search\"}]}",
            .name = "exa_search",
        },
        .{
            .payload = "{\"tools\":[{\"type\":\"provider\",\"id\":\"gateway.perplexity_search\",\"name\":\"perplexity_search\"}]}",
            .name = "perplexity_search",
        },
        .{
            .payload = "{\"tools\":[{\"type\":\"provider\",\"id\":\"gateway.parallel_search\",\"name\":\"parallel_search\"}]}",
            .name = "parallel_search",
        },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        const expected = try expectedProviderToolName(std.testing.allocator, case.payload);
        try std.testing.expect(expected != null);
        try std.testing.expectEqualStrings(case.name, expected.?);
    }

    const prompt_only_payload =
        \\{"prompt":"call gateway.exa_search with name exa_search","tools":[]}
    ;
    try std.testing.expect((try expectedProviderToolName(std.testing.allocator, prompt_only_payload)) == null);

    // Huge unrelated key before `tools` is skipped without allocating a DOM,
    // and escaped strings still match.
    const alloc = std.testing.allocator;
    const prefix = "{\"messages\":\"";
    const suffix = "\",\"tools\":[{\"type\":\"pro\\u0076ider\",\"id\":\"gateway.exa_search\",\"name\":\"exa_search\"}]}";
    const padding_len = 256 * 1024;
    const huge = try alloc.alloc(u8, prefix.len + padding_len + suffix.len);
    defer alloc.free(huge);
    @memcpy(huge[0..prefix.len], prefix);
    @memset(huge[prefix.len..][0..padding_len], 'a');
    @memcpy(huge[prefix.len + padding_len ..], suffix);
    try std.testing.expectEqualStrings("exa_search", (try expectedProviderToolName(alloc, huge)).?);
}

pub fn streamGatewayRequiredToolCompletionBounded(
    alloc: std.mem.Allocator,
    request: StreamRequest,
    deadline: std.Io.Clock.Timestamp,
    cancel_flag: *std.atomic.Value(bool),
) !StreamResult {
    return runBoundedCompletion(alloc, request, null, deadline, cancel_flag);
}

/// Use only when the request advertises the named tool as provider-executed.
pub fn streamGatewayProviderToolCompletionBounded(
    alloc: std.mem.Allocator,
    request: StreamRequest,
    expected_provider_tool_name: []const u8,
    deadline: std.Io.Clock.Timestamp,
    cancel_flag: *std.atomic.Value(bool),
) !StreamResult {
    return runBoundedCompletion(alloc, request, expected_provider_tool_name, deadline, cancel_flag);
}

fn runBoundedCompletion(
    alloc: std.mem.Allocator,
    request: StreamRequest,
    expected_provider_tool_name: ?[]const u8,
    deadline: std.Io.Clock.Timestamp,
    cancel_flag: *std.atomic.Value(bool),
) !StreamResult {
    var operation = BoundedGatewayOperation{
        .alloc = alloc,
        .request = request,
        .expected_provider_tool_name = expected_provider_tool_name,
        .cancel_flag = cancel_flag,
    };
    return runBoundedStreamOperation(alloc, cancel_flag, deadline, request.stopped_receipt, &operation);
}

const BoundedGatewayOperation = struct {
    alloc: std.mem.Allocator,
    request: StreamRequest,
    expected_provider_tool_name: ?[]const u8,
    cancel_flag: *std.atomic.Value(bool),

    fn run(self: *@This()) !StreamResult {
        return streamGatewayCompletionCore(
            self.alloc,
            self.request,
            @ptrCast(&bounded_stream_discard_ctx),
            discardBoundedContent,
            null,
            self.cancel_flag,
            self.expected_provider_tool_name,
            true,
        );
    }
};

const BoundedStreamingGatewayOperation = struct {
    alloc: std.mem.Allocator,
    request: StreamRequest,
    callback_ctx: *anyopaque,
    on_content_chunk: StreamCallback,
    on_tool_start: ?ToolStartCallback,
    expected_provider_tool_name: ?[]const u8,
    cancel_flag: *std.atomic.Value(bool),

    fn run(self: *@This()) !StreamResult {
        return streamGatewayCompletionCore(
            self.alloc,
            self.request,
            self.callback_ctx,
            self.on_content_chunk,
            self.on_tool_start,
            self.cancel_flag,
            self.expected_provider_tool_name,
            true,
        );
    }
};

var bounded_stream_discard_ctx: u8 = 0;

fn discardBoundedContent(_: *anyopaque, _: []const u8) void {}

fn streamGatewayCompletionCore(
    alloc: std.mem.Allocator,
    request: StreamRequest,
    callback_ctx: *anyopaque,
    on_content_chunk: StreamCallback,
    on_tool_start: ?ToolStartCallback,
    cancel_flag: *std.atomic.Value(bool),
    expected_provider_tool_name: ?[]const u8,
    watch_connected_socket: bool,
) !StreamResult {
    return streamGatewayCompletionCoreWithOptions(
        alloc,
        request,
        callback_ctx,
        on_content_chunk,
        on_tool_start,
        cancel_flag,
        expected_provider_tool_name,
        watch_connected_socket,
        .{
            .response_head_timing = .{
                // The agent path waits patiently for long-thinking models: head
                // silence alone never aborts a sent request. Mid-stream stalls
                // still get positive-evidence detection via the stall watchdog.
                .patient = true,
                .stall_timeout_ms = agent_stream_stall_timeout_ms,
            },
        },
    );
}

/// Mid-stream stall patience on the agent streaming path. The gateway sends no
/// heartbeat while a model thinks, so silence is ambiguous for every model,
/// not just known long-thinking classes: any model can go quiet for minutes on
/// a hard prompt. Treat all models with the same one-hour window instead of
/// classifying by name.
const agent_stream_stall_timeout_ms: i64 = 3_600_000;

test "agent stream stall window gives every model one hour of silence" {
    try std.testing.expectEqual(@as(i64, 3_600_000), agent_stream_stall_timeout_ms);
    try std.testing.expectEqual(@as(i64, 3_600_000), ConnectionWatch.bodyStallTimeoutMs(null));
    const deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = .awake,
        .raw = .fromMilliseconds(1_000),
    });
    try std.testing.expectEqual(std.math.maxInt(i64), ConnectionWatch.bodyStallTimeoutMs(deadline));
}

fn streamGatewayCompletionCoreWithOptions(
    alloc: std.mem.Allocator,
    request: StreamRequest,
    callback_ctx: *anyopaque,
    on_content_chunk: StreamCallback,
    on_tool_start: ?ToolStartCallback,
    cancel_flag: *std.atomic.Value(bool),
    expected_provider_tool_name: ?[]const u8,
    watch_connected_socket: bool,
    core_options: StreamCoreOptions,
) !StreamResult {
    const model = request.model;
    const payload = request.payload;
    const retry_count = switch (request.provider_attempt_owner) {
        .agent => 1,
        .transport => request.retry_count,
    };
    const trace_ctx = request.trace_ctx;
    const request_url = try resolveE2eGatewayUrl(e2e_gateway_chat_url_env, request.chat_url);
    const uri = try std.Uri.parse(request_url);
    if (request.attempt_evidence) |ev| {
        ev.request_bytes = @intCast(@min(payload.len, std.math.maxInt(u32)));
        if (uri.host) |host_component| {
            ev.setHost(switch (host_component) {
                .raw => |raw| raw,
                .percent_encoded => |enc| enc,
            });
        }
    }

    var auth_header: ?[]u8 = null;
    defer if (auth_header) |value| secret.zeroAndFree(alloc, value);
    var request_headers: std.http.Client.Request.Headers = .{
        .content_type = .{ .override = "application/json" },
        .accept_encoding = .omit,
        .user_agent = .{ .override = user_agent },
    };
    if (request.api_key) |api_key| {
        auth_header = try secret.allocPrint(alloc, "Bearer {s}", .{api_key});
        request_headers.authorization = .{ .override = auth_header.? };
    }

    var extra_headers_buf: [gateway_extra_headers_max]std.http.Header = undefined;
    const extra_headers = gatewayExtraHeaders(
        &extra_headers_buf,
        model,
        request.team,
        request.session_id,
        request.agent_trace,
    );

    if (request.admission) |admission| try admission.admit();
    var attempt: usize = 0;
    // A pooled connection the server closed while idle earns one extra attempt.
    var attempt_limit = retry_count;
    var stale_retry_used = false;
    var delivery_ambiguous = false;
    var request_body_possibly_sent = false;
    var setup_epoch: ?ConnectionSetupEpoch = null;
    while (attempt < attempt_limit) : (attempt += 1) {
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;
        if (request.shared_pool) |pool| {
            // Applies the pool's idle-staleness policy before the open.
            _ = pool.clientFor(request_url);
            debug_trace.eventf("gateway", "pool_borrow", trace_ctx, "attempt={d} free_connections={d}", .{ attempt + 1, pool.freeConnectionCount() });
        }

        if (setup_epoch == null) {
            setup_epoch = ConnectionSetupEpoch.init(core_options.setup_timing);
        }
        const epoch = &setup_epoch.?;
        const setup_delivery: DeliveryCertainty.State = if (request_body_possibly_sent)
            .possibly_sent
        else if (request.delivery) |delivery|
            delivery.load()
        else
            .definitely_unsent;

        debug_trace.eventf("gateway", "before_http_open_connect", trace_ctx, "attempt={d} attempt_limit={d} retries_used={d}", .{ attempt + 1, attempt_limit, attempt });
        debug_trace.eventf("gateway", "before_request_open", trace_ctx, "attempt={d} attempt_limit={d} retries_used={d} payload_bytes={d}", .{ attempt + 1, attempt_limit, attempt, payload.len });
        if (request.attempt_evidence) |ev| {
            ev.setSoError("");
            ev.setDnsError("");
            ev.setXVercelId("");
        }
        if (request.stage) |sink| sink.emit(.connecting);
        var reused_connection = false;
        var opened = openGatewayRequestBoundedWithFresh(request.shared_pool, uri, .{
            .headers = request_headers,
            .extra_headers = extra_headers,
            .keep_alive = request.shared_pool != null,
            .redirect_behavior = .unhandled,
        }, core_options.request_open_override, epoch, cancel_flag, &reused_connection, stale_retry_used) catch |err| {
            debug_trace.eventf("gateway", "http_open_connect_error", trace_ctx, "attempt={d} err={t}", .{ attempt + 1, err });
            if (request.attempt_evidence) |ev| {
                if (epoch.last_dns_error) |dns_name| ev.setDnsError(dns_name);
            }
            if (isConnectivityFailure(err) or err == error.LocalAddressGone) {
                if (request.shared_pool) |pool| _ = pool.closeIdleConnections(request_url);
            }
            const decision = decideConnectionSetup(.{
                .attempt = attempt + 1,
                .attempt_limit = attempt_limit,
                .now = std.Io.Clock.Timestamp.now(io_mod.getIo(), epoch.deadline.clock),
                .deadline = epoch.deadline,
                .cancelled = cancel_flag.load(.seq_cst),
                .delivery = setup_delivery,
                .outcome = .{ .request_failed = err },
            });
            switch (decision.action) {
                .retry => {
                    sleepGatewaySetupRetry(
                        (attempt + 1) * gateway_retry_base_delay_ns,
                        epoch,
                        cancel_flag,
                    ) catch |sleep_err| return @as(anyerror!StreamResult, sleep_err);
                    continue;
                },
                .fail => |terminal_err| return @as(anyerror!StreamResult, terminal_err),
                .cancelled => return error.Cancelled,
                .succeed => unreachable,
            }
        };
        const setup_success = decideConnectionSetup(.{
            .attempt = attempt + 1,
            .attempt_limit = attempt_limit,
            .now = std.Io.Clock.Timestamp.now(io_mod.getIo(), epoch.deadline.clock),
            .deadline = epoch.deadline,
            .cancelled = cancel_flag.load(.seq_cst),
            .delivery = setup_delivery,
            .outcome = .request_succeeded,
        });
        switch (setup_success.action) {
            .succeed => {},
            .fail => |terminal_err| {
                opened.deinit();
                return @as(anyerror!StreamResult, terminal_err);
            },
            .cancelled => {
                opened.deinit();
                return error.Cancelled;
            },
            .retry => unreachable,
        }
        setup_epoch = null;
        defer opened.deinit();
        const req = &opened.request;
        debug_trace.eventf("gateway", "after_http_open_connect", trace_ctx, "attempt={d}", .{attempt + 1});
        debug_trace.eventf("gateway", "after_request_open", trace_ctx, "attempt={d}", .{attempt + 1});

        var cancel_watch_done: std.Io.Event = .unset;
        var connected_watch = ConnectedRequestWatch.init(core_options.response_head_timing);
        connected_watch.stage_sink = request.stage;
        var cancel_watcher = if (watch_connected_socket)
            if (req.connection) |conn|
                spawn_gateway_cancel_watcher(&cancel_watch_done, cancel_flag, null, &connected_watch, conn.stream_writer.stream) catch |err| {
                    debug_trace.eventf("gateway", "cancel_watcher_spawn_error", trace_ctx, "attempt={d} err={t}", .{ attempt + 1, err });
                    return @as(anyerror!StreamResult, err);
                }
            else
                null
        else
            null;
        const active_connected_watch: ?*ConnectedRequestWatch = if (cancel_watcher != null)
            &connected_watch
        else
            null;
        defer {
            cancel_watch_done.set(io_mod.getIo());
            if (cancel_watcher) |*watcher| {
                if (watcher.await(io_mod.getIo())) {
                    if (req.connection) |conn| conn.closing = true;
                }
            }
        }
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;

        req.transfer_encoding = .{ .content_length = payload.len };
        var send_buf: [8192]u8 = undefined;
        debug_trace.eventf("gateway", "before_request_send", trace_ctx, "attempt={d} payload_bytes={d}", .{ attempt + 1, payload.len });
        if (request.delivery) |delivery| {
            if (!delivery.beginDelivery()) return error.Cancelled;
        }
        request_body_possibly_sent = true;
        if (active_connected_watch) |watch| {
            watch.setStage(.sending);
        } else if (request.stage) |sink| {
            sink.emit(.sending);
        }
        sendRequestBody(req, payload, &send_buf) catch |err| {
            const socket_error = transportErrorDetail(req, null, err);
            debug_trace.eventf("gateway", "request_send_error", trace_ctx, "attempt={d} err={t} socket_err={s}", .{
                attempt + 1,
                err,
                errorNameOrNone(socket_error),
            });
            markPooledConnectionClosing(req, request);
            const reported = connectedIoFailureWithWatch(
                active_connected_watch,
                cancel_flag.load(.seq_cst),
                err,
            );
            const unwrapped = unwrapTransportError(reported, socket_error);
            recordSocketErrorEvidence(request.attempt_evidence, req, socket_error, unwrapped);
            const evidence: StaleConnectionEvidence = .{
                .stage = .send,
                .reused = reused_connection,
                .transport_error = err,
                .reported_error = reported,
                .socket_error = socket_error,
            };
            if (!stale_retry_used and isStaleConnectionFailure(evidence)) {
                stale_retry_used = true;
                attempt_limit += 1;
                delivery_ambiguous = true;
                if (request.delivery) |delivery| delivery.withdrawDelivery();
                prepareFreshConnectionRetry(trace_ctx, attempt, evidence);
                continue;
            }
            if (isConnectivityFailure(unwrapped) or unwrapped == error.LocalAddressGone) {
                if (request.shared_pool) |pool| _ = pool.closeIdleConnections(request_url);
            }
            if (reused_connection) traceReusedConnectionFailure("reused_connection_failure", trace_ctx, attempt, evidence, 0);
            return @as(anyerror!StreamResult, unwrapped);
        };
        debug_trace.eventf("gateway", "after_request_send", trace_ctx, "attempt={d} payload_bytes={d}", .{ attempt + 1, payload.len });
        debug_trace.eventf("gateway", "after_send", trace_ctx, "attempt={d} payload_bytes={d}", .{ attempt + 1, payload.len });
        // The boot clock keeps counting through sleep, so a laptop that slept
        // after the send cannot make a late failure look like a quick one.
        const sent_at = std.Io.Clock.Timestamp.now(io_mod.getIo(), .boot);

        if (active_connected_watch) |watch| {
            if (watch.arm_response_head()) |err| {
                markPooledConnectionClosing(req, request);
                if (err == error.LocalAddressGone) {
                    if (request.shared_pool) |pool| _ = pool.closeIdleConnections(request_url);
                }
                return @as(anyerror!StreamResult, err);
            }
            watch.setStage(.waiting_for_reply);
        } else if (request.stage) |sink| {
            sink.emit(.waiting_for_reply);
        }
        debug_trace.eventf("gateway", "before_receive_head", trace_ctx, "attempt={d}", .{attempt + 1});
        var response = req.receiveHead(&.{}) catch |err| {
            // Zig's `receiveHead` leaves `reader.state == .received_head` with
            // `closing == false` and unset framing on post-head errors (such as
            // `HttpHeadersInvalid` or `HttpContentEncodingUnsupported`), which
            // would otherwise make `endPooledRequest` discard an unbounded stream.
            if (req.connection) |conn| conn.closing = true;
            const socket_error = transportErrorDetail(req, null, err);
            debug_trace.eventf("gateway", "receive_head_error", trace_ctx, "attempt={d} err={t} socket_err={s}", .{
                attempt + 1,
                err,
                errorNameOrNone(socket_error),
            });
            const mapped = connectedIoFailureWithWatch(
                active_connected_watch,
                cancel_flag.load(.seq_cst),
                err,
            );
            if (mapped == error.Cancelled) {
                return @as(anyerror!StreamResult, mapped);
            }
            const unwrapped = unwrapTransportError(mapped, socket_error);
            recordSocketErrorEvidence(request.attempt_evidence, req, socket_error, unwrapped);
            const conn = req.connection.?;
            const evidence: StaleConnectionEvidence = .{
                .stage = .head,
                .reused = reused_connection,
                .transport_error = err,
                .reported_error = mapped,
                .socket_error = socket_error,
                // TLS keeps an incomplete record undecrypted in the socket
                // buffer. Plain HTTP reads the socket buffer directly.
                .received_bytes = req.reader.in.buffered().len +
                    if (conn.protocol == .tls) conn.stream_reader.interface.buffered().len else 0,
                .elapsed_ms = sent_at.durationTo(std.Io.Clock.Timestamp.now(io_mod.getIo(), .boot)).raw.toMilliseconds(),
            };
            // A response byte came back, so the server has the request, even though its head failed.
            if (evidence.received_bytes > 0) {
                if (request.delivery) |delivery| delivery.confirmDelivery();
            }
            if (!stale_retry_used and isStaleConnectionFailure(evidence)) {
                stale_retry_used = true;
                attempt_limit += 1;
                delivery_ambiguous = true;
                if (request.delivery) |delivery| delivery.withdrawDelivery();
                prepareFreshConnectionRetry(trace_ctx, attempt, evidence);
                continue;
            }
            if (isConnectivityFailure(unwrapped) or unwrapped == error.LocalAddressGone) {
                if (request.shared_pool) |pool| _ = pool.closeIdleConnections(request_url);
            }
            if (reused_connection) traceReusedConnectionFailure("reused_connection_failure", trace_ctx, attempt, evidence, 0);
            if (request.provider_attempt_owner == .transport and
                isRetryableGatewayError(mapped) and attempt + 1 < attempt_limit)
            {
                delivery_ambiguous = true;
                try sleepGatewayRetry((attempt + 1) * 150 * std.time.ns_per_ms, cancel_flag);
                continue;
            }
            return @as(anyerror!StreamResult, unwrapped);
        };
        if (request.delivery) |delivery| delivery.confirmDelivery();
        if (request.attempt_evidence) |ev| {
            if (findHeaderValue(response.head, "x-vercel-id")) |vercel_id| {
                ev.setXVercelId(std.mem.trim(u8, vercel_id, " \t\r\n"));
            }
        }
        if (active_connected_watch) |watch| {
            if (watch.commit_response_head()) |err| {
                if (err == error.LocalAddressGone) {
                    if (request.shared_pool) |pool| _ = pool.closeIdleConnections(request_url);
                }
                return @as(anyerror!StreamResult, err);
            }
        }
        debug_trace.eventf("gateway", "after_receive_head", trace_ctx, "attempt={d} status={d}", .{ attempt + 1, @backingInt(response.head.status) });
        const resolved_model_seen_in_head = traceResolvedModelHeader(response.head, model, trace_ctx);

        if (response.head.status != .ok) {
            const status = response.head.status;
            if (@backingInt(status) >= 500) delivery_ambiguous = true;
            const retry_after_seconds = retryAfterSeconds(response.head);
            const retry_delay_ns = if (request.provider_attempt_owner == .transport and
                isRetryableGatewayStatus(status) and attempt + 1 < attempt_limit)
                retryDelayNsForResponse(response.head, attempt)
            else
                null;
            debug_trace.logf("stream", "http status={d} attempt={d}", .{ @backingInt(status), attempt + 1 });
            // The body can quote the key; each block it grows out of goes back wiped.
            var err_wiping: secret.Wiping = .init(alloc);
            const err_alloc = err_wiping.allocator();
            var err_body: std.ArrayList(u8) = .empty;
            defer err_body.deinit(err_alloc);
            var err_buf: [4096]u8 = undefined;
            defer std.crypto.secureZero(u8, &err_buf);
            const err_reader = response.reader(&err_buf);
            // The status alone reports the failure, so a read that fails keeps
            // what came before it, and a notice out of memory leaves no body.
            err_reader.appendRemaining(err_alloc, &err_body, .limited(max_gateway_error_body_bytes + 1)) catch |err| {
                if (req.reader.state == .received_head) markPooledConnectionClosing(req, request);
                switch (err) {
                    error.StreamTooLong => {
                        err_body.clearAndFree(err_alloc);
                        err_body.appendSlice(err_alloc, oversized_gateway_error_body) catch {};
                    },
                    error.ReadFailed, error.OutOfMemory => {},
                }
            };
            if (cancel_flag.load(.seq_cst)) return error.Cancelled;
            if (retry_delay_ns) |delay_ns| {
                debug_trace.eventf("gateway", "http_status_retry", trace_ctx, "attempt={d} status={d} delay_ms={d}", .{
                    attempt + 1,
                    @backingInt(status),
                    delay_ns / std.time.ns_per_ms,
                });
                try sleepGatewayRetry(delay_ns, cancel_flag);
                continue;
            }
            return .{
                .status = status,
                .err_body = err_body.toOwnedSlice(err_alloc) catch null,
                .retry_after_seconds = retry_after_seconds,
                .completion = .{
                    .delivery_ambiguous = delivery_ambiguous,
                },
            };
        }

        // Its frames, an error event's too, can quote the key.
        var transfer_buf: [gateway_transfer_buffer_bytes]u8 = undefined;
        defer std.crypto.secureZero(u8, &transfer_buf);
        const body_reader = response.reader(&transfer_buf);
        debug_trace.eventf("gateway", "before_sse_consume", trace_ctx, "attempt={d}", .{attempt + 1});
        var completion = consumeSseStreamBounded(
            alloc,
            body_reader,
            callback_ctx,
            on_content_chunk,
            on_tool_start,
            request.on_early_tool_start,
            request.on_stream_tool_start,
            request.on_reasoning_chunk,
            request.on_reasoning_start,
            request.on_tool_input_chunk,
            request.on_tool_input_progress,
            request.on_provider_tool_result,
            request.on_provider_tool_start,
            cancel_flag,
            .{ .requested_model = model, .ctx = trace_ctx },
            expected_provider_tool_name,
            request.content_capture_limit,
            max_sse_aggregate_bytes,
            active_connected_watch,
            request.conversation,
            request.api_key,
            model,
            .{
                .relaxed = request.relaxed_repetition_limit,
                .fingerprint_out = if (request.attempt_evidence) |ev| &ev.repetition_fingerprint else null,
            },
        ) catch |err| {
            // Skip `discardRemaining()` in `std.http.Client.Request.deinit` and
            // shut down the socket immediately before wiping `transfer_buf` or
            // joining `cancel_watcher` so the peer stops streaming right away.
            if (req.connection) |conn| {
                conn.closing = true;
                // Best-effort peer close; `opened.deinit()` still closes the fd (RULES S6).
                conn.stream_writer.stream.shutdown(io_mod.getIo(), .both) catch {};
            }
            if (err == error.GatewayStreamRepetition) {
                traceSseTermination(.{ .requested_model = model, .ctx = trace_ctx }, "repetition", null);
                debug_trace.eventf("gateway", "repetition_cut", trace_ctx, "attempt={d} limit_bytes={d}", .{
                    attempt + 1,
                    sse.RepetitionDetector.repeatLimitBytes(request.relaxed_repetition_limit),
                });
            } else if (err == error.GatewayStreamTooLarge) {
                traceSseTermination(.{ .requested_model = model, .ctx = trace_ctx }, "stream_too_large", null);
            }
            const body_error = transportErrorDetail(req, &response, err);
            if (req.reader.state == .received_head) markPooledConnectionClosing(req, request);
            debug_trace.eventf("gateway", "sse_consume_error", trace_ctx, "attempt={d} err={t} socket_err={s}", .{
                attempt + 1,
                err,
                errorNameOrNone(body_error),
            });
            const reported = connectedIoFailureWithWatch(
                active_connected_watch,
                cancel_flag.load(.seq_cst),
                err,
            );
            const unwrapped = unwrapTransportError(reported, body_error);
            recordSocketErrorEvidence(request.attempt_evidence, req, body_error, unwrapped);
            if (isConnectivityFailure(unwrapped) or unwrapped == error.LocalAddressGone) {
                if (request.shared_pool) |pool| _ = pool.closeIdleConnections(request_url);
            }
            return @as(anyerror!StreamResult, unwrapped);
        };
        if (builtin.is_test and opened.shared_pool != null) {
            if (test_before_pool_drain) |hook| hook();
        }
        if (active_connected_watch) |watch| {
            if (watch.finish()) |err| {
                // The watch saw the stop first, yet the stop still came after the finish.
                if (err == error.Cancelled) keepStoppedReceipt(request.stopped_receipt, &completion);
                deinitGatewayCompletion(alloc, &completion);
                return @as(anyerror!StreamResult, err);
            }
        }
        cancel_watch_done.set(io_mod.getIo());
        if (cancel_watcher) |*watcher| {
            if (watcher.await(io_mod.getIo())) {
                if (req.connection) |conn| conn.closing = true;
            }
            cancel_watcher = null;
        }
        if (opened.shared_pool != null) {
            // SSE consumption stops at the terminal event, which can leave
            // the HTTP body unread; std's Request.deinit marks body-ful
            // requests closing unless the body drains to the end. Drain so a
            // cleanly finished stream returns its connection to the pool.
            // A network error or timeout during the bounded drain forfeits only
            // reuse and still returns `completion`; an explicit cancel returns
            // `error.Cancelled` while keeping the confirmed receipt below.
            var drain_ok = false;
            var drain_shut_down = false;
            if (!cancel_flag.load(.seq_cst)) {
                const drain_started = io_mod.milliTimestamp();
                var drain_watch_done: std.Io.Event = .unset;
                var drain_watch = ConnectedRequestWatch.init(.{});
                const drain_deadline = std.Io.Clock.Timestamp{
                    .clock = .awake,
                    .raw = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake).raw.addDuration(.fromMilliseconds(request.pool_drain_budget_ms)),
                };
                var drain_watcher = if (req.connection) |conn|
                    spawn_gateway_cancel_watcher(&drain_watch_done, cancel_flag, drain_deadline, &drain_watch, conn.stream_writer.stream) catch null
                else
                    null;
                if (drain_watcher != null) {
                    drain_ok = if (body_reader.discardRemaining()) |drained_bytes| blk: {
                        debug_trace.eventf("gateway", "pool_body_drain", trace_ctx, "attempt={d} result=ok bytes={d} elapsed_ms={d}", .{ attempt + 1, drained_bytes, io_mod.milliTimestamp() - drain_started });
                        break :blk true;
                    } else |err| blk: {
                        debug_trace.eventf("gateway", "pool_body_drain", trace_ctx, "attempt={d} result=error err={t}", .{ attempt + 1, err });
                        break :blk false;
                    };
                    drain_watch_done.set(io_mod.getIo());
                    drain_shut_down = drain_watcher.?.await(io_mod.getIo());
                    if (drain_watch.finish() != null or cancel_flag.load(.seq_cst)) drain_ok = false;
                }
            }
            // `endPooledRequest` stamps the monotonic idle time right before
            // releasing a clean connection. Mark an incomplete drain or any
            // socket the watcher shut down closing so `endPooledRequest`
            // destroys the socket instead of reusing a `SHUT_RDWR` one.
            if (!drain_ok or drain_shut_down) {
                if (req.connection) |conn| conn.closing = true;
            }
        }
        if (cancel_flag.load(.seq_cst)) {
            if (comptime experiment_build.included) keepStoppedReceipt(request.stopped_receipt, &completion);
            deinitGatewayCompletion(alloc, &completion);
            return error.Cancelled;
        }
        completion.delivery_ambiguous = delivery_ambiguous;
        if (!resolved_model_seen_in_head) traceResolvedModelMissingOnce(model, trace_ctx);
        debug_trace.eventf("gateway", "after_sse_consume", trace_ctx, "attempt={d} finish_reason={s} content_bytes={d} tool_call_count={d}", .{
            attempt + 1,
            finish_reason_label(completion.finish_reason),
            if (completion.content) |content| content.len else 0,
            completion.tool_calls.len,
        });
        debug_trace.logf(
            "stream",
            "completed attempt={d} finish_reason={s} content_bytes={d} tool_calls={d}",
            .{
                attempt + 1,
                finish_reason_label(completion.finish_reason),
                if (completion.content) |content| content.len else 0,
                completion.tool_calls.len,
            },
        );
        debug_trace.eventf(
            "gateway",
            "stream_complete",
            trace_ctx,
            "attempt={d} finish_reason={s} content_bytes={d} tool_call_count={d} tool_calls={d}",
            .{
                attempt + 1,
                finish_reason_label(completion.finish_reason),
                if (completion.content) |content| content.len else 0,
                completion.tool_calls.len,
                completion.tool_calls.len,
            },
        );

        return .{
            .status = .ok,
            .completion = completion,
        };
    }

    return error.HttpConnectionClosing;
}

const gateway_extra_headers_max = 13;
const gateway_trace_id_max_bytes = 128;

/// AI Gateway keeps a trace id only when it is 1 to 128 bytes of `[A-Za-z0-9._:-]`.
fn isGatewayTraceId(id: []const u8) bool {
    if (id.len == 0 or id.len > gateway_trace_id_max_bytes) return false;
    for (id) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '.' and byte != '_' and byte != ':' and byte != '-') return false;
    }
    return true;
}

/// The session id names the agent that sends the request: the main agent and
/// each subagent have their own session, so it doubles as AI Gateway's trace id.
fn gatewayExtraHeaders(
    buf: []std.http.Header,
    model: []const u8,
    team: ?[]const u8,
    session_id: ?[]const u8,
    agent_trace: ?agent_stream_provider.AgentTrace,
) []const std.http.Header {
    std.debug.assert(buf.len >= gateway_extra_headers_max);
    var len: usize = 0;
    buf[len] = .{ .name = "HTTP-Referer", .value = "https://github.com/vercel-labs/fx" };
    len += 1;
    buf[len] = .{ .name = "X-Title", .value = "fx" };
    len += 1;
    buf[len] = .{ .name = vercel_gateway_extended_time_header, .value = vercel_gateway_extended_time_value };
    len += 1;
    buf[len] = .{ .name = "ai-gateway-protocol-version", .value = "0.0.1" };
    len += 1;
    buf[len] = .{ .name = "ai-language-model-specification-version", .value = "4" };
    len += 1;
    buf[len] = .{ .name = "ai-language-model-id", .value = model };
    len += 1;
    buf[len] = .{ .name = "ai-language-model-streaming", .value = "true" };
    len += 1;
    if (team) |gateway_team| {
        if (gateway_team.len > 0) {
            buf[len] = .{ .name = vercel_ai_gateway_team_header, .value = gateway_team };
            len += 1;
        }
    }
    if (session_id) |id| {
        if (id.len > 0) {
            buf[len] = .{ .name = "x-session-id", .value = id };
            len += 1;
            buf[len] = .{ .name = "x-session-affinity", .value = id };
            len += 1;
        }
    }
    len += agentTraceHeaders(buf[len..][0..agent_trace_headers_max], session_id, agent_trace).len;
    return buf[0..len];
}

pub const agent_trace_headers_max = 3;

/// AI Gateway's agent trace headers for one request, written into `buf`. The
/// native client and the libfx host transport both send these.
pub fn agentTraceHeaders(
    buf: *[agent_trace_headers_max]std.http.Header,
    session_id: ?[]const u8,
    agent_trace: ?agent_stream_provider.AgentTrace,
) []const std.http.Header {
    var len: usize = 0;
    if (session_id) |id| {
        if (isGatewayTraceId(id)) {
            buf[len] = .{ .name = "x-ai-trace-id", .value = id };
            len += 1;
        }
    }
    if (agent_trace) |trace| {
        buf[len] = .{ .name = "x-ai-trace-kind", .value = @tagName(trace.kind) };
        len += 1;
        if (trace.parent_session_id) |parent_id| {
            if (trace.kind == .subagent and isGatewayTraceId(parent_id)) {
                buf[len] = .{ .name = "x-ai-parent-trace-id", .value = parent_id };
                len += 1;
            }
        }
    }
    return buf[0..len];
}

fn gatewayModelCatalogExtraHeaders(buf: []std.http.Header, team: ?[]const u8) []const std.http.Header {
    std.debug.assert(buf.len >= 1);
    var len: usize = 0;
    if (team) |gateway_team| {
        if (gateway_team.len > 0) {
            buf[len] = .{ .name = vercel_ai_gateway_team_header, .value = gateway_team };
            len += 1;
        }
    }
    return buf[0..len];
}

test "gateway extra headers request extended execution time" {
    var buf: [gateway_extra_headers_max]std.http.Header = undefined;
    const headers = gatewayExtraHeaders(&buf, "test/model", null, null, null);
    try std.testing.expectEqualStrings(
        vercel_gateway_extended_time_value,
        headerValue(headers, vercel_gateway_extended_time_header).?,
    );
}

test "gateway extra headers include selected team" {
    var buf: [gateway_extra_headers_max]std.http.Header = undefined;
    const headers = gatewayExtraHeaders(&buf, "test/model", "team_123", null, null);
    try std.testing.expectEqualStrings("team_123", headerValue(headers, vercel_ai_gateway_team_header).?);
    try std.testing.expectEqualStrings("test/model", headerValue(headers, "ai-language-model-id").?);

    const headers_without_team = gatewayExtraHeaders(&buf, "test/model", "", null, null);
    try std.testing.expect(headerValue(headers_without_team, vercel_ai_gateway_team_header) == null);
}

test "gateway extra headers derive session identity and affinity together" {
    var buf: [gateway_extra_headers_max]std.http.Header = undefined;
    const cases = [_]struct {
        session_id: ?[]const u8,
        expected: ?[]const u8,
    }{
        .{ .session_id = null, .expected = null },
        .{ .session_id = "", .expected = null },
        .{ .session_id = "session_123", .expected = "session_123" },
    };

    for (cases) |case| {
        errdefer std.debug.print("failed case: session id {?s}\n", .{case.session_id});
        const headers = gatewayExtraHeaders(
            &buf,
            "test/model",
            "team_123",
            case.session_id,
            null,
        );
        try std.testing.expectEqualStrings(
            "team_123",
            headerValue(headers, vercel_ai_gateway_team_header).?,
        );
        if (case.expected) |expected| {
            try std.testing.expectEqualStrings(expected, headerValue(headers, "x-session-id").?);
            try std.testing.expectEqualStrings(expected, headerValue(headers, "x-session-affinity").?);
        } else {
            try std.testing.expect(headerValue(headers, "x-session-id") == null);
            try std.testing.expect(headerValue(headers, "x-session-affinity") == null);
        }
    }
}

test "gateway extra headers name the main agent's trace" {
    var buf: [gateway_extra_headers_max]std.http.Header = undefined;
    const headers = gatewayExtraHeaders(&buf, "test/model", "team_123", "main_123", .{ .kind = .main });
    try std.testing.expectEqualStrings("main_123", headerValue(headers, "x-session-id").?);
    try std.testing.expectEqualStrings("main_123", headerValue(headers, "x-ai-trace-id").?);
    try std.testing.expectEqualStrings("main", headerValue(headers, "x-ai-trace-kind").?);
    try std.testing.expect(headerValue(headers, "x-ai-parent-trace-id") == null);
}

test "gateway extra headers link a subagent's trace to its parent" {
    var buf: [gateway_extra_headers_max]std.http.Header = undefined;
    const headers = gatewayExtraHeaders(&buf, "test/model", "team_123", "child_456", .{
        .kind = .subagent,
        .parent_session_id = "main_123",
    });
    try std.testing.expectEqual(gateway_extra_headers_max, headers.len);
    try std.testing.expectEqualStrings("child_456", headerValue(headers, "x-session-id").?);
    try std.testing.expectEqualStrings("child_456", headerValue(headers, "x-session-affinity").?);
    try std.testing.expectEqualStrings("child_456", headerValue(headers, "x-ai-trace-id").?);
    try std.testing.expectEqualStrings("main_123", headerValue(headers, "x-ai-parent-trace-id").?);
    try std.testing.expectEqualStrings("subagent", headerValue(headers, "x-ai-trace-kind").?);
}

test "agent trace headers keep a 128-byte id of AI Gateway's punctuation and refuse one byte more" {
    var buf: [agent_trace_headers_max]std.http.Header = undefined;
    const longest: [gateway_trace_id_max_bytes]u8 = @splat('a');
    var punctuated = longest;
    @memcpy(punctuated[0..4], "._:-");
    const kept = agentTraceHeaders(&buf, &punctuated, .{ .kind = .subagent, .parent_session_id = &longest });
    try std.testing.expectEqualStrings(&punctuated, headerValue(kept, "x-ai-trace-id").?);
    try std.testing.expectEqualStrings(&longest, headerValue(kept, "x-ai-parent-trace-id").?);

    const too_long: [gateway_trace_id_max_bytes + 1]u8 = @splat('a');
    const refused = agentTraceHeaders(&buf, &too_long, .{ .kind = .subagent, .parent_session_id = &too_long });
    try std.testing.expect(headerValue(refused, "x-ai-trace-id") == null);
    try std.testing.expect(headerValue(refused, "x-ai-parent-trace-id") == null);
    try std.testing.expectEqualStrings("subagent", headerValue(refused, "x-ai-trace-kind").?);
}

test "gateway extra headers leave out trace ids AI Gateway would refuse" {
    var buf: [gateway_extra_headers_max]std.http.Header = undefined;
    const too_long: [gateway_trace_id_max_bytes + 1]u8 = @splat('a');
    const cases = [_]struct {
        name: []const u8,
        session_id: ?[]const u8,
        agent_trace: ?agent_stream_provider.AgentTrace,
    }{
        .{ .name = "no session and an empty parent", .session_id = null, .agent_trace = .{ .kind = .subagent, .parent_session_id = "" } },
        .{ .name = "ids past the length limit", .session_id = &too_long, .agent_trace = .{ .kind = .subagent, .parent_session_id = &too_long } },
        .{ .name = "ids with a space and a slash", .session_id = "has space", .agent_trace = .{ .kind = .subagent, .parent_session_id = "has/slash" } },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        const headers = gatewayExtraHeaders(&buf, "test/model", null, case.session_id, case.agent_trace);
        try std.testing.expect(headerValue(headers, "x-ai-trace-id") == null);
        try std.testing.expect(headerValue(headers, "x-ai-parent-trace-id") == null);
        try std.testing.expectEqualStrings("subagent", headerValue(headers, "x-ai-trace-kind").?);
    }

    const without_trace = gatewayExtraHeaders(&buf, "test/model", null, "main_123", null);
    try std.testing.expectEqualStrings("main_123", headerValue(without_trace, "x-ai-trace-id").?);
    try std.testing.expect(headerValue(without_trace, "x-ai-trace-kind") == null);
    try std.testing.expect(headerValue(without_trace, "x-ai-parent-trace-id") == null);
}

fn headerValue(headers: []const std.http.Header, name: []const u8) ?[]const u8 {
    for (headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
    }
    return null;
}

/// Sleeps `delay_ns`, ending early with `error.Cancelled` once `cancel_flag` is set.
pub fn sleepGatewayRetry(delay_ns: u64, cancel_flag: *std.atomic.Value(bool)) (std.Io.Cancelable || error{Cancelled})!void {
    var remaining_ns = delay_ns;
    while (remaining_ns > 0) {
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;
        const sleep_ns = @min(remaining_ns, 10 * std.time.ns_per_ms);
        try io_mod.getIo().sleep(.fromNanoseconds(@intCast(sleep_ns)), .awake);
        remaining_ns -= sleep_ns;
    }
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;
}

fn runBoundedStreamOperation(
    alloc: std.mem.Allocator,
    cancel_flag: *std.atomic.Value(bool),
    deadline: std.Io.Clock.Timestamp,
    stopped_receipt: ?*?session_usage.Receipt,
    operation: anytype,
) !StreamResult {
    const Operation = @TypeOf(operation);
    const Keeping = struct {
        op: Operation,
        stopped_receipt: ?*?session_usage.Receipt,

        fn run(self: *@This()) !DiscardableStream {
            return .{ .result = try self.op.run(), .stopped_receipt = self.stopped_receipt };
        }
    };
    var keeping: Keeping = .{ .op = operation, .stopped_receipt = stopped_receipt };
    const finished = try runBoundedHttpOperation(
        DiscardableStream,
        alloc,
        cancel_flag,
        deadline,
        &keeping,
    );
    return finished.result;
}

/// A bounded stream's result. The bounded runner frees one that a stop or the
/// deadline discards, and the price it confirmed stays in `stopped_receipt`
/// (`tests/tla/gateway_charge/GatewayCharge.tla` StopKeepsConfirmed).
const DiscardableStream = struct {
    result: StreamResult,
    stopped_receipt: ?*?session_usage.Receipt,

    pub fn deinit(self: *DiscardableStream, alloc: std.mem.Allocator) void {
        keepStoppedReceipt(self.stopped_receipt, &self.result.completion);
        self.result.deinit(alloc);
    }
};

pub fn runBoundedHttpOperation(
    comptime Result: type,
    alloc: std.mem.Allocator,
    cancel_flag: *std.atomic.Value(bool),
    deadline: std.Io.Clock.Timestamp,
    operation: anytype,
) !Result {
    return runBoundedCancelable(Result, alloc, .{ .flag = cancel_flag }, deadline, operation);
}

/// `runBoundedHttpOperation` for a refresh: a cancel ends the operation only
/// until it starts to send. The operation claims the send with `beginSend`
/// before its first byte is written.
pub fn runBoundedSendGatedOperation(
    comptime Result: type,
    alloc: std.mem.Allocator,
    gate: *oauth_transport.SendGate,
    deadline: std.Io.Clock.Timestamp,
    operation: anytype,
) !Result {
    return runBoundedCancelable(Result, alloc, .{ .gate = gate }, deadline, operation);
}

const BoundedCancel = union(enum) {
    flag: *std.atomic.Value(bool),
    gate: *oauth_transport.SendGate,

    /// Whether a cancel ends the operation now, claiming the gate when it does.
    fn ends(self: BoundedCancel) bool {
        return switch (self) {
            .flag => |flag| flag.load(.seq_cst),
            .gate => |gate| gate.cancelBeforeSend(),
        };
    }

    /// Whether a cancel has ended the operation, checked once it has returned.
    fn ended(self: BoundedCancel) bool {
        return switch (self) {
            .flag => |flag| flag.load(.seq_cst),
            .gate => |gate| gate.cancelled(),
        };
    }
};

const ErasedBoundedEvent = union(enum) {
    request: anyerror!void,
    watch: anyerror!select_watch.Outcome,
};

const ErasedBoundedRunner = struct {
    ctx: *anyopaque,
    run_fn: *const fn (*anyopaque) anyerror!void,

    fn run(self: ErasedBoundedRunner) anyerror!void {
        return self.run_fn(self.ctx);
    }
};

noinline fn runBoundedCancelableErased(
    alloc: std.mem.Allocator,
    cancel: BoundedCancel,
    deadline: std.Io.Clock.Timestamp,
    ctx: *anyopaque,
    run_fn: *const fn (*anyopaque) anyerror!void,
    deinit_fn: *const fn (*anyopaque, std.mem.Allocator) void,
) !void {
    input_loop_guard.noteBlockingWork(.bounded_http);
    if (cancel.ends()) {
        debug_trace.logf("stream", "bounded termination cause=cancellation phase=admission", .{});
        return error.Cancelled;
    }
    std.debug.assert(deadline.clock == .awake or deadline.clock == .boot);

    const zio = io_mod.getIo();
    const now = std.Io.Clock.Timestamp.now(zio, deadline.clock);
    if (!std.Io.Clock.Timestamp.compare(now, .lt, deadline)) {
        debug_trace.logf("stream", "bounded termination cause=deadline phase=admission", .{});
        return error.Timeout;
    }

    const Cleanup = struct {
        fn drain(
            result_alloc: std.mem.Allocator,
            select: *std.Io.Select(ErasedBoundedEvent),
            watch: *BoundedRequestWatch,
            state_ctx: *anyopaque,
            state_deinit: *const fn (*anyopaque, std.mem.Allocator) void,
        ) void {
            watch.stop(select.io);
            while (select.cancel()) |item| switch (item) {
                .request => |request_result| {
                    request_result catch continue;
                    state_deinit(state_ctx, result_alloc);
                },
                .watch => {},
            };
        }
    };

    var watch: BoundedRequestWatch = .{};
    var select_buffer: [2]ErasedBoundedEvent = undefined;
    var select: std.Io.Select(ErasedBoundedEvent) = .init(zio, &select_buffer);
    select.concurrent(.watch, BoundedRequestWatch.run, .{ &watch, select.io, RequestCondition{ .cancel = cancel, .deadline = deadline } }) catch |err| {
        return err;
    };
    select.concurrent(.request, ErasedBoundedRunner.run, .{ErasedBoundedRunner{ .ctx = ctx, .run_fn = run_fn }}) catch |err| {
        watch.finish(&select);
        return err;
    };

    const event = select.await() catch |err| {
        Cleanup.drain(alloc, &select, &watch, ctx, deinit_fn);
        return err;
    };
    switch (event) {
        .request => |request_result| {
            watch.finish(&select);
            if (cancel.ended()) {
                debug_trace.logf("stream", "bounded termination cause=cancellation phase=request_result", .{});
                request_result catch return error.Cancelled;
                deinit_fn(ctx, alloc);
                return error.Cancelled;
            }
            return request_result;
        },
        .watch => |watch_result| {
            Cleanup.drain(alloc, &select, &watch, ctx, deinit_fn);
            const outcome = try watch_result;
            if (outcome == .cancelled) {
                debug_trace.logf("stream", "bounded termination cause=cancellation phase=control", .{});
                return error.Cancelled;
            }
            if (cancel.ended()) {
                debug_trace.logf("stream", "bounded termination cause=cancellation phase=deadline_cleanup", .{});
                return error.Cancelled;
            }
            debug_trace.logf("stream", "bounded termination cause=deadline phase=control", .{});
            return error.Timeout;
        },
    }
}

fn runBoundedCancelable(
    comptime Result: type,
    alloc: std.mem.Allocator,
    cancel: BoundedCancel,
    deadline: std.Io.Clock.Timestamp,
    operation: anytype,
) !Result {
    const Operation = @TypeOf(operation);
    const State = struct {
        op: Operation,
        result: Result = undefined,

        fn run(raw: *anyopaque) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.result = try self.op.run();
        }

        fn deinitResult(raw: *anyopaque, result_alloc: std.mem.Allocator) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.result.deinit(result_alloc);
        }
    };
    var state: State = .{ .op = operation };
    try runBoundedCancelableErased(alloc, cancel, deadline, @ptrCast(&state), State.run, State.deinitResult);
    return state.result;
}

/// Ends a bounded request's watch when its cancel flag is set or its deadline
/// passes. The request owner stops the watch with `finish` when the request
/// wins, as `select_watch` explains.
const RequestCondition = struct {
    cancel: BoundedCancel,
    deadline: std.Io.Clock.Timestamp,

    pub fn cancelled(condition: RequestCondition) bool {
        return condition.cancel.ends();
    }

    pub fn expired(condition: RequestCondition, io: std.Io) bool {
        const now = std.Io.Clock.Timestamp.now(io, condition.deadline.clock);
        return !std.Io.Clock.Timestamp.compare(now, .lt, condition.deadline);
    }
};

const BoundedRequestWatch = select_watch.Watch(RequestCondition);

/// Finds a connection whose local address has left the machine. When the
/// network changes under a request, the old connection can never answer
/// again, yet its dead-peer probes go nowhere and take their full 19 seconds
/// (or a tightened probe schedule after a route or wake event) to fail it. The
/// watch checks the address once a second and immediately on route/wake
/// notifications (`local_address.missing`). Owned by the watcher task.
const LocalAddressWatch = struct {
    /// Null for a socket without an IP address, one `getsockname` refused,
    /// or a target without the check; such a connection is never reported
    /// gone.
    address: ?local_address.Address,
    next_check: std.Io.Clock.Timestamp,

    const interval_ms = 1_000;

    fn init(handle: anytype, now: std.Io.Clock.Timestamp) LocalAddressWatch {
        return .{ .address = local_address.of(handle), .next_check = later(now) };
    }

    /// Whether the address is gone, checked at most once per interval.
    fn gone(self: *LocalAddressWatch, now: std.Io.Clock.Timestamp) bool {
        const address = self.address orelse return false;
        if (std.Io.Clock.Timestamp.compare(now, .lt, self.next_check)) return false;
        self.next_check = later(now);
        return local_address.missing(address);
    }

    /// Whether the address is gone, checked immediately without waiting for
    /// `next_check`, resetting `next_check` to `later(now)`.
    fn checkNow(self: *LocalAddressWatch, now: std.Io.Clock.Timestamp) bool {
        const address = self.address orelse return false;
        self.next_check = later(now);
        return local_address.missing(address);
    }

    fn later(now: std.Io.Clock.Timestamp) std.Io.Clock.Timestamp {
        return .{ .clock = now.clock, .raw = now.raw.addDuration(.fromMilliseconds(interval_ms)) };
    }
};

const cancel_watcher_poll_ms: i64 = 10;

const GatewayCancelWatcher = struct {
    /// Returns true when the watcher shut down `stream` so its owner can mark
    /// `conn.closing = true` after `await` without racing on the non-atomic bool.
    fn run(
        done: *std.Io.Event,
        cancel_flag: *std.atomic.Value(bool),
        deadline: ?std.Io.Clock.Timestamp,
        connected_watch: ?*ConnectedRequestWatch,
        stream: std.Io.net.Stream,
    ) bool {
        var poll_ms: i64 = cancel_watcher_poll_ms;
        if (builtin.is_test) {
            if (test_cancel_watcher_poll_ms) |ms| poll_ms = ms;
        }
        const zio = io_mod.getIo();
        const start_awake = std.Io.Clock.Timestamp.now(zio, .awake);
        var address_watch = LocalAddressWatch.init(stream.socket.handle, start_awake);
        var seen_net = network_watch.poll();
        var probes_tightened = false;
        var tightened_at_activity_ms: i64 = 0;
        var next_stage_tick = LocalAddressWatch.later(start_awake);
        while (!done.isSet()) {
            if (cancel_flag.load(.seq_cst)) {
                if (connected_watch == null or connected_watch.?.win(.cancelled)) {
                    stream.shutdown(zio, .both) catch {};
                    return true;
                }
                return false;
            }
            const now_awake = std.Io.Clock.Timestamp.now(zio, .awake);
            if (network_watch.changed(seen_net)) |next_net| {
                seen_net = next_net;
                if (address_watch.checkNow(now_awake)) {
                    if (connected_watch == null or connected_watch.?.win(.address_gone)) {
                        debug_trace.logf("gateway", "event=local_address_gone reason=route_or_wake_change", .{});
                        stream.shutdown(zio, .both) catch {};
                        return true;
                    }
                    return false;
                }
                if (!probes_tightened) {
                    const now_boot_ms = bootMilliTimestamp(zio);
                    const activity_ms: i64 = if (connected_watch) |watch| watch.activityBootMs() else now_boot_ms;
                    const idle_ms: i64 = @max(now_boot_ms -| activity_ms, 0);
                    const elapsed_idle_s: u32 = @intCast(@min(@divFloor(idle_ms, std.time.ms_per_s), std.math.maxInt(u32)));
                    tightened_at_activity_ms = activity_ms;
                    probes_tightened = true;
                    if (tightenDeadPeerProbes(stream.socket.handle, elapsed_idle_s)) |refusal| {
                        debug_trace.logf("gateway", "event=dead_peer_probe_unavailable option={d} errno={d}", .{ refusal.name, @backingInt(refusal.errno) });
                    } else {
                        debug_trace.logf("gateway", "event=dead_peer_probe_tightened elapsed_idle_s={d}", .{elapsed_idle_s});
                    }
                }
            } else if (address_watch.gone(now_awake)) {
                if (connected_watch == null or connected_watch.?.win(.address_gone)) {
                    debug_trace.logf("gateway", "event=local_address_gone dropped=connection reason=the network changed under it", .{});
                    stream.shutdown(zio, .both) catch {};
                    return true;
                }
                return false;
            }
            if (deadline) |limit| {
                const now = if (limit.clock == .awake) now_awake else std.Io.Clock.Timestamp.now(zio, limit.clock);
                if (!std.Io.Clock.Timestamp.compare(now, .lt, limit)) {
                    if (connected_watch == null or connected_watch.?.win(.timed_out)) {
                        stream.shutdown(zio, .both) catch {};
                        return true;
                    }
                    return false;
                }
            }
            if (connected_watch) |watch| {
                if (watch.response_head_expired(now_awake) and watch.win_response_head_timeout()) {
                    stream.shutdown(zio, .both) catch {};
                    return true;
                }
                if (watch.stream_stall_expired(now_awake) and watch.win_stall_timeout()) {
                    stream.shutdown(zio, .both) catch {};
                    return true;
                }
                const phase = watch.phase.load(.seq_cst);
                if (phase == .completed) return false;
                if (probes_tightened and watch.activityBootMs() != tightened_at_activity_ms) {
                    _ = enableDeadPeerProbes(stream.socket.handle);
                    probes_tightened = false;
                }
                if (!std.Io.Clock.Timestamp.compare(now_awake, .lt, next_stage_tick)) {
                    next_stage_tick = LocalAddressWatch.later(now_awake);
                    if (phase == .sending or phase == .awaiting_head) watch.emitStage();
                }
            }
            if (builtin.is_test) {
                if (test_cancel_watcher_waiting) |waiting| waiting.set(zio);
            }
            done.waitTimeout(zio, .{ .duration = .{
                .raw = .fromMilliseconds(poll_ms),
                .clock = .awake,
            } }) catch |err| switch (err) {
                error.Timeout => {},
                // Its owner sets `done` and awaits it, never cancels it; the loop re-checks every state on its next pass anyway.
                error.Canceled => {},
            };
        }
        return false;
    }
};

/// A POST that `openBoundedPost` opens. Borrowed until its request ends.
const PostTarget = struct {
    uri: std.Uri,
    authorization: ?[]const u8,
    extra_headers: []const std.http.Header = &.{},
};

/// Opens a POST on a client of its own, on an open job (`OpenJob`), so Esc
/// and `deadline` return at once even while its lookup hangs. Fails with
/// `error.Cancelled` once `cancel_flag` is set and with `error.Timeout` at
/// `deadline`. The caller owns the result and frees it with `deinit`.
pub fn openBoundedPost(
    cancel_flag: *std.atomic.Value(bool),
    deadline: std.Io.Clock.Timestamp,
    target: PostTarget,
) !OpenedRequest {
    return openBoundedPostWith(cancel_flag, deadline, target, null);
}

fn openBoundedPostWith(
    cancel_flag: *std.atomic.Value(bool),
    deadline: std.Io.Clock.Timestamp,
    target: PostTarget,
    request_open_override: ?RequestOpenOverride,
) !OpenedRequest {
    input_loop_guard.noteBlockingWork(.bounded_http);
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;
    std.debug.assert(deadline.clock == .awake or deadline.clock == .boot);
    const now = std.Io.Clock.Timestamp.now(io_mod.getIo(), deadline.clock);
    if (!std.Io.Clock.Timestamp.compare(now, .lt, deadline)) return error.Timeout;

    var headers: std.http.Client.Request.Headers = .{
        .content_type = .{ .override = "application/json" },
        .accept_encoding = .omit,
        .user_agent = .{ .override = user_agent },
    };
    if (target.authorization) |value| headers.authorization = .{ .override = value };
    const options: std.http.Client.RequestOptions = .{
        .headers = headers,
        .extra_headers = target.extra_headers,
        .keep_alive = false,
        .redirect_behavior = .unhandled,
    };
    if (comptime builtin.single_threaded) return error.ConcurrencyUnavailable;
    const job = try OpenJob.start(null, .POST, target.uri, options, request_open_override, false);
    var reused = false;
    var opened = job.waitForOpen(target.uri, options, deadline, cancel_flag, &reused) catch |err| return switch (err) {
        // The bound error callers of a bounded operation already handle.
        error.ConnectionSetupTimedOut => error.Timeout,
        else => err,
    };
    if (cancel_flag.load(.seq_cst)) {
        opened.deinit();
        return error.Cancelled;
    }
    return opened;
}

/// Opens a request on a client of its own, on an open job (`OpenJob`), for
/// an operation that `runBoundedHttpOperation` runs. When the operation's
/// cancel flag or deadline cancels its task, the request walks away at once,
/// even while its lookup hangs; a client of the operation's own would wait
/// the lookup out first. Without a cancelled task it waits for the open as
/// `client.request` does. The caller owns the result and frees it with
/// `deinit`.
pub fn openRequestOnJob(
    method: std.http.Method,
    uri: std.Uri,
    options: std.http.Client.RequestOptions,
) !OpenedRequest {
    if (comptime builtin.single_threaded) return error.ConcurrencyUnavailable;
    const job = try OpenJob.start(null, method, uri, options, null, false);
    // The bounded operation's watch owns the cancel flag and deadline; it
    // ends this wait by cancelling the task.
    var never_cancelled = std.atomic.Value(bool).init(false);
    const no_deadline: std.Io.Clock.Timestamp = .{ .clock = .awake, .raw = .fromNanoseconds(std.math.maxInt(i96)) };
    var reused = false;
    return job.waitForOpen(uri, options, no_deadline, &never_cancelled, &reused);
}

/// The error behind a failed read of a response body. The body reader keeps
/// an error of its own only for broken chunk framing; a failed read on the
/// connection, such as one its deadline cancelled, leaves `bodyErr()` null, so
/// it must not be unwrapped as `std.http.Client.fetch` does
/// (https://codeberg.org/ziglang/zig/issues/36296).
/// Only call after `error.ReadFailed` from `response.reader` (and after any
/// decompressor error has been checked).
fn bodyReadError(response: *const std.http.Client.Response) anyerror {
    if (response.bodyErr()) |err| return err;
    if (response.request.connection) |connection| {
        if (connectionReadError(connection)) |err| return err;
    }
    return error.ReadFailed;
}

const OAuthFetchResult = struct {
    status: std.http.Status,
    dpop_nonce: ?[]u8 = null,
    date_header: ?[]u8 = null,

    pub fn deinit(self: *OAuthFetchResult, alloc: std.mem.Allocator) void {
        if (self.dpop_nonce) |nonce| secret.zeroAndFree(alloc, nonce);
        if (self.date_header) |date| alloc.free(date);
        self.* = .{ .status = .internal_server_error };
    }
};

/// `std.http.Client.fetch` with the connection opened by `openRequestOnJob`,
/// for an operation that `runBoundedHttpOperation` runs. Redirects are not
/// followed: `options.redirect_behavior` must be `.unhandled`, and the
/// caller gets the 3xx status. A plain body shorter than its Content-Length is `error.HttpBodyCutOff`.
pub fn fetchWholeBodyOnOpenJob(options: std.http.Client.FetchOptions) !std.http.Client.FetchResult {
    std.debug.assert(options.redirect_behavior == .unhandled);
    var opened = try openRequestOnJob(fetchMethod(options), try fetchUri(options), fetchRequestOptions(options));
    defer opened.deinit();
    return fetchOnRequest(&opened.request, options, true);
}

/// Open-job fetch for OAuth requests that also copies `DPoP-Nonce` and `Date`
/// response headers when present. It does not check the body against
/// Content-Length. Caller owns the returned slices and releases them with
/// `OAuthFetchResult.deinit`.
/// `send_gate`, when given, is claimed before the first byte is written: a
/// cancel that won the gate first ends the call with `error.Cancelled`.
pub fn fetchOnOpenJobWithResponseHeaders(
    alloc: std.mem.Allocator,
    send_gate: ?*oauth_transport.SendGate,
    options: std.http.Client.FetchOptions,
) !OAuthFetchResult {
    std.debug.assert(options.redirect_behavior == .unhandled);
    var opened = try openRequestOnJob(fetchMethod(options), try fetchUri(options), fetchRequestOptions(options));
    defer opened.deinit();

    const req = &opened.request;
    if (send_gate) |gate| try gate.beginSend();
    try sendFetchRequest(req, options);
    var response = try req.receiveHead(&.{});

    // Read headers before reading the body, which reuses the head's buffer.
    var dpop_nonce: ?[]u8 = null;
    errdefer if (dpop_nonce) |nonce| secret.zeroAndFree(alloc, nonce);
    var date_header: ?[]u8 = null;
    errdefer if (date_header) |date| alloc.free(date);

    var header_it = response.head.iterateHeaders();
    while (header_it.next()) |header| {
        const trimmed = std.mem.trim(u8, header.value, " \t\r\n");
        if (trimmed.len == 0) continue;
        if (std.ascii.eqlIgnoreCase(header.name, "dpop-nonce")) {
            if (dpop_nonce) |prev| secret.zeroAndFree(alloc, prev);
            dpop_nonce = try alloc.dupe(u8, trimmed);
        } else if (std.ascii.eqlIgnoreCase(header.name, "date")) {
            if (date_header) |prev| alloc.free(prev);
            date_header = try alloc.dupe(u8, trimmed);
        }
    }

    try readFetchResponseBody(&response, req.client.allocator, options, false);
    return .{
        .status = response.head.status,
        .dpop_nonce = dpop_nonce,
        .date_header = date_header,
    };
}

fn fetchMethod(options: std.http.Client.FetchOptions) std.http.Method {
    return options.method orelse if (options.payload != null) .POST else .GET;
}

fn fetchUri(options: std.http.Client.FetchOptions) !std.Uri {
    return switch (options.location) {
        .url => |url| try std.Uri.parse(url),
        .uri => |uri| uri,
    };
}

fn fetchRequestOptions(options: std.http.Client.FetchOptions) std.http.Client.RequestOptions {
    return .{
        .redirect_behavior = .unhandled,
        .headers = options.headers,
        .extra_headers = options.extra_headers,
        .privileged_headers = options.privileged_headers,
        .keep_alive = options.keep_alive,
    };
}

fn sendFetchRequest(req: *std.http.Client.Request, options: std.http.Client.FetchOptions) !void {
    if (options.payload) |payload| {
        req.transfer_encoding = .{ .content_length = payload.len };
        var body = try req.sendBodyUnflushed(&.{});
        try body.writer.writeAll(payload);
        try body.end();
        try req.connection.?.flush();
    } else {
        try req.sendBodiless();
    }
}

/// Sends an opened request and reads its answer as `std.http.Client.fetch`
/// does, except that a failed body read returns `bodyReadError`.
fn fetchOnRequest(req: *std.http.Client.Request, options: std.http.Client.FetchOptions, require_whole_body: bool) !std.http.Client.FetchResult {
    try sendFetchRequest(req, options);
    var response = try req.receiveHead(&.{});
    try readFetchResponseBody(&response, req.client.allocator, options, require_whole_body);
    return .{ .status = response.head.status };
}

fn readFetchResponseBody(
    response: *std.http.Client.Response,
    client_alloc: std.mem.Allocator,
    options: std.http.Client.FetchOptions,
    require_whole_body: bool,
) !void {
    const response_writer = options.response_writer orelse {
        _ = response.reader(&.{}).discardRemaining() catch |err| switch (err) {
            error.ReadFailed => return bodyReadError(response),
        };
        return;
    };

    const decompress_buffer: []u8 = switch (response.head.content_encoding) {
        .identity => &.{},
        .zstd => options.decompress_buffer orelse try client_alloc.alloc(u8, zstd_decompress_buffer_bytes),
        .deflate, .gzip => options.decompress_buffer orelse try client_alloc.alloc(u8, std.compress.flate.max_window_len),
        .compress => return error.UnsupportedCompressionMethod,
    };
    defer if (options.decompress_buffer == null) client_alloc.free(decompress_buffer);

    // A token answer, or a refusal that quotes the key, passes through it.
    var small_transfer_buffer: [64]u8 = undefined;
    defer std.crypto.secureZero(u8, &small_transfer_buffer);
    const zstd_transfer_buffer: ?[]u8 = if (response.head.content_encoding == .zstd) try client_alloc.alloc(u8, zstd_transfer_buffer_bytes) else null;
    defer if (zstd_transfer_buffer) |buffer| client_alloc.free(buffer);
    const transfer_buffer: []u8 = zstd_transfer_buffer orelse &small_transfer_buffer;
    var decompress: http_decompress.Decompress = undefined;
    const encoding = response.head.content_encoding;
    const raw_reader = response.reader(transfer_buffer);
    const reader = http_decompress.Decompress.init(&decompress, raw_reader, decompress_buffer, encoding);
    const body_len = reader.streamRemaining(response_writer) catch |err| switch (err) {
        error.ReadFailed => {
            if (decompressError(encoding, &decompress)) |decoded| return decoded;
            return bodyReadError(response);
        },
        else => |e| return e,
    };
    if (require_whole_body and plainBodyCutOff(response, body_len)) return error.HttpBodyCutOff;
}

/// True when a plain 200 body is shorter than its Content-Length. The std
/// reader ends a short body quietly, so the caller counts the bytes it read.
/// Chunked framing wins over Content-Length (RFC 9112 6.3), an error status
/// keeps its own category, and a compressed body is checked by its decoder.
fn plainBodyCutOff(response: *const std.http.Client.Response, body_len: usize) bool {
    const head = &response.head;
    if (head.status != .ok or head.transfer_encoding != .none or head.content_encoding != .identity) return false;
    const expected = head.content_length orelse return false;
    return body_len < expected;
}

/// The decoder's own error. ReadFailed means the input read failed, and an
/// identity body with no length leaves decompress unset.
fn decompressError(content_encoding: std.http.ContentEncoding, decompress: *const http_decompress.Decompress) ?anyerror {
    if (content_encoding == .identity) return null;
    const err = decompress.decoderErr();
    if (err) |decoder_error| {
        if (decoder_error == error.ReadFailed) return null;
    }
    return err;
}

/// Watches one provider request on its connection with the lifecycle the
/// gateway path uses: cancellation, the caller deadline, the response-head
/// wait, and, once the head commits, a response body that stops sending.
/// Call `armHead` before waiting for the head, `commitHead` when it arrives,
/// read the body through an `sse.Reader` given `progress`, pass a failed read
/// to `failure`, and call `finish` after a complete response.
pub const ConnectionWatch = struct {
    done: std.Io.Event = .unset,
    watcher: ?std.Io.Future(bool) = null,
    /// Borrowed on the owning thread only (never touched by the watcher task);
    /// marked closing in `stop()` when the watcher shut down its socket.
    http_connection: ?*std.http.Client.Connection = null,
    state: ConnectedRequestWatch,

    pub fn init(timing: ResponseHeadTiming) ConnectionWatch {
        return .{ .state = .init(timing) };
    }

    /// The body stall window for a request. An agent stream, which has no
    /// caller deadline, gets the gateway's agent window; a caller deadline
    /// already bounds the whole request, so it gets none.
    pub fn bodyStallTimeoutMs(deadline: ?std.Io.Clock.Timestamp) i64 {
        if (deadline != null) return std.math.maxInt(i64);
        if (builtin.is_test) {
            if (test_body_stall_timeout_ms) |ms| return ms;
        }
        return agent_stream_stall_timeout_ms;
    }

    pub fn start(self: *ConnectionWatch, cancel: *std.atomic.Value(bool), deadline: ?std.Io.Clock.Timestamp, connection: std.Io.net.Stream) !void {
        self.done.reset();
        self.watcher = try spawn_gateway_cancel_watcher(&self.done, cancel, deadline, &self.state, connection);
    }

    /// Watches `connection`'s socket and marks `connection.closing = true` in
    /// `stop()` if the watcher shut it down.
    pub fn startConnection(self: *ConnectionWatch, cancel: *std.atomic.Value(bool), deadline: ?std.Io.Clock.Timestamp, connection: *std.http.Client.Connection) !void {
        self.http_connection = connection;
        errdefer self.http_connection = null;
        try self.start(cancel, deadline, connection.stream_writer.stream);
    }

    /// Starts the response-head wait. An error names the cause that already
    /// ended the request.
    pub fn armHead(self: *ConnectionWatch) ?anyerror {
        return self.state.arm_response_head();
    }

    /// Records the head and starts timing body silence.
    pub fn commitHead(self: *ConnectionWatch) ?anyerror {
        return self.state.commit_response_head();
    }

    /// Progress hook for the body's `sse.Reader`. Borrows `self`.
    pub fn progress(self: *ConnectionWatch) sse.Progress {
        return self.state.progress();
    }

    /// The error to report for a failed read: the watch's own cause, such as
    /// `error.Timeout` or `error.StreamStalled`, when it closed the
    /// connection, otherwise `err`.
    pub fn failure(self: *ConnectionWatch, err: anyerror) anyerror {
        return self.state.finish_error(err);
    }

    /// Ends the watch after a complete response. Returns the watch's cause
    /// when it closed the connection first.
    pub fn finish(self: *ConnectionWatch) ?anyerror {
        return self.state.finish();
    }

    pub fn stop(self: *ConnectionWatch) void {
        self.done.set(io_mod.getIo());
        const shut_down = if (self.watcher) |*watcher| watcher.await(io_mod.getIo()) else false;
        self.watcher = null;
        if (shut_down) {
            if (self.http_connection) |conn| conn.closing = true;
        }
        self.http_connection = null;
    }
};

/// Tests shorten the agent body stall window.
pub var test_body_stall_timeout_ms: ?i64 = null;

/// Accepts one connection and sends `events` SSE data events `gap_ms` apart.
/// Then it closes the connection when `close` is set, or holds it open
/// without sending another byte until the test stops it.
const SilentBodyServer = struct {
    io_backend: std.Io.Threaded = .init_single_threaded,
    server: std.Io.net.Server,
    events: usize,
    gap_ms: u64,
    close: bool,
    thread: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),
    accepting: std.Io.Event = .unset,
    stop_event: std.Io.Event = .unset,

    fn start(self: *SilentBodyServer) !void {
        var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        self.server = try address.listen(self.io_backend.io(), .{ .reuse_address = true });
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn stop(self: *SilentBodyServer) void {
        self.stopping.store(true, .seq_cst);
        self.stop_event.set(io_mod.getIo());
        if (self.thread) |thread| thread.join();
        self.server.deinit(self.io_backend.io());
    }

    fn sleepMs(ms: u64) void {
        var sleep_io: std.Io.Threaded = .init_single_threaded;
        sleep_io.io().sleep(.fromMilliseconds(@intCast(ms)), .real) catch {};
    }

    fn run(self: *SilentBodyServer) void {
        const zio = self.io_backend.io();
        self.accepting.set(io_mod.getIo());
        var stream = (testing_listener.acceptUnlessStopping(&self.server, zio, &self.stopping) catch return) orelse return;
        defer stream.close(zio);
        var buffer: [64]u8 = undefined;
        var writer = stream.writer(zio, &buffer);
        for (0..self.events) |index| {
            if (index > 0) sleepMs(self.gap_ms);
            if (self.stopping.load(.seq_cst)) return;
            writer.interface.writeAll("data: x\n\n") catch return;
            writer.interface.flush() catch return;
        }
        if (self.close) return;
        self.stop_event.waitUncancelable(io_mod.getIo());
    }
};

const WatchedBody = struct { err: ?anyerror, events: usize, elapsed_ms: i64 };

fn cancelAfterMs(cancel: *std.atomic.Value(bool), ms: u64) void {
    SilentBodyServer.sleepMs(ms);
    cancel.store(true, .seq_cst);
}

/// Reads the server's body as an agent stream would, through a
/// `ConnectionWatch` with no caller deadline.
fn readWatchedBody(server: *SilentBodyServer, cancel_after_ms: ?u64) !WatchedBody {
    const zio = io_mod.getIo();
    const address = std.Io.net.IpAddress{ .ip4 = .loopback(server.server.socket.address.getPort()) };
    var stream = try address.connect(zio, .{ .mode = .stream });
    defer stream.close(zio);
    var cancel = std.atomic.Value(bool).init(false);
    var watch: ConnectionWatch = .init(.{ .patient = true, .stall_timeout_ms = ConnectionWatch.bodyStallTimeoutMs(null) });
    defer watch.stop();
    try watch.start(&cancel, null, stream);
    if (watch.armHead()) |err| return err;
    if (watch.commitHead()) |err| return err;
    const canceller = if (cancel_after_ms) |ms| try std.Thread.spawn(.{}, cancelAfterMs, .{ &cancel, ms }) else null;
    defer if (canceller) |thread| thread.join();
    var socket_buffer: [64]u8 = undefined;
    var socket_reader = stream.reader(zio, &socket_buffer);
    var events = sse.Reader{ .max_event_bytes = 64, .progress = watch.progress() };
    defer events.deinit(std.testing.allocator);
    const started = std.Io.Clock.Timestamp.now(zio, .awake);
    var count: usize = 0;
    const err: ?anyerror = while (true) {
        const event = events.next(std.testing.allocator, &socket_reader.interface, &cancel) catch |err| break watch.failure(err);
        if (event == null) break watch.finish();
        count += 1;
    };
    return .{ .err = err, .events = count, .elapsed_ms = @intCast(started.durationTo(std.Io.Clock.Timestamp.now(zio, .awake)).raw.toMilliseconds()) };
}

test "the silent body server stops when no client connects" {
    var server: SilentBodyServer = .{ .server = undefined, .events = 1, .gap_ms = 0, .close = false };
    try server.start();
    defer server.stop();
    // Stop it once its thread is waiting for the client that never comes; a
    // plain test is never cancelled, and a timeout fails the `isSet` check.
    server.accepting.waitTimeout(io_mod.getIo(), test_open_wait_limit) catch {};
    try std.testing.expect(server.accepting.isSet());
}

test "connection watch closes a body that stops sending as stalled" {
    test_body_stall_timeout_ms = 80;
    defer test_body_stall_timeout_ms = null;
    var server: SilentBodyServer = .{ .server = undefined, .events = 1, .gap_ms = 0, .close = false };
    try server.start();
    defer server.stop();
    const body = try readWatchedBody(&server, null);
    try std.testing.expectEqual(@as(?anyerror, error.StreamStalled), body.err);
    try std.testing.expectEqual(@as(usize, 1), body.events);
    try std.testing.expect(body.elapsed_ms >= 70 and body.elapsed_ms < 2_000);
}

test "gateway cancel watcher wakes when done is set without finishing its poll" {
    const zio = io_mod.getIo();
    test_cancel_watcher_poll_ms = 5000;
    defer test_cancel_watcher_poll_ms = null;
    defer test_cancel_watcher_waiting = null;

    var listen_address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try listen_address.listen(zio, .{ .reuse_address = true });
    defer server.deinit(zio);
    const connect_address = std.Io.net.IpAddress{ .ip4 = .loopback(server.socket.address.getPort()) };
    const stream = try connect_address.connect(zio, .{ .mode = .stream });
    defer stream.close(zio);

    var done: std.Io.Event = .unset;
    var cancel = std.atomic.Value(bool).init(false);
    var watcher_waiting: std.Io.Event = .unset;
    test_cancel_watcher_waiting = &watcher_waiting;
    var watcher = try spawn_gateway_cancel_watcher(&done, &cancel, null, null, stream);
    // The test itself is never cancelled, and a timeout leaves the check
    // below to fail after the watcher is stopped.
    watcher_waiting.waitTimeout(zio, test_open_wait_limit) catch {};
    const started_ms = io_mod.milliTimestamp();
    done.set(zio);
    try std.testing.expect(!watcher.await(zio));
    try std.testing.expect(watcher_waiting.isSet());
    try std.testing.expect(io_mod.milliTimestamp() - started_ms < 1000);
}

test "connection watch never cuts a body whose events arrive inside the window" {
    test_body_stall_timeout_ms = 1_000;
    defer test_body_stall_timeout_ms = null;
    // 75 events 20 ms apart outlast the window by half, while each gap stays
    // far inside it so a slow scheduler cannot stretch one into a stall.
    var server: SilentBodyServer = .{ .server = undefined, .events = 75, .gap_ms = 20, .close = true };
    try server.start();
    defer server.stop();
    const body = try readWatchedBody(&server, null);
    try std.testing.expectEqual(@as(?anyerror, null), body.err);
    try std.testing.expectEqual(@as(usize, 75), body.events);
    try std.testing.expect(body.elapsed_ms > 1_000);
}

test "cancelling a request wins over its body stall window" {
    test_body_stall_timeout_ms = 5_000;
    defer test_body_stall_timeout_ms = null;
    var server: SilentBodyServer = .{ .server = undefined, .events = 1, .gap_ms = 0, .close = false };
    try server.start();
    defer server.stop();
    const body = try readWatchedBody(&server, 30);
    try std.testing.expectEqual(@as(?anyerror, error.Cancelled), body.err);
    try std.testing.expect(body.elapsed_ms < 2_000);
}

test "connection watch deadline wins Timeout over a failed read" {
    var server: SilentBodyServer = .{ .server = undefined, .events = 0, .gap_ms = 0, .close = false };
    try server.start();
    defer server.stop();
    const zio = io_mod.getIo();
    const address = std.Io.net.IpAddress{ .ip4 = .loopback(server.server.socket.address.getPort()) };
    var stream = try address.connect(zio, .{ .mode = .stream });
    defer stream.close(zio);

    var cancel = std.atomic.Value(bool).init(false);
    var watch: ConnectionWatch = .init(.{ .patient = true, .stall_timeout_ms = std.math.maxInt(i64) });
    const deadline = std.Io.Clock.Timestamp.fromNow(zio, .{ .clock = .awake, .raw = .fromMilliseconds(20) });
    try watch.start(&cancel, deadline, stream);
    defer watch.stop();

    var buf: [16]u8 = undefined;
    var reader = stream.reader(zio, &buf);
    const err = if (reader.interface.takeByte()) |_| error.TestUnexpectedByte else |read_err| watch.failure(read_err);
    try std.testing.expectEqual(error.Timeout, err);
}

test "the local address watch keeps a live connection's own address" {
    if (comptime !local_address.supported) return error.SkipZigTest;
    var server: SilentBodyServer = .{ .server = undefined, .events = 0, .gap_ms = 0, .close = false };
    try server.start();
    defer server.stop();
    const zio = io_mod.getIo();
    const address = std.Io.net.IpAddress{ .ip4 = .loopback(server.server.socket.address.getPort()) };
    var stream = try address.connect(zio, .{ .mode = .stream });
    defer stream.close(zio);

    const now = std.Io.Clock.Timestamp.now(zio, .awake);
    var watch = LocalAddressWatch.init(stream.socket.handle, now);
    try std.testing.expect(watch.address != null);
    // The first check waits out the interval.
    try std.testing.expect(!watch.gone(now));
    try std.testing.expect(!watch.gone(LocalAddressWatch.later(now)));
}

test "a request whose local address leaves the machine fails at once as a lost connection" {
    if (comptime !local_address.supported) return error.SkipZigTest;
    local_address.test_missing = true;
    defer local_address.test_missing = false;
    var server: SilentBodyServer = .{ .server = undefined, .events = 0, .gap_ms = 0, .close = false };
    try server.start();
    defer server.stop();
    const zio = io_mod.getIo();
    const address = std.Io.net.IpAddress{ .ip4 = .loopback(server.server.socket.address.getPort()) };
    var stream = try address.connect(zio, .{ .mode = .stream });
    defer stream.close(zio);

    // A model that thinks sends no headers, so the request waits on its head
    // with nothing to time it out.
    var cancel = std.atomic.Value(bool).init(false);
    var watch: ConnectionWatch = .init(.{ .patient = true, .stall_timeout_ms = ConnectionWatch.bodyStallTimeoutMs(null) });
    defer watch.stop();
    try watch.start(&cancel, null, stream);
    if (watch.armHead()) |err| return err;
    // If the watch ever misses the address, Esc ends the read instead of
    // hanging the test.
    const canceller = try std.Thread.spawn(.{}, cancelAfterMs, .{ &cancel, 4_000 });
    defer canceller.join();
    const started = std.Io.Clock.Timestamp.now(zio, .awake);
    var socket_buffer: [64]u8 = undefined;
    var socket_reader = stream.reader(zio, &socket_buffer);
    const err = if (socket_reader.interface.takeByte()) |_| error.TestUnexpectedByte else |read_err| watch.failure(read_err);
    const elapsed_ms = started.durationTo(std.Io.Clock.Timestamp.now(zio, .awake)).raw.toMilliseconds();

    try std.testing.expectEqual(error.LocalAddressGone, err);
    try std.testing.expect(elapsed_ms < 3_000);
    const evidence = networkFailureEvidence(err, .possibly_sent) orelse return error.TestExpectedNetworkFailureEvidence;
    try std.testing.expectEqual(agent_stream_provider.NetworkFailureCause.transport_interrupted, evidence.cause);
}

/// TCP keepalive for every watched connection. The gateway sends nothing while
/// a model thinks, so silence alone cannot tell a thinking model from a
/// connection whose server end is gone, and the stall window waits one
/// hour. A live peer's kernel answers keepalive probes, so they leave a
/// thinking model alone and turn a dead connection into a failed read: a reset
/// at the first probe after the network returns, or `ConnectionTimedOut` once
/// every probe goes unanswered. Both are retried like any dropped stream.
/// Keepalive runs only while no sent data waits for an acknowledgment, so the
/// same budget also caps how long sent data may go unacknowledged.
const dead_peer_probe = struct {
    /// Silence before the first probe.
    const idle_s: c_int = 10;
    /// Time between probes, and the longest a reset waits after the network
    /// returns.
    const interval_s: c_int = 3;
    /// Unanswered probes before the read fails: 10 s + 3 x 3 s = 19 s.
    const count: c_int = 3;
    /// Sent data unacknowledged this long drops the connection. Linux also
    /// counts data that a peer's full receive window holds back.
    const unacked_s: c_int = idle_s + interval_s * count;
};

const SocketOption = struct { level: i32, name: u32, value: c_int };

/// The socket options that turn on dead-peer probes for the target OS. Other
/// targets get none and keep only the stall window.
const dead_peer_probe_options: []const SocketOption = switch (builtin.target.os.tag) {
    .macos => &.{
        .{ .level = std.posix.SOL.SOCKET, .name = std.posix.SO.KEEPALIVE, .value = 1 },
        .{ .level = std.posix.IPPROTO.TCP, .name = std.posix.TCP.KEEPALIVE, .value = dead_peer_probe.idle_s },
        .{ .level = std.posix.IPPROTO.TCP, .name = std.posix.TCP.KEEPINTVL, .value = dead_peer_probe.interval_s },
        .{ .level = std.posix.IPPROTO.TCP, .name = std.posix.TCP.KEEPCNT, .value = dead_peer_probe.count },
        .{ .level = std.posix.IPPROTO.TCP, .name = std.posix.TCP.RXT_CONNDROPTIME, .value = dead_peer_probe.unacked_s },
    },
    .linux => &.{
        .{ .level = std.posix.SOL.SOCKET, .name = std.posix.SO.KEEPALIVE, .value = 1 },
        .{ .level = std.posix.IPPROTO.TCP, .name = std.posix.TCP.KEEPIDLE, .value = dead_peer_probe.idle_s },
        .{ .level = std.posix.IPPROTO.TCP, .name = std.posix.TCP.KEEPINTVL, .value = dead_peer_probe.interval_s },
        .{ .level = std.posix.IPPROTO.TCP, .name = std.posix.TCP.KEEPCNT, .value = dead_peer_probe.count },
        .{ .level = std.posix.IPPROTO.TCP, .name = std.posix.TCP.USER_TIMEOUT, .value = dead_peer_probe.unacked_s * std.time.ms_per_s },
    },
    else => &.{},
};

const DeadPeerProbeRefusal = struct { name: u32, errno: std.posix.E };

fn applySocketOptions(options: []const SocketOption, handle: std.posix.socket_t) ?DeadPeerProbeRefusal {
    for (options) |option| {
        const value: c_int = option.value;
        const bytes = std.mem.asBytes(&value);
        while (true) switch (std.posix.errno(std.posix.system.setsockopt(
            handle,
            option.level,
            option.name,
            bytes.ptr,
            @intCast(bytes.len),
        ))) {
            .SUCCESS => break,
            .INTR => continue,
            else => |errno| return .{ .name = option.name, .errno = errno },
        };
    }
    return null;
}

/// Applies `dead_peer_probe_options` to a socket. Returns the first option the
/// kernel refused, or null; after a refusal the connection keeps only the
/// stall window, as before. Calls the system directly because
/// `std.posix.setsockopt` treats `EINVAL` as unreachable, and macOS returns
/// `EINVAL` for a socket whose peer already reset it.
fn enableDeadPeerProbes(handle: std.posix.socket_t) ?DeadPeerProbeRefusal {
    return applySocketOptions(dead_peer_probe_options, handle);
}

/// On macOS XNU, `tcp_timer.c` checks `idle_time >= TCP_CONN_KEEPIDLE +
/// TCP_CONN_MAXIDLE` before sending a probe, so `TCP_KEEPCNT` must cover the
/// socket's already-elapsed idle time plus at least 3 new probes.
fn macosTightenedKeepCnt(elapsed_idle_s: u32) c_int {
    return @intCast(@min(@divCeil(elapsed_idle_s, 2) + 3, 127));
}

/// Applies tightened keepalive probes to an already-open socket after a route
/// or wake change when the local address remained valid. On macOS, skips
/// tightening once `elapsed_idle_s > 240` so XNU cannot drop a live quiet
/// connection without probing.
fn tightenDeadPeerProbes(handle: std.posix.socket_t, elapsed_idle_s: u32) ?DeadPeerProbeRefusal {
    return switch (comptime builtin.target.os.tag) {
        .macos => blk: {
            if (elapsed_idle_s > 240) break :blk null;
            const options = [_]SocketOption{
                .{ .level = std.posix.SOL.SOCKET, .name = std.posix.SO.KEEPALIVE, .value = 1 },
                .{ .level = std.posix.IPPROTO.TCP, .name = std.posix.TCP.KEEPALIVE, .value = 1 },
                .{ .level = std.posix.IPPROTO.TCP, .name = std.posix.TCP.KEEPINTVL, .value = 2 },
                .{ .level = std.posix.IPPROTO.TCP, .name = std.posix.TCP.KEEPCNT, .value = macosTightenedKeepCnt(elapsed_idle_s) },
                .{ .level = std.posix.IPPROTO.TCP, .name = std.posix.TCP.RXT_CONNDROPTIME, .value = 10 },
            };
            break :blk applySocketOptions(&options, handle);
        },
        .linux => blk: {
            const options = [_]SocketOption{
                .{ .level = std.posix.SOL.SOCKET, .name = std.posix.SO.KEEPALIVE, .value = 1 },
                .{ .level = std.posix.IPPROTO.TCP, .name = std.posix.TCP.KEEPIDLE, .value = 1 },
                .{ .level = std.posix.IPPROTO.TCP, .name = std.posix.TCP.KEEPINTVL, .value = 2 },
                .{ .level = std.posix.IPPROTO.TCP, .name = std.posix.TCP.KEEPCNT, .value = 3 },
                .{ .level = std.posix.IPPROTO.TCP, .name = std.posix.TCP.USER_TIMEOUT, .value = 10_000 },
            };
            break :blk applySocketOptions(&options, handle);
        },
        else => null,
    };
}

test "dead-peer probes report a dead connection long before the stall window" {
    const bound_ms = (dead_peer_probe.idle_s + dead_peer_probe.interval_s * dead_peer_probe.count) * std.time.ms_per_s;
    try std.testing.expect(bound_ms < agent_stream_stall_timeout_ms);
}

test "a watched model connection probes for a dead peer" {
    if (dead_peer_probe_options.len == 0) return error.SkipZigTest;
    var server: SilentBodyServer = .{ .server = undefined, .events = 0, .gap_ms = 0, .close = false };
    try server.start();
    defer server.stop();
    const zio = io_mod.getIo();
    const address = std.Io.net.IpAddress{ .ip4 = .loopback(server.server.socket.address.getPort()) };
    var stream = try address.connect(zio, .{ .mode = .stream });
    defer stream.close(zio);
    var cancel = std.atomic.Value(bool).init(false);
    var watch: ConnectionWatch = .init(.{ .patient = true, .stall_timeout_ms = ConnectionWatch.bodyStallTimeoutMs(null) });
    defer watch.stop();
    try watch.start(&cancel, null, stream);
    inline for (dead_peer_probe_options) |option| {
        errdefer std.debug.print("failed case: level {d}, option {d}\n", .{ option.level, option.name });
        var value: c_int = 0;
        var len: std.posix.socklen_t = @sizeOf(c_int);
        try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(std.posix.system.getsockopt(
            stream.socket.handle,
            option.level,
            option.name,
            std.mem.asBytes(&value).ptr,
            &len,
        )));
        // BSD reports a set flag as its bit, not as 1.
        if (option.value == 1) try std.testing.expect(value != 0) else try std.testing.expectEqual(option.value, value);
    }
}

test "dead-peer probes also drop data the peer never acknowledges" {
    const expected: SocketOption = switch (builtin.target.os.tag) {
        .macos => .{ .level = std.posix.IPPROTO.TCP, .name = std.posix.TCP.RXT_CONNDROPTIME, .value = dead_peer_probe.unacked_s },
        .linux => .{ .level = std.posix.IPPROTO.TCP, .name = std.posix.TCP.USER_TIMEOUT, .value = dead_peer_probe.unacked_s * std.time.ms_per_s },
        else => return error.SkipZigTest,
    };
    for (dead_peer_probe_options) |option| {
        if (option.level == expected.level and option.name == expected.name) return std.testing.expectEqual(expected.value, option.value);
    }
    return error.TestExpectedUnackedDataLimit;
}

test "a refused probe option is reported instead of failing the request" {
    if (dead_peer_probe_options.len == 0) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "not-a-socket", .{});
    defer file.close(std.testing.io);
    const refusal = enableDeadPeerProbes(file.handle) orelse return error.TestExpectedRefusal;
    try std.testing.expectEqual(std.posix.E.NOTSOCK, refusal.errno);
}

/// Starts the watch of one connected request as an Io task. Its owner sets
/// `done` when the request ends and then awaits the task (RULES D7), which reuses
/// a worker of the process Io instead of starting a thread each request.
/// The watch runs while its owner reads, so unlike the other turn tasks it
/// cannot run inline in a single-threaded build, where `concurrent` fails at
/// run time. No such build sends a request on a socket, and the refusal keeps
/// that true at build time, as `std.Thread.spawn` did here before.
fn spawn_gateway_cancel_watcher(
    done: *std.Io.Event,
    cancel_flag: *std.atomic.Value(bool),
    deadline: ?std.Io.Clock.Timestamp,
    connected_watch: ?*ConnectedRequestWatch,
    stream: std.Io.net.Stream,
) !std.Io.Future(bool) {
    // `zig build check-single-threaded-watcher` checks this refusal.
    if (comptime builtin.single_threaded) {
        @compileError("a gateway request's watcher runs beside the request, so a single-threaded build cannot send one");
    }
    if (builtin.is_test) {
        if (test_cancel_watcher_spawn_error) |err| return err;
    }
    if (enableDeadPeerProbes(stream.socket.handle)) |refusal| {
        debug_trace.logf("gateway", "event=dead_peer_probe_unavailable option={d} errno={d}", .{ refusal.name, @backingInt(refusal.errno) });
    }
    return io_mod.getIo().concurrent(GatewayCancelWatcher.run, .{
        done,
        cancel_flag,
        deadline,
        connected_watch,
        stream,
    });
}

test "connected request watch keeps the first terminal winner" {
    var cancelled = ConnectedRequestWatch.init(.{});
    try std.testing.expect(cancelled.win(.cancelled));
    try std.testing.expect(!cancelled.win_response_head_timeout());
    try std.testing.expectEqual(error.Cancelled, cancelled.finish().?);

    var ordinary = ConnectedRequestWatch.init(.{});
    try std.testing.expect(ordinary.finish() == null);
    try std.testing.expect(!ordinary.win(.cancelled));
}

test "connected request watch disarms timeout at response head" {
    var watch = ConnectedRequestWatch.init(.{ .timeout_ms = 1 });
    try std.testing.expect(watch.arm_response_head() == null);
    try std.testing.expect(watch.commit_response_head() == null);
    try std.testing.expect(!watch.win_response_head_timeout());
    try std.testing.expect(watch.finish() == null);
}

test "stream stall watchdog fires with production clocks" {
    var watch = ConnectedRequestWatch.init(.{ .stall_timeout_ms = 50 });
    // t0 precedes the progress mark, so elapsed never exceeds the synthetic
    // gap regardless of millisecond-boundary rounding.
    const t0 = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    try std.testing.expect(watch.arm_response_head() == null);
    try std.testing.expect(watch.commit_response_head() == null);
    const before_expiry = std.Io.Clock.Timestamp{
        .clock = .awake,
        .raw = t0.raw.addDuration(.fromMilliseconds(1)),
    };
    try std.testing.expect(!watch.stream_stall_expired(before_expiry));
    const past_expiry = std.Io.Clock.Timestamp{
        .clock = .awake,
        .raw = t0.raw.addDuration(.fromMilliseconds(100)),
    };
    try std.testing.expect(watch.stream_stall_expired(past_expiry));
    try std.testing.expect(watch.win_stall_timeout());
    try std.testing.expectEqual(error.StreamStalled, watch.finish().?);
}

test "production agent stall window keeps a silent stream open past ten minutes and stalls at one hour" {
    const zio = io_mod.getIo();
    var watch = ConnectedRequestWatch.init(.{
        .patient = true,
        .stall_timeout_ms = ConnectionWatch.bodyStallTimeoutMs(null),
    });
    try std.testing.expect(watch.arm_response_head() == null);
    const t_before = std.Io.Clock.Timestamp.now(zio, .awake);
    try std.testing.expect(watch.commit_response_head() == null);
    const t_after = std.Io.Clock.Timestamp.now(zio, .awake);

    const at_ten_minutes = std.Io.Clock.Timestamp{
        .clock = .awake,
        .raw = t_after.raw.addDuration(.fromMilliseconds(600_000)),
    };
    const just_before_one_hour = std.Io.Clock.Timestamp{
        .clock = .awake,
        .raw = t_before.raw.addDuration(.fromMilliseconds(3_599_999)),
    };
    const at_one_hour = std.Io.Clock.Timestamp{
        .clock = .awake,
        .raw = t_after.raw.addDuration(.fromMilliseconds(3_600_000)),
    };
    try std.testing.expect(!watch.stream_stall_expired(at_ten_minutes));
    try std.testing.expect(!watch.stream_stall_expired(just_before_one_hour));
    try std.testing.expect(watch.stream_stall_expired(at_one_hour));
    try std.testing.expect(watch.win_stall_timeout());
    try std.testing.expectEqual(error.StreamStalled, watch.finish().?);
}

test "production response head wait accepts slow headers and still expires" {
    var watch = ConnectedRequestWatch.init(.{});
    try std.testing.expect(watch.arm_response_head() == null);
    const now = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    const slow_headers = std.Io.Clock.Timestamp{
        .clock = .awake,
        .raw = now.raw.addDuration(.fromSeconds(36)),
    };
    try std.testing.expect(!watch.response_head_expired(slow_headers));
    try std.testing.expect(watch.response_head_expired(watch.response_head_deadline));
    try std.testing.expect(watch.commit_response_head() == null);
    try std.testing.expect(!watch.response_head_expired(watch.response_head_deadline));
    try std.testing.expect(watch.finish() == null);
}

fn resolveE2eGatewayUrl(env_name: []const u8, default_url: []const u8) ![]const u8 {
    const selected = try selectE2eGatewayUrl(io_mod.getenv(env_name), default_url);
    if (gateway_endpoint.requestFile() != null and !std.mem.eql(u8, selected, default_url)) return error.GatewayEndpointAddressConflict;
    return selected;
}

/// A refused endpoint must not start a connection to the default Gateway.
pub fn resolveChatUrlForWarmup(default_url: []const u8) ?[]const u8 {
    if (gateway_endpoint.current().* == .unusable) return null;
    return resolveE2eGatewayUrl(e2e_gateway_chat_url_env, default_url) catch null;
}

fn selectE2eGatewayUrl(override_url: ?[]const u8, default_url: []const u8) ![]const u8 {
    const override = override_url orelse return default_url;
    if (!isLoopbackHttpUrl(override)) return error.InvalidE2EGatewayUrl;
    return override;
}

pub fn isLoopbackHttpUrl(url: []const u8) bool {
    return switch (gateway_base_url.decide(url)) {
        .accepted => true,
        .unset, .refused => false,
    };
}

const HeaderMatch = struct {
    name: []const u8,
    value: []const u8,
};

/// 429 and the 5xx statuses `types.isRetryableServerStatus` names.
fn isRetryableGatewayStatus(status: std.http.Status) bool {
    return status == .too_many_requests or types.isRetryableServerStatus(@backingInt(status));
}

fn retryDelayNsForResponse(head: std.http.Client.Response.Head, attempt: usize) u64 {
    if (retryAfterDelayNs(head)) |delay_ns| return delay_ns;
    return retryBackoffDelayNs(attempt);
}

fn retryBackoffDelayNs(attempt: usize) u64 {
    const multiplier: u64 = @intCast(attempt + 1);
    return multiplier * gateway_retry_base_delay_ns;
}

fn retryAfterDelayNs(head: std.http.Client.Response.Head) ?u64 {
    const seconds = retryAfterSeconds(head) orelse return null;
    const delay = std.math.mul(u64, seconds, std.time.ns_per_s) catch gateway_retry_after_max_ns;
    return @min(delay, gateway_retry_after_max_ns);
}

/// A response's Retry-After in whole seconds. Only digits count, as RFC 9110
/// delay-seconds are written; a sign, a fraction, or the HTTP-date form
/// reads as none.
pub fn retryAfterSeconds(head: std.http.Client.Response.Head) ?u64 {
    const raw = findHeaderValue(head, "retry-after") orelse return null;
    return parseRetryAfterSeconds(raw);
}

fn parseRetryAfterSeconds(raw: []const u8) ?u64 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    for (trimmed) |byte| if (!std.ascii.isDigit(byte)) return null;
    return std.fmt.parseInt(u64, trimmed, 10) catch std.math.maxInt(u64);
}

test "Retry-After counts only digits" {
    try std.testing.expectEqual(@as(?u64, 5), parseRetryAfterSeconds(" 5 "));
    try std.testing.expectEqual(@as(?u64, 0), parseRetryAfterSeconds("0"));
    try std.testing.expectEqual(@as(?u64, std.math.maxInt(u64)), parseRetryAfterSeconds("99999999999999999999999"));
    for ([_][]const u8{ "", "-5", "+5", "5.0", "5s", "Wed, 21 Oct 2026 07:28:00 GMT" }) |raw| {
        errdefer std.debug.print("failed case: {s}\n", .{raw});
        try std.testing.expectEqual(@as(?u64, null), parseRetryAfterSeconds(raw));
    }
}

fn findHeaderValue(head: std.http.Client.Response.Head, name: []const u8) ?[]const u8 {
    var it = head.iterateHeaders();
    while (it.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
    }
    return null;
}

fn traceResolvedModelHeader(head: std.http.Client.Response.Head, requested_model: []const u8, trace_ctx: debug_trace.TraceContext) bool {
    if (findResolvedModelHeader(head)) |header| {
        traceResolvedModelOnce(requested_model, header.name, header.value, trace_ctx);
        return true;
    }
    return false;
}

fn traceResolvedModelOnce(requested_model: []const u8, source: []const u8, resolved_model: []const u8, trace_ctx: debug_trace.TraceContext) void {
    if (resolved_model_trace_emitted.swap(true, .acq_rel)) return;

    debug_trace.eventf(
        "gateway",
        "resolved_model",
        trace_ctx,
        "requested_model={s} source={s} resolved_model={s}",
        .{ requested_model, source, resolved_model },
    );
}

fn traceResolvedModelMissingOnce(requested_model: []const u8, trace_ctx: debug_trace.TraceContext) void {
    if (resolved_model_trace_emitted.swap(true, .acq_rel)) return;

    debug_trace.eventf(
        "gateway",
        "resolved_model_missing",
        trace_ctx,
        "requested_model={s}",
        .{requested_model},
    );
}

fn findResolvedModelHeader(head: std.http.Client.Response.Head) ?HeaderMatch {
    var it = head.iterateHeaders();
    while (it.next()) |header| {
        if (isResolvedModelHeaderName(header.name)) {
            return .{
                .name = header.name,
                .value = std.mem.trim(u8, header.value, " \t\r\n"),
            };
        }
    }
    return null;
}

fn isResolvedModelHeaderName(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "x-vercel-ai-gateway-model") or
        std.ascii.eqlIgnoreCase(name, "x-vercel-ai-gateway-model-id") or
        std.ascii.eqlIgnoreCase(name, "x-ai-gateway-model") or
        std.ascii.eqlIgnoreCase(name, "ai-gateway-model") or
        std.ascii.eqlIgnoreCase(name, "ai-language-model-id");
}

const StreamedToolInputState = enum {
    open,
    ended,
    finalized,
};

const GatewayReplayBuilder = struct {
    const max_bytes = types.ProviderReplay.max_bytes;
    const Kind = vercel_protocol.ReplayPartKind;
    /// The `custom` parts a later request must send back, by kind: OpenAI's
    /// compaction block. Other custom events, such as Anthropic's
    /// `message_start`, describe the stream and are never replayed.
    const replayed_custom_kinds = [_][]const u8{types.ProviderReplay.openai_compaction_kind};
    const Part = struct {
        kind: Kind,
        id: []u8,
        text: std.ArrayList(u8) = .empty,
        offset: usize = 0,
        length: usize = 0,
        metadata: ?[]u8 = null,
        ended: bool = false,

        fn deinit(self: *Part, alloc: std.mem.Allocator) void {
            alloc.free(self.id);
            self.text.deinit(alloc);
            if (self.metadata) |value| alloc.free(value);
        }
    };

    alloc: std.mem.Allocator,
    parts: std.ArrayList(Part) = .empty,
    retained_bytes: usize = 0,
    /// A reasoning block's text is reply text, as the stream shows it: its
    /// part keeps the span of the content it showed, so a replay sends the
    /// signed block once and not its text again.
    reasoning_is_reply: bool = false,

    fn deinit(self: *GatewayReplayBuilder) void {
        for (self.parts.items) |*part| part.deinit(self.alloc);
        self.parts.deinit(self.alloc);
    }

    fn reserve(self: *GatewayReplayBuilder, bytes: usize) !void {
        if (bytes > max_bytes - self.retained_bytes) return error.ProviderStateTooLarge;
        self.retained_bytes += bytes;
    }

    fn findPart(parts: []const Part, kind: Kind, id: []const u8, starts_segment: bool) ?usize {
        for (0..parts.len) |offset| {
            const index = if (kind == .tool_call) offset else parts.len - 1 - offset;
            const part = parts[index];
            if (part.kind != kind or !std.mem.eql(u8, part.id, id)) continue;
            // Provider continuations can restart a text or reasoning ID within one response.
            if (kind != .tool_call and starts_segment and part.ended) return null;
            return index;
        }
        return null;
    }

    /// `separated` means a message separator ends at `content_offset`; it
    /// belongs to no part, so a part's first text may follow it.
    fn observe(self: *GatewayReplayBuilder, root: std.json.Value, content_offset: usize, separated: bool) !void {
        const event = root.object.get("type").?.string;
        if (std.mem.eql(u8, event, "custom")) return self.observeCustom(root);
        const kind: Kind = if (std.mem.startsWith(u8, event, "reasoning-"))
            .reasoning
        else if (std.mem.startsWith(u8, event, "text-"))
            .text
        else if (std.mem.startsWith(u8, event, "tool-input-") or std.mem.eql(u8, event, "tool-call"))
            .tool_call
        else
            return;
        if (kind == .reasoning and !std.mem.eql(u8, event, "reasoning-start") and
            !std.mem.eql(u8, event, "reasoning-delta") and !std.mem.eql(u8, event, "reasoning-end")) return;
        const id_value = root.object.get(if (std.mem.eql(u8, event, "tool-call")) "toolCallId" else "id");
        const id: []const u8 = if (id_value) |value| if (value == .string) value.string else "" else "";
        // Canonical admission owns rejection of malformed tool identities.
        if (kind == .tool_call and types.ConversationIdentity.invalidReason(id) != null) return;
        if (id.len > types.ConversationIdentity.max_bytes) return error.ProviderStateTooLarge;
        var index = findPart(self.parts.items, kind, id, std.mem.eql(u8, event, "text-start") or
            std.mem.eql(u8, event, "reasoning-start"));
        if (index == null) {
            try self.reserve(@sizeOf(Part) + id.len);
            const owned_id = try self.alloc.dupe(u8, id);
            errdefer self.alloc.free(owned_id);
            try self.parts.append(self.alloc, .{ .kind = kind, .id = owned_id, .offset = content_offset });
            index = self.parts.items.len - 1;
        }
        const part = &self.parts.items[index.?];
        if (std.mem.endsWith(u8, event, "-delta") and kind != .tool_call) {
            const delta = root.object.get("delta") orelse return;
            if (delta != .string) return error.InvalidProviderState;
            if (part.ended) return error.InvalidProviderState;
            if (kind == .reasoning) {
                try self.reserve(delta.string.len);
                try part.text.appendSlice(self.alloc, delta.string);
                if (self.reasoning_is_reply and delta.string.len > 0) try showReasoningSpan(part, content_offset, delta.string.len);
            } else {
                const end = std.math.add(usize, part.offset, part.length) catch return error.ProviderStateTooLarge;
                const separator_len = types.ProviderReplay.message_separator.len;
                // A part opened before the separator starts its text after it.
                if (separated and part.length == 0 and content_offset >= separator_len and content_offset - separator_len == end) {
                    part.offset = content_offset;
                } else if (content_offset != end) return error.InvalidProviderState;
                part.length = std.math.add(usize, part.length, delta.string.len) catch return error.ProviderStateTooLarge;
            }
        }
        if (std.mem.endsWith(u8, event, "-end") or std.mem.eql(u8, event, "tool-call")) part.ended = true;
        if (root.object.get("providerMetadata")) |metadata| {
            if (!try vercel_protocol.hasReplayMetadata(metadata, kind, .keep)) return;
            if (id.len == 0) return error.InvalidProviderState;
            const merged = try mergeReplayMetadata(self.alloc, part.metadata, metadata);
            errdefer self.alloc.free(merged);
            const previous_len = if (part.metadata) |previous| previous.len else 0;
            if (merged.len > previous_len) try self.reserve(merged.len - previous_len);
            if (merged.len < previous_len) self.retained_bytes -= previous_len - merged.len;
            if (part.metadata) |previous| self.alloc.free(previous);
            part.metadata = merged;
        }
    }

    /// Grows the span of content a reply-text reasoning part showed by the
    /// `len` bytes the stream just added at `content_offset`.
    fn showReasoningSpan(part: *Part, content_offset: usize, len: usize) !void {
        if (part.length == 0) {
            part.offset = content_offset;
        } else {
            const end = std.math.add(usize, part.offset, part.length) catch return error.ProviderStateTooLarge;
            if (content_offset != end) return error.InvalidProviderState;
        }
        part.length = std.math.add(usize, part.length, len) catch return error.ProviderStateTooLarge;
    }

    /// Keeps a custom part a later request sends back, with its provider
    /// metadata, as one whole part: the event carries no text of its own.
    fn observeCustom(self: *GatewayReplayBuilder, root: std.json.Value) !void {
        const kind_value = root.object.get("kind") orelse return;
        if (kind_value != .string) return;
        const replayed = for (replayed_custom_kinds) |candidate| {
            if (std.mem.eql(u8, kind_value.string, candidate)) break true;
        } else false;
        if (!replayed) return;
        const metadata = root.object.get("providerMetadata") orelse return error.InvalidProviderState;
        const merged = try vercel_protocol.sanitizeReplayMetadata(self.alloc, metadata, .custom, .keep) orelse return;
        errdefer self.alloc.free(merged);
        try self.reserve(@sizeOf(Part) + kind_value.string.len + merged.len);
        const owned_kind = try self.alloc.dupe(u8, kind_value.string);
        errdefer self.alloc.free(owned_kind);
        try self.parts.append(self.alloc, .{ .kind = .custom, .id = owned_kind, .metadata = merged, .ended = true });
    }

    // Without positions a terminal reply puts all text after its searches,
    // and a local tool joins the preceding batch of provider calls.
    fn hasProviderContinuation(self: *const GatewayReplayBuilder, calls: []const types.ToolCall) bool {
        if (calls.len == 0 or calls[0].provider_result == null) return false;
        for (calls[1..]) |call| if (call.provider_result == null) return true;
        var saw_text = false;
        for (self.parts.items) |part| {
            if (part.kind == .text and part.length != 0) saw_text = true;
            if (part.kind == .tool_call and saw_text) return true;
        }
        return false;
    }

    fn finish(self: *GatewayReplayBuilder, content: []const u8, calls: []const types.ToolCall, text_openai: vercel_model_policy.OpenAITextMetadata) !?[]u8 {
        if (text_openai == .strip) {
            for (self.parts.items) |*part| {
                if (part.kind != .text) continue;
                const old = part.metadata orelse continue;
                const parsed = try std.json.parseFromSlice(std.json.Value, self.alloc, old, .{});
                defer parsed.deinit();
                const stripped = try vercel_protocol.sanitizeReplayMetadata(self.alloc, parsed.value, .text, .strip);
                errdefer if (stripped) |s| self.alloc.free(s);
                const new_len = if (stripped) |s| s.len else 0;
                if (new_len > old.len) {
                    try self.reserve(new_len - old.len);
                } else {
                    self.retained_bytes -= old.len - new_len;
                }
                self.alloc.free(old);
                part.metadata = stripped;
            }
        }
        var has_needed = self.hasProviderContinuation(calls);
        if (!has_needed) {
            for (self.parts.items) |part| {
                if (part.kind == .reasoning or part.metadata != null) {
                    has_needed = true;
                    break;
                }
            }
        }
        if (!has_needed) return null;
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        errdefer out.deinit();
        try out.writer.writeByte('[');
        var emitted = false;
        parts: for (self.parts.items, 0..) |part, index| {
            var metadata: ?[]const u8 = part.metadata;
            var merged_metadata: ?[]u8 = null;
            defer if (merged_metadata) |owned| self.alloc.free(owned);
            var canonical_call: ?types.ToolCall = null;
            if (part.kind == .tool_call) {
                for (calls) |call| {
                    if (partMatchesCall(part, call)) {
                        canonical_call = call;
                        break;
                    }
                }
                const call = canonical_call orelse {
                    if (part.metadata != null) return error.InvalidProviderState;
                    continue;
                };
                for (self.parts.items[0..index]) |prior| {
                    if (partMatchesCall(prior, call)) continue :parts;
                }
                for (self.parts.items[index + 1 ..]) |later| {
                    if (!partMatchesCall(later, call)) continue;
                    const next = later.metadata orelse continue;
                    const parsed = try std.json.parseFromSlice(std.json.Value, self.alloc, next, .{});
                    defer parsed.deinit();
                    const merged = try mergeReplayMetadata(self.alloc, metadata, parsed.value);
                    if (merged_metadata) |owned| self.alloc.free(owned);
                    merged_metadata = merged;
                    metadata = merged;
                }
            }
            if (emitted) try out.writer.writeByte(',');
            switch (part.kind) {
                .reasoning => {
                    if (!part.ended and part.metadata != null) return error.InvalidProviderState;
                    try out.writer.writeAll("{\"type\":\"reasoning\",\"text\":");
                    try text_utils.writeJsonCompact(part.text.items, &out.writer);
                    if (part.length > 0) {
                        if (part.offset > content.len or part.length > content.len - part.offset) return error.InvalidProviderState;
                        try out.writer.print(",\"offset\":{d},\"length\":{d}", .{ part.offset, part.length });
                    }
                },
                .text => {
                    if (part.offset > content.len or part.length > content.len - part.offset) return error.InvalidProviderState;
                    try out.writer.print("{{\"type\":\"text\",\"offset\":{d},\"length\":{d}", .{ part.offset, part.length });
                },
                .tool_call => {
                    try out.writer.writeAll("{\"type\":\"tool-call\",\"toolCallId\":");
                    try text_utils.writeJsonCompact(canonical_call.?.id, &out.writer);
                },
                .custom => {
                    try out.writer.writeAll("{\"type\":\"custom\",\"kind\":");
                    try text_utils.writeJsonCompact(part.id, &out.writer);
                },
            }
            if (metadata) |value| {
                try out.writer.writeAll(",\"providerOptions\":");
                try out.writer.writeAll(value);
            }
            try out.writer.writeByte('}');
            emitted = true;
            if (out.written().len > max_bytes) return error.ProviderStateTooLarge;
        }
        try out.writer.writeByte(']');
        if (out.written().len > max_bytes) return error.ProviderStateTooLarge;
        return try out.toOwnedSlice();
    }

    fn partMatchesCall(part: Part, call: types.ToolCall) bool {
        return part.kind == .tool_call and (std.mem.eql(u8, part.id, call.id) or
            if (call.provisional_id) |id| std.mem.eql(u8, part.id, id) else false);
    }
};

/// Finds where one provider message ends and the next begins in the joined
/// assistant text. Only text parts that the provider marks as message items,
/// such as OpenAI Responses messages, are separated. Other providers split
/// one message into blocks, such as cited spans, that must stay joined.
const TextMessageBoundary = struct {
    open_is_message: bool = false,
    open_has_text: bool = false,
    last_text_was_message: bool = false,

    /// Returns true when a message separator must precede this event's text.
    fn observe(self: *TextMessageBoundary, event_type: []const u8, root: std.json.Value) bool {
        if (std.mem.eql(u8, event_type, "text-start")) {
            self.open_is_message = isProviderMessageItem(root);
            self.open_has_text = false;
            return false;
        }
        if (!std.mem.eql(u8, event_type, "text-delta") or self.open_has_text) return false;
        const delta = root.object.get("delta") orelse return false;
        if (delta != .string or delta.string.len == 0) return false;
        const separated = self.open_is_message and self.last_text_was_message;
        self.open_has_text = true;
        self.last_text_was_message = self.open_is_message;
        return separated;
    }

    fn isProviderMessageItem(root: std.json.Value) bool {
        const metadata = root.object.get("providerMetadata") orelse return false;
        if (metadata != .object) return false;
        var providers = metadata.object.iterator();
        while (providers.next()) |provider| {
            if (std.mem.eql(u8, provider.key_ptr.*, "gateway")) continue;
            const options = provider.value_ptr.*;
            if (options != .object) continue;
            for ([_][]const u8{ "itemId", "phase" }) |key| {
                const value = options.object.get(key) orelse continue;
                if (value == .string and value.string.len > 0) return true;
            }
        }
        return false;
    }
};

/// Returns the prefix of `text` that fits within an optional capture limit.
fn capturedText(text: []const u8, limit: ?usize, captured: usize) []const u8 {
    const remaining = if (limit) |bytes| bytes -| captured else return text;
    return text[0..@min(text.len, remaining)];
}

fn mergeReplayMetadata(alloc: std.mem.Allocator, previous: ?[]const u8, next: std.json.Value) ![]u8 {
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var merged = if (previous) |bytes|
        try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{})
    else
        std.json.Value{ .object = .empty };
    try mergeReplayObject(arena, &merged, next);
    if (merged == .object) try dedupeVertexThoughtSignature(arena, &merged.object);
    return (try vercel_protocol.sanitizeReplayMetadata(alloc, merged, .reasoning, .keep)) orelse error.InvalidProviderState;
}

/// Drops `vertex.thoughtSignature` on capture only when byte-identical to `googleVertex.thoughtSignature`, cloning in `arena` so caller JSON is never mutated.
fn dedupeVertexThoughtSignature(arena: std.mem.Allocator, dst: *std.json.ObjectMap) !void {
    const canonical = dst.get("googleVertex") orelse return;
    const legacy = dst.getPtr("vertex") orelse return;
    if (canonical != .object or legacy.* != .object) return;
    const gs = canonical.object.get("thoughtSignature") orelse return;
    const vs = legacy.object.get("thoughtSignature") orelse return;
    if (gs != .string or vs != .string or !std.mem.eql(u8, gs.string, vs.string)) return;
    if (legacy.object.count() == 1) {
        _ = dst.orderedRemove("vertex");
        return;
    }
    var copy = try legacy.object.clone(arena);
    _ = copy.orderedRemove("thoughtSignature");
    legacy.* = .{ .object = copy };
}

fn mergeReplayObject(alloc: std.mem.Allocator, target: *std.json.Value, next: std.json.Value) !void {
    const Merge = struct { target: *std.json.Value, source: std.json.Value };
    var pending: std.ArrayList(Merge) = .empty;
    defer pending.deinit(alloc);
    try pending.append(alloc, .{ .target = target, .source = next });
    while (pending.pop()) |entry| {
        if (entry.target.* != .object or entry.source != .object) {
            entry.target.* = entry.source;
            continue;
        }
        const capacity = std.math.add(usize, entry.target.object.count(), entry.source.object.count()) catch return error.ProviderStateTooLarge;
        try entry.target.object.ensureTotalCapacity(alloc, capacity);
        var fields = entry.source.object.iterator();
        while (fields.next()) |field| {
            const slot = entry.target.object.getOrPutAssumeCapacity(field.key_ptr.*);
            if (slot.found_existing) {
                try pending.append(alloc, .{ .target = slot.value_ptr, .source = field.value_ptr.* });
            } else {
                slot.value_ptr.* = field.value_ptr.*;
            }
        }
    }
}

const SseStreamedToolInput = struct {
    id: std.ArrayList(u8),
    name: std.ArrayList(u8),
    arguments: std.ArrayList(u8),
    state: StreamedToolInputState = .open,
    label_sent: bool = false,
    repetition: sse.RepetitionDetector = .{},

    fn deinit(self: *SseStreamedToolInput, alloc: std.mem.Allocator) void {
        self.repetition.deinit(alloc);
        self.id.deinit(alloc);
        self.name.deinit(alloc);
        self.arguments.deinit(alloc);
        self.* = undefined;
    }
};

/// Gives each call of one AI Gateway reply the id fx keeps for it
/// (`tool_call_ids.ReplyIds`). It rewrites the reply's tool events before the
/// parser or the replay builder reads them, so a call, its streamed input, and
/// its replay part all carry that id. A call the provider ran keeps its own
/// id, which its `tool-result` names, so neither of them is rewritten.
const SseCallIds = struct {
    const Stream = struct {
        /// The id the input events name. Owned.
        source: []u8,
        /// The id the call keeps, owned by `reply` or `source`.
        id: []const u8,
        called: bool = false,
    };

    reply: tool_call_ids.ReplyIds,
    streams: std.ArrayList(Stream) = .empty,
    /// The id each call's events named, by the other id fx gave the call.
    /// Keys are owned by `reply` or by a stream's source; values are owned.
    renamed: collections.StringArrayMap([]u8) = .empty,

    fn init(alloc: std.mem.Allocator, conversation: tool_call_ids.Conversation) !SseCallIds {
        return .{ .reply = try tool_call_ids.ReplyIds.init(alloc, conversation) };
    }

    fn deinit(self: *SseCallIds, alloc: std.mem.Allocator) void {
        for (self.streams.items) |stream| alloc.free(stream.source);
        self.streams.deinit(alloc);
        var sources = self.renamed.valueIterator();
        while (sources.next()) |source| alloc.free(source.*);
        self.renamed.deinit(alloc);
        self.reply.deinit();
    }

    /// Gives a call that repeats a call from an earlier reply, the same id,
    /// tool, and arguments, that id back (`tool_call_ids.ReplyIds.sameCallAgain`).
    /// The id fx gave it as it arrived stays its provisional id, so its live
    /// start and its replay part still find it. It runs as each finished call
    /// arrives, in order, so every check during the stream reads the id the
    /// reply ends with.
    fn restoreCallSentAgain(self: *SseCallIds, alloc: std.mem.Allocator, call: *SseToolCallAccumulator) !void {
        if (call.provenance != .fx_local or call.final_identity != .valid) return;
        // Its streamed input already names another id.
        if (call.provisional_id.items.len != 0) return;
        const source = self.renamed.get(call.id.items) orelse return;
        if (!try self.reply.sameCallAgain(source, call.name.items, call.arguments.items)) return;
        try call.provisional_id.appendSlice(alloc, call.id.items);
        call.id.clearRetainingCapacity();
        try call.id.appendSlice(alloc, source);
    }

    fn rememberRename(self: *SseCallIds, alloc: std.mem.Allocator, id: []const u8, source: []const u8) !void {
        const entry = try self.renamed.getOrPut(alloc, id);
        if (entry.found_existing) return;
        entry.value_ptr.* = alloc.dupe(u8, source) catch |err| {
            self.renamed.swapRemoveAt(entry.index);
            return err;
        };
    }

    /// Sets the call id of one tool event to the id fx keeps. `event_alloc`
    /// owns `root`; the id it writes stays valid until deinit.
    fn rewrite(
        self: *SseCallIds,
        alloc: std.mem.Allocator,
        event_alloc: std.mem.Allocator,
        root: *std.json.Value,
        event_type: []const u8,
        expected_provider_tool_name: ?[]const u8,
    ) !void {
        const is_call = std.mem.eql(u8, event_type, "tool-call");
        const is_start = std.mem.eql(u8, event_type, "tool-input-start");
        const is_input = std.mem.eql(u8, event_type, "tool-input-delta") or
            std.mem.eql(u8, event_type, "tool-input-end");
        if (!is_call and !is_start and !is_input) return;
        const key = if (is_call) "toolCallId" else "id";
        const field = root.object.get(key);
        // An id of the wrong type stays as sent, and the parser refuses it.
        if (field) |value| if (value != .string) return;
        const source = if (field) |value| value.string else "";
        const provider_runs = providerRunsCall(root.*, expected_provider_tool_name);
        const id = if (is_call)
            try self.callId(alloc, source, provider_runs)
        else if (is_start)
            try self.startId(alloc, source, provider_runs)
        else
            self.inputId(source) orelse return;
        if (std.mem.eql(u8, id, source)) return;
        try root.object.put(event_alloc, key, .{ .string = id });
    }

    fn startId(self: *SseCallIds, alloc: std.mem.Allocator, source: []const u8, provider_runs: bool) ![]const u8 {
        // The same call's input started again.
        if (self.openStream(source)) |stream| return stream.id;
        const owned_source = try alloc.dupe(u8, source);
        errdefer alloc.free(owned_source);
        const id = if (provider_runs) owned_source else try self.reply.assign(source);
        if (provider_runs) try self.reply.keep(source);
        try self.streams.append(alloc, .{ .source = owned_source, .id = id });
        return id;
    }

    fn callId(self: *SseCallIds, alloc: std.mem.Allocator, source: []const u8, provider_runs: bool) ![]const u8 {
        const stream = self.openStream(source);
        if (stream) |open| open.called = true;
        if (provider_runs) {
            try self.reply.keep(source);
            return source;
        }
        const id = if (stream) |open| open.id else try self.reply.assign(source);
        if (!std.mem.eql(u8, id, source)) try self.rememberRename(alloc, id, source);
        return id;
    }

    /// Input goes to the open stream with its id, or to the last one with it
    /// when it comes late; the parser decides what late input means.
    fn inputId(self: *SseCallIds, source: []const u8) ?[]const u8 {
        if (self.openStream(source)) |stream| return stream.id;
        var index = self.streams.items.len;
        while (index > 0) {
            index -= 1;
            const stream = self.streams.items[index];
            if (std.mem.eql(u8, stream.source, source)) return stream.id;
        }
        return null;
    }

    fn openStream(self: *SseCallIds, source: []const u8) ?*Stream {
        var index = self.streams.items.len;
        while (index > 0) {
            index -= 1;
            const stream = &self.streams.items[index];
            if (!stream.called and std.mem.eql(u8, stream.source, source)) return stream;
        }
        return null;
    }
};

/// Whether the provider runs this call, by the rule the `tool-call` branch
/// of `consumeSseStreamBounded` uses.
fn providerRunsCall(root: std.json.Value, expected_provider_tool_name: ?[]const u8) bool {
    return providerExecutedFlag(root, expected_provider_tool_name) == true;
}

/// Wire provenance for a streamed tool event: explicit/malformed non-`true`
/// values return `false` (fail-closed); omitted values return `true` only when
/// `toolName` matches `expected_provider_tool_name`, else `null`.
fn providerExecutedFlag(root: std.json.Value, expected_provider_tool_name: ?[]const u8) ?bool {
    if (root.object.get("providerExecuted")) |value| return value == .bool and value.bool;
    const expected = expected_provider_tool_name orelse return null;
    const name = root.object.get("toolName") orelse return null;
    return if (name == .string and std.mem.eql(u8, name.string, expected)) true else null;
}

const ProviderResultState = enum {
    none,
    final,
};

const SseToolCallAccumulator = struct {
    id: std.ArrayList(u8),
    name: std.ArrayList(u8),
    arguments: std.ArrayList(u8),
    provisional_id: std.ArrayList(u8) = .empty,
    argument_integrity: types.ToolArgumentIntegrity = .valid,
    argument_diagnostic: ?types.ToolArgumentDiagnostic = null,
    provider_result: ?[]u8 = null,
    provider_result_state: ProviderResultState = .none,
    final_identity: types.FinalToolIdentity = .valid,
    provenance: types.ToolExecutionProvenance = .fx_local,

    /// The call as the stream has it so far, borrowing this accumulator's
    /// buffers until they next change.
    fn borrowedCall(self: *const SseToolCallAccumulator) types.ToolCall {
        return .{
            .id = self.id.items,
            .name = self.name.items,
            .arguments_json = self.arguments.items,
            .argument_integrity = self.argument_integrity,
            .argument_diagnostic = self.argument_diagnostic,
            .provisional_id = if (self.provisional_id.items.len > 0) self.provisional_id.items else null,
            .provider_result = if (self.provider_result_state == .final) self.provider_result else null,
            .final_identity = self.final_identity,
            .provenance = self.provenance,
        };
    }

    fn deinit(self: *SseToolCallAccumulator, alloc: std.mem.Allocator) void {
        self.id.deinit(alloc);
        self.name.deinit(alloc);
        self.arguments.deinit(alloc);
        self.provisional_id.deinit(alloc);
        if (self.provider_result) |result| alloc.free(result);
        self.* = undefined;
    }
};

const ResolvedModelTrace = struct {
    requested_model: []const u8,
    ctx: debug_trace.TraceContext,
};

const StreamStateAnomaly = enum {
    invalid_start,
    conflicting_start,
    late_start,
    unmatched_or_late_delta,
    unmatched_or_duplicate_end,
};

var test_force_sse_preview_failure = false;

fn traceStreamStateAnomaly(reason: StreamStateAnomaly) void {
    debug_trace.logf("sse", "event=stream_state_anomaly reason={s}", .{@tagName(reason)});
}

fn canonicalSseEventType(event_type: []const u8) []const u8 {
    inline for (.{
        "response-metadata",
        "text-start",
        "text-delta",
        "text-end",
        "reasoning-start",
        "reasoning-delta",
        "reasoning-end",
        "tool-input-start",
        "tool-input-delta",
        "tool-input-end",
        "tool-call",
        "tool-result",
        "source",
        "file",
        "raw",
        "error",
        "start",
        "start-step",
        "finish-step",
        "finish",
    }) |known| {
        if (std.mem.eql(u8, event_type, known)) return known;
    }
    return "unknown";
}

fn traceParsedSseEvent(alloc: std.mem.Allocator, root: std.json.Value, json_bytes: usize) void {
    if (!debug_trace.isScopeEnabled("sse")) return;

    const event_type = if (root == .object)
        if (root.object.get("type")) |type_value|
            if (type_value == .string)
                canonicalSseEventType(type_value.string)
            else
                "invalid"
        else
            "invalid"
    else
        "invalid";

    if (builtin.is_test and test_force_sse_preview_failure) {
        debug_trace.logf("sse", "event type={s} bytes={d} preview=<preview-error>", .{
            event_type,
            json_bytes,
        });
        return;
    }

    const preview_text = debug_trace.keylessJsonValuePreview(alloc, root) catch {
        debug_trace.logf("sse", "event type={s} bytes={d} preview=<preview-error>", .{
            event_type,
            json_bytes,
        });
        return;
    };
    defer alloc.free(preview_text);
    debug_trace.logf("sse", "event type={s} bytes={d} preview={s}", .{
        event_type,
        json_bytes,
        preview_text,
    });
}

fn traceMalformedSseEvent(json_bytes: usize) void {
    debug_trace.logf("sse", "event type=invalid bytes={d} preview=<invalid-json>", .{json_bytes});
}

fn setProviderResultFailure(
    failure: *?types.ProviderResultIdentityFailure,
    value: types.ProviderResultIdentityFailure,
) void {
    if (failure.* == null) failure.* = value;
}

fn findStreamedToolInput(records: []const SseStreamedToolInput, id: []const u8) ?usize {
    for (records, 0..) |record, i| {
        if (std.mem.eql(u8, record.id.items, id)) return i;
    }
    return null;
}

fn findEquivalentEndedStreamedToolInput(
    alloc: std.mem.Allocator,
    records: []const SseStreamedToolInput,
    final_name: []const u8,
    final_arguments: []const u8,
) std.mem.Allocator.Error!?usize {
    if (final_name.len == 0) return null;

    for (records, 0..) |record, i| {
        if (record.state != .ended) continue;
        if (!std.mem.eql(u8, record.name.items, final_name)) continue;
        if (try json_comparison.serializedEqual(alloc, record.arguments.items, final_arguments)) return i;
    }
    return null;
}

fn initStreamedToolInput(
    alloc: std.mem.Allocator,
    id: []const u8,
    name: []const u8,
) !SseStreamedToolInput {
    var record: SseStreamedToolInput = .{
        .id = .empty,
        .name = .empty,
        .arguments = .empty,
    };
    errdefer record.deinit(alloc);
    try record.id.appendSlice(alloc, id);
    try record.name.appendSlice(alloc, name);
    return record;
}

fn streamedToolInputId(
    root: std.json.Value,
    anomaly: StreamStateAnomaly,
) ?[]const u8 {
    const id_value = root.object.get("id") orelse {
        traceStreamStateAnomaly(anomaly);
        return null;
    };
    if (id_value != .string or id_value.string.len == 0) {
        traceStreamStateAnomaly(anomaly);
        return null;
    }
    return id_value.string;
}

const ToolArgumentSource = enum {
    final_string,
    streamed_fallback,
};

const FinalToolInputState = enum {
    absent,
    valid,
    malformed,
};

const ClassifiedToolArguments = struct {
    integrity: types.ToolArgumentIntegrity,
    diagnostic: ?types.ToolArgumentDiagnostic = null,
};

fn appendSerializedToolArguments(
    alloc: std.mem.Allocator,
    destination: *std.ArrayList(u8),
    serialized: []const u8,
    call_id: []const u8,
    tool_name: []const u8,
    source: ToolArgumentSource,
) !ClassifiedToolArguments {
    const integrity = try types.ToolArgumentIntegrity.classifySerialized(alloc, serialized);
    if (integrity == .valid) {
        try destination.appendSlice(alloc, serialized);
        return .{ .integrity = .valid };
    }

    // The raw bytes are replaced below; keep what the model needs to repair them.
    const diagnostic = try types.ToolArgumentDiagnostic.diagnose(alloc, serialized);
    try destination.appendSlice(alloc, "{}");
    debug_trace.logf(
        "sse",
        "event=tool_argument_integrity call_id={s} tool_name={s} source={s} bytes={d} failure=malformed_json diagnosis={s} error_offset={?d}",
        .{ call_id, tool_name, @tagName(source), serialized.len, @tagName(diagnostic.failure), diagnostic.error_offset },
    );
    return .{ .integrity = .malformed_json, .diagnostic = diagnostic };
}

fn appendSupportedFinalInput(
    alloc: std.mem.Allocator,
    destination: *std.ArrayList(u8),
    input: std.json.Value,
    call_id: []const u8,
    tool_name: []const u8,
) !ClassifiedToolArguments {
    switch (input) {
        .string => |value| {
            return try appendSerializedToolArguments(
                alloc,
                destination,
                value,
                call_id,
                tool_name,
                .final_string,
            );
        },
        .object, .array => {
            var out: std.Io.Writer.Allocating = .init(alloc);
            defer out.deinit();
            text_utils.writeJsonCompact(input, &out.writer) catch return error.OutOfMemory;
            try destination.appendSlice(alloc, out.written());
            return .{ .integrity = .valid };
        },
        else => {
            try destination.appendSlice(alloc, "{}");
            debug_trace.logf(
                "sse",
                "event=tool_argument_integrity call_id={s} tool_name={s} source=final_value input_kind={s} failure=malformed_json",
                .{ call_id, tool_name, @tagName(input) },
            );
            return .{ .integrity = .malformed_json };
        },
    }
}

fn stringifyJsonValueOwned(alloc: std.mem.Allocator, value: std.json.Value) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    text_utils.writeJsonCompact(value, &out.writer) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn deinitGatewayCompletion(alloc: std.mem.Allocator, completion: *types.ModelCompletion) void {
    if (completion.content) |content| alloc.free(content);
    if (completion.generation_id) |id| alloc.free(id);
    if (completion.resolved_provider) |provider| alloc.free(@constCast(provider));
    if (completion.routed_model) |model| alloc.free(@constCast(model));
    for (completion.tool_calls) |call| {
        alloc.free(call.id);
        alloc.free(call.name);
        alloc.free(call.arguments_json);
        if (call.provisional_id) |provisional_id| alloc.free(provisional_id);
        if (call.provider_result) |provider_result| alloc.free(provider_result);
    }
    if (completion.tool_calls.len > 0) alloc.free(completion.tool_calls);
    // Unmasked, it can quote the key.
    if (completion.provider_failure_detail) |detail| secret.zeroAndFree(alloc, @constCast(detail));
    if (completion.provider_state_json) |state| alloc.free(state);
    completion.* = .{};
}

/// The failure detail named by an error or a refused finish.
const FailureDetail = struct {
    /// Owned, at most `provider_failure_detail_max_bytes`.
    text: ?[]u8 = null,
    from_refusal_explanation: bool = false,
    refusal_fallback: types.RefusalFallback = .allow,
    /// The key the request sent. The detail masks it before the trim and the
    /// cut, so a cut that splits it shows none of its bytes (RULES.md S3).
    key: ?[]const u8 = null,
};

fn replaceProviderFailureDetail(alloc: std.mem.Allocator, current: *FailureDetail, text: []const u8) !void {
    var key_slot: [1][]const u8 = undefined;
    const keys = chat_completions_protocol.secretList(&key_slot, current.key);
    const masked = try chat_completions_protocol.maskedForCut(alloc, text, keys);
    defer secret.zeroAndFree(alloc, masked);
    const trimmed = std.mem.trim(u8, masked, " \r\n\t");
    if (trimmed.len == 0) return;
    var cut_buf: [provider_failure_detail_max_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &cut_buf);
    const owned = try alloc.dupe(u8, text_utils.cutOutsideLinks(&cut_buf, trimmed));
    if (current.text) |old| alloc.free(old);
    current.text = owned;
}

fn replaceProviderFailureMessage(
    alloc: std.mem.Allocator,
    current: *FailureDetail,
    text: []const u8,
) !void {
    const combined = try alloc.print("provider_error: {s}", .{text});
    defer alloc.free(combined);
    try replaceProviderFailureDetail(alloc, current, combined);
}

/// The words of a `stream-start` warning that the provider removed a
/// compaction part of the request, or null. The AI SDK names the part's kind,
/// such as `openai.compaction` (vercel/ai#26605):
/// `{"type":"unsupported","feature":"custom content part 'openai.compaction'","details":"..."}`.
fn removedCompactionWarning(root: std.json.Value) ?[]const u8 {
    const warnings = root.object.get("warnings") orelse return null;
    if (warnings != .array) return null;
    for (warnings.array.items) |warning| {
        if (warning != .object) continue;
        const kind = jsonValueString(warning.object.get("type") orelse continue) orelse continue;
        const feature = jsonValueString(warning.object.get("feature") orelse continue) orelse continue;
        if (!std.mem.eql(u8, kind, "unsupported")) continue;
        if (!std.mem.startsWith(u8, feature, "custom content part '") or !std.mem.endsWith(u8, feature, ".compaction'")) continue;
        if (warning.object.get("details")) |details| if (jsonValueString(details)) |text| return text;
        return feature;
    }
    return null;
}

fn jsonValueString(value: std.json.Value) ?[]const u8 {
    return if (value == .string and value.string.len > 0) value.string else null;
}

fn isGatewayStreamTimeoutCode(value: std.json.Value) bool {
    const text = jsonValueString(value) orelse return false;
    return std.mem.eql(u8, text, "gateway_stream_timeout");
}

fn objectHasGatewayStreamTimeout(object: std.json.ObjectMap) bool {
    if (object.get("code")) |value| {
        if (isGatewayStreamTimeoutCode(value)) return true;
    }
    if (object.get("type")) |value| {
        if (isGatewayStreamTimeoutCode(value)) return true;
    }
    return false;
}

fn providerFailureCause(root: std.json.Value) ?types.ProviderFailureCause {
    if (root != .object) return null;
    const object = root.object;
    if (objectHasGatewayStreamTimeout(object)) return .gateway_stream_timeout;

    inline for (.{ "error", "providerError" }) |key| {
        if (object.get(key)) |value| {
            if (value == .object and objectHasGatewayStreamTimeout(value.object)) {
                return .gateway_stream_timeout;
            }
        }
    }
    if (object.get("finishReason")) |value| {
        if (value == .object) {
            if (value.object.get("raw")) |raw| {
                if (isGatewayStreamTimeoutCode(raw)) return .gateway_stream_timeout;
            }
        }
    }
    return null;
}

/// `type` values that name a kind of error rather than the error: the generic
/// wrapper a provider body nests its real error under, and the AI SDK's error
/// class names. They count as no code.
const error_type_names = [_][]const u8{
    "error",
    "AI_APICallError",
};

/// What an SSE `error` event says about the request: fx classifies what has a
/// code and resends what is unclear. This differs from the Responses protocol
/// (`responses_protocol.zig` `accept_failure`), which ends the turn for
/// `provider_error` and for a missing code. The AI Gateway names a provider
/// route failure `provider_error` and pairs it with HTTP 503, and an event
/// with neither a code nor a usable HTTP status is the same route failure
/// that `captureProviderFailureDetail` labels `provider_error`, so here both
/// are resent until Esc: a coded one as a server error, an uncoded one the
/// same way.
const ErrorEventClass = enum {
    /// Neither a code nor a usable HTTP status, so fx cannot tell whether a
    /// resend can succeed.
    uncoded,
    /// A server error or overload, which a resend can outlive.
    transient,
    /// The gateway ended a stream that ran too long.
    stream_timeout,
    rate_limited,
    /// A code a resend cannot fix, or a code fx does not recognize and no
    /// status to say more: a resend repeats the same request.
    non_retryable,
    /// The provider's output content filter blocked the answer, sent as an
    /// error event rather than as a content filter finish.
    content_filter,

    /// Whether `next` replaces `current` as the stream's class: only when it
    /// says more. A code or a usable HTTP status beats an event with neither,
    /// a stream timeout beats a transient class, and a classified one beats
    /// both. Between two classified events the first wins.
    fn decides(current: ?ErrorEventClass, next: ErrorEventClass) bool {
        const held = current orelse return true;
        return next.rank() > held.rank();
    }

    fn rank(self: ErrorEventClass) u2 {
        return switch (self) {
            .uncoded => 0,
            .transient => 1,
            .stream_timeout => 2,
            .rate_limited, .non_retryable, .content_filter => 3,
        };
    }
};

fn errorEventClass(root: std.json.Value) ErrorEventClass {
    if (isContentFilterBlock(root)) return .content_filter;
    const status_class = if (providerErrorEventStatus(root)) |status| httpStatusClass(status) else null;
    const code = providerErrorEventCode(root) orelse return status_class orelse .uncoded;
    // A code fx recognizes decides. One it does not, such as an upstream
    // provider's own `upstream_error`, says less than the status that came
    // with it.
    return recognizedCodeClass(code) orelse status_class orelse .non_retryable;
}

/// The code and message phrase of an output content filter block that a
/// provider streams as an error event instead of a content filter finish.
const content_filter_block_code = "invalid_request_error";
const content_filter_block_phrase = "Output blocked by content filtering policy";

/// Whether an error event is an output content filter block: the error that
/// carries the code has the block's code and phrase, and the event's
/// statuses are absent or all 400.
fn isContentFilterBlock(root: std.json.Value) bool {
    const source = providerErrorEventSource(root) orelse return false;
    if (!std.mem.eql(u8, source.code, content_filter_block_code)) return false;
    const message_value = source.object.get("message") orelse return false;
    const message = jsonValueString(message_value) orelse return false;
    if (std.mem.find(u8, message, content_filter_block_phrase) == null) return false;
    return statusesAllowContentFilterBlock(root, source.object);
}

/// Whether every `statusCode` on the event, its `error`/`providerError`
/// wrappers (and their `param`), and the nested object carrying `code` is
/// absent or exactly 400. A malformed or different one rules the block out.
fn statusesAllowContentFilterBlock(root: std.json.Value, source: std.json.ObjectMap) bool {
    const bad_request_status = 400;
    if (root != .object) return false;
    if (!statusCodeFieldIsAbsentOr(root.object, bad_request_status)) return false;
    if (!statusCodeFieldIsAbsentOr(source, bad_request_status)) return false;
    if (source.get("param")) |param| {
        if (param == .object and !statusCodeFieldIsAbsentOr(param.object, bad_request_status)) return false;
    }
    inline for (.{ "error", "providerError" }) |key| {
        if (root.object.get(key)) |err| {
            if (err == .object) {
                if (!statusCodeFieldIsAbsentOr(err.object, bad_request_status)) return false;
                if (err.object.get("param")) |param| {
                    if (param == .object and !statusCodeFieldIsAbsentOr(param.object, bad_request_status)) return false;
                }
            }
        }
    }
    return true;
}

fn statusCodeFieldIsAbsentOr(object: std.json.ObjectMap, status: i64) bool {
    const value = object.get("statusCode") orelse return true;
    return value == .integer and value.integer == status;
}

fn recognizedCodeClass(code: []const u8) ?ErrorEventClass {
    if (std.mem.eql(u8, code, "gateway_stream_timeout")) return .stream_timeout;
    const kind = error_codes.kindOf(code) orelse return null;
    if (kind == .rate_limited) return .rate_limited;
    return if (kind.resendable()) .transient else .non_retryable;
}

/// The failure kind of an HTTP error response: `kind`, the provider's reading
/// of its status, except that a 429 whose body names a used-up quota or spend
/// cap is `quota_exhausted`, so the turn ends instead of waiting for a quota
/// that does not come back. Every provider's HTTP failure path calls this.
pub fn httpFailureKind(
    alloc: std.mem.Allocator,
    kind: agent_stream_provider.FailureKind,
    body: ?[]const u8,
) agent_stream_provider.FailureKind {
    if (kind != .rate_limited) return kind;
    const text = body orelse return kind;
    return if (errorBodyNamesQuota(alloc, text)) .quota_exhausted else kind;
}

/// Whether an HTTP error body names a used-up quota or spend cap, read as
/// `providerErrorEventCode` reads an error event.
fn errorBodyNamesQuota(alloc: std.mem.Allocator, body: []const u8) bool {
    // The body can quote the key it refused, and the parse decodes copies of it.
    var wiping: secret.Wiping = .init(alloc);
    var parsed = std.json.parseFromSlice(std.json.Value, wiping.allocator(), body, .{}) catch return false;
    defer parsed.deinit();
    const code = providerErrorEventCode(parsed.value) orelse return false;
    return error_codes.kindOf(code) == .quota_exhausted;
}

/// An HTTP status an event carries in place of a code: a 5xx
/// `types.isRetryableServerStatus` names is transient, 429 a rate limit, and
/// any other 4xx or 5xx non-retryable.
fn httpStatusClass(status: u16) ?ErrorEventClass {
    if (status == 429) return .rate_limited;
    if (types.isRetryableServerStatus(status)) return .transient;
    if (status >= 400 and status <= 599) return .non_retryable;
    return null;
}

/// The stream's failure cause from the class its error events decided, its
/// finish, and whether the finish named a gateway stream timeout. Null is a
/// transient provider error or no failure.
///
/// A content filter finish decides on its own, even when the stream names a
/// gateway stream timeout. Otherwise a timeout named by the finish or by an
/// error event makes the stream one, as it always did, unless the finish is
/// an error or missing and an error event carried a classified code, which
/// beats it. Error events decide an error finish or a missing one; any other
/// normal finish decides on its own. A provider error with nothing to
/// classify it is unclear, and fx resends it.
fn streamFailureCause(
    class: ?ErrorEventClass,
    finish: ?types.ProviderFinishReason,
    finish_timeout: bool,
) ?types.ProviderFailureCause {
    if (finish == .content_filter) return null;
    const error_or_missing = finish == null or finish == .provider_error;
    if (!error_or_missing) {
        return if (finish_timeout or class == .stream_timeout) .gateway_stream_timeout else null;
    }
    const error_finish = finish != null;
    const event = class orelse {
        if (finish_timeout) return .gateway_stream_timeout;
        return if (error_finish) .unexplained_error_finish else null;
    };
    return switch (event) {
        // `finishFromErrorEvents` makes a missing or error finish a content
        // filter finish, which returned above.
        .content_filter => null,
        // A classified code beats a timeout the finish names.
        .non_retryable => .non_retryable,
        .rate_limited => .rate_limited,
        .stream_timeout => .gateway_stream_timeout,
        .transient => if (finish_timeout) .gateway_stream_timeout else null,
        .uncoded => if (finish_timeout)
            .gateway_stream_timeout
        else if (error_finish)
            .uncoded_error
        else
            null,
    };
}

/// The finish a stream's error events give it. The code wins: an error event
/// whose code, or HTTP status in place of one, classifies the failure makes
/// the stream a provider error even when no finish followed it. A content
/// filter block makes a missing or error finish a content filter finish, so
/// it reads like the provider's own. A stream timeout keeps its own path, an
/// event with neither a code nor a usable status says nothing, and any other
/// finish decides on its own.
fn finishFromErrorEvents(
    class: ErrorEventClass,
    finish: ?types.ProviderFinishReason,
) ?types.ProviderFinishReason {
    const error_or_missing = finish == null or finish == .provider_error;
    if (class == .content_filter and error_or_missing) return .content_filter;
    if (finish != null) return finish;
    return switch (class) {
        .transient, .rate_limited, .non_retryable => .provider_error,
        .uncoded, .stream_timeout, .content_filter => null,
    };
}

/// The HTTP status an event carries, as `statusCode` on the event, on its
/// `error` object, or on `error.param`, where the Gateway reports the
/// upstream status of an `AI_APICallError` (`vercel_failure_diagnostics.zig`).
fn providerErrorEventStatus(root: std.json.Value) ?u16 {
    if (root != .object) return null;
    if (statusCodeField(root.object)) |status| return status;
    const err = root.object.get("error") orelse return null;
    if (err != .object) return null;
    if (statusCodeField(err.object)) |status| return status;
    const param = err.object.get("param") orelse return null;
    if (param != .object) return null;
    return statusCodeField(param.object);
}

fn statusCodeField(object: std.json.ObjectMap) ?u16 {
    const value = object.get("statusCode") orelse return null;
    if (value != .integer or value.integer < 100 or value.integer > 599) return null;
    return @intCast(value.integer);
}

/// An error event's code and the object that carries it, so its message
/// is read from the same error. `object` borrows from the event.
const ErrorEventSource = struct {
    code: []const u8,
    object: std.json.ObjectMap,
};

fn providerErrorEventCode(root: std.json.Value) ?[]const u8 {
    const source = providerErrorEventSource(root) orelse return null;
    return source.code;
}

/// The event's top-level `code`, or the `code`, then the `type`, of its
/// `error` or `providerError` object, as `gateway_error_format` reads an
/// error body. The event's own `type` is always "error".
fn providerErrorEventSource(root: std.json.Value) ?ErrorEventSource {
    if (root != .object) return null;
    if (root.object.get("code")) |value| {
        if (jsonValueString(value)) |code| return .{ .code = code, .object = root.object };
    }
    inline for (.{ "error", "providerError" }) |key| {
        if (root.object.get(key)) |value| {
            if (value == .object) {
                if (errorObjectSource(value.object)) |source| return source;
            }
        }
    }
    return null;
}

/// An error object's `code`, else its `type` when that is a code. A
/// provider's own error body nests the real error one level down, as
/// `{"type":"error","error":{"type":"overloaded_error"}}`, so an object with
/// neither reads its nested `error` the same way.
fn errorObjectSource(object: std.json.ObjectMap) ?ErrorEventSource {
    if (errorObjectOwnCode(object)) |code| return .{ .code = code, .object = object };
    const nested = nestedErrorObject(object) orelse return null;
    const code = errorObjectOwnCode(nested) orelse return null;
    return .{ .code = code, .object = nested };
}

fn errorObjectOwnCode(object: std.json.ObjectMap) ?[]const u8 {
    if (object.get("code")) |value| {
        if (jsonValueString(value)) |code| return code;
    }
    return errorObjectType(object);
}

/// The object's `type`, unless it is one of `error_type_names`.
fn errorObjectType(object: std.json.ObjectMap) ?[]const u8 {
    const value = object.get("type") orelse return null;
    const kind = jsonValueString(value) orelse return null;
    for (error_type_names) |name| {
        if (std.mem.eql(u8, kind, name)) return null;
    }
    return kind;
}

/// The error object nested under a provider's wrapper, `{"type":"error",
/// "error":{...}}`: only when the wrapper has no `code` and no `type` of its
/// own that is a code.
fn nestedErrorObject(object: std.json.ObjectMap) ?std.json.ObjectMap {
    if (object.get("code")) |value| {
        if (jsonValueString(value) != null) return null;
    }
    if (errorObjectType(object) != null) return null;
    const nested = object.get("error") orelse return null;
    return if (nested == .object) nested.object else null;
}

fn captureProviderFailureObject(
    alloc: std.mem.Allocator,
    current: *FailureDetail,
    object: std.json.ObjectMap,
    include_type: bool,
) !bool {
    if (include_type) {
        // A provider's wrapper, `{"type":"error","error":{...}}`, names
        // nothing itself: its nested error does. Read exactly one level down,
        // as `errorObjectSource` does, so the detail and the class come from the
        // same object. When neither level names anything, the caller renders
        // the value instead, and `replaceProviderFailureRendered` bounds how
        // deep a value it renders.
        if (nestedErrorObject(object)) |nested| {
            if (try captureErrorObjectFields(alloc, current, nested, true)) return true;
        }
    }
    return captureErrorObjectFields(alloc, current, object, include_type);
}

/// Captures the detail one error object names: its code and message, or
/// whichever it has.
fn captureErrorObjectFields(
    alloc: std.mem.Allocator,
    current: *FailureDetail,
    object: std.json.ObjectMap,
    include_type: bool,
) !bool {
    const code = detailCode(object, include_type);
    const message = if (object.get("message")) |value| jsonValueString(value) else null;
    if (code) |code_text| {
        if (message) |message_text| {
            const combined = try alloc.print("{s}: {s}", .{ code_text, message_text });
            defer alloc.free(combined);
            try replaceProviderFailureDetail(alloc, current, combined);
            return true;
        }
    }

    const message_keys = [_][]const u8{ "message", "detail", "details", "reason" };
    for (&message_keys) |key| {
        if (object.get(key)) |value| {
            if (jsonValueString(value)) |text| {
                try replaceProviderFailureMessage(alloc, current, text);
                return true;
            }
        }
    }
    if (code) |code_text| {
        try replaceProviderFailureDetail(alloc, current, code_text);
        return true;
    }
    return false;
}

/// The code a detail names: the object's `code`, else, when `include_type`
/// is set, its `type`. The notice detail keeps an SDK error name such as
/// `AI_APICallError`, which it has always shown and which tells the reader
/// where the error came from, though it is no code to classify by; it drops
/// a wrapper's generic "error", which says nothing.
fn detailCode(object: std.json.ObjectMap, include_type: bool) ?[]const u8 {
    if (object.get("code")) |value| return jsonValueString(value);
    if (!include_type) return null;
    const value = object.get("type") orelse return null;
    const kind = jsonValueString(value) orelse return null;
    return if (std.mem.eql(u8, kind, "error")) null else kind;
}

fn captureProviderFailureDetail(alloc: std.mem.Allocator, current: *FailureDetail, root: std.json.Value) !void {
    if (root != .object or current.text != null) return;
    if (try captureProviderFailureObject(alloc, current, root.object, false)) return;
    if (root.object.get("error")) |value| {
        if (jsonValueString(value)) |text| {
            try replaceProviderFailureMessage(alloc, current, text);
            return;
        }
        if (value == .object) {
            if (try captureProviderFailureObject(alloc, current, value.object, true)) return;
            try replaceProviderFailureRendered(alloc, current, value);
            return;
        }
    }
    if (root.object.get("providerError")) |value| {
        if (jsonValueString(value)) |text| {
            try replaceProviderFailureMessage(alloc, current, text);
            return;
        }
        if (value == .object) {
            if (try captureProviderFailureObject(alloc, current, value.object, true)) return;
        }
        try replaceProviderFailureRendered(alloc, current, value);
    }
}

/// The deepest provider value a notice detail renders as JSON. No real error
/// body nests anywhere near this, and `std.json.Stringify` aborts past 256
/// levels in safe builds, so a provider's value can never take fx down.
const max_rendered_detail_depth = 32;

/// Renders a provider error value in which nothing named the failure, or the
/// fixed `provider_error` label when it nests past `max_rendered_detail_depth`.
fn replaceProviderFailureRendered(alloc: std.mem.Allocator, current: *FailureDetail, value: std.json.Value) !void {
    if (jsonNestsDeeperThan(value, max_rendered_detail_depth)) {
        debug_trace.logf("stream", "provider failure detail nests past {d} levels; using the provider_error label", .{max_rendered_detail_depth});
        try replaceProviderFailureDetail(alloc, current, "provider_error");
        return;
    }
    const rendered = try stringifyJsonValueOwned(alloc, value);
    defer alloc.free(rendered);
    try replaceProviderFailureDetail(alloc, current, rendered);
}

/// Whether `value` nests objects and arrays more than `limit` levels deep,
/// counting `value` itself. The walk keeps one frame per open level in a
/// fixed `limit`-frame stack and stops at the first level past it, so it
/// never recurses or allocates however deep or wide the value is.
fn jsonNestsDeeperThan(value: std.json.Value, comptime limit: usize) bool {
    const Frame = struct { items: []const std.json.Value, next: usize = 0 };
    var stack: [limit]Frame = undefined;
    const root_items = jsonContainerItems(value) orelse return false;
    if (limit == 0) return true;
    stack[0] = .{ .items = root_items };
    var depth: usize = 1;
    while (depth > 0) {
        const top = &stack[depth - 1];
        if (top.next == top.items.len) {
            depth -= 1;
            continue;
        }
        const child = top.items[top.next];
        top.next += 1;
        const items = jsonContainerItems(child) orelse continue;
        if (depth == limit) return true;
        stack[depth] = .{ .items = items };
        depth += 1;
    }
    return false;
}

/// An object's values or an array's items; null for any other value.
fn jsonContainerItems(value: std.json.Value) ?[]const std.json.Value {
    return switch (value) {
        .object => |object| object.values(),
        .array => |array| array.items,
        else => null,
    };
}

fn materializeToolCalls(
    alloc: std.mem.Allocator,
    accumulators: []const SseToolCallAccumulator,
) ![]const types.ToolCall {
    if (accumulators.len == 0) return &.{};

    const calls = try alloc.alloc(types.ToolCall, accumulators.len);
    var initialized: usize = 0;
    errdefer {
        for (calls[0..initialized]) |call| {
            alloc.free(call.id);
            alloc.free(call.name);
            alloc.free(call.arguments_json);
            if (call.provisional_id) |provisional_id| alloc.free(provisional_id);
            if (call.provider_result) |provider_result| alloc.free(provider_result);
        }
        alloc.free(calls);
    }

    for (accumulators, 0..) |acc, i| {
        const id = try alloc.dupe(u8, acc.id.items);
        errdefer alloc.free(id);
        const name = try alloc.dupe(u8, acc.name.items);
        errdefer alloc.free(name);
        const arguments = try alloc.dupe(u8, acc.arguments.items);
        errdefer alloc.free(arguments);
        const provisional_id = if (acc.provisional_id.items.len > 0)
            try alloc.dupe(u8, acc.provisional_id.items)
        else
            null;
        errdefer if (provisional_id) |value| alloc.free(value);
        const provider_result = if (acc.provider_result_state == .final)
            if (acc.provider_result) |result| try alloc.dupe(u8, result) else null
        else
            null;
        errdefer if (provider_result) |result| alloc.free(result);

        calls[i] = .{
            .id = id,
            .name = name,
            .arguments_json = arguments,
            .argument_integrity = acc.argument_integrity,
            .argument_diagnostic = acc.argument_diagnostic,
            .provisional_id = provisional_id,
            .provider_result = provider_result,
            .final_identity = acc.final_identity,
            .provenance = acc.provenance,
        };
        initialized += 1;
    }

    return calls;
}

/// Whether the calls a reply streamed so far pass every admission rule but
/// the results still to come (`types.admissionBeforeProviderResults`).
fn replyAdmittedSoFar(
    alloc: std.mem.Allocator,
    accumulators: []const SseToolCallAccumulator,
) !bool {
    const calls = try alloc.alloc(types.ToolCall, accumulators.len);
    defer alloc.free(calls);
    for (accumulators, calls) |*acc, *call| call.* = acc.borrowedCall();
    return types.admissionBeforeProviderResults(.{ .tool_calls = calls }) == .admitted;
}

fn extractFirstJsonStringValue(args: []const u8) ?[]const u8 {
    const colon = std.mem.findScalar(u8, args, ':') orelse return null;
    var i = colon + 1;
    while (i < args.len and args[i] == ' ') : (i += 1) {}
    if (i >= args.len or args[i] != '"') return null;
    i += 1;
    const start = i;
    while (i < args.len) : (i += 1) {
        if (args[i] == '\\') {
            i += 1;
            continue;
        }
        if (args[i] == '"') return args[start..i];
    }
    return null;
}

fn finish_reason_label(finish_reason: ?types.ProviderFinishReason) []const u8 {
    return if (finish_reason) |reason| reason.label() else "(none)";
}

fn traceSseTermination(trace: ?ResolvedModelTrace, cause: []const u8, finish_reason: ?types.ProviderFinishReason) void {
    debug_trace.logf("stream", "termination cause={s} finish_reason={s}", .{
        cause,
        finish_reason_label(finish_reason),
    });
    if (trace) |resolved| {
        debug_trace.eventf("gateway", "sse_termination", resolved.ctx, "cause={s} finish_reason={s}", .{
            cause,
            finish_reason_label(finish_reason),
        });
    }
}

fn traceSseReadFailure(resolved_model_trace: ?ResolvedModelTrace, finish_reason: ?types.ProviderFinishReason, event_count: usize, ignored_count: usize) void {
    const label = finish_reason_label(finish_reason);
    debug_trace.logf("stream", "termination cause=read_failure finish_reason={s} events={d} ignored={d}", .{ label, event_count, ignored_count });
    if (resolved_model_trace) |resolved| {
        debug_trace.eventf("gateway", "sse_termination", resolved.ctx, "cause=read_failure finish_reason={s} events={d} ignored={d}", .{ label, event_count, ignored_count });
    }
}

const SseFinishEvent = struct {
    finish_reason: types.ProviderFinishReason,
    raw: types.ProviderFinishRaw = .{},
    usage: types.Usage = .{},
    initial_input_tokens: ?u64 = null,
};

const SseFinishParseError = error{
    InvalidProviderFinishReason,
    UnknownProviderFinishReason,
};

fn parseSseFinishEvent(
    alloc: std.mem.Allocator,
    root: std.json.Value,
    provider_failure_detail: *FailureDetail,
) !SseFinishEvent {
    const finish_reason = try parseSseFinishReason(root);
    if (finish_reason == .provider_error) {
        try captureProviderFailureDetail(alloc, provider_failure_detail, root);
    } else if (finish_reason == .content_filter) {
        if (vercel_failure_diagnostics.anthropicRefusal(root, &provider_failure_detail.refusal_fallback)) |text| {
            const prev = provider_failure_detail.text;
            try replaceProviderFailureDetail(alloc, provider_failure_detail, text);
            provider_failure_detail.from_refusal_explanation = provider_failure_detail.text != null and (prev == null or provider_failure_detail.text.?.ptr != prev.?.ptr);
        }
    }
    const usage = parseSseUsage(root);
    return .{
        .finish_reason = finish_reason,
        .raw = parseSseFinishRaw(root),
        .usage = usage,
        .initial_input_tokens = parseSseInitialInputTokens(root, usage.input_tokens),
    };
}

/// Extracts the first-request prompt token count from a continued Gemini 4
/// finish frame (`initialPromptTokenCount`). Checks `google`, `googleVertex`,
/// and `vertex` under `providerMetadata`, matching AI Gateway and
/// `@ai-sdk/google` / `@ai-sdk/google-vertex`. Missing or JSON `null` sections
/// and fields are ignored; any non-null invalid value, non-object watched
/// namespace, or disagreement across namespaces fails closed to null so callers
/// fall back to `usage.input_tokens`.
fn parseSseInitialInputTokens(root: std.json.Value, total_input_tokens: ?u64) ?u64 {
    if (root != .object) return null;
    const provider_metadata = root.object.get("providerMetadata") orelse return null;
    if (provider_metadata != .object) return null;
    var found: ?u64 = null;
    for ([_][]const u8{ "google", "googleVertex", "vertex" }) |namespace| {
        const section = provider_metadata.object.get(namespace) orelse continue;
        switch (section) {
            .null => continue,
            .object => {},
            else => return null,
        }
        const count = section.object.get("initialPromptTokenCount") orelse continue;
        switch (count) {
            .null => continue,
            .integer => |value| {
                const valid = types.continuedInitialInputTokens(std.math.cast(u64, value), total_input_tokens) orelse return null;
                if (found) |prior| {
                    if (prior != valid) return null;
                } else {
                    found = valid;
                }
            },
            else => return null,
        }
    }
    return found;
}

/// The provider's own reason beside the unified one: the AI SDK folds Gemini
/// stops it does not list, such as `UNEXPECTED_TOOL_CALL`, into `other`.
/// Empty when the event has none or it is not a string.
fn parseSseFinishRaw(root: std.json.Value) types.ProviderFinishRaw {
    if (root != .object) return .{};
    const finish_reason = root.object.get("finishReason") orelse return .{};
    if (finish_reason != .object) return .{};
    const raw = finish_reason.object.get("raw") orelse return .{};
    if (raw != .string) return .{};
    return .init(raw.string);
}

fn parseSseFinishReason(root: std.json.Value) SseFinishParseError!types.ProviderFinishReason {
    if (root != .object) return error.InvalidProviderFinishReason;
    const finish_reason_value = root.object.get("finishReason") orelse
        return error.InvalidProviderFinishReason;
    if (finish_reason_value != .object) return error.InvalidProviderFinishReason;
    const unified_value = finish_reason_value.object.get("unified") orelse
        return error.InvalidProviderFinishReason;
    if (unified_value != .string) return error.InvalidProviderFinishReason;
    return types.ProviderFinishReason.parse_unified(unified_value.string) orelse
        error.UnknownProviderFinishReason;
}

fn parseSseUsage(root: std.json.Value) types.Usage {
    if (root != .object) return .{};
    const usage_value = root.object.get("usage") orelse return .{};
    if (usage_value != .object) return .{};
    return .{
        .input_tokens = parseSseTokenTotal(usage_value, "inputTokens"),
        .output_tokens = parseSseTokenTotal(usage_value, "outputTokens"),
        .cache_read_tokens = parseSseTokenDetail(usage_value, "inputTokens", "cacheRead"),
        .cache_write_tokens = parseSseTokenDetail(usage_value, "inputTokens", "cacheWrite"),
        .reasoning_tokens = parseSseTokenDetail(usage_value, "outputTokens", "reasoning"),
    };
}

fn parseSseTokenDetail(usage_value: std.json.Value, section: []const u8, key: []const u8) ?u64 {
    const section_value = usage_value.object.get(section) orelse return null;
    if (section_value != .object) return null;
    const detail = section_value.object.get(key) orelse return null;
    if (detail != .integer or detail.integer < 0) return null;
    return @intCast(detail.integer);
}

fn parseSseTokenTotal(usage_value: std.json.Value, key: []const u8) ?u64 {
    if (usage_value != .object) return null;
    const token_value = usage_value.object.get(key) orelse return null;
    if (token_value != .object) return null;
    const total_value = token_value.object.get("total") orelse return null;
    if (total_value != .integer or total_value.integer < 0) return null;
    return @intCast(total_value.integer);
}

/// Extracts the gateway's resolved provider slug from finish routing
/// metadata. Display-only: absent or malformed routing never fails the
/// stream, it just leaves the completion without routing detail.
fn isValidResolvedProviderSlug(value: std.json.Value) bool {
    if (value != .string or value.string.len == 0 or value.string.len > 128) return false;
    for (value.string) |byte| if (byte < 0x21 or byte > 0x7e) return false;
    return true;
}

/// Zero-allocation routing classifier for replay-metadata retention; fails
/// closed on any malformed field so OOM or bad types never retain text tags.
fn classifySseResolvedProvider(root: std.json.Value) vercel_model_policy.CapturedProvider {
    if (root != .object) return .other_or_malformed;
    const provider_metadata = root.object.get("providerMetadata") orelse return .absent;
    if (provider_metadata != .object) return .other_or_malformed;
    const gateway = provider_metadata.object.get("gateway") orelse return .absent;
    if (gateway != .object) return .other_or_malformed;
    const routing = gateway.object.get("routing") orelse return .absent;
    if (routing != .object) return .other_or_malformed;
    const provider_value = routing.object.get("finalProvider") orelse
        routing.object.get("resolvedProvider") orelse return .absent;
    if (!isValidResolvedProviderSlug(provider_value)) return .other_or_malformed;
    return if (std.mem.eql(u8, provider_value.string, "openai")) .openai else .other_or_malformed;
}

fn parseSseResolvedProvider(alloc: std.mem.Allocator, root: std.json.Value) ?[]const u8 {
    if (root != .object) return null;
    const provider_metadata = root.object.get("providerMetadata") orelse return null;
    if (provider_metadata != .object) return null;
    const gateway = provider_metadata.object.get("gateway") orelse return null;
    if (gateway != .object) return null;
    const routing = gateway.object.get("routing") orelse return null;
    if (routing != .object) return null;
    const provider_value = routing.object.get("finalProvider") orelse
        routing.object.get("resolvedProvider") orelse return null;
    if (!isValidResolvedProviderSlug(provider_value)) return null;
    return alloc.dupe(u8, provider_value.string) catch null;
}

/// Whether finish routing says AI Gateway skipped Token Pass because the
/// team's Token Pass is used up for now, so another provider served the
/// request on AI Gateway credit. A request Token Pass served names it as the
/// final provider. Display-only, like `parseSseResolvedProvider`: absent or
/// malformed routing reads as false.
fn parseSseTokenPassUsedUp(root: std.json.Value) bool {
    if (root != .object) return false;
    const provider_metadata = root.object.get("providerMetadata") orelse return false;
    if (provider_metadata != .object) return false;
    const gateway = provider_metadata.object.get("gateway") orelse return false;
    if (gateway != .object) return false;
    const routing = gateway.object.get("routing") orelse return false;
    if (routing != .object) return false;
    if (routing.object.get("finalProvider")) |final_provider| {
        if (final_provider == .string and token_pass.isTokenPassProvider(final_provider.string)) return false;
    }
    const skipped = routing.object.get("skippedProviderAttempts") orelse return false;
    if (skipped != .array) return false;
    for (skipped.array.items) |attempt| {
        if (attempt != .object) continue;
        const provider = attempt.object.get("provider") orelse continue;
        const reason = attempt.object.get("reason") orelse continue;
        if (provider != .string or reason != .string) continue;
        if (token_pass.skippedAsUsedUp(provider.string, reason.string)) return true;
    }
    return false;
}

fn parseSseRoutedModel(alloc: std.mem.Allocator, root: std.json.Value, requested_model: ?[]const u8) std.mem.Allocator.Error!?[]const u8 {
    const requested = requested_model orelse return null;
    if (!vercel_model_policy.namesAlias(requested)) return null;
    if (root != .object) return null;
    const provider_metadata = root.object.get("providerMetadata") orelse return null;
    if (provider_metadata != .object) return null;
    const gateway = provider_metadata.object.get("gateway") orelse return null;
    if (gateway != .object) return null;
    const routing = gateway.object.get("routing") orelse return null;
    if (routing != .object) return null;
    const slug = routing.object.get("canonicalSlug") orelse return null;
    if (slug != .string or !types.validModelCallText(slug.string)) return null;
    if (!served_model.differs(requested, slug.string)) return null;
    return try alloc.dupe(u8, slug.string);
}

/// Extracts the Gateway-confirmed applied service tier from terminal metadata.
/// Request options and provider-specific metadata are intentionally ignored.
fn parseSseServiceTier(root: std.json.Value) ?types.ProviderServiceTier {
    if (root != .object) return null;
    const provider_metadata = root.object.get("providerMetadata") orelse
        root.object.get("provider_metadata") orelse return null;
    if (provider_metadata != .object) return null;
    const gateway = provider_metadata.object.get("gateway") orelse return null;
    if (gateway != .object) return null;
    const service_tier = gateway.object.get("serviceTier") orelse return null;
    if (service_tier != .string) return null;
    return types.ProviderServiceTier.parse(service_tier.string);
}

fn captureGenerationMetadata(
    alloc: std.mem.Allocator,
    root: std.json.Value,
    generation_id: *?[]u8,
    invalid: *bool,
) !void {
    if (root != .object) return;
    const provider_metadata = root.object.get("providerMetadata") orelse return;
    if (provider_metadata != .object) {
        invalid.* = true;
        return;
    }
    const gateway = provider_metadata.object.get("gateway") orelse return;
    if (gateway != .object) {
        invalid.* = true;
        return;
    }
    const generation_value = gateway.object.get("generationId") orelse return;
    if (generation_value != .string or !types.validGatewayGenerationId(generation_value.string)) {
        invalid.* = true;
        return;
    }
    if (generation_id.*) |existing| {
        if (!std.mem.eql(u8, existing, generation_value.string)) invalid.* = true;
        return;
    }
    generation_id.* = try alloc.dupe(u8, generation_value.string);
}

/// Decodes an AI Gateway SSE response from a transport-owned reader.
///
/// The returned completion and every populated child buffer are owned by
/// `alloc`. This is the shared protocol boundary used by native HTTP and web
/// host transports; transports remain responsible for status and headers.
pub fn consumeGatewaySseStream(
    alloc: std.mem.Allocator,
    reader: *std.Io.Reader,
    callback_ctx: *anyopaque,
    on_content_chunk: StreamCallback,
    on_tool_start: ?ToolStartCallback,
    on_stream_tool_start: ?StreamToolStartCallback,
    on_reasoning_chunk: ?StreamCallback,
    on_reasoning_start: ?ReasoningStartCallback,
    on_provider_tool_result: ?ProviderToolResultCallback,
    on_provider_tool_start: ?StreamCallback,
    cancel_flag: *std.atomic.Value(bool),
    content_capture_limit: ?usize,
    conversation: tool_call_ids.Conversation,
    /// The key the request sent, which the failure detail masks.
    key: ?[]const u8,
    requested_model: ?[]const u8,
    repetition: sse.RepetitionDetector.Options,
) !types.ModelCompletion {
    return consumeSseStreamBounded(
        alloc,
        reader,
        callback_ctx,
        on_content_chunk,
        on_tool_start,
        null,
        on_stream_tool_start,
        on_reasoning_chunk,
        on_reasoning_start,
        null,
        null,
        on_provider_tool_result,
        on_provider_tool_start,
        cancel_flag,
        null,
        null,
        content_capture_limit,
        max_sse_aggregate_bytes,
        null,
        conversation,
        key,
        requested_model,
        repetition,
    );
}

/// Top-level resources owned by `consumeSseStreamBounded`. Consolidating the
/// unwind sequence in one out-of-line helper avoids repeating 12 defer and
/// errdefer chains across every early exit in the stream loop.
const SseStreamScope = struct {
    alloc: std.mem.Allocator,
    /// An error event can quote the key, so each event's parse and the
    /// failure detail built from it give their blocks back wiped.
    wiping: secret.Wiping,
    on_error: bool = false,
    content_buf: std.ArrayList(u8) = .empty,
    content_buf_live: bool = false,
    replay: GatewayReplayBuilder = undefined,
    replay_live: bool = false,
    call_ids: ?SseCallIds = null,
    event_arena: std.heap.ArenaAllocator = undefined,
    event_arena_live: bool = false,
    streamed_tool_inputs: std.ArrayList(SseStreamedToolInput) = .empty,
    streamed_tool_inputs_live: bool = false,
    tool_accumulators: std.ArrayList(SseToolCallAccumulator) = .empty,
    tool_accumulators_live: bool = false,
    finish_resolved_provider: ?[]const u8 = null,
    finish_routed_model: ?[]const u8 = null,
    generation_id: ?[]u8 = null,
    resolved_model: ?[]u8 = null,
    provider_failure_detail: FailureDetail = .{},
    event_reader: sse.Reader = undefined,
    event_reader_live: bool = false,
    text_repetition: sse.RepetitionChannel = .{},
    reasoning_repetition: sse.RepetitionChannel = .{},
    completion: ?*types.ModelCompletion = null,

    noinline fn release(self: *SseStreamScope) void {
        const alloc = self.alloc;
        if (self.on_error) {
            if (self.completion) |completion| deinitGatewayCompletion(alloc, completion);
        }
        self.text_repetition.deinit(alloc);
        self.reasoning_repetition.deinit(alloc);
        if (self.event_reader_live) self.event_reader.deinit(alloc);
        if (self.provider_failure_detail.text) |detail| secret.zeroAndFree(alloc, detail);
        if (self.resolved_model) |model| alloc.free(model);
        if (self.generation_id) |id| alloc.free(id);
        if (self.finish_resolved_provider) |provider| alloc.free(@constCast(provider));
        if (self.finish_routed_model) |model| alloc.free(@constCast(model));
        if (self.tool_accumulators_live) {
            for (self.tool_accumulators.items) |*acc| acc.deinit(alloc);
            self.tool_accumulators.deinit(alloc);
        }
        if (self.streamed_tool_inputs_live) {
            for (self.streamed_tool_inputs.items) |*record| record.deinit(alloc);
            self.streamed_tool_inputs.deinit(alloc);
        }
        if (self.event_arena_live) mem_utils.deinit_arena_ref(&self.event_arena);
        if (self.call_ids) |*ids| ids.deinit(alloc);
        if (self.replay_live) self.replay.deinit();
        if (self.content_buf_live) self.content_buf.deinit(alloc);
    }
};

noinline fn checkRepetitionChannel(
    channel: *sse.RepetitionChannel,
    alloc: std.mem.Allocator,
    delta: []const u8,
    tag: u8,
    repeat_limit: u32,
    fingerprint_out: ?*?[32]u8,
) error{ OutOfMemory, GatewayStreamRepetition }!void {
    if (try channel.feedWithLimit(alloc, delta, repeat_limit)) {
        if (fingerprint_out) |out| out.* = channel.cutFingerprint(tag);
        return error.GatewayStreamRepetition;
    }
}

noinline fn checkRepetitionSlice(
    detector: *sse.RepetitionDetector,
    alloc: std.mem.Allocator,
    label: []const u8,
    full: []const u8,
    prev_len: usize,
    repeat_limit: u32,
    fingerprint_out: ?*?[32]u8,
) error{ OutOfMemory, GatewayStreamRepetition }!void {
    if (try detector.feedSliceWithLimit(alloc, full, prev_len, repeat_limit)) {
        if (fingerprint_out) |out| out.* = detector.cutFingerprint('i', label, full, false);
        return error.GatewayStreamRepetition;
    }
}

fn consumeSseStreamBounded(
    alloc: std.mem.Allocator,
    reader: *std.Io.Reader,
    callback_ctx: *anyopaque,
    on_content_chunk: StreamCallback,
    on_tool_start: ?ToolStartCallback,
    on_early_tool_start: ?ToolStartCallback,
    on_stream_tool_start: ?StreamToolStartCallback,
    on_reasoning_chunk: ?StreamCallback,
    on_reasoning_start: ?ReasoningStartCallback,
    on_tool_input_chunk: ?StreamCallback,
    on_tool_input_progress: ?ToolInputProgressCallback,
    on_provider_tool_result: ?ProviderToolResultCallback,
    on_provider_tool_start: ?StreamCallback,
    cancel_flag: *std.atomic.Value(bool),
    resolved_model_trace: ?ResolvedModelTrace,
    expected_provider_tool_name: ?[]const u8,
    content_capture_limit: ?usize,
    max_total_bytes: ?usize,
    progress_watch: ?*ConnectedRequestWatch,
    conversation: tool_call_ids.Conversation,
    /// The key the request sent, which the failure detail masks.
    key: ?[]const u8,
    requested_model: ?[]const u8,
    repetition: sse.RepetitionDetector.Options,
) !types.ModelCompletion {
    const repeat_limit = sse.RepetitionDetector.repeatLimitBytes(repetition.relaxed);
    var scope = SseStreamScope{ .alloc = alloc, .wiping = .init(alloc), .provider_failure_detail = .{ .key = key } };
    defer scope.release();
    // Blocks come straight from `alloc`, so the completion may own them.
    const wiping_alloc = scope.wiping.allocator();
    errdefer scope.on_error = true;

    scope.content_buf_live = true;
    // fx asks such a model for its notes between tool calls, so a reasoning
    // block with text is one of them, written for the person.
    const reasoning_is_reply = if (requested_model) |model| vercel_model_policy.writesProgressUpdates(model) else false;
    scope.replay = .{ .alloc = alloc, .reasoning_is_reply = reasoning_is_reply };
    scope.replay_live = true;
    scope.call_ids = try SseCallIds.init(alloc, conversation);
    var text_messages: TextMessageBoundary = .{};
    // Reuse event storage instead of pinning old response buffers in the caller's arena.
    scope.event_arena = std.heap.ArenaAllocator.init(wiping_alloc);
    scope.event_arena_live = true;
    scope.streamed_tool_inputs_live = true;
    scope.tool_accumulators_live = true;

    var finish_reason_holder: ?types.ProviderFinishReason = null;
    var finish_raw: types.ProviderFinishRaw = .{};
    var finish_usage: types.Usage = .{};
    var finish_initial_input_tokens: ?u64 = null;
    var finish_service_tier: ?types.ProviderServiceTier = null;
    var finish_captured_provider: vercel_model_policy.CapturedProvider = .absent;
    var finish_token_pass_used_up = false;
    var finish_debit: gateway_charge.Debit = .absent;
    var generation_metadata_invalid = false;
    var provider_result_identity_failure: ?types.ProviderResultIdentityFailure = null;
    // Result bytes do not change admission. Check a parallel batch once,
    // until another call arrives or the stream reports an identity error.
    var admitted_calls: usize = 0;
    // The finish named a gateway stream timeout.
    var finish_timeout = false;
    var error_event_class: ?ErrorEventClass = null;
    // The provider removed the request's compaction block (`removedCompactionWarning`).
    var removed_compaction_block = false;
    var data_event_count: usize = 0;

    scope.event_reader = .{
        .max_event_bytes = max_sse_event_line_bytes,
        .max_total_bytes = max_total_bytes,
        .progress = if (progress_watch) |watch| watch.progress() else null,
    };
    scope.event_reader_live = true;

    while (true) {
        if (cancel_flag.load(.seq_cst)) {
            traceSseTermination(resolved_model_trace, "cancellation", finish_reason_holder);
            break;
        }

        const payload = scope.event_reader.next(alloc, reader, cancel_flag) catch |err| switch (err) {
            error.EventTooLarge => return error.GatewaySseEventTooLarge,
            error.StreamTooLarge => return error.GatewayStreamTooLarge,
            error.Cancelled => {
                traceSseTermination(resolved_model_trace, "cancellation", finish_reason_holder);
                break;
            },
            error.ReadFailed => {
                if (cancel_flag.load(.seq_cst)) {
                    traceSseTermination(resolved_model_trace, "cancellation", finish_reason_holder);
                    break;
                }
                traceSseReadFailure(resolved_model_trace, finish_reason_holder, data_event_count, scope.event_reader.ignored_count);
                return error.ReadFailed;
            },
            else => return err,
        };
        const json_text = payload orelse {
            traceSseTermination(resolved_model_trace, "eof_without_finish", finish_reason_holder);
            break;
        };
        if (std.mem.eql(u8, json_text, "[DONE]")) {
            traceSseTermination(resolved_model_trace, "done_without_finish", finish_reason_holder);
            break;
        }
        data_event_count += 1;

        defer _ = scope.event_arena.reset(.retain_capacity);
        // fx serializes parts of an event, such as a tool input or provider
        // metadata, and std.json.Stringify aborts past 256 levels.
        if (json_depth.exceeds(json_text)) {
            debug_trace.logf("sse", "event type=too_deep bytes={d} max_depth={d}", .{ json_text.len, json_depth.max_depth });
            return error.InvalidGatewaySseEvent;
        }
        var root = std.json.parseFromSliceLeaky(std.json.Value, scope.event_arena.allocator(), json_text, .{}) catch |err| {
            if (err == error.OutOfMemory) return err;
            // A duplicate key is valid JSON that fx refuses, so resending
            // would get the same event back.
            if (err == error.DuplicateField) {
                debug_trace.logf("sse", "event type=duplicate_key bytes={d}", .{json_text.len});
                return error.InvalidGatewaySseEvent;
            }
            traceMalformedSseEvent(json_text.len);
            return error.MalformedGatewaySseEvent;
        };
        traceParsedSseEvent(alloc, root, json_text.len);
        if (root != .object) continue;
        try captureGenerationMetadata(
            alloc,
            root,
            &scope.generation_id,
            &generation_metadata_invalid,
        );

        const type_val = root.object.get("type") orelse continue;
        if (type_val != .string) continue;
        const event_type = type_val.string;
        try scope.call_ids.?.rewrite(alloc, scope.event_arena.allocator(), &root, event_type, expected_provider_tool_name);

        const separated = text_messages.observe(event_type, root);
        if (separated) {
            const separator = types.ProviderReplay.message_separator;
            try scope.content_buf.appendSlice(alloc, capturedText(separator, content_capture_limit, scope.content_buf.items.len));
            on_content_chunk(callback_ctx, separator);
        }
        if (content_capture_limit == null) try scope.replay.observe(root, scope.content_buf.items.len, separated);

        // A provider that cannot send the request's compaction block, such as
        // AI Gateway's Bedrock fallback with an `openai.compaction` part,
        // removes it and answers anyway, saying so only in this warning. That
        // reply was written without what the block stood for, so fx stops
        // before any of it and the turn drops the block as for a refusal
        // (`compactor.Request.drop_block`).
        if (std.mem.eql(u8, event_type, "stream-start")) if (removedCompactionWarning(root)) |warning| {
            try replaceProviderFailureMessage(wiping_alloc, &scope.provider_failure_detail, warning);
            removed_compaction_block = true;
            finish_reason_holder = .provider_error;
            traceSseTermination(resolved_model_trace, "removed_compaction_block", finish_reason_holder);
            break;
        };

        if (std.mem.eql(u8, event_type, "response-metadata")) {
            if (root.object.get("modelId")) |model_val| {
                if (model_val == .string and model_val.string.len > 0 and model_val.string.len <= durable_model.max_bytes) {
                    if (scope.resolved_model) |existing| {
                        if (!std.mem.eql(u8, existing, model_val.string)) {
                            generation_metadata_invalid = true;
                        }
                    } else {
                        scope.resolved_model = try alloc.dupe(u8, model_val.string);
                    }
                } else {
                    generation_metadata_invalid = true;
                }
            }
            if (resolved_model_trace) |trace| {
                if (root.object.get("modelId")) |model_val| {
                    if (model_val == .string and model_val.string.len > 0) {
                        traceResolvedModelOnce(trace.requested_model, "sse.response-metadata.modelId", model_val.string, trace.ctx);
                    }
                }
            }
        } else if (std.mem.eql(u8, event_type, "error")) {
            const event_class = errorEventClass(root);
            if (ErrorEventClass.decides(error_event_class, event_class)) {
                error_event_class = event_class;
                // The notice names the event that decided the class.
                if (scope.provider_failure_detail.text) |earlier| secret.zeroAndFree(alloc, earlier);
                scope.provider_failure_detail.text = null;
            }
            try captureProviderFailureDetail(wiping_alloc, &scope.provider_failure_detail, root);
        } else if (std.mem.eql(u8, event_type, "text-start")) {
            on_content_chunk(callback_ctx, "");
        } else if (std.mem.eql(u8, event_type, "text-delta")) {
            if (root.object.get("delta")) |delta_val| {
                if (delta_val == .string and delta_val.string.len > 0) {
                    try checkRepetitionChannel(&scope.text_repetition, alloc, delta_val.string, 't', repeat_limit, repetition.fingerprint_out);
                    try scope.content_buf.appendSlice(alloc, capturedText(delta_val.string, content_capture_limit, scope.content_buf.items.len));
                    on_content_chunk(callback_ctx, delta_val.string);
                }
            }
        } else if (std.mem.eql(u8, event_type, "reasoning-start")) {
            if (on_reasoning_start) |callback| callback(callback_ctx);
        } else if (std.mem.eql(u8, event_type, "reasoning-delta")) {
            const delta = if (root.object.get("delta")) |value| if (value == .string) value.string else "" else "";
            if (delta.len > 0) {
                try checkRepetitionChannel(&scope.reasoning_repetition, alloc, delta, 'r', repeat_limit, repetition.fingerprint_out);
                if (reasoning_is_reply) {
                    try scope.content_buf.appendSlice(alloc, capturedText(delta, content_capture_limit, scope.content_buf.items.len));
                    on_content_chunk(callback_ctx, delta);
                } else if (on_reasoning_chunk) |callback| {
                    callback(callback_ctx, delta);
                }
            }
        } else if (std.mem.eql(u8, event_type, "tool-input-start")) {
            const id = streamedToolInputId(root, .invalid_start) orelse continue;
            const name = if (root.object.get("toolName")) |name_value|
                if (name_value == .string) name_value.string else ""
            else
                "";

            if (findStreamedToolInput(scope.streamed_tool_inputs.items, id)) |index| {
                const existing = &scope.streamed_tool_inputs.items[index];
                if (existing.state != .open) {
                    traceStreamStateAnomaly(.late_start);
                } else if (!std.mem.eql(u8, existing.name.items, name)) {
                    traceStreamStateAnomaly(.conflicting_start);
                }
                continue;
            }

            var record = try initStreamedToolInput(alloc, id, name);
            scope.streamed_tool_inputs.append(alloc, record) catch |err| {
                record.deinit(alloc);
                return err;
            };
            if (on_stream_tool_start) |cb| {
                cb(callback_ctx, id, name, null, null, false, providerExecutedFlag(root, expected_provider_tool_name));
            } else {
                if (name.len > 0) {
                    if (on_tool_start) |cb| cb(callback_ctx, id, name, null, null);
                }
                if (providerRunsCall(root, expected_provider_tool_name)) {
                    if (on_provider_tool_start) |cb| cb(callback_ctx, name);
                }
            }
        } else if (std.mem.eql(u8, event_type, "tool-input-delta") or
            std.mem.eql(u8, event_type, "tool-input-end"))
        {
            const is_delta = std.mem.eql(u8, event_type, "tool-input-delta");
            const anomaly: StreamStateAnomaly = if (is_delta)
                .unmatched_or_late_delta
            else
                .unmatched_or_duplicate_end;
            const id = streamedToolInputId(root, anomaly) orelse continue;
            const index = findStreamedToolInput(scope.streamed_tool_inputs.items, id) orelse {
                traceStreamStateAnomaly(anomaly);
                // Latch steering fail-closed on unmatched deltas even after an interruptible search started.
                if (is_delta) if (on_stream_tool_start) |cb| cb(callback_ctx, id, "", null, null, false, false);
                continue;
            };
            const record = &scope.streamed_tool_inputs.items[index];
            if (record.state != .open) {
                traceStreamStateAnomaly(anomaly);
                continue;
            }
            if (is_delta) {
                const delta_value = root.object.get("delta") orelse continue;
                if (delta_value != .string) continue;
                const prev_len = record.arguments.items.len;
                try record.arguments.appendSlice(alloc, delta_value.string);
                try checkRepetitionSlice(&record.repetition, alloc, record.name.items, record.arguments.items, prev_len, repeat_limit, repetition.fingerprint_out);
                if (on_tool_input_chunk) |callback| callback(callback_ctx, delta_value.string);
                if (on_tool_input_progress) |callback| callback(callback_ctx, record.id.items, record.arguments.items);
            } else {
                record.state = .ended;
                record.repetition.deinit(alloc);
            }
        } else if (std.mem.eql(u8, event_type, "tool-call")) {
            var acc: SseToolCallAccumulator = .{
                .id = .empty,
                .name = .empty,
                .arguments = .empty,
            };
            var acc_owned = true;
            defer if (acc_owned) acc.deinit(alloc);

            acc.final_identity = finalToolIdentity(root.object.get("toolCallId"));
            if (acc.final_identity == .valid) {
                try acc.id.appendSlice(alloc, root.object.get("toolCallId").?.string);
            }

            var duplicate_final_id = false;
            if (acc.final_identity == .valid) {
                for (scope.tool_accumulators.items) |prior| {
                    if (prior.final_identity == .valid and
                        std.mem.eql(u8, prior.id.items, acc.id.items))
                    {
                        duplicate_final_id = true;
                        break;
                    }
                }
            }

            var stream_index = if (acc.final_identity == .valid)
                findStreamedToolInput(scope.streamed_tool_inputs.items, acc.id.items)
            else
                null;

            const final_name_value = root.object.get("toolName");
            if (final_name_value) |name_val| {
                if (name_val == .string) try acc.name.appendSlice(alloc, name_val.string);
            }
            if (acc.name.items.len == 0 and final_name_value == null) {
                if (stream_index) |index| {
                    try acc.name.appendSlice(alloc, scope.streamed_tool_inputs.items[index].name.items);
                }
            }

            var final_name_compatible = true;
            if (stream_index) |index| {
                if (final_name_value) |name_value| {
                    const record = &scope.streamed_tool_inputs.items[index];
                    if (name_value != .string or
                        !std.mem.eql(u8, name_value.string, record.name.items))
                    {
                        final_name_compatible = false;
                        setProviderResultFailure(
                            &provider_result_identity_failure,
                            .conflicting_tool_name,
                        );
                    }
                }
            }

            const final_input_state = if (root.object.get("input")) |input_value| blk: {
                const classified = try appendSupportedFinalInput(
                    alloc,
                    &acc.arguments,
                    input_value,
                    acc.id.items,
                    acc.name.items,
                );
                acc.argument_integrity = classified.integrity;
                acc.argument_diagnostic = classified.diagnostic;
                break :blk if (classified.integrity == .valid)
                    FinalToolInputState.valid
                else
                    FinalToolInputState.malformed;
            } else FinalToolInputState.absent;
            if (stream_index == null and
                final_input_state == .valid and
                final_name_compatible and
                acc.final_identity == .valid and
                !duplicate_final_id)
            {
                stream_index = try findEquivalentEndedStreamedToolInput(
                    alloc,
                    scope.streamed_tool_inputs.items,
                    acc.name.items,
                    acc.arguments.items,
                );
            }
            if (final_input_state == .absent and
                final_name_compatible and
                acc.final_identity == .valid and
                !duplicate_final_id)
            {
                if (stream_index) |index| {
                    const record = &scope.streamed_tool_inputs.items[index];
                    switch (record.state) {
                        .ended => {
                            const classified = try appendSerializedToolArguments(
                                alloc,
                                &acc.arguments,
                                record.arguments.items,
                                acc.id.items,
                                acc.name.items,
                                .streamed_fallback,
                            );
                            acc.argument_integrity = classified.integrity;
                            acc.argument_diagnostic = classified.diagnostic;
                        },
                        .open => setProviderResultFailure(
                            &provider_result_identity_failure,
                            .incomplete_streamed_input,
                        ),
                        .finalized => setProviderResultFailure(
                            &provider_result_identity_failure,
                            .invalid_tool_input,
                        ),
                    }
                } else {
                    setProviderResultFailure(
                        &provider_result_identity_failure,
                        .invalid_tool_input,
                    );
                }
            }

            if (root.object.get("providerExecuted")) |provider_value| {
                if (provider_value == .bool) {
                    if (provider_value.bool) acc.provenance = .provider_executed;
                } else {
                    setProviderResultFailure(
                        &provider_result_identity_failure,
                        .malformed_provider_executed,
                    );
                }
            } else if (expected_provider_tool_name) |expected_name| {
                if (final_name_compatible and
                    std.mem.eql(u8, acc.name.items, expected_name))
                {
                    acc.provenance = .provider_executed;
                }
            }

            const provider_executed = acc.provenance == .provider_executed;
            var emitted_provider_start = false;

            if (stream_index) |index| {
                const record = &scope.streamed_tool_inputs.items[index];
                if (!std.mem.eql(u8, record.id.items, acc.id.items)) {
                    try acc.provisional_id.appendSlice(alloc, record.id.items);
                }
                if (final_name_compatible and
                    !record.label_sent and
                    record.name.items.len > 0 and
                    acc.argument_integrity == .valid and
                    acc.arguments.items.len > 0)
                {
                    const label = extractFirstJsonStringValue(acc.arguments.items);
                    if (on_stream_tool_start) |cb| {
                        record.label_sent = true;
                        cb(callback_ctx, record.id.items, record.name.items, label, acc.arguments.items, false, provider_executed);
                        emitted_provider_start = provider_executed;
                    } else if (on_tool_start) |cb| {
                        record.label_sent = true;
                        cb(callback_ctx, record.id.items, record.name.items, label, acc.arguments.items);
                    }
                } else if (!provider_executed or !final_name_compatible or acc.argument_integrity != .valid) {
                    if (on_stream_tool_start) |cb| cb(callback_ctx, record.id.items, "", null, null, false, false);
                }
                try scope.call_ids.?.restoreCallSentAgain(alloc, &acc);
            } else {
                // Standalone calls already hold their final name and arguments, so
                // restoring an earlier call's id first avoids emitting a provisional
                // alias that would collide with an earlier step's terminal row in the
                // same turn. Pass null for `label` so presentation extracts only the
                // tool's safe target field from `arguments_json`, never arbitrary
                // first-string content or command arguments.
                try scope.call_ids.?.restoreCallSentAgain(alloc, &acc);
                if (acc.final_identity == .valid and
                    acc.id.items.len > 0 and
                    acc.name.items.len > 0 and
                    !duplicate_final_id)
                {
                    const has_valid_args = final_input_state == .valid and
                        acc.argument_integrity == .valid and
                        acc.arguments.items.len > 0;
                    const arguments_json = if (has_valid_args) acc.arguments.items else null;
                    if (on_stream_tool_start) |cb| {
                        cb(callback_ctx, acc.id.items, acc.name.items, null, arguments_json, on_early_tool_start != null, provider_executed);
                        emitted_provider_start = provider_executed;
                    } else if (on_early_tool_start orelse on_tool_start) |cb| {
                        cb(callback_ctx, acc.id.items, acc.name.items, null, arguments_json);
                    }
                }
            }

            if (acc.provenance == .provider_executed and !emitted_provider_start) {
                if (on_provider_tool_start) |cb| cb(callback_ctx, acc.name.items);
            }
            try scope.tool_accumulators.append(alloc, acc);
            acc_owned = false;
            if (stream_index) |index| {
                scope.streamed_tool_inputs.items[index].state = .finalized;
                scope.streamed_tool_inputs.items[index].repetition.deinit(alloc);
            }
        } else if (std.mem.eql(u8, event_type, "tool-result")) {
            const result_identity = finalToolIdentity(root.object.get("toolCallId"));
            if (result_identity != .valid) {
                setProviderResultFailure(
                    &provider_result_identity_failure,
                    switch (result_identity) {
                        .absent => .absent,
                        .empty => .empty,
                        .wrong_type => .wrong_type,
                        .valid => unreachable,
                    },
                );
                if (on_stream_tool_start) |cb| cb(callback_ctx, "", "", null, null, false, false);
                continue;
            }

            const result_id = root.object.get("toolCallId").?.string;
            var matched_index: ?usize = null;
            var match_count: usize = 0;
            for (scope.tool_accumulators.items, 0..) |candidate, i| {
                if (candidate.final_identity == .valid and std.mem.eql(u8, candidate.id.items, result_id)) {
                    match_count += 1;
                    matched_index = i;
                }
            }
            if (match_count != 1) {
                setProviderResultFailure(
                    &provider_result_identity_failure,
                    if (match_count == 0) .unmatched else .ambiguous,
                );
                // Latch steering fail-closed on startless or ambiguous tool-result without creating rows.
                if (on_stream_tool_start) |cb| cb(callback_ctx, result_id, "", null, null, false, false);
                continue;
            }

            const acc = &scope.tool_accumulators.items[matched_index.?];
            if (acc.provenance != .provider_executed) {
                setProviderResultFailure(
                    &provider_result_identity_failure,
                    .provenance_contradiction,
                );
                continue;
            }
            if (acc.provider_result_state == .final) {
                setProviderResultFailure(
                    &provider_result_identity_failure,
                    .duplicate_result,
                );
                continue;
            }

            const preliminary = if (root.object.get("preliminary")) |preliminary_value| blk: {
                if (preliminary_value != .bool) {
                    setProviderResultFailure(
                        &provider_result_identity_failure,
                        .malformed_preliminary,
                    );
                    continue;
                }
                break :blk preliminary_value.bool;
            } else false;

            const result_value = root.object.get("result") orelse {
                setProviderResultFailure(
                    &provider_result_identity_failure,
                    .missing_result,
                );
                continue;
            };
            if (result_value == .null) {
                setProviderResultFailure(
                    &provider_result_identity_failure,
                    .missing_result,
                );
                continue;
            }

            const owned_result = try stringifyJsonValueOwned(alloc, result_value);
            if (acc.provider_result) |old_result| alloc.free(old_result);
            acc.provider_result = owned_result;
            acc.provider_result_state = if (preliminary) .none else .final;
            // The reply's end refuses it whole when any call read so far
            // breaks its admission, so none of its calls may show as done
            // before then.
            if (!preliminary) if (on_provider_tool_result) |callback| {
                if (provider_result_identity_failure == null and (admitted_calls == scope.tool_accumulators.items.len or
                    try replyAdmittedSoFar(alloc, scope.tool_accumulators.items)))
                {
                    admitted_calls = scope.tool_accumulators.items.len;
                    callback(callback_ctx, acc.borrowedCall());
                }
            };
        } else if (std.mem.eql(u8, event_type, "finish")) {
            finish_timeout = providerFailureCause(root) == .gateway_stream_timeout;
            const finish_event = parseSseFinishEvent(wiping_alloc, root, &scope.provider_failure_detail) catch |err| switch (err) {
                // A finish fx cannot read ends the stream as one without a
                // finish, so the turn resends it like any stream that ended
                // early.
                error.InvalidProviderFinishReason, error.UnknownProviderFinishReason => {
                    traceSseTermination(resolved_model_trace, "invalid_finish", null);
                    break;
                },
                else => return err,
            };
            finish_reason_holder = finish_event.finish_reason;
            finish_raw = finish_event.raw;
            finish_usage = finish_event.usage;
            finish_initial_input_tokens = finish_event.initial_input_tokens;
            scope.finish_resolved_provider = parseSseResolvedProvider(alloc, root);
            finish_captured_provider = classifySseResolvedProvider(root);
            scope.finish_routed_model = try parseSseRoutedModel(alloc, root, requested_model);
            finish_service_tier = parseSseServiceTier(root);
            finish_token_pass_used_up = parseSseTokenPassUsedUp(root);
            if (comptime experiment_build.included) {
                finish_debit = gateway_charge.read(root);
                if (finish_debit == .malformed) debug_trace.logf("sse", "finish gateway_cost=malformed", .{});
            }
            traceSseTermination(resolved_model_trace, "valid_finish", finish_reason_holder);
            break;
        }
    }

    var completion: types.ModelCompletion = .{};
    scope.completion = &completion;

    if (scope.content_buf.items.len > 0) {
        completion.content = try scope.content_buf.toOwnedSlice(alloc);
    }

    completion.tool_calls = try materializeToolCalls(alloc, scope.tool_accumulators.items);
    // Anthropic ends an on-demand compaction reply with its own stop reason,
    // and the block it wrote is replayed like any finished reply.
    const compaction_finish = finish_reason_holder == .other and std.mem.eql(u8, finish_raw.slice(), "compaction");
    const text_openai = vercel_model_policy.openAITextMetadataForCapture(requested_model, finish_captured_provider, scope.finish_routed_model);
    if (finish_reason_holder == .stop or finish_reason_holder == .tool_calls or compaction_finish) {
        completion.provider_state_json = scope.replay.finish(completion.content orelse "", completion.tool_calls, text_openai) catch |err| switch (err) {
            // The replay writes only to an allocating buffer, not the network.
            error.WriteFailed => return error.OutOfMemory,
            else => return err,
        };
    } else if (finish_reason_holder == .length) {
        // fx runs the calls a cut reply finished, and the next request must
        // carry their provider state, such as Gemini's thought signatures.
        // A part the cut left open, or state over the size cap, cannot be
        // replayed; the next request then goes without provider state, as a
        // cut reply's always did, so a cut reply never fails here.
        completion.provider_state_json = scope.replay.finish(completion.content orelse "", completion.tool_calls, text_openai) catch |err| switch (err) {
            error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
            else => null,
        };
    }

    if (error_event_class) |class| {
        const finish = finishFromErrorEvents(class, finish_reason_holder);
        if (finish != finish_reason_holder) {
            debug_trace.logf("stream", "sse error event decided finish class={s}", .{@tagName(class)});
        }
        finish_reason_holder = finish;
    }
    completion.provider_result_identity_failure = provider_result_identity_failure;
    completion.provider_failure_cause = if (removed_compaction_block)
        .removed_compaction_block
    else
        streamFailureCause(error_event_class, finish_reason_holder, finish_timeout);
    completion.provider_failure_detail = scope.provider_failure_detail.text;
    completion.has_refusal_explanation = scope.provider_failure_detail.from_refusal_explanation;
    completion.refusal_fallback = if (finish_reason_holder == .content_filter) scope.provider_failure_detail.refusal_fallback else .allow;
    scope.provider_failure_detail.text = null;
    completion.generation_id = scope.generation_id;
    scope.generation_id = null;
    completion.resolved_provider = scope.finish_resolved_provider;
    scope.finish_resolved_provider = null;
    completion.routed_model = scope.finish_routed_model;
    scope.finish_routed_model = null;
    completion.service_tier = finish_service_tier;
    completion.token_pass_used_up = finish_token_pass_used_up;
    completion.generation_metadata_invalid = generation_metadata_invalid;
    completion.finish_reason = finish_reason_holder;
    completion.finish_reason_raw = finish_raw;
    completion.usage = finish_usage;
    completion.initial_input_tokens = finish_initial_input_tokens;
    if (comptime experiment_build.included) {
        completion.price = gateway_charge.price(finish_debit, completion.generation_id != null, generation_metadata_invalid);
    }

    debug_trace.logf(
        "stream",
        "sse summary events={d} finish_reason={s} provider_finish_reason={s}",
        .{
            data_event_count,
            finish_reason_label(completion.finish_reason),
            completion.finish_reason_raw.slice(),
        },
    );

    return completion;
}

fn finalToolIdentity(value: ?std.json.Value) types.FinalToolIdentity {
    const actual = value orelse return .absent;
    if (actual != .string) return .wrong_type;
    return if (actual.string.len == 0) .empty else .valid;
}

fn readTraceFileForTest(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{});
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &file, 65536);
}

fn fillUniqueSseAscii(buf: []u8, offset: usize) void {
    for (buf, 0..) |*b, j| {
        const x = (offset +% j) *% 2654435761;
        b.* = @intCast('a' + ((x ^ (x >> 7) ^ (x >> 15)) % 26));
    }
}

test "SSE text capture keeps arena capacity proportional to the retained response" {
    const alloc = std.testing.allocator;
    const chunk_len = 256;
    const chunk_count = 4096;
    const output_bytes = chunk_len * chunk_count;
    const expected = try alloc.alloc(u8, output_bytes);
    defer alloc.free(expected);
    fillUniqueSseAscii(expected, 1);
    var wire: std.Io.Writer.Allocating = .init(alloc);
    defer wire.deinit();
    for (0..chunk_count) |i| {
        const chunk = expected[i * chunk_len .. (i + 1) * chunk_len];
        try wire.writer.print("data: {{\"type\":\"text-delta\",\"delta\":\"{s}\"}}\n\n", .{chunk});
    }
    try wire.writer.writeAll("data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n\n");
    // Disable in-place resize so ArenaAllocator's slab sequence is independent of OS page size.
    var arena = std.heap.ArenaAllocator.init(testing_allocator.no_resize);
    defer arena.deinit();
    var reader = std.Io.Reader.fixed(wire.written());
    var cancelled = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn discard(_: *anyopaque, _: []const u8) void {}
    };
    var completion = try consumeGatewaySseStream(arena.allocator(), &reader, undefined, Noop.discard, null, null, null, null, null, null, &cancelled, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(arena.allocator(), &completion);
    try std.testing.expectEqualStrings(expected, completion.content.?);
    try std.testing.expect(arena.queryCapacity() <= output_bytes * 4);
}

test "provider framing assembles Gateway data fields" {
    for ([_][]const u8{
        "data:{\"type\":\"text-delta\",\"delta\":\"EXPECTED_FINAL\"}\n\n",
        "data: {\"type\":\"text-delta\",\ndata: \"delta\":\"EXPECTED_FINAL\"}\n\n",
    }) |answer| {
        errdefer std.debug.print("failed case: {s}\n", .{answer});
        const payload = try std.mem.concat(std.testing.allocator, u8, &.{
            "data: {\"type\":\"text-delta\",\"delta\":\"CONTROL_PREFIX\\n\"}\n\n",
            answer,
            "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n\n",
        });
        defer std.testing.allocator.free(payload);
        var reader = std.Io.Reader.fixed(payload);
        var cancelled = std.atomic.Value(bool).init(false);
        const Noop = struct {
            fn chunk(_: *anyopaque, _: []const u8) void {}
        };
        var completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancelled, null, .{}, null, null, .{});
        defer deinitGatewayCompletion(std.testing.allocator, &completion);
        try std.testing.expectEqualStrings("CONTROL_PREFIX\nEXPECTED_FINAL", completion.content.?);
    }
}

test "provider framing rejects a Gateway event nested past the depth limit" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const path = try std.Io.Dir.path.join(alloc, &.{ root, "deep-sse.log" });
    defer alloc.free(path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, path, "sse");
    // A tool input 300 levels deep aborted fx when it was serialized.
    const deep_input = text_utils.repeat("{\"a\":", 300) ++ "0" ++ text_utils.repeat("}", 300);
    var reader = std.Io.Reader.fixed("data: {\"type\":\"tool-call\",\"toolCallId\":\"deep\",\"toolName\":\"read_file\",\"input\":" ++ deep_input ++ "}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"tool-calls\"}}\n\n");
    var cancelled = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };
    try std.testing.expectError(error.InvalidGatewaySseEvent, consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancelled, null, .{}, null, null, .{}));
    debug_trace.shutdown();
    const trace = try readTraceFileForTest(alloc, path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "event type=too_deep") != null);
}

test "provider framing rejects malformed Gateway JSON" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const path = try std.Io.Dir.path.join(alloc, &.{ root, "malformed-sse.log" });
    defer alloc.free(path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, path, "sse");
    var reader = std.Io.Reader.fixed("data: {not-json}\n\ndata: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n\n");
    var cancelled = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };
    // Malformed, not too deep: the caller resends it like a dropped stream.
    try std.testing.expectError(error.MalformedGatewaySseEvent, consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancelled, null, .{}, null, null, .{}));
    debug_trace.shutdown();
    const trace = try readTraceFileForTest(alloc, path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "event type=invalid") != null);
    try std.testing.expect(std.mem.find(u8, trace, "not-json") == null);
}

test "consumeSseStream preserves provider finish_reason" {
    const payload =
        "data: {\"type\":\"text-delta\",\"id\":\"t1\",\"delta\":\"Hola\"}\n" ++
        "\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"length\",\"raw\":\"length\"},\"usage\":{\"inputTokens\":{\"total\":10},\"outputTokens\":{\"total\":5}}}\n" ++
        "\n" ++
        "data: [DONE]\n" ++
        "\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);

    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };

    const completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer if (completion.content) |content| std.testing.allocator.free(content);

    try std.testing.expectEqualStrings("Hola", completion.content.?);
    try std.testing.expectEqual(types.ProviderFinishReason.length, completion.finish_reason.?);
}

test "consumeSseStream captures generation identity metadata" {
    const payload =
        "data: {\"type\":\"response-metadata\",\"modelId\":\"provider/resolved\"}\n\n" ++
        "data: {\"type\":\"text-start\",\"id\":\"t1\",\"providerMetadata\":{\"gateway\":{\"generationId\":\"gen_01ARZ3NDEKTSV4RRFFQ69G5FAV\"}}}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"},\"usage\":{\"inputTokens\":{\"total\":1},\"outputTokens\":{\"total\":2}}}\n\n";
    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };

    var completion = try consumeGatewaySseStream(
        std.testing.allocator,
        &reader,
        undefined,
        Noop.chunk,
        null,
        null,
        null,
        null,
        null,
        null,
        &cancel_flag,
        null,
        .{},
        null,
        null,
        .{},
    );
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqualStrings(
        "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        completion.generation_id.?,
    );
    try std.testing.expect(!completion.generation_metadata_invalid);
}

test "consumeSseStream accepts response-metadata model IDs up to durable_model.max_bytes" {
    const alloc = std.testing.allocator;
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };
    const lengths = [_]usize{ 300, durable_model.max_bytes, durable_model.max_bytes + 1 };
    for (lengths) |model_len| {
        errdefer std.debug.print("failed case: {d}\n", .{model_len});
        const model_id = try alloc.alloc(u8, model_len);
        defer alloc.free(model_id);
        @memset(model_id, 'm');
        const payload = try alloc.print(
            "data: {{\"type\":\"response-metadata\",\"modelId\":\"{s}\"}}\n\n" ++
                "data: {{\"type\":\"finish\",\"finishReason\":{{\"unified\":\"stop\"}}}}\n\n",
            .{model_id},
        );
        defer alloc.free(payload);
        var reader = std.Io.Reader.fixed(payload);
        var cancel_flag = std.atomic.Value(bool).init(false);
        var completion = try consumeGatewaySseStream(alloc, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
        defer deinitGatewayCompletion(alloc, &completion);
        try std.testing.expectEqual(model_len > durable_model.max_bytes, completion.generation_metadata_invalid);
    }
}

test "consumeSseStream captures the resolved routing provider" {
    const alloc = std.testing.allocator;
    const payload =
        "data: {\"type\":\"text-start\",\"id\":\"t1\"}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"},\"usage\":{\"inputTokens\":{\"total\":1},\"outputTokens\":{\"total\":2}},\"providerMetadata\":{\"gateway\":{\"routing\":{\"originalModelId\":\"anthropic/claude-sonnet-5\",\"resolvedProvider\":\"bedrock\",\"canonicalSlug\":\"anthropic/claude-sonnet-5\",\"finalProvider\":\"bedrock\"}}}}\n\n";
    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };
    var completion = try consumeGatewaySseStream(alloc, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(alloc, &completion);
    try std.testing.expectEqualStrings("bedrock", completion.resolved_provider.?);

    const without_routing =
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"},\"usage\":{\"inputTokens\":{\"total\":1},\"outputTokens\":{\"total\":2}}}\n\n";
    var second_reader = std.Io.Reader.fixed(without_routing);
    var second_completion = try consumeGatewaySseStream(alloc, &second_reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(alloc, &second_completion);
    try std.testing.expect(second_completion.resolved_provider == null);
}

test "a finish's routing says the Token Pass was used up only for a skipped token-pass attempt with the used-up reason" {
    const alloc = std.testing.allocator;
    const used_up_attempt = "{\"credentialType\":\"system\",\"provider\":\"token-pass\",\"reason\":\"token_pass_exhausted\"}";
    const Case = struct { name: []const u8, metadata: []const u8, expected: bool };
    const cases = [_]Case{
        .{ .name = "skipped used-up pass", .expected = true, .metadata = "{\"gateway\":{\"routing\":{\"originalModelId\":\"deepseek/deepseek-v4.1-flash\",\"finalProvider\":\"deepseek\",\"skippedProviderAttempts\":[" ++ used_up_attempt ++ "]}}}" },
        .{ .name = "after another skipped attempt", .expected = true, .metadata = "{\"gateway\":{\"routing\":{\"finalProvider\":\"deepseek\",\"skippedProviderAttempts\":[{\"provider\":\"baseten\",\"reason\":\"rate_limited\"}," ++ used_up_attempt ++ "]}}}" },
        .{ .name = "no final provider named", .expected = true, .metadata = "{\"gateway\":{\"routing\":{\"skippedProviderAttempts\":[" ++ used_up_attempt ++ "]}}}" },
        .{ .name = "served by the pass", .expected = false, .metadata = "{\"gateway\":{\"routing\":{\"finalProvider\":\"token-pass\"}}}" },
        .{ .name = "final provider token-pass despite the skip", .expected = false, .metadata = "{\"gateway\":{\"routing\":{\"finalProvider\":\"Token-Pass\",\"skippedProviderAttempts\":[" ++ used_up_attempt ++ "]}}}" },
        .{ .name = "no skipped attempts", .expected = false, .metadata = "{\"gateway\":{\"routing\":{\"finalProvider\":\"deepseek\"}}}" },
        .{ .name = "empty skipped attempts", .expected = false, .metadata = "{\"gateway\":{\"routing\":{\"finalProvider\":\"deepseek\",\"skippedProviderAttempts\":[]}}}" },
        .{ .name = "token-pass skipped for another reason", .expected = false, .metadata = "{\"gateway\":{\"routing\":{\"finalProvider\":\"deepseek\",\"skippedProviderAttempts\":[{\"provider\":\"token-pass\",\"reason\":\"model_not_featured\"}]}}}" },
        .{ .name = "another provider skipped as used up", .expected = false, .metadata = "{\"gateway\":{\"routing\":{\"finalProvider\":\"deepseek\",\"skippedProviderAttempts\":[{\"provider\":\"baseten\",\"reason\":\"token_pass_exhausted\"}]}}}" },
        .{ .name = "no routing", .expected = false, .metadata = "{\"gateway\":{\"generationId\":\"gen_01ARZ3NDEKTSV4RRFFQ69G5FAV\"}}" },
        .{ .name = "routing is not an object", .expected = false, .metadata = "{\"gateway\":{\"routing\":[" ++ used_up_attempt ++ "]}}" },
        .{ .name = "skipped attempts is an object", .expected = false, .metadata = "{\"gateway\":{\"routing\":{\"skippedProviderAttempts\":" ++ used_up_attempt ++ "}}}" },
        .{ .name = "skipped attempts is a string", .expected = false, .metadata = "{\"gateway\":{\"routing\":{\"skippedProviderAttempts\":\"token_pass_exhausted\"}}}" },
        .{ .name = "an attempt that is not an object", .expected = false, .metadata = "{\"gateway\":{\"routing\":{\"skippedProviderAttempts\":[\"token-pass\",null,7]}}}" },
        .{ .name = "a provider that is not a string", .expected = false, .metadata = "{\"gateway\":{\"routing\":{\"skippedProviderAttempts\":[{\"provider\":[\"token-pass\"],\"reason\":\"token_pass_exhausted\"}]}}}" },
        .{ .name = "a reason that is not a string", .expected = false, .metadata = "{\"gateway\":{\"routing\":{\"skippedProviderAttempts\":[{\"provider\":\"token-pass\",\"reason\":1}]}}}" },
        .{ .name = "an attempt with no reason", .expected = false, .metadata = "{\"gateway\":{\"routing\":{\"skippedProviderAttempts\":[{\"provider\":\"token-pass\"}]}}}" },
        .{ .name = "a final provider that is not a string", .expected = true, .metadata = "{\"gateway\":{\"routing\":{\"finalProvider\":7,\"skippedProviderAttempts\":[" ++ used_up_attempt ++ "]}}}" },
        .{ .name = "gateway is not an object", .expected = false, .metadata = "{\"gateway\":\"token_pass_exhausted\"}" },
        .{ .name = "metadata is not an object", .expected = false, .metadata = "null" },
    };
    for (cases) |case| {
        errdefer std.debug.print("case {s}\n", .{case.name});
        const finish = try alloc.print("{{\"type\":\"finish\",\"finishReason\":{{\"unified\":\"stop\"}},\"providerMetadata\":{s}}}", .{case.metadata});
        defer alloc.free(finish);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, finish, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(case.expected, parseSseTokenPassUsedUp(parsed.value));
    }
    // A finish with no provider metadata at all, or not an object.
    var bare = try std.json.parseFromSlice(std.json.Value, alloc, "{\"type\":\"finish\"}", .{});
    defer bare.deinit();
    try std.testing.expect(!parseSseTokenPassUsedUp(bare.value));
    var scalar = try std.json.parseFromSlice(std.json.Value, alloc, "\"finish\"", .{});
    defer scalar.deinit();
    try std.testing.expect(!parseSseTokenPassUsedUp(scalar.value));
}

test "a finish's routing reads oversized attempts as not the used-up pass, and finds the used-up one behind many others" {
    const alloc = std.testing.allocator;
    const long_word: [64 * 1024]u8 = @splat('x');
    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(alloc);
    try many.appendSlice(alloc, "{\"providerMetadata\":{\"gateway\":{\"routing\":{\"finalProvider\":\"deepseek\",\"skippedProviderAttempts\":[");
    for (0..10_000) |_| try many.appendSlice(alloc, "{\"provider\":\"baseten\",\"reason\":\"rate_limited\"},");
    // Oversized texts: the provider and reason must match exactly.
    try many.print(alloc, "{{\"provider\":\"token-pass{s}\",\"reason\":\"token_pass_exhausted\"}},", .{&long_word});
    try many.print(alloc, "{{\"provider\":\"token-pass\",\"reason\":\"token_pass_exhausted{s}\"}}", .{&long_word});
    const without_end = many.items.len;
    try many.appendSlice(alloc, "]}}}}");
    var without = try std.json.parseFromSlice(std.json.Value, alloc, many.items, .{});
    defer without.deinit();
    try std.testing.expect(!parseSseTokenPassUsedUp(without.value));

    many.shrinkRetainingCapacity(without_end);
    try many.appendSlice(alloc, ",{\"provider\":\"token-pass\",\"reason\":\"token_pass_exhausted\"}]}}}}");
    var with = try std.json.parseFromSlice(std.json.Value, alloc, many.items, .{});
    defer with.deinit();
    try std.testing.expect(parseSseTokenPassUsedUp(with.value));
}

test "consumeSseStream marks a reply AI Gateway credit paid for because the Token Pass is used up" {
    const alloc = std.testing.allocator;
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };
    const Case = struct { routing: []const u8, expected: bool };
    const cases = [_]Case{
        .{ .routing = "{\"finalProvider\":\"deepseek\",\"skippedProviderAttempts\":[{\"credentialType\":\"system\",\"provider\":\"token-pass\",\"reason\":\"token_pass_exhausted\"}]}", .expected = true },
        .{ .routing = "{\"finalProvider\":\"token-pass\"}", .expected = false },
        .{ .routing = "{\"finalProvider\":\"deepseek\"}", .expected = false },
    };
    for (cases) |case| {
        const payload = try alloc.print(
            "data: {{\"type\":\"text-delta\",\"id\":\"t1\",\"delta\":\"hi\"}}\n\n" ++
                "data: {{\"type\":\"finish\",\"finishReason\":{{\"unified\":\"stop\"}},\"providerMetadata\":{{\"gateway\":{{\"routing\":{s}}}}}}}\n\n",
            .{case.routing},
        );
        defer alloc.free(payload);
        var reader = std.Io.Reader.fixed(payload);
        var cancel_flag = std.atomic.Value(bool).init(false);
        var completion = try consumeGatewaySseStream(alloc, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
        defer deinitGatewayCompletion(alloc, &completion);
        try std.testing.expectEqual(case.expected, completion.token_pass_used_up);
        try std.testing.expectEqual(types.ProviderFinishReason.stop, completion.finish_reason.?);
    }

    // A stream that ends without a finish says nothing about Token Pass.
    var reader = std.Io.Reader.fixed("data: {\"type\":\"text-delta\",\"id\":\"t1\",\"delta\":\"hi\"}\n\n");
    var cancel_flag = std.atomic.Value(bool).init(false);
    var completion = try consumeGatewaySseStream(alloc, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(alloc, &completion);
    try std.testing.expect(!completion.token_pass_used_up);
}

test "a reply to an alias keeps the model the gateway routed it to, and every other reply keeps none" {
    const alloc = std.testing.allocator;
    const Case = struct { requested: ?[]const u8, routing: []const u8, expected: ?[]const u8 };
    const cases = [_]Case{
        .{ .requested = "router/coding", .routing = ",\"routing\":{\"canonicalSlug\":\"openai/gpt-5\",\"finalProvider\":\"openai\"}", .expected = "openai/gpt-5" },
        .{ .requested = "vercel/v0-1.5-md", .routing = ",\"routing\":{\"canonicalSlug\":\"anthropic/claude-sonnet-4.5\"}", .expected = "anthropic/claude-sonnet-4.5" },
        .{ .requested = "vmc/team-alias", .routing = ",\"routing\":{\"canonicalSlug\":\"google/gemini-4-argon\"}", .expected = "google/gemini-4-argon" },
        .{ .requested = "vmc/team-alias", .routing = ",\"routing\":{\"canonicalSlug\":\"vmc/team-alias\"}", .expected = null },
        .{ .requested = "vmc/team-alias", .routing = ",\"routing\":{\"finalProvider\":\"openai\"}", .expected = null },
        .{ .requested = "vmc/team-alias", .routing = "", .expected = null },
        .{ .requested = "vmc/team-alias", .routing = ",\"routing\":{\"canonicalSlug\":7}", .expected = null },
        .{ .requested = "vmc/team-alias", .routing = ",\"routing\":{\"canonicalSlug\":\"\"}", .expected = null },
        .{ .requested = "vmc/team-alias", .routing = ",\"routing\":{\"canonicalSlug\":\"openai/gpt-5\\u001b[2J\"}", .expected = null },
        .{ .requested = "vmc/team-alias", .routing = ",\"routing\":\"openai/gpt-5\"", .expected = null },
        .{ .requested = "anthropic/claude-opus-4.8-fast", .routing = ",\"routing\":{\"canonicalSlug\":\"anthropic/claude-opus-4.8\"}", .expected = null },
        .{ .requested = null, .routing = ",\"routing\":{\"canonicalSlug\":\"openai/gpt-5\"}", .expected = null },
    };
    for (cases, 0..) |case, index| {
        errdefer std.debug.print("failed case: {d}\n", .{index});
        const payload = try alloc.print(
            "data: {{\"type\":\"text-start\",\"id\":\"t1\"}}\n\n" ++
                "data: {{\"type\":\"text-delta\",\"id\":\"t1\",\"delta\":\"hi\"}}\n\n" ++
                "data: {{\"type\":\"finish\",\"finishReason\":{{\"unified\":\"stop\"}},\"providerMetadata\":{{\"gateway\":{{\"generationId\":\"gen_01JC7P5XQ2M8VZ000000000001\"{s}}}}}}}\n\n",
            .{case.routing},
        );
        defer alloc.free(payload);
        var reader = std.Io.Reader.fixed(payload);
        var cancel_flag = std.atomic.Value(bool).init(false);
        const Noop = struct {
            fn chunk(_: *anyopaque, _: []const u8) void {}
        };
        var completion = try consumeGatewaySseStream(alloc, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, case.requested, .{});
        defer deinitGatewayCompletion(alloc, &completion);
        try std.testing.expectEqual(types.ProviderFinishReason.stop, completion.finish_reason.?);
        try std.testing.expectEqualStrings("hi", completion.content.?);
        if (case.expected) |expected| {
            try std.testing.expectEqualStrings(expected, completion.routed_model.?);
        } else {
            try std.testing.expect(completion.routed_model == null);
        }
    }
}

const stream_fuzz = @import("stream_fuzz_testing.zig");

/// The model a fuzzed stream's request names: an alias, whose routed model
/// fx keeps; a Claude that writes progress updates, whose reasoning is reply
/// text; or none.
const fuzzed_stream_models = [_]?[]const u8{ "router/coding", "anthropic/claude-opus-5.5", null };

fn fuzzGatewayChunkedStream(_: void, smith: *std.testing.Smith) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var reasoning: stream_fuzz.Text = .{};
    try reasoning.generate(arena, smith, "", "", false);
    var content: stream_fuzz.Text = .{};
    try content.generate(arena, smith, "", "", false);
    // A second reasoning block after the text, as a model writes a note
    // after its first words.
    var late_reasoning: stream_fuzz.Text = .{};
    try late_reasoning.generate(arena, smith, "", "", false);
    const with_tool = smith.boolWeighted(1, 1);
    var arguments: stream_fuzz.Text = .{};
    try arguments.generate(arena, smith, "{\"path\":\"", "\"}", true);
    // The model the finish says the gateway routed the request to, and
    // whether the request named an alias, which is when fx keeps it.
    var routed_slug: stream_fuzz.Text = .{};
    try routed_slug.generate(arena, smith, "", "", false);
    const requested = fuzzed_stream_models[smith.index(fuzzed_stream_models.len)];
    const writes_updates = if (requested) |model| vercel_model_policy.writesProgressUpdates(model) else false;

    var wire_buffer: std.Io.Writer.Allocating = .init(arena);
    const wire = &wire_buffer.writer;
    if (reasoning.text.items.len > 0) {
        for (try reasoning.pieces(arena)) |piece| {
            try stream_fuzz.appendEvent(wire, smith, "{{\"type\":\"reasoning-delta\",\"id\":\"r1\",\"delta\":{f}}}", piece);
        }
    }
    if (content.text.items.len > 0) {
        for (try content.pieces(arena)) |piece| {
            try stream_fuzz.appendEvent(wire, smith, "{{\"type\":\"text-delta\",\"id\":\"t1\",\"delta\":{f}}}", piece);
        }
    }
    if (late_reasoning.text.items.len > 0) {
        for (try late_reasoning.pieces(arena)) |piece| {
            try stream_fuzz.appendEvent(wire, smith, "{{\"type\":\"reasoning-delta\",\"id\":\"r2\",\"delta\":{f}}}", piece);
        }
    }
    if (with_tool) {
        try wire.writeAll("data: {\"type\":\"tool-input-start\",\"id\":\"c1\",\"toolName\":\"read_file\"}\n\n");
        for (try arguments.pieces(arena)) |piece| {
            try stream_fuzz.appendEvent(wire, smith, "{{\"type\":\"tool-input-delta\",\"id\":\"c1\",\"delta\":{f}}}", piece);
        }
        try wire.print("data: {{\"type\":\"tool-call\",\"toolCallId\":\"c1\",\"toolName\":\"read_file\",\"input\":{s}}}\n\n", .{arguments.text.items});
    }
    const read_buffer = try stream_fuzz.readBuffer(arena, smith);
    // Read after every value the saved inputs hold, so each still replays
    // its case: the debit the finish names, as a JSON string or a number,
    // and whether the stream names its generation (`gateway_charge.zig`).
    var debit: stream_fuzz.Text = .{};
    try debit.generate(arena, smith, "", "", false);
    const debit_as_number = smith.boolWeighted(1, 4);
    const named = smith.boolWeighted(1, 1);
    try wire.print(
        "data: {{\"type\":\"finish\",\"finishReason\":{{\"unified\":\"{s}\"}},\"providerMetadata\":{{\"gateway\":{{{s}\"cost\":\"0.011\",\"surchargeCost\":\"0.001\",\"gatewayCost\":",
        .{ if (with_tool) "tool-calls" else "stop", if (named) "\"generationId\":\"" ++ charge_generation_id ++ "\"," else "" },
    );
    if (debit_as_number) try wire.writeAll("0.012") else try wire.print("{f}", .{std.json.fmt(debit.text.items, .{})});
    try wire.print(",\"routing\":{{\"canonicalSlug\":{f}}}}}}}}}\n\ndata: [DONE]\n\n", .{std.json.fmt(routed_slug.text.items, .{})});

    var fixed = std.Io.Reader.fixed(wire_buffer.written());
    var source = fixed.limited(.unlimited, read_buffer);
    var deltas: stream_fuzz.Deltas = .{ .alloc = arena };
    var cancelled = std.atomic.Value(bool).init(false);
    var completion = try consumeSseStreamBounded(std.testing.allocator, &source.interface, &deltas, stream_fuzz.Deltas.onContent, null, null, null, stream_fuzz.Deltas.onReasoning, null, null, null, null, null, &cancelled, null, null, null, max_sse_aggregate_bytes, null, .{}, stream_fuzz.held_key, requested, .{});
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    const streamed = try std.mem.concat(arena, u8, &.{ reasoning.text.items, content.text.items, late_reasoning.text.items });
    if (writes_updates) {
        try std.testing.expectEqualStrings(streamed, completion.content orelse "");
        try deltas.expectEqual(streamed, "");
    } else {
        try std.testing.expectEqualStrings(content.text.items, completion.content orelse "");
        try deltas.expectEqual(content.text.items, try std.mem.concat(arena, u8, &.{ reasoning.text.items, late_reasoning.text.items }));
    }
    try stream_fuzz.expectToolCall(completion.tool_calls, with_tool, "c1", arguments.text.items);
    try expectNextRequestSendsEachByteOnce(arena, completion, streamed, writes_updates);
    // A routed model is kept for an alias only, whole, as safe text that names another model.
    const slug = routed_slug.text.items;
    const kept = requested != null and vercel_model_policy.namesAlias(requested.?) and types.validModelCallText(slug) and served_model.differs(requested.?, slug);
    if (kept) {
        try std.testing.expectEqualStrings(slug, completion.routed_model orelse return error.TestExpectedRoutedModel);
    } else {
        try std.testing.expect(completion.routed_model == null);
    }
    // The price is the debit when it reads as a decimal string, never zero
    // from a malformed one, and pending while a named generation can still
    // confirm it.
    const confirmed: ?session_usage.Decimal = if (debit_as_number) null else session_usage.parseDecimal(debit.text.items) catch null;
    if (confirmed) |amount| {
        try std.testing.expectEqual(amount.pico, completion.price.reported.value.pico);
    } else if (named) {
        try std.testing.expectEqual(session_usage.Price.pending, completion.price);
    } else {
        try std.testing.expectEqual(session_usage.Price.unavailable, completion.price);
    }
}

/// The request after a fuzzed stream sends each byte the stream showed, its
/// reasoning and its text, once and in stream order. Without its reasoning,
/// a model's progress updates go back as the reply's own text.
fn expectNextRequestSendsEachByteOnce(arena: std.mem.Allocator, completion: types.ModelCompletion, streamed: []const u8, writes_updates: bool) !void {
    const replay: ?types.ProviderReplay = if (completion.provider_state_json) |parts|
        .{ .source = .{ .provider = .gateway, .model = "fuzzed/model" }, .parts_json = parts }
    else
        null;
    try std.testing.expectEqualStrings(streamed, try sentAssistantText(arena, completion, replay));
    if (!writes_updates) return;
    const without_reasoning = try vercel_protocol.selectReplayParts(arena, replay, completion.tool_calls, true, false);
    try std.testing.expectEqualStrings(completion.content orelse "", try sentAssistantText(arena, completion, without_reasoning));
}

/// The text and reasoning that the request after `completion` sends for its
/// reply, joined in the order sent. Allocated in `arena`.
fn sentAssistantText(arena: std.mem.Allocator, completion: types.ModelCompletion, replay: ?types.ProviderReplay) ![]const u8 {
    var messages: std.ArrayList(types.ChatMessage) = .empty;
    try messages.append(arena, .{ .role = .user, .content = "go" });
    try messages.append(arena, .{ .role = .assistant, .content = completion.content orelse "", .tool_calls = completion.tool_calls, .provider_replay = replay });
    for (completion.tool_calls) |call| {
        try messages.append(arena, .{ .role = .tool, .tool_call_id = call.id, .tool_name = call.name, .content = "result" });
    }
    const body = try vercel_protocol.buildGatewayRequestBodyWithOptionsAndOutputLimit(arena, "[]", messages.items, .{}, .auto, null);
    const sent = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
    const prompt = sent.object.get("prompt").?.array.items;
    var text: std.ArrayList(u8) = .empty;
    if (prompt.len < 2 or !std.mem.eql(u8, prompt[1].object.get("role").?.string, "assistant")) return text.items;
    const content = prompt[1].object.get("content").?;
    if (content == .string) {
        try text.appendSlice(arena, content.string);
        return text.items;
    }
    for (content.array.items) |part| {
        const kind = part.object.get("type").?.string;
        if (std.mem.eql(u8, kind, "text") or std.mem.eql(u8, kind, "reasoning")) {
            try text.appendSlice(arena, part.object.get("text").?.string);
        }
    }
    return text.items;
}

/// One Gateway event's data from fuzzed bytes: raw bytes, a valid event cut
/// short at a fuzzed point, or brackets nested to a fuzzed depth, so each
/// way an event can end a stream comes up often.
fn fuzzedGatewayEventData(arena: std.mem.Allocator, smith: *std.testing.Smith) ![]u8 {
    var data: std.ArrayList(u8) = .empty;
    switch (smith.valueRangeAtMost(u8, 0, 2)) {
        0 => {
            var raw: [96]u8 = undefined;
            try data.appendSlice(arena, raw[0..smith.slice(&raw)]);
        },
        1 => {
            const event = "{\"type\":\"text-delta\",\"id\":\"t1\",\"delta\":\"part\"}";
            try data.appendSlice(arena, event[0..smith.valueRangeAtMost(u8, 0, event.len)]);
        },
        else => {
            const depth = smith.valueRangeAtMost(u8, 0, json_depth.max_depth + 8);
            const closers = smith.valueRangeAtMost(u8, 0, depth);
            try data.appendNTimes(arena, '[', depth);
            try data.appendNTimes(arena, ']', closers);
        },
    }
    // One data line, so one event.
    for (data.items) |*byte| if (byte.* == '\n' or byte.* == '\r') {
        byte.* = ' ';
    };
    return data.items;
}

fn gatewayEventOutcome(wire: []const u8, read_buffer: []u8) anyerror!void {
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };
    var fixed = std.Io.Reader.fixed(wire);
    var source = fixed.limited(.unlimited, read_buffer);
    var cancelled = std.atomic.Value(bool).init(false);
    var completion = try consumeGatewaySseStream(std.testing.allocator, &source.interface, undefined, Noop.chunk, null, null, null, null, null, null, &cancelled, null, .{}, null, null, .{});
    deinitGatewayCompletion(std.testing.allocator, &completion);
}

fn fuzzGatewayEventClass(_: void, smith: *std.testing.Smith) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const data = try fuzzedGatewayEventData(arena, smith);
    const json_text = std.mem.trim(u8, data, " \t");
    // An empty data line is skipped and `[DONE]` ends the stream.
    if (json_text.len == 0 or std.mem.eql(u8, json_text, "[DONE]")) return;
    const wire = try arena.print("data: {s}\n\ndata: {{\"type\":\"finish\",\"finishReason\":{{\"unified\":\"stop\"}}}}\n\n", .{data});

    var whole: [4096]u8 = undefined;
    const outcome = gatewayEventOutcome(wire, &whole);
    // The class of an event never depends on how its bytes arrive.
    const cut = gatewayEventOutcome(wire, try stream_fuzz.readBuffer(arena, smith));
    const name = struct {
        fn of(result: anyerror!void) []const u8 {
            return if (result) "ok" else |err| @errorName(err);
        }
    }.of;
    try std.testing.expectEqualStrings(name(outcome), name(cut));

    if (json_depth.exceeds(json_text)) {
        // Too deep to parse safely: no resend can fix it.
        try std.testing.expectError(error.InvalidGatewaySseEvent, outcome);
    } else if (std.json.parseFromSliceLeaky(std.json.Value, arena, json_text, .{})) |_| {
        // Readable JSON is never taken for a damaged event.
        if (outcome) |_| {} else |err| try std.testing.expect(err != error.MalformedGatewaySseEvent);
    } else |err| if (err == error.DuplicateField) {
        // Valid JSON fx refuses: resending would get the same event back.
        try std.testing.expectError(error.InvalidGatewaySseEvent, outcome);
    } else {
        // Damaged on the wire: resent as an unreadable reply.
        try std.testing.expectError(error.MalformedGatewaySseEvent, outcome);
        try std.testing.expect(networkFailureEvidence(error.MalformedGatewaySseEvent, .possibly_sent) != null);
    }
}

test "a Gateway event that is not JSON is resent, a too-deep or duplicate-key one ends the turn, however its bytes arrive" {
    try std.testing.fuzz({}, fuzzGatewayEventClass, .{
        .corpus = &(.{""} ++ @import("fuzz_corpus").gateway_event_class.*),
    });
}

fn fuzzGatewayErrorShowsNoKeyPiece(_: void, smith: *std.testing.Smith) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = try stream_fuzz.heldKeyText(arena, smith, 2 * provider_failure_detail_max_bytes);
    const shapes = [_][]const u8{
        "data: {{\"type\":\"error\",\"error\":{{\"code\":\"invalid_api_key\",\"message\":{f}}}}}\n\n",
        "data: {{\"type\":\"error\",\"error\":{f}}}\n\n",
        "data: {{\"type\":\"error\",\"error\":{{\"message\":{f}}}}}\n\n",
        "data: {{\"type\":\"finish\",\"finishReason\":{{\"unified\":\"content-filter\"}},\"providerMetadata\":{{\"anthropic\":{{\"stopDetails\":{{\"explanation\":{f}}}}}}}}}\n\n",
    };
    const cats = [_][]const u8{ "\"cyber\"", "\"reasoning_extraction\"", "\"general_harms\"", "\"future_cat\"", "null", "42" };
    const choice = smith.index(shapes.len + 1);
    const wire = if (choice == shapes.len)
        try arena.print("data: {{\"type\":\"finish\",\"finishReason\":{{\"unified\":\"content-filter\",\"raw\":\"refusal\"}},\"providerMetadata\":{{\"anthropic\":{{\"stopDetails\":{{\"category\":{s},\"explanation\":{f}}}}}}}}}\n\n", .{ cats[smith.index(cats.len)], std.json.fmt(text, .{}) })
    else switch (choice) {
        inline 0...shapes.len - 1 => |shape| try arena.print(shapes[shape], .{std.json.fmt(text, .{})}),
        else => unreachable,
    };
    const read_buffer = try stream_fuzz.readBuffer(arena, smith);
    var fixed = std.Io.Reader.fixed(try std.mem.concat(arena, u8, &.{ wire, test_error_finish }));
    var source = fixed.limited(.unlimited, read_buffer);
    var deltas: stream_fuzz.Deltas = .{ .alloc = arena };
    var cancelled = std.atomic.Value(bool).init(false);
    var completion = try consumeSseStreamBounded(std.testing.allocator, &source.interface, &deltas, stream_fuzz.Deltas.onContent, null, null, null, stream_fuzz.Deltas.onReasoning, null, null, null, null, null, &cancelled, null, null, null, max_sse_aggregate_bytes, null, .{}, stream_fuzz.held_key, null, .{});
    defer deinitGatewayCompletion(std.testing.allocator, &completion);
    try stream_fuzz.expectNoPieceOf(completion.provider_failure_detail orelse "", stream_fuzz.held_key);
}

test "a Gateway error detail masks a key that starts or ends with a space before it trims the detail" {
    // A trim before the mask would take the key's edge space and leave the
    // rest of the key, which no mask then finds whole.
    const cases = [_]struct { key: []const u8, wire: []const u8 }{
        // A message ends the detail, so its trailing space is the detail's last byte.
        .{ .key = "QZJX0VWKY7 ", .wire = "data: {\"type\":\"error\",\"error\":\"refused QZJX0VWKY7 \"}\n\n" },
        // A code alone is the whole detail, so its leading space is the detail's first byte.
        .{ .key = " QZJX0VWKY7", .wire = "data: {\"type\":\"error\",\"error\":{\"code\":\" QZJX0VWKY7\"}}\n\n" },
    };
    inline for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.wire});
        var fixed = std.Io.Reader.fixed(case.wire ++ test_error_finish);
        var deltas: stream_fuzz.Deltas = .{ .alloc = std.testing.allocator };
        var cancelled = std.atomic.Value(bool).init(false);
        var completion = try consumeSseStreamBounded(std.testing.allocator, &fixed, &deltas, stream_fuzz.Deltas.onContent, null, null, null, stream_fuzz.Deltas.onReasoning, null, null, null, null, null, &cancelled, null, null, null, max_sse_aggregate_bytes, null, .{}, case.key, null, .{});
        defer deinitGatewayCompletion(std.testing.allocator, &completion);
        const detail = completion.provider_failure_detail orelse return error.TestExpectedDetail;
        try stream_fuzz.expectNoPieceOf(detail, "QZJX0VWKY7");
    }
}

test "a Gateway error event shows no piece of the held key, wherever the key falls and however the stream is read" {
    const fuzz_seed = @import("fuzz_seed");
    const seeds = [_][]const u8{
        // The key across the detail's cut, after the code.
        fuzz_seed.encode(&.{ .{ .bytes = &@as([700]u8, @splat('x')) }, .{ .int = 1 }, .{ .int = provider_failure_detail_max_bytes - 25 }, .{ .int = 0 }, .{ .int = 7 } }),
        // Spaces before the key, which the detail trims.
        fuzz_seed.encode(&.{ .{ .bytes = &@as([40]u8, @splat(0xc0)) }, .{ .int = 2 }, .{ .int = 40 }, .{ .int = 40 }, .{ .int = 1 }, .{ .int = 1 } }),
        // A refusal explanation quotes the key across the display limit.
        fuzz_seed.encode(&.{ .{ .bytes = &@as([700]u8, @splat('x')) }, .{ .int = 1 }, .{ .int = provider_failure_detail_max_bytes - 4 }, .{ .int = 3 }, .{ .int = 7 } }),
        // A categorized refusal explanation quotes the key across the display limit (4 bytes survive before "...").
        fuzz_seed.encode(&.{ .{ .bytes = &@as([700]u8, @splat('x')) }, .{ .int = 1 }, .{ .int = provider_failure_detail_max_bytes - 7 }, .{ .int = 4 }, .{ .int = 1 }, .{ .int = 7 } }),
    };
    try fuzz_seed.expectSeedsReadWhole({}, fuzzGatewayErrorShowsNoKeyPiece, &seeds);
    try std.testing.fuzz({}, fuzzGatewayErrorShowsNoKeyPiece, .{
        .corpus = &(.{""} ++ seeds ++ @import("fuzz_corpus").gateway_error_key.*),
    });
}

test "Gateway streams give the same result however they are cut into events and reads" {
    try std.testing.fuzz({}, fuzzGatewayChunkedStream, .{
        .corpus = &(.{""} ++ @import("fuzz_corpus").vercel_stream.*),
    });
}

test "consumeSseStream captures Gateway-applied service tiers" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        payload: []const u8,
        expected: types.ProviderServiceTier,
    }{
        .{
            .payload = "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"},\"providerMetadata\":{\"gateway\":{\"serviceTier\":\"ultrafast\"}}}\n\n",
            .expected = .ultrafast,
        },
        .{
            .payload = "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"},\"provider_metadata\":{\"gateway\":{\"serviceTier\":\"priority\"}}}\n\n",
            .expected = .priority,
        },
    };
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };

    for (cases) |case| {
        errdefer std.debug.print("failed case: {t}\n", .{case.expected});
        var reader = std.Io.Reader.fixed(case.payload);
        var cancel_flag = std.atomic.Value(bool).init(false);
        var completion = try consumeGatewaySseStream(alloc, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
        defer deinitGatewayCompletion(alloc, &completion);
        try std.testing.expectEqual(@as(?types.ProviderServiceTier, case.expected), completion.service_tier);
    }
}

const charge_generation_id = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV";
const charge_reply_frames =
    "data: {\"type\":\"text-start\",\"id\":\"t1\",\"providerMetadata\":{\"gateway\":{\"generationId\":\"" ++ charge_generation_id ++ "\"}}}\n\n" ++
    "data: {\"type\":\"text-delta\",\"id\":\"t1\",\"delta\":\"pnpm 10\"}\n\n";

inline fn chargeFinish(comptime gateway_fields: []const u8) []const u8 {
    return "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"},\"usage\":{\"inputTokens\":{\"total\":3},\"outputTokens\":{\"total\":2}},\"providerMetadata\":{\"gateway\":{" ++ gateway_fields ++ "}}}\n\n";
}

fn expectUsd(expected: []const u8, price: session_usage.Price) !void {
    const amount = switch (price) {
        .reported => |amount| amount,
        else => return error.TestExpectedReportedPrice,
    };
    try std.testing.expectEqual(session_usage.Unit.usd, amount.unit);
    try std.testing.expectEqual((try session_usage.parseDecimal(expected)).pico, amount.value.pico);
}

test "consumeSseStream prices a request at the Gateway debit of its first finish, surcharge included once" {
    const alloc = std.testing.allocator;
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };
    const payload = charge_reply_frames ++
        chargeFinish("\"cost\":\"0.011\",\"marketCost\":\"0.011\",\"surchargeCost\":\"0.001\",\"gatewayCost\":\"0.012\"") ++
        chargeFinish("\"gatewayCost\":\"0.5\"") ++
        "data: [DONE]\n\n";
    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    var completion = try consumeGatewaySseStream(alloc, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(alloc, &completion);
    try expectUsd("0.012", completion.price);
    try std.testing.expectEqualStrings(charge_generation_id, completion.generation_id.?);
    try std.testing.expectEqualStrings("pnpm 10", completion.content.?);
}

test "consumeSseStream keeps the reply whatever the debit metadata says" {
    const alloc = std.testing.allocator;
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };
    const Expected = union(enum) { usd: []const u8, pending, unavailable };
    const cases = [_]struct { name: []const u8, payload: []const u8, expected: Expected }{
        .{ .name = "byok", .payload = charge_reply_frames ++ chargeFinish("\"cost\":\"0.011\",\"upstreamInferenceCost\":\"0.011\",\"surchargeCost\":\"0.001\",\"gatewayCost\":\"0.001\""), .expected = .{ .usd = "0.001" } },
        .{ .name = "zero", .payload = charge_reply_frames ++ chargeFinish("\"gatewayCost\":\"0\""), .expected = .{ .usd = "0" } },
        .{ .name = "text", .payload = charge_reply_frames ++ chargeFinish("\"gatewayCost\":\"twelve\""), .expected = .pending },
        .{ .name = "number", .payload = charge_reply_frames ++ chargeFinish("\"gatewayCost\":0.012"), .expected = .pending },
        .{ .name = "negative", .payload = charge_reply_frames ++ chargeFinish("\"gatewayCost\":\"-0.012\""), .expected = .pending },
        .{ .name = "base only", .payload = charge_reply_frames ++ chargeFinish("\"cost\":\"0.011\",\"surchargeCost\":\"0.001\""), .expected = .pending },
        .{ .name = "no finish", .payload = charge_reply_frames, .expected = .pending },
        .{ .name = "no id", .payload = "data: {\"type\":\"text-delta\",\"id\":\"t1\",\"delta\":\"pnpm 10\"}\n\n" ++ chargeFinish("\"cost\":\"0.011\""), .expected = .unavailable },
        .{ .name = "no id, confirmed", .payload = "data: {\"type\":\"text-delta\",\"id\":\"t1\",\"delta\":\"pnpm 10\"}\n\n" ++ chargeFinish("\"gatewayCost\":\"0.012\""), .expected = .{ .usd = "0.012" } },
        .{ .name = "conflicting id", .payload = charge_reply_frames ++ chargeFinish("\"generationId\":\"gen_01ARZ3NDEKTSV4RRFFQ69G5FAW\",\"gatewayCost\":\"0.099\""), .expected = .unavailable },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        var reader = std.Io.Reader.fixed(case.payload);
        var cancel_flag = std.atomic.Value(bool).init(false);
        var completion = try consumeGatewaySseStream(alloc, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
        defer deinitGatewayCompletion(alloc, &completion);
        try std.testing.expectEqualStrings("pnpm 10", completion.content.?);
        switch (case.expected) {
            .usd => |amount| try expectUsd(amount, completion.price),
            .pending => try std.testing.expectEqual(session_usage.Price.pending, completion.price),
            .unavailable => try std.testing.expectEqual(session_usage.Price.unavailable, completion.price),
        }
    }
}

test "a stop after the finish keeps only a confirmed price" {
    var kept: ?session_usage.Receipt = null;
    var completion: types.ModelCompletion = .{ .generation_id = charge_generation_id, .usage = .{ .input_tokens = 3 }, .price = .pending };
    keepStoppedReceipt(&kept, &completion);
    try std.testing.expect(kept == null);

    completion.price = .{ .reported = .{ .unit = .usd, .value = try session_usage.parseDecimal("0.012") } };
    keepStoppedReceipt(null, &completion);
    keepStoppedReceipt(&kept, &completion);
    const reply = kept.?.reply("gateway", .metered);
    try expectUsd("0.012", reply.source.?.price);
    try std.testing.expectEqualStrings(charge_generation_id, reply.source.?.request_id.?);
    try std.testing.expectEqual(@as(?u64, 3), reply.usage.input_tokens);
}

test "consumeSseStream leaves missing and unknown service tiers unconfirmed" {
    const alloc = std.testing.allocator;
    const payloads = [_][]const u8{
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n\n",
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"},\"providerMetadata\":{\"gateway\":{\"serviceTier\":\"unsupported\"}}}\n\n",
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"},\"providerMetadata\":{\"openai\":{\"serviceTier\":\"ultrafast\"}}}\n\n",
    };
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };

    for (payloads) |payload| {
        errdefer std.debug.print("failed case: {s}\n", .{payload});
        var reader = std.Io.Reader.fixed(payload);
        var cancel_flag = std.atomic.Value(bool).init(false);
        var completion = try consumeGatewaySseStream(alloc, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
        defer deinitGatewayCompletion(alloc, &completion);
        try std.testing.expect(completion.service_tier == null);
    }
}

test "consumeSseStream surfaces finish cache and reasoning tokens in turn usage" {
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };
    const payload =
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"},\"usage\":{\"inputTokens\":{\"total\":10,\"noCache\":3,\"cacheRead\":6,\"cacheWrite\":1},\"outputTokens\":{\"total\":25,\"reasoning\":5}}}\n\n";
    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    var completion = try consumeGatewaySseStream(
        std.testing.allocator,
        &reader,
        undefined,
        Noop.chunk,
        null,
        null,
        null,
        null,
        null,
        null,
        &cancel_flag,
        null,
        .{},
        null,
        null,
        .{},
    );
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqual(@as(?u64, 10), completion.usage.input_tokens);
    try std.testing.expectEqual(@as(?u64, 25), completion.usage.output_tokens);
    try std.testing.expectEqual(@as(?u64, 6), completion.usage.cache_read_tokens);
    try std.testing.expectEqual(@as(?u64, 1), completion.usage.cache_write_tokens);
    try std.testing.expectEqual(@as(?u64, 5), completion.usage.reasoning_tokens);

    const malformed =
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"},\"usage\":{\"outputTokens\":{\"total\":25,\"reasoning\":\"5\"}}}\n\n";
    var malformed_reader = std.Io.Reader.fixed(malformed);
    var malformed_completion = try consumeGatewaySseStream(
        std.testing.allocator,
        &malformed_reader,
        undefined,
        Noop.chunk,
        null,
        null,
        null,
        null,
        null,
        null,
        &cancel_flag,
        null,
        .{},
        null,
        null,
        .{},
    );
    defer deinitGatewayCompletion(std.testing.allocator, &malformed_completion);
    try std.testing.expectEqual(@as(?u64, null), malformed_completion.usage.reasoning_tokens);
}

test "consumeSseStream ignores malformed finish usage totals" {
    const payload =
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"},\"usage\":{\"inputTokens\":{\"total\":-1},\"outputTokens\":{\"total\":\"5\"}}}\n" ++
        "\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);

    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };

    var completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqual(types.ProviderFinishReason.stop, completion.finish_reason.?);
    try std.testing.expect(completion.usage.input_tokens == null);
    try std.testing.expect(completion.usage.output_tokens == null);
}

test "consumeSseStream captures initialPromptTokenCount across google and vertex namespaces while failing closed on conflicts" {
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };
    const Case = struct {
        metadata: []const u8,
        expected: ?u64,
    };
    const cases = [_]Case{
        .{ .metadata = "{\"google\":{\"initialPromptTokenCount\":13600}}", .expected = 13_600 },
        .{ .metadata = "{\"googleVertex\":{\"initialPromptTokenCount\":14200}}", .expected = 14_200 },
        .{ .metadata = "{\"vertex\":{\"initialPromptTokenCount\":15100}}", .expected = 15_100 },
        // Agreeing namespaces (e.g. @ai-sdk/google-vertex writing googleVertex and vertex) succeed.
        .{ .metadata = "{\"googleVertex\":{\"initialPromptTokenCount\":14200},\"vertex\":{\"initialPromptTokenCount\":14200}}", .expected = 14_200 },
        .{ .metadata = "{\"google\":{\"initialPromptTokenCount\":13600},\"googleVertex\":{\"initialPromptTokenCount\":13600},\"vertex\":{\"initialPromptTokenCount\":13600}}", .expected = 13_600 },
        // Missing or JSON null sections and fields are skipped.
        .{ .metadata = "{\"google\":null,\"vertex\":{\"initialPromptTokenCount\":15100}}", .expected = 15_100 },
        .{ .metadata = "{\"google\":{},\"vertex\":{\"initialPromptTokenCount\":15100}}", .expected = 15_100 },
        .{ .metadata = "{\"google\":{\"initialPromptTokenCount\":null},\"vertex\":{\"initialPromptTokenCount\":15100}}", .expected = 15_100 },
        // Disagreeing namespaces or non-null invalid values in any watched namespace fail closed.
        .{ .metadata = "{\"google\":{\"initialPromptTokenCount\":13600},\"googleVertex\":{\"initialPromptTokenCount\":14200},\"vertex\":{\"initialPromptTokenCount\":15100}}", .expected = null },
        .{ .metadata = "{\"googleVertex\":{\"initialPromptTokenCount\":14200},\"vertex\":{\"initialPromptTokenCount\":15100}}", .expected = null },
        .{ .metadata = "{\"google\":{\"initialPromptTokenCount\":0},\"vertex\":{\"initialPromptTokenCount\":15100}}", .expected = null },
        .{ .metadata = "{\"google\":{\"initialPromptTokenCount\":200000},\"vertex\":{\"initialPromptTokenCount\":15100}}", .expected = null },
        .{ .metadata = "{\"google\":\"bad\",\"vertex\":{\"initialPromptTokenCount\":15100}}", .expected = null },
        .{ .metadata = "{\"google\":{\"initialPromptTokenCount\":13600},\"vertex\":{\"initialPromptTokenCount\":0}}", .expected = null },
        .{ .metadata = "{\"google\":{\"initialPromptTokenCount\":13600},\"vertex\":{\"initialPromptTokenCount\":200000}}", .expected = null },
        .{ .metadata = "{\"google\":{\"initialPromptTokenCount\":13600},\"vertex\":\"bad\"}", .expected = null },
        // Boundary against total (91,394): strict < total required.
        .{ .metadata = "{\"google\":{\"initialPromptTokenCount\":91393}}", .expected = 91_393 },
        .{ .metadata = "{\"google\":{\"initialPromptTokenCount\":91394}}", .expected = null },
        .{ .metadata = "{\"google\":{\"initialPromptTokenCount\":91395}}", .expected = null },
        .{ .metadata = "{\"google\":{\"initialPromptTokenCount\":9223372036854775807}}", .expected = null },
        // Absent, zero, negative, non-integer/float/exponent, overflow past i64, wrong namespace, or wrong container shapes.
        .{ .metadata = "{}", .expected = null },
        .{ .metadata = "null", .expected = null },
        .{ .metadata = "[]", .expected = null },
        .{ .metadata = "\"google\"", .expected = null },
        .{ .metadata = "{\"google\":null}", .expected = null },
        .{ .metadata = "{\"google\":\"13600\"}", .expected = null },
        .{ .metadata = "{\"google\":{\"initialPromptTokenCount\":0}}", .expected = null },
        .{ .metadata = "{\"google\":{\"initialPromptTokenCount\":-1}}", .expected = null },
        .{ .metadata = "{\"google\":{\"initialPromptTokenCount\":-9223372036854775808}}", .expected = null },
        .{ .metadata = "{\"google\":{\"initialPromptTokenCount\":\"13600\"}}", .expected = null },
        .{ .metadata = "{\"google\":{\"initialPromptTokenCount\":13600.0}}", .expected = null },
        .{ .metadata = "{\"google\":{\"initialPromptTokenCount\":1.36e4}}", .expected = null },
        .{ .metadata = "{\"google\":{\"initialPromptTokenCount\":13600.5}}", .expected = null },
        .{ .metadata = "{\"google\":{\"initialPromptTokenCount\":true}}", .expected = null },
        .{ .metadata = "{\"google\":{\"initialPromptTokenCount\":9223372036854775808}}", .expected = null },
        .{ .metadata = "{\"gateway\":{\"initialPromptTokenCount\":13600}}", .expected = null },
        .{ .metadata = "{\"openai\":{\"initialPromptTokenCount\":13600}}", .expected = null },
    };
    const alloc = std.testing.allocator;
    for (cases) |case| {
        const payload = try alloc.print(
            "data: {{\"type\":\"finish\",\"finishReason\":{{\"unified\":\"stop\"}},\"usage\":{{\"inputTokens\":{{\"total\":91394}},\"outputTokens\":{{\"total\":67110}}}},\"providerMetadata\":{s}}}\n\n",
            .{case.metadata},
        );
        defer alloc.free(payload);
        var reader = std.Io.Reader.fixed(payload);
        var cancel_flag = std.atomic.Value(bool).init(false);
        var completion = try consumeGatewaySseStream(alloc, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
        defer deinitGatewayCompletion(alloc, &completion);
        try std.testing.expectEqual(@as(?u64, 91_394), completion.usage.input_tokens);
        try std.testing.expectEqual(@as(?u64, 67_110), completion.usage.output_tokens);
        try std.testing.expectEqual(case.expected, completion.initial_input_tokens);
    }

    // Omitted, malformed, or zero total inputTokens, and snake_case provider_metadata, all yield null.
    const extra_payloads = [_][]const u8{
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"},\"providerMetadata\":{\"google\":{\"initialPromptTokenCount\":13600}}}\n\n",
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"},\"usage\":{\"inputTokens\":{\"total\":null}},\"providerMetadata\":{\"google\":{\"initialPromptTokenCount\":13600}}}\n\n",
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"},\"usage\":{\"inputTokens\":{\"total\":\"91394\"}},\"providerMetadata\":{\"google\":{\"initialPromptTokenCount\":13600}}}\n\n",
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"},\"usage\":{\"inputTokens\":{\"total\":0}},\"providerMetadata\":{\"google\":{\"initialPromptTokenCount\":13600}}}\n\n",
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"},\"usage\":{\"inputTokens\":{\"total\":91394}},\"provider_metadata\":{\"google\":{\"initialPromptTokenCount\":13600}}}\n\n",
    };
    for (extra_payloads) |payload| {
        var reader = std.Io.Reader.fixed(payload);
        var cancel_flag = std.atomic.Value(bool).init(false);
        var completion = try consumeGatewaySseStream(alloc, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
        defer deinitGatewayCompletion(alloc, &completion);
        try std.testing.expectEqual(@as(?u64, null), completion.initial_input_tokens);
    }

    // Largest valid initialPromptTokenCount (maxInt(i64) - 1) against total = maxInt(i64).
    const max_valid_payload =
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"},\"usage\":{\"inputTokens\":{\"total\":9223372036854775807}},\"providerMetadata\":{\"google\":{\"initialPromptTokenCount\":9223372036854775806}}}\n\n";
    var max_reader = std.Io.Reader.fixed(max_valid_payload);
    var max_cancel = std.atomic.Value(bool).init(false);
    var max_completion = try consumeGatewaySseStream(alloc, &max_reader, undefined, Noop.chunk, null, null, null, null, null, null, &max_cancel, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(alloc, &max_completion);
    try std.testing.expectEqual(@as(?u64, std.math.maxInt(i64) - 1), max_completion.initial_input_tokens);
}

const fuzz_initial_prompt_bytes = 1024;

fn fuzzInitialPromptTokens(_: void, smith: *std.testing.Smith) !void {
    var buffer: [fuzz_initial_prompt_bytes]u8 = undefined;
    const raw = buffer[0..smith.slice(&buffer)];
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), raw, .{}) catch return;
    const usage = parseSseUsage(root);
    const initial = parseSseInitialInputTokens(root, usage.input_tokens);
    const completion: types.ModelCompletion = .{ .usage = usage, .initial_input_tokens = initial };
    const context = completion.contextUsage();
    try std.testing.expectEqual(usage.output_tokens, context.output_tokens);
    try std.testing.expectEqual(usage.reasoning_tokens, context.reasoning_tokens);
    if (initial) |first| {
        const total = usage.input_tokens orelse return error.TestUnexpectedResult;
        try std.testing.expect(first > 0 and first < total);
        try std.testing.expectEqual(@as(?u64, first), completion.calibrationInputTokens());
        try std.testing.expectEqual(@as(?u64, null), context.cache_read_tokens);
        try std.testing.expectEqual(@as(?u64, null), context.cache_write_tokens);
        // At least one watched namespace must carry `first` verbatim.
        const metadata = root.object.get("providerMetadata").?.object;
        var matched = false;
        for ([_][]const u8{ "google", "googleVertex", "vertex" }) |namespace| {
            const section = metadata.get(namespace) orelse continue;
            if (section == .null) continue;
            const count = section.object.get("initialPromptTokenCount") orelse continue;
            if (count == .null) continue;
            try std.testing.expectEqual(@as(?u64, first), std.math.cast(u64, count.integer));
            matched = true;
        }
        try std.testing.expect(matched);
    } else {
        try std.testing.expectEqual(usage.input_tokens, completion.calibrationInputTokens());
        try std.testing.expectEqual(usage.cache_read_tokens, context.cache_read_tokens);
        try std.testing.expectEqual(usage.cache_write_tokens, context.cache_write_tokens);
    }
    // Reject a trivial `return null` implementation: a clean single-namespace frame with `1 < total` must parse.
    if (root == .object and usage.input_tokens != null and usage.input_tokens.? > 1) {
        if (root.object.get("providerMetadata")) |meta| if (meta == .object and meta.object.count() == 1) {
            if (meta.object.get("google")) |google| if (google == .object) {
                if (google.object.get("initialPromptTokenCount")) |count| if (count == .integer) {
                    if (std.math.cast(u64, count.integer)) |v| if (v > 0 and v < usage.input_tokens.?) {
                        try std.testing.expectEqual(@as(?u64, v), initial);
                    };
                };
            };
        };
    }
}

test "a finish frame's initialPromptTokenCount validates or fails closed on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzInitialPromptTokens, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{\"usage\":{\"inputTokens\":{\"total\":91394,\"cacheRead\":70000}},\"providerMetadata\":{\"google\":{\"initialPromptTokenCount\":13600}}}",
            "{\"usage\":{\"inputTokens\":{\"total\":91394}},\"providerMetadata\":{\"googleVertex\":{\"initialPromptTokenCount\":14200},\"vertex\":{\"initialPromptTokenCount\":14200}}}",
            "{\"usage\":{\"inputTokens\":{\"total\":91394}},\"providerMetadata\":{\"google\":{\"initialPromptTokenCount\":200000},\"vertex\":{\"initialPromptTokenCount\":15100}}}",
            "{\"usage\":{\"inputTokens\":{\"total\":0}},\"providerMetadata\":{\"google\":{\"initialPromptTokenCount\":1}}}",
            "{\"providerMetadata\":{\"google\":\"bad\",\"vertex\":{\"initialPromptTokenCount\":1}}}",
        }) ++ @import("fuzz_corpus").gateway_initial_prompt_tokens.*),
    });
}

test "every saved input of the gateway_initial_prompt_tokens fuzz target fits its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").gateway_initial_prompt_tokens, fuzz_initial_prompt_bytes);
}

test "consumeSseStream preserves provider error detail" {
    const payload =
        "data: {\"type\":\"error\",\"error\":{\"code\":\"provider_down\",\"message\":\"wafer route unavailable\"}}\n" ++
        "\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"error\",\"raw\":\"provider_error\"},\"usage\":{\"inputTokens\":{\"total\":1},\"outputTokens\":{\"total\":1}}}\n" ++
        "\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);

    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };

    var completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqual(types.ProviderFinishReason.provider_error, completion.finish_reason.?);
    try std.testing.expectEqualStrings("provider_down: wafer route unavailable", completion.provider_failure_detail.?);
    try std.testing.expectEqual(@as(u64, 1), completion.usage.input_tokens.?);
    try std.testing.expectEqual(@as(u64, 1), completion.usage.output_tokens.?);
}

const test_error_finish = "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"error\",\"raw\":\"provider_error\"}}\n\n";

test "consumeSseStream wipes the parse and the detail of an error event that quotes the key when a late cancel drops them" {
    // The framing holds an escaped key only as `\u0053ECRET_MARK`, so only
    // the parse and the detail it builds can give the decoded key back. The
    // last stream's first detail quotes the key and a coded error replaces it.
    for ([_][]const u8{
        "data: {\"type\":\"error\",\"error\":{\"code\":\"invalid_api_key\",\"message\":\"refused SECRET_MARK\"}}\n\n" ++ test_error_finish,
        "data: {\"type\":\"error\",\"error\":{\"code\":\"invalid_api_key\",\"message\":\"refused \\u0053ECRET_MARK\"}}\n\n" ++ test_error_finish,
        "data: {\"type\":\"error\",\"message\":\"refused \\u0053ECRET_MARK\"}\n\n" ++
            "data: {\"type\":\"error\",\"error\":{\"code\":\"invalid_api_key\",\"message\":\"refused\"}}\n\n" ++ test_error_finish,
    }) |wire| for ([_]usize{ 1, 7, 64 }) |size| {
        errdefer std.debug.print("failed case: {s}, read size: {d}\n", .{ wire, size });
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        var buffer: [64]u8 = undefined;
        var fixed = std.Io.Reader.fixed(wire);
        var source = fixed.limited(.unlimited, buffer[0..size]);
        var cancel_flag = std.atomic.Value(bool).init(false);
        const Noop = struct {
            fn chunk(_: *anyopaque, _: []const u8) void {}
        };
        var completion = try consumeGatewaySseStream(scan.allocator(), &source.interface, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
        try std.testing.expectEqual(types.ProviderFinishReason.provider_error, completion.finish_reason.?);
        try std.testing.expect(std.mem.startsWith(u8, completion.provider_failure_detail.?, "invalid_api_key: refused"));
        // A cancel after the stream drops the unmasked completion, as
        // `streamGatewayCompletionCoreWithOptions` does.
        deinitGatewayCompletion(scan.allocator(), &completion);
        try scan.expectWiped();
    };
}

test "consumeSseStream wipes the detail of an error event that quotes the key when a later event fails the stream" {
    for ([_][]const u8{
        "data: {\"type\":\"error\",\"error\":{\"code\":\"invalid_api_key\",\"message\":\"refused SECRET_MARK\"}}\n\ndata: {not json\n\n",
        "data: {\"type\":\"error\",\"error\":{\"code\":\"invalid_api_key\",\"message\":\"refused \\u0053ECRET_MARK\"}}\n\ndata: {not json\n\n",
    }) |wire| {
        errdefer std.debug.print("failed case: {s}\n", .{wire});
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        var reader = std.Io.Reader.fixed(wire);
        var cancel_flag = std.atomic.Value(bool).init(false);
        const Noop = struct {
            fn chunk(_: *anyopaque, _: []const u8) void {}
        };
        try std.testing.expectError(error.MalformedGatewaySseEvent, consumeGatewaySseStream(scan.allocator(), &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{}));
        try scan.expectWiped();
    }
}

test "consumeSseStream classifies gateway stream timeout by structured code" {
    const payload =
        "data: {\"type\":\"error\",\"error\":{\"code\":\"gateway_stream_timeout\",\"message\":\"stream exceeded maximum duration\"}}\n" ++
        "\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);

    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };

    var completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqual(types.ProviderFailureCause.gateway_stream_timeout, completion.provider_failure_cause.?);
    try std.testing.expectEqualStrings(
        "gateway_stream_timeout: stream exceeded maximum duration",
        completion.provider_failure_detail.?,
    );
}

test "consumeSseStream classifies finish-only gateway stream timeout" {
    const payload =
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"error\",\"raw\":\"gateway_stream_timeout\"}}\n" ++
        "\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);

    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };

    var completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqual(types.ProviderFinishReason.provider_error, completion.finish_reason.?);
    try std.testing.expectEqual(types.ProviderFailureCause.gateway_stream_timeout, completion.provider_failure_cause.?);
}

test "providerFailureCause ignores matching prose without the structured code" {
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        "{\"type\":\"error\",\"error\":{\"code\":\"provider_error\",\"message\":\"gateway_stream_timeout\"}}",
        .{},
    );
    defer parsed.deinit();

    try std.testing.expectEqual(@as(?types.ProviderFailureCause, null), providerFailureCause(parsed.value));
}

test "errorBodyNamesQuota reads a quota code from an HTTP error body" {
    const alloc = std.testing.allocator;
    try std.testing.expect(errorBodyNamesQuota(alloc, "{\"error\":{\"message\":\"You exceeded your current quota\",\"type\":\"insufficient_quota\",\"code\":\"insufficient_quota\"}}"));
    try std.testing.expect(errorBodyNamesQuota(alloc, "{\"type\":\"error\",\"error\":{\"type\":\"error\",\"error\":{\"type\":\"insufficient_quota\",\"message\":\"quota used up\"}}}"));
    try std.testing.expect(!errorBodyNamesQuota(alloc, "{\"error\":{\"code\":\"rate_limit_exceeded\",\"message\":\"slow down\"}}"));
    try std.testing.expect(!errorBodyNamesQuota(alloc, "{\"error\":{\"message\":\"insufficient_quota\"}}"));
    try std.testing.expect(!errorBodyNamesQuota(alloc, "insufficient_quota"));
    try std.testing.expect(!errorBodyNamesQuota(alloc, ""));
}

test "httpFailureKind ends the turn only for a 429 that names a used-up quota" {
    const alloc = std.testing.allocator;
    const Kind = agent_stream_provider.FailureKind;
    const quota_body = "{\"error\":{\"message\":\"You exceeded your current quota\",\"type\":\"insufficient_quota\",\"code\":\"insufficient_quota\"}}";
    const cases = [_]struct { name: []const u8, kind: Kind, body: ?[]const u8, expected: Kind }{
        .{ .name = "a 429 that names a used-up quota", .kind = .rate_limited, .body = quota_body, .expected = .quota_exhausted },
        .{ .name = "a 429 with a rate limit code", .kind = .rate_limited, .body = "{\"error\":{\"code\":\"rate_limit_exceeded\",\"message\":\"slow down\"}}", .expected = .rate_limited },
        .{ .name = "a 429 with a plain text body", .kind = .rate_limited, .body = "Too Many Requests", .expected = .rate_limited },
        .{ .name = "a 429 with no body", .kind = .rate_limited, .body = null, .expected = .rate_limited },
        // Only a 429 changes kind.
        .{ .name = "a 403 that names a quota", .kind = .forbidden, .body = quota_body, .expected = .forbidden },
        .{ .name = "a server error that names a quota", .kind = .server_error, .body = quota_body, .expected = .server_error },
        .{ .name = "a bad request that names a quota", .kind = .invalid_request, .body = quota_body, .expected = .invalid_request },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        try std.testing.expectEqual(case.expected, httpFailureKind(alloc, case.kind, case.body));
    }
}

test "httpFailureKind wipes its parse of an error body that echoes the key" {
    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    const body = try raw_answer_testing.echoingErrorBody(std.testing.allocator, "SECRET_MARK", 64);
    defer std.testing.allocator.free(body);
    try std.testing.expectEqual(agent_stream_provider.FailureKind.rate_limited, httpFailureKind(scan.allocator(), .rate_limited, body));
    try scan.expectWiped();
}

test "errorEventClass retries only server errors, overload, and upstream timeouts" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { event: []const u8, class: ErrorEventClass }{
        .{ .event = "{\"type\":\"error\",\"error\":{\"code\":\"server_error\",\"message\":\"retry\"}}", .class = .transient },
        .{ .event = "{\"type\":\"error\",\"error\":{\"code\":\"provider_error\",\"message\":\"route failed\"}}", .class = .transient },
        .{ .event = "{\"type\":\"error\",\"error\":{\"type\":\"no_available_providers\",\"message\":\"none\"}}", .class = .transient },
        .{ .event = "{\"type\":\"error\",\"error\":{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}}", .class = .transient },
        .{ .event = "{\"type\":\"error\",\"code\":\"server_error\",\"message\":\"retry\"}", .class = .transient },
        .{ .event = "{\"type\":\"error\",\"error\":{\"code\":\"gateway_stream_terminated\",\"message\":\"Upstream stream ended before terminal chunk\"}}", .class = .transient },
        .{ .event = "{\"type\":\"error\",\"message\":\"wafer route unavailable\"}", .class = .uncoded },
        .{ .event = "{\"type\":\"error\",\"error\":\"route unavailable\"}", .class = .uncoded },
        .{ .event = "{\"type\":\"error\",\"error\":{\"message\":\"route unavailable\"}}", .class = .uncoded },
        .{ .event = "{\"type\":\"error\",\"error\":{\"code\":\"rate_limit_exceeded\",\"message\":\"slow down\"}}", .class = .rate_limited },
        .{ .event = "{\"type\":\"error\",\"providerError\":{\"type\":\"rate_limit_error\",\"message\":\"slow down\"}}", .class = .rate_limited },
        .{ .event = "{\"type\":\"error\",\"error\":{\"code\":\"invalid_request_error\",\"message\":\"bad input\"}}", .class = .non_retryable },
        .{ .event = "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"bad input\"}}", .class = .non_retryable },
        .{ .event = "{\"type\":\"error\",\"error\":{\"code\":\"authentication_error\",\"message\":\"bad key\"}}", .class = .non_retryable },
        .{ .event = "{\"type\":\"error\",\"error\":{\"code\":\"permission_error\",\"message\":\"denied\"}}", .class = .non_retryable },
        .{ .event = "{\"type\":\"error\",\"error\":{\"code\":\"insufficient_quota\",\"message\":\"no credits\"}}", .class = .non_retryable },
        .{ .event = "{\"type\":\"error\",\"error\":{\"code\":\"model_not_found\",\"message\":\"no model\"}}", .class = .non_retryable },
        .{ .event = "{\"type\":\"error\",\"error\":{\"code\":\"RestrictedProvidersError\",\"message\":\"restricted\"}}", .class = .non_retryable },
        .{ .event = "{\"type\":\"error\",\"error\":{\"code\":\"something_new\",\"message\":\"unknown\"}}", .class = .non_retryable },
        .{ .event = "{\"type\":\"error\",\"error\":{\"code\":\"gateway_stream_timeout\",\"message\":\"too long\"}}", .class = .stream_timeout },
        // Codes other providers send for the same failures read the same way.
        .{ .event = "{\"type\":\"error\",\"error\":{\"code\":\"resource_exhausted\",\"message\":\"slow down\"}}", .class = .rate_limited },
        .{ .event = "{\"type\":\"error\",\"error\":{\"code\":\"unavailable\",\"message\":\"down\"}}", .class = .transient },
        .{ .event = "{\"type\":\"error\",\"error\":{\"code\":\"internal\",\"message\":\"oops\"}}", .class = .transient },
        // No code: `statusCode` on the event, its error, or `error.param`
        // classifies the event.
        .{ .event = "{\"type\":\"error\",\"error\":{\"message\":\"upstream down\",\"statusCode\":503}}", .class = .transient },
        .{ .event = "{\"type\":\"error\",\"statusCode\":502,\"message\":\"bad gateway\"}", .class = .transient },
        .{ .event = "{\"type\":\"error\",\"error\":{\"message\":\"overloaded\",\"statusCode\":529}}", .class = .transient },
        .{ .event = "{\"type\":\"error\",\"error\":{\"message\":\"slow down\",\"statusCode\":429}}", .class = .rate_limited },
        .{ .event = "{\"type\":\"error\",\"error\":{\"message\":\"bad input\",\"statusCode\":400}}", .class = .non_retryable },
        .{ .event = "{\"type\":\"error\",\"error\":{\"message\":\"forbidden\",\"param\":{\"statusCode\":403}}}", .class = .non_retryable },
        // An unrecognized code falls back to its status; a recognized one
        // decides on its own.
        .{ .event = "{\"type\":\"error\",\"error\":{\"code\":\"upstream_error\",\"message\":\"bad gateway\",\"statusCode\":502}}", .class = .transient },
        .{ .event = "{\"type\":\"error\",\"error\":{\"message\":\"Service Unavailable\",\"type\":\"AI_APICallError\",\"param\":{\"statusCode\":503}}}", .class = .transient },
        .{ .event = "{\"type\":\"error\",\"error\":{\"code\":\"provider_error\",\"message\":\"route failed\",\"statusCode\":400}}", .class = .transient },
        .{ .event = "{\"type\":\"error\",\"error\":{\"code\":\"invalid_request_error\",\"message\":\"bad input\",\"statusCode\":503}}", .class = .non_retryable },
        .{ .event = "{\"type\":\"error\",\"error\":{\"code\":\"something_new\",\"message\":\"rejected\",\"statusCode\":400}}", .class = .non_retryable },
        // A quota code ends the turn even as a 429: waiting does not restore
        // the quota.
        .{ .event = "{\"type\":\"error\",\"error\":{\"code\":\"insufficient_quota\",\"message\":\"quota used up\",\"statusCode\":429}}", .class = .non_retryable },
        .{ .event = "{\"type\":\"error\",\"error\":{\"type\":\"insufficient_quota\",\"message\":\"quota used up\",\"param\":{\"statusCode\":429}}}", .class = .non_retryable },
        // So does AI Gateway's out-of-credits code, as its 402 does
        // (`gateway_error_format.zig`).
        .{ .event = "{\"type\":\"error\",\"error\":{\"type\":\"insufficient_funds\",\"message\":\"AI Gateway requires a positive credit balance\",\"statusCode\":429}}", .class = .non_retryable },
        .{ .event = "{\"type\":\"error\",\"error\":{\"code\":\"credit_card_required\",\"message\":\"Buy credits\",\"statusCode\":503}}", .class = .non_retryable },
        // Upstream timeouts are transient, including Anthropic's
        // `timeout_error` nested under a provider's wrapper.
        .{ .event = "{\"type\":\"error\",\"error\":{\"type\":\"error\",\"error\":{\"type\":\"timeout_error\",\"message\":\"Request timed out\"}}}", .class = .transient },
        .{ .event = "{\"type\":\"error\",\"error\":{\"code\":\"gateway_timeout\",\"message\":\"upstream timed out\"}}", .class = .transient },
        // A type that names a kind of error, an SDK error name or the
        // wrapper's "error", is no code: its status decides, and with none
        // the event is unclear.
        .{ .event = "{\"type\":\"error\",\"error\":{\"message\":\"Bad Request\",\"type\":\"AI_APICallError\"}}", .class = .uncoded },
        .{ .event = "{\"type\":\"error\",\"error\":{\"message\":\"Bad Request\",\"type\":\"AI_APICallError\",\"param\":{\"statusCode\":400}}}", .class = .non_retryable },
        .{ .event = "{\"type\":\"error\",\"error\":{\"type\":\"error\",\"message\":\"route unavailable\"}}", .class = .uncoded },
        .{ .event = "{\"type\":\"error\",\"error\":{\"type\":\"error\",\"error\":{\"type\":\"error\",\"message\":\"route unavailable\"}}}", .class = .uncoded },
        .{ .event = "{\"type\":\"error\",\"error\":{\"type\":\"error\",\"message\":\"route unavailable\",\"statusCode\":503}}", .class = .transient },
        .{ .event = "{\"type\":\"error\",\"error\":{\"type\":\"error\",\"error\":{\"type\":\"AI_APICallError\",\"message\":\"Bad Request\"}}}", .class = .uncoded },
        // A status that is not an error, is not a number, or sits in a field
        // nothing in this repository uses says nothing.
        .{ .event = "{\"type\":\"error\",\"error\":{\"message\":\"odd\",\"statusCode\":200}}", .class = .uncoded },
        .{ .event = "{\"type\":\"error\",\"error\":{\"message\":\"odd\",\"statusCode\":\"503\"}}", .class = .uncoded },
        .{ .event = "{\"type\":\"error\",\"error\":{\"message\":\"odd\",\"status\":503}}", .class = .uncoded },
        .{ .event = "{\"type\":\"error\",\"error\":{\"code\":\"something_new\",\"message\":\"odd\",\"status\":503}}", .class = .non_retryable },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.event});
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, case.event, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(case.class, errorEventClass(parsed.value));
    }
    // A code or a usable status beats neither, a stream timeout beats a
    // transient class, a classified one beats both, and the first classified
    // one wins.
    try std.testing.expect(ErrorEventClass.decides(null, .uncoded));
    try std.testing.expect(ErrorEventClass.decides(.uncoded, .transient));
    try std.testing.expect(ErrorEventClass.decides(.transient, .stream_timeout));
    try std.testing.expect(ErrorEventClass.decides(.stream_timeout, .non_retryable));
    try std.testing.expect(!ErrorEventClass.decides(.rate_limited, .non_retryable));
    try std.testing.expect(!ErrorEventClass.decides(.non_retryable, .stream_timeout));
    try std.testing.expect(!ErrorEventClass.decides(.transient, .uncoded));
}

test "consumeSseStream reads a gateway stream timeout named by the finish or an error event" {
    const timeout_event = "data: {\"type\":\"error\",\"error\":{\"code\":\"gateway_stream_timeout\",\"message\":\"stream ran too long\"}}\n\n";
    const Case = struct { payload: []const u8, cause: ?types.ProviderFailureCause };
    const cases = [_]Case{
        // A normal finish that names the timeout is one, as it always was.
        .{ .payload = "data: {\"type\":\"text-delta\",\"id\":\"t\",\"delta\":\"answer\"}\n\n" ++
            "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"},\"code\":\"gateway_stream_timeout\"}\n\n", .cause = .gateway_stream_timeout },
        .{ .payload = "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"error\",\"raw\":\"gateway_stream_timeout\"}}\n\n", .cause = .gateway_stream_timeout },
        // So is a normal finish after an error event that names it.
        .{ .payload = "data: {\"type\":\"text-delta\",\"id\":\"t\",\"delta\":\"answer\"}\n\n" ++ timeout_event ++
            "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n\n", .cause = .gateway_stream_timeout },
        .{ .payload = timeout_event ++ "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"error\"}}\n\n", .cause = .gateway_stream_timeout },
        .{ .payload = timeout_event, .cause = .gateway_stream_timeout },
        // An error finish that names the timeout outranks a transient code and
        // an event that named nothing.
        .{ .payload = "data: {\"type\":\"error\",\"error\":{\"code\":\"server_error\",\"message\":\"retry\"}}\n\n" ++
            "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"error\",\"raw\":\"gateway_stream_timeout\"}}\n\n", .cause = .gateway_stream_timeout },
        .{ .payload = "data: {\"type\":\"error\",\"error\":{\"message\":\"cut off\"}}\n\n" ++
            "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"error\",\"raw\":\"gateway_stream_timeout\"}}\n\n", .cause = .gateway_stream_timeout },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.payload});
        var completion = try testStreamOutcome(case.payload);
        defer deinitGatewayCompletion(std.testing.allocator, &completion);
        try std.testing.expectEqual(case.cause, completion.provider_failure_cause);
    }
}

test "consumeSseStream lets a content filter or a classified code outrank a named gateway stream timeout" {
    const Case = struct { payload: []const u8, cause: ?types.ProviderFailureCause };
    const cases = [_]Case{
        // A content filter finish decides on its own.
        .{ .payload = "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"content-filter\"},\"code\":\"gateway_stream_timeout\"}\n\n", .cause = null },
        .{ .payload = "data: {\"type\":\"error\",\"error\":{\"code\":\"gateway_stream_timeout\",\"message\":\"stream ran too long\"}}\n\n" ++
            "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"content-filter\"}}\n\n", .cause = null },
        // A classified code on an error finish beats the timeout.
        .{ .payload = "data: {\"type\":\"error\",\"error\":{\"code\":\"invalid_request_error\",\"message\":\"bad input\"}}\n\n" ++
            "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"error\",\"raw\":\"gateway_stream_timeout\"}}\n\n", .cause = .non_retryable },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.payload});
        var completion = try testStreamOutcome(case.payload);
        defer deinitGatewayCompletion(std.testing.allocator, &completion);
        try std.testing.expectEqual(case.cause, completion.provider_failure_cause);
    }
}

test "consumeSseStream keeps only a refused finish's optional human explanation" {
    const alloc = std.testing.allocator;
    const prev_err = "data: {\"type\":\"error\",\"error\":\"earlier error\"}\n\n";
    const cases = [_]struct { reason: []const u8, metadata: []const u8, previous: []const u8 = "", explanation: ?[]const u8 = null, detail: ?[]const u8 = null, fallback: types.RefusalFallback = .allow }{
        .{ .reason = "content-filter", .metadata = "{\"anthropic\":{\"stopDetails\":{\"explanation\":\"  Example declined.  \"}}}", .previous = prev_err, .explanation = "Example declined." },
        .{ .reason = "content-filter", .metadata = "{\"other\":{\"stopDetails\":{\"explanation\":\"not from Anthropic\"}}}" },
        .{ .reason = "stop", .metadata = "{\"anthropic\":{\"stopDetails\":{\"category\":\"general_harms\",\"explanation\":\"not an error\"}}}" },
        .{ .reason = "content-filter", .metadata = "{\"anthropic\":{\"stopDetails\":{\"explanation\":\"  \"}}}", .previous = prev_err, .detail = "provider_error: earlier error" },
        .{ .reason = "content-filter", .metadata = "{\"anthropic\":{\"stopDetails\":{\"explanation\":42}}}" },
        .{ .reason = "content-filter", .metadata = "{\"anthropic\":{\"stopDetails\":null}}" },
        .{ .reason = "content-filter", .metadata = "[]" },
        .{ .reason = "content-filter", .metadata = "{\"anthropic\":{\"stopDetails\":{\"category\":\"cyber\"}}}" },
        .{ .reason = "content-filter", .metadata = "{\"anthropic\":{\"stopDetails\":{\"category\":\"bio\"}}}" },
        .{ .reason = "content-filter", .metadata = "{\"anthropic\":{\"stopDetails\":{\"category\":\"frontier_llm\"}}}" },
        .{ .reason = "content-filter", .metadata = "{\"anthropic\":{\"stopDetails\":{\"category\":\"cryptanalysis\"}}}" },
        .{ .reason = "content-filter", .metadata = "{\"anthropic\":{\"stopDetails\":{\"category\":null}}}" },
        .{ .reason = "content-filter", .metadata = "{\"anthropic\":{\"stopDetails\":{\"category\":\" REASONING_EXTRACTION \"}}}", .fallback = .stop },
        .{ .reason = "content-filter", .metadata = "{\"anthropic\":{\"stopDetails\":{\"category\":\"general_harms\"}}}", .fallback = .stop },
        .{ .reason = "content-filter", .metadata = "{\"anthropic\":{\"stopDetails\":{\"category\":\"future_cat\"}}}", .fallback = .no_fallback },
        .{ .reason = "content-filter", .metadata = "{\"anthropic\":{\"stopDetails\":{\"category\":\"CYBER\"}}}", .fallback = .no_fallback },
        .{ .reason = "content-filter", .metadata = "{\"anthropic\":{\"stopDetails\":{\"category\":\" cyber \"}}}", .fallback = .no_fallback },
        .{ .reason = "content-filter", .metadata = "{\"anthropic\":{\"stopDetails\":{\"category\":\"\"}}}", .fallback = .no_fallback },
        .{ .reason = "content-filter", .metadata = "{\"anthropic\":{\"stopDetails\":{\"category\":\"cyber\\u0000\"}}}", .fallback = .no_fallback },
        .{ .reason = "content-filter", .metadata = "{\"anthropic\":{\"stopDetails\":{\"category\":\"" ++ @as([65]u8, @splat('a')) ++ "\"}}}", .fallback = .no_fallback },
        .{ .reason = "content-filter", .metadata = "{\"anthropic\":{\"stopDetails\":{\"category\":42}}}", .fallback = .no_fallback },
        .{ .reason = "content-filter", .metadata = "{\"anthropic\":{\"stopDetails\":{\"explanation\":\"" ++ @as([65_537]u8, @splat('e')) ++ "\"}}}", .previous = prev_err, .detail = "provider_error: earlier error" },
    };
    for (cases) |case| {
        const wire = try alloc.print("{s}data: {{\"type\":\"finish\",\"finishReason\":{{\"unified\":\"{s}\"}},\"providerMetadata\":{s}}}\n\n", .{ case.previous, case.reason, case.metadata });
        defer alloc.free(wire);
        var completion = try testStreamOutcome(wire);
        defer deinitGatewayCompletion(alloc, &completion);
        try std.testing.expectEqualStrings(case.reason, completion.finish_reason.?.label());
        try std.testing.expectEqual(case.explanation != null, completion.has_refusal_explanation);
        try std.testing.expectEqualStrings(case.explanation orelse case.detail orelse "", completion.provider_failure_detail orelse "");
        try std.testing.expectEqual(case.fallback, completion.refusal_fallback);
        try std.testing.expect(completion.content == null);
    }
}

test "consumeSseStream lets a content filter finish decide on its own" {
    const content_filter = "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"content-filter\",\"raw\":\"content_filter\"}}\n\n";
    for ([_][]const u8{
        "data: {\"type\":\"error\",\"error\":{\"code\":\"invalid_request_error\",\"message\":\"bad input\"}}\n\n" ++ content_filter,
        "data: {\"type\":\"error\",\"error\":{\"code\":\"rate_limit_exceeded\",\"message\":\"slow down\"}}\n\n" ++ content_filter,
        "data: {\"type\":\"error\",\"error\":{\"message\":\"no code\"}}\n\n" ++ content_filter,
    }) |payload| {
        errdefer std.debug.print("failed case: {s}\n", .{payload});
        var completion = try testStreamOutcome(payload);
        defer deinitGatewayCompletion(std.testing.allocator, &completion);
        try std.testing.expectEqual(types.ProviderFinishReason.content_filter, completion.finish_reason.?);
        try std.testing.expectEqual(@as(?types.ProviderFailureCause, null), completion.provider_failure_cause);
    }
}

test "a refusal's error event keeps the provider's whole message with its link" {
    const message = "This content was flagged for possible cybersecurity risk. If this seems wrong, try rephrasing your request. If you're doing authorized security work that requires more cyber permissive safeguards, apply for Daybreak access via https://platform.openai.com/settings/organization/status-and-access before retrying.";
    var completion = try testStreamOutcome("data: {\"type\":\"error\",\"error\":{\"code\":\"cyber_policy\",\"message\":\"" ++ message ++ "\",\"statusCode\":400}}\n\n" ++ test_error_finish);
    defer deinitGatewayCompletion(std.testing.allocator, &completion);
    try std.testing.expectEqual(types.ProviderFailureCause.non_retryable, completion.provider_failure_cause.?);
    try std.testing.expectEqualStrings("cyber_policy: " ++ message, completion.provider_failure_detail.?);

    // A longer message is cut before its link, never inside it.
    const filler = text_utils.repeat("x", types.provider_failure_detail_max_bytes - "cyber_policy: ".len - 20);
    var long = try testStreamOutcome("data: {\"type\":\"error\",\"error\":{\"code\":\"cyber_policy\",\"message\":\"" ++ filler ++ " see https://platform.openai.com/settings\"}}\n\n" ++ test_error_finish);
    defer deinitGatewayCompletion(std.testing.allocator, &long);
    try std.testing.expectEqualStrings("cyber_policy: " ++ filler ++ " see...", long.provider_failure_detail.?);
}

test "a provider failure detail keeps no start of a key fx does not hold that its cut splits" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // None of these is the key fx sent, so only the shown text's mask can find
    // them: whole, by the `...` or `…` the provider cut one short with, or by
    // the `Bearer ` before it.
    const cut = provider_failure_detail_max_bytes - "...".len;
    for ([_][]const u8{
        "vck_LeakWhole0123456789abcdefgh",
        "vck_LeakCut...",
        "vck_LeakCut\u{2026}",
        "ghp_Leak" ++ text_utils.repeat("A", 32),
        "Bearer tokenLeak0123456789abcdef",
    }) |key| {
        for (1..key.len + 1) |before_cut| {
            const lead = try arena.alloc(u8, cut - before_cut - 1);
            @memset(lead, 'x');
            const text = try std.mem.concat(arena, u8, &.{ lead, " ", key, " and more of the provider's text" });
            var detail: FailureDetail = .{};
            try replaceProviderFailureDetail(alloc, &detail, text);
            defer alloc.free(detail.text.?);
            const shown = try text_utils.maskSecretsCutShort(arena, detail.text.?);
            try std.testing.expect(std.mem.find(u8, shown, "Leak") == null);
            try std.testing.expect(std.mem.startsWith(u8, detail.text.?, lead));
        }
    }
}

const test_filter_message = "Output blocked by content filtering policy";
const test_filter_detail = "invalid_request_error: " ++ test_filter_message;
const test_filter_type_event = "data: {\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"" ++ test_filter_message ++ "\"}}\n\n";
const test_bad_request_event = "data: {\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"messages.1.content: field required\"}}\n\n";
const test_partial_tool_input = "data: {\"type\":\"text-delta\",\"id\":\"t1\",\"delta\":\"Now the main cracker.\"}\n\n" ++
    "data: {\"type\":\"tool-input-start\",\"id\":\"c1\",\"toolName\":\"write_file\"}\n\n" ++
    "data: {\"type\":\"tool-input-delta\",\"id\":\"c1\",\"delta\":\"{\\\"path\\\":\\\"x.py\\\",\\\"content\\\":\\\"pri\"}\n\n";

test "consumeSseStream reads a streamed output filter error as a content filter finish" {
    const error_finish = "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"error\"}}\n\n";
    for ([_][]const u8{
        test_partial_tool_input ++ test_filter_type_event,
        test_filter_type_event,
        "data: {\"type\":\"text-delta\",\"id\":\"t1\",\"delta\":\"partial\"}\n\n" ++
            "data: {\"type\":\"error\",\"error\":{\"code\":\"invalid_request_error\",\"message\":\"" ++ test_filter_message ++ "\",\"statusCode\":400}}\n\n",
        "data: {\"type\":\"error\",\"code\":\"invalid_request_error\",\"message\":\"" ++ test_filter_message ++ "\",\"statusCode\":400}\n\n",
        "data: {\"type\":\"error\",\"error\":{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"" ++ test_filter_message ++ ".\"}}}\n\n",
        "data: {\"type\":\"error\",\"error\":{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"" ++ test_filter_message ++ ".\",\"statusCode\":400}}}\n\n",
        "data: {\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"" ++ test_filter_message ++ "\",\"param\":{\"statusCode\":400}}}\n\n",
        test_filter_type_event ++ error_finish,
        "data: {\"type\":\"error\",\"error\":{\"code\":\"server_error\",\"message\":\"retry\"}}\n\n" ++ test_filter_type_event,
        test_filter_type_event ++ test_bad_request_event,
    }) |payload| {
        errdefer std.debug.print("failed case: {s}\n", .{payload});
        var completion = try testStreamOutcome(payload);
        defer deinitGatewayCompletion(std.testing.allocator, &completion);
        try std.testing.expectEqual(@as(?types.ProviderFinishReason, .content_filter), completion.finish_reason);
        try std.testing.expectEqual(@as(?types.ProviderFailureCause, null), completion.provider_failure_cause);
        try std.testing.expect(std.mem.startsWith(u8, completion.provider_failure_detail.?, test_filter_detail));
        try std.testing.expectEqual(@as(usize, 0), completion.tool_calls.len);
    }
}

test "consumeSseStream keeps every other invalid request error and an explicit finish as they were" {
    const Case = struct {
        payload: []const u8,
        finish: ?types.ProviderFinishReason = .provider_error,
        cause: ?types.ProviderFailureCause = .non_retryable,
    };
    const cases = [_]Case{
        // A genuine bad request, with and without a partial tool input.
        .{ .payload = test_bad_request_event },
        .{ .payload = test_partial_tool_input ++ test_bad_request_event },
        // The message with another code, or a different case.
        .{ .payload = "data: {\"type\":\"error\",\"error\":{\"code\":\"invalid_prompt\",\"message\":\"" ++ test_filter_message ++ "\"}}\n\n" },
        .{ .payload = "data: {\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"output blocked by content filtering policy\"}}\n\n" },
        // A status other than 400, a malformed one, or two that disagree.
        .{ .payload = "data: {\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"" ++ test_filter_message ++ "\",\"statusCode\":503}}\n\n" },
        .{ .payload = "data: {\"type\":\"error\",\"error\":{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"" ++ test_filter_message ++ "\",\"statusCode\":503}}}\n\n" },
        .{ .payload = "data: {\"type\":\"error\",\"providerError\":{\"type\":\"invalid_request_error\",\"message\":\"" ++ test_filter_message ++ "\",\"statusCode\":503}}\n\n" },
        .{ .payload = "data: {\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"" ++ test_filter_message ++ "\",\"statusCode\":\"400\"}}\n\n" },
        .{ .payload = "data: {\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"" ++ test_filter_message ++ "\",\"statusCode\":200}}\n\n" },
        .{ .payload = "data: {\"type\":\"error\",\"statusCode\":500,\"error\":{\"type\":\"invalid_request_error\",\"message\":\"" ++ test_filter_message ++ "\",\"statusCode\":400}}\n\n" },
        // The phrase outside the error that carries the code.
        .{ .payload = "data: {\"type\":\"text-delta\",\"id\":\"t1\",\"delta\":\"" ++ test_filter_message ++ "\"}\n\n" ++ test_bad_request_event },
        .{ .payload = "data: {\"type\":\"error\",\"code\":\"invalid_request_error\",\"error\":{\"message\":\"" ++ test_filter_message ++ "\"}}\n\n" },
        .{ .payload = "data: {\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"bad input\"},\"providerError\":{\"message\":\"" ++ test_filter_message ++ "\"}}\n\n" },
        // The first classified event decides.
        .{ .payload = test_bad_request_event ++ test_filter_type_event },
        // A normal finish decides on its own.
        .{
            .payload = test_filter_type_event ++ "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n\n",
            .finish = .stop,
            .cause = null,
        },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.payload});
        var completion = try testStreamOutcome(case.payload);
        defer deinitGatewayCompletion(std.testing.allocator, &completion);
        try std.testing.expectEqual(case.finish, completion.finish_reason);
        try std.testing.expectEqual(case.cause, completion.provider_failure_cause);
        try std.testing.expectEqual(@as(usize, 0), completion.tool_calls.len);
    }
}

test "consumeSseStream takes the cause and detail from the event that decided" {
    const error_finish = "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"error\"}}\n\n";
    const Case = struct {
        payload: []const u8,
        finish: ?types.ProviderFinishReason,
        cause: ?types.ProviderFailureCause,
        detail: []const u8,
    };
    const cases = [_]Case{
        .{
            .payload = "data: {\"type\":\"error\",\"error\":{\"code\":\"server_error\",\"message\":\"first\"}}\n\n" ++
                "data: {\"type\":\"error\",\"error\":{\"code\":\"invalid_request_error\",\"message\":\"second\"}}\n\n" ++ error_finish,
            .finish = .provider_error,
            .cause = .non_retryable,
            .detail = "invalid_request_error: second",
        },
        .{
            .payload = "data: {\"type\":\"error\",\"error\":{\"message\":\"first\"}}\n\n" ++
                "data: {\"type\":\"error\",\"error\":{\"code\":\"rate_limit_exceeded\",\"message\":\"second\"}}\n\n" ++ error_finish,
            .finish = .provider_error,
            .cause = .rate_limited,
            .detail = "rate_limit_exceeded: second",
        },
        // A non-retryable code wins over a gateway stream timeout, in either
        // order, and the stream becomes a provider error.
        .{
            .payload = "data: {\"type\":\"error\",\"error\":{\"code\":\"gateway_stream_timeout\",\"message\":\"too long\"}}\n\n" ++
                "data: {\"type\":\"error\",\"error\":{\"code\":\"invalid_request_error\",\"message\":\"bad input\"}}\n\n",
            .finish = .provider_error,
            .cause = .non_retryable,
            .detail = "invalid_request_error: bad input",
        },
        .{
            .payload = "data: {\"type\":\"error\",\"error\":{\"code\":\"invalid_request_error\",\"message\":\"bad input\"}}\n\n" ++
                "data: {\"type\":\"error\",\"error\":{\"code\":\"gateway_stream_timeout\",\"message\":\"too long\"}}\n\n",
            .finish = .provider_error,
            .cause = .non_retryable,
            .detail = "invalid_request_error: bad input",
        },
        // The first of two classified codes keeps its detail.
        .{
            .payload = "data: {\"type\":\"error\",\"error\":{\"code\":\"invalid_request_error\",\"message\":\"first\"}}\n\n" ++
                "data: {\"type\":\"error\",\"error\":{\"code\":\"rate_limit_exceeded\",\"message\":\"second\"}}\n\n" ++ error_finish,
            .finish = .provider_error,
            .cause = .non_retryable,
            .detail = "invalid_request_error: first",
        },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.payload});
        var completion = try testStreamOutcome(case.payload);
        defer deinitGatewayCompletion(std.testing.allocator, &completion);
        try std.testing.expectEqual(case.finish, completion.finish_reason);
        try std.testing.expectEqual(case.cause, completion.provider_failure_cause);
        try std.testing.expectEqualStrings(case.detail, completion.provider_failure_detail.?);
    }
}

fn testStreamOutcome(payload: []const u8) !types.ModelCompletion {
    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };
    return consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
}

test "a stream that starts by saying the provider removed the compaction block stops before any of its reply" {
    const reply = "data: {\"type\":\"text-delta\",\"id\":\"t\",\"delta\":\"REPLY WITHOUT ITS BLOCK\"}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\",\"raw\":\"end_turn\"}}\n\n";
    // The warning the AI SDK's Bedrock provider gives (vercel/ai#26605).
    const removed = "data: {\"type\":\"stream-start\",\"warnings\":[{\"type\":\"unsupported\",\"feature\":\"custom content part 'openai.compaction'\",\"details\":\"Amazon Bedrock cannot replay custom content of kind 'openai.compaction'. It was removed from the assistant message.\"}]}\n\n";
    var stopped = try testStreamOutcome(removed ++ reply);
    defer deinitGatewayCompletion(std.testing.allocator, &stopped);
    try std.testing.expectEqual(types.ProviderFailureCause.removed_compaction_block, stopped.provider_failure_cause.?);
    try std.testing.expectEqual(types.ProviderFinishReason.provider_error, stopped.finish_reason.?);
    try std.testing.expect(stopped.content == null);
    try std.testing.expect(std.mem.find(u8, stopped.provider_failure_detail.?, "cannot replay custom content of kind 'openai.compaction'") != null);

    // Other warnings, and a custom part that is no compaction block, leave
    // the reply as it was.
    inline for ([_][]const u8{
        "data: {\"type\":\"stream-start\",\"warnings\":[]}\n\n",
        "data: {\"type\":\"stream-start\",\"warnings\":[{\"type\":\"unsupported\",\"feature\":\"temperature\"}]}\n\n",
        "data: {\"type\":\"stream-start\",\"warnings\":[{\"type\":\"unsupported\",\"feature\":\"custom content part 'openai.reasoning'\"}]}\n\n",
        "data: {\"type\":\"stream-start\",\"warnings\":[{\"type\":\"other\",\"message\":\"custom content part 'openai.compaction'\"}]}\n\n",
    }) |start| {
        errdefer std.debug.print("failed case: {s}\n", .{start});
        var served = try testStreamOutcome(start ++ reply);
        defer deinitGatewayCompletion(std.testing.allocator, &served);
        try std.testing.expectEqualStrings("REPLY WITHOUT ITS BLOCK", served.content.?);
        try std.testing.expect(served.provider_failure_cause == null);
    }
}

test "consumeSseStream names the error a provider's wrapper nests in the notice detail" {
    const error_finish = "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"error\"}}\n\n";
    const Case = struct {
        payload: []const u8,
        detail: []const u8,
        cause: ?types.ProviderFailureCause,
    };
    const cases = [_]Case{
        // Anthropic's documented 504 body, as the Gateway passes it through.
        .{
            .payload = "data: {\"type\":\"error\",\"error\":{\"type\":\"error\",\"error\":{\"type\":\"timeout_error\",\"message\":\"Request timed out\"}}}\n\n" ++ error_finish,
            .detail = "timeout_error: Request timed out",
            .cause = null,
        },
        // The wrapper's generic "error" is no code.
        .{
            .payload = "data: {\"type\":\"error\",\"error\":{\"type\":\"error\",\"message\":\"route unavailable\"}}\n\n" ++ error_finish,
            .detail = "provider_error: route unavailable",
            .cause = .uncoded_error,
        },
        // An SDK error name stays in the notice detail, as it always has,
        // but is no code to classify by.
        .{
            .payload = "data: {\"type\":\"error\",\"error\":{\"type\":\"AI_APICallError\",\"message\":\"input is too long\"}}\n\n" ++ error_finish,
            .detail = "AI_APICallError: input is too long",
            .cause = .uncoded_error,
        },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.payload});
        var completion = try testStreamOutcome(case.payload);
        defer deinitGatewayCompletion(std.testing.allocator, &completion);
        try std.testing.expectEqualStrings(case.detail, completion.provider_failure_detail.?);
        try std.testing.expectEqual(case.cause, completion.provider_failure_cause);
    }
}

test "consumeSseStream reads a deep chain of provider wrappers only one level down" {
    const alloc = std.testing.allocator;
    // Past the levels a detail renders, and under the levels an event may
    // nest before it is refused (`json_depth.max_depth`).
    const depth = 50;
    var payload: std.Io.Writer.Allocating = .init(alloc);
    defer payload.deinit();
    const writer = &payload.writer;
    // The event, the wrapper, and its first nested error, which carries the
    // message. Below it the wrappers go on, ending in a code that neither the
    // detail nor the class may reach.
    try writer.writeAll("data: {\"type\":\"error\",\"error\":{\"type\":\"error\",\"error\":{\"type\":\"error\",\"message\":\"first nested\",\"error\":");
    for (0..depth) |_| try writer.writeAll("{\"type\":\"error\",\"error\":");
    try writer.writeAll("{\"type\":\"invalid_request_error\",\"message\":\"deep\"}");
    for (0..depth + 3) |_| try writer.writeByte('}');
    try writer.writeAll("\n\ndata: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"error\"}}\n\n");

    var completion = try testStreamOutcome(payload.written());
    defer deinitGatewayCompletion(alloc, &completion);
    try std.testing.expectEqualStrings("provider_error: first nested", completion.provider_failure_detail.?);
    // The first nested error names no code, so the class is unclear too.
    try std.testing.expectEqual(@as(?types.ProviderFailureCause, .uncoded_error), completion.provider_failure_cause);
}

/// `head`, then `open` `depth` times, then `leaf`, then one `}` for each
/// `open`, then `tail`: a provider value nested `depth` levels below `head`.
fn testDeepPayload(
    alloc: std.mem.Allocator,
    head: []const u8,
    open: []const u8,
    leaf: []const u8,
    depth: usize,
    tail: []const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.writeAll(head);
    for (0..depth) |_| try out.writer.writeAll(open);
    try out.writer.writeAll(leaf);
    for (0..depth) |_| try out.writer.writeByte('}');
    try out.writer.writeAll(tail);
    return out.toOwnedSlice();
}

test "jsonNestsDeeperThan measures nesting up to its limit" {
    const alloc = std.testing.allocator;
    const Case = struct { json: []const u8, limit_2: bool, limit_3: bool };
    const cases = [_]Case{
        .{ .json = "5", .limit_2 = false, .limit_3 = false },
        .{ .json = "{}", .limit_2 = false, .limit_3 = false },
        .{ .json = "[[]]", .limit_2 = false, .limit_3 = false },
        .{ .json = "[[[]]]", .limit_2 = true, .limit_3 = false },
        .{ .json = "{\"a\":1,\"b\":[{}],\"c\":\"x\"}", .limit_2 = true, .limit_3 = false },
        // Width does not add depth, and a deep branch after a shallow one counts.
        .{ .json = "[1,2,3,[4,5],{\"a\":[6]}]", .limit_2 = true, .limit_3 = false },
        .{ .json = "[[],[[[]]]]", .limit_2 = true, .limit_3 = true },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.json});
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, case.json, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(case.limit_2, jsonNestsDeeperThan(parsed.value, 2));
        try std.testing.expectEqual(case.limit_3, jsonNestsDeeperThan(parsed.value, 3));
    }
    // Exactly `max_rendered_detail_depth` levels still renders; one more does not.
    for ([_]struct { depth: usize, deeper: bool }{
        .{ .depth = max_rendered_detail_depth, .deeper = false },
        .{ .depth = max_rendered_detail_depth + 1, .deeper = true },
        .{ .depth = 20_000, .deeper = true },
    }) |case| {
        errdefer std.debug.print("failed case: depth {d}\n", .{case.depth});
        const json = try testDeepPayload(alloc, "", "[", "[]", case.depth - 1, "");
        defer alloc.free(json);
        // `testDeepPayload` closes with `}`; rewrite the closers for arrays.
        for (json) |*byte| {
            if (byte.* == '}') byte.* = ']';
        }
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(case.deeper, jsonNestsDeeperThan(parsed.value, max_rendered_detail_depth));
    }
}

test "consumeSseStream labels a provider error value too deep to render" {
    const alloc = std.testing.allocator;
    const error_finish = "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"error\"}}\n\n";
    const event_head = "data: {\"type\":\"error\",\"error\":";
    const event_tail = "}\n\n" ++ error_finish;
    const Case = struct {
        name: []const u8,
        head: []const u8,
        open: []const u8,
        leaf: []const u8,
        depth: usize,
        tail: []const u8,
        cause: types.ProviderFailureCause,
    };
    const cases = [_]Case{
        // Wrappers whose `type` is the generic "error", with no code or message.
        .{ .name = "d3", .head = event_head, .open = "{\"type\":\"error\",\"error\":", .leaf = "{\"type\":\"error\"}", .depth = 50, .tail = event_tail, .cause = .uncoded_error },
        // A chain of `error` objects with no type at all.
        .{ .name = "d4", .head = event_head, .open = "{\"error\":", .leaf = "{}", .depth = 50, .tail = event_tail, .cause = .uncoded_error },
        // Any other nesting under `error`.
        .{ .name = "d5", .head = event_head, .open = "{\"a\":", .leaf = "{}", .depth = 50, .tail = event_tail, .cause = .uncoded_error },
        // An error finish that carries d4's value, with no error event.
        .{ .name = "f1", .head = "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"error\"},\"error\":", .open = "{\"error\":", .leaf = "{}", .depth = 50, .tail = "}\n\n", .cause = .unexplained_error_finish },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        const payload = try testDeepPayload(alloc, case.head, case.open, case.leaf, case.depth, case.tail);
        defer alloc.free(payload);
        var completion = try testStreamOutcome(payload);
        defer deinitGatewayCompletion(alloc, &completion);
        try std.testing.expectEqual(@as(?types.ProviderFinishReason, .provider_error), completion.finish_reason);
        try std.testing.expectEqualStrings("provider_error", completion.provider_failure_detail.?);
        try std.testing.expectEqual(@as(?types.ProviderFailureCause, case.cause), completion.provider_failure_cause);
    }
    // An event nested past `json_depth.max_depth` is refused before it is read.
    const too_deep = try testDeepPayload(alloc, event_head, "{\"type\":\"error\",\"error\":", "{\"type\":\"error\"}", 20_000, event_tail);
    defer alloc.free(too_deep);
    try std.testing.expectError(error.InvalidGatewaySseEvent, testStreamOutcome(too_deep));
}

test "consumeSseStream still renders a shallow provider error value that names nothing" {
    const payload = "data: {\"type\":\"error\",\"error\":{\"type\":\"error\",\"error\":{\"type\":\"error\"}}}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"error\"}}\n\n";
    var completion = try testStreamOutcome(payload);
    defer deinitGatewayCompletion(std.testing.allocator, &completion);
    try std.testing.expectEqualStrings("{\"type\":\"error\",\"error\":{\"type\":\"error\"}}", completion.provider_failure_detail.?);
    try std.testing.expectEqual(@as(?types.ProviderFailureCause, .uncoded_error), completion.provider_failure_cause);
}

test "consumeSseStream marks a provider error with neither a code nor a status unclear" {
    const error_finish = "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"error\"}}\n\n";
    const Case = struct {
        payload: []const u8,
        finish: ?types.ProviderFinishReason,
        cause: ?types.ProviderFailureCause,
    };
    const cases = [_]Case{
        // An error event with neither a code nor a status, then the error
        // finish.
        .{ .payload = "data: {\"type\":\"error\",\"error\":{\"message\":\"wafer route unavailable\"}}\n\n" ++ error_finish, .finish = .provider_error, .cause = .uncoded_error },
        // An error finish that no error event explained.
        .{ .payload = error_finish, .finish = .provider_error, .cause = .unexplained_error_finish },
        // A later coded event replaces the uncoded one.
        .{ .payload = "data: {\"type\":\"error\",\"error\":{\"message\":\"first\"}}\n\n" ++
            "data: {\"type\":\"error\",\"error\":{\"code\":\"server_error\",\"message\":\"second\"}}\n\n" ++ error_finish, .finish = .provider_error, .cause = null },
        // With neither, and no finish, the stream simply ended early.
        .{ .payload = "data: {\"type\":\"error\",\"error\":{\"message\":\"cut off\"}}\n\n", .finish = null, .cause = null },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.payload});
        var completion = try testStreamOutcome(case.payload);
        defer deinitGatewayCompletion(std.testing.allocator, &completion);
        try std.testing.expectEqual(case.finish, completion.finish_reason);
        try std.testing.expectEqual(case.cause, completion.provider_failure_cause);
    }
}

test "consumeSseStream lets a classified code decide a stream without a finish" {
    const Case = struct {
        payload: []const u8,
        finish: ?types.ProviderFinishReason,
        cause: ?types.ProviderFailureCause,
    };
    const cases = [_]Case{
        .{ .payload = "data: {\"type\":\"error\",\"error\":{\"code\":\"invalid_request_error\",\"message\":\"bad input\"}}\n\n", .finish = .provider_error, .cause = .non_retryable },
        .{ .payload = "data: {\"type\":\"text-delta\",\"id\":\"a\",\"delta\":\"partial\"}\n\n" ++
            "data: {\"type\":\"error\",\"error\":{\"code\":\"invalid_request_error\",\"message\":\"bad input\"}}\n\n", .finish = .provider_error, .cause = .non_retryable },
        .{ .payload = "data: {\"type\":\"error\",\"error\":{\"code\":\"rate_limit_exceeded\",\"message\":\"slow down\"}}\n\n", .finish = .provider_error, .cause = .rate_limited },
        .{ .payload = "data: {\"type\":\"error\",\"error\":{\"code\":\"insufficient_quota\",\"message\":\"quota used up\",\"statusCode\":429}}\n\n", .finish = .provider_error, .cause = .non_retryable },
        .{ .payload = "data: {\"type\":\"error\",\"error\":{\"code\":\"server_error\",\"message\":\"retry\"}}\n\n", .finish = .provider_error, .cause = null },
        // A gateway stream timeout keeps its own path.
        .{ .payload = "data: {\"type\":\"error\",\"error\":{\"code\":\"gateway_stream_timeout\",\"message\":\"too long\"}}\n\n", .finish = null, .cause = .gateway_stream_timeout },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.payload});
        var completion = try testStreamOutcome(case.payload);
        defer deinitGatewayCompletion(std.testing.allocator, &completion);
        try std.testing.expectEqual(case.finish, completion.finish_reason);
        try std.testing.expectEqual(case.cause, completion.provider_failure_cause);
    }
}

test "consumeSseStream marks an invalid request error event non-retryable" {
    const payload =
        "data: {\"type\":\"error\",\"error\":{\"code\":\"invalid_request_error\",\"message\":\"bad input\"}}\n" ++
        "\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"error\"}}\n" ++
        "\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);

    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };

    var completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqual(types.ProviderFinishReason.provider_error, completion.finish_reason.?);
    try std.testing.expectEqual(types.ProviderFailureCause.non_retryable, completion.provider_failure_cause.?);
    try std.testing.expectEqualStrings("invalid_request_error: bad input", completion.provider_failure_detail.?);
}

test "consumeSseStream assigns a fallback identity to message-only provider errors" {
    const payload =
        "data: {\"type\":\"error\",\"message\":\"wafer route unavailable\"}\n" ++
        "\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"error\",\"raw\":\"provider_error\"}}\n" ++
        "\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);

    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };

    var completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqualStrings(
        "provider_error: wafer route unavailable",
        completion.provider_failure_detail.?,
    );
}

test "captureProviderFailureDetail preserves top-level provider code and message" {
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        "{\"code\":\"provider_down\",\"message\":\"wafer route unavailable\"}",
        .{},
    );
    defer parsed.deinit();
    var detail: FailureDetail = .{};
    defer if (detail.text) |owned| alloc.free(owned);

    try captureProviderFailureDetail(alloc, &detail, parsed.value);

    try std.testing.expectEqualStrings("provider_down: wafer route unavailable", detail.text.?);
}

test "captureProviderFailureDetail preserves nested provider type and message" {
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        "{\"type\":\"error\",\"error\":{\"type\":\"no_available_providers\",\"message\":\"No providers are currently available\"}}",
        .{},
    );
    defer parsed.deinit();
    var detail: FailureDetail = .{};
    defer if (detail.text) |owned| alloc.free(owned);

    try captureProviderFailureDetail(alloc, &detail, parsed.value);

    try std.testing.expectEqualStrings(
        "no_available_providers: No providers are currently available",
        detail.text.?,
    );
}

test "consumeSseStream returns immediately after valid finish without waiting for done" {
    const payload =
        "data: {\"type\":\"text-delta\",\"id\":\"t1\",\"delta\":\"answer\"}\n" ++
        "\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n" ++
        "\n" ++
        "data: {\"type\":\"text-delta\",\"id\":\"t2\",\"delta\":\"late\"}\n" ++
        "\n" ++
        "data: [DONE]\n" ++
        "\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);

    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };

    const completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer if (completion.content) |content| std.testing.allocator.free(content);

    try std.testing.expectEqualStrings("answer", completion.content.?);
    try std.testing.expectEqual(types.ProviderFinishReason.stop, completion.finish_reason.?);
}

test "consumeSseStream ends at an unreadable finish as a stream without a finish" {
    const delta = "data: {\"type\":\"text-delta\",\"id\":\"t1\",\"delta\":\"partial\"}\n\n";
    const finishes = [_][]const u8{
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"\"}}\n\n",
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"future-reason\"}}\n\n",
        "data: {\"type\":\"finish\"}\n\n",
        "data: {\"type\":\"finish\",\"finishReason\":\"stop\"}\n\n",
    };

    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };

    for (finishes) |finish| {
        errdefer std.debug.print("failed case: {s}\n", .{finish});
        const payload = try std.mem.concat(std.testing.allocator, u8, &.{ delta, finish });
        defer std.testing.allocator.free(payload);
        var reader = std.Io.Reader.fixed(payload);
        var cancel_flag = std.atomic.Value(bool).init(false);
        var completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
        defer deinitGatewayCompletion(std.testing.allocator, &completion);

        // The turn sees what any stream that ended early leaves: the text so
        // far and no finish, which it resends.
        try std.testing.expectEqualStrings("partial", completion.content.?);
        try std.testing.expect(completion.finish_reason == null);
    }
}

test "consumeSseStream treats done before finish as framing only" {
    const payload =
        "data: {\"type\":\"text-delta\",\"id\":\"t1\",\"delta\":\"partial\"}\n" ++
        "\n" ++
        "data: [DONE]\n" ++
        "\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n" ++
        "\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);

    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };

    const completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer if (completion.content) |content| std.testing.allocator.free(content);

    try std.testing.expectEqualStrings("partial", completion.content.?);
    try std.testing.expect(completion.finish_reason == null);
}

test "consumeSseStream propagates read failure before finish" {
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };

    var reader = std.Io.Reader.failing;
    var failure_buffer: [1]u8 = undefined;
    reader.buffer = &failure_buffer;
    var cancel_flag = std.atomic.Value(bool).init(false);

    try std.testing.expectError(
        error.ReadFailed,
        consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{}),
    );
}

test "consumeSseStream traces every terminal cause" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "sse-terminal-causes.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "stream");

    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };

    const valid_finish =
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n\n";
    var finish_reader = std.Io.Reader.fixed(valid_finish);
    var active_flag = std.atomic.Value(bool).init(false);
    const finished = try consumeGatewaySseStream(alloc, &finish_reader, undefined, Noop.chunk, null, null, null, null, null, null, &active_flag, null, .{}, null, null, .{});
    _ = finished;

    const done_without_finish = "data: [DONE]\n\n";
    var done_reader = std.Io.Reader.fixed(done_without_finish);
    _ = try consumeGatewaySseStream(alloc, &done_reader, undefined, Noop.chunk, null, null, null, null, null, null, &active_flag, null, .{}, null, null, .{});

    var eof_reader = std.Io.Reader.fixed("");
    _ = try consumeGatewaySseStream(alloc, &eof_reader, undefined, Noop.chunk, null, null, null, null, null, null, &active_flag, null, .{}, null, null, .{});

    var failing_reader = std.Io.Reader.failing;
    var failure_buffer: [1]u8 = undefined;
    failing_reader.buffer = &failure_buffer;
    try std.testing.expectError(
        error.ReadFailed,
        consumeGatewaySseStream(alloc, &failing_reader, undefined, Noop.chunk, null, null, null, null, null, null, &active_flag, null, .{}, null, null, .{}),
    );

    var cancelled_flag = std.atomic.Value(bool).init(true);
    var cancelled_reader = std.Io.Reader.fixed("");
    _ = try consumeGatewaySseStream(alloc, &cancelled_reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancelled_flag, null, .{}, null, null, .{});

    debug_trace.shutdown();
    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);

    try std.testing.expect(std.mem.find(u8, trace, "termination cause=valid_finish") != null);
    try std.testing.expect(std.mem.find(u8, trace, "termination cause=done_without_finish") != null);
    try std.testing.expect(std.mem.find(u8, trace, "termination cause=eof_without_finish") != null);
    try std.testing.expect(std.mem.find(u8, trace, "termination cause=read_failure") != null);
    try std.testing.expect(std.mem.find(u8, trace, "termination cause=cancellation") != null);
}

test "Gateway completion keeps each provider's compaction block for its replay" {
    const alloc = std.testing.allocator;
    const Noop = struct {
        fn discard(_: *anyopaque, _: []const u8) void {}
    };
    // As AI Gateway streams on-demand compaction replies (recorded in
    // tests/e2e/fixtures/provider-compaction/).
    const openai =
        "data: {\"type\":\"response-metadata\",\"id\":\"resp_1\",\"modelId\":\"gpt-6.1-sol\"}\n\n" ++
        "data: {\"type\":\"custom\",\"kind\":\"openai.compaction\",\"providerMetadata\":{\"openai\":{\"type\":\"compaction\",\"itemId\":\"cmp_1\",\"encryptedContent\":\"sealed\"}}}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n\n";
    var openai_reader = std.Io.Reader.fixed(openai);
    var cancelled = std.atomic.Value(bool).init(false);
    var openai_completion = try consumeGatewaySseStream(alloc, &openai_reader, undefined, Noop.discard, null, null, null, null, null, null, &cancelled, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(alloc, &openai_completion);
    try std.testing.expectEqualStrings("", openai_completion.content orelse "");
    const openai_parts = try std.json.parseFromSlice(std.json.Value, alloc, openai_completion.provider_state_json orelse return error.TestExpectedOpenAiReplay, .{});
    defer openai_parts.deinit();
    try std.testing.expectEqual(@as(usize, 1), openai_parts.value.array.items.len);
    const block = openai_parts.value.array.items[0].object;
    try std.testing.expectEqualStrings("custom", block.get("type").?.string);
    try std.testing.expectEqualStrings("openai.compaction", block.get("kind").?.string);
    try std.testing.expectEqualStrings("sealed", block.get("providerOptions").?.object.get("openai").?.object.get("encryptedContent").?.string);

    const anthropic =
        "data: {\"type\":\"custom\",\"kind\":\"anthropic.message_start\",\"providerMetadata\":{\"anthropic\":{\"id\":\"msg_1\"}}}\n\n" ++
        "data: {\"type\":\"text-start\",\"id\":\"0\",\"providerMetadata\":{\"anthropic\":{\"type\":\"compaction\",\"signature\":\"signed\"}}}\n\n" ++
        "data: {\"type\":\"text-delta\",\"id\":\"0\",\"delta\":\"The user asked for PLUM.\"}\n\n" ++
        "data: {\"type\":\"text-end\",\"id\":\"0\"}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"other\",\"raw\":\"compaction\"}}\n\n";
    var anthropic_reader = std.Io.Reader.fixed(anthropic);
    var anthropic_completion = try consumeGatewaySseStream(alloc, &anthropic_reader, undefined, Noop.discard, null, null, null, null, null, null, &cancelled, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(alloc, &anthropic_completion);
    try std.testing.expectEqualStrings("The user asked for PLUM.", anthropic_completion.content orelse return error.TestExpectedAnthropicText);
    const anthropic_parts = try std.json.parseFromSlice(std.json.Value, alloc, anthropic_completion.provider_state_json orelse return error.TestExpectedAnthropicReplay, .{});
    defer anthropic_parts.deinit();
    // The stream's message_start is not part of the reply.
    try std.testing.expectEqual(@as(usize, 1), anthropic_parts.value.array.items.len);
    const text = anthropic_parts.value.array.items[0].object;
    try std.testing.expectEqualStrings("text", text.get("type").?.string);
    const metadata = text.get("providerOptions").?.object.get("anthropic").?.object;
    try std.testing.expectEqualStrings("compaction", metadata.get("type").?.string);
    try std.testing.expectEqualStrings("signed", metadata.get("signature").?.string);
}

test "Gateway completion retains ordered continuation parts and final metadata" {
    const alloc = std.testing.allocator;
    const payload =
        "data: {\"type\":\"reasoning-start\",\"id\":\"r1\",\"providerMetadata\":{\"openai\":{\"itemId\":\"reason-1\",\"reasoningEncryptedContent\":\"partial\"}}}\n\n" ++
        "data: {\"type\":\"reasoning-delta\",\"id\":\"r1\",\"delta\":\"reasoning\"}\n\n" ++
        "data: {\"type\":\"reasoning-end\",\"id\":\"r1\",\"providerMetadata\":{\"openai\":{\"reasoningEncryptedContent\":\"complete\"}}}\n\n" ++
        "data: {\"type\":\"text-start\",\"id\":\"t1\"}\n\n" ++
        "data: {\"type\":\"text-delta\",\"id\":\"t1\",\"delta\":\"visible\"}\n\n" ++
        "data: {\"type\":\"text-end\",\"id\":\"t1\"}\n\n" ++
        "data: {\"type\":\"tool-input-start\",\"id\":\"call-1\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"call-1\",\"toolName\":\"read_file\",\"input\":{\"path\":\"file\"},\"providerMetadata\":{\"vertex\":{\"thoughtSignature\":\"signature\"}}}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"tool-calls\"}}\n\n";
    const Noop = struct {
        fn discard(_: *anyopaque, _: []const u8) void {}
    };
    var reader = std.Io.Reader.fixed(payload);
    var cancelled = std.atomic.Value(bool).init(false);
    var completion = try consumeGatewaySseStream(alloc, &reader, undefined, Noop.discard, null, null, null, null, null, null, &cancelled, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(alloc, &completion);
    try std.testing.expectEqualStrings("visible", completion.content.?);
    const state = completion.provider_state_json orelse return error.TestExpectedProviderReplay;
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, state, .{});
    defer parsed.deinit();
    const parts = parsed.value.array.items;
    try std.testing.expectEqual(@as(usize, 3), parts.len);
    try std.testing.expectEqualStrings("reasoning", parts[0].object.get("type").?.string);
    const metadata = parts[0].object.get("providerOptions").?.object.get("openai").?.object;
    try std.testing.expectEqualStrings("reason-1", metadata.get("itemId").?.string);
    try std.testing.expectEqualStrings("complete", metadata.get("reasoningEncryptedContent").?.string);
    try std.testing.expectEqualStrings("text", parts[1].object.get("type").?.string);
    try std.testing.expectEqualStrings("tool-call", parts[2].object.get("type").?.string);
    try std.testing.expectEqualStrings("signature", parts[2].object.get("providerOptions").?.object.get("vertex").?.object.get("thoughtSignature").?.string);
}

test "Gateway replay preserves restarted reasoning and text segments" {
    const alloc = std.testing.allocator;
    const Fixture = struct {
        fn event(writer: *std.Io.Writer, value: anytype) !void {
            try writer.writeAll("data: ");
            try text_utils.writeJsonCompact(value, writer);
            try writer.writeAll("\n\n");
        }

        fn discard(_: *anyopaque, _: []const u8) void {}
    };
    var distinct_id_replay: ?[]u8 = null;
    defer if (distinct_id_replay) |replay| alloc.free(replay);

    for ([_]bool{ false, true }) |reuse_ids| {
        errdefer std.debug.print("failed case: {}\n", .{reuse_ids});
        var payload: std.Io.Writer.Allocating = .init(alloc);
        defer payload.deinit();
        const labels = [_][]const u8{ "A", "B", "C" };
        for (labels) |label| {
            const id = if (reuse_ids) "0" else label;
            try Fixture.event(&payload.writer, .{ .type = "reasoning-start", .id = id });
            try Fixture.event(&payload.writer, .{ .type = "reasoning-delta", .id = id, .delta = "" });
            try Fixture.event(&payload.writer, .{ .type = "reasoning-delta", .id = id, .delta = label });
            try Fixture.event(&payload.writer, .{ .type = "reasoning-end", .id = id, .providerMetadata = .{ .anthropic = .{ .signature = label } } });
            try Fixture.event(&payload.writer, .{ .type = "text-start", .id = id });
            try Fixture.event(&payload.writer, .{ .type = "text-delta", .id = id, .delta = label });
            try Fixture.event(&payload.writer, .{ .type = "text-end", .id = id });
            try Fixture.event(&payload.writer, .{ .type = "tool-call", .toolCallId = label, .toolName = "exa_search", .input = .{ .query = label }, .providerExecuted = true });
            try Fixture.event(&payload.writer, .{ .type = "tool-result", .toolCallId = label, .result = .{ .results = .{} } });
        }
        try Fixture.event(&payload.writer, .{ .type = "finish", .finishReason = .{ .unified = "stop" } });
        var reader = std.Io.Reader.fixed(payload.written());
        var cancelled = std.atomic.Value(bool).init(false);
        var completion = try consumeGatewaySseStream(alloc, &reader, undefined, Fixture.discard, null, null, null, null, null, null, &cancelled, null, .{}, null, null, .{});
        defer deinitGatewayCompletion(alloc, &completion);
        try std.testing.expectEqualStrings("ABC", completion.content.?);
        try std.testing.expectEqual(@as(usize, 3), completion.tool_calls.len);
        const replay = completion.provider_state_json orelse return error.TestExpectedProviderReplay;
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, replay, .{});
        defer parsed.deinit();
        const parts = parsed.value.array.items;
        try std.testing.expectEqual(@as(usize, 9), parts.len);
        for (labels, 0..) |label, i| {
            const reasoning = parts[i * 3].object;
            try std.testing.expectEqualStrings("reasoning", reasoning.get("type").?.string);
            try std.testing.expectEqualStrings(label, reasoning.get("text").?.string);
            try std.testing.expectEqualStrings(label, reasoning.get("providerOptions").?.object.get("anthropic").?.object.get("signature").?.string);
            const text = parts[i * 3 + 1].object;
            try std.testing.expectEqualStrings("text", text.get("type").?.string);
            try std.testing.expectEqual(@as(i64, @intCast(i)), text.get("offset").?.integer);
            try std.testing.expectEqual(@as(i64, 1), text.get("length").?.integer);
            try std.testing.expectEqualStrings(label, parts[i * 3 + 2].object.get("toolCallId").?.string);
            try std.testing.expectEqualStrings(label, completion.tool_calls[i].id);
            try std.testing.expectEqual(types.ToolExecutionProvenance.provider_executed, completion.tool_calls[i].provenance);
        }
        if (distinct_id_replay) |expected| {
            try std.testing.expectEqualStrings(expected, replay);
        } else {
            distinct_id_replay = try alloc.dupe(u8, replay);
        }
    }
}

test "Gateway replay rejects late deltas without a segment restart" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "reasoning", "text" }) |kind| {
        errdefer std.debug.print("failed case: {s}\n", .{kind});
        const payload = try alloc.print(
            "data: {{\"type\":\"{s}-start\",\"id\":\"0\"}}\n\n" ++
                "data: {{\"type\":\"{s}-end\",\"id\":\"0\"}}\n\n" ++
                "data: {{\"type\":\"{s}-delta\",\"id\":\"0\",\"delta\":\"\"}}\n\n",
            .{ kind, kind, kind },
        );
        defer alloc.free(payload);
        var reader = std.Io.Reader.fixed(payload);
        var cancelled = std.atomic.Value(bool).init(false);
        const Noop = struct {
            fn discard(_: *anyopaque, _: []const u8) void {}
        };
        try std.testing.expectError(error.InvalidProviderState, consumeGatewaySseStream(alloc, &reader, undefined, Noop.discard, null, null, null, null, null, null, &cancelled, null, .{}, null, null, .{}));
    }
}

test "a progress update from a Claude model that writes them is reply text, and its signed block keeps the bytes it showed" {
    const alloc = std.testing.allocator;
    // The shape AI Gateway streams for anthropic/claude-opus-5.5 when a
    // request asks `thinking.display: "updates"`: hidden reasoning, then the
    // note written before the call, each signed.
    const payload =
        "data: {\"type\":\"reasoning-start\",\"id\":\"0\"}\n\n" ++
        "data: {\"type\":\"reasoning-delta\",\"id\":\"0\",\"delta\":\"\",\"providerMetadata\":{\"anthropic\":{\"signature\":\"sig-think\"}}}\n\n" ++
        "data: {\"type\":\"reasoning-end\",\"id\":\"0\"}\n\n" ++
        "data: {\"type\":\"reasoning-start\",\"id\":\"1\"}\n\n" ++
        "data: {\"type\":\"reasoning-delta\",\"id\":\"1\",\"delta\":\"The build is green.\"}\n\n" ++
        "data: {\"type\":\"reasoning-delta\",\"id\":\"1\",\"delta\":\"\\n\\n\"}\n\n" ++
        "data: {\"type\":\"reasoning-delta\",\"id\":\"1\",\"delta\":\"\",\"providerMetadata\":{\"anthropic\":{\"signature\":\"sig-note\"}}}\n\n" ++
        "data: {\"type\":\"reasoning-end\",\"id\":\"1\"}\n\n" ++
        "data: {\"type\":\"text-start\",\"id\":\"2\"}\n\n" ++
        "data: {\"type\":\"text-delta\",\"id\":\"2\",\"delta\":\"Which next?\"}\n\n" ++
        "data: {\"type\":\"text-end\",\"id\":\"2\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"toolu_1\",\"toolName\":\"ask_user_question\",\"input\":\"{}\"}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"tool-calls\",\"raw\":\"tool_use\"}}\n\n";
    const Recorded = struct {
        text: std.ArrayList(u8) = .empty,
        reasoning: std.ArrayList(u8) = .empty,

        fn content(ctx: *anyopaque, chunk: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.text.appendSlice(std.testing.allocator, chunk) catch @panic("test chunk");
        }

        fn thought(ctx: *anyopaque, chunk: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.reasoning.appendSlice(std.testing.allocator, chunk) catch @panic("test chunk");
        }
    };
    for ([_]struct { model: []const u8, writes_updates: bool }{
        .{ .model = "anthropic/claude-opus-5.5", .writes_updates = true },
        // An older Claude sends summarized reasoning, which stays thinking.
        .{ .model = "anthropic/claude-opus-4.8", .writes_updates = false },
    }) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.model});
        var recorded: Recorded = .{};
        defer recorded.text.deinit(alloc);
        defer recorded.reasoning.deinit(alloc);
        var reader = std.Io.Reader.fixed(payload);
        var cancelled = std.atomic.Value(bool).init(false);
        var completion = try consumeSseStreamBounded(alloc, &reader, &recorded, Recorded.content, null, null, null, Recorded.thought, null, null, null, null, null, &cancelled, null, null, null, max_sse_aggregate_bytes, null, .{}, null, case.model, .{});
        defer deinitGatewayCompletion(alloc, &completion);

        const content = completion.content.?;
        try std.testing.expectEqualStrings(content, recorded.text.items);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, completion.provider_state_json.?, .{});
        defer parsed.deinit();
        const parts = parsed.value.array.items;
        try std.testing.expectEqual(@as(usize, 4), parts.len);
        try std.testing.expectEqualStrings("sig-note", parts[1].object.get("providerOptions").?.object.get("anthropic").?.object.get("signature").?.string);
        try std.testing.expectEqualStrings("The build is green.\n\n", parts[1].object.get("text").?.string);
        try std.testing.expect(parts[0].object.get("offset") == null);
        const text_offset: usize = @intCast(parts[2].object.get("offset").?.integer);
        try std.testing.expectEqualStrings("Which next?", content[text_offset..]);
        if (case.writes_updates) {
            try std.testing.expectEqualStrings("The build is green.\n\nWhich next?", content);
            try std.testing.expectEqualStrings("", recorded.reasoning.items);
            try std.testing.expectEqual(@as(i64, 0), parts[1].object.get("offset").?.integer);
            try std.testing.expectEqual(@as(i64, 21), parts[1].object.get("length").?.integer);
        } else {
            try std.testing.expectEqualStrings("Which next?", content);
            try std.testing.expectEqualStrings("The build is green.\n\n", recorded.reasoning.items);
            try std.testing.expect(parts[1].object.get("offset") == null);
        }
    }
}

test "Gateway separates provider message items in assistant text" {
    const alloc = std.testing.allocator;
    const Message = struct {
        id: []const u8,
        /// Null for providers that split one message into unmarked blocks.
        item: ?struct { phase: ?[]const u8 = null } = .{},
        fragments: []const []const u8,
    };
    const Fixture = struct {
        const Options = struct { itemId: []const u8, phase: ?[]const u8 };
        const Metadata = struct { openai: Options };

        fn event(writer: *std.Io.Writer, value: anytype) !void {
            try writer.writeAll("data: ");
            try std.json.Stringify.value(value, .{ .emit_null_optional_fields = false }, writer);
            try writer.writeAll("\n\n");
        }

        fn message(writer: *std.Io.Writer, value: Message) !void {
            const metadata: ?Metadata = if (value.item) |item| .{ .openai = .{ .itemId = value.id, .phase = item.phase } } else null;
            try event(writer, .{ .type = "text-start", .id = value.id, .providerMetadata = metadata });
            for (value.fragments) |fragment| try event(writer, .{ .type = "text-delta", .id = value.id, .delta = fragment });
            try event(writer, .{ .type = "text-end", .id = value.id });
        }
    };
    const Chunks = struct {
        text: std.ArrayList(u8) = .empty,
        separators: usize = 0,
        failed: bool = false,

        fn record(ctx: *anyopaque, chunk: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.eql(u8, chunk, types.ProviderReplay.message_separator)) self.separators += 1;
            self.text.appendSlice(std.testing.allocator, chunk) catch {
                self.failed = true;
            };
        }
    };
    const captured = [_]Message{
        .{ .id = "A", .item = .{ .phase = "commentary" }, .fragments = &.{ "Hi! What would ", "you like help with?" } },
        .{ .id = "B", .item = .{ .phase = "final_answer" }, .fragments = &.{ "Hi! What can ", "I help you with?" } },
    };
    const cases = [_]struct { name: []const u8, messages: []const Message, expected: []const u8, separators: usize }{
        .{ .name = "captured items with phases", .messages = &captured, .expected = "Hi! What would you like help with?\n\nHi! What can I help you with?", .separators = 1 },
        .{ .name = "two items with no phase", .messages = &.{
            .{ .id = "A", .fragments = &.{"First."} },
            .{ .id = "B", .fragments = &.{"Second."} },
        }, .expected = "First.\n\nSecond.", .separators = 1 },
        .{ .name = "three final answers", .messages = &.{
            .{ .id = "A", .item = .{ .phase = "final_answer" }, .fragments = &.{"One."} },
            .{ .id = "B", .item = .{ .phase = "final_answer" }, .fragments = &.{"Two."} },
            .{ .id = "C", .item = .{ .phase = "final_answer" }, .fragments = &.{"Three."} },
        }, .expected = "One.\n\nTwo.\n\nThree.", .separators = 2 },
        .{ .name = "an empty commentary item between", .messages = &.{
            .{ .id = "A", .item = .{ .phase = "commentary" }, .fragments = &.{"Checking."} },
            .{ .id = "E", .item = .{ .phase = "commentary" }, .fragments = &.{} },
            .{ .id = "B", .item = .{ .phase = "final_answer" }, .fragments = &.{"Done."} },
        }, .expected = "Checking.\n\nDone.", .separators = 1 },
        .{ .name = "two parts with no item", .messages = &.{
            .{ .id = "0", .item = null, .fragments = &.{"Paris is "} },
            .{ .id = "1", .item = null, .fragments = &.{"the capital."} },
        }, .expected = "Paris is the capital.", .separators = 0 },
        // Both neighbors must be message items before they are separated.
        .{ .name = "a message item, then a part with no item", .messages = &.{
            .{ .id = "A", .item = .{ .phase = "final_answer" }, .fragments = &.{"Paris is "} },
            .{ .id = "1", .item = null, .fragments = &.{"the capital."} },
        }, .expected = "Paris is the capital.", .separators = 0 },
        .{ .name = "a part with no item, then a message item", .messages = &.{
            .{ .id = "0", .item = null, .fragments = &.{"Paris is "} },
            .{ .id = "B", .item = .{ .phase = "final_answer" }, .fragments = &.{"the capital."} },
        }, .expected = "Paris is the capital.", .separators = 0 },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        var payload: std.Io.Writer.Allocating = .init(alloc);
        defer payload.deinit();
        for (case.messages) |message| try Fixture.message(&payload.writer, message);
        try Fixture.event(&payload.writer, .{ .type = "finish", .finishReason = .{ .unified = "stop" } });
        var chunks: Chunks = .{};
        defer chunks.text.deinit(alloc);
        var reader = std.Io.Reader.fixed(payload.written());
        var cancelled = std.atomic.Value(bool).init(false);
        var completion = try consumeGatewaySseStream(alloc, &reader, &chunks, Chunks.record, null, null, null, null, null, null, &cancelled, null, .{}, null, "openai/gpt-5.5", .{});
        defer deinitGatewayCompletion(alloc, &completion);
        const content = completion.content.?;
        try std.testing.expectEqualStrings(case.expected, content);
        try std.testing.expect(!chunks.failed);
        try std.testing.expectEqualStrings(content, chunks.text.items);
        try std.testing.expectEqual(case.separators, chunks.separators);

        const replay = completion.provider_state_json orelse {
            // Unmarked blocks carry no provider state to replay.
            for (case.messages) |message| try std.testing.expect(message.item == null);
            continue;
        };
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, replay, .{});
        defer parsed.deinit();
        const parts = parsed.value.array.items;
        try std.testing.expectEqual(case.messages.len, parts.len);
        for (case.messages, parts) |message, part| {
            const text = try std.mem.concat(alloc, u8, message.fragments);
            defer alloc.free(text);
            const offset: usize = @intCast(part.object.get("offset").?.integer);
            const length: usize = @intCast(part.object.get("length").?.integer);
            try std.testing.expectEqualStrings(text, content[offset..][0..length]);
            const item = message.item orelse {
                try std.testing.expect(part.object.get("providerOptions") == null);
                continue;
            };
            const openai = part.object.get("providerOptions").?.object.get("openai").?.object;
            try std.testing.expectEqualStrings(message.id, openai.get("itemId").?.string);
            if (item.phase) |phase| {
                try std.testing.expectEqualStrings(phase, openai.get("phase").?.string);
            } else {
                try std.testing.expect(openai.get("phase") == null);
            }
        }
    }

    // A provider-executed tool between messages keeps both messages and the call.
    {
        var payload: std.Io.Writer.Allocating = .init(alloc);
        defer payload.deinit();
        try Fixture.message(&payload.writer, .{ .id = "A", .item = .{ .phase = "commentary" }, .fragments = &.{"Searching."} });
        try Fixture.event(&payload.writer, .{ .type = "tool-input-start", .id = "call", .toolName = "exa_search" });
        try Fixture.event(&payload.writer, .{ .type = "tool-input-delta", .id = "call", .delta = "{\"query\":\"fx\"}" });
        try Fixture.event(&payload.writer, .{ .type = "tool-input-end", .id = "call" });
        try Fixture.event(&payload.writer, .{ .type = "tool-call", .toolCallId = "call", .toolName = "exa_search", .input = .{ .query = "fx" }, .providerExecuted = true });
        try Fixture.event(&payload.writer, .{ .type = "tool-result", .toolCallId = "call", .result = .{ .results = .{} } });
        try Fixture.message(&payload.writer, .{ .id = "B", .item = .{ .phase = "final_answer" }, .fragments = &.{ "Found ", "it." } });
        try Fixture.event(&payload.writer, .{ .type = "finish", .finishReason = .{ .unified = "stop" } });
        var chunks: Chunks = .{};
        defer chunks.text.deinit(alloc);
        var reader = std.Io.Reader.fixed(payload.written());
        var cancelled = std.atomic.Value(bool).init(false);
        var completion = try consumeGatewaySseStream(alloc, &reader, &chunks, Chunks.record, null, null, null, null, null, null, &cancelled, null, .{}, null, "openai/gpt-5.5", .{});
        defer deinitGatewayCompletion(alloc, &completion);
        try std.testing.expectEqualStrings("Searching.\n\nFound it.", completion.content.?);
        try std.testing.expectEqualStrings(completion.content.?, chunks.text.items);
        try std.testing.expectEqual(@as(usize, 1), completion.tool_calls.len);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, completion.provider_state_json.?, .{});
        defer parsed.deinit();
        const parts = parsed.value.array.items;
        try std.testing.expectEqual(@as(usize, 3), parts.len);
        try std.testing.expectEqual(@as(i64, 0), parts[0].object.get("offset").?.integer);
        try std.testing.expectEqual(@as(i64, 10), parts[0].object.get("length").?.integer);
        try std.testing.expectEqualStrings("call", parts[1].object.get("toolCallId").?.string);
        try std.testing.expectEqual(@as(i64, 12), parts[2].object.get("offset").?.integer);
        try std.testing.expectEqual(@as(i64, 9), parts[2].object.get("length").?.integer);
    }

    // Text from a part that never started still follows the separator.
    {
        var payload: std.Io.Writer.Allocating = .init(alloc);
        defer payload.deinit();
        try Fixture.message(&payload.writer, .{ .id = "A", .item = .{ .phase = "commentary" }, .fragments = &.{"One."} });
        try Fixture.event(&payload.writer, .{ .type = "text-start", .id = "E", .providerMetadata = Fixture.Metadata{ .openai = .{ .itemId = "E", .phase = "final_answer" } } });
        try Fixture.event(&payload.writer, .{ .type = "text-delta", .id = "Z", .delta = "Two." });
        try Fixture.event(&payload.writer, .{ .type = "finish", .finishReason = .{ .unified = "stop" } });
        var chunks: Chunks = .{};
        defer chunks.text.deinit(alloc);
        var reader = std.Io.Reader.fixed(payload.written());
        var cancelled = std.atomic.Value(bool).init(false);
        var completion = try consumeGatewaySseStream(alloc, &reader, &chunks, Chunks.record, null, null, null, null, null, null, &cancelled, null, .{}, null, "openai/gpt-5.5", .{});
        defer deinitGatewayCompletion(alloc, &completion);
        try std.testing.expectEqualStrings("One.\n\nTwo.", completion.content.?);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, completion.provider_state_json.?, .{});
        defer parsed.deinit();
        const parts = parsed.value.array.items;
        try std.testing.expectEqual(@as(usize, 3), parts.len);
        try std.testing.expectEqual(@as(i64, 6), parts[2].object.get("offset").?.integer);
        try std.testing.expectEqual(@as(i64, 4), parts[2].object.get("length").?.integer);
    }

    // A capture limit can end inside the separator; the stream still sees all of it.
    {
        var payload: std.Io.Writer.Allocating = .init(alloc);
        defer payload.deinit();
        for (captured) |message| try Fixture.message(&payload.writer, message);
        try Fixture.event(&payload.writer, .{ .type = "finish", .finishReason = .{ .unified = "stop" } });
        var chunks: Chunks = .{};
        defer chunks.text.deinit(alloc);
        var reader = std.Io.Reader.fixed(payload.written());
        var cancelled = std.atomic.Value(bool).init(false);
        const first_len = "Hi! What would you like help with?".len;
        var completion = try consumeGatewaySseStream(alloc, &reader, &chunks, Chunks.record, null, null, null, null, null, null, &cancelled, first_len + 1, .{}, null, null, .{});
        defer deinitGatewayCompletion(alloc, &completion);
        try std.testing.expectEqualStrings("Hi! What would you like help with?\n", completion.content.?);
        try std.testing.expectEqualStrings(cases[0].expected, chunks.text.items);
        try std.testing.expect(completion.provider_state_json == null);
    }

    // Non-OpenAI and unknown models keep the separator while dropping text-only replay.
    for ([_]?[]const u8{ "zai/glm-5.3", null }) |model| {
        var payload: std.Io.Writer.Allocating = .init(alloc);
        defer payload.deinit();
        for (captured) |message| try Fixture.message(&payload.writer, message);
        try Fixture.event(&payload.writer, .{ .type = "finish", .finishReason = .{ .unified = "stop" } });
        var chunks: Chunks = .{};
        defer chunks.text.deinit(alloc);
        var reader = std.Io.Reader.fixed(payload.written());
        var cancelled = std.atomic.Value(bool).init(false);
        var completion = try consumeGatewaySseStream(alloc, &reader, &chunks, Chunks.record, null, null, null, null, null, null, &cancelled, null, .{}, null, model, .{});
        defer deinitGatewayCompletion(alloc, &completion);
        try std.testing.expectEqualStrings(cases[0].expected, completion.content.?);
        try std.testing.expect(completion.provider_state_json == null);
    }
}

test "Gateway replay assembly is allocation-safe and rejects incomplete metadata" {
    const Check = struct {
        fn run(alloc: std.mem.Allocator) !void {
            var replay = GatewayReplayBuilder{ .alloc = alloc };
            defer replay.deinit();
            for ([_][]const u8{
                "{\"type\":\"reasoning-start\",\"id\":\"r\",\"providerMetadata\":{\"anthropic\":{\"redactedData\":\"opaque\"}}}",
                "{\"type\":\"reasoning-delta\",\"id\":\"r\",\"delta\":\"\",\"providerMetadata\":{\"anthropic\":{\"signature\":\"signed\"}}}",
                "{\"type\":\"reasoning-end\",\"id\":\"r\"}",
                "{\"type\":\"reasoning-start\",\"id\":\"r\"}",
                "{\"type\":\"reasoning-delta\",\"id\":\"r\",\"delta\":\"\",\"providerMetadata\":{\"anthropic\":{\"signature\":\"second\"}}}",
                "{\"type\":\"reasoning-end\",\"id\":\"r\"}",
            }) |event| {
                const parsed = try std.json.parseFromSlice(std.json.Value, alloc, event, .{});
                defer parsed.deinit();
                try replay.observe(parsed.value, 0, false);
            }
            const output = (replay.finish("", &.{}, .keep) catch |err| switch (err) {
                error.WriteFailed => return error.OutOfMemory,
                else => return err,
            }).?;
            defer alloc.free(output);
            try std.testing.expect(std.mem.find(u8, output, "opaque") != null);
            try std.testing.expect(std.mem.find(u8, output, "signed") != null);
            try std.testing.expect(std.mem.find(u8, output, "second") != null);
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Check.run, .{});
    var replay = GatewayReplayBuilder{ .alloc = std.testing.allocator };
    defer replay.deinit();
    const incomplete = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"type\":\"reasoning-start\",\"id\":\"r\",\"providerMetadata\":{\"anthropic\":{\"signature\":\"partial\"}}}", .{});
    defer incomplete.deinit();
    try replay.observe(incomplete.value, 0, false);
    try std.testing.expectError(error.InvalidProviderState, replay.finish("", &.{}, .keep));
    try std.testing.expectError(error.ProviderStateTooLarge, replay.reserve(types.ProviderReplay.max_bytes));
}

test "consumeSseStream traces every SSE event with keyless metadata" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "reasoning-sse.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "sse");

    const payload =
        "data: {\"type\":\"reasoning-start\",\"id\":\"r1\"}\n" ++
        "\n" ++
        "data: {\"type\":\"reasoning-delta\",\"id\":\"r1\",\"delta\":\"FX_REASONING_SENTINEL\",\"providerMetadata\":{\"anthropic\":{\"signature\":\"FX_PROVIDER_SIGNATURE\"}}}\n" ++
        "\n" ++
        "data: {\"type\":\"reasoning-end\",\"id\":\"r1\"}\n" ++
        "\n" ++
        "data: {\"type\":\"reasoning-future\",\"FX_DYNAMIC_KEY_SENTINEL\":\"FX_UNKNOWN_REASONING_SENTINEL\"}\n" ++
        "\n" ++
        "data: {\"type\":\"text-start\",\"id\":\"t1\"}\n" ++
        "\n" ++
        "data: {\"type\":\"text-delta\",\"id\":\"t1\",\"delta\":\"answer\"}\n" ++
        "\n" ++
        "data: {\"type\":\"text-end\",\"id\":\"t1\"}\n" ++
        "\n" ++
        "data: {\"type\":\"tool-input-start\",\"id\":\"c1\",\"toolName\":\"read_file\"}\n" ++
        "\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"c1\",\"delta\":\"{\\\"path\\\":\\\"/tmp/input\\\"}\"}\n" ++
        "\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"c1\",\"toolName\":\"read_file\",\"input\":{\"path\":\"/tmp/input\"}}\n" ++
        "\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\",\"raw\":\"end_turn\"},\"usage\":{\"inputTokens\":{\"total\":21},\"outputTokens\":{\"total\":8}}}\n" ++
        "\n" ++
        "data: [DONE]\n" ++
        "\n";

    const Capture = struct {
        content_chunks: usize = 0,
        tool_starts: usize = 0,

        fn onContent(ctx: *anyopaque, chunk: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.eql(u8, chunk, "answer")) self.content_chunks += 1;
        }

        fn onToolStart(ctx: *anyopaque, _: []const u8, _: []const u8, _: ?[]const u8, _: ?[]const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.tool_starts += 1;
        }
    };

    var capture = Capture{};
    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    var completion = try consumeGatewaySseStream(alloc, &reader, &capture, Capture.onContent, Capture.onToolStart, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(alloc, &completion);
    debug_trace.shutdown();

    try std.testing.expectEqualStrings("answer", completion.content.?);
    try std.testing.expectEqual(types.ProviderFinishReason.stop, completion.finish_reason.?);
    try std.testing.expectEqual(@as(?u64, 21), completion.usage.input_tokens);
    try std.testing.expectEqual(@as(?u64, 8), completion.usage.output_tokens);
    try std.testing.expectEqual(@as(usize, 1), capture.content_chunks);
    try std.testing.expect(capture.tool_starts >= 1);
    try std.testing.expectEqual(@as(usize, 1), completion.tool_calls.len);
    try std.testing.expectEqualStrings("read_file", completion.tool_calls[0].name);

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);

    try std.testing.expectEqual(@as(usize, 11), std.mem.count(u8, trace, "event type="));
    try std.testing.expect(std.mem.find(u8, trace, "event type=reasoning-start bytes=") != null);
    try std.testing.expect(std.mem.find(u8, trace, "event type=reasoning-delta bytes=") != null);
    try std.testing.expect(std.mem.find(u8, trace, "event type=reasoning-end bytes=") != null);
    try std.testing.expect(std.mem.find(u8, trace, "event type=unknown bytes=") != null);
    try std.testing.expect(std.mem.find(u8, trace, "event type=text-delta bytes=") != null);
    try std.testing.expect(std.mem.find(u8, trace, "preview=<object_fields=") != null);
    try std.testing.expect(std.mem.find(u8, trace, "reasoning-future") == null);
    try std.testing.expect(std.mem.find(u8, trace, "FX_DYNAMIC_KEY_SENTINEL") == null);
    try std.testing.expect(std.mem.find(u8, trace, "FX_REASONING_SENTINEL") == null);
    try std.testing.expect(std.mem.find(u8, trace, "FX_UNKNOWN_REASONING_SENTINEL") == null);
    try std.testing.expect(std.mem.find(u8, trace, "FX_PROVIDER_SIGNATURE") == null);
    try std.testing.expect(std.mem.find(u8, trace, "/tmp/input") == null);
    try std.testing.expect(std.mem.find(u8, trace, "answer") == null);
}

test "consumeSseStream keyless tracing handles oversized CRLF payloads" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "oversized-reasoning-sse.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "sse");

    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(alloc);
    try payload.appendSlice(alloc, "data: {\"type\":\"reasoning-start\",\"id\":\"r1\"}\r\n\r\ndata: {\"type\":\"reasoning-delta\",\"id\":\"r1\",\"delta\":\"FX_OVERSIZED_REASONING_HEAD_");
    const reasoning_bytes = try alloc.alloc(u8, 256 * 1024);
    defer alloc.free(reasoning_bytes);
    fillUniqueSseAscii(reasoning_bytes, 2);
    try payload.appendSlice(alloc, reasoning_bytes);
    try payload.appendSlice(
        alloc,
        "FX_OVERSIZED_REASONING_TAIL\",\"providerMetadata\":{\"anthropic\":{\"signature\":\"FX_OVERSIZED_SIGNATURE\"}}}\r\n\r\n" ++
            "data: {\"type\":\"reasoning-end\",\"id\":\"r1\"}\r\n\r\n" ++
            "data: {\"type\":\"text-delta\",\"id\":\"t1\",\"delta\":\"answer\"}\r\n\r\n" ++
            "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"},\"usage\":{\"inputTokens\":{\"total\":1},\"outputTokens\":{\"total\":2}}}\r\n\r\n" ++
            "data: [DONE]\r\n\r\n",
    );

    const Capture = struct {
        fn onContent(_: *anyopaque, _: []const u8) void {}
    };
    var capture: u8 = 0;
    var reader = std.Io.Reader.fixed(payload.items);
    var cancel_flag = std.atomic.Value(bool).init(false);
    var completion = try consumeGatewaySseStream(alloc, &reader, &capture, Capture.onContent, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(alloc, &completion);
    debug_trace.shutdown();

    try std.testing.expectEqualStrings("answer", completion.content.?);
    try std.testing.expectEqual(types.ProviderFinishReason.stop, completion.finish_reason.?);
    try std.testing.expectEqual(@as(?u64, 1), completion.usage.input_tokens);
    try std.testing.expectEqual(@as(?u64, 2), completion.usage.output_tokens);

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "event type=reasoning-delta"));
    try std.testing.expect(std.mem.find(u8, trace, "preview=<object_fields=") != null);
    try std.testing.expect(std.mem.find(u8, trace, "FX_OVERSIZED_REASONING_HEAD") == null);
    try std.testing.expect(std.mem.find(u8, trace, "FX_OVERSIZED_REASONING_TAIL") == null);
    try std.testing.expect(std.mem.find(u8, trace, "FX_OVERSIZED_SIGNATURE") == null);
    try std.testing.expect(std.mem.find(u8, trace, "answer") == null);
}

test "E2E gateway URL override accepts loopback HTTP only" {
    try std.testing.expectEqualStrings(
        "https://ai-gateway.vercel.sh/v4/ai/language-model",
        try selectE2eGatewayUrl(null, "https://ai-gateway.vercel.sh/v4/ai/language-model"),
    );
    try std.testing.expectEqualStrings(
        "http://127.0.0.1:43123/v4/ai/language-model",
        try selectE2eGatewayUrl("http://127.0.0.1:43123/v4/ai/language-model", "https://ai-gateway.vercel.sh/v4/ai/language-model"),
    );
    try std.testing.expectEqualStrings(
        "http://[::1]:43123/v1/models",
        try selectE2eGatewayUrl("http://[::1]:43123/v1/models", "https://ai-gateway.vercel.sh/v1/models"),
    );
    try std.testing.expectError(
        error.InvalidE2EGatewayUrl,
        selectE2eGatewayUrl("https://ai-gateway.vercel.sh/v4/ai/language-model", "https://ai-gateway.vercel.sh/v4/ai/language-model"),
    );
    try std.testing.expectError(
        error.InvalidE2EGatewayUrl,
        selectE2eGatewayUrl("http://127.0.0.1:43123@ai-gateway.vercel.sh/v4/ai/language-model", "https://ai-gateway.vercel.sh/v4/ai/language-model"),
    );
}

test "E2E gateway URL override refuses a bracketed host with text after it" {
    // `std.Uri.parse` reads the first as host `[::1]` and port 43123, dropping `evil.test`.
    for ([_][]const u8{ "http://[::1]evil.test:43123/v1/models", "http://[::1]x:43123/v1/models", "http://[]:43123/v1/models" }) |url| {
        errdefer std.debug.print("failed case: {s}\n", .{url});
        try std.testing.expectError(
            error.InvalidE2EGatewayUrl,
            selectE2eGatewayUrl(url, "https://ai-gateway.vercel.sh/v1/models"),
        );
        try std.testing.expect(!isLoopbackHttpUrl(url));
    }
    try std.testing.expect(isLoopbackHttpUrl("http://[::1]:43123/v1/models"));
}

test "StreamResult.deinit frees owned completion fields" {
    const alloc = std.testing.allocator;
    var calls = try alloc.alloc(types.ToolCall, 1);
    calls[0] = .{
        .id = try alloc.dupe(u8, "call_1"),
        .name = try alloc.dupe(u8, "read_file"),
        .arguments_json = try alloc.dupe(u8, "{}"),
        .provider_result = try alloc.dupe(u8, "{\"ok\":true}"),
    };
    var result = StreamResult{
        .status = .ok,
        .completion = .{
            .content = try alloc.dupe(u8, "hello"),
            .finish_reason = .stop,
            .tool_calls = calls,
            .provider_failure_detail = try alloc.dupe(u8, "provider detail"),
            .provider_state_json = try alloc.dupe(u8, "[]"),
        },
        .err_body = try alloc.dupe(u8, "err"),
    };

    result.deinit(alloc);
    result.deinit(alloc);

    try std.testing.expectEqual(std.http.Status.ok, result.status);
    try std.testing.expect(result.completion.content == null);
    try std.testing.expect(result.completion.tool_calls.len == 0);
    try std.testing.expect(result.completion.provider_state_json == null);
    try std.testing.expect(result.err_body == null);
}

test "StreamResult.deinit releases parsed provider replay" {
    const alloc = std.testing.allocator;
    const payload =
        "data: {\"type\":\"reasoning-start\",\"id\":\"r\"}\n\n" ++
        "data: {\"type\":\"reasoning-delta\",\"id\":\"r\",\"delta\":\"reasoning\"}\n\n" ++
        "data: {\"type\":\"reasoning-end\",\"id\":\"r\"}\n\n" ++
        "data: {\"type\":\"text-delta\",\"id\":\"t\",\"delta\":\"answer\"}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n\n";
    const Noop = struct {
        fn discard(_: *anyopaque, _: []const u8) void {}
    };
    var reader = std.Io.Reader.fixed(payload);
    var cancelled = std.atomic.Value(bool).init(false);
    var result = StreamResult{
        .status = .ok,
        .completion = try consumeGatewaySseStream(alloc, &reader, undefined, Noop.discard, null, null, null, null, null, null, &cancelled, null, .{}, null, null, .{}),
    };
    defer result.deinit(alloc);
    try std.testing.expect(result.completion.provider_state_json != null);
    try std.testing.expectEqualStrings("answer", result.completion.content.?);
}

test "findResolvedModelHeader reads gateway model response header" {
    const response_bytes = "HTTP/1.1 200 OK\r\n" ++
        "content-type: text/event-stream\r\n" ++
        "x-vercel-ai-gateway-model: anthropic/claude-opus-4.7 \r\n" ++
        "\r\n";
    const head = try std.http.Client.Response.Head.parse(response_bytes);

    const header = findResolvedModelHeader(head) orelse return error.ExpectedResolvedModelHeader;
    try std.testing.expectEqualStrings("x-vercel-ai-gateway-model", header.name);
    try std.testing.expectEqualStrings("anthropic/claude-opus-4.7", header.value);
}

test "findResolvedModelHeader ignores unrelated headers" {
    const response_bytes = "HTTP/1.1 200 OK\r\n" ++
        "content-type: text/event-stream\r\n" ++
        "x-vercel-id: sfo1::abc\r\n" ++
        "\r\n";
    const head = try std.http.Client.Response.Head.parse(response_bytes);

    try std.testing.expect(findResolvedModelHeader(head) == null);
}

test "gateway retry policy covers rate limits and transient server errors" {
    try std.testing.expect(isRetryableGatewayStatus(.too_many_requests));
    try std.testing.expect(isRetryableGatewayStatus(.internal_server_error));
    try std.testing.expect(isRetryableGatewayStatus(.bad_gateway));
    try std.testing.expect(isRetryableGatewayStatus(.service_unavailable));
    try std.testing.expect(isRetryableGatewayStatus(.gateway_timeout));
    var code: u16 = 100;
    while (code <= 999) : (code += 1) {
        const status: std.http.Status = @fromBackingInt(@intCast(code));
        try std.testing.expectEqual(code == 429 or (code >= 500 and code <= 599 and code != 501 and code != 505), isRetryableGatewayStatus(status));
    }
    try std.testing.expect(!isRetryableGatewayStatus(.bad_request));
    try std.testing.expect(!isRetryableGatewayStatus(.unauthorized));
    try std.testing.expect(!isRetryableGatewayStatus(.forbidden));
}

test "gateway retry delay respects bounded retry-after seconds" {
    const response_bytes = "HTTP/1.1 429 Too Many Requests\r\n" ++
        "Retry-After: 2\r\n" ++
        "\r\n";
    const head = try std.http.Client.Response.Head.parse(response_bytes);
    try std.testing.expectEqual(@as(u64, 2 * std.time.ns_per_s), retryDelayNsForResponse(head, 0));

    const clamped_bytes = "HTTP/1.1 429 Too Many Requests\r\n" ++
        "retry-after: 999\r\n" ++
        "\r\n";
    const clamped = try std.http.Client.Response.Head.parse(clamped_bytes);
    try std.testing.expectEqual(gateway_retry_after_max_ns, retryDelayNsForResponse(clamped, 0));
    try std.testing.expectEqual(@as(?u64, 999), retryAfterSeconds(clamped));

    const invalid_bytes = "HTTP/1.1 503 Service Unavailable\r\n" ++
        "retry-after: later\r\n" ++
        "\r\n";
    const invalid = try std.http.Client.Response.Head.parse(invalid_bytes);
    try std.testing.expectEqual(@as(u64, 2 * gateway_retry_base_delay_ns), retryDelayNsForResponse(invalid, 1));
}

// Gateway `tool-call` events may send `input` as parsed JSON instead of a
// serialized string. Normalize it so downstream tool dispatch always receives
// a JSON argument buffer.
test "consumeSseStream serializes tool-call input that arrives as an object" {
    const payload =
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"c1\",\"toolName\":\"ask_user_question\",\"input\":{\"questions\":[{\"question\":\"ok?\",\"options\":[{\"label\":\"yes\"},{\"label\":\"no\"}]}]}}\n" ++
        "\n" ++
        "data: [DONE]\n" ++
        "\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);

    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };

    const completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer {
        if (completion.content) |c| std.testing.allocator.free(c);
        for (completion.tool_calls) |tc| {
            std.testing.allocator.free(tc.id);
            std.testing.allocator.free(tc.name);
            std.testing.allocator.free(tc.arguments_json);
            if (tc.provisional_id) |id| std.testing.allocator.free(id);
            if (tc.provider_result) |pr| std.testing.allocator.free(pr);
        }
        std.testing.allocator.free(completion.tool_calls);
    }

    try std.testing.expectEqual(@as(usize, 1), completion.tool_calls.len);
    try std.testing.expect(completion.tool_calls[0].arguments_json.len > 0);
    // The normalized argument buffer remains parseable JSON.
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, completion.tool_calls[0].arguments_json, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .object);
    try std.testing.expect(parsed.value.object.get("questions") != null);
}

test "consumeSseStream serializes tool-call input that arrives as an array" {
    const payload =
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"c1\",\"toolName\":\"dynamic_tool\",\"input\":[1,{\"nested\":true}]}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"tool-calls\"}}\n\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };

    var completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqualStrings("[1,{\"nested\":true}]", completion.tool_calls[0].arguments_json);
    try std.testing.expectEqual(types.ToolArgumentIntegrity.valid, completion.tool_calls[0].argument_integrity);
}

test "consumeSseStream preserves valid serialized final input bytes exactly" {
    const expected = "  {\"first\":1,\"second\":2,\"number\":1e+02} \n";
    const payload =
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"c1\",\"toolName\":\"read_file\",\"input\":\"  {\\\"first\\\":1,\\\"second\\\":2,\\\"number\\\":1e+02} \\n\"}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"tool-calls\"}}\n\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };

    var completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqualStrings(expected, completion.tool_calls[0].arguments_json);
    try std.testing.expectEqual(types.ToolArgumentIntegrity.valid, completion.tool_calls[0].argument_integrity);
}

test "consumeSseStream preserves valid serialized scalar roots" {
    const cases = [_][]const u8{
        "null",
        "true",
        "42",
        "\"text\"",
    };

    for (cases) |input| {
        errdefer std.debug.print("failed case: {s}\n", .{input});
        var event: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer event.deinit();
        try event.writer.writeAll("{\"type\":\"tool-call\",\"toolCallId\":\"c1\",\"toolName\":\"dynamic_tool\",\"input\":");
        try text_utils.writeJsonCompact(input, &event.writer);
        try event.writer.writeAll("}");
        const payload = try std.testing.allocator.print(
            "data: {s}\n\ndata: {{\"type\":\"finish\",\"finishReason\":{{\"unified\":\"tool-calls\"}}}}\n\n",
            .{event.written()},
        );
        defer std.testing.allocator.free(payload);

        var reader = std.Io.Reader.fixed(payload);
        var cancel_flag = std.atomic.Value(bool).init(false);
        const Noop = struct {
            fn chunk(_: *anyopaque, _: []const u8) void {}
        };
        var completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
        defer deinitGatewayCompletion(std.testing.allocator, &completion);

        try std.testing.expectEqualStrings(input, completion.tool_calls[0].arguments_json);
        try std.testing.expectEqual(types.ToolArgumentIntegrity.valid, completion.tool_calls[0].argument_integrity);
    }
}

test "consumeSseStream replaces malformed trailing or duplicate-key serialized final input with safe JSON" {
    const Case = struct {
        name: []const u8,
        input: []const u8,
        failure: types.ToolArgumentDiagnostic.Failure,
    };
    const cases = [_]Case{
        .{ .name = "a closing bracket with no opening", .input = "{]FX_FINAL_MALFORMED_SENTINEL", .failure = .syntax_error },
        .{ .name = "trailing text", .input = "{} FX_FINAL_TRAILING_SENTINEL", .failure = .syntax_error },
        .{ .name = "a key given twice", .input = "{\"depth\":1,\"depth\":2}", .failure = .rejected_value },
        .{ .name = "input cut short", .input = "{\"request\":{\"task\":\"FX_FINAL_TRUNCATED_SENTINEL", .failure = .truncated },
    };

    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        var event: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer event.deinit();
        try event.writer.writeAll("{\"type\":\"tool-call\",\"toolCallId\":\"c1\",\"toolName\":\"ask_user_question\",\"input\":");
        try text_utils.writeJsonCompact(case.input, &event.writer);
        try event.writer.writeAll("}");

        const payload = try std.testing.allocator.print(
            "data: {s}\n\ndata: {{\"type\":\"finish\",\"finishReason\":{{\"unified\":\"tool-calls\"}}}}\n\n",
            .{event.written()},
        );
        defer std.testing.allocator.free(payload);

        var reader = std.Io.Reader.fixed(payload);
        var cancel_flag = std.atomic.Value(bool).init(false);
        const Noop = struct {
            fn chunk(_: *anyopaque, _: []const u8) void {}
        };

        var completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
        defer deinitGatewayCompletion(std.testing.allocator, &completion);

        const call = completion.tool_calls[0];
        try std.testing.expectEqualStrings("{}", call.arguments_json);
        try std.testing.expectEqual(types.ToolArgumentIntegrity.malformed_json, call.argument_integrity);
        const diagnostic = call.argument_diagnostic.?;
        try std.testing.expectEqual(case.failure, diagnostic.failure);
        try std.testing.expectEqual(case.input.len, diagnostic.input_bytes);
    }
}

test "consumeSseStream replaces duplicate-key exact-id ended fallback with safe JSON" {
    const payload =
        "data: {\"type\":\"tool-input-start\",\"id\":\"c1\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"c1\",\"delta\":\" \\n{\\\"number\\\":1e+02,\\\"duplicate\\\":1,\\\"duplicate\\\":2}\\t\"}\n\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"c1\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"c1\"}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"tool-calls\"}}\n\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };

    var completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqualStrings("{}", completion.tool_calls[0].arguments_json);
    try std.testing.expectEqual(types.ToolArgumentIntegrity.malformed_json, completion.tool_calls[0].argument_integrity);
}

test "consumeSseStream absent outer input uses exact-id ended fallback for compatible names" {
    const final_names = [_][]const u8{
        "",
        ",\"toolName\":\"read_file\"",
    };

    for (final_names) |final_name| {
        errdefer std.debug.print("failed case: {s}\n", .{final_name});
        const payload = try std.testing.allocator.print(
            "data: {{\"type\":\"tool-input-start\",\"id\":\"c1\",\"toolName\":\"read_file\"}}\n\n" ++
                "data: {{\"type\":\"tool-input-delta\",\"id\":\"c1\",\"delta\":\"{{\\\"path\\\":\\\"README.md\\\"}}\"}}\n\n" ++
                "data: {{\"type\":\"tool-input-end\",\"id\":\"c1\"}}\n\n" ++
                "data: {{\"type\":\"tool-call\",\"toolCallId\":\"c1\"{s}}}\n\n" ++
                "data: {{\"type\":\"finish\",\"finishReason\":{{\"unified\":\"tool-calls\"}}}}\n\n",
            .{final_name},
        );
        defer std.testing.allocator.free(payload);

        var reader = std.Io.Reader.fixed(payload);
        var cancel_flag = std.atomic.Value(bool).init(false);
        const Noop = struct {
            fn chunk(_: *anyopaque, _: []const u8) void {}
        };
        var completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
        defer deinitGatewayCompletion(std.testing.allocator, &completion);

        try std.testing.expectEqualStrings("{\"path\":\"README.md\"}", completion.tool_calls[0].arguments_json);
        try std.testing.expectEqual(types.ToolArgumentIntegrity.valid, completion.tool_calls[0].argument_integrity);
        try std.testing.expectEqual(
            types.AuthoritativeToolAdmission.admitted,
            types.authoritativeToolAdmission(completion),
        );
    }
}

test "consumeSseStream present unsupported final input does not use streamed fallback" {
    const final_inputs = [_][]const u8{
        "null",
        "false",
        "7",
    };

    for (final_inputs) |final_input| {
        errdefer std.debug.print("failed case: {s}\n", .{final_input});
        const payload = try std.testing.allocator.print(
            "data: {{\"type\":\"tool-input-start\",\"id\":\"c1\",\"toolName\":\"read_file\"}}\n\n" ++
                "data: {{\"type\":\"tool-input-delta\",\"id\":\"c1\",\"delta\":\"{{\\\"path\\\":\\\"SHOULD_NOT_SURVIVE\\\"}}\"}}\n\n" ++
                "data: {{\"type\":\"tool-input-end\",\"id\":\"c1\"}}\n\n" ++
                "data: {{\"type\":\"tool-call\",\"toolCallId\":\"c1\",\"input\":{s}}}\n\n" ++
                "data: {{\"type\":\"finish\",\"finishReason\":{{\"unified\":\"tool-calls\"}}}}\n\n",
            .{final_input},
        );
        defer std.testing.allocator.free(payload);

        var reader = std.Io.Reader.fixed(payload);
        var cancel_flag = std.atomic.Value(bool).init(false);
        const Noop = struct {
            fn chunk(_: *anyopaque, _: []const u8) void {}
        };
        var completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
        defer deinitGatewayCompletion(std.testing.allocator, &completion);

        try std.testing.expectEqualStrings("{}", completion.tool_calls[0].arguments_json);
        try std.testing.expectEqual(types.ToolArgumentIntegrity.malformed_json, completion.tool_calls[0].argument_integrity);
    }
}

test "consumeSseStream rejects absent outer input without exact ended fallback" {
    const Case = struct {
        name: []const u8,
        streamed_events: []const u8,
        call_id: []const u8,
        expected: types.ProviderResultIdentityFailure,
    };
    const cases = [_]Case{
        .{
            .name = "no events",
            .streamed_events = "",
            .call_id = "c1",
            .expected = .invalid_tool_input,
        },
        .{
            .name = "a streamed input cut short",
            .streamed_events = "data: {\"type\":\"tool-input-start\",\"id\":\"c1\",\"toolName\":\"read_file\"}\n\n" ++
                "data: {\"type\":\"tool-input-delta\",\"id\":\"c1\",\"delta\":\"{\\\"path\\\":\\\"partial\"}\n\n",
            .call_id = "c1",
            .expected = .incomplete_streamed_input,
        },
        .{
            .name = "a streamed input for another call",
            .streamed_events = "data: {\"type\":\"tool-input-start\",\"id\":\"other\",\"toolName\":\"read_file\"}\n\n" ++
                "data: {\"type\":\"tool-input-delta\",\"id\":\"other\",\"delta\":\"{\\\"path\\\":\\\"README.md\\\"}\"}\n\n" ++
                "data: {\"type\":\"tool-input-end\",\"id\":\"other\"}\n\n",
            .call_id = "c1",
            .expected = .invalid_tool_input,
        },
    };

    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        const payload = try std.testing.allocator.print(
            "{s}data: {{\"type\":\"tool-call\",\"toolCallId\":\"{s}\"}}\n\n" ++
                "data: {{\"type\":\"finish\",\"finishReason\":{{\"unified\":\"tool-calls\"}}}}\n\n",
            .{ case.streamed_events, case.call_id },
        );
        defer std.testing.allocator.free(payload);

        var reader = std.Io.Reader.fixed(payload);
        var cancel_flag = std.atomic.Value(bool).init(false);
        const Noop = struct {
            fn chunk(_: *anyopaque, _: []const u8) void {}
        };
        var completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
        defer deinitGatewayCompletion(std.testing.allocator, &completion);

        try std.testing.expectEqual(
            types.AuthoritativeToolAdmission{ .reject_malformed_provider_result = case.expected },
            types.authoritativeToolAdmission(completion),
        );
    }
}

test "consumeSseStream replaces malformed exact-id ended fallback with safe JSON" {
    const payload =
        "data: {\"type\":\"tool-input-start\",\"id\":\"c1\",\"toolName\":\"ask_user_question\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"c1\",\"delta\":\"{]FX_FALLBACK_MALFORMED_SENTINEL\"}\n\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"c1\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"c1\"}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"tool-calls\"}}\n\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };

    var completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqualStrings("{}", completion.tool_calls[0].arguments_json);
    try std.testing.expectEqual(types.ToolArgumentIntegrity.malformed_json, completion.tool_calls[0].argument_integrity);
    const diagnostic = completion.tool_calls[0].argument_diagnostic.?;
    try std.testing.expectEqual(types.ToolArgumentDiagnostic.Failure.syntax_error, diagnostic.failure);
    try std.testing.expectEqual(@as(?usize, 1), diagnostic.error_offset);
}

test "consumeSseStream does not publish labels from malformed streamed arguments" {
    const sentinel = "FX_MALFORMED_LABEL_SENTINEL";
    const payload =
        "data: {\"type\":\"tool-input-start\",\"id\":\"c1\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"c1\",\"delta\":\"{\\\"path\\\":\\\"FX_MALFORMED_LABEL_SENTINEL\\\",\"}\n\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"c1\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"c1\"}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"tool-calls\"}}\n\n";

    const Capture = struct {
        labels: usize = 0,
        leaked_sentinel: bool = false,

        fn onContent(_: *anyopaque, _: []const u8) void {}

        fn onToolStart(ctx: *anyopaque, _: []const u8, _: []const u8, label: ?[]const u8, _: ?[]const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const value = label orelse return;
            self.labels += 1;
            if (std.mem.find(u8, value, sentinel) != null) self.leaked_sentinel = true;
        }
    };

    var capture = Capture{};
    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    var completion = try consumeGatewaySseStream(
        std.testing.allocator,
        &reader,
        &capture,
        Capture.onContent,
        Capture.onToolStart,
        null,
        null,
        null,
        null,
        null,
        &cancel_flag,
        null,
        .{},
        null,
        null,
        .{},
    );
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqual(@as(usize, 0), capture.labels);
    try std.testing.expect(!capture.leaked_sentinel);
    try std.testing.expectEqualStrings("{}", completion.tool_calls[0].arguments_json);
    try std.testing.expectEqual(types.ToolArgumentIntegrity.malformed_json, completion.tool_calls[0].argument_integrity);
}

test "consumeSseStream traces malformed argument metadata without source bytes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "argument-integrity.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "sse");

    const sentinel = "{]FX_ARGUMENT_PRIVACY_SENTINEL";
    var event: std.Io.Writer.Allocating = .init(alloc);
    defer event.deinit();
    try event.writer.writeAll("{\"type\":\"tool-call\",\"toolCallId\":\"c1\",\"toolName\":\"ask_user_question\",\"input\":");
    try text_utils.writeJsonCompact(sentinel, &event.writer);
    try event.writer.writeAll("}");
    const payload = try alloc.print(
        "data: {s}\n\ndata: {{\"type\":\"finish\",\"finishReason\":{{\"unified\":\"tool-calls\"}}}}\n\n",
        .{event.written()},
    );
    defer alloc.free(payload);

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };
    var completion = try consumeGatewaySseStream(alloc, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(alloc, &completion);
    debug_trace.shutdown();

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "event=tool_argument_integrity") != null);
    try std.testing.expect(std.mem.find(u8, trace, "source=final_string") != null);
    try std.testing.expect(std.mem.find(u8, trace, "failure=malformed_json") != null);
    try std.testing.expect(std.mem.find(u8, trace, sentinel) == null);
}

test "consumeSseStream malformed final identity borrows no streamed state" {
    const payload =
        "data: {\"type\":\"tool-input-start\",\"id\":\"provisional_1\",\"toolName\":\"read_file\"}\n" ++
        "\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"provisional_1\",\"delta\":\"{\\\"path\\\":\\\"STREAMED_SENTINEL\\\"}\"}\n" ++
        "\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"provisional_1\"}\n" ++
        "\n" ++
        "data: {\"type\":\"tool-call\"}\n" ++
        "\n" ++
        "data: [DONE]\n" ++
        "\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);

    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };

    var completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqual(@as(usize, 1), completion.tool_calls.len);
    // A call with no id gets an fx id, and borrows nothing from the input
    // streamed before it.
    try std.testing.expectEqual(.valid, completion.tool_calls[0].final_identity);
    try std.testing.expectEqualStrings("fx_call_1", completion.tool_calls[0].id);
    try std.testing.expectEqualStrings("", completion.tool_calls[0].name);
    try std.testing.expectEqualStrings("", completion.tool_calls[0].arguments_json);
    try std.testing.expect(completion.tool_calls[0].provisional_id == null);
}

test "consumeSseStream preserves final identity states without recency aliases" {
    const Case = struct {
        name: []const u8,
        final_field: []const u8,
        expected: types.FinalToolIdentity,
        expected_id: []const u8,
    };
    const cases = [_]Case{
        // A missing or empty id gets an fx id; one of the wrong type stays refused.
        .{ .name = "no id", .final_field = "", .expected = .valid, .expected_id = "fx_call_1" },
        .{ .name = "an empty id", .final_field = ",\"toolCallId\":\"\"", .expected = .valid, .expected_id = "fx_call_1" },
        .{ .name = "an id of the wrong type", .final_field = ",\"toolCallId\":7", .expected = .wrong_type, .expected_id = "" },
        .{ .name = "its own id", .final_field = ",\"toolCallId\":\"final_1\"", .expected = .valid, .expected_id = "final_1" },
    };

    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        const payload = try std.testing.allocator.print(
            "data: {{\"type\":\"tool-input-start\",\"id\":\"provisional_1\",\"toolName\":\"read_file\"}}\n\n" ++
                "data: {{\"type\":\"tool-call\",\"toolName\":\"read_file\",\"input\":{{\"path\":\"README.md\"}}{s}}}\n\n" ++
                "data: [DONE]\n\n",
            .{case.final_field},
        );
        defer std.testing.allocator.free(payload);

        var reader = std.Io.Reader.fixed(payload);
        var cancel_flag = std.atomic.Value(bool).init(false);
        const Noop = struct {
            fn chunk(_: *anyopaque, _: []const u8) void {}
        };
        var completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
        defer deinitGatewayCompletion(std.testing.allocator, &completion);

        try std.testing.expectEqual(case.expected, completion.tool_calls[0].final_identity);
        try std.testing.expectEqualStrings(case.expected_id, completion.tool_calls[0].id);
        try std.testing.expect(completion.tool_calls[0].provisional_id == null);
    }
}

test "consumeSseStream reconciles a changed final id with equivalent streamed input" {
    const payload =
        "data: {\"type\":\"reasoning-start\",\"id\":\"r\"}\n\n" ++
        "data: {\"type\":\"reasoning-end\",\"id\":\"r\"}\n\n" ++
        "data: {\"type\":\"tool-input-start\",\"id\":\"provisional_read\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"provisional_read\",\"delta\":\"{\\\"path\\\":\\\"README.md\\\"}\"}\n\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"provisional_read\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"final_read\",\"toolName\":\"read_file\",\"input\":{\"path\":\"README.md\"}}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"tool-calls\"}}\n\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };
    var completion = try consumeGatewaySseStream(
        std.testing.allocator,
        &reader,
        undefined,
        Noop.chunk,
        null,
        null,
        null,
        null,
        null,
        null,
        &cancel_flag,
        null,
        .{},
        null,
        null,
        .{},
    );
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqual(@as(usize, 1), completion.tool_calls.len);
    try std.testing.expectEqualStrings("final_read", completion.tool_calls[0].id);
    try std.testing.expectEqualStrings(
        "provisional_read",
        completion.tool_calls[0].provisional_id orelse return error.TestUnexpectedResult,
    );
    try std.testing.expectEqualStrings("read_file", completion.tool_calls[0].name);
    try std.testing.expectEqualStrings("{\"path\":\"README.md\"}", completion.tool_calls[0].arguments_json);
    try std.testing.expect(completion.provider_result_identity_failure == null);
    try std.testing.expect(std.mem.find(u8, completion.provider_state_json.?, "\"toolCallId\":\"final_read\"") != null);
    try std.testing.expect(std.mem.find(u8, completion.provider_state_json.?, "provisional_read") == null);
}

test "consumeSseStream reconciles interleaved changed ids by structural input" {
    const payload =
        "data: {\"type\":\"tool-input-start\",\"id\":\"provisional_a\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"provisional_a\",\"delta\":\"{\\\"path\\\":\\\"a.txt\\\",\\\"line_end\\\":2}\"}\n\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"provisional_a\"}\n\n" ++
        "data: {\"type\":\"tool-input-start\",\"id\":\"provisional_b\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"provisional_b\",\"delta\":\"{\\\"path\\\":\\\"b.txt\\\",\\\"line_end\\\":4}\"}\n\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"provisional_b\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"final_b\",\"toolName\":\"read_file\",\"input\":{\"line_end\":4,\"path\":\"b.txt\"}}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"final_a\",\"toolName\":\"read_file\",\"input\":{\"line_end\":2,\"path\":\"a.txt\"}}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"tool-calls\"}}\n\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };
    var completion = try consumeGatewaySseStream(
        std.testing.allocator,
        &reader,
        undefined,
        Noop.chunk,
        null,
        null,
        null,
        null,
        null,
        null,
        &cancel_flag,
        null,
        .{},
        null,
        null,
        .{},
    );
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqual(@as(usize, 2), completion.tool_calls.len);
    try std.testing.expectEqualStrings("final_b", completion.tool_calls[0].id);
    try std.testing.expectEqualStrings(
        "provisional_b",
        completion.tool_calls[0].provisional_id orelse return error.TestUnexpectedResult,
    );
    try std.testing.expectEqualStrings("final_a", completion.tool_calls[1].id);
    try std.testing.expectEqualStrings(
        "provisional_a",
        completion.tool_calls[1].provisional_id orelse return error.TestUnexpectedResult,
    );
    try std.testing.expect(completion.provider_result_identity_failure == null);
}

test "consumeSseStream does not alias changed ids with different input" {
    const payload =
        "data: {\"type\":\"tool-input-start\",\"id\":\"provisional_read\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"provisional_read\",\"delta\":\"{\\\"path\\\":\\\"a.txt\\\"}\"}\n\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"provisional_read\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"final_read\",\"toolName\":\"read_file\",\"input\":{\"path\":\"b.txt\"}}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"tool-calls\"}}\n\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };
    var completion = try consumeGatewaySseStream(
        std.testing.allocator,
        &reader,
        undefined,
        Noop.chunk,
        null,
        null,
        null,
        null,
        null,
        null,
        &cancel_flag,
        null,
        .{},
        null,
        null,
        .{},
    );
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqual(@as(usize, 1), completion.tool_calls.len);
    try std.testing.expectEqualStrings("final_read", completion.tool_calls[0].id);
    try std.testing.expect(completion.tool_calls[0].provisional_id == null);
    try std.testing.expectEqualStrings("{\"path\":\"b.txt\"}", completion.tool_calls[0].arguments_json);
    try std.testing.expect(completion.provider_result_identity_failure == null);
}

test "consumeSseStream isolates interleaved streamed inputs by exact event id" {
    const payload =
        "data: {\"type\":\"tool-input-start\",\"id\":\"A\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"A\",\"delta\":\"{\\\"path\\\":\"}\n\n" ++
        "data: {\"type\":\"tool-input-start\",\"id\":\"B\",\"toolName\":\"grep_files\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"B\",\"delta\":\"{\\\"pattern\\\":\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"A\",\"delta\":\"\\\"alpha-A.txt\\\"}\"}\n\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"A\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"A\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"B\",\"delta\":\"\\\"needle-B\\\"}\"}\n\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"B\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"B\"}\n\n" ++
        "data: [DONE]\n\n";

    const Capture = struct {
        starts: usize = 0,
        labels: usize = 0,

        fn onContent(_: *anyopaque, _: []const u8) void {}

        fn onToolStart(ctx: *anyopaque, _: []const u8, _: []const u8, label: ?[]const u8, _: ?[]const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (label == null) {
                self.starts += 1;
            } else {
                self.labels += 1;
            }
        }
    };

    var capture = Capture{};
    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    var completion = try consumeGatewaySseStream(
        std.testing.allocator,
        &reader,
        &capture,
        Capture.onContent,
        Capture.onToolStart,
        null,
        null,
        null,
        null,
        null,
        &cancel_flag,
        null,
        .{},
        null,
        null,
        .{},
    );
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqual(@as(usize, 2), capture.starts);
    try std.testing.expectEqual(@as(usize, 2), capture.labels);
    try std.testing.expectEqual(@as(usize, 2), completion.tool_calls.len);
    try std.testing.expectEqualStrings("A", completion.tool_calls[0].id);
    try std.testing.expectEqualStrings("read_file", completion.tool_calls[0].name);
    try std.testing.expectEqualStrings("{\"path\":\"alpha-A.txt\"}", completion.tool_calls[0].arguments_json);
    try std.testing.expect(completion.tool_calls[0].provisional_id == null);
    try std.testing.expectEqualStrings("B", completion.tool_calls[1].id);
    try std.testing.expectEqualStrings("grep_files", completion.tool_calls[1].name);
    try std.testing.expectEqualStrings("{\"pattern\":\"needle-B\"}", completion.tool_calls[1].arguments_json);
    try std.testing.expect(completion.tool_calls[1].provisional_id == null);
    try std.testing.expect(completion.provider_result_identity_failure == null);
}

test "consumeSseStream observes complete skill arguments before finish even without a label hint" {
    const Capture = struct {
        expected_json: []const u8,
        expected_hint: ?[]const u8,
        starts: usize = 0,
        updates: usize = 0,
        matched: bool = true,

        fn content(_: *anyopaque, _: []const u8) void {}
        fn toolStart(raw: *anyopaque, id: []const u8, name: []const u8, hint: ?[]const u8, arguments_json: ?[]const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.matched = self.matched and std.mem.eql(u8, id, "skill_1") and std.mem.eql(u8, name, "skill");
            if (arguments_json) |json| {
                self.updates += 1;
                self.matched = self.matched and std.mem.eql(u8, self.expected_json, json);
                self.matched = self.matched and if (self.expected_hint) |expected|
                    if (hint) |actual| std.mem.eql(u8, expected, actual) else false
                else
                    hint == null;
            } else {
                self.starts += 1;
                self.matched = self.matched and hint == null;
            }
        }
    };
    const cases = [_]struct { json: []const u8, hint: ?[]const u8 }{
        .{ .json = "{\"location\":\"skill:opaque/location\",\"resource\":\"references/types.md\"}", .hint = "skill:opaque/location" },
        .{ .json = "{\"resource\":\"references/types.md\",\"location\":\"skill:opaque/location\"}", .hint = "references/types.md" },
        .{ .json = "{\"offset\":0,\"location\":\"skill:opaque/location\",\"resource\":\"references/types.md\"}", .hint = null },
    };
    const alloc = std.testing.allocator;
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.json});
        const payload = try alloc.print(
            "data: {{\"type\":\"tool-input-start\",\"id\":\"skill_1\",\"toolName\":\"skill\"}}\n\n" ++
                "data: {{\"type\":\"tool-input-end\",\"id\":\"skill_1\"}}\n\n" ++
                "data: {{\"type\":\"tool-call\",\"toolCallId\":\"skill_1\",\"toolName\":\"skill\",\"input\":{s}}}\n\n",
            .{case.json},
        );
        defer alloc.free(payload);
        var reader = std.Io.Reader.fixed(payload);
        var cancelled = std.atomic.Value(bool).init(false);
        var capture = Capture{ .expected_json = case.json, .expected_hint = case.hint };
        var completion = try consumeGatewaySseStream(alloc, &reader, &capture, Capture.content, Capture.toolStart, null, null, null, null, null, &cancelled, null, .{}, null, null, .{});
        defer deinitGatewayCompletion(alloc, &completion);
        try std.testing.expect(capture.matched);
        try std.testing.expectEqual(@as(usize, 1), capture.starts);
        try std.testing.expectEqual(@as(usize, 1), capture.updates);
        try std.testing.expect(completion.finish_reason == null);
        try std.testing.expectEqualStrings(case.json, completion.tool_calls[0].arguments_json);
    }
}

test "consumeSseStream ignores conflicting and late stream events without mutation" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "stream-state-anomalies.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "sse");

    const payload =
        "data: {\"type\":\"tool-input-start\",\"id\":\"X\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"tool-input-start\",\"id\":\"X\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"tool-input-start\",\"id\":\"X\",\"toolName\":\"grep_files\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"X\",\"delta\":\"{\\\"path\\\":\\\"stable.txt\\\"}\"}\n\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"X\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"X\",\"delta\":\"LATE_PREFIX_SENTINEL\"}\n\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"X\"}\n\n" ++
        "data: {\"type\":\"tool-input-start\",\"id\":\"X\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"missing\",\"delta\":\"UNMATCHED_SENTINEL\"}\n\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"missing\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"X\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"X\",\"delta\":\"FINALIZED_SENTINEL\"}\n\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"X\"}\n\n" ++
        "data: {\"type\":\"tool-input-start\",\"id\":\"X\",\"toolName\":\"read_file\"}\n\n" ++
        "data: [DONE]\n\n";

    const Capture = struct {
        starts: usize = 0,
        labels: usize = 0,

        fn onContent(_: *anyopaque, _: []const u8) void {}

        fn onToolStart(ctx: *anyopaque, _: []const u8, _: []const u8, label: ?[]const u8, _: ?[]const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (label == null) {
                self.starts += 1;
            } else {
                self.labels += 1;
            }
        }
    };

    var capture = Capture{};
    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    var completion = try consumeGatewaySseStream(
        alloc,
        &reader,
        &capture,
        Capture.onContent,
        Capture.onToolStart,
        null,
        null,
        null,
        null,
        null,
        &cancel_flag,
        null,
        .{},
        null,
        null,
        .{},
    );
    defer deinitGatewayCompletion(alloc, &completion);
    debug_trace.shutdown();

    // The start after call X ended opens the input of a new call, which gets
    // an fx id; it never reaches X.
    try std.testing.expectEqual(@as(usize, 2), capture.starts);
    try std.testing.expectEqual(@as(usize, 1), capture.labels);
    try std.testing.expectEqual(@as(usize, 1), completion.tool_calls.len);
    try std.testing.expectEqualStrings("{\"path\":\"stable.txt\"}", completion.tool_calls[0].arguments_json);

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    inline for (.{
        "reason=conflicting_start",
        "reason=late_start",
        "reason=unmatched_or_late_delta",
        "reason=unmatched_or_duplicate_end",
    }) |reason| {
        errdefer std.debug.print("failed case: {s}\n", .{reason});
        try std.testing.expect(std.mem.find(u8, trace, reason) != null);
    }
    try std.testing.expect(std.mem.find(u8, trace, "LATE_PREFIX_SENTINEL") == null);
    try std.testing.expect(std.mem.find(u8, trace, "UNMATCHED_SENTINEL") == null);
    try std.testing.expect(std.mem.find(u8, trace, "FINALIZED_SENTINEL") == null);
}

test "consumeSseStream accepts authoritative final input before end" {
    const payload =
        "data: {\"type\":\"tool-input-start\",\"id\":\"A\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"A\",\"delta\":\"PARTIAL_SENTINEL\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"A\",\"input\":{\"path\":\"authoritative.txt\"}}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"A\",\"delta\":\"LATE_SENTINEL\"}\n\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"A\"}\n\n" ++
        "data: [DONE]\n\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };
    var completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqual(@as(usize, 1), completion.tool_calls.len);
    try std.testing.expectEqualStrings("read_file", completion.tool_calls[0].name);
    try std.testing.expectEqualStrings("{\"path\":\"authoritative.txt\"}", completion.tool_calls[0].arguments_json);
    try std.testing.expect(completion.provider_result_identity_failure == null);
}

test "consumeSseStream rejects a final tool name that conflicts with streamed identity" {
    const final_inputs = [_][]const u8{
        "",
        ",\"input\":{\"path\":\"authoritative.txt\"}",
    };

    for (final_inputs) |final_input| {
        errdefer std.debug.print("failed case: {s}\n", .{final_input});
        const payload = try std.testing.allocator.print(
            "data: {{\"type\":\"tool-input-start\",\"id\":\"A\",\"toolName\":\"read_file\"}}\n\n" ++
                "data: {{\"type\":\"tool-input-delta\",\"id\":\"A\",\"delta\":\"{{\\\"path\\\":\\\"victim.txt\\\"}}\"}}\n\n" ++
                "data: {{\"type\":\"tool-input-end\",\"id\":\"A\"}}\n\n" ++
                "data: {{\"type\":\"tool-call\",\"toolCallId\":\"A\",\"toolName\":\"edit_file\"{s}}}\n\n" ++
                "data: [DONE]\n\n",
            .{final_input},
        );
        defer std.testing.allocator.free(payload);

        var reader = std.Io.Reader.fixed(payload);
        var cancel_flag = std.atomic.Value(bool).init(false);
        const Noop = struct {
            fn chunk(_: *anyopaque, _: []const u8) void {}
        };
        var completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
        defer deinitGatewayCompletion(std.testing.allocator, &completion);

        switch (types.authoritativeToolAdmission(completion)) {
            .admitted => return error.TestUnexpectedResult,
            else => {},
        }
        try std.testing.expect(std.mem.find(u8, completion.tool_calls[0].arguments_json, "victim.txt") == null);
    }
}

test "consumeSseStream rejects fallback from an open stream" {
    const payload =
        "data: {\"type\":\"tool-input-start\",\"id\":\"A\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"A\",\"delta\":\"{\\\"path\\\":\\\"partial\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"A\"}\n\n" ++
        "data: [DONE]\n\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };
    var completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqualStrings("", completion.tool_calls[0].arguments_json);
    try std.testing.expectEqual(
        types.AuthoritativeToolAdmission{ .reject_malformed_provider_result = .incomplete_streamed_input },
        types.authoritativeToolAdmission(completion),
    );
}

test "consumeSseStream keeps unmatched valid finals independent and alias-free" {
    const payload =
        "data: {\"type\":\"tool-input-start\",\"id\":\"streamed\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"final\",\"toolName\":\"grep_files\",\"input\":{\"pattern\":\"needle\"}}\n\n" ++
        "data: [DONE]\n\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };
    var completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqualStrings("final", completion.tool_calls[0].id);
    try std.testing.expectEqualStrings("grep_files", completion.tool_calls[0].name);
    try std.testing.expectEqualStrings("{\"pattern\":\"needle\"}", completion.tool_calls[0].arguments_json);
    try std.testing.expect(completion.tool_calls[0].provisional_id == null);
    try std.testing.expect(completion.provider_result_identity_failure == null);
}

test "consumeSseStream gives a call id repeated in one reply an fx id" {
    const payload =
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"duplicate\",\"toolName\":\"read_file\",\"input\":{\"path\":\"a\"}}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"duplicate\",\"toolName\":\"read_file\",\"input\":{\"path\":\"b\"}}\n\n" ++
        "data: [DONE]\n\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };
    var completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqual(@as(usize, 2), completion.tool_calls.len);
    try std.testing.expectEqualStrings("duplicate", completion.tool_calls[0].id);
    try std.testing.expectEqualStrings("fx_call_1", completion.tool_calls[1].id);
    try std.testing.expectEqualStrings("{\"path\":\"b\"}", completion.tool_calls[1].arguments_json);
    try std.testing.expect(completion.provider_result_identity_failure == null);
    try std.testing.expectEqual(
        types.AuthoritativeToolAdmission.admitted,
        types.authoritativeToolAdmission(completion),
    );
}

test "consumeSseStream duplicate final ids do not reuse finalized stream fallback" {
    const payload =
        "data: {\"type\":\"tool-input-start\",\"id\":\"duplicate\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"duplicate\",\"delta\":\"{\\\"path\\\":\\\"a\\\"}\"}\n\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"duplicate\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"duplicate\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"duplicate\"}\n\n" ++
        "data: [DONE]\n\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };
    var completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqual(@as(usize, 2), completion.tool_calls.len);
    try std.testing.expectEqualStrings("{\"path\":\"a\"}", completion.tool_calls[0].arguments_json);
    try std.testing.expectEqualStrings("fx_call_1", completion.tool_calls[1].id);
    try std.testing.expectEqualStrings("", completion.tool_calls[1].arguments_json);
    // The second call has no input of its own, so the reply stays refused.
    try std.testing.expectEqual(types.ProviderResultIdentityFailure.invalid_tool_input, completion.provider_result_identity_failure.?);
    try std.testing.expect(types.authoritativeToolAdmission(completion) != .admitted);
}

const test_tool_calls_finish = "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"tool-calls\",\"raw\":\"tool-calls\"}}\n\n";

fn consumeTestReply(alloc: std.mem.Allocator, payload: []const u8, conversation: tool_call_ids.Conversation) !types.ModelCompletion {
    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };
    return consumeSseStreamBounded(alloc, &reader, undefined, Noop.chunk, null, null, null, null, null, null, null, null, null, &cancel_flag, null, null, null, max_sse_aggregate_bytes, null, conversation, null, null, .{});
}

fn testCallIds(alloc: std.mem.Allocator, completion: types.ModelCompletion) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (completion.tool_calls) |call| try out.print(alloc, "{s};", .{call.id});
    return out.toOwnedSlice(alloc);
}

test "consumeSseStream keeps each repeated-id call's replay part on its own id" {
    const alloc = std.testing.allocator;
    const call = "data: {{\"type\":\"tool-call\",\"toolCallId\":\"same\",\"toolName\":\"edit_file\",\"input\":{{\"path\":\"{s}\"}},\"providerMetadata\":{{\"vertex\":{{\"thoughtSignature\":\"sig-{s}\"}}}}}}\n\n";
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(alloc);
    for ([_][]const u8{ "a", "b", "c" }) |name| try payload.print(alloc, call, .{ name, name });
    try payload.appendSlice(alloc, test_tool_calls_finish);
    var reader = std.Io.Reader.fixed(payload.items);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };
    var completion = try consumeGatewaySseStream(alloc, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(alloc, &completion);

    const ids = try testCallIds(alloc, completion);
    defer alloc.free(ids);
    try std.testing.expectEqualStrings("same;fx_call_1;fx_call_2;", ids);
    try std.testing.expectEqual(types.AuthoritativeToolAdmission.admitted, types.authoritativeToolAdmission(completion));
    try std.testing.expectEqualStrings(
        "[{\"type\":\"tool-call\",\"toolCallId\":\"same\",\"providerOptions\":{\"vertex\":{\"thoughtSignature\":\"sig-a\"}}}," ++
            "{\"type\":\"tool-call\",\"toolCallId\":\"fx_call_1\",\"providerOptions\":{\"vertex\":{\"thoughtSignature\":\"sig-b\"}}}," ++
            "{\"type\":\"tool-call\",\"toolCallId\":\"fx_call_2\",\"providerOptions\":{\"vertex\":{\"thoughtSignature\":\"sig-c\"}}}]",
        completion.provider_state_json.?,
    );
}

test "consumeSseStream keeps a cut reply's finished calls' provider state and drops the cut call" {
    const alloc = std.testing.allocator;
    const payload =
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"done\",\"toolName\":\"edit_file\",\"input\":{\"path\":\"a\"},\"providerMetadata\":{\"vertex\":{\"thoughtSignature\":\"sig-done\"}}}\n\n" ++
        "data: {\"type\":\"tool-input-start\",\"id\":\"cut\",\"toolName\":\"edit_file\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"cut\",\"delta\":\"{\\\"path\\\":\\\"b\"}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"length\",\"raw\":\"MAX_TOKENS\"}}\n\n";
    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };
    var completion = try consumeGatewaySseStream(alloc, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(alloc, &completion);

    try std.testing.expectEqual(types.ProviderFinishReason.length, completion.finish_reason.?);
    try std.testing.expectEqual(@as(usize, 1), completion.tool_calls.len);
    try std.testing.expectEqualStrings("done", completion.tool_calls[0].id);
    try std.testing.expectEqualStrings(
        "[{\"type\":\"tool-call\",\"toolCallId\":\"done\",\"providerOptions\":{\"vertex\":{\"thoughtSignature\":\"sig-done\"}}}]",
        completion.provider_state_json.?,
    );
}

test "consumeSseStream gives a cut reply no provider state when the cut left a part open" {
    const alloc = std.testing.allocator;
    const payload =
        "data: {\"type\":\"reasoning-start\",\"id\":\"r1\",\"providerMetadata\":{\"vertex\":{\"thoughtSignature\":\"sig-open\"}}}\n\n" ++
        "data: {\"type\":\"reasoning-delta\",\"id\":\"r1\",\"delta\":\"thinking\"}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"length\",\"raw\":\"MAX_TOKENS\"}}\n\n";
    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };
    var completion = try consumeGatewaySseStream(alloc, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(alloc, &completion);

    try std.testing.expectEqual(types.ProviderFinishReason.length, completion.finish_reason.?);
    try std.testing.expect(completion.provider_state_json == null);
}

test "consumeSseStream gives calls with missing, empty, blank, or oversized ids fx ids" {
    const alloc = std.testing.allocator;
    const long_id = text_utils.repeat("i", types.ConversationIdentity.max_bytes + 1);
    const payload =
        "data: {\"type\":\"tool-call\",\"toolName\":\"read_file\",\"input\":{\"path\":\"missing\"}}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"\",\"toolName\":\"read_file\",\"input\":{\"path\":\"empty\"}}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\" \\t\",\"toolName\":\"read_file\",\"input\":{\"path\":\"blank\"}}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"" ++ long_id ++ "\",\"toolName\":\"read_file\",\"input\":{\"path\":\"long\"}}\n\n" ++
        "data: {\"type\":\"tool-input-start\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"delta\":\"{\\\"path\\\":\\\"streamed\\\"}\"}\n\n" ++
        "data: {\"type\":\"tool-input-end\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolName\":\"read_file\"}\n\n" ++
        test_tool_calls_finish;
    const Capture = struct {
        started: std.ArrayList(u8) = .empty,

        fn onContent(_: *anyopaque, _: []const u8) void {}

        fn onToolStart(ctx: *anyopaque, id: []const u8, _: []const u8, label: ?[]const u8, _: ?[]const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (label == null) self.started.print(std.testing.allocator, "{s};", .{id}) catch @panic("test capture");
        }
    };
    var capture: Capture = .{};
    defer capture.started.deinit(alloc);
    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    var completion = try consumeGatewaySseStream(alloc, &reader, &capture, Capture.onContent, Capture.onToolStart, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(alloc, &completion);

    const ids = try testCallIds(alloc, completion);
    defer alloc.free(ids);
    try std.testing.expectEqualStrings("fx_call_1;fx_call_2;fx_call_3;fx_call_4;fx_call_5;", ids);
    try std.testing.expectEqualStrings("{\"path\":\"streamed\"}", completion.tool_calls[4].arguments_json);
    try std.testing.expectEqualStrings("fx_call_1;fx_call_2;fx_call_3;fx_call_4;fx_call_5;", capture.started.items);
    try std.testing.expectEqual(types.AuthoritativeToolAdmission.admitted, types.authoritativeToolAdmission(completion));
}

const TestToolStartCapture = struct {
    const Event = struct {
        id: []u8,
        name: []u8,
        label: ?[]u8,
        arguments_json: ?[]u8,

        fn deinit(self: *@This(), a: std.mem.Allocator) void {
            a.free(self.id);
            a.free(self.name);
            if (self.label) |value| a.free(value);
            if (self.arguments_json) |value| a.free(value);
        }
    };

    alloc: std.mem.Allocator,
    events: std.ArrayList(Event) = .empty,

    fn deinit(self: *@This()) void {
        for (self.events.items) |*ev| ev.deinit(self.alloc);
        self.events.deinit(self.alloc);
    }

    fn onContent(_: *anyopaque, _: []const u8) void {}

    fn onToolStart(ctx: *anyopaque, id: []const u8, name: []const u8, label: ?[]const u8, arguments_json: ?[]const u8) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.events.append(self.alloc, .{
            .id = self.alloc.dupe(u8, id) catch @panic("test oom"),
            .name = self.alloc.dupe(u8, name) catch @panic("test oom"),
            .label = if (label) |value| (self.alloc.dupe(u8, value) catch @panic("test oom")) else null,
            .arguments_json = if (arguments_json) |value| (self.alloc.dupe(u8, value) catch @panic("test oom")) else null,
        }) catch @panic("test oom");
    }
};

test "consumeSseStream reports each standalone tool-call once in order before finish" {
    const alloc = std.testing.allocator;

    // Three standalone tool-call events with no tool-input-start and no finish event,
    // plus unidentifiable (missing name / wrong-type id), duplicate provider-executed id,
    // and malformed input cases.
    const payload =
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"c1\",\"toolName\":\"write_file\",\"input\":{\"path\":\"a.txt\",\"content\":\"hi\"}}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"c2\",\"toolName\":\"read_file\",\"input\":{\"path\":\"b.txt\"}}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"c3\",\"toolName\":\"grep_files\",\"input\":{\"pattern\":\"needle\"}}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"no_name\",\"input\":{\"path\":\"ignored.txt\"}}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"\",\"toolName\":\"\",\"input\":{\"path\":\"empty_name.txt\"}}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":123,\"toolName\":\"read_file\",\"input\":{\"path\":\"bad_id.txt\"}}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"ws_1\",\"toolName\":\"exa_search\",\"providerExecuted\":true,\"input\":{\"query\":\"zig\"}}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"ws_1\",\"toolName\":\"exa_search\",\"providerExecuted\":true,\"input\":{\"query\":\"zig\"}}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"bad_args\",\"toolName\":\"read_file\",\"input\":\"{FX_MALFORMED_STANDALONE_SENTINEL\"}\n\n";

    var capture: TestToolStartCapture = .{ .alloc = alloc };
    defer capture.deinit();
    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    var completion = try consumeGatewaySseStream(alloc, &reader, &capture, TestToolStartCapture.onContent, TestToolStartCapture.onToolStart, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(alloc, &completion);

    try std.testing.expect(completion.finish_reason == null);
    try std.testing.expectEqual(@as(usize, 5), capture.events.items.len);

    try std.testing.expectEqualStrings("c1", capture.events.items[0].id);
    try std.testing.expectEqualStrings("write_file", capture.events.items[0].name);
    try std.testing.expect(capture.events.items[0].label == null);
    try std.testing.expectEqualStrings("{\"path\":\"a.txt\",\"content\":\"hi\"}", capture.events.items[0].arguments_json.?);

    try std.testing.expectEqualStrings("c2", capture.events.items[1].id);
    try std.testing.expectEqualStrings("read_file", capture.events.items[1].name);
    try std.testing.expect(capture.events.items[1].label == null);
    try std.testing.expectEqualStrings("{\"path\":\"b.txt\"}", capture.events.items[1].arguments_json.?);

    try std.testing.expectEqualStrings("c3", capture.events.items[2].id);
    try std.testing.expectEqualStrings("grep_files", capture.events.items[2].name);
    try std.testing.expect(capture.events.items[2].label == null);
    try std.testing.expectEqualStrings("{\"pattern\":\"needle\"}", capture.events.items[2].arguments_json.?);

    // Duplicate provider-executed toolCallId reported only once.
    try std.testing.expectEqualStrings("ws_1", capture.events.items[3].id);
    try std.testing.expectEqualStrings("exa_search", capture.events.items[3].name);
    try std.testing.expect(capture.events.items[3].label == null);
    try std.testing.expectEqualStrings("{\"query\":\"zig\"}", capture.events.items[3].arguments_json.?);

    // Malformed standalone call reports identity and name once without leaking malformed input.
    try std.testing.expectEqualStrings("bad_args", capture.events.items[4].id);
    try std.testing.expectEqualStrings("read_file", capture.events.items[4].name);
    try std.testing.expect(capture.events.items[4].label == null);
    try std.testing.expect(capture.events.items[4].arguments_json == null);

    // Standalone call repeating an earlier reply's call emits its restored canonical id
    // while keeping its provisional id for replay matching.
    const earlier = [_]types.ToolCall{.{ .id = "dup", .name = "read_file", .arguments_json = "{\"path\":\"same.txt\"}" }};
    const messages = [_]types.ChatMessage{
        .{ .role = .assistant, .tool_calls = &earlier },
        .{ .role = .tool, .tool_call_id = "dup", .content = "ok" },
    };
    const repeat_payload =
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"dup\",\"toolName\":\"read_file\",\"input\":{\"path\":\"same.txt\"}}\n\n" ++
        test_tool_calls_finish;
    var repeat_capture: TestToolStartCapture = .{ .alloc = alloc };
    defer repeat_capture.deinit();
    var repeat_reader = std.Io.Reader.fixed(repeat_payload);
    var repeat_completion = try consumeSseStreamBounded(
        alloc,
        &repeat_reader,
        &repeat_capture,
        TestToolStartCapture.onContent,
        TestToolStartCapture.onToolStart,
        null,
        null,
        null,
        null,
        null,
        null,
        null,
        null,
        &cancel_flag,
        null,
        null,
        null,
        max_sse_aggregate_bytes,
        null,
        .{ .messages = &messages },
        null,
        null,
        .{},
    );
    defer deinitGatewayCompletion(alloc, &repeat_completion);
    try std.testing.expectEqual(@as(usize, 1), repeat_capture.events.items.len);
    try std.testing.expectEqualStrings("dup", repeat_capture.events.items[0].id);
    try std.testing.expectEqualStrings("dup", repeat_completion.tool_calls[0].id);
    try std.testing.expectEqualStrings("fx_call_1", repeat_completion.tool_calls[0].provisional_id.?);
}

test "consumeSseStream final-only calls pass no raw first-string label and empty-name starts remain rejected" {
    const alloc = std.testing.allocator;
    var cancel_flag = std.atomic.Value(bool).init(false);

    // 1. Valid standalone calls whose first JSON string is file content or command action
    //    must pass null label and full arguments_json so UI presentation extracts only safe keys.
    {
        const payload =
            "data: {\"type\":\"tool-call\",\"toolCallId\":\"w1\",\"toolName\":\"write_file\",\"input\":{\"content\":\"SECRET_FILE_BODY\",\"path\":\"a.txt\"}}\n\n" ++
            "data: {\"type\":\"tool-call\",\"toolCallId\":\"s1\",\"toolName\":\"shell\",\"input\":{\"request\":{\"action\":\"run\",\"command\":\"SECRET_CMD\"}}}\n\n" ++
            test_tool_calls_finish;
        var capture: TestToolStartCapture = .{ .alloc = alloc };
        defer capture.deinit();
        var reader = std.Io.Reader.fixed(payload);
        var completion = try consumeGatewaySseStream(alloc, &reader, &capture, TestToolStartCapture.onContent, TestToolStartCapture.onToolStart, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
        defer deinitGatewayCompletion(alloc, &completion);

        try std.testing.expectEqual(types.AuthoritativeToolAdmission.admitted, types.authoritativeToolAdmission(completion));
        try std.testing.expectEqual(@as(usize, 2), capture.events.items.len);

        try std.testing.expectEqualStrings("w1", capture.events.items[0].id);
        try std.testing.expectEqualStrings("write_file", capture.events.items[0].name);
        try std.testing.expect(capture.events.items[0].label == null);
        try std.testing.expectEqualStrings("{\"content\":\"SECRET_FILE_BODY\",\"path\":\"a.txt\"}", capture.events.items[0].arguments_json.?);

        try std.testing.expectEqualStrings("s1", capture.events.items[1].id);
        try std.testing.expectEqualStrings("shell", capture.events.items[1].name);
        try std.testing.expect(capture.events.items[1].label == null);
        try std.testing.expectEqualStrings("{\"request\":{\"action\":\"run\",\"command\":\"SECRET_CMD\"}}", capture.events.items[1].arguments_json.?);
    }

    // 2. Missing or empty toolName on tool-input-start followed by a non-empty final tool-call
    //    keeps its original conflicting_tool_name rejection and emits no speculative start.
    const invalid_starts = [_][]const u8{
        "data: {\"type\":\"tool-input-start\",\"id\":\"m1\"}\n\n" ++
            "data: {\"type\":\"tool-input-delta\",\"id\":\"m1\",\"delta\":\"{\\\"path\\\":\\\"m.txt\\\"}\"}\n\n" ++
            "data: {\"type\":\"tool-input-end\",\"id\":\"m1\"}\n\n" ++
            "data: {\"type\":\"tool-call\",\"toolCallId\":\"m1\",\"toolName\":\"read_file\"}\n\n" ++
            test_tool_calls_finish,
        "data: {\"type\":\"tool-input-start\",\"id\":\"e1\",\"toolName\":\"\"}\n\n" ++
            "data: {\"type\":\"tool-input-end\",\"id\":\"e1\"}\n\n" ++
            "data: {\"type\":\"tool-call\",\"toolCallId\":\"e1\",\"toolName\":\"read_file\",\"input\":{\"path\":\"e.txt\"}}\n\n" ++
            test_tool_calls_finish,
    };
    for (invalid_starts) |payload| {
        var capture: TestToolStartCapture = .{ .alloc = alloc };
        defer capture.deinit();
        var reader = std.Io.Reader.fixed(payload);
        var completion = try consumeGatewaySseStream(alloc, &reader, &capture, TestToolStartCapture.onContent, TestToolStartCapture.onToolStart, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
        defer deinitGatewayCompletion(alloc, &completion);

        try std.testing.expectEqual(
            types.AuthoritativeToolAdmission{ .reject_malformed_provider_result = .conflicting_tool_name },
            types.authoritativeToolAdmission(completion),
        );
        try std.testing.expectEqual(@as(usize, 0), capture.events.items.len);
    }

    // 3. Separate on_early_tool_start receives only standalone calls while on_tool_start keeps streamed starts.
    {
        const SplitCapture = struct {
            streamed: usize = 0,
            early: usize = 0,
            fn onContent(_: *anyopaque, _: []const u8) void {}
            fn onStreamed(raw: *anyopaque, _: []const u8, _: []const u8, _: ?[]const u8, _: ?[]const u8) void {
                const self: *@This() = @ptrCast(@alignCast(raw));
                self.streamed += 1;
            }
            fn onEarly(raw: *anyopaque, _: []const u8, _: []const u8, _: ?[]const u8, _: ?[]const u8) void {
                const self: *@This() = @ptrCast(@alignCast(raw));
                self.early += 1;
            }
        };
        const split_payload =
            "data: {\"type\":\"tool-input-start\",\"id\":\"s_1\",\"toolName\":\"read_file\"}\n\n" ++
            "data: {\"type\":\"tool-input-end\",\"id\":\"s_1\"}\n\n" ++
            "data: {\"type\":\"tool-call\",\"toolCallId\":\"s_1\",\"toolName\":\"read_file\",\"input\":{\"path\":\"a.txt\"}}\n\n" ++
            "data: {\"type\":\"tool-call\",\"toolCallId\":\"e_1\",\"toolName\":\"read_file\",\"input\":{\"path\":\"b.txt\"}}\n\n" ++
            test_tool_calls_finish;
        var split: SplitCapture = .{};
        var reader = std.Io.Reader.fixed(split_payload);
        var completion = try consumeSseStreamBounded(
            alloc,
            &reader,
            &split,
            SplitCapture.onContent,
            SplitCapture.onStreamed,
            SplitCapture.onEarly,
            null,
            null,
            null,
            null,
            null,
            null,
            null,
            &cancel_flag,
            null,
            null,
            null,
            max_sse_aggregate_bytes,
            null,
            .{},
            null,
            null,
            .{},
        );
        defer deinitGatewayCompletion(alloc, &completion);
        try std.testing.expectEqual(@as(usize, 2), split.streamed);
        try std.testing.expectEqual(@as(usize, 1), split.early);
    }
}

test "on_stream_tool_start delivers atomic providerExecuted provenance, empty names, and downgrades" {
    const alloc = std.testing.allocator;
    const Entry = struct { id: []const u8, name: []const u8, early: bool, pe: ?bool };
    const Capture = struct {
        alloc: std.mem.Allocator,
        entries: std.ArrayList(Entry) = .empty,
        fn deinit(self: *@This()) void {
            for (self.entries.items) |e| {
                self.alloc.free(e.id);
                self.alloc.free(e.name);
            }
            self.entries.deinit(self.alloc);
        }
        fn onContent(_: *anyopaque, _: []const u8) void {}
        fn noopTool(_: *anyopaque, _: []const u8, _: []const u8, _: ?[]const u8, _: ?[]const u8) void {}
        fn onStream(raw: *anyopaque, id: []const u8, name: []const u8, _: ?[]const u8, _: ?[]const u8, early: bool, pe: ?bool) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const owned_id = self.alloc.dupe(u8, id) catch @panic("oom");
            const owned_name = self.alloc.dupe(u8, name) catch @panic("oom");
            self.entries.append(self.alloc, .{ .id = owned_id, .name = owned_name, .early = early, .pe = pe }) catch @panic("oom");
        }
    };
    const payload =
        "data: {\"type\":\"tool-input-start\",\"id\":\"empty_1\",\"toolName\":\"\",\"providerExecuted\":true}\n\n" ++
        "data: {\"type\":\"tool-input-start\",\"id\":\"bad_1\",\"toolName\":\"web_search\",\"providerExecuted\":\"yes\"}\n\n" ++
        "data: {\"type\":\"tool-input-start\",\"id\":\"omit_1\",\"toolName\":\"exa_search\"}\n\n" ++
        "data: {\"type\":\"tool-input-start\",\"id\":\"down_1\",\"toolName\":\"web_search\",\"providerExecuted\":true}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"down_1\",\"toolName\":\"web_search\",\"providerExecuted\":false}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"solo_1\",\"toolName\":\"web_search\",\"input\":{\"query\":\"q\"},\"providerExecuted\":true}\n\n" ++
        test_tool_calls_finish;
    var cap = Capture{ .alloc = alloc };
    defer cap.deinit();
    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    var completion = try consumeSseStreamBounded(
        alloc,
        &reader,
        &cap,
        Capture.onContent,
        Capture.noopTool,
        Capture.noopTool,
        Capture.onStream,
        null,
        null,
        null,
        null,
        null,
        null,
        &cancel_flag,
        null,
        null,
        null,
        max_sse_aggregate_bytes,
        null,
        .{},
        null,
        null,
        .{},
    );
    defer deinitGatewayCompletion(alloc, &completion);
    try std.testing.expectEqual(@as(usize, 6), cap.entries.items.len);
    try std.testing.expectEqualStrings("", cap.entries.items[0].name);
    try std.testing.expectEqual(@as(?bool, true), cap.entries.items[0].pe);
    try std.testing.expectEqualStrings("web_search", cap.entries.items[1].name);
    try std.testing.expectEqual(@as(?bool, false), cap.entries.items[1].pe);
    try std.testing.expectEqualStrings("exa_search", cap.entries.items[2].name);
    try std.testing.expectEqual(@as(?bool, null), cap.entries.items[2].pe);
    try std.testing.expectEqual(@as(?bool, true), cap.entries.items[3].pe);
    // Downgrade on tool-call without args emits empty name + false without duplicating the tool row.
    try std.testing.expectEqualStrings("", cap.entries.items[4].name);
    try std.testing.expectEqual(@as(?bool, false), cap.entries.items[4].pe);
    // Standalone tool-call carries early_request=true and providerExecuted=true atomically.
    try std.testing.expectEqualStrings("solo_1", cap.entries.items[5].id);
    try std.testing.expect(cap.entries.items[5].early);
    try std.testing.expectEqual(@as(?bool, true), cap.entries.items[5].pe);
}

test "on_stream_tool_start downgrades omitted providerExecuted on malformed tool-call, orphan deltas, and startless tool-results" {
    const alloc = std.testing.allocator;
    const Entry = struct { id: []const u8, name: []const u8, pe: ?bool };
    const Capture = struct {
        alloc: std.mem.Allocator,
        entries: std.ArrayList(Entry) = .empty,
        fn deinit(self: *@This()) void {
            for (self.entries.items) |e| {
                self.alloc.free(e.id);
                self.alloc.free(e.name);
            }
            self.entries.deinit(self.alloc);
        }
        fn onContent(_: *anyopaque, _: []const u8) void {}
        fn noopTool(_: *anyopaque, _: []const u8, _: []const u8, _: ?[]const u8, _: ?[]const u8) void {}
        fn onStream(raw: *anyopaque, id: []const u8, name: []const u8, _: ?[]const u8, _: ?[]const u8, _: bool, pe: ?bool) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const owned_id = self.alloc.dupe(u8, id) catch @panic("oom");
            const owned_name = self.alloc.dupe(u8, name) catch @panic("oom");
            self.entries.append(self.alloc, .{ .id = owned_id, .name = owned_name, .pe = pe }) catch @panic("oom");
        }
        fn run(a: std.mem.Allocator, sse_payload: []const u8, expected: ?[]const u8) !@This() {
            var cap = @This(){ .alloc = a };
            errdefer cap.deinit();
            var reader = std.Io.Reader.fixed(sse_payload);
            var cancel_flag = std.atomic.Value(bool).init(false);
            var completion = try consumeSseStreamBounded(
                a,
                &reader,
                &cap,
                onContent,
                noopTool,
                noopTool,
                onStream,
                null,
                null,
                null,
                null,
                null,
                null,
                &cancel_flag,
                null,
                expected,
                null,
                max_sse_aggregate_bytes,
                null,
                .{},
                null,
                null,
                .{},
            );
            deinitGatewayCompletion(a, &completion);
            return cap;
        }
    };

    // 1. Omitted providerExecuted with empty/malformed input emits empty-name false downgrade.
    const downgrade_cases = [_]struct { payload: []const u8, expected: ?[]const u8 }{
        .{
            .payload = "data: {\"type\":\"tool-input-start\",\"id\":\"w1\",\"toolName\":\"web_search\",\"providerExecuted\":true}\n\n" ++
                "data: {\"type\":\"tool-call\",\"toolCallId\":\"w1\",\"toolName\":\"web_search\",\"input\":\"\"}\n\n" ++
                test_tool_calls_finish,
            .expected = "exa_search",
        },
        .{
            .payload = "data: {\"type\":\"tool-input-start\",\"id\":\"w2\",\"toolName\":\"web_search\",\"providerExecuted\":true}\n\n" ++
                "data: {\"type\":\"tool-call\",\"toolCallId\":\"w2\",\"toolName\":\"web_search\",\"input\":\"{bad\"}\n\n" ++
                test_tool_calls_finish,
            .expected = "exa_search",
        },
        .{
            .payload = "data: {\"type\":\"tool-input-start\",\"id\":\"e1\",\"toolName\":\"exa_search\",\"providerExecuted\":true}\n\n" ++
                "data: {\"type\":\"tool-call\",\"toolCallId\":\"e1\",\"toolName\":\"exa_search\",\"input\":\"\"}\n\n" ++
                test_tool_calls_finish,
            .expected = "exa_search",
        },
        .{
            .payload = "data: {\"type\":\"tool-input-start\",\"id\":\"p1\",\"toolName\":\"perplexity_search\",\"providerExecuted\":true}\n\n" ++
                "data: {\"type\":\"tool-call\",\"toolCallId\":\"p1\",\"toolName\":\"perplexity_search\",\"input\":\"\"}\n\n" ++
                test_tool_calls_finish,
            .expected = "exa_search",
        },
    };
    for (downgrade_cases) |case| {
        var cap = try Capture.run(alloc, case.payload, case.expected);
        defer cap.deinit();
        try std.testing.expectEqual(@as(usize, 2), cap.entries.items.len);
        try std.testing.expectEqual(@as(?bool, true), cap.entries.items[0].pe);
        try std.testing.expectEqualStrings("", cap.entries.items[1].name);
        try std.testing.expectEqual(@as(?bool, false), cap.entries.items[1].pe);
    }

    // 2. Legitimate advertised exa_search omitting providerExecuted on both start and valid call stays true.
    {
        var cap = try Capture.run(
            alloc,
            "data: {\"type\":\"tool-input-start\",\"id\":\"ok1\",\"toolName\":\"exa_search\"}\n\n" ++
                "data: {\"type\":\"tool-call\",\"toolCallId\":\"ok1\",\"toolName\":\"exa_search\",\"input\":{\"query\":\"q\"}}\n\n" ++
                test_tool_calls_finish,
            "exa_search",
        );
        defer cap.deinit();
        try std.testing.expectEqual(@as(usize, 2), cap.entries.items.len);
        try std.testing.expectEqual(@as(?bool, true), cap.entries.items[0].pe);
        try std.testing.expectEqualStrings("exa_search", cap.entries.items[1].name);
        try std.testing.expectEqual(@as(?bool, true), cap.entries.items[1].pe);
    }

    // 3. Orphan tool-input-delta (after exa_search and standalone) latches empty-name false.
    {
        var cap = try Capture.run(
            alloc,
            "data: {\"type\":\"tool-input-start\",\"id\":\"e1\",\"toolName\":\"exa_search\",\"providerExecuted\":true}\n\n" ++
                "data: {\"type\":\"tool-input-delta\",\"id\":\"orph_1\",\"delta\":\"{\\\"path\\\":\\\"a\\\"}\"}\n\n" ++
                test_tool_calls_finish,
            "exa_search",
        );
        defer cap.deinit();
        try std.testing.expectEqual(@as(usize, 2), cap.entries.items.len);
        try std.testing.expectEqualStrings("orph_1", cap.entries.items[1].id);
        try std.testing.expectEqualStrings("", cap.entries.items[1].name);
        try std.testing.expectEqual(@as(?bool, false), cap.entries.items[1].pe);
    }
    {
        var cap = try Capture.run(
            alloc,
            "data: {\"type\":\"tool-input-delta\",\"id\":\"orph_solo\",\"delta\":\"{}\"}\n\n" ++
                test_tool_calls_finish,
            null,
        );
        defer cap.deinit();
        try std.testing.expectEqual(@as(usize, 1), cap.entries.items.len);
        try std.testing.expectEqualStrings("orph_solo", cap.entries.items[0].id);
        try std.testing.expectEqualStrings("", cap.entries.items[0].name);
        try std.testing.expectEqual(@as(?bool, false), cap.entries.items[0].pe);
    }

    // 4. Startless code_execution tool-result (after exa_search and standalone) latches empty-name false.
    {
        var cap = try Capture.run(
            alloc,
            "data: {\"type\":\"tool-input-start\",\"id\":\"e1\",\"toolName\":\"exa_search\",\"providerExecuted\":true}\n\n" ++
                "data: {\"type\":\"tool-result\",\"toolCallId\":\"ce_sl\",\"toolName\":\"code_execution\",\"providerExecuted\":true,\"result\":{\"stdout\":\"ok\"}}\n\n" ++
                test_tool_calls_finish,
            "exa_search",
        );
        defer cap.deinit();
        try std.testing.expectEqual(@as(usize, 2), cap.entries.items.len);
        try std.testing.expectEqualStrings("ce_sl", cap.entries.items[1].id);
        try std.testing.expectEqualStrings("", cap.entries.items[1].name);
        try std.testing.expectEqual(@as(?bool, false), cap.entries.items[1].pe);
    }
    {
        var cap = try Capture.run(
            alloc,
            "data: {\"type\":\"tool-result\",\"toolCallId\":\"ce_solo\",\"toolName\":\"code_execution\",\"providerExecuted\":true,\"result\":{\"stdout\":\"ok\"}}\n\n" ++
                test_tool_calls_finish,
            null,
        );
        defer cap.deinit();
        try std.testing.expectEqual(@as(usize, 1), cap.entries.items.len);
        try std.testing.expectEqualStrings("ce_solo", cap.entries.items[0].id);
        try std.testing.expectEqualStrings("", cap.entries.items[0].name);
        try std.testing.expectEqual(@as(?bool, false), cap.entries.items[0].pe);
    }
}

test "an AI Gateway call id an earlier step, this turn, or the wire already uses gets an fx id" {
    const alloc = std.testing.allocator;
    var projection = try tool_call_ids.Projection.init(alloc, &.{.{ .role = .assistant, .tool_calls = &.{.{ .id = "functions.read:0", .name = "read_file", .arguments_json = "{}" }} }});
    defer projection.deinit(alloc);
    const alias = projection.resolve("functions.read:0");
    const earlier = [_]types.ToolCall{
        .{ .id = "dup", .name = "edit_file", .arguments_json = "{}" },
        .{ .id = "functions.read:0", .name = "read_file", .arguments_json = "{}" },
    };
    const compacted = [_]types.ToolCall{.{ .id = "gone", .name = "edit_file", .arguments_json = "{}" }};
    const messages = [_]types.ChatMessage{
        .{ .role = .assistant, .tool_calls = &earlier },
        .{ .role = .tool, .tool_call_id = "dup", .content = "edited" },
        .{ .role = .tool, .tool_call_id = "functions.read:0", .content = "read" },
    };
    const current_turn_messages = [_]types.ChatMessage{.{ .role = .assistant, .tool_calls = &compacted }};
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(alloc);
    for ([_][]const u8{ "dup", "gone", alias, "fresh" }) |id| {
        errdefer std.debug.print("failed case: {s}\n", .{id});
        try payload.print(alloc, "data: {{\"type\":\"tool-call\",\"toolCallId\":\"{s}\",\"toolName\":\"edit_file\",\"input\":{{\"path\":\"new\"}}}}\n\n", .{id});
    }
    try payload.appendSlice(alloc, test_tool_calls_finish);
    var completion = try consumeTestReply(alloc, payload.items, .{ .messages = &messages, .current_turn_messages = &current_turn_messages });
    defer deinitGatewayCompletion(alloc, &completion);

    const ids = try testCallIds(alloc, completion);
    defer alloc.free(ids);
    try std.testing.expectEqualStrings("fx_call_1;fx_call_2;fx_call_3;fresh;", ids);
    try std.testing.expectEqual(types.AuthoritativeToolAdmission.admitted, types.authoritativeToolAdmission(completion));
}

test "an AI Gateway call sent again with an earlier call's id, tool, and arguments keeps that id" {
    const alloc = std.testing.allocator;
    const earlier = [_]types.ToolCall{.{ .id = "dup", .name = "subagent", .arguments_json = "{\"agent\":\"a\",\"message\":\"go\"}" }};
    const messages = [_]types.ChatMessage{
        .{ .role = .assistant, .tool_calls = &earlier },
        .{ .role = .tool, .tool_call_id = "dup", .content = "sent" },
    };
    const payload =
        "data: {\"type\":\"tool-input-start\",\"id\":\"dup\",\"toolName\":\"subagent\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"dup\",\"delta\":\"{ \\\"message\\\": \\\"go\\\", \\\"agent\\\": \\\"a\\\" }\"}\n\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"dup\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"dup\",\"toolName\":\"subagent\",\"providerMetadata\":{\"vertex\":{\"thoughtSignature\":\"sig-1\"}}}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"dup\",\"toolName\":\"subagent\",\"input\":{\"agent\":\"a\",\"message\":\"go\"},\"providerMetadata\":{\"vertex\":{\"thoughtSignature\":\"sig-2\"}}}\n\n" ++
        test_tool_calls_finish;
    var completion = try consumeTestReply(alloc, payload, .{ .messages = &messages });
    defer deinitGatewayCompletion(alloc, &completion);

    // The first is the earlier call sent again; the second repeats it in the same reply.
    const ids = try testCallIds(alloc, completion);
    defer alloc.free(ids);
    try std.testing.expectEqualStrings("dup;fx_call_2;", ids);
    try std.testing.expectEqualStrings("fx_call_1", completion.tool_calls[0].provisional_id.?);
    try std.testing.expect(completion.tool_calls[1].provisional_id == null);
    try std.testing.expectEqual(types.AuthoritativeToolAdmission.admitted, types.authoritativeToolAdmission(completion));
    try std.testing.expectEqualStrings(
        "[{\"type\":\"tool-call\",\"toolCallId\":\"dup\",\"providerOptions\":{\"vertex\":{\"thoughtSignature\":\"sig-1\"}}}," ++
            "{\"type\":\"tool-call\",\"toolCallId\":\"fx_call_2\",\"providerOptions\":{\"vertex\":{\"thoughtSignature\":\"sig-2\"}}}]",
        completion.provider_state_json.?,
    );
}

test "a provider result is not handed over early when a call sent again takes back a duplicate id" {
    const alloc = std.testing.allocator;
    const earlier = [_]types.ToolCall{.{ .id = "dup_call", .name = "read_file", .arguments_json = "{\"path\":\"a\"}" }};
    const messages = [_]types.ChatMessage{
        .{ .role = .assistant, .tool_calls = &earlier },
        .{ .role = .tool, .tool_call_id = "dup_call", .content = "read" },
    };
    const sent_again =
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"dup_call\",\"toolName\":\"read_file\",\"input\":{\"path\":\"a\"}}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"dup_call\",\"toolName\":\"exa_search\",\"input\":{\"query\":\"q\"},\"providerExecuted\":true}\n\n";
    const Case = struct { name: []const u8, rest: []const u8 };
    const cases = [_]Case{
        .{ .name = "result of the colliding search", .rest = "data: {\"type\":\"tool-result\",\"toolCallId\":\"dup_call\",\"result\":{\"final\":true}}\n\n" },
        .{ .name = "result of a later search", .rest = "data: {\"type\":\"tool-call\",\"toolCallId\":\"c3\",\"toolName\":\"exa_search\",\"input\":{\"query\":\"r\"},\"providerExecuted\":true}\n\n" ++
            "data: {\"type\":\"tool-result\",\"toolCallId\":\"c3\",\"result\":{\"final\":true}}\n\n" },
    };
    const Recorder = struct {
        results: usize = 0,

        fn chunk(_: *anyopaque, _: []const u8) void {}

        fn providerResult(raw: *anyopaque, _: types.ToolCall) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.results += 1;
        }
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        const payload = try std.mem.concat(alloc, u8, &.{ sent_again, case.rest, test_tool_calls_finish });
        defer alloc.free(payload);
        var recorder = Recorder{};
        var reader = std.Io.Reader.fixed(payload);
        var cancel_flag = std.atomic.Value(bool).init(false);
        var completion = try consumeSseStreamBounded(alloc, &reader, &recorder, Recorder.chunk, null, null, null, null, null, null, null, Recorder.providerResult, null, &cancel_flag, null, null, null, max_sse_aggregate_bytes, null, .{ .messages = &messages }, null, null, .{});
        defer deinitGatewayCompletion(alloc, &completion);

        // The call sent again takes back its earlier id, so the reply holds
        // that id twice and its end refuses the reply whole.
        try std.testing.expect(types.authoritativeToolAdmission(completion) != .admitted);
        try std.testing.expectEqual(@as(usize, 0), recorder.results);
    }
}

test "a call the AI Gateway provider runs keeps its own id, even one already used" {
    const alloc = std.testing.allocator;
    const earlier = [_]types.ToolCall{.{ .id = "ws_1", .name = "web_search", .arguments_json = "{}" }};
    const messages = [_]types.ChatMessage{
        .{ .role = .assistant, .tool_calls = &earlier },
        .{ .role = .tool, .tool_call_id = "ws_1", .content = "found" },
    };
    const payload =
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"ws_1\",\"toolName\":\"web_search\",\"providerExecuted\":true,\"input\":{\"query\":\"zig\"}}\n\n" ++
        "data: {\"type\":\"tool-result\",\"toolCallId\":\"ws_1\",\"result\":{\"content\":\"found\"}}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"ws_1\",\"toolName\":\"read_file\",\"input\":{\"path\":\"a\"}}\n\n" ++
        test_tool_calls_finish;
    var completion = try consumeTestReply(alloc, payload, .{ .messages = &messages });
    defer deinitGatewayCompletion(alloc, &completion);

    const ids = try testCallIds(alloc, completion);
    defer alloc.free(ids);
    try std.testing.expectEqualStrings("ws_1;fx_call_1;", ids);
    try std.testing.expectEqual(types.ToolExecutionProvenance.provider_executed, completion.tool_calls[0].provenance);
    try std.testing.expectEqualStrings("{\"content\":\"found\"}", completion.tool_calls[0].provider_result.?);
}

test "unique AI Gateway call ids come through byte for byte" {
    const alloc = std.testing.allocator;
    const earlier = [_]types.ToolCall{.{ .id = "call_0", .name = "read_file", .arguments_json = "{}" }};
    const messages = [_]types.ChatMessage{
        .{ .role = .assistant, .tool_calls = &earlier },
        .{ .role = .tool, .tool_call_id = "call_0", .content = "read" },
    };
    const payload =
        "data: {\"type\":\"tool-input-start\",\"id\":\"call_1\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"call_1\",\"delta\":\"{\\\"path\\\":\\\"a\\\"}\"}\n\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"call_1\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"call_1\",\"toolName\":\"read_file\",\"providerMetadata\":{\"vertex\":{\"thoughtSignature\":\"sig\"}}}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"functions.read:1\",\"toolName\":\"read_file\",\"input\":{\"path\":\"b\"}}\n\n" ++
        test_tool_calls_finish;
    var with_history = try consumeTestReply(alloc, payload, .{ .messages = &messages });
    defer deinitGatewayCompletion(alloc, &with_history);
    var alone = try consumeTestReply(alloc, payload, .{});
    defer deinitGatewayCompletion(alloc, &alone);

    const ids = try testCallIds(alloc, with_history);
    defer alloc.free(ids);
    try std.testing.expectEqualStrings("call_1;functions.read:1;", ids);
    try std.testing.expectEqualStrings(alone.provider_state_json.?, with_history.provider_state_json.?);
    for (alone.tool_calls, with_history.tool_calls) |a, b| {
        try std.testing.expectEqualStrings(a.id, b.id);
        try std.testing.expectEqualStrings(a.arguments_json, b.arguments_json);
        try std.testing.expect(b.provisional_id == null);
    }
}

test "consumeSseStream records malformed provider result correlation identity" {
    const Case = struct {
        result_field: []const u8,
        expected: types.ProviderResultIdentityFailure,
    };
    const cases = [_]Case{
        .{ .result_field = "", .expected = .absent },
        .{ .result_field = ",\"toolCallId\":\"\"", .expected = .empty },
        .{ .result_field = ",\"toolCallId\":7", .expected = .wrong_type },
        .{ .result_field = ",\"toolCallId\":\"other\"", .expected = .unmatched },
    };

    for (cases) |case| {
        errdefer std.debug.print("failed case: {t}\n", .{case.expected});
        const payload = try std.testing.allocator.print(
            "data: {{\"type\":\"tool-call\",\"toolCallId\":\"call_1\",\"toolName\":\"parallel_search\",\"input\":{{}},\"providerExecuted\":true}}\n\n" ++
                "data: {{\"type\":\"tool-result\",\"result\":{{\"results\":[]}}{s}}}\n\n" ++
                "data: [DONE]\n\n",
            .{case.result_field},
        );
        defer std.testing.allocator.free(payload);

        var reader = std.Io.Reader.fixed(payload);
        var cancel_flag = std.atomic.Value(bool).init(false);
        const Noop = struct {
            fn chunk(_: *anyopaque, _: []const u8) void {}
        };
        var completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
        defer deinitGatewayCompletion(std.testing.allocator, &completion);

        try std.testing.expectEqual(@as(?types.ProviderResultIdentityFailure, case.expected), completion.provider_result_identity_failure);
    }
}

test "consumeSseStream rejects ambiguous provider result correlation" {
    const payload =
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"duplicate_1\",\"toolName\":\"parallel_search\",\"input\":{},\"providerExecuted\":true}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"duplicate_1\",\"toolName\":\"parallel_search\",\"input\":{},\"providerExecuted\":true}\n\n" ++
        "data: {\"type\":\"tool-result\",\"toolCallId\":\"duplicate_1\",\"result\":{\"results\":[]}}\n\n" ++
        "data: [DONE]\n\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };

    var completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqual(@as(usize, 2), completion.tool_calls.len);
    try std.testing.expectEqual(
        types.ProviderResultIdentityFailure.ambiguous,
        completion.provider_result_identity_failure.?,
    );
    switch (types.authoritativeToolAdmission(completion)) {
        .reject_malformed_provider_result => |failure| {
            try std.testing.expectEqual(types.ProviderResultIdentityFailure.ambiguous, failure);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "consumeSseStream preserves missing provider result for admission" {
    const payload =
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"call_1\",\"toolName\":\"parallel_search\",\"input\":{},\"providerExecuted\":true}\n" ++
        "\n" ++
        "data: {\"type\":\"tool-result\",\"toolCallId\":\"call_1\"}\n" ++
        "\n" ++
        "data: [DONE]\n" ++
        "\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };

    var completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqual(@as(usize, 1), completion.tool_calls.len);
    try std.testing.expectEqual(.provider_executed, completion.tool_calls[0].provenance);
    try std.testing.expectEqual(@as(?[]const u8, null), completion.tool_calls[0].provider_result);
    try std.testing.expectEqual(
        types.AuthoritativeToolAdmission{ .reject_malformed_provider_result = .missing_result },
        types.authoritativeToolAdmission(completion),
    );
}

test "consumeSseStream takes provider execution provenance from the final call" {
    const payload =
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"call_1\",\"toolName\":\"parallel_search\",\"input\":{},\"providerExecuted\":true}\n\n" ++
        "data: {\"type\":\"tool-result\",\"toolCallId\":\"call_1\",\"result\":{\"results\":[{\"title\":\"ok\"}]}}\n\n" ++
        "data: [DONE]\n\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };
    var completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqual(.provider_executed, completion.tool_calls[0].provenance);
    try std.testing.expectEqualStrings(
        "{\"results\":[{\"title\":\"ok\"}]}",
        completion.tool_calls[0].provider_result.?,
    );
    try std.testing.expectEqual(
        types.AuthoritativeToolAdmission.admitted,
        types.authoritativeToolAdmission(completion),
    );
}

test "consumeSseStream rejects malformed final-call provider execution flags" {
    const payload =
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"call_1\",\"toolName\":\"parallel_search\",\"input\":{},\"providerExecuted\":\"yes\"}\n\n" ++
        "data: [DONE]\n\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };
    var completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqual(.fx_local, completion.tool_calls[0].provenance);
    try std.testing.expectEqual(
        types.AuthoritativeToolAdmission{ .reject_malformed_provider_result = .malformed_provider_executed },
        types.authoritativeToolAdmission(completion),
    );
}

test "consumeSseStream rejects provider results for local calls" {
    const payload =
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"call_1\",\"toolName\":\"read_file\",\"input\":{\"path\":\"README.md\"}}\n\n" ++
        "data: {\"type\":\"tool-result\",\"toolCallId\":\"call_1\",\"providerExecuted\":true,\"result\":{\"ignored\":true}}\n\n" ++
        "data: [DONE]\n\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };
    var completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expect(completion.tool_calls[0].provider_result == null);
    try std.testing.expectEqual(
        types.AuthoritativeToolAdmission{ .reject_malformed_provider_result = .provenance_contradiction },
        types.authoritativeToolAdmission(completion),
    );
}

test "consumeSseStream preliminary-only results do not satisfy admission" {
    const payload =
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"call_1\",\"toolName\":\"parallel_search\",\"input\":{},\"providerExecuted\":true}\n\n" ++
        "data: {\"type\":\"tool-result\",\"toolCallId\":\"call_1\",\"preliminary\":true,\"result\":{\"partial\":true}}\n\n" ++
        "data: [DONE]\n\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };
    var completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expect(completion.provider_result_identity_failure == null);
    try std.testing.expect(completion.tool_calls[0].provider_result == null);
    try std.testing.expectEqual(
        types.AuthoritativeToolAdmission{ .reject_malformed_provider_result = .missing_result },
        types.authoritativeToolAdmission(completion),
    );
}

test "consumeSseStream rejects malformed and late provider result events" {
    const Case = struct {
        name: []const u8,
        result_events: []const u8,
        expected: types.ProviderResultIdentityFailure,
    };
    const cases = [_]Case{
        .{
            .name = "a preliminary flag that is not a bool",
            .result_events = "data: {\"type\":\"tool-result\",\"toolCallId\":\"call_1\",\"preliminary\":\"yes\",\"result\":{\"bad\":true}}\n\n",
            .expected = .malformed_preliminary,
        },
        .{
            .name = "a null result",
            .result_events = "data: {\"type\":\"tool-result\",\"toolCallId\":\"call_1\",\"result\":null}\n\n",
            .expected = .missing_result,
        },
        .{
            .name = "a preliminary result after the final one",
            .result_events = "data: {\"type\":\"tool-result\",\"toolCallId\":\"call_1\",\"result\":{\"final\":1}}\n\n" ++
                "data: {\"type\":\"tool-result\",\"toolCallId\":\"call_1\",\"preliminary\":true,\"result\":{\"late\":2}}\n\n",
            .expected = .duplicate_result,
        },
        .{
            .name = "a second final result",
            .result_events = "data: {\"type\":\"tool-result\",\"toolCallId\":\"call_1\",\"result\":{\"final\":1}}\n\n" ++
                "data: {\"type\":\"tool-result\",\"toolCallId\":\"call_1\",\"result\":{\"late\":2}}\n\n",
            .expected = .duplicate_result,
        },
    };

    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        const payload = try std.testing.allocator.print(
            "data: {{\"type\":\"tool-call\",\"toolCallId\":\"call_1\",\"toolName\":\"parallel_search\",\"input\":{{}},\"providerExecuted\":true}}\n\n" ++
                "{s}" ++
                "data: [DONE]\n\n",
            .{case.result_events},
        );
        defer std.testing.allocator.free(payload);

        var reader = std.Io.Reader.fixed(payload);
        var cancel_flag = std.atomic.Value(bool).init(false);
        const Noop = struct {
            fn chunk(_: *anyopaque, _: []const u8) void {}
        };
        var completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
        defer deinitGatewayCompletion(std.testing.allocator, &completion);

        try std.testing.expectEqual(case.expected, completion.provider_result_identity_failure.?);
        switch (types.authoritativeToolAdmission(completion)) {
            .reject_malformed_provider_result => |failure| try std.testing.expectEqual(case.expected, failure),
            else => return error.TestUnexpectedResult,
        }
    }
}

fn consolidatedToolCallSseForTest(
    alloc: std.mem.Allocator,
    content_len: usize,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll(
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"large\",\"toolName\":\"write_file\",\"input\":{\"path\":\"large.txt\",\"content\":\"",
    );
    try out.writer.splatByteAll('x', content_len);
    try out.writer.writeAll("\"}}\n\ndata: [DONE]\n\n");
    return out.toOwnedSlice();
}

test "consumeSseStream preserves consolidated tool calls across the transport buffer boundary" {
    const alloc = std.testing.allocator;
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };

    for ([_]usize{ 192 * 1024, 300 * 1024, 4 * 1024 * 1024 }) |content_len| {
        errdefer std.debug.print("failed case: {d}\n", .{content_len});
        const payload = try consolidatedToolCallSseForTest(alloc, content_len);
        defer alloc.free(payload);

        var source = std.Io.Reader.fixed(payload);
        var transfer_buffer: [gateway_transfer_buffer_bytes]u8 = undefined;
        var buffered = source.limited(.unlimited, &transfer_buffer);
        var cancel_flag = std.atomic.Value(bool).init(false);
        const completion = try consumeGatewaySseStream(
            alloc,
            &buffered.interface,
            undefined,
            Noop.chunk,
            null,
            null,
            null,
            null,
            null,
            null,
            &cancel_flag,
            null,
            .{},
            null,
            null,
            .{},
        );
        var result = StreamResult{
            .status = .ok,
            .completion = completion,
        };
        defer result.deinit(alloc);

        try std.testing.expectEqual(@as(usize, 1), completion.tool_calls.len);
        try std.testing.expectEqualStrings(
            "write_file",
            completion.tool_calls[0].name,
        );
        var parsed = try std.json.parseFromSlice(
            std.json.Value,
            alloc,
            completion.tool_calls[0].arguments_json,
            .{},
        );
        defer parsed.deinit();
        try std.testing.expectEqual(
            content_len,
            parsed.value.object.get("content").?.string.len,
        );
    }
}

test "provider framing rejects an over-limit event explicitly" {
    const alloc = std.testing.allocator;
    const payload = try consolidatedToolCallSseForTest(alloc, 1024);
    defer alloc.free(payload);

    var source = std.Io.Reader.fixed(payload);
    var transfer_buffer: [64]u8 = undefined;
    var buffered = source.limited(.unlimited, &transfer_buffer);
    var event_reader = sse.Reader{ .max_event_bytes = 512 };
    defer event_reader.deinit(alloc);
    const cancelled = std.atomic.Value(bool).init(false);

    try std.testing.expectError(
        error.EventTooLarge,
        event_reader.next(alloc, &buffered.interface, &cancelled),
    );
}

test "consumeSseStream replaces preliminary results and preserves the first final result" {
    const payload =
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"c1\",\"toolName\":\"parallel_search\",\"input\":{},\"providerExecuted\":true}\n" ++
        "\n" ++
        "data: {\"type\":\"tool-result\",\"toolCallId\":\"c1\",\"preliminary\":true,\"result\":{\"first\":true}}\n" ++
        "\n" ++
        "data: {\"type\":\"tool-result\",\"toolCallId\":\"c1\",\"preliminary\":true,\"result\":{\"second\":true}}\n" ++
        "\n" ++
        "data: {\"type\":\"tool-result\",\"toolCallId\":\"c1\",\"result\":{\"final\":true}}\n" ++
        "\n" ++
        "data: [DONE]\n" ++
        "\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);

    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };

    var completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqual(@as(usize, 1), completion.tool_calls.len);
    try std.testing.expectEqualStrings("{\"final\":true}", completion.tool_calls[0].provider_result.?);
    try std.testing.expectEqual(.provider_executed, completion.tool_calls[0].provenance);
    try std.testing.expect(completion.provider_result_identity_failure == null);
    try std.testing.expectEqual(
        types.AuthoritativeToolAdmission.admitted,
        types.authoritativeToolAdmission(completion),
    );
}

test "consumeSseStream hands over a provider-run call once its final result streams in" {
    const payload =
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"c1\",\"toolName\":\"exa_search\",\"input\":{\"query\":\"q\"},\"providerExecuted\":true}\n\n" ++
        "data: {\"type\":\"tool-result\",\"toolCallId\":\"c1\",\"preliminary\":true,\"result\":{\"partial\":true}}\n\n" ++
        "data: {\"type\":\"tool-result\",\"toolCallId\":\"c1\",\"result\":{\"final\":true}}\n\n" ++
        "data: {\"type\":\"text-delta\",\"id\":\"t\",\"delta\":\"after\"}\n\n" ++
        "data: [DONE]\n\n";
    const Recorder = struct {
        log: [4][]const u8 = undefined,
        len: usize = 0,
        result_ok: bool = false,

        fn chunk(raw: *anyopaque, text: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (std.mem.eql(u8, text, "after")) self.push("text");
        }

        fn providerResult(raw: *anyopaque, call: types.ToolCall) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.result_ok = std.mem.eql(u8, call.id, "c1") and
                call.provenance == .provider_executed and
                std.mem.eql(u8, call.provider_result orelse "", "{\"final\":true}");
            self.push("result");
        }

        fn push(self: *@This(), entry: []const u8) void {
            if (self.len < self.log.len) self.log[self.len] = entry;
            self.len += 1;
        }
    };
    var recorder = Recorder{};
    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    var completion = try consumeSseStreamBounded(std.testing.allocator, &reader, &recorder, Recorder.chunk, null, null, null, null, null, null, null, Recorder.providerResult, null, &cancel_flag, null, null, null, max_sse_aggregate_bytes, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqual(@as(usize, 2), recorder.len);
    try std.testing.expectEqualStrings("result", recorder.log[0]);
    try std.testing.expectEqualStrings("text", recorder.log[1]);
    try std.testing.expect(recorder.result_ok);
}

test "consumeSseStream hands over no provider result after an earlier call of the reply is refused" {
    const valid_second =
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"c2\",\"toolName\":\"exa_search\",\"input\":{\"query\":\"q\"},\"providerExecuted\":true}\n\n" ++
        "data: {\"type\":\"tool-result\",\"toolCallId\":\"c2\",\"result\":{\"final\":true}}\n\n" ++
        "data: [DONE]\n\n";
    const Case = struct { name: []const u8, first: []const u8 };
    const cases = [_]Case{
        .{ .name = "duplicate id", .first = "data: {\"type\":\"tool-call\",\"toolCallId\":\"d\",\"toolName\":\"exa_search\",\"input\":{\"query\":\"a\"},\"providerExecuted\":true}\n\n" ++
            "data: {\"type\":\"tool-call\",\"toolCallId\":\"d\",\"toolName\":\"exa_search\",\"input\":{\"query\":\"b\"},\"providerExecuted\":true}\n\n" },
        .{ .name = "non-string id", .first = "data: {\"type\":\"tool-call\",\"toolCallId\":123,\"toolName\":\"exa_search\",\"input\":{\"query\":\"a\"},\"providerExecuted\":true}\n\n" },
        .{ .name = "malformed provider arguments", .first = "data: {\"type\":\"tool-call\",\"toolCallId\":\"c1\",\"toolName\":\"exa_search\",\"input\":\"{bad\",\"providerExecuted\":true}\n\n" },
        .{ .name = "blank id", .first = "data: {\"type\":\"tool-call\",\"toolCallId\":\"  \",\"toolName\":\"exa_search\",\"input\":{\"query\":\"a\"},\"providerExecuted\":true}\n\n" },
        .{ .name = "unstorable id", .first = "data: {\"type\":\"tool-call\",\"toolCallId\":\"" ++ text_utils.repeat("u", 300) ++ "\",\"toolName\":\"exa_search\",\"input\":{\"query\":\"a\"},\"providerExecuted\":true}\n\n" },
    };
    const Recorder = struct {
        results: usize = 0,

        fn chunk(_: *anyopaque, _: []const u8) void {}

        fn providerResult(raw: *anyopaque, _: types.ToolCall) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.results += 1;
        }
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        const payload = try std.mem.concat(std.testing.allocator, u8, &.{ case.first, valid_second });
        defer std.testing.allocator.free(payload);
        var recorder = Recorder{};
        var reader = std.Io.Reader.fixed(payload);
        var cancel_flag = std.atomic.Value(bool).init(false);
        var completion = try consumeSseStreamBounded(std.testing.allocator, &reader, &recorder, Recorder.chunk, null, null, null, null, null, null, null, Recorder.providerResult, null, &cancel_flag, null, null, null, max_sse_aggregate_bytes, null, .{}, null, null, .{});
        defer deinitGatewayCompletion(std.testing.allocator, &completion);

        // The reply's end refuses the reply whole, so no call of it may end
        // early.
        try std.testing.expect(types.authoritativeToolAdmission(completion) != .admitted);
        try std.testing.expectEqual(@as(usize, 0), recorder.results);
    }
}

test "consumeSseStream hands over no provider result after the stream broke a call's identity" {
    const payload =
        "data: {\"type\":\"tool-input-start\",\"id\":\"c1\",\"toolName\":\"exa_search\"}\n\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"c1\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"c1\",\"toolName\":\"other_tool\",\"input\":{\"query\":\"q\"},\"providerExecuted\":true}\n\n" ++
        "data: {\"type\":\"tool-result\",\"toolCallId\":\"c1\",\"result\":{\"final\":true}}\n\n" ++
        "data: [DONE]\n\n";
    const Recorder = struct {
        results: usize = 0,

        fn chunk(_: *anyopaque, _: []const u8) void {}

        fn providerResult(raw: *anyopaque, _: types.ToolCall) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.results += 1;
        }
    };
    var recorder = Recorder{};
    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    var completion = try consumeSseStreamBounded(std.testing.allocator, &reader, &recorder, Recorder.chunk, null, null, null, null, null, null, null, Recorder.providerResult, null, &cancel_flag, null, null, null, max_sse_aggregate_bytes, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqual(types.ProviderResultIdentityFailure.conflicting_tool_name, completion.provider_result_identity_failure.?);
    try std.testing.expectEqual(@as(usize, 0), recorder.results);
}

fn checkConsumeSseAllocationFailures(alloc: std.mem.Allocator) !void {
    const payload =
        "data: {\"type\":\"text-delta\",\"id\":\"text\",\"delta\":\"hello\"}\n\n" ++
        "data: {\"type\":\"tool-input-start\",\"id\":\"A\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"A\",\"delta\":\"{\\\"path\\\":\\\"alpha.txt\\\",\\\"line_end\\\":2}\"}\n\n" ++
        "data: {\"type\":\"tool-input-start\",\"id\":\"B\",\"toolName\":\"parallel_search\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"B\",\"delta\":\"{\\\"query\\\":\\\"zig\\\"}\"}\n\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"A\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"final_A\",\"toolName\":\"read_file\",\"input\":{\"line_end\":2,\"path\":\"alpha.txt\"}}\n\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"B\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"B\",\"input\":{\"query\":\"zig\"},\"providerExecuted\":true}\n\n" ++
        "data: {\"type\":\"tool-result\",\"toolCallId\":\"B\",\"preliminary\":true,\"result\":{\"phase\":1}}\n\n" ++
        "data: {\"type\":\"tool-result\",\"toolCallId\":\"B\",\"result\":{\"results\":[{\"title\":\"final\"}]}}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"C\",\"toolName\":\"dynamic_tool\",\"input\":[1,{\"nested\":true}]}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"tool-calls\"}}\n\n";

    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
        fn toolStart(_: *anyopaque, _: []const u8, _: []const u8, _: ?[]const u8, _: ?[]const u8) void {}
        fn providerResult(_: *anyopaque, _: types.ToolCall) void {}
    };

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    // The provider result callback makes the stream check the reply's
    // admission at each final result, an allocation of its own.
    var completion = try consumeSseStreamBounded(alloc, &reader, undefined, Noop.chunk, Noop.toolStart, null, null, null, null, null, null, Noop.providerResult, null, &cancel_flag, null, null, null, max_sse_aggregate_bytes, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(alloc, &completion);

    try std.testing.expectEqualStrings("hello", completion.content.?);
    try std.testing.expectEqual(@as(usize, 3), completion.tool_calls.len);
    try std.testing.expectEqualStrings(
        "{\"line_end\":2,\"path\":\"alpha.txt\"}",
        completion.tool_calls[0].arguments_json,
    );
    try std.testing.expectEqualStrings("A", completion.tool_calls[0].provisional_id.?);
    try std.testing.expectEqualStrings("{\"results\":[{\"title\":\"final\"}]}", completion.tool_calls[1].provider_result.?);
    try std.testing.expectEqualStrings("[1,{\"nested\":true}]", completion.tool_calls[2].arguments_json);
    try std.testing.expectEqual(
        types.AuthoritativeToolAdmission.admitted,
        types.authoritativeToolAdmission(completion),
    );
}

test "plain text after a provider search keeps its position across allocation failures" {
    const Check = struct {
        fn run(alloc: std.mem.Allocator) !void {
            const payload =
                "data: {\"type\":\"tool-call\",\"toolCallId\":\"s\",\"toolName\":\"exa_search\",\"input\":{},\"providerExecuted\":true}\n\n" ++
                "data: {\"type\":\"tool-result\",\"toolCallId\":\"s\",\"result\":{\"results\":[]}}\n\n" ++
                "data: {\"type\":\"text-delta\",\"id\":\"t\",\"delta\":\"Reading.\"}\n\n" ++
                "data: {\"type\":\"tool-call\",\"toolCallId\":\"r\",\"toolName\":\"read_file\",\"input\":{}}\n\n" ++
                "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"tool-calls\"}}\n\n";
            var reader = std.Io.Reader.fixed(payload);
            var cancelled = std.atomic.Value(bool).init(false);
            var completion = try consumeGatewaySseStream(alloc, &reader, undefined, chunk, null, null, null, null, null, null, &cancelled, null, .{}, null, null, .{});
            defer deinitGatewayCompletion(alloc, &completion);
            try std.testing.expectEqualStrings(
                \\[{"type":"tool-call","toolCallId":"s"},{"type":"text","offset":0,"length":8},{"type":"tool-call","toolCallId":"r"}]
            , completion.provider_state_json orelse return error.TestExpectedProviderReplay);
        }

        fn chunk(_: *anyopaque, _: []const u8) void {}
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Check.run, .{});
}

test "consumeSseStream frees all response state across allocation failures" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkConsumeSseAllocationFailures,
        .{},
    );
}

test "consumeSseStream frees streamed state on cancellation after a start" {
    const payload =
        "data: {\"type\":\"tool-input-start\",\"id\":\"cancelled\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"cancelled\",\"delta\":\"{\\\"path\\\":\\\"never-read\\\"}\"}\n\n";

    const Capture = struct {
        cancel_flag: *std.atomic.Value(bool),

        fn chunk(_: *anyopaque, _: []const u8) void {}

        fn toolStart(ctx: *anyopaque, _: []const u8, _: []const u8, _: ?[]const u8, _: ?[]const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.cancel_flag.store(true, .seq_cst);
        }
    };

    var cancel_flag = std.atomic.Value(bool).init(false);
    var capture = Capture{ .cancel_flag = &cancel_flag };
    var reader = std.Io.Reader.fixed(payload);
    var completion = try consumeGatewaySseStream(
        std.testing.allocator,
        &reader,
        &capture,
        Capture.chunk,
        Capture.toolStart,
        null,
        null,
        null,
        null,
        null,
        &cancel_flag,
        null,
        .{},
        null,
        null,
        .{},
    );
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqual(@as(usize, 0), completion.tool_calls.len);
    try std.testing.expect(completion.finish_reason == null);
}

test "consumeSseStream frees streamed state on read failure" {
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };

    const payload = "data: {\"type\":\"tool-input-start\",\"id\":\"failed\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"failed\",\"delta\":\"{\\\"path\\\":\\\"partial\\\"}\"}\n\n";
    var reader = std.Io.Reader.failing;
    reader.buffer = @constCast(payload);
    reader.end = payload.len;
    var cancel_flag = std.atomic.Value(bool).init(false);
    try std.testing.expectError(
        error.ReadFailed,
        consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{}),
    );
}

test "consumeSseStream frees unfinished streamed state at EOF" {
    const payload =
        "data: {\"type\":\"tool-input-start\",\"id\":\"unfinished\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"unfinished\",\"delta\":\"{\\\"path\\\":\\\"partial\\\"}\"}\n\n";
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    var completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqual(@as(usize, 0), completion.tool_calls.len);
    try std.testing.expect(completion.finish_reason == null);
}

test "consumeSseStream preview failure is metadata-only and non-fatal" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "preview-failure.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "sse");
    test_force_sse_preview_failure = true;
    defer test_force_sse_preview_failure = false;

    const payload =
        "data: {\"type\":\"text-delta\",\"id\":\"text\",\"delta\":\"FX_PREVIEW_VALUE_SENTINEL\"}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n\n";
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };
    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    var completion = try consumeGatewaySseStream(alloc, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(alloc, &completion);
    debug_trace.shutdown();

    try std.testing.expectEqualStrings("FX_PREVIEW_VALUE_SENTINEL", completion.content.?);
    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, trace, "preview=<preview-error>"));
    try std.testing.expect(std.mem.find(u8, trace, "FX_PREVIEW_VALUE_SENTINEL") == null);
}

test "consumeSseStream unfiltered trace excludes all payload keys and values" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "unfiltered-sse-privacy.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);

    const payload =
        "data: {\"type\":\"FX_UNKNOWN_TYPE_SENTINEL\",\"FX_DYNAMIC_KEY_SENTINEL\":\"FX_UNKNOWN_VALUE_SENTINEL\"}\n\n" ++
        "data: {\"type\":\"text-delta\",\"id\":\"text\",\"delta\":\"FX_MODEL_TEXT_SENTINEL\"}\n\n" ++
        "data: {\"type\":\"tool-input-start\",\"id\":\"safe_call\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"tool-input-start\",\"id\":\"safe_call\",\"toolName\":\"grep_files\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"safe_call\",\"delta\":\"{\\\"FX_ARGUMENT_KEY_SENTINEL\\\":\\\"FX_PATH_VALUE_SENTINEL\\\"}\"}\n\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"safe_call\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"safe_call\",\"delta\":\"FX_LATE_PREFIX_SENTINEL\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"safe_call\",\"toolName\":\"read_file\",\"input\":{\"FX_FINAL_KEY_SENTINEL\":\"FX_FINAL_VALUE_SENTINEL\"},\"providerExecuted\":true}\n\n" ++
        "data: {\"type\":\"tool-result\",\"toolCallId\":\"safe_call\",\"result\":{\"FX_RESULT_KEY_SENTINEL\":\"FX_RESULT_VALUE_SENTINEL\"}}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"tool-calls\"}}\n\n";

    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };
    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    var completion = try consumeGatewaySseStream(alloc, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer deinitGatewayCompletion(alloc, &completion);
    debug_trace.shutdown();

    try std.testing.expectEqualStrings("FX_MODEL_TEXT_SENTINEL", completion.content.?);
    try std.testing.expectEqual(
        types.AuthoritativeToolAdmission.admitted,
        types.authoritativeToolAdmission(completion),
    );

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    inline for (.{
        "event type=unknown",
        "event type=text-delta",
        "event type=tool-input-start",
        "event type=tool-input-delta",
        "event type=tool-input-end",
        "event type=tool-call",
        "event type=tool-result",
        "event type=finish",
        "reason=conflicting_start",
        "reason=unmatched_or_late_delta",
    }) |metadata| {
        errdefer std.debug.print("failed case: {s}\n", .{metadata});
        try std.testing.expect(std.mem.find(u8, trace, metadata) != null);
    }
    inline for (.{
        "FX_UNKNOWN_TYPE_SENTINEL",
        "FX_DYNAMIC_KEY_SENTINEL",
        "FX_UNKNOWN_VALUE_SENTINEL",
        "FX_MODEL_TEXT_SENTINEL",
        "FX_ARGUMENT_KEY_SENTINEL",
        "FX_PATH_VALUE_SENTINEL",
        "FX_LATE_PREFIX_SENTINEL",
        "FX_FINAL_KEY_SENTINEL",
        "FX_FINAL_VALUE_SENTINEL",
        "FX_RESULT_KEY_SENTINEL",
        "FX_RESULT_VALUE_SENTINEL",
    }) |sentinel| {
        errdefer std.debug.print("failed case: {s}\n", .{sentinel});
        try std.testing.expect(std.mem.find(u8, trace, sentinel) == null);
    }
}

test "consumeSseStream preserves partial content without finish proof at EOF" {
    const payload =
        "data: {\"type\":\"text-delta\",\"id\":\"t1\",\"delta\":\"Hola\"}\n" ++
        "\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);

    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };

    const completion = try consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{});
    defer if (completion.content) |content| std.testing.allocator.free(content);

    try std.testing.expectEqualStrings("Hola", completion.content.?);
    try std.testing.expect(completion.finish_reason == null);
}

const BoundedProbeStage = enum {
    request_open,
    dns,
    connect,
    tls,
    send,
    response_head,
    response_body,
    retry_sleep,
};

const BoundedProbeMode = enum {
    success,
    wait,
    success_and_cancel,
    wait_and_mark_cancel_when_task_is_cancelled,
};

const BoundedProbe = struct {
    alloc: std.mem.Allocator,
    cancel_flag: *std.atomic.Value(bool),
    mode: BoundedProbeMode,
    stage: BoundedProbeStage = .request_open,
    request_starts: usize = 0,
    active_tasks: usize = 0,
    network_opens: usize = 0,
    reached_stage: ?BoundedProbeStage = null,
    entered: std.Io.Event = .unset,
    never_set: std.Io.Event = .unset,
    /// The reply's finish confirmed a $0.012 debit.
    confirmed_price: bool = false,

    fn run(self: *@This()) anyerror!StreamResult {
        self.request_starts += 1;
        self.active_tasks += 1;
        defer self.active_tasks -= 1;
        self.network_opens += 1;
        self.reached_stage = self.stage;
        const zio = io_mod.getIo();
        self.entered.set(zio);
        const hold_limit: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } };

        switch (self.mode) {
            .success => return self.successResult(),
            .wait => {
                self.never_set.waitTimeout(zio, hold_limit) catch |err| switch (err) {
                    error.Timeout => return error.TestRequestDidNotBlock,
                    error.Canceled => return error.Canceled,
                };
                return error.TestRequestDidNotBlock;
            },
            .success_and_cancel => {
                self.cancel_flag.store(true, .seq_cst);
                return self.successResult();
            },
            .wait_and_mark_cancel_when_task_is_cancelled => {
                self.never_set.waitTimeout(zio, hold_limit) catch |err| switch (err) {
                    error.Timeout => return error.TestRequestDidNotBlock,
                    error.Canceled => {
                        self.cancel_flag.store(true, .seq_cst);
                        return error.Canceled;
                    },
                };
                return error.TestRequestDidNotBlock;
            },
        }
    }

    fn successResult(self: *@This()) !StreamResult {
        const content = try self.alloc.dupe(u8, "ok");
        errdefer self.alloc.free(content);
        var result: StreamResult = .{
            .status = .ok,
            .completion = .{
                .content = content,
                .provider_state_json = try self.alloc.dupe(u8, "[]"),
                .finish_reason = .stop,
            },
        };
        if (self.confirmed_price) {
            errdefer self.alloc.free(result.completion.provider_state_json.?);
            const debit = try session_usage.parseDecimal("0.012");
            result.completion.generation_id = try self.alloc.dupe(u8, charge_generation_id);
            result.completion.price = .{ .reported = .{ .unit = .usd, .value = debit } };
        }
        return result;
    }
};

fn testAwakeDeadlineAfter(milliseconds: i64) std.Io.Clock.Timestamp {
    return std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = .awake,
        .raw = .fromMilliseconds(milliseconds),
    });
}

const LoopbackGatewayMode = enum {
    reset_on_accept,
    tls_handshake_stall,
    request_send_stall,
    response_head_stall,
    response_body_stall,
    response_body_delayed_success,
    response_body_progress,
    retry_once,
    retry_once_then_success,
    close_after_request_then_success,
    success,
    success_capture,
    model_catalog_success,
    private_model_catalog_success,
    keep_alive_reuse,
    keep_alive_close_after_response,
    keep_alive_truncated_head_on_reuse,
    keep_alive_head_stall_on_reuse,
    keep_alive_partial_head_reset_on_reuse,
    reset_mid_request,
    reset_after_head_read,
    truncated_chunked_sse,
    slow_terminal_chunk,
    never_terminating_body,
    priced_finish_open_body,
    malformed_sse_then_eof_chunk,
};

const LoopbackGatewayFixture = struct {
    io_backend: std.Io.Threaded = .init_single_threaded,
    server: std.Io.net.Server,
    mode: LoopbackGatewayMode,
    hold_ms: u64,
    thread: ?std.Thread = null,
    server_open: bool = true,
    accept_started: std.atomic.Value(bool) = .init(false),
    stopping: std.atomic.Value(bool) = .init(false),
    accepted: std.atomic.Value(bool) = .init(false),
    accepted_count: std.atomic.Value(usize) = .init(0),
    requests_served: std.atomic.Value(usize) = .init(0),
    reached_stage: std.atomic.Value(bool) = .init(false),
    request_headers: [16 * 1024]u8 = undefined,
    request_headers_len: std.atomic.Value(usize) = .init(0),
    failure: ?anyerror = null,

    fn init(mode: LoopbackGatewayMode, hold_ms: u64) !@This() {
        var fixture: @This() = .{
            .server = undefined,
            .mode = mode,
            .hold_ms = hold_ms,
        };
        var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        fixture.server = try address.listen(fixture.io(), .{ .reuse_address = true });
        return fixture;
    }

    fn start(self: *@This()) !void {
        std.debug.assert(self.thread == null);
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn deinit(self: *@This()) void {
        if (!self.server_open) return;

        self.stopping.store(true, .seq_cst);
        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
        }
        self.server.deinit(self.io());
        self.server_open = false;
    }

    fn port(self: *@This()) u16 {
        return self.server.socket.address.getPort();
    }

    fn io(self: *@This()) std.Io {
        return self.io_backend.io();
    }

    /// Accepts the next connection, or returns null once teardown starts.
    fn acceptNext(self: *@This(), zio: std.Io) testing_listener.AcceptError!?std.Io.net.Stream {
        return testing_listener.acceptUnlessStopping(&self.server, zio, &self.stopping);
    }

    fn waitForAcceptStart(self: *@This(), timeout_ms: u64) bool {
        return self.waitForSignal(&self.accept_started, timeout_ms);
    }

    /// Waits until the fixture reached its stage, for at most
    /// `test_open_wait_limit_ms`. Returns false when the request ended, the
    /// fixture stopped, or the limit passed first.
    fn waitForStageOrDone(self: *@This(), request_done: *std.atomic.Value(bool)) bool {
        var waited_ms: i64 = 0;
        while (!self.reached_stage.load(.seq_cst)) : (waited_ms += 1) {
            if (request_done.load(.seq_cst) or self.stopping.load(.seq_cst)) return false;
            if (waited_ms >= test_open_wait_limit_ms) return false;
            sleepBlocking(1);
        }
        return true;
    }

    fn waitForSignal(self: *@This(), signal: *std.atomic.Value(bool), timeout_ms: u64) bool {
        var remaining_ms = timeout_ms;
        while (remaining_ms > 0) : (remaining_ms -= 1) {
            if (signal.load(.seq_cst)) return true;
            if (self.stopping.load(.seq_cst)) return false;
            sleepBlocking(1);
        }
        return signal.load(.seq_cst);
    }

    fn sleepBlocking(milliseconds: u64) void {
        var sleep_io_backend: std.Io.Threaded = .init_single_threaded;
        sleep_io_backend.io().sleep(.fromMilliseconds(@intCast(milliseconds)), .real) catch {};
    }

    fn hold(self: *@This()) void {
        var remaining_ms = self.hold_ms;
        while (remaining_ms > 0 and !self.stopping.load(.seq_cst)) {
            const sleep_ms: u64 = @min(remaining_ms, 10);
            sleepBlocking(sleep_ms);
            remaining_ms -= sleep_ms;
        }
    }

    fn markStage(self: *@This()) void {
        self.reached_stage.store(true, .seq_cst);
    }

    fn captureRequestHeaders(self: *@This(), headers: []const u8) void {
        const len = @min(headers.len, self.request_headers.len);
        @memcpy(self.request_headers[0..len], headers[0..len]);
        self.request_headers_len.store(len, .seq_cst);
    }

    fn capturedHeaderValue(self: *@This(), name: []const u8) ?[]const u8 {
        const len = self.request_headers_len.load(.seq_cst);
        if (len == 0) return null;
        return rawHeaderValue(self.request_headers[0..len], name);
    }

    fn run(self: *@This()) void {
        self.runFallible() catch |err| {
            self.failure = err;
        };
    }

    fn runFallible(self: *@This()) !void {
        const zio = self.io();
        self.accept_started.store(true, .seq_cst);
        var stream = (try self.acceptNext(zio)) orelse return;
        defer stream.close(zio);
        if (self.stopping.load(.seq_cst)) return;
        self.accepted.store(true, .seq_cst);
        _ = self.accepted_count.fetchAdd(1, .seq_cst);

        switch (self.mode) {
            .reset_on_accept => {
                const reset_on_close: std.posix.linger = .{
                    .onoff = 1,
                    .linger = 0,
                };
                try std.posix.setsockopt(
                    stream.socket.handle,
                    std.posix.SOL.SOCKET,
                    std.posix.SO.LINGER,
                    std.mem.asBytes(&reset_on_close),
                );
                self.markStage();
            },
            .tls_handshake_stall => {
                self.markStage();
                self.hold();
            },
            .request_send_stall => {
                const receive_buffer: c_int = 1024;
                std.posix.setsockopt(
                    stream.socket.handle,
                    std.posix.SOL.SOCKET,
                    std.posix.SO.RCVBUF,
                    std.mem.asBytes(&receive_buffer),
                ) catch {};
                self.markStage();
                self.hold();
            },
            .response_head_stall => {
                try readLoopbackGatewayRequest(zio, stream, self);
                self.markStage();
                self.hold();
            },
            .response_body_stall => {
                try readLoopbackGatewayRequest(zio, stream, self);
                try writeLoopbackGatewayBytes(
                    zio,
                    stream,
                    "HTTP/1.1 200 OK\r\n" ++
                        "Content-Type: text/event-stream\r\n" ++
                        "Connection: close\r\n\r\n" ++
                        "data: {\"type\":\"text-delta\",\"id\":\"partial\",\"delta\":\"partial\"}\n\n",
                );
                self.markStage();
                self.hold();
            },
            .response_body_delayed_success => {
                try readLoopbackGatewayRequest(zio, stream, self);
                try writeLoopbackGatewayBytes(
                    zio,
                    stream,
                    "HTTP/1.1 200 OK\r\n" ++
                        "Content-Type: text/event-stream\r\n" ++
                        "Connection: close\r\n\r\n",
                );
                self.markStage();
                self.hold();
                try writeLoopbackGatewayBytes(
                    zio,
                    stream,
                    "data: {\"type\":\"text-delta\",\"id\":\"answer\",\"delta\":\"ok\"}\n\n" ++
                        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n\n",
                );
            },
            .response_body_progress => {
                try readLoopbackGatewayRequest(zio, stream, self);
                try writeLoopbackGatewayBytes(
                    zio,
                    stream,
                    "HTTP/1.1 200 OK\r\n" ++
                        "Content-Type: text/event-stream\r\n" ++
                        "Connection: close\r\n\r\n",
                );
                self.markStage();
                for (0..30) |_| {
                    if (self.stopping.load(.seq_cst)) return;
                    writeLoopbackGatewayBytes(zio, stream, ": progress\n\n") catch return;
                    sleepBlocking(20);
                }
                self.hold();
            },
            .retry_once => {
                try readLoopbackGatewayRequest(zio, stream, self);
                self.markStage();
                try writeLoopbackGatewayBytes(
                    zio,
                    stream,
                    "HTTP/1.1 503 Service Unavailable\r\n" ++
                        "Content-Length: 0\r\n" ++
                        "Connection: close\r\n\r\n",
                );
            },
            .retry_once_then_success => {
                try readLoopbackGatewayRequest(zio, stream, self);
                self.markStage();
                try writeLoopbackGatewayBytes(
                    zio,
                    stream,
                    "HTTP/1.1 503 Service Unavailable\r\n" ++
                        "Content-Length: 0\r\n" ++
                        "Connection: close\r\n\r\n",
                );

                var recovered_stream = (try self.acceptNext(zio)) orelse return;
                defer recovered_stream.close(zio);
                _ = self.accepted_count.fetchAdd(1, .seq_cst);
                try readLoopbackGatewayRequest(zio, recovered_stream, self);
                try writeLoopbackGatewayBytes(
                    zio,
                    recovered_stream,
                    "HTTP/1.1 200 OK\r\n" ++
                        "Content-Type: text/event-stream\r\n" ++
                        "Connection: close\r\n\r\n" ++
                        "data: {\"type\":\"text-delta\",\"id\":\"answer\",\"delta\":\"ok\"}\n\n" ++
                        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n\n",
                );
            },
            .close_after_request_then_success => {
                // Read the request, then close the fresh connection before any response byte: the client resends a
                // retryable failure, and the next connection answers.
                try readLoopbackGatewayRequest(zio, stream, self);
                self.markStage();
                stream.shutdown(zio, .both) catch {};
                var recovered_stream = (try self.acceptNext(zio)) orelse return;
                defer recovered_stream.close(zio);
                _ = self.accepted_count.fetchAdd(1, .seq_cst);
                try readLoopbackGatewayRequest(zio, recovered_stream, self);
                try writeLoopbackGatewayBytes(
                    zio,
                    recovered_stream,
                    "HTTP/1.1 200 OK\r\n" ++
                        "Content-Type: text/event-stream\r\n" ++
                        "Connection: close\r\n\r\n" ++
                        "data: {\"type\":\"text-delta\",\"id\":\"answer\",\"delta\":\"ok\"}\n\n" ++
                        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n\n",
                );
            },
            .success => {
                self.markStage();
                try writeLoopbackGatewayBytes(
                    zio,
                    stream,
                    "HTTP/1.1 200 OK\r\n" ++
                        "Content-Type: text/event-stream\r\n" ++
                        "Connection: close\r\n\r\n" ++
                        "data: {\"type\":\"text-delta\",\"id\":\"answer\",\"delta\":\"ok\"}\n\n" ++
                        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n\n",
                );
                self.hold();
            },
            .success_capture => {
                try readLoopbackGatewayRequest(zio, stream, self);
                self.markStage();
                try writeLoopbackGatewayBytes(
                    zio,
                    stream,
                    "HTTP/1.1 200 OK\r\n" ++
                        "Content-Type: text/event-stream\r\n" ++
                        "Connection: close\r\n\r\n" ++
                        "data: {\"type\":\"text-delta\",\"id\":\"answer\",\"delta\":\"ok\"}\n\n" ++
                        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n\n",
                );
            },
            .model_catalog_success => {
                try readLoopbackGatewayRequest(zio, stream, self);
                self.markStage();
                try writeLoopbackGatewayBytes(
                    zio,
                    stream,
                    "HTTP/1.1 200 OK\r\n" ++
                        "Content-Type: application/json\r\n" ++
                        "Connection: close\r\n\r\n" ++
                        loopback_model_catalog_json,
                );
            },
            .private_model_catalog_success => {
                try readLoopbackGatewayRequest(zio, stream, self);
                self.markStage();
                try writeLoopbackGatewayBytes(
                    zio,
                    stream,
                    "HTTP/1.1 200 OK\r\n" ++
                        "Content-Type: application/json\r\n" ++
                        "Connection: close\r\n\r\n" ++
                        loopback_private_model_catalog_json,
                );
            },
            .keep_alive_reuse => {
                self.markStage();
                self.serveKeepAliveLoop(zio, stream);
            },
            .keep_alive_close_after_response => {
                self.markStage();
                // Serve once, then drop the connection without a
                // Connection: close header, simulating an edge idle timeout:
                // the client pools the dead connection and discovers it on
                // the next borrow.
                self.serveKeepAliveOnce(zio, stream);
                stream.shutdown(zio, .both) catch {};
                var recovered = (try self.acceptNext(zio)) orelse return;
                defer recovered.close(zio);
                _ = self.accepted_count.fetchAdd(1, .seq_cst);
                self.serveKeepAliveOnce(zio, recovered);
            },
            .keep_alive_truncated_head_on_reuse => {
                self.markStage();
                var socket_buffer: [4096]u8 = undefined;
                var reader = stream.reader(zio, &socket_buffer);
                try readKeepAliveRequest(&reader.interface);
                _ = self.requests_served.fetchAdd(1, .seq_cst);
                try writeKeepAliveResponse(zio, stream);
                // Start answering the next request on the pooled connection,
                // then go away. The server read that request, so resending it
                // could run it twice, and the client must report the failure.
                try readKeepAliveRequest(&reader.interface);
                _ = self.requests_served.fetchAdd(1, .seq_cst);
                try writeLoopbackGatewayBytes(zio, stream, "HTTP/1.1 200 OK\r\n");
                stream.shutdown(zio, .both) catch {};
                // A wrongful resend would connect here and succeed.
                var resent = (try self.acceptUnexpected(zio)) orelse return;
                defer resent.close(zio);
                self.serveKeepAliveOnce(zio, resent);
            },
            .keep_alive_head_stall_on_reuse => {
                self.markStage();
                var socket_buffer: [4096]u8 = undefined;
                var reader = stream.reader(zio, &socket_buffer);
                try readKeepAliveRequest(&reader.interface);
                _ = self.requests_served.fetchAdd(1, .seq_cst);
                try writeKeepAliveResponse(zio, stream);
                // Read the next request on the pooled connection and never
                // answer it. A resend after the caller's deadline would
                // connect here.
                try readKeepAliveRequest(&reader.interface);
                _ = self.requests_served.fetchAdd(1, .seq_cst);
                var resent = (try self.acceptUnexpected(zio)) orelse return;
                resent.close(zio);
            },
            .keep_alive_partial_head_reset_on_reuse => {
                self.markStage();
                var socket_buffer: [4096]u8 = undefined;
                var reader = stream.reader(zio, &socket_buffer);
                try readKeepAliveRequest(&reader.interface);
                _ = self.requests_served.fetchAdd(1, .seq_cst);
                try writeKeepAliveResponse(zio, stream);
                // Start answering the next request on the pooled connection,
                // give the client time to read those bytes, then reset it.
                try readKeepAliveRequest(&reader.interface);
                _ = self.requests_served.fetchAdd(1, .seq_cst);
                try writeLoopbackGatewayBytes(zio, stream, "HTTP/1.1 200 OK\r\n");
                sleepBlocking(300);
                const rst: std.posix.linger = .{ .onoff = 1, .linger = 0 };
                try std.posix.setsockopt(
                    stream.socket.handle,
                    std.posix.SOL.SOCKET,
                    std.posix.SO.LINGER,
                    std.mem.asBytes(&rst),
                );
                // Returning closes the connection, which now sends a reset.
            },
            .reset_mid_request => {
                // Read one byte, then RST: the client fails mid-send or at
                // head read; either way the connection must not be pooled.
                var one: [1]u8 = undefined;
                var reader = stream.reader(zio, &one);
                _ = reader.interface.takeByte() catch {};
                const rst: std.posix.linger = .{ .onoff = 1, .linger = 0 };
                try std.posix.setsockopt(
                    stream.socket.handle,
                    std.posix.SOL.SOCKET,
                    std.posix.SO.LINGER,
                    std.mem.asBytes(&rst),
                );
                self.markStage();
            },
            .reset_after_head_read => {
                // Read only the request head, wait for the client to block
                // mid-body against full kernel buffers, then RST: the client
                // fails inside the send path, and the connection must never
                // reach the pool.
                var socket_buffer: [4096]u8 = undefined;
                var reader = stream.reader(zio, &socket_buffer);
                var header_buf: [512]u8 = undefined;
                var header_len: usize = 0;
                while (header_len < header_buf.len) {
                    header_buf[header_len] = reader.interface.takeByte() catch break;
                    header_len += 1;
                    if (std.mem.endsWith(u8, header_buf[0..header_len], "\r\n\r\n")) break;
                }
                sleepBlocking(200);
                const rst: std.posix.linger = .{ .onoff = 1, .linger = 0 };
                try std.posix.setsockopt(
                    stream.socket.handle,
                    std.posix.SOL.SOCKET,
                    std.posix.SO.LINGER,
                    std.mem.asBytes(&rst),
                );
                self.markStage();
            },
            .truncated_chunked_sse => {
                try readLoopbackGatewayRequest(zio, stream, self);
                try writeLoopbackGatewayBytes(
                    zio,
                    stream,
                    "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n20\r\ndata: {\"a\":",
                );
            },
            .slow_terminal_chunk => {
                try readLoopbackGatewayRequest(zio, stream, self);
                self.markStage();
                var frame_buf: [512]u8 = undefined;
                const partial = try std.mem.print(
                    &frame_buf,
                    "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n{x}\r\n{s}\r\n",
                    .{ keep_alive_sse_payload.len, keep_alive_sse_payload },
                );
                try writeLoopbackGatewayBytes(zio, stream, partial);
                self.hold();
                try writeLoopbackGatewayBytes(zio, stream, "0\r\n\r\n");
            },
            .never_terminating_body, .priced_finish_open_body => {
                try readLoopbackGatewayRequest(zio, stream, self);
                self.markStage();
                const payload = if (self.mode == .priced_finish_open_body) priced_sse_payload else keep_alive_sse_payload;
                var frame_buf: [1024]u8 = undefined;
                const partial = try std.mem.print(
                    &frame_buf,
                    "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n{x}\r\n{s}\r\n",
                    .{ payload.len, payload },
                );
                try writeLoopbackGatewayBytes(zio, stream, partial);
                // The terminal chunk never comes; keep the body open with
                // one-byte chunks until teardown.
                while (!self.stopping.load(.seq_cst)) {
                    writeLoopbackGatewayBytes(zio, stream, "1\r\n:\r\n") catch return;
                    sleepBlocking(50);
                }
            },
            .malformed_sse_then_eof_chunk => {
                try readLoopbackGatewayRequest(zio, stream, self);
                self.markStage();
                const bad = "data: {bad\n\ndata: tail\n\n";
                var frame_buf: [256]u8 = undefined;
                const resp = try std.mem.print(
                    &frame_buf,
                    "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\n\r\n{s}",
                    .{ bad.len, bad },
                );
                try writeLoopbackGatewayBytes(zio, stream, resp);
                var second = (try self.acceptNext(zio)) orelse return;
                defer second.close(zio);
                _ = self.accepted_count.fetchAdd(1, .seq_cst);
                self.serveKeepAliveOnce(zio, second);
            },
        }
    }

    fn serveKeepAliveLoop(self: *@This(), zio: std.Io, stream: std.Io.net.Stream) void {
        var socket_buffer: [4096]u8 = undefined;
        var reader = stream.reader(zio, &socket_buffer);
        while (!self.stopping.load(.seq_cst)) {
            readKeepAliveRequest(&reader.interface) catch return;
            _ = self.requests_served.fetchAdd(1, .seq_cst);
            writeKeepAliveResponse(zio, stream) catch return;
        }
    }

    /// Accepts and counts a connection the client should never open. Returns
    /// null when teardown starts first.
    fn acceptUnexpected(self: *@This(), zio: std.Io) !?std.Io.net.Stream {
        var extra = (try self.acceptNext(zio)) orelse return null;
        if (self.stopping.load(.seq_cst)) {
            extra.close(zio);
            return null;
        }
        _ = self.accepted_count.fetchAdd(1, .seq_cst);
        return extra;
    }

    fn serveKeepAliveOnce(self: *@This(), zio: std.Io, stream: std.Io.net.Stream) void {
        var socket_buffer: [4096]u8 = undefined;
        var reader = stream.reader(zio, &socket_buffer);
        readKeepAliveRequest(&reader.interface) catch return;
        _ = self.requests_served.fetchAdd(1, .seq_cst);
        writeKeepAliveResponse(zio, stream) catch return;
    }
};

const loopback_model_catalog_json =
    "{\"data\":[{\"id\":\"openai/gpt-5\",\"type\":\"language\",\"tags\":[\"reasoning\",\"tool-use\",\"vision\",\"file-input\",\"web-search\",\"explicit-caching\",\"implicit-caching\"],\"context_window\":256000,\"max_tokens\":32000},{\"id\":\"anthropic/claude-opus-4\",\"type\":\"language\",\"tags\":[\"tool-use\"],\"context_window\":200000},{\"id\":\"anthropic/claude-sonnet-4\",\"type\":\"language\",\"tags\":[\"tool-use\"],\"context_window\":200000}]}";

const loopback_private_model_catalog_json =
    "{\"data\":[{\"id\":\"openai/gpt-5\",\"type\":\"language\",\"tags\":[\"reasoning\",\"tool-use\",\"vision\",\"file-input\",\"web-search\",\"explicit-caching\",\"implicit-caching\"],\"context_window\":256000,\"max_tokens\":32000},{\"id\":\"anthropic/claude-opus-4\",\"type\":\"language\",\"tags\":[\"tool-use\"],\"context_window\":200000},{\"id\":\"anthropic/claude-sonnet-4\",\"type\":\"language\",\"tags\":[\"tool-use\"],\"context_window\":200000},{\"id\":\"private/blue-hornbill\",\"type\":\"language\",\"tags\":[\"tool-use\"],\"context_window\":200000}]}";

pub const TestModelCatalogFixture = struct {
    fixture: LoopbackGatewayFixture,

    pub fn init() !@This() {
        return .{ .fixture = try LoopbackGatewayFixture.init(.model_catalog_success, 0) };
    }

    pub fn initPrivate() !@This() {
        return .{ .fixture = try LoopbackGatewayFixture.init(.private_model_catalog_success, 0) };
    }

    pub fn start(self: *@This()) !void {
        try self.fixture.start();
    }

    pub fn deinit(self: *@This()) void {
        self.fixture.deinit();
    }

    pub fn port(self: *@This()) u16 {
        return self.fixture.port();
    }

    pub fn waitForAcceptStart(self: *@This(), timeout_ms: u64) bool {
        return self.fixture.waitForAcceptStart(timeout_ms);
    }

    pub fn failure(self: *@This()) ?anyerror {
        return self.fixture.failure;
    }

    pub fn capturedHeaderValue(self: *@This(), name: []const u8) ?[]const u8 {
        return self.fixture.capturedHeaderValue(name);
    }
};

const RequestOpenProbe = struct {
    attempts: usize = 0,
    tls_failure_attempt: ?usize = null,
    delays_ms: [3]i64 = .{ 0, 0, 0 },
    keep_alive_seen: ?bool = null,

    fn requestOpenOverride(self: *@This()) RequestOpenOverride {
        return .{ .ctx = @ptrCast(self), .run = open };
    }

    fn open(
        raw_ctx: *anyopaque,
        client: *std.http.Client,
        method: std.http.Method,
        uri: std.Uri,
        options: std.http.Client.RequestOptions,
    ) anyerror!std.http.Client.Request {
        const self: *@This() = @ptrCast(@alignCast(raw_ctx));
        const attempt_index = self.attempts;
        self.attempts += 1;
        self.keep_alive_seen = options.keep_alive;
        if (attempt_index < self.delays_ms.len) {
            const delay_ms = self.delays_ms[attempt_index];
            if (delay_ms > 0) {
                try io_mod.getIo().sleep(.fromMilliseconds(delay_ms), .awake);
            }
        }
        if (self.tls_failure_attempt == attempt_index) {
            return error.TlsInitializationFailed;
        }
        return client.request(method, uri, options);
    }
};

const ConnectionSetupHarness = struct {
    fixture: LoopbackGatewayFixture,
    url: []u8,

    fn init(mode: LoopbackGatewayMode, use_tls: bool) !ConnectionSetupHarness {
        var fixture = try LoopbackGatewayFixture.init(mode, 500);
        errdefer fixture.deinit();
        const url = try std.testing.allocator.print(
            "{s}://127.0.0.1:{d}/chat",
            .{ if (use_tls) "https" else "http", fixture.port() },
        );
        return .{ .fixture = fixture, .url = url };
    }

    fn start(self: *@This()) !void {
        try self.fixture.start();
        if (!self.fixture.waitForAcceptStart(5000)) return error.TestFixtureDidNotStart;
    }

    fn deinit(self: *@This()) void {
        self.fixture.deinit();
        std.testing.allocator.free(self.url);
    }
};

fn discardConnectionSetupTestChunk(_: *anyopaque, _: []const u8) void {}

test "direct gateway request-open cancellation interrupts real TLS setup" {
    var harness = try ConnectionSetupHarness.init(.tls_handshake_stall, true);
    defer harness.deinit();
    try harness.start();

    var cancel_flag = std.atomic.Value(bool).init(false);
    var request_done = std.atomic.Value(bool).init(false);
    const Cancel = struct {
        fn run(
            fixture: *LoopbackGatewayFixture,
            flag: *std.atomic.Value(bool),
            done: *std.atomic.Value(bool),
        ) void {
            if (!fixture.waitForStageOrDone(done)) return;
            LoopbackGatewayFixture.sleepBlocking(30);
            if (!done.load(.seq_cst)) flag.store(true, .seq_cst);
        }
    };
    const cancel_thread = try std.Thread.spawn(.{}, Cancel.run, .{
        &harness.fixture,
        &cancel_flag,
        &request_done,
    });
    defer {
        request_done.store(true, .seq_cst);
        cancel_thread.join();
    }

    var callback_ctx: u8 = 0;
    const started = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    const result = streamGatewayCompletionCoreWithOptions(
        std.testing.allocator,
        .{
            .api_key = "test-key",
            .model = "test/model",
            .retry_count = 1,
            .chat_url = harness.url,
            .payload = "{}",
        },
        @ptrCast(&callback_ctx),
        discardConnectionSetupTestChunk,
        null,
        &cancel_flag,
        null,
        false,
        .{ .setup_timing = .{ .timeout_ms = 1000 } },
    );
    const elapsed_ms = started.durationTo(
        std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake),
    ).raw.toMilliseconds();

    try std.testing.expectError(error.Cancelled, result);
    try std.testing.expect(elapsed_ms < 500);
    // The request walked away, and its job stops the TLS setup the server
    // still stalls, so none is left holding the connection.
    try waitForOwnClientOpenJobs();
    harness.fixture.deinit();
    if (harness.fixture.failure) |err| return err;
}

test "direct gateway request-open deadline interrupts real TLS setup" {
    var harness = try ConnectionSetupHarness.init(.tls_handshake_stall, true);
    defer harness.deinit();
    try harness.start();

    var delivery = DeliveryCertainty.init();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var callback_ctx: u8 = 0;
    const started = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    const result = streamGatewayCompletionCoreWithOptions(
        std.testing.allocator,
        .{
            .api_key = "test-key",
            .model = "test/model",
            .retry_count = 1,
            .chat_url = harness.url,
            .payload = "{}",
            .delivery = &delivery,
        },
        @ptrCast(&callback_ctx),
        discardConnectionSetupTestChunk,
        null,
        &cancel_flag,
        null,
        false,
        .{ .setup_timing = .{ .timeout_ms = 80 } },
    );
    const elapsed_ms = started.durationTo(
        std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake),
    ).raw.toMilliseconds();

    try std.testing.expectError(error.ConnectionSetupTimedOut, result);
    try std.testing.expect(elapsed_ms < 400);
    try std.testing.expectEqual(DeliveryCertainty.State.definitely_unsent, delivery.load());
    try waitForOwnClientOpenJobs();
    harness.fixture.deinit();
    if (harness.fixture.failure) |err| return err;
}

test "TLS retry sleep consumes the original connection setup deadline" {
    var probe = RequestOpenProbe{ .tls_failure_attempt = 0 };
    var cancel_flag = std.atomic.Value(bool).init(false);
    var callback_ctx: u8 = 0;
    const result = streamGatewayCompletionCoreWithOptions(
        std.testing.allocator,
        .{
            .api_key = "test-key",
            .model = "test/model",
            .retry_count = 3,
            .chat_url = "http://127.0.0.1:1/chat",
            .payload = "{}",
        },
        @ptrCast(&callback_ctx),
        discardConnectionSetupTestChunk,
        null,
        &cancel_flag,
        null,
        false,
        .{
            .setup_timing = .{ .timeout_ms = 80 },
            .request_open_override = probe.requestOpenOverride(),
        },
    );

    try std.testing.expectError(error.ConnectionSetupTimedOut, result);
    try std.testing.expectEqual(@as(usize, 1), probe.attempts);
}

test "transport-owned TLS setup retries before send" {
    var harness = try ConnectionSetupHarness.init(.success, false);
    defer harness.deinit();
    try harness.start();

    var probe = RequestOpenProbe{ .tls_failure_attempt = 0 };
    var cancel_flag = std.atomic.Value(bool).init(false);
    var callback_ctx: u8 = 0;
    var result = try streamGatewayCompletionCoreWithOptions(
        std.testing.allocator,
        .{
            .api_key = "test-key",
            .model = "test/model",
            .retry_count = 2,
            .chat_url = harness.url,
            .payload = "{}",
        },
        @ptrCast(&callback_ctx),
        discardConnectionSetupTestChunk,
        null,
        &cancel_flag,
        null,
        false,
        .{
            .setup_timing = .{ .timeout_ms = 1000 },
            .request_open_override = probe.requestOpenOverride(),
        },
    );
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), probe.attempts);
    try std.testing.expectEqualStrings("ok", result.completion.content.?);
    harness.fixture.deinit();
    if (harness.fixture.failure) |err| return err;
}

test "shared pool requests keep-alive and never pools server-closed connections" {
    var harness = try ConnectionSetupHarness.init(.success, false);
    defer harness.deinit();
    try harness.start();

    var pool: http_pool.HttpPool = undefined;
    pool.init(std.testing.allocator);
    defer _ = pool.deinit();

    var probe = RequestOpenProbe{};
    var cancel_flag = std.atomic.Value(bool).init(false);
    var callback_ctx: u8 = 0;
    var result = try streamGatewayCompletionCoreWithOptions(
        std.testing.allocator,
        .{
            .api_key = "test-key",
            .model = "test/model",
            .retry_count = 1,
            .chat_url = harness.url,
            .payload = "{}",
            .shared_pool = &pool,
        },
        @ptrCast(&callback_ctx),
        discardConnectionSetupTestChunk,
        null,
        &cancel_flag,
        null,
        false,
        .{ .request_open_override = probe.requestOpenOverride() },
    );
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), probe.attempts);
    try std.testing.expectEqual(true, probe.keep_alive_seen orelse false);
    try std.testing.expectEqualStrings("ok", result.completion.content.?);
    // The fixture answers with Connection: close; the pool must not retain it.
    try std.testing.expectEqual(@as(usize, 0), pool.freeConnectionCount());
    harness.fixture.deinit();
    if (harness.fixture.failure) |err| return err;
}

test "unpooled requests keep close semantics" {
    var harness = try ConnectionSetupHarness.init(.success, false);
    defer harness.deinit();
    try harness.start();

    var probe = RequestOpenProbe{};
    var cancel_flag = std.atomic.Value(bool).init(false);
    var callback_ctx: u8 = 0;
    var result = try streamGatewayCompletionCoreWithOptions(
        std.testing.allocator,
        .{
            .api_key = "test-key",
            .model = "test/model",
            .retry_count = 1,
            .chat_url = harness.url,
            .payload = "{}",
        },
        @ptrCast(&callback_ctx),
        discardConnectionSetupTestChunk,
        null,
        &cancel_flag,
        null,
        false,
        .{ .request_open_override = probe.requestOpenOverride() },
    );
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), probe.attempts);
    try std.testing.expectEqual(false, probe.keep_alive_seen orelse true);
    try std.testing.expectEqualStrings("ok", result.completion.content.?);
    harness.fixture.deinit();
    if (harness.fixture.failure) |err| return err;
}

fn pooledLoopbackCall(pool: *http_pool.HttpPool, url: []const u8) anyerror!StreamResult {
    return pooledLoopbackCallWithKey(pool, url, "test-key");
}

fn pooledLoopbackCallWithKey(pool: *http_pool.HttpPool, url: []const u8, api_key: []const u8) anyerror!StreamResult {
    var cancel_flag = std.atomic.Value(bool).init(false);
    var callback_ctx: u8 = 0;
    return streamGatewayCompletionCoreWithOptions(
        std.testing.allocator,
        .{
            .api_key = api_key,
            .model = "test/model",
            .retry_count = 1,
            .chat_url = url,
            .payload = "{}",
            .shared_pool = pool,
        },
        @ptrCast(&callback_ctx),
        discardConnectionSetupTestChunk,
        null,
        &cancel_flag,
        null,
        false,
        .{},
    );
}

test "shared pool reuses one keep-alive connection across sequential requests" {
    var harness = try ConnectionSetupHarness.init(.keep_alive_reuse, false);
    defer harness.deinit();
    try harness.start();

    var pool: http_pool.HttpPool = undefined;
    pool.init(std.testing.allocator);
    defer _ = pool.deinit();

    var first = try pooledLoopbackCall(&pool, harness.url);
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("ok", first.completion.content.?);
    try std.testing.expectEqual(@as(usize, 1), pool.freeConnectionCount());

    var second = try pooledLoopbackCall(&pool, harness.url);
    defer second.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("ok", second.completion.content.?);

    // One accepted connection served both requests.
    try std.testing.expectEqual(@as(usize, 1), harness.fixture.accepted_count.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 2), harness.fixture.requests_served.load(.seq_cst));
    // Close the pooled connection before the fixture teardown so the serve
    // loop observes EOF and the fixture thread can join.
    _ = pool.deinit();
    harness.fixture.deinit();
    if (harness.fixture.failure) |err| return err;
}

test "a shared pool's kept connection waits idle with none of its request's key, and carries the next request" {
    const key = "SECRET_MARK_gateway_key";
    var harness = try ConnectionSetupHarness.init(.keep_alive_reuse, false);
    defer harness.deinit();
    try harness.start();

    var scan: testing_allocator.HeldScan = .{ .needle = key };
    var pool: http_pool.HttpPool = undefined;
    pool.init(scan.allocator());
    defer _ = pool.deinit();

    var first = try pooledLoopbackCallWithKey(&pool, harness.url, key);
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("ok", first.completion.content.?);
    try std.testing.expectEqual(@as(usize, 1), pool.freeConnectionCount());
    try std.testing.expectEqual(@as(usize, 0), scan.holding());

    var second = try pooledLoopbackCallWithKey(&pool, harness.url, key);
    defer second.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("ok", second.completion.content.?);
    try std.testing.expectEqual(@as(usize, 0), scan.holding());
    try std.testing.expectEqual(@as(usize, 1), harness.fixture.accepted_count.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 2), harness.fixture.requests_served.load(.seq_cst));
    // Close the pooled connection so the fixture thread can join.
    _ = pool.deinit();
    harness.fixture.deinit();
    if (harness.fixture.failure) |err| return err;
}

test "shared pool requests open with a current certificate clock" {
    var harness = try ConnectionSetupHarness.init(.keep_alive_reuse, false);
    defer harness.deinit();
    try harness.start();

    var pool: http_pool.HttpPool = undefined;
    pool.init(std.testing.allocator);
    defer _ = pool.deinit();
    // As though the CA bundle loaded long before this request.
    pool.client.now = std.Io.Timestamp.fromNanoseconds(1);
    const before = std.Io.Clock.real.now(pool.client.io);

    var result = try pooledLoopbackCall(&pool, harness.url);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("ok", result.completion.content.?);
    try std.testing.expect(pool.client.now.?.nanoseconds >= before.nanoseconds);

    // Close the pooled connection so the fixture thread can join.
    _ = pool.deinit();
    harness.fixture.deinit();
    if (harness.fixture.failure) |err| return err;
}

test "a pooled connection the server closed while idle is resent once on a fresh connection" {
    var harness = try ConnectionSetupHarness.init(.keep_alive_close_after_response, false);
    defer harness.deinit();
    try harness.start();

    var pool: http_pool.HttpPool = undefined;
    pool.init(std.testing.allocator);
    defer _ = pool.deinit();
    // Skip proactive poll eviction so this test deterministically covers the
    // in-flight FIN resend path; proactive eviction is tested in http_pool.zig.
    pool.skip_idle_probe_for_test = true;

    var first = try pooledLoopbackCall(&pool, harness.url);
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("ok", first.completion.content.?);
    try std.testing.expect(!first.completion.delivery_ambiguous);
    try std.testing.expectEqual(@as(usize, 1), pool.freeConnectionCount());

    // The server dropped the pooled connection after responding (idle-close).
    // The next request fails on it before any response byte, goes out again on
    // a fresh connection, and the caller sees only the answer.
    var second = try pooledLoopbackCall(&pool, harness.url);
    defer second.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("ok", second.completion.content.?);
    try std.testing.expect(second.completion.delivery_ambiguous);
    // Only the fresh connection is pooled; the dead one was destroyed.
    try std.testing.expectEqual(@as(usize, 1), pool.freeConnectionCount());
    try std.testing.expectEqual(@as(usize, 2), harness.fixture.accepted_count.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 2), harness.fixture.requests_served.load(.seq_cst));
    harness.fixture.deinit();
    if (harness.fixture.failure) |err| return err;
}

test "an attempt on a pooled connection the server closed while idle is withdrawn before its resend" {
    var harness = try ConnectionSetupHarness.init(.keep_alive_close_after_response, false);
    defer harness.deinit();
    try harness.start();

    var pool: http_pool.HttpPool = undefined;
    pool.init(std.testing.allocator);
    defer _ = pool.deinit();
    // Skip proactive poll eviction so this test deterministically exercises
    // delivery withdrawal when the FIN lands after the idle connection is taken.
    pool.skip_idle_probe_for_test = true;

    var first = try pooledLoopbackCall(&pool, harness.url);
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), pool.freeConnectionCount());
    // The server goes away: the pooled connection is dead, and the resend cannot connect.
    harness.fixture.deinit();

    var gate: TestDeliveryGate = .{};
    var delivery = gate.certainty();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var callback_ctx: u8 = 0;
    const result = streamGatewayCompletionCoreWithOptions(
        std.testing.allocator,
        .{
            .api_key = "test-key",
            .model = "test/model",
            .retry_count = 1,
            .chat_url = harness.url,
            .payload = "{}",
            .shared_pool = &pool,
            .delivery = &delivery,
        },
        @ptrCast(&callback_ctx),
        discardConnectionSetupTestChunk,
        null,
        &cancel_flag,
        null,
        false,
        .{},
    );
    if (result) |ok| {
        var owned = ok;
        owned.deinit(std.testing.allocator);
        return error.TestUnexpectedResult;
    } else |_| {}
    // The attempt on the dead connection sent its first byte, and the client judged that it never arrived; the
    // resend never got as far as its first byte.
    try std.testing.expectEqual(@as(usize, 1), gate.delivered);
    try std.testing.expectEqual(@as(usize, 1), gate.withdrawn);
    try std.testing.expectEqual(@as(usize, 0), gate.confirmed);
}

/// Test-only: counts what the client tells a request's delivery gate.
const TestDeliveryGate = struct {
    delivered: usize = 0,
    withdrawn: usize = 0,
    confirmed: usize = 0,

    fn certainty(self: *TestDeliveryGate) DeliveryCertainty {
        return .{ .gate = .{ .context = self, .may_send_fn = maySend, .withdraw_fn = withdraw, .confirm_fn = confirm } };
    }
    fn maySend(raw: *anyopaque) bool {
        const self: *TestDeliveryGate = @ptrCast(@alignCast(raw));
        self.delivered += 1;
        return true;
    }
    fn withdraw(raw: *anyopaque) void {
        const self: *TestDeliveryGate = @ptrCast(@alignCast(raw));
        self.withdrawn += 1;
    }
    fn confirm(raw: *anyopaque) void {
        const self: *TestDeliveryGate = @ptrCast(@alignCast(raw));
        self.confirmed += 1;
    }
};

/// Test-only: one unpooled transport-owned request to `url`, with its delivery gate.
fn gatedLoopbackCall(url: []const u8, delivery: *DeliveryCertainty, cancel_flag: *std.atomic.Value(bool), retry_count: u8) anyerror!StreamResult {
    var callback_ctx: u8 = 0;
    return streamGatewayCompletionCoreWithOptions(
        std.testing.allocator,
        .{
            .api_key = "test-key",
            .model = "test/model",
            .retry_count = retry_count,
            .chat_url = url,
            .payload = "{}",
            .delivery = delivery,
        },
        @ptrCast(&callback_ctx),
        discardConnectionSetupTestChunk,
        null,
        cancel_flag,
        null,
        false,
        .{},
    );
}

test "a request cancelled while it waits for its response head is neither withdrawn nor confirmed" {
    var fixture = try LoopbackGatewayFixture.init(.response_head_stall, 5000);
    defer fixture.deinit();
    try fixture.start();
    try std.testing.expect(fixture.waitForAcceptStart(5000));
    const url = try std.testing.allocator.print("http://127.0.0.1:{d}/chat", .{fixture.port()});
    defer std.testing.allocator.free(url);

    var gate: TestDeliveryGate = .{};
    var delivery = gate.certainty();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request_done = std.atomic.Value(bool).init(false);
    // The server has read the whole request and never answers; the person exits while fx waits.
    const Cancel = struct {
        fn run(server: *LoopbackGatewayFixture, flag: *std.atomic.Value(bool), done: *std.atomic.Value(bool)) void {
            if (!server.waitForStageOrDone(done)) return;
            flag.store(true, .seq_cst);
        }
    };
    const cancel_thread = try std.Thread.spawn(.{}, Cancel.run, .{ &fixture, &cancel_flag, &request_done });
    defer {
        request_done.store(true, .seq_cst);
        cancel_thread.join();
    }
    try std.testing.expectError(error.Cancelled, gatedLoopbackCall(url, &delivery, &cancel_flag, 1));
    try std.testing.expect(fixture.reached_stage.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), gate.delivered);
    try std.testing.expectEqual(@as(usize, 0), gate.withdrawn);
    try std.testing.expectEqual(@as(usize, 0), gate.confirmed);
}

test "a 503 the transport sends again confirms each attempt and gives nothing back" {
    var harness = try ConnectionSetupHarness.init(.retry_once_then_success, false);
    defer harness.deinit();
    try harness.start();

    var gate: TestDeliveryGate = .{};
    var delivery = gate.certainty();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var result = try gatedLoopbackCall(harness.url, &delivery, &cancel_flag, 2);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("ok", result.completion.content.?);
    try std.testing.expectEqual(@as(usize, 2), gate.delivered);
    try std.testing.expectEqual(@as(usize, 0), gate.withdrawn);
    try std.testing.expectEqual(@as(usize, 2), gate.confirmed);
    harness.fixture.deinit();
    if (harness.fixture.failure) |err| return err;
}

test "a retryable failure before any response byte is sent again and gives nothing back" {
    var harness = try ConnectionSetupHarness.init(.close_after_request_then_success, false);
    defer harness.deinit();
    try harness.start();

    var gate: TestDeliveryGate = .{};
    var delivery = gate.certainty();
    var cancel_flag = std.atomic.Value(bool).init(false);
    // The server read the first attempt, so it may have it: the resend keeps the steer out of the count.
    var result = try gatedLoopbackCall(harness.url, &delivery, &cancel_flag, 2);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("ok", result.completion.content.?);
    try std.testing.expectEqual(@as(usize, 2), gate.delivered);
    try std.testing.expectEqual(@as(usize, 0), gate.withdrawn);
    try std.testing.expectEqual(@as(usize, 1), gate.confirmed);
    harness.fixture.deinit();
    if (harness.fixture.failure) |err| return err;
}

test "a deadline on a reused connection ends the request without a resend" {
    var harness = try ConnectionSetupHarness.init(.keep_alive_head_stall_on_reuse, false);
    defer harness.deinit();
    try harness.start();

    var pool: http_pool.HttpPool = undefined;
    pool.init(std.testing.allocator);
    defer _ = pool.deinit();

    var first = try pooledLoopbackCall(&pool, harness.url);
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("ok", first.completion.content.?);

    // The server reads the next request on the pooled connection and never
    // answers. The deadline cancels the head read, which std reports as a
    // read failure on a reused connection with no response bytes. That is
    // not a closed connection, so the request must end without a resend.
    var cancel_flag = std.atomic.Value(bool).init(false);
    var callback_ctx: u8 = 0;
    const started = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    const second = streamGatewayCompletionBounded(
        std.testing.allocator,
        .{
            .api_key = "test-key",
            .model = "test/model",
            .retry_count = 1,
            .chat_url = harness.url,
            .payload = "{}",
            .shared_pool = &pool,
        },
        @ptrCast(&callback_ctx),
        discardConnectionSetupTestChunk,
        null,
        testAwakeDeadlineAfter(300),
        &cancel_flag,
    );
    const elapsed_ms = started.durationTo(std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake)).raw.toMilliseconds();
    if (second) |ok_result| {
        var r = ok_result;
        r.deinit(std.testing.allocator);
        return error.TestExpectedDeadline;
    } else |err| try std.testing.expectEqual(error.Timeout, err);
    harness.fixture.deinit();
    if (harness.fixture.failure) |err| return err;
    try std.testing.expectEqual(@as(usize, 1), harness.fixture.accepted_count.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 2), harness.fixture.requests_served.load(.seq_cst));
    try std.testing.expect(elapsed_ms < 1_000);
}

test "a pooled connection reset after the response starts is reported, not resent" {
    var harness = try ConnectionSetupHarness.init(.keep_alive_partial_head_reset_on_reuse, false);
    defer harness.deinit();
    try harness.start();

    var pool: http_pool.HttpPool = undefined;
    pool.init(std.testing.allocator);
    defer _ = pool.deinit();

    var first = try pooledLoopbackCall(&pool, harness.url);
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("ok", first.completion.content.?);

    // The socket reports a reset, as for a connection closed while idle, but
    // the client had already read the start of the head. Only the received
    // bytes tell the two apart. A resend would land on a connection nothing
    // answers and run into the deadline instead of failing at once.
    var cancel_flag = std.atomic.Value(bool).init(false);
    var callback_ctx: u8 = 0;
    const started = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    const second = streamGatewayCompletionBounded(
        std.testing.allocator,
        .{
            .api_key = "test-key",
            .model = "test/model",
            .retry_count = 1,
            .chat_url = harness.url,
            .payload = "{}",
            .shared_pool = &pool,
        },
        @ptrCast(&callback_ctx),
        discardConnectionSetupTestChunk,
        null,
        testAwakeDeadlineAfter(3_000),
        &cancel_flag,
    );
    const elapsed_ms = started.durationTo(std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake)).raw.toMilliseconds();
    if (second) |ok_result| {
        var r = ok_result;
        r.deinit(std.testing.allocator);
        return error.TestExpectedResetFailure;
    } else |err| try std.testing.expectEqual(error.ConnectionResetByPeer, err);
    try std.testing.expect(elapsed_ms < 2_500);
    harness.fixture.deinit();
    if (harness.fixture.failure) |err| return err;
    try std.testing.expectEqual(@as(usize, 2), harness.fixture.requests_served.load(.seq_cst));
}

test "a pooled connection that dies after the response starts is reported, not resent" {
    var harness = try ConnectionSetupHarness.init(.keep_alive_truncated_head_on_reuse, false);
    defer harness.deinit();
    try harness.start();

    var pool: http_pool.HttpPool = undefined;
    pool.init(std.testing.allocator);
    defer _ = pool.deinit();

    var first = try pooledLoopbackCall(&pool, harness.url);
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("ok", first.completion.content.?);

    const second = pooledLoopbackCall(&pool, harness.url);
    if (second) |ok_result| {
        var r = ok_result;
        r.deinit(std.testing.allocator);
        return error.TestExpectedTruncatedHeadFailure;
    } else |err| try std.testing.expectEqual(error.HttpRequestTruncated, err);
    try std.testing.expectEqual(@as(usize, 1), harness.fixture.accepted_count.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 2), harness.fixture.requests_served.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), pool.freeConnectionCount());
    harness.fixture.deinit();
    if (harness.fixture.failure) |err| return err;
}

test "mid-request reset never returns the connection to the pool" {
    var harness = try ConnectionSetupHarness.init(.reset_mid_request, false);
    defer harness.deinit();
    try harness.start();

    var pool: http_pool.HttpPool = undefined;
    pool.init(std.testing.allocator);
    defer _ = pool.deinit();

    const result = pooledLoopbackCall(&pool, harness.url);
    if (result) |ok_result| {
        var r = ok_result;
        r.deinit(std.testing.allocator);
        return error.TestExpectedResetFailure;
    } else |_| {}
    try std.testing.expectEqual(@as(usize, 0), pool.freeConnectionCount());
}

test "drain waits for a delayed terminal chunk without failing the request" {
    var harness = try ConnectionSetupHarness.init(.slow_terminal_chunk, false);
    defer harness.deinit();
    try harness.start();

    var pool: http_pool.HttpPool = undefined;
    pool.init(std.testing.allocator);
    defer _ = pool.deinit();

    const started = io_mod.milliTimestamp();
    var result = try pooledLoopbackCall(&pool, harness.url);
    defer result.deinit(std.testing.allocator);
    const elapsed = io_mod.milliTimestamp() - started;
    try std.testing.expectEqualStrings("ok", result.completion.content.?);
    try std.testing.expect(elapsed >= 450); // fixture holds the terminal chunk for 500 ms
    try std.testing.expect(elapsed < 15_000);
    // No pool assertion here: under extreme CI runner load the fixture's
    // sliced hold can stretch past the drain budget, which by design forfeits
    // reuse of that connection. Pooling after a normal drain is covered
    // deterministically by the keep-alive reuse test.
    harness.fixture.deinit();
    if (harness.fixture.failure) |err| return err;
}

test "never-terminating body completes within the drain budget instead of hanging" {
    var harness = try ConnectionSetupHarness.init(.never_terminating_body, false);
    defer harness.deinit();
    try harness.start();

    var pool: http_pool.HttpPool = undefined;
    pool.init(std.testing.allocator);
    defer _ = pool.deinit();

    const started = io_mod.milliTimestamp();
    var result = try pooledLoopbackCall(&pool, harness.url);
    defer result.deinit(std.testing.allocator);
    const elapsed = io_mod.milliTimestamp() - started;
    try std.testing.expectEqualStrings("ok", result.completion.content.?);
    // The drain budget rescues the completed request; it must not hang.
    try std.testing.expect(elapsed >= default_pool_drain_budget_ms - 500);
    try std.testing.expect(elapsed < 15_000);
    // The connection that never finished its body is destroyed, not pooled.
    try std.testing.expectEqual(@as(usize, 0), pool.freeConnectionCount());
}

test "side-call drain budget completes a never-terminating body and destroys the socket" {
    try std.testing.expectEqual(@as(i64, 200), side_call_pool_drain_budget_ms);
    try std.testing.expectEqual(@as(i64, 2_000), default_pool_drain_budget_ms);

    var harness = try ConnectionSetupHarness.init(.never_terminating_body, false);
    defer harness.deinit();
    try harness.start();

    var pool: http_pool.HttpPool = undefined;
    pool.init(std.testing.allocator);
    defer _ = pool.deinit();

    var cancel_flag = std.atomic.Value(bool).init(false);
    var callback_ctx: u8 = 0;
    const started = io_mod.awakeMilliTimestamp();
    var result = try streamGatewayCompletionCoreWithOptions(
        std.testing.allocator,
        .{
            .api_key = "test-key",
            .model = "test/model",
            .retry_count = 1,
            .chat_url = harness.url,
            .payload = "{}",
            .shared_pool = &pool,
            .pool_drain_budget_ms = side_call_pool_drain_budget_ms,
        },
        @ptrCast(&callback_ctx),
        discardConnectionSetupTestChunk,
        null,
        &cancel_flag,
        null,
        false,
        .{},
    );
    defer result.deinit(std.testing.allocator);
    const elapsed = io_mod.awakeMilliTimestamp() - started;
    try std.testing.expectEqualStrings("ok", result.completion.content.?);
    try std.testing.expect(elapsed >= side_call_pool_drain_budget_ms - 50);
    try std.testing.expect(elapsed < 15_000);
    try std.testing.expectEqual(@as(usize, 0), pool.freeConnectionCount());
}

test "stale retry dials fresh without closing a healthy sibling idle socket" {
    const listener_helper = @import("../core/shared/testing_listener.zig");
    const response_bytes = std.fmt.comptimePrint(
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\n\r\n",
        .{keep_alive_sse_payload.len},
    ) ++ keep_alive_sse_payload;
    const Server = struct {
        io_backend: std.Io.Threaded = .init_single_threaded,
        server: std.Io.net.Server,
        stopping: std.atomic.Value(bool) = .init(false),
        accepted: std.atomic.Value(usize) = .init(0),
        stale_closed: std.atomic.Value(bool) = .init(false),
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.serve() catch |err| {
                self.failure = err;
            };
        }

        fn serve(self: *@This()) !void {
            const zio = self.io_backend.io();
            // 1. Healthy sibling socket: stays open until the test closes the pool.
            var sibling = (try listener_helper.acceptUnlessStopping(&self.server, zio, &self.stopping)) orelse return;
            defer sibling.close(zio);
            _ = self.accepted.fetchAdd(1, .seq_cst);

            // 2. Socket the server drops while idle so the first attempt fails.
            var stale = (try listener_helper.acceptUnlessStopping(&self.server, zio, &self.stopping)) orelse return;
            _ = self.accepted.fetchAdd(1, .seq_cst);
            stale.shutdown(zio, .both) catch {}; // Peer socket is about to be closed to simulate an idle drop.
            stale.close(zio);
            self.stale_closed.store(true, .seq_cst);

            // 3. Fresh socket opened by the stale-connection retry.
            var fresh = (try listener_helper.acceptUnlessStopping(&self.server, zio, &self.stopping)) orelse return;
            defer fresh.close(zio);
            _ = self.accepted.fetchAdd(1, .seq_cst);
            var read_buf: [4096]u8 = undefined;
            var reader = fresh.reader(zio, &read_buf);
            try readKeepAliveRequest(&reader.interface);
            try writeLoopbackGatewayBytes(zio, fresh, response_bytes);
            // Hold both `fresh` and `sibling` open until `pool.deinit()` closes them.
            _ = reader.interface.discardRemaining() catch {}; // Ends when the pool closes `fresh`.
            var sibling_buf: [64]u8 = undefined;
            var sibling_reader = sibling.reader(zio, &sibling_buf);
            _ = sibling_reader.interface.discardRemaining() catch {}; // Ends when the pool closes `sibling`.
        }
    };

    var server: Server = .{ .server = undefined };
    var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    server.server = try address.listen(server.io_backend.io(), .{ .reuse_address = true });
    defer server.server.deinit(server.io_backend.io());
    const thread = try std.Thread.spawn(.{}, Server.run, .{&server});
    var thread_joined = false;
    defer if (!thread_joined) {
        server.stopping.store(true, .seq_cst);
        thread.join();
    };
    const url = try std.testing.allocator.print("http://127.0.0.1:{d}/chat", .{server.server.socket.address.getPort()});
    defer std.testing.allocator.free(url);
    const uri = try std.Uri.parse(url);

    var pool: http_pool.HttpPool = undefined;
    pool.init(std.testing.allocator);
    defer _ = pool.deinit();
    // Skip proactive poll eviction so this test deterministically exercises the
    // in-flight FIN stale-retry path instead of discarding `stale` before take.
    pool.skip_idle_probe_for_test = true;

    var sibling_req = try pool.openRequest(.POST, uri, .{});
    const wait_sibling = io_mod.awakeMilliTimestamp() + 3_000;
    while (server.accepted.load(.seq_cst) < 1 and io_mod.awakeMilliTimestamp() < wait_sibling) {
        std.Thread.yield() catch {}; // A failed yield only rechecks `accepted`.
    }
    var stale_req = try pool.openRequest(.POST, uri, .{});
    const wait_stale = io_mod.awakeMilliTimestamp() + 3_000;
    while (!server.stale_closed.load(.seq_cst) and io_mod.awakeMilliTimestamp() < wait_stale) {
        std.Thread.yield() catch {}; // A failed yield only rechecks `stale_closed`.
    }
    try std.testing.expect(server.stale_closed.load(.seq_cst));

    // Release sibling first and stale second so LIFO `findConnection` hands out stale first.
    http_pool.endPooledRequest(&pool, &sibling_req.request);
    http_pool.endPooledRequest(&pool, &stale_req.request);
    try std.testing.expectEqual(@as(usize, 2), pool.freeConnectionCount());

    var result = try pooledLoopbackCall(&pool, url);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("ok", result.completion.content.?);
    try std.testing.expect(result.completion.delivery_ambiguous);
    try std.testing.expectEqual(@as(usize, 3), server.accepted.load(.seq_cst));
    // Both the untouched healthy sibling and the fresh retry socket stay pooled.
    try std.testing.expectEqual(@as(usize, 2), pool.freeConnectionCount());
    _ = pool.deinit();
    server.stopping.store(true, .seq_cst);
    thread.join();
    thread_joined = true;
    if (server.failure) |err| return err;
}

test "transport-owned retry does not resend a receiveHead reset unwrapped from ReadFailed" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "head-reset.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "gateway");

    var harness = try ConnectionSetupHarness.init(.keep_alive_partial_head_reset_on_reuse, false);
    defer harness.deinit();
    try harness.start();

    var pool: http_pool.HttpPool = undefined;
    pool.init(alloc);
    defer _ = pool.deinit();

    var first = try pooledLoopbackCall(&pool, harness.url);
    defer first.deinit(alloc);

    var cancel_flag = std.atomic.Value(bool).init(false);
    var callback_ctx: u8 = 0;
    const second = streamGatewayCompletionBounded(
        alloc,
        .{
            .api_key = "test-key",
            .model = "test/model",
            .provider_attempt_owner = .transport,
            .retry_count = 2,
            .chat_url = harness.url,
            .payload = "{}",
            .shared_pool = &pool,
        },
        @ptrCast(&callback_ctx),
        discardConnectionSetupTestChunk,
        null,
        testAwakeDeadlineAfter(3_000),
        &cancel_flag,
    );
    if (second) |ok_result| {
        var r = ok_result;
        r.deinit(alloc);
        return error.TestExpectedResetFailure;
    } else |err| try std.testing.expectEqual(error.ConnectionResetByPeer, err);
    debug_trace.shutdown();
    harness.fixture.deinit();
    if (harness.fixture.failure) |err| return err;
    try std.testing.expectEqual(@as(usize, 2), harness.fixture.requests_served.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), harness.fixture.accepted_count.load(.seq_cst));

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "event=receive_head_error") != null);
    var head_lines = std.mem.splitScalar(u8, trace, '\n');
    var saw_head_socket_err = false;
    while (head_lines.next()) |line| {
        if (std.mem.find(u8, line, "event=receive_head_error") != null and
            std.mem.find(u8, line, "err=ReadFailed socket_err=ConnectionResetByPeer") != null)
        {
            saw_head_socket_err = true;
        }
    }
    try std.testing.expect(saw_head_socket_err);
}

test "truncated chunked SSE stream unwraps HttpChunkTruncated and logs socket_err" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "chunk-truncated.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "gateway");

    var harness = try ConnectionSetupHarness.init(.truncated_chunked_sse, false);
    defer harness.deinit();
    try harness.start();

    var cancel_flag = std.atomic.Value(bool).init(false);
    var callback_ctx: u8 = 0;
    const result = streamGatewayCompletionCoreWithOptions(
        alloc,
        .{
            .api_key = "test-key",
            .model = "test/model",
            .retry_count = 1,
            .chat_url = harness.url,
            .payload = "{}",
        },
        @ptrCast(&callback_ctx),
        discardConnectionSetupTestChunk,
        null,
        &cancel_flag,
        null,
        false,
        .{},
    );
    if (result) |ok_result| {
        var r = ok_result;
        r.deinit(alloc);
        return error.TestExpectedTruncatedChunk;
    } else |err| try std.testing.expectEqual(error.HttpChunkTruncated, err);
    debug_trace.shutdown();
    harness.fixture.deinit();
    if (harness.fixture.failure) |err| return err;

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    var sse_lines = std.mem.splitScalar(u8, trace, '\n');
    var saw_sse_socket_err = false;
    while (sse_lines.next()) |line| {
        if (std.mem.find(u8, line, "event=sse_consume_error") != null and
            std.mem.find(u8, line, "err=ReadFailed socket_err=HttpChunkTruncated") != null)
        {
            saw_sse_socket_err = true;
        }
    }
    try std.testing.expect(saw_sse_socket_err);
}

test "mid-send failure never returns the connection to the pool" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "mid-send.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "gateway");

    var harness = try ConnectionSetupHarness.init(.reset_after_head_read, false);
    defer harness.deinit();
    try harness.start();

    var pool: http_pool.HttpPool = undefined;
    pool.init(alloc);
    defer _ = pool.deinit();

    const payload = try alloc.alloc(u8, 16 * 1024 * 1024);
    defer alloc.free(payload);
    @memset(payload, 'x');

    var cancel_flag = std.atomic.Value(bool).init(false);
    var callback_ctx: u8 = 0;
    const result = streamGatewayCompletionCoreWithOptions(
        alloc,
        .{
            .api_key = "test-key",
            .model = "test/model",
            .retry_count = 1,
            .chat_url = harness.url,
            .payload = payload,
            .shared_pool = &pool,
        },
        @ptrCast(&callback_ctx),
        discardConnectionSetupTestChunk,
        null,
        &cancel_flag,
        null,
        false,
        .{},
    );
    const send_err: anyerror = if (result) |ok_result| {
        var r = ok_result;
        r.deinit(alloc);
        return error.TestExpectedSendFailure;
    } else |err| err;
    try std.testing.expect(send_err == error.ConnectionResetByPeer or send_err == error.SocketUnconnected);
    debug_trace.shutdown();
    try std.testing.expectEqual(@as(usize, 0), pool.freeConnectionCount());

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    var expected_buf: [64]u8 = undefined;
    const expected = try std.mem.print(&expected_buf, "err=WriteFailed socket_err={s}", .{@errorName(send_err)});
    var send_lines = std.mem.splitScalar(u8, trace, '\n');
    var saw_send_socket_err = false;
    while (send_lines.next()) |line| {
        if (std.mem.find(u8, line, "event=request_send_error") != null and
            std.mem.find(u8, line, expected) != null)
        {
            saw_send_socket_err = true;
        }
    }
    try std.testing.expect(saw_send_socket_err);
}

test "gateway setup trace distinguishes attempt limits from retries used" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "gateway-attempts.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "gateway");

    var harness = try ConnectionSetupHarness.init(.success, false);
    defer harness.deinit();
    try harness.start();

    var probe = RequestOpenProbe{ .tls_failure_attempt = 0 };
    var cancel_flag = std.atomic.Value(bool).init(false);
    var callback_ctx: u8 = 0;
    var result = try streamGatewayCompletionCoreWithOptions(
        alloc,
        .{
            .api_key = "test-key",
            .model = "test/model",
            .retry_count = 2,
            .chat_url = harness.url,
            .payload = "{}",
        },
        @ptrCast(&callback_ctx),
        discardConnectionSetupTestChunk,
        null,
        &cancel_flag,
        null,
        false,
        .{
            .setup_timing = .{ .timeout_ms = 1000 },
            .request_open_override = probe.requestOpenOverride(),
        },
    );
    defer result.deinit(alloc);
    debug_trace.shutdown();

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(
        u8,
        trace,
        "attempt=1 attempt_limit=2 retries_used=0",
    ) != null);
    try std.testing.expect(std.mem.find(
        u8,
        trace,
        "attempt=2 attempt_limit=2 retries_used=1",
    ) != null);
    try std.testing.expect(std.mem.find(u8, trace, "retry_count=") == null);

    harness.fixture.deinit();
    if (harness.fixture.failure) |err| return err;
}

test "a fresh setup epoch succeeds normally" {
    var harness = try ConnectionSetupHarness.init(.success, false);
    defer harness.deinit();
    try harness.start();

    var cancel_flag = std.atomic.Value(bool).init(false);
    var callback_ctx: u8 = 0;
    var result = try streamGatewayCompletionCoreWithOptions(
        std.testing.allocator,
        .{
            .api_key = "test-key",
            .model = "test/model",
            .retry_count = 1,
            .chat_url = harness.url,
            .payload = "{}",
        },
        @ptrCast(&callback_ctx),
        discardConnectionSetupTestChunk,
        null,
        &cancel_flag,
        null,
        false,
        .{ .setup_timing = .{ .timeout_ms = 1000 } },
    );
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("ok", result.completion.content.?);
    harness.fixture.deinit();
    if (harness.fixture.failure) |err| return err;
}

test "transport-owned TLS retry succeeds after delayed open" {
    var harness = try ConnectionSetupHarness.init(.success, false);
    defer harness.deinit();
    try harness.start();

    var probe = RequestOpenProbe{
        .tls_failure_attempt = 0,
        .delays_ms = .{ 0, 100, 0 },
    };
    var cancel_flag = std.atomic.Value(bool).init(false);
    var callback_ctx: u8 = 0;
    var result = try streamGatewayCompletionCoreWithOptions(
        std.testing.allocator,
        .{
            .api_key = "test-key",
            .model = "test/model",
            .retry_count = 3,
            .chat_url = harness.url,
            .payload = "{}",
        },
        @ptrCast(&callback_ctx),
        discardConnectionSetupTestChunk,
        null,
        &cancel_flag,
        null,
        false,
        .{
            .setup_timing = .{ .timeout_ms = 1000 },
            .request_open_override = probe.requestOpenOverride(),
        },
    );
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), probe.attempts);
    harness.fixture.deinit();
    if (harness.fixture.failure) |err| return err;
}

test "transport-owned TLS retry succeeds after delayed failure" {
    var harness = try ConnectionSetupHarness.init(.success, false);
    defer harness.deinit();
    try harness.start();

    var probe = RequestOpenProbe{
        .tls_failure_attempt = 0,
        .delays_ms = .{ 50, 0, 0 },
    };
    var cancel_flag = std.atomic.Value(bool).init(false);
    var callback_ctx: u8 = 0;
    var result = try streamGatewayCompletionCoreWithOptions(
        std.testing.allocator,
        .{
            .api_key = "test-key",
            .model = "test/model",
            .retry_count = 3,
            .chat_url = harness.url,
            .payload = "{}",
        },
        @ptrCast(&callback_ctx),
        discardConnectionSetupTestChunk,
        null,
        &cancel_flag,
        null,
        false,
        .{
            .setup_timing = .{ .timeout_ms = 1000 },
            .request_open_override = probe.requestOpenOverride(),
        },
    );
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), probe.attempts);
    harness.fixture.deinit();
    if (harness.fixture.failure) |err| return err;
}

test "response retry starts a fresh setup epoch without resetting delivery" {
    var harness = try ConnectionSetupHarness.init(.retry_once_then_success, false);
    defer harness.deinit();
    try harness.start();

    var probe = RequestOpenProbe{ .delays_ms = .{ 500, 500, 0 } };
    var delivery = DeliveryCertainty.init();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var callback_ctx: u8 = 0;
    var result = try streamGatewayCompletionCoreWithOptions(
        std.testing.allocator,
        .{
            .api_key = "test-key",
            .model = "test/model",
            .retry_count = 2,
            .chat_url = harness.url,
            .payload = "{}",
            .delivery = &delivery,
        },
        @ptrCast(&callback_ctx),
        discardConnectionSetupTestChunk,
        null,
        &cancel_flag,
        null,
        false,
        .{
            .setup_timing = .{ .timeout_ms = 800 },
            .request_open_override = probe.requestOpenOverride(),
        },
    );
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), probe.attempts);
    try std.testing.expectEqual(DeliveryCertainty.State.possibly_sent, delivery.load());
    try std.testing.expectEqualStrings("ok", result.completion.content.?);
    harness.fixture.deinit();
    if (harness.fixture.failure) |err| return err;
}

test "agent-owned provider attempts return the first retryable response" {
    var harness = try ConnectionSetupHarness.init(.retry_once, false);
    defer harness.deinit();
    try harness.start();

    var probe = RequestOpenProbe{};
    var delivery = DeliveryCertainty.init();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var callback_ctx: u8 = 0;
    var result = try streamGatewayCompletionCoreWithOptions(
        std.testing.allocator,
        .{
            .api_key = "test-key",
            .model = "test/model",
            .retry_count = 3,
            .chat_url = harness.url,
            .payload = "{}",
            .delivery = &delivery,
            .provider_attempt_owner = .agent,
        },
        @ptrCast(&callback_ctx),
        discardConnectionSetupTestChunk,
        null,
        &cancel_flag,
        null,
        false,
        .{
            .setup_timing = .{ .timeout_ms = 1000 },
            .request_open_override = probe.requestOpenOverride(),
        },
    );
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(std.http.Status.service_unavailable, result.status);
    try std.testing.expectEqual(@as(usize, 1), probe.attempts);
    try std.testing.expectEqual(DeliveryCertainty.State.possibly_sent, delivery.load());
    harness.fixture.deinit();
    if (harness.fixture.failure) |err| return err;
}

test "agent-owned provider attempts return the first TLS setup failure" {
    var harness = try ConnectionSetupHarness.init(.success, false);
    defer harness.deinit();
    try harness.start();

    var probe = RequestOpenProbe{ .tls_failure_attempt = 0 };
    var delivery = DeliveryCertainty.init();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var callback_ctx: u8 = 0;
    const result = streamGatewayCompletionCoreWithOptions(
        std.testing.allocator,
        .{
            .api_key = "test-key",
            .model = "test/model",
            .retry_count = 3,
            .chat_url = harness.url,
            .payload = "{}",
            .delivery = &delivery,
            .provider_attempt_owner = .agent,
        },
        @ptrCast(&callback_ctx),
        discardConnectionSetupTestChunk,
        null,
        &cancel_flag,
        null,
        false,
        .{
            .setup_timing = .{ .timeout_ms = 1000 },
            .request_open_override = probe.requestOpenOverride(),
        },
    );
    if (result) |success_value| {
        var success = success_value;
        success.deinit(std.testing.allocator);
        return error.TestExpectedTlsInitializationFailure;
    } else |err| {
        try std.testing.expectEqual(error.TlsInitializationFailed, err);
    }

    try std.testing.expectEqual(@as(usize, 1), probe.attempts);
    try std.testing.expectEqual(DeliveryCertainty.State.definitely_unsent, delivery.load());
    harness.fixture.deinit();
    if (harness.fixture.failure) |err| return err;
}

test "agent-owned provider attempts return immediate peer resets without transport retry" {
    var harness = try ConnectionSetupHarness.init(.reset_on_accept, false);
    defer harness.deinit();
    try harness.start();

    var probe = RequestOpenProbe{};
    var delivery = DeliveryCertainty.init();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var callback_ctx: u8 = 0;
    const result = streamGatewayCompletionCoreWithOptions(
        std.testing.allocator,
        .{
            .api_key = "test-key",
            .model = "test/model",
            .retry_count = 3,
            .chat_url = harness.url,
            .payload = "{}",
            .delivery = &delivery,
            .provider_attempt_owner = .agent,
        },
        @ptrCast(&callback_ctx),
        discardConnectionSetupTestChunk,
        null,
        &cancel_flag,
        null,
        false,
        .{
            .setup_timing = .{ .timeout_ms = 1000 },
            .request_open_override = probe.requestOpenOverride(),
        },
    );
    if (result) |success_value| {
        var success = success_value;
        success.deinit(std.testing.allocator);
        return error.TestExpectedPeerReset;
    } else |err| {
        try std.testing.expectEqual(error.ConnectionResetByPeer, err);
        const evidence = networkFailureEvidence(
            err,
            delivery.load(),
        ) orelse return error.TestExpectedNetworkFailureEvidence;
        try std.testing.expectEqual(
            agent_stream_provider.NetworkFailureCause.transport_interrupted,
            evidence.cause,
        );
        try std.testing.expectEqual(delivery.load(), evidence.delivery);
    }

    try std.testing.expectEqual(@as(usize, 1), probe.attempts);
    harness.fixture.deinit();
    if (harness.fixture.failure) |err| return err;
}

test "TLS setup does not retry after a response made delivery possible" {
    var harness = try ConnectionSetupHarness.init(.retry_once, false);
    defer harness.deinit();
    try harness.start();

    var probe = RequestOpenProbe{ .tls_failure_attempt = 1 };
    var delivery = DeliveryCertainty.init();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var callback_ctx: u8 = 0;
    const result = streamGatewayCompletionCoreWithOptions(
        std.testing.allocator,
        .{
            .api_key = "test-key",
            .model = "test/model",
            .retry_count = 3,
            .chat_url = harness.url,
            .payload = "{}",
            .delivery = &delivery,
        },
        @ptrCast(&callback_ctx),
        discardConnectionSetupTestChunk,
        null,
        &cancel_flag,
        null,
        false,
        .{
            .setup_timing = .{ .timeout_ms = 1000 },
            .request_open_override = probe.requestOpenOverride(),
        },
    );

    try std.testing.expectError(error.TlsInitializationFailed, result);
    try std.testing.expectEqual(@as(usize, 2), probe.attempts);
    try std.testing.expectEqual(DeliveryCertainty.State.possibly_sent, delivery.load());
    harness.fixture.deinit();
    if (harness.fixture.failure) |err| return err;
}

test "TLS setup does not retry after delivery when no certainty sink is provided" {
    var harness = try ConnectionSetupHarness.init(.retry_once, false);
    defer harness.deinit();
    try harness.start();

    var probe = RequestOpenProbe{ .tls_failure_attempt = 1 };
    var cancel_flag = std.atomic.Value(bool).init(false);
    var callback_ctx: u8 = 0;
    const result = streamGatewayCompletionCoreWithOptions(
        std.testing.allocator,
        .{
            .api_key = "test-key",
            .model = "test/model",
            .retry_count = 3,
            .chat_url = harness.url,
            .payload = "{}",
        },
        @ptrCast(&callback_ctx),
        discardConnectionSetupTestChunk,
        null,
        &cancel_flag,
        null,
        false,
        .{
            .setup_timing = .{ .timeout_ms = 1000 },
            .request_open_override = probe.requestOpenOverride(),
        },
    );

    try std.testing.expectError(error.TlsInitializationFailed, result);
    try std.testing.expectEqual(@as(usize, 2), probe.attempts);
    harness.fixture.deinit();
    if (harness.fixture.failure) |err| return err;
}

test "direct gateway cancellation before admission opens no connection" {
    var fixture = try LoopbackGatewayFixture.init(.success, 0);
    defer fixture.deinit();
    try fixture.start();
    try std.testing.expect(fixture.waitForAcceptStart(5000));

    const chat_url = try std.testing.allocator.print(
        "http://127.0.0.1:{d}/v1/chat/completions",
        .{fixture.port()},
    );
    defer std.testing.allocator.free(chat_url);

    var cancel_flag = std.atomic.Value(bool).init(true);
    try std.testing.expectError(
        error.Cancelled,
        streamGatewayCompletion(
            std.testing.allocator,
            .{
                .api_key = "test-key",
                .model = "provider/test-model",
                .retry_count = 1,
                .chat_url = chat_url,
                .payload = "{}",
            },
            @ptrCast(&bounded_stream_discard_ctx),
            discardBoundedContent,
            null,
            &cancel_flag,
        ),
    );
    try std.testing.expect(!fixture.accepted.load(.seq_cst));
    if (fixture.failure) |err| return err;
}

fn expectCancellableGatewayJsonCancellation(
    mode: LoopbackGatewayMode,
    api_key: []const u8,
    use_tls: bool,
    cancel_after_stage_ms: u64,
    hold_ms: u64,
    max_elapsed_ms: i64,
) !void {
    const zio = io_mod.getIo();
    var fixture = try LoopbackGatewayFixture.init(mode, hold_ms);
    defer fixture.deinit();
    try fixture.start();
    try std.testing.expect(fixture.waitForAcceptStart(5000));

    const models_url = try std.testing.allocator.print(
        "{s}://127.0.0.1:{d}/v1/models",
        .{ if (use_tls) "https" else "http", fixture.port() },
    );
    defer std.testing.allocator.free(models_url);
    const env = if (use_tls) null else try raw_answer_testing.Env.install(std.testing.allocator, &.{.{ e2e_gateway_models_url_env, models_url }});
    defer if (env) |value| value.deinit();

    var cancel_flag = std.atomic.Value(bool).init(false);
    var request_done = std.atomic.Value(bool).init(false);
    const Cancel = struct {
        fn run(
            server_fixture: *LoopbackGatewayFixture,
            flag: *std.atomic.Value(bool),
            done: *std.atomic.Value(bool),
            delay_ms: u64,
        ) void {
            if (!server_fixture.waitForStageOrDone(done)) return;
            LoopbackGatewayFixture.sleepBlocking(delay_ms);
            if (!done.load(.seq_cst)) flag.store(true, .seq_cst);
        }
    };
    const cancel_thread = try std.Thread.spawn(.{}, Cancel.run, .{
        &fixture,
        &cancel_flag,
        &request_done,
        cancel_after_stage_ms,
    });
    defer {
        request_done.store(true, .seq_cst);
        cancel_thread.join();
    }

    const started = std.Io.Clock.Timestamp.now(zio, .awake);
    const result = if (use_tls)
        fetchGatewayJsonAtUrlCancellable(std.testing.allocator, api_key, null, models_url, &cancel_flag, gateway_json_fetch_timeout_ms, null)
    else
        fetchGatewayJsonCancellable(std.testing.allocator, api_key, null, "https://ai-gateway.vercel.sh/v1/models", &cancel_flag, null);
    const elapsed_ms = started.durationTo(std.Io.Clock.Timestamp.now(zio, .awake)).raw.toMilliseconds();

    try std.testing.expectError(error.Cancelled, result);
    try waitForOwnClientOpenJobs();
    if (fixture.failure) |err| return err;
    try std.testing.expect(fixture.reached_stage.load(.seq_cst));
    try std.testing.expect(elapsed_ms < max_elapsed_ms);
}

test "cancellable gateway JSON request closes a held response head" {
    try expectCancellableGatewayJsonCancellation(.response_head_stall, "test-key", false, 20, 800, 500);
}

test "cancellable gateway JSON request times out a held response head" {
    const zio = io_mod.getIo();
    var fixture = try LoopbackGatewayFixture.init(.response_head_stall, 2000);
    defer fixture.deinit();
    try fixture.start();
    try std.testing.expect(fixture.waitForAcceptStart(5000));
    const models_url = try std.testing.allocator.print("http://127.0.0.1:{d}/v1/models", .{fixture.port()});
    defer std.testing.allocator.free(models_url);

    var cancel_flag = std.atomic.Value(bool).init(false);
    const started = std.Io.Clock.Timestamp.now(zio, .awake);
    try std.testing.expectError(
        error.Timeout,
        fetchGatewayJsonAtUrlCancellable(std.testing.allocator, "test-key", null, models_url, &cancel_flag, 100, null),
    );
    const elapsed_ms = started.durationTo(std.Io.Clock.Timestamp.now(zio, .awake)).raw.toMilliseconds();
    try std.testing.expect(elapsed_ms < 1500);
    if (fixture.failure) |err| return err;
}

test "a gateway JSON request reports no connection while its TLS handshake stalls" {
    var fixture = try LoopbackGatewayFixture.init(.tls_handshake_stall, 5000);
    defer fixture.deinit();
    try fixture.start();
    try std.testing.expect(fixture.waitForAcceptStart(5000));
    const models_url = try std.testing.allocator.print("https://127.0.0.1:{d}/v1/models", .{fixture.port()});
    defer std.testing.allocator.free(models_url);

    var cancel_flag = std.atomic.Value(bool).init(false);
    var connected = std.atomic.Value(bool).init(false);
    var request_done = std.atomic.Value(bool).init(false);
    // The server has taken the TCP connection and never answers the TLS
    // handshake; the request is cancelled while it waits.
    const Cancel = struct {
        fn run(server: *LoopbackGatewayFixture, flag: *std.atomic.Value(bool), done: *std.atomic.Value(bool)) void {
            if (!server.waitForStageOrDone(done)) return;
            LoopbackGatewayFixture.sleepBlocking(100);
            flag.store(true, .seq_cst);
        }
    };
    const cancel_thread = try std.Thread.spawn(.{}, Cancel.run, .{ &fixture, &cancel_flag, &request_done });
    defer {
        request_done.store(true, .seq_cst);
        cancel_thread.join();
    }

    try std.testing.expectError(
        error.Cancelled,
        fetchGatewayJsonAtUrlCancellable(std.testing.allocator, "test-key", null, models_url, &cancel_flag, gateway_json_fetch_timeout_ms, &connected),
    );
    try waitForOwnClientOpenJobs();
    try std.testing.expect(fixture.reached_stage.load(.seq_cst));
    try std.testing.expect(!connected.load(.acquire));
    if (fixture.failure) |err| return err;
}

test "a gateway JSON request reports its connection before any response arrives" {
    var fixture = try LoopbackGatewayFixture.init(.response_head_stall, 5000);
    defer fixture.deinit();
    try fixture.start();
    try std.testing.expect(fixture.waitForAcceptStart(5000));
    const models_url = try std.testing.allocator.print("http://127.0.0.1:{d}/v1/models", .{fixture.port()});
    defer std.testing.allocator.free(models_url);

    var cancel_flag = std.atomic.Value(bool).init(false);
    var connected = std.atomic.Value(bool).init(false);
    try std.testing.expectError(
        error.Timeout,
        fetchGatewayJsonAtUrlCancellable(std.testing.allocator, "test-key", null, models_url, &cancel_flag, 1000, &connected),
    );
    try std.testing.expect(connected.load(.acquire));
    if (fixture.failure) |err| return err;
}

test "cancellable gateway JSON request closes a stalled request send" {
    const api_key = try std.testing.allocator.alloc(u8, 32 * 1024 * 1024);
    defer std.testing.allocator.free(api_key);
    @memset(api_key, 'x');

    try expectCancellableGatewayJsonCancellation(.request_send_stall, api_key, false, 100, 5000, 2000);
}

test "cancellable gateway JSON request interrupts a stalled TLS handshake" {
    try expectCancellableGatewayJsonCancellation(.tls_handshake_stall, "test-key", true, 20, 1200, 500);
}

test "gateway JSON fetch requests compression and decodes gzip responses" {
    const zio = io_mod.getIo();
    const alloc = std.testing.allocator;
    const plain = "{\"object\":\"list\",\"data\":[{\"id\":\"test/model\"}]}";
    var compressed_out = try std.Io.Writer.Allocating.initCapacity(alloc, 64);
    defer compressed_out.deinit();
    var flate_scratch: [std.compress.flate.max_window_len]u8 = undefined;
    var compressor = try std.compress.flate.Compress.init(&compressed_out.writer, &flate_scratch, .gzip, .fastest);
    try compressor.writer.writeAll(plain);
    try compressor.finish();
    const gzip_body = try compressed_out.toOwnedSlice();
    defer alloc.free(gzip_body);

    const address: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(0) };
    var server = try std.Io.net.IpAddress.listen(&address, zio, .{ .reuse_address = true });
    var server_closed = false;
    defer if (!server_closed) server.deinit(zio);

    const ServerState = struct {
        server: *std.Io.net.Server,
        gzip_body: []const u8,
        accept_encoding_ok: bool = false,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            const inner_zio = io_mod.getIo();
            const stream = self.server.accept(inner_zio) catch |err| {
                self.failure = err;
                return;
            };
            defer stream.close(inner_zio);

            var read_buf: [4096]u8 = undefined;
            var reader = stream.reader(inner_zio, &read_buf);
            var write_buf: [4096]u8 = undefined;
            var writer = stream.writer(inner_zio, &write_buf);

            var header_buf: [16 * 1024]u8 = undefined;
            var header_len: usize = 0;
            while (header_len < header_buf.len) {
                header_buf[header_len] = reader.interface.takeByte() catch |err| {
                    self.failure = err;
                    return;
                };
                header_len += 1;
                if (std.mem.endsWith(u8, header_buf[0..header_len], "\r\n\r\n")) break;
            } else {
                self.failure = error.TestRequestTooLarge;
                return;
            }
            const headers = header_buf[0 .. header_len - 4];
            const enc = rawHeaderValue(headers, "accept-encoding") orelse "";
            if (std.mem.find(u8, enc, "gzip") != null) {
                self.accept_encoding_ok = true;
            }

            writer.interface.print(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Encoding: gzip\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
                .{self.gzip_body.len},
            ) catch |err| {
                self.failure = err;
                return;
            };
            writer.interface.writeAll(self.gzip_body) catch |err| {
                self.failure = err;
                return;
            };
            writer.interface.flush() catch |err| {
                self.failure = err;
                return;
            };
        }
    };

    var state = ServerState{ .server = &server, .gzip_body = gzip_body };
    const thread = try std.Thread.spawn(.{}, ServerState.run, .{&state});
    var joined = false;
    defer if (!joined) thread.join();

    const url = try alloc.print("http://127.0.0.1:{d}/v1/models", .{server.socket.address.getPort()});
    defer alloc.free(url);

    var cancel_flag = std.atomic.Value(bool).init(false);
    const response = try fetchGatewayJsonAtUrlCancellable(alloc, "test-key", null, url, &cancel_flag, gateway_json_fetch_timeout_ms, null);
    defer switch (response) {
        .success => |body| alloc.free(body),
        .http_status => {},
    };
    try std.testing.expectEqualStrings(plain, response.success);

    server.deinit(zio);
    server_closed = true;
    thread.join();
    joined = true;
    if (state.failure) |err| return err;
    try std.testing.expect(state.accept_encoding_ok);
}

test "fetchWholeBodyOnOpenJob returns the gzip decoder's error for a body it cannot decode" {
    const result = fetchOneLoopbackAnswer("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Encoding: gzip\r\nContent-Length: 11\r\nConnection: close\r\n\r\n{\"data\":[]}");
    try std.testing.expectError(error.BadGzipHeader, result);
}

const short_plain_answer = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 4096\r\nConnection: close\r\n\r\n{\"data\":[]}";

/// Serves one loopback answer, then fetches it with `fetchWholeBodyOnOpenJob`.
fn fetchOneLoopbackAnswer(answer: []const u8) !std.http.Client.FetchResult {
    return fetchLoopbackAnswerAt(answer, null);
}

/// `fetchOneLoopbackAnswer`, but fetches `url_override` when set, so a test can
/// make the fetch fail before it reaches the server.
fn fetchLoopbackAnswerAt(answer: []const u8, url_override: ?[]const u8) !std.http.Client.FetchResult {
    const alloc = std.testing.allocator;
    var server = try raw_answer_testing.AnswerServer.start(alloc, answer);
    var finished = false;
    errdefer if (!finished) server.abandon();
    const server_url = try server.url(alloc, "/v1/models");
    defer alloc.free(server_url);
    const url = url_override orelse server_url;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const options: std.http.Client.FetchOptions = .{
        .location = .{ .url = url },
        .method = .GET,
        .headers = .{ .accept_encoding = .omit },
        .redirect_behavior = .unhandled,
        .response_writer = &out.writer,
    };
    // fetchWholeBodyOnOpenJob closes its request before it returns, so `server.finish` never waits on an open client.
    // A fetch that fails may never have connected, so it releases the server with `abandon` instead.
    const result = fetchWholeBodyOnOpenJob(options) catch |err| {
        finished = true;
        server.abandon();
        return err;
    };
    finished = true;
    try server.finish();
    return result;
}

test "a loopback fetch that never reaches its server releases the server" {
    // Port 1 on loopback is closed, so the fetch fails before the server's accept returns.
    const result = fetchLoopbackAnswerAt(short_plain_answer, "http://127.0.0.1:1/v1/models");
    try std.testing.expectError(error.ConnectionRefused, result);
}

test "fetchWholeBodyOnOpenJob reports a plain body shorter than its Content-Length as cut off" {
    try std.testing.expectError(error.HttpBodyCutOff, fetchOneLoopbackAnswer(short_plain_answer));
}

test "fetchWholeBodyOnOpenJob returns a plain body that matches its Content-Length" {
    const result = try fetchOneLoopbackAnswer("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 11\r\nConnection: close\r\n\r\n{\"data\":[]}");
    try std.testing.expectEqual(std.http.Status.ok, result.status);
}

test "fetchWholeBodyOnOpenJob keeps the status of an error answer whose body is short" {
    const result = try fetchOneLoopbackAnswer("HTTP/1.1 503 Service Unavailable\r\nContent-Type: application/json\r\nContent-Length: 4096\r\nConnection: close\r\n\r\n{\"error\":");
    try std.testing.expectEqual(std.http.Status.service_unavailable, result.status);
}

test "fetchWholeBodyOnOpenJob accepts a complete chunked answer whose Content-Length is wrong" {
    const result = try fetchOneLoopbackAnswer("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\nContent-Length: 4096\r\nConnection: close\r\n\r\nb\r\n{\"data\":[]}\r\n0\r\n\r\n");
    try std.testing.expectEqual(std.http.Status.ok, result.status);
}

test "a fetch on an open job reaches a server on [::1]" {
    const alloc = std.testing.allocator;
    const answer = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 11\r\nConnection: close\r\n\r\n{\"data\":[]}";
    var server = try raw_answer_testing.AnswerServer.startIpv6Loopback(alloc, answer);
    const url = server.url(alloc, "/v1/models") catch |err| {
        server.abandon();
        return err;
    };
    defer alloc.free(url);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const options: std.http.Client.FetchOptions = .{
        .location = .{ .url = url },
        .method = .GET,
        .headers = .{ .accept_encoding = .omit },
        .redirect_behavior = .unhandled,
        .response_writer = &out.writer,
    };
    const result = fetchWholeBodyOnOpenJob(options) catch |err| {
        server.abandon();
        return err;
    };
    try server.finish();
    try std.testing.expect(std.mem.startsWith(u8, url, "http://[::1]:"));
    try std.testing.expectEqual(std.http.Status.ok, result.status);
    try std.testing.expectEqualStrings("{\"data\":[]}", out.written());
}

fn fetchZstdLoopbackAnswer(alloc: std.mem.Allocator, answer: []const u8, out: *std.Io.Writer.Allocating) !std.http.Client.FetchResult {
    var server = try raw_answer_testing.AnswerServer.start(alloc, answer);
    var finished = false;
    errdefer if (!finished) server.abandon();
    const url = try server.url(alloc, "/v1/models");
    defer alloc.free(url);
    const options: std.http.Client.FetchOptions = .{
        .location = .{ .url = url },
        .method = .GET,
        .headers = .{ .accept_encoding = .omit },
        .redirect_behavior = .unhandled,
        .response_writer = &out.writer,
    };
    // The connection closes before `server.finish`: a client that stopped reading early
    // must not leave the server blocked in its write.
    const result = blk: {
        var opened = try openRequestOnJob(fetchMethod(options), try fetchUri(options), fetchRequestOptions(options));
        defer opened.deinit();
        // std refuses a zstd answer unless the request itself accepts zstd; the Accept-Encoding header alone does not.
        opened.request.accept_encoding[@backingInt(std.http.ContentEncoding.zstd)] = true;
        break :blk fetchOnRequest(&opened.request, options, false);
    };
    finished = true;
    try server.finish();
    return result;
}

test "fetchOnRequest decodes a zstd answer into the caller's writer" {
    const alloc = std.testing.allocator;
    // A raw-block zstd frame for {"data":[]}: magic, a single-segment header, then one last raw block.
    const answer = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Encoding: zstd\r\nContent-Length: 20\r\nConnection: close\r\n\r\n" ++
        "\x28\xb5\x2f\xfd\x20\x0b\x59\x00\x00{\"data\":[]}";
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const fetched = try fetchZstdLoopbackAnswer(alloc, answer, &out);
    try std.testing.expectEqual(std.http.Status.ok, fetched.status);
    try std.testing.expectEqualStrings("{\"data\":[]}", out.written());
}

/// The model count in `zstd_models_multiblock`, which decodes to more than one zstd block.
const zstd_models_multiblock_count: usize = 3000;

/// `writeZstdModelsMultiblockJson` as zstd 1.5.7 frames it (`zstd -q -c`). Its two
/// compressed blocks code their sequences with FSE tables, which need more input than 64 bytes.
const zstd_models_multiblock = @embedFile("fixtures/zstd_models_multiblock.zst");

fn writeZstdModelsMultiblockJson(writer: *std.Io.Writer) !void {
    try writer.writeAll("{\"object\":\"list\",\"data\":[");
    for (0..zstd_models_multiblock_count) |index| {
        if (index > 0) try writer.writeByte(',');
        try writer.print("{{\"id\":\"fx/model-{d}\",\"object\":\"model\",\"created\":{d},\"owned_by\":\"fx\"}}", .{
            index % 97,
            1700000000 + (index % 31) * 86400,
        });
    }
    try writer.writeAll("]}");
}

test "fetchOnRequest decodes a multi-block zstd answer with FSE tables" {
    const alloc = std.testing.allocator;
    const answer = std.fmt.comptimePrint(
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Encoding: zstd\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
        .{zstd_models_multiblock.len},
    ) ++ zstd_models_multiblock;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const fetched = try fetchZstdLoopbackAnswer(alloc, answer, &out);
    try std.testing.expectEqual(std.http.Status.ok, fetched.status);

    var expected: std.Io.Writer.Allocating = .init(alloc);
    defer expected.deinit();
    try writeZstdModelsMultiblockJson(&expected.writer);
    // A body longer than one zstd block proves the answer has more than one block.
    try std.testing.expect(expected.written().len > std.compress.zstd.block_size_max);
    try std.testing.expectEqual(expected.written().len, out.written().len);
    try std.testing.expect(std.mem.eql(u8, expected.written(), out.written()));
}

test "fetchOnRequest reports a corrupt zstd answer larger than the loopback buffers without hanging" {
    const alloc = std.testing.allocator;
    const body = try alloc.alloc(u8, 8 * 1024 * 1024);
    defer alloc.free(body);
    @memset(body, 'x');
    const answer = try alloc.print("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Encoding: zstd\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body });
    defer alloc.free(answer);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try std.testing.expectError(error.BadMagic, fetchZstdLoopbackAnswer(alloc, answer, &out));
}

test "usage GET reports a 200 body cut inside its Content-Length as cut off" {
    const alloc = std.testing.allocator;
    var server = try raw_answer_testing.AnswerServer.start(alloc, short_plain_answer);
    const url = try server.url(alloc, "/v1/usage");
    defer alloc.free(url);
    var cancel = std.atomic.Value(bool).init(false);
    const result = fetchUsageGet(alloc, "usage-key", null, .none, url, &cancel);
    try server.finish();
    try std.testing.expectError(error.HttpBodyCutOff, result);
}

test "usage GET returns a whole 200 body" {
    const alloc = std.testing.allocator;
    var server = try raw_answer_testing.AnswerServer.start(alloc, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 11\r\nConnection: close\r\n\r\n{\"data\":[]}");
    const url = try server.url(alloc, "/v1/usage");
    defer alloc.free(url);
    var cancel = std.atomic.Value(bool).init(false);
    const result = fetchUsageGet(alloc, "usage-key", null, .none, url, &cancel);
    try server.finish();
    var fetched = try result;
    defer fetched.deinit(alloc);
    try std.testing.expectEqual(std.http.Status.ok, fetched.status);
    try std.testing.expectEqualStrings("{\"data\":[]}", fetched.body);
}

test "usage GET keeps the status of a 503 whose body is short" {
    const alloc = std.testing.allocator;
    var server = try raw_answer_testing.AnswerServer.start(alloc, "HTTP/1.1 503 Service Unavailable\r\nContent-Type: application/json\r\nContent-Length: 4096\r\nConnection: close\r\n\r\n{\"error\":");
    const url = try server.url(alloc, "/v1/usage");
    defer alloc.free(url);
    var cancel = std.atomic.Value(bool).init(false);
    const result = fetchUsageGet(alloc, "usage-key", null, .none, url, &cancel);
    try server.finish();
    var fetched = try result;
    defer fetched.deinit(alloc);
    try std.testing.expectEqual(std.http.Status.service_unavailable, fetched.status);
}

const usage_canary_bearer = "usage-bearer-canary-3276";
/// Long enough that the body read grows past its first block.
const usage_canary_filler: [3000]u8 = @splat('x');
const usage_canary_body = "{\"error\":{\"message\":\"invalid token " ++ usage_canary_bearer ++ "\",\"detail\":\"" ++ usage_canary_filler[0..] ++ "\"}}";

test "a usage refusal that quotes the bearer is read and freed wiped" {
    // The read's growth gives back blocks by realloc, which shows in every
    // build mode; the wipe in `deinit` shows only in ReleaseFast and ReleaseSmall.
    const answer = std.fmt.comptimePrint("HTTP/1.1 401 Unauthorized\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{usage_canary_body.len}) ++ usage_canary_body;
    var server = try raw_answer_testing.AnswerServer.start(std.testing.allocator, answer);
    const url = try server.url(std.testing.allocator, "/v1/usage");
    defer std.testing.allocator.free(url);
    var cancel = std.atomic.Value(bool).init(false);
    var scan: testing_allocator.ReleaseScan = .{ .needle = usage_canary_bearer };
    const result = fetchUsageGet(scan.allocator(), usage_canary_bearer, null, .none, url, &cancel);
    try server.finish();
    var fetched = try result;
    const read_whole = std.mem.eql(u8, usage_canary_body, fetched.body);
    const status = fetched.status;
    fetched.deinit(scan.allocator());
    try std.testing.expectEqual(std.http.Status.unauthorized, status);
    try std.testing.expect(read_whole);
    try scan.expectWiped();
}

test "a cut-off usage answer that quotes the bearer is freed wiped" {
    // Safe build modes overwrite every block `free` gives back, so the cut-off
    // body's wipe shows only in ReleaseFast and ReleaseSmall builds.
    const answer = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{usage_canary_body.len * 2}) ++ usage_canary_body;
    var server = try raw_answer_testing.AnswerServer.start(std.testing.allocator, answer);
    const url = try server.url(std.testing.allocator, "/v1/usage");
    defer std.testing.allocator.free(url);
    var cancel = std.atomic.Value(bool).init(false);
    var scan: testing_allocator.ReleaseScan = .{ .needle = usage_canary_bearer };
    const result = fetchUsageGet(scan.allocator(), usage_canary_bearer, null, .none, url, &cancel);
    try server.finish();
    try std.testing.expectError(error.HttpBodyCutOff, result);
    try scan.expectWiped();
}

test "usage GET reports a chunked answer cut before its last chunk as HttpChunkTruncated" {
    const alloc = std.testing.allocator;
    var server = try raw_answer_testing.AnswerServer.start(alloc, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\nb\r\n{\"data\":[]}\r\n");
    const url = try server.url(alloc, "/v1/usage");
    defer alloc.free(url);
    var cancel = std.atomic.Value(bool).init(false);
    const result = fetchUsageGet(alloc, "usage-key", null, .none, url, &cancel);
    try server.finish();
    try std.testing.expectError(error.HttpChunkTruncated, result);
}

test "usage GET through a host reports an answer over its size cap as too large" {
    const alloc = std.testing.allocator;
    const body = try alloc.alloc(u8, usage_response_max_bytes + 1);
    defer alloc.free(body);
    @memset(body, 'x');
    const responses = [_]host_transport_testing.FakeTransport.Response{.{ .status = 200, .body = body }};
    var fake: host_transport_testing.FakeTransport = .{ .responses = &responses };
    defer fake.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    try std.testing.expectError(
        error.UsageResponseTooLarge,
        fetchUsageGetThroughHost(alloc, fake.transport(), "usage-key", null, .none, "https://usage.example.test/v1/usage", &cancel, null),
    );
}

test "credits GET reports a 200 body cut inside its Content-Length as cut off" {
    const alloc = std.testing.allocator;
    var server = try raw_answer_testing.AnswerServer.start(alloc, short_plain_answer);
    const url = try server.url(alloc, "/v1/credits");
    defer alloc.free(url);
    const env = try raw_answer_testing.Env.install(alloc, &[_][2][]const u8{.{ e2e_gateway_credits_url_env, url }});
    defer env.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    const result = fetchGatewayGetResultCancellable(alloc, "credits-key", "/v1/credits", &cancel);
    try server.finish();
    try std.testing.expectError(error.HttpBodyCutOff, result);
}

test "credits GET returns a whole 200 body" {
    const alloc = std.testing.allocator;
    var server = try raw_answer_testing.AnswerServer.start(alloc, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 11\r\nConnection: close\r\n\r\n{\"data\":[]}");
    const url = try server.url(alloc, "/v1/credits");
    defer alloc.free(url);
    const env = try raw_answer_testing.Env.install(alloc, &[_][2][]const u8{.{ e2e_gateway_credits_url_env, url }});
    defer env.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    const result = fetchGatewayGetResultCancellable(alloc, "credits-key", "/v1/credits", &cancel);
    try server.finish();
    var fetched = try result;
    defer fetched.deinit(alloc);
    try std.testing.expectEqual(std.http.Status.ok, fetched.status);
    try std.testing.expectEqualStrings("{\"data\":[]}", fetched.body);
}

test "credits GET reads an answer at its size cap, refuses one past it, and wipes both" {
    const alloc = std.testing.allocator;
    const note = "{\"note\":\"SECRET_MARK\"}";
    inline for (.{ credits_response_max_bytes, credits_response_max_bytes + 1 }) |body_len| {
        errdefer std.debug.print("failed body length: {d}\n", .{body_len});
        const head = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{body_len});
        const answer = try alloc.alloc(u8, head.len + body_len);
        defer alloc.free(answer);
        @memcpy(answer[0..head.len], head);
        @memset(answer[head.len..], ' ');
        @memcpy(answer[head.len..][0..note.len], note);
        var server = try raw_answer_testing.AnswerServer.start(alloc, answer);
        const url = try server.url(alloc, "/v1/credits");
        defer alloc.free(url);
        const env = try raw_answer_testing.Env.install(alloc, &[_][2][]const u8{.{ e2e_gateway_credits_url_env, url }});
        defer env.deinit();
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        var cancel = std.atomic.Value(bool).init(false);
        const result = fetchGatewayGetResultCancellable(scan.allocator(), "credits-key", "/v1/credits", &cancel);
        try server.finish();
        if (body_len > credits_response_max_bytes) {
            try std.testing.expectError(error.GatewayJsonResponseTooLarge, result);
        } else {
            var fetched = try result;
            const fetched_len = fetched.body.len;
            fetched.deinit(scan.allocator());
            try std.testing.expectEqual(@as(usize, body_len), fetched_len);
        }
        try scan.expectWiped();
    }
}

test "API key validator GET keeps status 200 for a 200 body cut inside its Content-Length" {
    const alloc = std.testing.allocator;
    var server = try raw_answer_testing.AnswerServer.start(alloc, short_plain_answer);
    const url = try server.url(alloc, "/v1/models");
    defer alloc.free(url);
    const env = try raw_answer_testing.Env.install(alloc, &[_][2][]const u8{.{ e2e_gateway_credits_url_env, url }});
    defer env.deinit();
    const result = fetchGatewayGetResult(alloc, "validator-key", "/v1/models");
    try server.finish();
    var fetched = try result;
    defer fetched.deinit(alloc);
    try std.testing.expectEqual(std.http.Status.ok, fetched.status);
}

/// A refusal whose body quotes the key the request sent.
const echoing_unauthorized_answer = std.fmt.comptimePrint("HTTP/1.1 401 Unauthorized\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ echoing_error_body.len, echoing_error_body });
const echoing_error_body = "{\"error\":{\"message\":\"refused SECRET_MARK\"}}";

test "API key validator GET wipes its client's blocks and an error body that quotes the key" {
    const cases = [_]struct { answer: []const u8, status: std.http.Status }{
        .{ .answer = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 11\r\nConnection: close\r\n\r\n{\"data\":[]}", .status = .ok },
        .{ .answer = "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}", .status = .internal_server_error },
        .{ .answer = echoing_unauthorized_answer, .status = .unauthorized },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{@tagName(case.status)});
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        var head: raw_answer_testing.AnswerServer.RequestHead = .{};
        var server = try raw_answer_testing.AnswerServer.startCapturing(std.testing.allocator, case.answer, &head);
        const url = try server.url(std.testing.allocator, "/v1/models");
        defer std.testing.allocator.free(url);
        const env = try raw_answer_testing.Env.install(std.testing.allocator, &[_][2][]const u8{.{ e2e_gateway_credits_url_env, url }});
        defer env.deinit();
        const fetched = fetchGatewayGetResult(scan.allocator(), "SECRET_MARK", "/v1/models");
        try server.finish();
        var result = try fetched;
        const status = result.status;
        result.deinit(scan.allocator());
        try std.testing.expectEqual(case.status, status);
        try std.testing.expect(std.mem.find(u8, head.bytes(), "authorization: Bearer SECRET_MARK") != null);
        try scan.expectWiped();
    }
}

fn readLoopbackGatewayRequest(zio: std.Io, stream: std.Io.net.Stream, fixture: *LoopbackGatewayFixture) !void {
    var socket_buffer: [4096]u8 = undefined;
    var reader = stream.reader(zio, &socket_buffer);
    var request: [16 * 1024]u8 = undefined;
    var header_len: usize = 0;

    while (header_len < request.len) {
        request[header_len] = reader.interface.takeByte() catch |err| switch (err) {
            error.EndOfStream => return error.TestRequestClosedEarly,
            else => return err,
        };
        header_len += 1;
        if (!std.mem.endsWith(u8, request[0..header_len], "\r\n\r\n")) continue;

        const headers = request[0 .. header_len - 4];
        fixture.captureRequestHeaders(headers);
        if (loopbackContentLength(headers)) |content_length| {
            reader.interface.discardAll(content_length) catch |err| switch (err) {
                error.EndOfStream => return error.TestRequestClosedEarly,
                else => return err,
            };
        }
        return;
    }

    return error.TestRequestTooLarge;
}

fn rawHeaderValue(headers: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, headers, "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        const colon_index = std.mem.findScalar(u8, line, ':') orelse continue;
        const header_name = std.mem.trim(u8, line[0..colon_index], " \t");
        if (!std.ascii.eqlIgnoreCase(header_name, name)) continue;
        return std.mem.trim(u8, line[colon_index + 1 ..], " \t");
    }
    return null;
}

const keep_alive_sse_payload =
    "data: {\"type\":\"text-delta\",\"id\":\"answer\",\"delta\":\"ok\"}\n\n" ++
    "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n\n";

/// A reply whose finish confirms the Gateway's $0.012 debit.
const priced_sse_payload =
    "data: {\"type\":\"text-delta\",\"id\":\"answer\",\"delta\":\"ok\"}\n\n" ++
    "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"},\"providerMetadata\":{\"gateway\":{\"generationId\":\"" ++ charge_generation_id ++ "\",\"gatewayCost\":\"0.012\"}}}\n\n";

/// Larger than the client's transfer buffer, so it cannot all be read ahead
/// while the terminal SSE event is parsed.
const keep_alive_padding = text_utils.repeat(":", 66 * 1024);

fn readKeepAliveRequest(reader: *std.Io.Reader) !void {
    var header_buf: [16 * 1024]u8 = undefined;
    var header_len: usize = 0;
    while (header_len < header_buf.len) {
        header_buf[header_len] = try reader.takeByte();
        header_len += 1;
        if (std.mem.endsWith(u8, header_buf[0..header_len], "\r\n\r\n")) break;
    } else {
        return error.TestRequestTooLarge;
    }
    if (loopbackContentLength(header_buf[0 .. header_len - 4])) |content_length| {
        try reader.discardAll(content_length);
    }
}

fn writeKeepAliveResponse(zio: std.Io, stream: std.Io.net.Stream) !void {
    var head_buf: [512]u8 = undefined;
    const head_events = try std.mem.print(
        &head_buf,
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n{x}\r\n{s}\r\n",
        .{ keep_alive_sse_payload.len, keep_alive_sse_payload },
    );
    try writeLoopbackGatewayBytes(zio, stream, head_events);
    // Trailing padding arrives late and exceeds the client's transfer
    // buffer, so the body is provably unread when SSE consumption finishes:
    // only the client-side drain can return this connection to the pool.
    io_mod.sleep(150 * std.time.ns_per_ms);
    var tail_head_buf: [64]u8 = undefined;
    const tail_head = try std.mem.print(&tail_head_buf, "{x}\r\n", .{keep_alive_padding.len});
    try writeLoopbackGatewayBytes(zio, stream, tail_head);
    try writeLoopbackGatewayBytes(zio, stream, keep_alive_padding);
    try writeLoopbackGatewayBytes(zio, stream, "\r\n0\r\n\r\n");
}

fn loopbackContentLength(headers: []const u8) ?usize {
    var lines = std.mem.splitSequence(u8, headers, "\r\n");
    while (lines.next()) |line| {
        const name = "content-length:";
        if (line.len < name.len or !std.ascii.eqlIgnoreCase(line[0..name.len], name)) continue;
        return std.fmt.parseInt(usize, std.mem.trim(u8, line[name.len..], " \t"), 10) catch null;
    }
    return null;
}

fn writeLoopbackGatewayBytes(zio: std.Io, stream: std.Io.net.Stream, bytes: []const u8) !void {
    var buffer: [4096]u8 = undefined;
    var writer = stream.writer(zio, &buffer);
    try writer.interface.writeAll(bytes);
    try writer.interface.flush();
}

test "loopback gateway fixture cleanup joins without a client" {
    var fixture = try LoopbackGatewayFixture.init(.success, 0);
    defer fixture.deinit();
    try fixture.start();
    try std.testing.expect(fixture.waitForAcceptStart(1000));

    fixture.deinit();

    try std.testing.expect(fixture.failure == null);
    try std.testing.expect(fixture.thread == null);
    try std.testing.expect(!fixture.server_open);
}

fn expectBoundedLoopbackTimeout(
    mode: LoopbackGatewayMode,
    payload: []const u8,
    retry_count: usize,
    deadline_ms: i64,
    hold_ms: u64,
    max_elapsed_ms: i64,
) !void {
    const zio = io_mod.getIo();
    var fixture = try LoopbackGatewayFixture.init(mode, hold_ms);
    defer fixture.deinit();
    try fixture.start();
    try std.testing.expect(fixture.waitForAcceptStart(5000));

    const url = try std.testing.allocator.print("http://127.0.0.1:{d}/chat", .{fixture.port()});
    defer std.testing.allocator.free(url);

    var cancel_flag = std.atomic.Value(bool).init(false);
    const started = std.Io.Clock.Timestamp.now(zio, .awake);
    const request_result = streamGatewayRequiredToolCompletionBounded(
        std.testing.allocator,
        .{
            .api_key = "test-key",
            .model = "test/model",
            .retry_count = retry_count,
            .chat_url = url,
            .payload = payload,
        },
        testAwakeDeadlineAfter(deadline_ms),
        &cancel_flag,
    );
    const elapsed_ms = started.durationTo(std.Io.Clock.Timestamp.now(zio, .awake)).raw.toMilliseconds();

    fixture.deinit();

    try std.testing.expectError(error.Timeout, request_result);
    if (fixture.failure) |err| return err;
    try std.testing.expect(fixture.accepted.load(.seq_cst));
    try std.testing.expect(fixture.reached_stage.load(.seq_cst));
    try std.testing.expect(elapsed_ms < max_elapsed_ms);
}

fn expectBoundedLoopbackCancellation(
    mode: LoopbackGatewayMode,
    payload: []const u8,
    use_tls: bool,
    cancel_after_stage_ms: u64,
    hold_ms: u64,
) !void {
    var fixture = try LoopbackGatewayFixture.init(mode, hold_ms);
    defer fixture.deinit();
    try fixture.start();
    try std.testing.expect(fixture.waitForAcceptStart(5000));

    const scheme = if (use_tls) "https" else "http";
    const url = try std.testing.allocator.print("{s}://127.0.0.1:{d}/chat", .{ scheme, fixture.port() });
    defer std.testing.allocator.free(url);

    var cancel_flag = std.atomic.Value(bool).init(false);
    var request_done = std.atomic.Value(bool).init(false);
    const Cancel = struct {
        fn run(
            server_fixture: *LoopbackGatewayFixture,
            flag: *std.atomic.Value(bool),
            done: *std.atomic.Value(bool),
            delay_ms: u64,
        ) void {
            if (!server_fixture.waitForStageOrDone(done)) return;
            LoopbackGatewayFixture.sleepBlocking(delay_ms);
            if (done.load(.seq_cst)) return;
            flag.store(true, .seq_cst);
        }
    };
    const cancel_thread = try std.Thread.spawn(
        .{},
        Cancel.run,
        .{ &fixture, &cancel_flag, &request_done, cancel_after_stage_ms },
    );

    const request_result = streamGatewayRequiredToolCompletionBounded(
        std.testing.allocator,
        .{
            .api_key = "test-key",
            .model = "test/model",
            .retry_count = 1,
            .chat_url = url,
            .payload = payload,
        },
        testAwakeDeadlineAfter(5000),
        &cancel_flag,
    );

    request_done.store(true, .seq_cst);
    cancel_thread.join();
    // An open the request walked away from stops while the server still
    // stalls it.
    try waitForOwnClientOpenJobs();
    fixture.deinit();

    try std.testing.expectError(error.Cancelled, request_result);
    if (fixture.failure) |err| return err;
    try std.testing.expect(fixture.accepted.load(.seq_cst));
    try std.testing.expect(fixture.reached_stage.load(.seq_cst));
}

test "bounded stream admission rejects cancellation before expiry without starting work" {
    var cancel_flag = std.atomic.Value(bool).init(true);
    var probe = BoundedProbe{
        .alloc = std.testing.allocator,
        .cancel_flag = &cancel_flag,
        .mode = .success,
    };

    try std.testing.expectError(
        error.Cancelled,
        runBoundedStreamOperation(std.testing.allocator, &cancel_flag, testAwakeDeadlineAfter(-1), null, &probe),
    );
    try std.testing.expectEqual(@as(usize, 0), probe.request_starts);
    try std.testing.expectEqual(@as(usize, 0), probe.active_tasks);
    try std.testing.expectEqual(@as(usize, 0), probe.network_opens);
}

test "bounded stream admission rejects expiry without starting work" {
    var cancel_flag = std.atomic.Value(bool).init(false);
    var probe = BoundedProbe{
        .alloc = std.testing.allocator,
        .cancel_flag = &cancel_flag,
        .mode = .success,
    };

    try std.testing.expectError(
        error.Timeout,
        runBoundedStreamOperation(std.testing.allocator, &cancel_flag, testAwakeDeadlineAfter(-1), null, &probe),
    );
    try std.testing.expectEqual(@as(usize, 0), probe.request_starts);
    try std.testing.expectEqual(@as(usize, 0), probe.active_tasks);
    try std.testing.expectEqual(@as(usize, 0), probe.network_opens);
}

test "bounded stream returns a request result and joins control branches" {
    var cancel_flag = std.atomic.Value(bool).init(false);
    var probe = BoundedProbe{
        .alloc = std.testing.allocator,
        .cancel_flag = &cancel_flag,
        .mode = .success,
    };

    var result = try runBoundedStreamOperation(std.testing.allocator, &cancel_flag, testAwakeDeadlineAfter(1000), null, &probe);
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("ok", result.completion.content.?);
    try std.testing.expectEqual(types.ProviderFinishReason.stop, result.completion.finish_reason.?);
    try std.testing.expectEqual(@as(usize, 1), probe.request_starts);
    try std.testing.expectEqual(@as(usize, 0), probe.active_tasks);
}

test "bounded stream deadline cancels and joins every blocked request stage" {
    inline for (std.meta.tags(BoundedProbeStage)) |stage| {
        errdefer std.debug.print("failed case: {t}\n", .{stage});
        var cancel_flag = std.atomic.Value(bool).init(false);
        var probe = BoundedProbe{
            .alloc = std.testing.allocator,
            .cancel_flag = &cancel_flag,
            .mode = .wait,
            .stage = stage,
        };

        try std.testing.expectError(
            error.Timeout,
            runBoundedStreamOperation(std.testing.allocator, &cancel_flag, testAwakeDeadlineAfter(1), null, &probe),
        );
        try std.testing.expectEqual(stage, probe.reached_stage.?);
        try std.testing.expectEqual(@as(usize, 0), probe.active_tasks);
    }
}

test "bounded stream deadline does not depend on async capacity" {
    const previous_async_limit = std.testing.io_instance.async_limit;
    std.testing.io_instance.setAsyncLimit(.nothing);
    defer std.testing.io_instance.setAsyncLimit(previous_async_limit);

    var cancel_flag = std.atomic.Value(bool).init(false);
    var done: std.Io.Event = .unset;
    const Watchdog = struct {
        fn run(flag: *std.atomic.Value(bool), operation_done: *std.Io.Event) void {
            operation_done.waitTimeout(io_mod.getIo(), .{ .duration = .{ .raw = .fromMilliseconds(250), .clock = .awake } }) catch |err| switch (err) {
                error.Timeout => flag.store(true, .seq_cst),
                error.Canceled => {},
            };
        }
    };
    const watchdog = try std.Thread.spawn(.{}, Watchdog.run, .{ &cancel_flag, &done });
    defer {
        done.set(io_mod.getIo());
        watchdog.join();
    }

    var probe = BoundedProbe{
        .alloc = std.testing.allocator,
        .cancel_flag = &cancel_flag,
        .mode = .wait,
    };
    try std.testing.expectError(
        error.Timeout,
        runBoundedStreamOperation(std.testing.allocator, &cancel_flag, testAwakeDeadlineAfter(1), null, &probe),
    );
    done.set(io_mod.getIo());
    try std.testing.expectEqual(@as(usize, 0), probe.active_tasks);
}

test "bounded stream traces deadline termination" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "bounded-deadline.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "stream");

    var cancel_flag = std.atomic.Value(bool).init(false);
    var probe = BoundedProbe{
        .alloc = alloc,
        .cancel_flag = &cancel_flag,
        .mode = .wait,
    };
    try std.testing.expectError(
        error.Timeout,
        runBoundedStreamOperation(alloc, &cancel_flag, testAwakeDeadlineAfter(1), null, &probe),
    );

    debug_trace.shutdown();
    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "bounded termination cause=deadline") != null);
}

test "bounded stream cancellation cancels and joins every blocked request stage" {
    const Flip = struct {
        fn run(entered: *std.Io.Event, flag: *std.atomic.Value(bool)) void {
            // A plain thread is never cancelled; a timeout still sets the flag
            // so the `reached_stage` check fails instead of hanging.
            entered.waitTimeout(io_mod.getIo(), test_open_wait_limit) catch {};
            flag.store(true, .seq_cst);
        }
    };

    inline for (std.meta.tags(BoundedProbeStage)) |stage| {
        errdefer std.debug.print("failed case: {t}\n", .{stage});
        var cancel_flag = std.atomic.Value(bool).init(false);
        var probe = BoundedProbe{
            .alloc = std.testing.allocator,
            .cancel_flag = &cancel_flag,
            .mode = .wait,
            .stage = stage,
        };
        const thread = try std.Thread.spawn(.{}, Flip.run, .{ &probe.entered, &cancel_flag });
        const result = runBoundedStreamOperation(std.testing.allocator, &cancel_flag, testAwakeDeadlineAfter(1000), null, &probe);
        probe.entered.set(io_mod.getIo());
        thread.join();

        try std.testing.expectError(error.Cancelled, result);
        try std.testing.expectEqual(stage, probe.reached_stage.?);
        try std.testing.expectEqual(@as(usize, 0), probe.active_tasks);
    }
}

test "bounded stream cancellation wins when observable while deadline cleanup completes" {
    var cancel_flag = std.atomic.Value(bool).init(false);
    var probe = BoundedProbe{
        .alloc = std.testing.allocator,
        .cancel_flag = &cancel_flag,
        .mode = .wait_and_mark_cancel_when_task_is_cancelled,
    };

    try std.testing.expectError(
        error.Cancelled,
        runBoundedStreamOperation(std.testing.allocator, &cancel_flag, testAwakeDeadlineAfter(1), null, &probe),
    );
    try std.testing.expect(cancel_flag.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), probe.active_tasks);
}

test "bounded stream discards a successful result when cancellation wins before return" {
    var cancel_flag = std.atomic.Value(bool).init(false);
    var probe = BoundedProbe{
        .alloc = std.testing.allocator,
        .cancel_flag = &cancel_flag,
        .mode = .success_and_cancel,
    };

    try std.testing.expectError(
        error.Cancelled,
        runBoundedStreamOperation(std.testing.allocator, &cancel_flag, testAwakeDeadlineAfter(1000), null, &probe),
    );
    try std.testing.expectEqual(@as(usize, 0), probe.active_tasks);
}

test "a bounded stream that a stop discards after its finish keeps the confirmed price" {
    var cancel_flag = std.atomic.Value(bool).init(false);
    var kept: ?session_usage.Receipt = null;
    var probe = BoundedProbe{
        .alloc = std.testing.allocator,
        .cancel_flag = &cancel_flag,
        .mode = .success_and_cancel,
        .confirmed_price = true,
    };

    try std.testing.expectError(
        error.Cancelled,
        runBoundedStreamOperation(std.testing.allocator, &cancel_flag, testAwakeDeadlineAfter(1000), &kept, &probe),
    );
    const receipt = kept orelse return error.TestExpectedKeptReceipt;
    const reply = receipt.reply("gateway", .metered);
    try expectUsd("0.012", reply.source.?.price);
    try std.testing.expectEqualStrings(charge_generation_id, reply.source.?.request_id.?);
}

/// Stops a pooled request after its finish is read, before its body drains.
/// The drain's watch does not start, so the request's own watch sees the stop
/// first, as it does whenever it wakes before the drain's watch.
const StopDuringPoolDrain = struct {
    var cancel_flag = std.atomic.Value(bool).init(false);

    fn stop() void {
        test_cancel_watcher_spawn_error = error.TestDrainWatcherNotStarted;
        cancel_flag.store(true, .seq_cst);
    }
};

test "a stop while a pooled stream drains after its finish keeps the confirmed price" {
    var harness = try ConnectionSetupHarness.init(.priced_finish_open_body, false);
    defer harness.deinit();
    try harness.start();

    var pool: http_pool.HttpPool = undefined;
    pool.init(std.testing.allocator);
    defer _ = pool.deinit();

    StopDuringPoolDrain.cancel_flag.store(false, .seq_cst);
    test_before_pool_drain = StopDuringPoolDrain.stop;
    defer test_before_pool_drain = null;
    defer test_cancel_watcher_spawn_error = null;

    var kept: ?session_usage.Receipt = null;
    var callback_ctx: u8 = 0;
    const result = streamGatewayCompletionCore(
        std.testing.allocator,
        .{
            .api_key = "test-key",
            .model = "test/model",
            .retry_count = 1,
            .chat_url = harness.url,
            .payload = "{}",
            .shared_pool = &pool,
            .stopped_receipt = &kept,
        },
        @ptrCast(&callback_ctx),
        discardConnectionSetupTestChunk,
        null,
        &StopDuringPoolDrain.cancel_flag,
        null,
        true,
    );

    try std.testing.expectError(error.Cancelled, result);
    const receipt = kept orelse return error.TestExpectedKeptReceipt;
    const reply = receipt.reply("gateway", .metered);
    try expectUsd("0.012", reply.source.?.price);
    try std.testing.expectEqualStrings(charge_generation_id, reply.source.?.request_id.?);
    harness.fixture.deinit();
    if (harness.fixture.failure) |err| return err;
}

test "bounded gateway cancellation joins a real TLS handshake stall" {
    try expectBoundedLoopbackCancellation(.tls_handshake_stall, "{}", true, 20, 1200);
}

test "bounded gateway cancellation joins a blocked real request send" {
    const payload = try std.testing.allocator.alloc(u8, 32 * 1024 * 1024);
    defer std.testing.allocator.free(payload);
    @memset(payload, 'x');

    try expectBoundedLoopbackCancellation(.request_send_stall, payload, false, 100, 500);
}

test "bounded gateway cancellation joins a real response head stall" {
    try expectBoundedLoopbackCancellation(.response_head_stall, "{}", false, 20, 500);
}

test "bounded gateway cancellation joins a real response body stall" {
    try expectBoundedLoopbackCancellation(.response_body_stall, "{}", false, 20, 500);
}

test "bounded gateway progress does not extend the absolute deadline" {
    try expectBoundedLoopbackTimeout(.response_body_progress, "{}", 1, 250, 300, 1500);
}

test "delivery certainty stays definitely unsent when request setup fails" {
    var delivery = DeliveryCertainty.init();
    var cancel_flag = std.atomic.Value(bool).init(false);
    const result = streamGatewayCompletion(
        std.testing.allocator,
        .{
            .api_key = "test-key",
            .model = "test/model",
            .retry_count = 1,
            .chat_url = "not a valid URL",
            .payload = "{}",
            .delivery = &delivery,
        },
        @ptrCast(&bounded_stream_discard_ctx),
        discardBoundedContent,
        null,
        &cancel_flag,
    );
    if (result) |value| {
        var owned = value;
        owned.deinit(std.testing.allocator);
        return error.TestExpectedGatewayFailure;
    } else |_| {}
    try std.testing.expectEqual(
        DeliveryCertainty.State.definitely_unsent,
        delivery.load(),
    );
}

test "delivery certainty becomes possibly sent before response head" {
    // The server holds the response head well past the deadline, and the
    // deadline leaves a slow runner time to connect and send the request
    // first; a deadline that ends before the send finds it definitely unsent.
    var fixture = try LoopbackGatewayFixture.init(.response_head_stall, 1000);
    defer fixture.deinit();
    try fixture.start();
    try std.testing.expect(fixture.waitForAcceptStart(5000));
    const url = try std.testing.allocator.print(
        "http://127.0.0.1:{d}/chat",
        .{fixture.port()},
    );
    defer std.testing.allocator.free(url);

    var delivery = DeliveryCertainty.init();
    var cancel_flag = std.atomic.Value(bool).init(false);
    try std.testing.expectError(
        error.Timeout,
        streamGatewayRequiredToolCompletionBounded(
            std.testing.allocator,
            .{
                .api_key = "test-key",
                .model = "test/model",
                .retry_count = 1,
                .chat_url = url,
                .payload = "{}",
                .delivery = &delivery,
            },
            testAwakeDeadlineAfter(250),
            &cancel_flag,
        ),
    );
    try std.testing.expectEqual(
        DeliveryCertainty.State.possibly_sent,
        delivery.load(),
    );
}

test "server error response preserves delivery ambiguity" {
    var fixture = try LoopbackGatewayFixture.init(.retry_once, 0);
    defer fixture.deinit();
    try fixture.start();
    try std.testing.expect(fixture.waitForAcceptStart(5000));
    const url = try std.testing.allocator.print(
        "http://127.0.0.1:{d}/chat",
        .{fixture.port()},
    );
    defer std.testing.allocator.free(url);

    var delivery = DeliveryCertainty.init();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var result = try streamGatewayRequiredToolCompletionBounded(
        std.testing.allocator,
        .{
            .api_key = "test-key",
            .model = "test/model",
            .retry_count = 1,
            .chat_url = url,
            .payload = "{}",
            .delivery = &delivery,
        },
        testAwakeDeadlineAfter(1000),
        &cancel_flag,
    );
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(std.http.Status.service_unavailable, result.status);
    try std.testing.expect(result.completion.delivery_ambiguous);
    try std.testing.expectEqual(
        DeliveryCertainty.State.possibly_sent,
        delivery.load(),
    );
}

test "bounded gateway retry sleep uses the original absolute deadline" {
    try expectBoundedLoopbackTimeout(.retry_once, "{}", 2, 250, 0, 1500);
}

test "usage GET cancellation interrupts TLS setup" {
    var fixture = try LoopbackGatewayFixture.init(.tls_handshake_stall, 1500);
    defer fixture.deinit();
    try fixture.start();
    try std.testing.expect(fixture.waitForAcceptStart(5000));
    const url = try std.testing.allocator.print(
        "https://127.0.0.1:{d}/v1/report",
        .{fixture.port()},
    );
    defer std.testing.allocator.free(url);

    var cancel_flag = std.atomic.Value(bool).init(false);
    var request_done = std.atomic.Value(bool).init(false);
    const Cancel = struct {
        fn run(
            server_fixture: *LoopbackGatewayFixture,
            flag: *std.atomic.Value(bool),
            done: *std.atomic.Value(bool),
        ) void {
            if (!server_fixture.waitForStageOrDone(done)) return;
            LoopbackGatewayFixture.sleepBlocking(20);
            if (!done.load(.seq_cst)) flag.store(true, .seq_cst);
        }
    };
    const cancel_thread = try std.Thread.spawn(
        .{},
        Cancel.run,
        .{ &fixture, &cancel_flag, &request_done },
    );
    const started = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    const result = fetchUsageGet(
        std.testing.allocator,
        "test-key",
        null,
        .none,
        url,
        &cancel_flag,
    );
    const elapsed_ms = started.durationTo(
        std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake),
    ).raw.toMilliseconds();
    request_done.store(true, .seq_cst);
    cancel_thread.join();
    fixture.deinit();

    try std.testing.expectError(error.Cancelled, result);
    try waitForOwnClientOpenJobs();
    try std.testing.expect(elapsed_ms < 1000);
}

test "gateway retry sleep rejects cancellation before waiting" {
    var cancel_flag = std.atomic.Value(bool).init(true);
    try std.testing.expectError(
        error.Cancelled,
        sleepGatewayRetry(std.time.ns_per_s, &cancel_flag),
    );
}

fn expectDirectLoopbackCancellation(
    mode: LoopbackGatewayMode,
    payload: []const u8,
    cancel_after_stage_ms: u64,
    hold_ms: u64,
    max_elapsed_ms: i64,
) !void {
    const zio = io_mod.getIo();
    var fixture = try LoopbackGatewayFixture.init(mode, hold_ms);
    defer fixture.deinit();
    try fixture.start();
    try std.testing.expect(fixture.waitForAcceptStart(5000));

    const url = try std.testing.allocator.print("http://127.0.0.1:{d}/chat", .{fixture.port()});
    defer std.testing.allocator.free(url);

    var cancel_flag = std.atomic.Value(bool).init(false);
    var request_done = std.atomic.Value(bool).init(false);
    const Cancel = struct {
        fn run(
            server_fixture: *LoopbackGatewayFixture,
            flag: *std.atomic.Value(bool),
            done: *std.atomic.Value(bool),
            delay_ms: u64,
        ) void {
            if (!server_fixture.waitForStageOrDone(done)) return;
            LoopbackGatewayFixture.sleepBlocking(delay_ms);
            if (!done.load(.seq_cst)) flag.store(true, .seq_cst);
        }
    };
    const cancel_thread = try std.Thread.spawn(.{}, Cancel.run, .{
        &fixture,
        &cancel_flag,
        &request_done,
        cancel_after_stage_ms,
    });

    const Noop = struct {
        fn onChunk(_: *anyopaque, _: []const u8) void {}
    };
    var callback_ctx: u8 = 0;
    const started = std.Io.Clock.Timestamp.now(zio, .awake);
    const result = streamGatewayCompletionCore(
        std.testing.allocator,
        .{
            .api_key = "test-key",
            .model = "test/model",
            .retry_count = 1,
            .chat_url = url,
            .payload = payload,
        },
        @ptrCast(&callback_ctx),
        Noop.onChunk,
        null,
        &cancel_flag,
        null,
        true,
    );
    const elapsed_ms = started.durationTo(std.Io.Clock.Timestamp.now(zio, .awake)).raw.toMilliseconds();

    request_done.store(true, .seq_cst);
    cancel_thread.join();
    fixture.deinit();

    if (result) |value| {
        var owned = value;
        owned.deinit(std.testing.allocator);
        return error.TestExpectedCancellation;
    } else |err| {
        try std.testing.expectEqual(error.Cancelled, err);
    }
    if (fixture.failure) |err| return err;
    try std.testing.expect(cancel_flag.load(.seq_cst));
    try std.testing.expect(elapsed_ms < max_elapsed_ms);
}

test "direct gateway cancellation closes a stalled response body promptly" {
    try expectDirectLoopbackCancellation(.response_body_stall, "{}", 20, 800, 500);
}

test "direct gateway times out only while awaiting the response head" {
    const zio = io_mod.getIo();
    var fixture = try LoopbackGatewayFixture.init(.response_head_stall, 500);
    defer fixture.deinit();
    try fixture.start();
    try std.testing.expect(fixture.waitForAcceptStart(5000));

    const url = try std.testing.allocator.print("http://127.0.0.1:{d}/chat", .{fixture.port()});
    defer std.testing.allocator.free(url);
    const Noop = struct {
        fn onChunk(_: *anyopaque, _: []const u8) void {}
    };
    var callback_ctx: u8 = 0;
    var cancel_flag = std.atomic.Value(bool).init(false);
    var delivery = DeliveryCertainty.init();
    const started = std.Io.Clock.Timestamp.now(zio, .awake);
    const result = streamGatewayCompletionCoreWithOptions(
        std.testing.allocator,
        .{
            .api_key = "test-key",
            .model = "test/model",
            .retry_count = 1,
            .chat_url = url,
            .payload = "{}",
            .delivery = &delivery,
        },
        @ptrCast(&callback_ctx),
        Noop.onChunk,
        null,
        &cancel_flag,
        null,
        true,
        .{ .response_head_timing = .{ .timeout_ms = 80 } },
    );
    const elapsed_ms = started.durationTo(std.Io.Clock.Timestamp.now(zio, .awake)).raw.toMilliseconds();

    fixture.deinit();
    try std.testing.expectError(error.Timeout, result);
    if (fixture.failure) |err| return err;
    try std.testing.expectEqual(DeliveryCertainty.State.possibly_sent, delivery.load());
    try std.testing.expect(elapsed_ms < 500);
}

test "direct gateway response head timeout does not limit a delayed SSE body" {
    const zio = io_mod.getIo();
    var fixture = try LoopbackGatewayFixture.init(.response_body_delayed_success, 150);
    defer fixture.deinit();
    try fixture.start();
    try std.testing.expect(fixture.waitForAcceptStart(5000));

    const url = try std.testing.allocator.print("http://127.0.0.1:{d}/chat", .{fixture.port()});
    defer std.testing.allocator.free(url);
    const Noop = struct {
        fn onChunk(_: *anyopaque, _: []const u8) void {}
    };
    var callback_ctx: u8 = 0;
    var cancel_flag = std.atomic.Value(bool).init(false);
    const started = std.Io.Clock.Timestamp.now(zio, .awake);
    var result = try streamGatewayCompletionCoreWithOptions(
        std.testing.allocator,
        .{
            .api_key = "test-key",
            .model = "test/model",
            .retry_count = 1,
            .chat_url = url,
            .payload = "{}",
        },
        @ptrCast(&callback_ctx),
        Noop.onChunk,
        null,
        &cancel_flag,
        null,
        true,
        .{ .response_head_timing = .{ .timeout_ms = 40 } },
    );
    defer result.deinit(std.testing.allocator);
    const elapsed_ms = started.durationTo(std.Io.Clock.Timestamp.now(zio, .awake)).raw.toMilliseconds();

    fixture.deinit();
    if (fixture.failure) |err| return err;
    try std.testing.expectEqual(std.http.Status.ok, result.status);
    try std.testing.expectEqualStrings("ok", result.completion.content.?);
    try std.testing.expect(elapsed_ms >= 100);
}

test "direct gateway cancellation closes a stalled request send promptly" {
    const payload = try std.testing.allocator.alloc(u8, 32 * 1024 * 1024);
    defer std.testing.allocator.free(payload);
    @memset(payload, 'x');

    try expectDirectLoopbackCancellation(.request_send_stall, payload, 100, 5000, 2000);
}

test "direct gateway fails fast when cancellation watcher cannot start" {
    var fixture = try LoopbackGatewayFixture.init(.request_send_stall, 1000);
    defer fixture.deinit();
    try fixture.start();
    try std.testing.expect(fixture.waitForAcceptStart(5000));

    const url = try std.testing.allocator.print("http://127.0.0.1:{d}/chat", .{fixture.port()});
    defer std.testing.allocator.free(url);

    test_cancel_watcher_spawn_error = error.TestCancelWatcherSpawnFailed;
    defer test_cancel_watcher_spawn_error = null;

    const Noop = struct {
        fn onChunk(_: *anyopaque, _: []const u8) void {}
    };
    var callback_ctx: u8 = 0;
    var cancel_flag = std.atomic.Value(bool).init(false);
    const started = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    const result = streamGatewayCompletionCore(
        std.testing.allocator,
        .{
            .api_key = "test-key",
            .model = "test/model",
            .retry_count = 1,
            .chat_url = url,
            .payload = "{}",
        },
        @ptrCast(&callback_ctx),
        Noop.onChunk,
        null,
        &cancel_flag,
        null,
        true,
    );
    const elapsed_ms = started.durationTo(std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake)).raw.toMilliseconds();

    fixture.deinit();

    try std.testing.expectError(error.TestCancelWatcherSpawnFailed, result);
    if (fixture.failure) |err| return err;
    try std.testing.expect(elapsed_ms < 500);
}

test "direct gateway core callbacks stay on the invoking thread" {
    var fixture = try LoopbackGatewayFixture.init(.success, 100);
    defer fixture.deinit();
    try fixture.start();
    try std.testing.expect(fixture.waitForAcceptStart(5000));

    const url = try std.testing.allocator.print("http://127.0.0.1:{d}/chat", .{fixture.port()});
    defer std.testing.allocator.free(url);

    const CallbackCapture = struct {
        expected_thread: std.Thread.Id,
        observed_thread: ?std.Thread.Id = null,
        chunk_count: usize = 0,

        fn onChunk(raw: *anyopaque, _: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.observed_thread = std.Thread.getCurrentId();
            self.chunk_count += 1;
        }
    };
    var capture = CallbackCapture{ .expected_thread = std.Thread.getCurrentId() };
    var cancel_flag = std.atomic.Value(bool).init(false);
    var result = try streamGatewayCompletionCore(
        std.testing.allocator,
        .{
            .api_key = "test-key",
            .model = "test/model",
            .retry_count = 1,
            .chat_url = url,
            .payload = "{}",
        },
        @ptrCast(&capture),
        CallbackCapture.onChunk,
        null,
        &cancel_flag,
        null,
        false,
    );
    defer result.deinit(std.testing.allocator);
    fixture.deinit();

    if (fixture.failure) |err| return err;
    try std.testing.expectEqualStrings("ok", result.completion.content.?);
    try std.testing.expectEqual(types.ProviderFinishReason.stop, result.completion.finish_reason.?);
    try std.testing.expectEqual(@as(usize, 1), capture.chunk_count);
    try std.testing.expectEqual(capture.expected_thread, capture.observed_thread.?);
}

test "the Gateway stream wipes an error body that quotes the key, and so does its result" {
    const alloc = std.testing.allocator;
    const body = try raw_answer_testing.echoingErrorBody(alloc, "SECRET_MARK", 16 * 1024);
    defer alloc.free(body);
    const answer = try raw_answer_testing.httpAnswer(alloc, "401 Unauthorized", body);
    defer alloc.free(answer);
    var server = try raw_answer_testing.AnswerServer.start(alloc, answer);
    const url = try server.url(alloc, "/chat");
    defer alloc.free(url);

    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    var delivery = DeliveryCertainty.init();
    var cancel_flag = std.atomic.Value(bool).init(false);
    const streamed = streamGatewayCompletion(
        scan.allocator(),
        .{
            .api_key = "SECRET_MARK",
            .model = "test/model",
            .retry_count = 1,
            .chat_url = url,
            .payload = "{}",
            .delivery = &delivery,
        },
        @ptrCast(&bounded_stream_discard_ctx),
        discardBoundedContent,
        null,
        &cancel_flag,
    );
    if (streamed) |_| try server.finish() else |_| server.abandon();
    var result = try streamed;
    try std.testing.expectEqual(std.http.Status.unauthorized, result.status);
    try std.testing.expect(std.mem.find(u8, result.err_body.?, "SECRET_MARK") != null);
    result.deinit(scan.allocator());
    try scan.expectWiped();
}

test "the Gateway stream keeps an error body up to its limit and drops a longer one, wiped" {
    const alloc = std.testing.allocator;
    const bare = try raw_answer_testing.echoingErrorBody(alloc, "SECRET_MARK", 0);
    const overhead = bare.len;
    alloc.free(bare);
    const Case = struct { body_len: usize, kept: bool };
    const cases = [_]Case{
        .{ .body_len = max_gateway_error_body_bytes, .kept = true },
        .{ .body_len = max_gateway_error_body_bytes + 1, .kept = false },
        .{ .body_len = 8 * max_gateway_error_body_bytes, .kept = false },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {d} bytes\n", .{case.body_len});
        const body = try raw_answer_testing.echoingErrorBody(alloc, "SECRET_MARK", case.body_len - overhead);
        defer alloc.free(body);
        try std.testing.expectEqual(case.body_len, body.len);
        const answer = try raw_answer_testing.httpAnswer(alloc, "400 Bad Request", body);
        defer alloc.free(answer);
        var server = try raw_answer_testing.AnswerServer.start(alloc, answer);
        const url = try server.url(alloc, "/chat");
        defer alloc.free(url);

        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        var counted: testing_allocator.LiveBytes = .{ .child = scan.allocator() };
        var delivery = DeliveryCertainty.init();
        var cancel_flag = std.atomic.Value(bool).init(false);
        const streamed = streamGatewayCompletion(
            counted.allocator(),
            .{
                .api_key = "SECRET_MARK",
                .model = "test/model",
                .retry_count = 1,
                .chat_url = url,
                .payload = "{}",
                .delivery = &delivery,
            },
            @ptrCast(&bounded_stream_discard_ctx),
            discardBoundedContent,
            null,
            &cancel_flag,
        );
        if (streamed) |_| try server.finish() else |_| server.abandon();
        var result = try streamed;
        errdefer result.deinit(counted.allocator());
        try std.testing.expectEqual(std.http.Status.bad_request, result.status);
        if (case.kept) {
            try std.testing.expectEqualStrings(body, result.err_body.?);
        } else {
            try std.testing.expectEqualStrings(oversized_gateway_error_body, result.err_body.?);
        }
        result.deinit(counted.allocator());
        try scan.expectWiped();
        try std.testing.expectEqual(@as(usize, 0), counted.live);
        try std.testing.expect(counted.peak < 3 * max_gateway_error_body_bytes);
    }
}

test "the Gateway stream keeps the error body bytes read before the connection closed, wiped" {
    const alloc = std.testing.allocator;
    const sent = try raw_answer_testing.echoingErrorBody(alloc, "SECRET_MARK", 16 * 1024);
    defer alloc.free(sent);
    // A close inside a chunk fails the read; a short Content-Length body
    // would end it as a whole body instead.
    const promised_len = sent.len + 4096;
    const answer = try alloc.print(
        "HTTP/1.1 400 Bad Request\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n{x}\r\n{s}",
        .{ promised_len, sent },
    );
    defer alloc.free(answer);
    var server = try raw_answer_testing.AnswerServer.start(alloc, answer);
    const url = try server.url(alloc, "/chat");
    defer alloc.free(url);

    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    var delivery = DeliveryCertainty.init();
    var cancel_flag = std.atomic.Value(bool).init(false);
    const streamed = streamGatewayCompletion(
        scan.allocator(),
        .{
            .api_key = "SECRET_MARK",
            .model = "test/model",
            .retry_count = 1,
            .chat_url = url,
            .payload = "{}",
            .delivery = &delivery,
        },
        @ptrCast(&bounded_stream_discard_ctx),
        discardBoundedContent,
        null,
        &cancel_flag,
    );
    if (streamed) |_| try server.finish() else |_| server.abandon();
    var result = try streamed;
    errdefer result.deinit(scan.allocator());
    try std.testing.expectEqual(std.http.Status.bad_request, result.status);
    try std.testing.expectEqualStrings(sent, result.err_body.?);
    result.deinit(scan.allocator());
    try scan.expectWiped();
}

test "gateway chat request sends extended time, attribution, and agent trace headers" {
    var fixture = try LoopbackGatewayFixture.init(.success_capture, 0);
    defer fixture.deinit();
    try fixture.start();
    try std.testing.expect(fixture.waitForAcceptStart(5000));

    const url = try std.testing.allocator.print("http://127.0.0.1:{d}/chat", .{fixture.port()});
    defer std.testing.allocator.free(url);

    const Noop = struct {
        fn onChunk(_: *anyopaque, _: []const u8) void {}
    };
    var callback_ctx: u8 = 0;
    var cancel_flag = std.atomic.Value(bool).init(false);
    var result = try streamGatewayCompletionCore(
        std.testing.allocator,
        .{
            .api_key = "test-key",
            .model = "test/model",
            .retry_count = 1,
            .chat_url = url,
            .payload = "{}",
            .session_id = "session_wire_123",
            .agent_trace = .{ .kind = .subagent, .parent_session_id = "session_parent_123" },
        },
        @ptrCast(&callback_ctx),
        Noop.onChunk,
        null,
        &cancel_flag,
        null,
        false,
    );
    defer result.deinit(std.testing.allocator);
    fixture.deinit();

    if (fixture.failure) |err| return err;
    try std.testing.expectEqualStrings("Bearer test-key", fixture.capturedHeaderValue("authorization").?);
    try std.testing.expectEqualStrings(user_agent, fixture.capturedHeaderValue("user-agent").?);
    try std.testing.expectEqualStrings("https://github.com/vercel-labs/fx", fixture.capturedHeaderValue("http-referer").?);
    try std.testing.expectEqualStrings("fx", fixture.capturedHeaderValue("x-title").?);
    try std.testing.expectEqualStrings(
        vercel_gateway_extended_time_value,
        fixture.capturedHeaderValue(vercel_gateway_extended_time_header).?,
    );
    try std.testing.expectEqualStrings("session_wire_123", fixture.capturedHeaderValue("x-session-id").?);
    try std.testing.expectEqualStrings("session_wire_123", fixture.capturedHeaderValue("x-session-affinity").?);
    try std.testing.expectEqualStrings("session_wire_123", fixture.capturedHeaderValue("x-ai-trace-id").?);
    try std.testing.expectEqualStrings("session_parent_123", fixture.capturedHeaderValue("x-ai-parent-trace-id").?);
    try std.testing.expectEqualStrings("subagent", fixture.capturedHeaderValue("x-ai-trace-kind").?);
    try std.testing.expect(std.mem.find(u8, fixture.capturedHeaderValue("user-agent").?, "zig") == null);
}

test "host-managed Gateway chat omits authentication-owned headers" {
    var fixture = try LoopbackGatewayFixture.init(.success_capture, 0);
    defer fixture.deinit();
    try fixture.start();
    try std.testing.expect(fixture.waitForAcceptStart(5000));

    const url = try std.testing.allocator.print("http://127.0.0.1:{d}/chat", .{fixture.port()});
    defer std.testing.allocator.free(url);

    const Noop = struct {
        fn onChunk(_: *anyopaque, _: []const u8) void {}
    };
    var callback_ctx: u8 = 0;
    var cancel_flag = std.atomic.Value(bool).init(false);
    var result = try streamGatewayCompletionCore(
        std.testing.allocator,
        .{
            .api_key = null,
            .model = "test/model",
            .retry_count = 1,
            .chat_url = url,
            .payload = "{}",
            .team = null,
        },
        @ptrCast(&callback_ctx),
        Noop.onChunk,
        null,
        &cancel_flag,
        null,
        false,
    );
    defer result.deinit(std.testing.allocator);
    fixture.deinit();

    if (fixture.failure) |err| return err;
    try std.testing.expect(fixture.capturedHeaderValue("authorization") == null);
    try std.testing.expect(fixture.capturedHeaderValue(vercel_ai_gateway_team_header) == null);
    try std.testing.expectEqualStrings(user_agent, fixture.capturedHeaderValue("user-agent").?);
}

test "a stream event that is not JSON is an unreadable reply, and a too-deep or duplicate-key one still ends" {
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };
    var cancel_flag = std.atomic.Value(bool).init(false);
    var reader = std.Io.Reader.fixed("data: {\"type\":\"text-delta\",\"id\":\"t1\",\"delta\":\"partial\"}\n\ndata: {\"type\":\"text-delta\",\"id\":\"t1\",\"delta\":\"\x01garb\n\n");
    const garbled = if (consumeGatewaySseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{})) |completion| blk: {
        var owned = completion;
        deinitGatewayCompletion(std.testing.allocator, &owned);
        break :blk error.TestExpectedStreamError;
    } else |err| err;
    const evidence = networkFailureEvidence(garbled, .possibly_sent) orelse return error.TestExpectedNetworkFailureEvidence;
    try std.testing.expectEqual(agent_stream_provider.NetworkFailureCause.unreadable_reply, evidence.cause);

    const deep = "data: " ++ text_utils.repeat("[", 300) ++ text_utils.repeat("]", 300) ++ "\n\n";
    var deep_reader = std.Io.Reader.fixed(deep);
    const too_deep = if (consumeGatewaySseStream(std.testing.allocator, &deep_reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{})) |completion| blk: {
        var owned = completion;
        deinitGatewayCompletion(std.testing.allocator, &owned);
        break :blk error.TestExpectedStreamError;
    } else |err| err;
    try std.testing.expectEqual(error.InvalidGatewaySseEvent, too_deep);
    try std.testing.expect(networkFailureEvidence(too_deep, .possibly_sent) == null);

    var duplicate_reader = std.Io.Reader.fixed("data: {\"type\":\"text-delta\",\"type\":\"finish\"}\n\n");
    const duplicate = if (consumeGatewaySseStream(std.testing.allocator, &duplicate_reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancel_flag, null, .{}, null, null, .{})) |completion| blk: {
        var owned = completion;
        deinitGatewayCompletion(std.testing.allocator, &owned);
        break :blk error.TestExpectedStreamError;
    } else |err| err;
    try std.testing.expectEqual(error.InvalidGatewaySseEvent, duplicate);
    try std.testing.expect(networkFailureEvidence(duplicate, .possibly_sent) == null);
}

test "an unreadable stream event from any provider is an unreadable reply" {
    for ([_]anyerror{
        error.MalformedGatewaySseEvent,
        error.MalformedOpenAICodexSseEvent,
        error.MalformedXaiGrokSseEvent,
        error.MalformedChatCompletionsChunk,
        error.MalformedResponsesEvent,
        error.MalformedMessagesEvent,
    }) |err| {
        errdefer std.debug.print("failed case: {t}\n", .{err});
        const evidence = networkFailureEvidence(err, .possibly_sent) orelse return error.TestExpectedNetworkFailureEvidence;
        try std.testing.expectEqual(agent_stream_provider.NetworkFailureCause.unreadable_reply, evidence.cause);
    }
}

test "a connection that timed out before opening is offline" {
    const evidence = networkFailureEvidence(error.ConnectionSetupTimedOut, .definitely_unsent) orelse return error.TestExpectedNetworkFailureEvidence;
    try std.testing.expectEqual(agent_stream_provider.NetworkFailureCause.connectivity_lost, evidence.cause);
}

/// A connection open whose DNS lookup ignores cancellation, as getaddrinfo
/// does, until the test releases it; it then connects for real. A cancel
/// the lookup sat out ends the open at its next step, as it does once
/// getaddrinfo returns, unless `connect_after_cancel` is set.
const StuckLookupOpen = struct {
    entered: std.atomic.Value(bool) = .init(false),
    entered_count: std.atomic.Value(u32) = .init(0),
    target_entered: u32 = 0,
    all_entered: std.Io.Event = .unset,
    release: std.Io.Event = .unset,
    /// Set once the open was cancelled during the lookup.
    cancelled: std.Io.Event = .unset,
    connect_after_cancel: bool = false,

    fn override(self: *StuckLookupOpen) RequestOpenOverride {
        return .{ .ctx = self, .run = run };
    }

    fn run(
        raw: *anyopaque,
        client: *std.http.Client,
        method: std.http.Method,
        uri: std.Uri,
        options: std.http.Client.RequestOptions,
    ) anyerror!std.http.Client.Request {
        const self: *StuckLookupOpen = @ptrCast(@alignCast(raw));
        const zio = io_mod.getIo();
        self.entered.store(true, .seq_cst);
        if (self.target_entered > 0 and self.entered_count.fetchAdd(1, .seq_cst) + 1 >= self.target_entered) {
            self.all_entered.set(zio);
        }
        var cancel_pending = false;
        if (!self.release.isSet()) {
            self.release.wait(zio) catch |err| switch (err) {
                error.Canceled => {
                    cancel_pending = true;
                    self.cancelled.set(zio);
                    self.release.waitUncancelable(zio);
                },
            };
        }
        if (cancel_pending and !self.connect_after_cancel) zio.recancel();
        return client.request(method, uri, options);
    }

    /// Waits until the open entered the lookup, for at most
    /// `test_open_wait_limit_ms`. Returns whether it did.
    fn waitEntered(self: *StuckLookupOpen) bool {
        const zio = io_mod.getIo();
        const started = std.Io.Clock.Timestamp.now(zio, .awake);
        while (!self.entered.load(.seq_cst)) {
            if (started.durationTo(std.Io.Clock.Timestamp.now(zio, .awake)).raw.toMilliseconds() >= test_open_wait_limit_ms) return false;
            // A failed yield only checks once more.
            std.Thread.yield() catch {};
        }
        return true;
    }

    /// Waits until the job that runs the open cancelled it.
    fn waitCancelled(self: *StuckLookupOpen) !void {
        self.cancelled.waitTimeout(io_mod.getIo(), .{ .duration = .{ .raw = .fromMilliseconds(5_000), .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => return error.TestOpenNeverCancelled,
            error.Canceled => return err,
        };
    }
};

/// A connection open whose first try stalls, as a TLS handshake does when
/// the network loses its packets, until the job that runs it cancels it;
/// every later try connects for real.
const FirstOpenStalls = struct {
    tries: std.atomic.Value(u32) = .init(0),
    /// Set once the stalled try was cancelled.
    stalled_cancelled: std.atomic.Value(bool) = .init(false),

    fn override(self: *FirstOpenStalls) RequestOpenOverride {
        return .{ .ctx = self, .run = run };
    }

    fn run(
        raw: *anyopaque,
        client: *std.http.Client,
        method: std.http.Method,
        uri: std.Uri,
        options: std.http.Client.RequestOptions,
    ) anyerror!std.http.Client.Request {
        const self: *FirstOpenStalls = @ptrCast(@alignCast(raw));
        if (self.tries.fetchAdd(1, .seq_cst) > 0) return client.request(method, uri, options);
        const zio = io_mod.getIo();
        var never: std.Io.Event = .unset;
        never.waitTimeout(zio, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } }) catch |err| switch (err) {
            error.Canceled => {
                self.stalled_cancelled.store(true, .seq_cst);
                return error.Canceled;
            },
            error.Timeout => return error.TestStalledOpenNeverCancelled,
        };
        return error.TestStalledOpenNeverCancelled;
    }
};

test "a stalled open loses the race to a later open, which connects, and the stalled one is stopped" {
    const zio = io_mod.getIo();
    var fixture: PooledOpenFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const pool = &fixture.pool;
    const starts = [_]i64{ 0, 50, 400 };
    test_open_race_start_ms = &starts;
    defer test_open_race_start_ms = null;

    var stalls: FirstOpenStalls = .{};
    var cancel_flag = std.atomic.Value(bool).init(false);
    var epoch = ConnectionSetupEpoch.init(.{ .timeout_ms = 2_000 });
    var reused = false;
    const started = std.Io.Clock.Timestamp.now(zio, .awake);
    var opened = try openGatewayRequestBoundedWithFresh(pool, try std.Uri.parse(fixture.url), .{}, stalls.override(), &epoch, &cancel_flag, &reused, false);
    const elapsed_ms = started.durationTo(std.Io.Clock.Timestamp.now(zio, .awake)).raw.toMilliseconds();
    opened.deinit();

    // The second open won long before the setup deadline, and no third open
    // was needed.
    try std.testing.expect(elapsed_ms < 400);
    try std.testing.expectEqual(@as(u32, 2), stalls.tries.load(.seq_cst));
    try waitForOpenJobs(pool);
    try std.testing.expect(stalls.stalled_cancelled.load(.seq_cst));
}

test "an open race that never connects ends at the setup deadline with every open stopped" {
    var fixture: PooledOpenFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const pool = &fixture.pool;
    const starts = [_]i64{ 0, 10, 20 };
    test_open_race_start_ms = &starts;
    defer test_open_race_start_ms = null;

    var stuck: StuckLookupOpen = .{};
    var cancel_flag = std.atomic.Value(bool).init(false);
    var epoch = ConnectionSetupEpoch.init(.{ .timeout_ms = 150 });
    var reused = false;
    const result = openGatewayRequestBoundedWithFresh(pool, try std.Uri.parse(fixture.url), .{}, stuck.override(), &epoch, &cancel_flag, &reused, false);

    try std.testing.expectError(error.ConnectionSetupTimedOut, result);
    // Every open of the race was started and then left to its job.
    try std.testing.expectEqual(@as(u32, @intCast(starts.len)), pool.open_jobs.load(.acquire));
    stuck.release.set(io_mod.getIo());
    try waitForOpenJobs(pool);
    // An open that connected before its job saw the race end gives its
    // unused connection to the pool; none is lost or kept twice.
    try std.testing.expect(pool.freeConnectionCount() <= starts.len);
}

test "Esc during an open race returns at once and stops every open" {
    var fixture: PooledOpenFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const pool = &fixture.pool;
    const starts = [_]i64{ 0, 10, 20 };
    test_open_race_start_ms = &starts;
    defer test_open_race_start_ms = null;

    var stuck: StuckLookupOpen = .{ .target_entered = @intCast(starts.len) };
    errdefer stuck.release.set(io_mod.getIo());
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Esc = struct {
        fn run(lookup: *StuckLookupOpen, flag: *std.atomic.Value(bool)) void {
            // Presses Esc once every open of the race has entered its lookup.
            lookup.all_entered.waitTimeout(io_mod.getIo(), .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }) catch {};
            flag.store(true, .seq_cst);
        }
    };
    const esc = try std.Thread.spawn(.{}, Esc.run, .{ &stuck, &cancel_flag });
    var epoch = ConnectionSetupEpoch.init(.{ .timeout_ms = 30_000 });
    var reused = false;
    const result = openGatewayRequestBoundedWithFresh(pool, try std.Uri.parse(fixture.url), .{}, stuck.override(), &epoch, &cancel_flag, &reused, false);
    esc.join();

    try std.testing.expectError(error.Cancelled, result);
    // The request came back while every open still sat in its lookup.
    try std.testing.expectEqual(@as(u32, @intCast(starts.len)), pool.open_jobs.load(.acquire));
    try stuck.waitCancelled();
    stuck.release.set(io_mod.getIo());
    try waitForOpenJobs(pool);
    // An open that connected before its job saw the Esc gives its unused
    // connection to the pool; none is lost or kept twice.
    try std.testing.expect(pool.freeConnectionCount() <= starts.len);
}

/// A loopback listener and the pool a pooled-open test opens through. Set up
/// in place, since the pool's client must not move.
const PooledOpenFixture = struct {
    server: std.Io.net.Server,
    url: []u8,
    pool: http_pool.HttpPool,

    fn init(self: *PooledOpenFixture) !void {
        const zio = io_mod.getIo();
        var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        self.server = try address.listen(zio, .{ .reuse_address = true });
        errdefer self.server.deinit(zio);
        self.url = try std.testing.allocator.print("http://127.0.0.1:{d}/chat", .{self.server.socket.address.getPort()});
        self.pool.init(std.testing.allocator);
    }

    fn deinit(self: *PooledOpenFixture) void {
        _ = self.pool.deinit();
        std.testing.allocator.free(self.url);
        self.server.deinit(io_mod.getIo());
    }
};

fn waitForOpenJobs(pool: *http_pool.HttpPool) !void {
    var waited_ms: usize = 0;
    while (pool.open_jobs.load(.acquire) != 0) : (waited_ms += 1) {
        if (waited_ms > 5_000) return error.TestOpenJobStillRunning;
        io_mod.sleep(std.time.ns_per_ms);
    }
}

/// Walks away from a pooled open stuck in its lookup with Esc, and leaves
/// the lookup stuck with its job still running.
fn escFromStuckPooledOpen(pool: *http_pool.HttpPool, url: []const u8, stuck: *StuckLookupOpen) !void {
    const zio = io_mod.getIo();
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Esc = struct {
        fn run(lookup: *StuckLookupOpen, flag: *std.atomic.Value(bool)) void {
            // Acts even when the lookup never started, so the join ends; the
            // test's entered check then fails.
            _ = lookup.waitEntered();
            flag.store(true, .seq_cst);
        }
    };
    const esc = try std.Thread.spawn(.{}, Esc.run, .{ stuck, &cancel_flag });
    var epoch = ConnectionSetupEpoch.init(.{ .timeout_ms = 30_000 });
    var reused = false;
    const started = std.Io.Clock.Timestamp.now(zio, .awake);
    const result = openGatewayRequestBoundedWithFresh(pool, try std.Uri.parse(url), .{}, stuck.override(), &epoch, &cancel_flag, &reused, false);
    const elapsed_ms = started.durationTo(std.Io.Clock.Timestamp.now(zio, .awake)).raw.toMilliseconds();
    esc.join();

    try std.testing.expect(stuck.entered.load(.seq_cst));
    try std.testing.expectError(error.Cancelled, result);
    try std.testing.expect(elapsed_ms < 500);
    // The lookup is still stuck, and its job still owns the open.
    try std.testing.expectEqual(@as(u32, 1), pool.open_jobs.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), pool.freeConnectionCount());
}

test "Esc walks away from a pooled open stuck in its lookup, and its job stops the open" {
    var fixture: PooledOpenFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const pool = &fixture.pool;

    var stuck: StuckLookupOpen = .{};
    // A failed check still ends the stuck lookup, so the pool's deinit does
    // not wait on its job forever.
    errdefer stuck.release.set(io_mod.getIo());
    try escFromStuckPooledOpen(pool, fixture.url, &stuck);
    // The job cancels the open; the lookup sits that out, and the open ends
    // once it returns instead of connecting.
    try stuck.waitCancelled();
    stuck.release.set(io_mod.getIo());
    try waitForOpenJobs(pool);
    try std.testing.expectEqual(@as(usize, 0), pool.freeConnectionCount());
}

test "a pooled open that connects after the request walked away goes back to the pool" {
    var fixture: PooledOpenFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const pool = &fixture.pool;

    var stuck: StuckLookupOpen = .{ .connect_after_cancel = true };
    // A failed check still ends the stuck lookup, so the pool's deinit does
    // not wait on its job forever.
    errdefer stuck.release.set(io_mod.getIo());
    try escFromStuckPooledOpen(pool, fixture.url, &stuck);
    try stuck.waitCancelled();
    stuck.release.set(io_mod.getIo());
    try waitForOpenJobs(pool);
    // Nothing was sent on the late connection, so the job released it to the
    // pool instead of leaking it; the testing allocator checks the job freed
    // itself.
    try std.testing.expectEqual(@as(usize, 1), pool.freeConnectionCount());
}

test "the setup deadline walks away from a pooled open stuck in its lookup" {
    const zio = io_mod.getIo();
    var fixture: PooledOpenFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const url = fixture.url;
    const pool = &fixture.pool;

    var stuck: StuckLookupOpen = .{};
    var cancel_flag = std.atomic.Value(bool).init(false);
    var epoch = ConnectionSetupEpoch.init(.{ .timeout_ms = 80 });
    var reused = false;
    const started = std.Io.Clock.Timestamp.now(zio, .awake);
    const result = openGatewayRequestBoundedWithFresh(pool, try std.Uri.parse(url), .{}, stuck.override(), &epoch, &cancel_flag, &reused, false);
    const elapsed_ms = started.durationTo(std.Io.Clock.Timestamp.now(zio, .awake)).raw.toMilliseconds();

    try std.testing.expectError(error.ConnectionSetupTimedOut, result);
    try std.testing.expect(elapsed_ms < 400);
    stuck.release.set(io_mod.getIo());
    try waitForOpenJobs(pool);
}

/// Starts a pooled open stuck in its lookup and walks away from it at the
/// setup deadline, so the pool has a running job and nothing else.
fn leaveStuckOpenJob(pool: *http_pool.HttpPool, url: []const u8, stuck: *StuckLookupOpen) !void {
    var cancel_flag = std.atomic.Value(bool).init(false);
    var epoch = ConnectionSetupEpoch.init(.{ .timeout_ms = 50 });
    var reused = false;
    const result = openGatewayRequestBoundedWithFresh(pool, try std.Uri.parse(url), .{}, stuck.override(), &epoch, &cancel_flag, &reused, false);
    try std.testing.expectError(error.ConnectionSetupTimedOut, result);
    try std.testing.expectEqual(@as(u32, 1), pool.open_jobs.load(.acquire));
}

test "shutting the pool down waits for a connect job that finishes in time" {
    const zio = io_mod.getIo();
    var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(zio, .{ .reuse_address = true });
    defer server.deinit(zio);
    const url = try std.testing.allocator.print("http://127.0.0.1:{d}/chat", .{server.socket.address.getPort()});
    defer std.testing.allocator.free(url);
    var pool: http_pool.HttpPool = undefined;
    pool.init(std.testing.allocator);
    var stuck: StuckLookupOpen = .{};
    try leaveStuckOpenJob(&pool, url, &stuck);

    const Release = struct {
        fn run(lookup: *StuckLookupOpen) void {
            io_mod.sleep(100 * std.time.ns_per_ms);
            lookup.release.set(io_mod.getIo());
        }
    };
    const release = try std.Thread.spawn(.{}, Release.run, .{&stuck});
    defer release.join();
    // The job returns its late connection to the pool and leaves before the
    // wait runs out, so the pool frees everything; the testing allocator
    // checks that nothing leaked.
    try std.testing.expectEqual(http_pool.HttpPool.DestroyDisposition.destroyed, pool.deinit());
}

test "shutting the pool down leaves a connect job that is still stuck rather than freeing it" {
    const zio = io_mod.getIo();
    var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(zio, .{ .reuse_address = true });
    defer server.deinit(zio);
    const url = try std.testing.allocator.print("http://127.0.0.1:{d}/chat", .{server.socket.address.getPort()});
    defer std.testing.allocator.free(url);
    var pool: http_pool.HttpPool = undefined;
    pool.init(std.testing.allocator);
    var stuck: StuckLookupOpen = .{};
    try leaveStuckOpenJob(&pool, url, &stuck);

    // The job still uses the client, so the pool gives up on it instead of
    // freeing memory under it.
    try std.testing.expectEqual(http_pool.HttpPool.DestroyDisposition.abandoned_open_job, pool.deinit());
    stuck.release.set(io_mod.getIo());
    try waitForOpenJobs(&pool);
    // Once the job is gone the test frees what the pool left behind.
    pool.client.deinit();
}

test "a pooled open hands over a request that carries the caller's URI and headers" {
    var fixture: PooledOpenFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const url = fixture.url;
    const pool = &fixture.pool;

    const uri = try std.Uri.parse(url);
    const extra = [_]std.http.Header{.{ .name = "x-fx-test", .value = "kept" }};
    const options: std.http.Client.RequestOptions = .{
        .headers = .{ .authorization = .{ .override = "Bearer test" } },
        .extra_headers = &extra,
    };
    var stuck: StuckLookupOpen = .{};
    stuck.release.set(io_mod.getIo());
    var cancel_flag = std.atomic.Value(bool).init(false);
    var epoch = ConnectionSetupEpoch.init(.{ .timeout_ms = 30_000 });
    var reused = true;
    var opened = try openGatewayRequestBoundedWithFresh(pool, uri, options, stuck.override(), &epoch, &cancel_flag, &reused, false);
    defer opened.deinit();
    const request = &opened.request;
    try std.testing.expect(opened.own_client == null);

    try std.testing.expect(!reused);
    // The job's own copies are freed with it; the request points at the
    // caller's again.
    const text = struct {
        fn of(component: std.Uri.Component) []const u8 {
            return switch (component) {
                .raw, .percent_encoded => |value| value,
            };
        }
    }.of;
    try std.testing.expectEqual(text(uri.host.?).ptr, text(request.uri.host.?).ptr);
    try std.testing.expectEqual(@as([*]const std.http.Header, &extra), request.extra_headers.ptr);
    try std.testing.expectEqualStrings("Bearer test", request.headers.authorization.override);
    try waitForOpenJobs(pool);
}

test "waitForOpen returns when the open finishes, not at the next poll" {
    const zio = io_mod.getIo();
    test_open_poll_ms = 60_000;
    defer test_open_poll_ms = null;
    test_open_waits_while_running.store(0, .monotonic);
    var fixture: PooledOpenFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const pool = &fixture.pool;

    var stuck: StuckLookupOpen = .{};
    const Release = struct {
        fn run(lookup: *StuckLookupOpen) void {
            // Acts even when the lookup never started, so the join ends; the
            // test's entered check then fails.
            _ = lookup.waitEntered();
            // Holds the open 50 ms. A loop that sleeps the old fixed 2 ms wakes about
            // 25 times in it; a wait the finished open wakes begins once.
            io_mod.sleep(50 * std.time.ns_per_ms);
            lookup.release.set(io_mod.getIo());
        }
    };
    const release = try std.Thread.spawn(.{}, Release.run, .{&stuck});
    defer release.join();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var epoch = ConnectionSetupEpoch.init(.{ .timeout_ms = 30_000 });
    var reused = false;
    const started = std.Io.Clock.Timestamp.now(zio, .awake);
    var opened = try openGatewayRequestBoundedWithFresh(pool, try std.Uri.parse(fixture.url), .{}, stuck.override(), &epoch, &cancel_flag, &reused, false);
    defer opened.deinit();
    const elapsed_ms = started.durationTo(std.Io.Clock.Timestamp.now(zio, .awake)).raw.toMilliseconds();
    try std.testing.expect(stuck.entered.load(.seq_cst));
    // Fails a wait that sleeps out the whole 60 s poll.
    try std.testing.expect(elapsed_ms < 5_000);
    // Fails the old loop, which slept a fixed 2 ms and never read the poll hook.
    try std.testing.expect(test_open_waits_while_running.load(.monotonic) <= 3);
    try waitForOpenJobs(pool);
}

test "waitForOpen in a cancelled task walks away at once, and the job's thread frees it later" {
    const Guard = struct {
        fn run(lookup: *StuckLookupOpen, cancel_returned: *std.Io.Event) void {
            // Holds the lookup until the cancel returned. A plain thread is never
            // cancelled, and a cancel that waits for the open times out here and
            // still releases it, so the elapsed check fails instead of hanging.
            cancel_returned.waitTimeout(io_mod.getIo(), test_open_wait_limit) catch {};
            lookup.release.set(io_mod.getIo());
        }
    };
    const poll_ms = 500;
    const Task = struct {
        fn run(pool: *http_pool.HttpPool, url: []const u8, lookup: *StuckLookupOpen) anyerror!OpenedRequest {
            var cancel_flag = std.atomic.Value(bool).init(false);
            // Ends the wait of code that ignores the cancel, so the test fails
            // instead of hanging.
            var epoch = ConnectionSetupEpoch.init(.{ .timeout_ms = 2_000 });
            var reused = false;
            return openGatewayRequestBoundedWithFresh(pool, try std.Uri.parse(url), .{}, lookup.override(), &epoch, &cancel_flag, &reused, false);
        }
    };
    const zio = io_mod.getIo();
    test_open_poll_ms = poll_ms;
    defer test_open_poll_ms = null;
    test_open_waits_while_running.store(0, .monotonic);
    var fixture: PooledOpenFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const pool = &fixture.pool;
    var stuck: StuckLookupOpen = .{};
    var cancel_returned: std.Io.Event = .unset;
    const guard = try std.Thread.spawn(.{}, Guard.run, .{ &stuck, &cancel_returned });
    defer {
        cancel_returned.set(zio);
        guard.join();
    }

    var task = try zio.concurrent(Task.run, .{ pool, fixture.url, &stuck });
    const wait_began = openWaitBeganForTest();
    const started = std.Io.Clock.Timestamp.now(zio, .awake);
    // Awaited before any check, so a failed check leaves no task running.
    var result = task.cancel(zio);
    defer if (result) |*opened| opened.deinit() else |_| {};
    const elapsed_ms = started.durationTo(std.Io.Clock.Timestamp.now(zio, .awake)).raw.toMilliseconds();
    try std.testing.expect(wait_began);
    try std.testing.expectError(error.Canceled, result);
    // The cancel ends the wait itself, not the next poll.
    try std.testing.expect(elapsed_ms < poll_ms);
    try std.testing.expectEqual(@as(u32, 1), pool.open_jobs.load(.acquire));

    // The job's thread owns the job after the walk-away and frees it once the
    // lookup ends; the testing allocator, which the pool's client uses,
    // checks that it did.
    cancel_returned.set(zio);
    try waitForOpenJobs(pool);
}

test "two hundred Esc presses during stuck lookups leave no job or connection behind" {
    const zio = io_mod.getIo();
    var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(zio, .{ .reuse_address = true });
    defer server.deinit(zio);
    const url = try std.testing.allocator.print("http://127.0.0.1:{d}/chat", .{server.socket.address.getPort()});
    defer std.testing.allocator.free(url);
    var pool: http_pool.HttpPool = undefined;
    pool.init(std.testing.allocator);
    defer _ = pool.deinit();

    const Esc = struct {
        fn run(lookup: *StuckLookupOpen, flag: *std.atomic.Value(bool)) void {
            // Acts even when the lookup never started, so the join ends; the
            // test's entered check then fails.
            _ = lookup.waitEntered();
            flag.store(true, .seq_cst);
            lookup.release.set(io_mod.getIo());
        }
    };
    for (0..200) |_| {
        var stuck: StuckLookupOpen = .{};
        var cancel_flag = std.atomic.Value(bool).init(false);
        const esc = try std.Thread.spawn(.{}, Esc.run, .{ &stuck, &cancel_flag });
        var epoch = ConnectionSetupEpoch.init(.{ .timeout_ms = 30_000 });
        var reused = false;
        const result = openGatewayRequestBoundedWithFresh(&pool, try std.Uri.parse(url), .{}, stuck.override(), &epoch, &cancel_flag, &reused, false);
        esc.join();
        try std.testing.expect(stuck.entered.load(.seq_cst));
        // Esc and the late open race: the request either walked away or
        // closed what it was handed. Either way it ends cancelled.
        try std.testing.expectError(error.Cancelled, result);
        try waitForOpenJobs(&pool);
    }
    // Every late connection went back to the pool, which keeps a bounded
    // number; the testing allocator checks no job leaked.
    try std.testing.expect(pool.freeConnectionCount() <= pool.client.connection_pool.free_size);
}

/// Tests only: waits until no open job on a client of its own is running.
/// A test that walks away from an open calls this before it returns, so the
/// testing allocator's leak check sees the job's frees and none of them lands
/// in the next test's allocator.
pub fn waitForOwnClientOpenJobs() !void {
    var waited_ms: usize = 0;
    while (own_client_open_jobs.load(.acquire) != 0) : (waited_ms += 1) {
        if (waited_ms > 5_000) return error.TestOpenJobStillRunning;
        io_mod.sleep(std.time.ns_per_ms);
    }
}

/// Lets a stuck lookup return and waits for its job, so a failed test
/// leaves no job reading its stack.
fn releaseOwnClientJob(stuck: *StuckLookupOpen) void {
    stuck.release.set(io_mod.getIo());
    waitForOwnClientOpenJobs() catch {};
}

/// A loopback listener that an unpooled open connects to.
const UnpooledOpenFixture = struct {
    server: std.Io.net.Server,
    url: []u8,

    const Late = enum { none, closed };

    fn init() !UnpooledOpenFixture {
        const zio = io_mod.getIo();
        var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        var server = try address.listen(zio, .{ .reuse_address = true });
        errdefer server.deinit(zio);
        const url = try std.testing.allocator.print("http://127.0.0.1:{d}/chat", .{server.socket.address.getPort()});
        return .{ .server = server, .url = url };
    }

    fn deinit(self: *UnpooledOpenFixture) void {
        std.testing.allocator.free(self.url);
        self.server.deinit(io_mod.getIo());
    }

    /// What became of the connection a finished open may have made: none,
    /// or one fx already closed. Fails when fx left one open. Waits up to
    /// `appear_ms` for a connection to arrive.
    fn lateConnection(self: *UnpooledOpenFixture, appear_ms: i32) !Late {
        const zio = io_mod.getIo();
        var listener = [_]std.posix.pollfd{.{ .fd = self.server.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        if (try std.posix.poll(&listener, appear_ms) == 0) return .none;
        // A connection that is gone before the accept still arrived, and is
        // no longer open.
        var stream = (try testing_listener.acceptIfWaiting(&self.server, zio)) orelse return .closed;
        defer stream.close(zio);
        // The close fx already made can reach this end a moment after the
        // accept; a connection fx left open never reads end of stream.
        var peer = [_]std.posix.pollfd{.{ .fd = stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        if (try std.posix.poll(&peer, 2_000) == 0) return error.TestConnectionLeftOpen;
        var buffer: [64]u8 = undefined;
        var reader = stream.reader(zio, &buffer);
        var byte: [1]u8 = undefined;
        const read = reader.interface.readSliceShort(&byte) catch |err| switch (err) {
            // A reset closes it too.
            error.ReadFailed => return .closed,
        };
        return if (read == 0) .closed else error.TestConnectionLeftOpen;
    }

    /// Checks that an open walked away from during its lookup left no
    /// connection open. Its job still calls `client.request` after the
    /// cancel, and a connect to loopback can finish before the cancel stops
    /// it, so a connection fx already closed counts the same as none.
    fn expectNoneLeftOpen(self: *UnpooledOpenFixture) !void {
        _ = try self.lateConnection(50);
    }
};

/// Sets the cancel flag once the stuck lookup has started.
const EscDuringLookup = struct {
    fn run(lookup: *StuckLookupOpen, flag: *std.atomic.Value(bool)) void {
        // Acts even when the lookup never started, so the join ends; the
        // test's entered check then fails.
        _ = lookup.waitEntered();
        flag.store(true, .seq_cst);
    }
};

fn elapsedMsSince(started: std.Io.Clock.Timestamp) i64 {
    return started.durationTo(std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake)).raw.toMilliseconds();
}

/// Walks away from an unpooled open stuck in its lookup with Esc, and leaves
/// the lookup stuck with its job still running.
fn escFromStuckUnpooledOpen(fixture: *UnpooledOpenFixture, stuck: *StuckLookupOpen) !void {
    var cancel_flag = std.atomic.Value(bool).init(false);
    const esc = try std.Thread.spawn(.{}, EscDuringLookup.run, .{ stuck, &cancel_flag });
    var epoch = ConnectionSetupEpoch.init(.{ .timeout_ms = 30_000 });
    var reused = false;
    const started = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    const result = openGatewayRequestBoundedWithFresh(null, try std.Uri.parse(fixture.url), .{}, stuck.override(), &epoch, &cancel_flag, &reused, false);
    const elapsed_ms = elapsedMsSince(started);
    esc.join();

    try std.testing.expect(stuck.entered.load(.seq_cst));
    try std.testing.expectError(error.Cancelled, result);
    try std.testing.expect(elapsed_ms < 500);
    // The lookup is still stuck, and its job still owns the open and the
    // client it opens on.
    try std.testing.expectEqual(@as(u32, 1), own_client_open_jobs.load(.acquire));
}

test "Esc walks away from an unpooled open stuck in its lookup, and its job stops the open" {
    var fixture = try UnpooledOpenFixture.init();
    defer fixture.deinit();
    var stuck: StuckLookupOpen = .{};
    defer releaseOwnClientJob(&stuck);

    try escFromStuckUnpooledOpen(&fixture, &stuck);
    try stuck.waitCancelled();
    stuck.release.set(io_mod.getIo());
    try waitForOwnClientOpenJobs();
    // The open ended once its lookup returned, with no connection left open;
    // the testing allocator checks the job freed its client and itself.
    try fixture.expectNoneLeftOpen();
}

test "an unpooled open that connects after the request walked away is closed with its client" {
    var fixture = try UnpooledOpenFixture.init();
    defer fixture.deinit();
    var stuck: StuckLookupOpen = .{ .connect_after_cancel = true };
    defer releaseOwnClientJob(&stuck);

    try escFromStuckUnpooledOpen(&fixture, &stuck);
    try stuck.waitCancelled();
    stuck.release.set(io_mod.getIo());
    try waitForOwnClientOpenJobs();
    try std.testing.expectEqual(UnpooledOpenFixture.Late.closed, try fixture.lateConnection(2_000));
}

test "the setup deadline walks away from an unpooled open stuck in its lookup" {
    var fixture = try UnpooledOpenFixture.init();
    defer fixture.deinit();
    var stuck: StuckLookupOpen = .{};
    defer releaseOwnClientJob(&stuck);

    var cancel_flag = std.atomic.Value(bool).init(false);
    var epoch = ConnectionSetupEpoch.init(.{ .timeout_ms = 80 });
    var reused = false;
    const started = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    const result = openGatewayRequestBoundedWithFresh(null, try std.Uri.parse(fixture.url), .{}, stuck.override(), &epoch, &cancel_flag, &reused, false);
    const elapsed_ms = elapsedMsSince(started);

    try std.testing.expectError(error.ConnectionSetupTimedOut, result);
    try std.testing.expect(elapsed_ms < 400);
    try stuck.waitCancelled();
    stuck.release.set(io_mod.getIo());
    try waitForOwnClientOpenJobs();
    try fixture.expectNoneLeftOpen();
}

test "an unpooled open hands over a request on its job's own client with the caller's URI and headers" {
    var fixture = try UnpooledOpenFixture.init();
    defer fixture.deinit();

    const uri = try std.Uri.parse(fixture.url);
    const extra = [_]std.http.Header{.{ .name = "x-fx-test", .value = "kept" }};
    const options: std.http.Client.RequestOptions = .{
        .headers = .{ .authorization = .{ .override = "Bearer test" } },
        .extra_headers = &extra,
        .keep_alive = false,
    };
    var stuck: StuckLookupOpen = .{};
    defer releaseOwnClientJob(&stuck);
    stuck.release.set(io_mod.getIo());
    var cancel_flag = std.atomic.Value(bool).init(false);
    var epoch = ConnectionSetupEpoch.init(.{ .timeout_ms = 30_000 });
    var reused = true;
    var opened = try openGatewayRequestBoundedWithFresh(null, uri, options, stuck.override(), &epoch, &cancel_flag, &reused, false);

    try std.testing.expect(!reused);
    // The request runs on the client its job made, which now goes with it.
    const own_client = opened.own_client orelse return error.TestExpectedOwnClient;
    try std.testing.expectEqual(own_client, opened.request.client);
    const text = struct {
        fn of(component: std.Uri.Component) []const u8 {
            return switch (component) {
                .raw, .percent_encoded => |value| value,
            };
        }
    }.of;
    try std.testing.expectEqual(text(uri.host.?).ptr, text(opened.request.uri.host.?).ptr);
    try std.testing.expectEqual(@as([*]const std.http.Header, &extra), opened.request.extra_headers.ptr);
    try std.testing.expectEqualStrings("Bearer test", opened.request.headers.authorization.override);
    opened.deinit();
    try waitForOwnClientOpenJobs();
    // Ending the request closed its connection along with the client.
    try std.testing.expectEqual(UnpooledOpenFixture.Late.closed, try fixture.lateConnection(2_000));
}

test "Esc during a stuck lookup ends an unpooled gateway request at once" {
    var fixture = try UnpooledOpenFixture.init();
    defer fixture.deinit();
    var stuck: StuckLookupOpen = .{};
    defer releaseOwnClientJob(&stuck);

    var cancel_flag = std.atomic.Value(bool).init(false);
    const esc = try std.Thread.spawn(.{}, EscDuringLookup.run, .{ &stuck, &cancel_flag });
    var callback_ctx: u8 = 0;
    const started = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    const result = streamGatewayCompletionCoreWithOptions(
        std.testing.allocator,
        .{ .api_key = "test-key", .model = "test/model", .retry_count = 3, .chat_url = fixture.url, .payload = "{}" },
        @ptrCast(&callback_ctx),
        discardConnectionSetupTestChunk,
        null,
        &cancel_flag,
        null,
        false,
        .{ .setup_timing = .{ .timeout_ms = 30_000 }, .request_open_override = stuck.override() },
    );
    const elapsed_ms = elapsedMsSince(started);
    esc.join();

    try std.testing.expect(stuck.entered.load(.seq_cst));
    try std.testing.expectError(error.Cancelled, result);
    try std.testing.expect(elapsed_ms < 500);
    try stuck.waitCancelled();
    stuck.release.set(io_mod.getIo());
    try waitForOwnClientOpenJobs();
    try fixture.expectNoneLeftOpen();
}

test "a bounded request's deadline walks away from an unpooled open stuck in its lookup" {
    var fixture = try UnpooledOpenFixture.init();
    defer fixture.deinit();
    var stuck: StuckLookupOpen = .{};
    defer releaseOwnClientJob(&stuck);

    var cancel_flag = std.atomic.Value(bool).init(false);
    // The request's own setup deadline is far off; the bounded operation
    // around it cancels its task, which must end the wait as well.
    const Operation = struct {
        url: []const u8,
        stuck: *StuckLookupOpen,
        cancel_flag: *std.atomic.Value(bool),

        fn run(self: *@This()) !StreamResult {
            var callback_ctx: u8 = 0;
            return streamGatewayCompletionCoreWithOptions(
                std.testing.allocator,
                .{ .api_key = "test-key", .model = "test/model", .retry_count = 1, .chat_url = self.url, .payload = "{}" },
                @ptrCast(&callback_ctx),
                discardConnectionSetupTestChunk,
                null,
                self.cancel_flag,
                null,
                false,
                .{ .setup_timing = .{ .timeout_ms = 30_000 }, .request_open_override = self.stuck.override() },
            );
        }
    };
    var operation: Operation = .{ .url = fixture.url, .stuck = &stuck, .cancel_flag = &cancel_flag };
    const started = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    const result = runBoundedStreamOperation(std.testing.allocator, &cancel_flag, testAwakeDeadlineAfter(100), null, &operation);
    const elapsed_ms = elapsedMsSince(started);

    try std.testing.expectError(error.Timeout, result);
    try std.testing.expect(elapsed_ms < 600);
    try stuck.waitCancelled();
    stuck.release.set(io_mod.getIo());
    try waitForOwnClientOpenJobs();
    try fixture.expectNoneLeftOpen();
}

test "Esc walks away from a provider POST stuck in its lookup" {
    var fixture = try UnpooledOpenFixture.init();
    defer fixture.deinit();
    var stuck: StuckLookupOpen = .{};
    defer releaseOwnClientJob(&stuck);

    var cancel_flag = std.atomic.Value(bool).init(false);
    const esc = try std.Thread.spawn(.{}, EscDuringLookup.run, .{ &stuck, &cancel_flag });
    const started = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    const result = openBoundedPostWith(&cancel_flag, testAwakeDeadlineAfter(30_000), .{
        .uri = try std.Uri.parse(fixture.url),
        .authorization = "Bearer test",
    }, stuck.override());
    const elapsed_ms = elapsedMsSince(started);
    esc.join();

    try std.testing.expect(stuck.entered.load(.seq_cst));
    try std.testing.expectError(error.Cancelled, result);
    try std.testing.expect(elapsed_ms < 500);
    try std.testing.expectEqual(@as(u32, 1), own_client_open_jobs.load(.acquire));
    try stuck.waitCancelled();
    stuck.release.set(io_mod.getIo());
    try waitForOwnClientOpenJobs();
    try fixture.expectNoneLeftOpen();
}

test "the connect deadline walks away from a provider POST stuck in its lookup as a timeout" {
    var fixture = try UnpooledOpenFixture.init();
    defer fixture.deinit();
    var stuck: StuckLookupOpen = .{};
    defer releaseOwnClientJob(&stuck);

    var cancel_flag = std.atomic.Value(bool).init(false);
    const started = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    const result = openBoundedPostWith(&cancel_flag, testAwakeDeadlineAfter(80), .{
        .uri = try std.Uri.parse(fixture.url),
        .authorization = null,
    }, stuck.override());
    const elapsed_ms = elapsedMsSince(started);

    try std.testing.expectError(error.Timeout, result);
    try std.testing.expect(elapsed_ms < 400);
    try stuck.waitCancelled();
    stuck.release.set(io_mod.getIo());
    try waitForOwnClientOpenJobs();
    try fixture.expectNoneLeftOpen();
}

test "a provider POST hands over its request with the provider's headers on its own client" {
    var fixture = try UnpooledOpenFixture.init();
    defer fixture.deinit();

    const extra = [_]std.http.Header{.{ .name = "accept", .value = "text/event-stream" }};
    var stuck: StuckLookupOpen = .{};
    defer releaseOwnClientJob(&stuck);
    stuck.release.set(io_mod.getIo());
    var cancel_flag = std.atomic.Value(bool).init(false);
    var opened = try openBoundedPostWith(&cancel_flag, testAwakeDeadlineAfter(30_000), .{
        .uri = try std.Uri.parse(fixture.url),
        .authorization = "Bearer provider",
        .extra_headers = &extra,
    }, stuck.override());

    const own_client = opened.own_client orelse return error.TestExpectedOwnClient;
    try std.testing.expectEqual(own_client, opened.request.client);
    try std.testing.expect(!opened.request.keep_alive);
    try std.testing.expectEqualStrings("Bearer provider", opened.request.headers.authorization.override);
    try std.testing.expectEqualStrings("application/json", opened.request.headers.content_type.override);
    try std.testing.expectEqual(@as([*]const std.http.Header, &extra), opened.request.extra_headers.ptr);
    opened.deinit();
    try waitForOwnClientOpenJobs();
    try std.testing.expectEqual(UnpooledOpenFixture.Late.closed, try fixture.lateConnection(2_000));
}

test "own client wipes every block it gives back, plain or grown" {
    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    const previous_child = swapOwnClientChildForTest(scan.allocator());
    defer _ = swapOwnClientChildForTest(previous_child);

    const plain = try own_client_gpa.alloc(u8, 32);
    @memcpy(plain[0..11], "SECRET_MARK");
    own_client_gpa.rawFree(plain, .of(u8), @returnAddress());

    var grown: std.Io.Writer.Allocating = .init(own_client_gpa);
    try grown.writer.writeAll("SECRET_MARK");
    const filler: [4096]u8 = @splat('x');
    try grown.writer.writeAll(&filler);
    const text = try grown.toOwnedSlice();
    own_client_gpa.rawFree(text, .of(u8), @returnAddress());

    try scan.expectWiped();
}

/// Opens through `pool`, or on a job's own client when it is null, against a
/// server that accepts and never answers the TLS handshake, walks away with
/// Esc, and requires the job to end while the server still stalls.
fn expectWalkAwayStopsStalledTlsSetup(pool: ?*http_pool.HttpPool) !void {
    var fixture = try LoopbackGatewayFixture.init(.tls_handshake_stall, 10_000);
    defer fixture.deinit();
    try fixture.start();
    try std.testing.expect(fixture.waitForAcceptStart(5000));
    const url = try std.testing.allocator.print("https://127.0.0.1:{d}/chat", .{fixture.port()});
    defer std.testing.allocator.free(url);

    var cancel_flag = std.atomic.Value(bool).init(false);
    var request_done = std.atomic.Value(bool).init(false);
    const Esc = struct {
        fn run(server: *LoopbackGatewayFixture, flag: *std.atomic.Value(bool), done: *std.atomic.Value(bool)) void {
            if (server.waitForStageOrDone(done)) flag.store(true, .seq_cst);
        }
    };
    const esc = try std.Thread.spawn(.{}, Esc.run, .{ &fixture, &cancel_flag, &request_done });
    var epoch = ConnectionSetupEpoch.init(.{ .timeout_ms = 30_000 });
    var reused = false;
    const result = openGatewayRequestBoundedWithFresh(pool, try std.Uri.parse(url), .{}, null, &epoch, &cancel_flag, &reused, false);
    request_done.store(true, .seq_cst);
    esc.join();
    try std.testing.expectError(error.Cancelled, result);

    const walked_away = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    if (pool) |shared| try waitForOpenJobs(shared) else try waitForOwnClientOpenJobs();
    // The server holds the handshake for ten seconds; the job stopped it.
    try std.testing.expect(elapsedMsSince(walked_away) < 3_000);
    try std.testing.expect(fixture.reached_stage.load(.seq_cst));
}

test "a job the request walked away from stops a stalled TLS setup on its own client" {
    try expectWalkAwayStopsStalledTlsSetup(null);
}

test "a job the request walked away from stops a stalled TLS setup on the pool's client" {
    var pool: http_pool.HttpPool = undefined;
    pool.init(std.testing.allocator);
    defer _ = pool.deinit();
    try expectWalkAwayStopsStalledTlsSetup(&pool);
}

test "two hundred Esc presses during stuck unpooled lookups leave no job, client, or connection behind" {
    var fixture = try UnpooledOpenFixture.init();
    defer fixture.deinit();

    const Esc = struct {
        fn run(lookup: *StuckLookupOpen, flag: *std.atomic.Value(bool)) void {
            // Acts even when the lookup never started, so the join ends; the
            // test's entered check then fails.
            _ = lookup.waitEntered();
            flag.store(true, .seq_cst);
            lookup.release.set(io_mod.getIo());
        }
    };
    for (0..200) |_| {
        var stuck: StuckLookupOpen = .{};
        defer releaseOwnClientJob(&stuck);
        var cancel_flag = std.atomic.Value(bool).init(false);
        const esc = try std.Thread.spawn(.{}, Esc.run, .{ &stuck, &cancel_flag });
        var epoch = ConnectionSetupEpoch.init(.{ .timeout_ms = 30_000 });
        var reused = false;
        const result = openGatewayRequestBoundedWithFresh(null, try std.Uri.parse(fixture.url), .{}, stuck.override(), &epoch, &cancel_flag, &reused, false);
        esc.join();
        try std.testing.expect(stuck.entered.load(.seq_cst));
        // Esc and the late open race: the request walked away, or closed what
        // it was handed. Either way it ends cancelled, and whatever the open
        // made is closed.
        try std.testing.expectError(error.Cancelled, result);
        try waitForOwnClientOpenJobs();
        _ = try fixture.lateConnection(0);
    }
}

const GatedAnswer = struct {
    value: u8,

    fn deinit(_: *GatedAnswer, _: std.mem.Allocator) void {}
};

fn gatedTestDeadline() std.Io.Clock.Timestamp {
    return std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = .awake,
        .raw = .fromMilliseconds(gateway_json_fetch_timeout_ms),
    });
}

test "a gated operation stops at once when cancelled before its send" {
    const Blocked = struct {
        cancel: *std.atomic.Value(bool),
        never_set: std.Io.Event = .unset,

        fn run(self: *@This()) !GatedAnswer {
            self.cancel.store(true, .seq_cst);
            try self.never_set.wait(io_mod.getIo());
            return .{ .value = 0 };
        }
    };
    var cancel = std.atomic.Value(bool).init(false);
    var gate: oauth_transport.SendGate = .{ .cancel_flag = &cancel };
    var blocked: Blocked = .{ .cancel = &cancel };
    const started = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    try std.testing.expectError(error.Cancelled, runBoundedSendGatedOperation(GatedAnswer, std.testing.allocator, &gate, gatedTestDeadline(), &blocked));
    try std.testing.expect(elapsedMsSince(started) < 1_000);
    try std.testing.expect(gate.cancelled());
}

test "a gated operation that has started to send returns its answer when cancelled" {
    const Sent = struct {
        cancel: *std.atomic.Value(bool),
        gate: *oauth_transport.SendGate,

        fn run(self: *@This()) !GatedAnswer {
            try self.gate.beginSend();
            self.cancel.store(true, .seq_cst);
            return .{ .value = 7 };
        }
    };
    var cancel = std.atomic.Value(bool).init(false);
    var gate: oauth_transport.SendGate = .{ .cancel_flag = &cancel };
    var sent: Sent = .{ .cancel = &cancel, .gate = &gate };
    const answer = try runBoundedSendGatedOperation(GatedAnswer, std.testing.allocator, &gate, gatedTestDeadline(), &sent);
    try std.testing.expectEqual(@as(u8, 7), answer.value);
    try std.testing.expect(!gate.cancelled());
}

const GatedRefresh = struct {
    gate: *oauth_transport.SendGate,

    fn run(self: *@This()) !OAuthFetchResult {
        return fetchOnOpenJobWithResponseHeaders(std.testing.allocator, self.gate, .{
            .location = .{ .url = "https://refresh.stuck-lookup.test/oauth/token" },
            .method = .POST,
            .payload = "grant_type=refresh_token",
            .redirect_behavior = .unhandled,
        });
    }
};

test "a refresh cancelled during a lookup that hangs before its send stops at once" {
    const Fetch = struct {
        fn run(_: @This(), cancel: *std.atomic.Value(bool)) !OAuthFetchResult {
            var gate: oauth_transport.SendGate = .{ .cancel_flag = cancel };
            var refresh: GatedRefresh = .{ .gate = &gate };
            return runBoundedSendGatedOperation(OAuthFetchResult, std.testing.allocator, &gate, gatedTestDeadline(), &refresh);
        }
    };
    const elapsed_ms = try cancelDuringStuckLookup(error.Cancelled, Fetch{});
    try std.testing.expect(elapsed_ms < 1_000);
}

const stuck_lookup_testing = @import("stuck_lookup_testing.zig");

/// Runs `fetch` while every lookup hangs, cancelling it once one does, and
/// returns how long it took to give up.
fn cancelDuringStuckLookup(comptime expected: anyerror, fetch: anytype) !i64 {
    var stuck = stuck_lookup_testing.StuckLookups.install();
    defer {
        stuck.release();
        // A job that is still open fails the test's leak check.
        waitForOwnClientOpenJobs() catch {};
        stuck.deinit();
    }
    var cancel = std.atomic.Value(bool).init(false);
    const canceller = try stuck.cancelOnceStuck(&cancel);
    defer canceller.join();
    const started = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    try std.testing.expectError(expected, fetch.run(&cancel));
    return elapsedMsSince(started);
}

test "a usage GET stops at once when cancelled during a lookup that hangs" {
    const Fetch = struct {
        fn run(_: @This(), cancel: *std.atomic.Value(bool)) !GetResult {
            return fetchUsageGet(std.testing.allocator, "usage-key", null, .none, "https://usage.stuck-lookup.test/v1/usage", cancel);
        }
    };
    const elapsed_ms = try cancelDuringStuckLookup(error.Cancelled, Fetch{});
    try std.testing.expect(elapsed_ms < 1_000);
}

test "a credits GET stops at once when cancelled during a lookup that hangs" {
    const Fetch = struct {
        fn run(_: @This(), cancel: *std.atomic.Value(bool)) !GetResult {
            return fetchGatewayGetResultCancellable(std.testing.allocator, "credits-key", "/v1/credits", cancel);
        }
    };
    const elapsed_ms = try cancelDuringStuckLookup(error.Cancelled, Fetch{});
    try std.testing.expect(elapsed_ms < 1_000);
}

test "a model catalog fetch stops at once when cancelled during a lookup that hangs" {
    const Fetch = struct {
        connected: *std.atomic.Value(bool),

        fn run(self: @This(), cancel: *std.atomic.Value(bool)) !GatewayJsonResult {
            return fetchGatewayJsonCancellable(std.testing.allocator, "catalog-key", null, "https://catalog.stuck-lookup.test/v1/models", cancel, self.connected);
        }
    };
    var connected = std.atomic.Value(bool).init(false);
    const elapsed_ms = try cancelDuringStuckLookup(error.Cancelled, Fetch{ .connected = &connected });
    try std.testing.expect(elapsed_ms < 1_000);
    try std.testing.expect(!connected.load(.acquire));
}

test "a model catalog fetch ends at its deadline during a lookup that hangs" {
    var stuck = stuck_lookup_testing.StuckLookups.install();
    defer {
        stuck.release();
        // A job that is still open fails the test's leak check.
        waitForOwnClientOpenJobs() catch {};
        stuck.deinit();
    }
    var never_cancelled = std.atomic.Value(bool).init(false);
    const started = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    try std.testing.expectError(error.Timeout, fetchGatewayJsonAtUrlCancellable(
        std.testing.allocator,
        "catalog-key",
        null,
        "https://catalog.stuck-lookup.test/v1/models",
        &never_cancelled,
        100,
        null,
    ));
    try std.testing.expect(elapsedMsSince(started) < 1_000);
}

test "consumeSseStreamTraced releases every owned resource cleanly on OOM and error exits" {
    const stream =
        "data: {\"type\":\"response-metadata\",\"id\":\"gen-123\",\"modelId\":\"anthropic/claude-sonnet-4.5\"}\n\n" ++
        "data: {\"type\":\"text-start\",\"id\":\"t1\",\"providerMetadata\":{\"gateway\":{\"generationId\":\"gen_01ARZ3NDEKTSV4RRFFQ69G5FAV\"}}}\n\n" ++
        "data: {\"type\":\"text-delta\",\"id\":\"t1\",\"delta\":\"hello \"}\n\n" ++
        "data: {\"type\":\"reasoning-start\",\"id\":\"r1\"}\n\n" ++
        "data: {\"type\":\"reasoning-delta\",\"id\":\"r1\",\"delta\":\"think\",\"providerMetadata\":{\"anthropic\":{\"signature\":\"sig1\"}}}\n\n" ++
        "data: {\"type\":\"reasoning-end\",\"id\":\"r1\"}\n\n" ++
        "data: {\"type\":\"tool-input-start\",\"id\":\"call-1\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"call-1\",\"delta\":\"{\\\"path\\\":\\\"a.zig\\\"}\"}\n\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"call-1\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"call-1\",\"toolName\":\"read_file\",\"input\":{\"path\":\"a.zig\"}}\n\n" ++
        "data: {\"type\":\"error\",\"error\":\"transient gateway detail\"}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"tool-calls\"},\"providerMetadata\":{\"gateway\":{\"routing\":{\"finalProvider\":\"anthropic\",\"canonicalSlug\":\"anthropic/claude-sonnet-4.5\"}}}}\n\n";

    const Check = struct {
        fn onChunk(_: *anyopaque, _: []const u8) void {}
        fn onToolStart(_: *anyopaque, _: []const u8, _: []const u8, _: ?[]const u8, _: ?[]const u8) void {}

        fn run(alloc: std.mem.Allocator) !void {
            var reader = std.Io.Reader.fixed(stream);
            var cancel_flag = std.atomic.Value(bool).init(false);
            var completion = consumeSseStreamBounded(
                alloc,
                &reader,
                undefined,
                onChunk,
                onToolStart,
                null,
                null,
                onChunk,
                null,
                onChunk,
                null,
                null,
                null,
                &cancel_flag,
                null,
                null,
                null,
                max_sse_aggregate_bytes,
                null,
                .{},
                null,
                "router/coding",
                .{},
            ) catch |err| switch (err) {
                error.WriteFailed => return error.OutOfMemory,
                else => return err,
            };
            defer deinitGatewayCompletion(alloc, &completion);
            try std.testing.expectEqualStrings("hello ", completion.content.?);
            try std.testing.expectEqualStrings("anthropic/claude-sonnet-4.5", completion.routed_model.?);
            try std.testing.expectEqual(@as(usize, 1), completion.tool_calls.len);
            try std.testing.expectEqualStrings("read_file", completion.tool_calls[0].name);
            try std.testing.expectEqualStrings("gen_01ARZ3NDEKTSV4RRFFQ69G5FAV", completion.generation_id.?);
            if (completion.resolved_provider) |p| try std.testing.expectEqualStrings("anthropic", p);
            try std.testing.expectEqualStrings("provider_error: transient gateway detail", completion.provider_failure_detail.?);
            try std.testing.expect(completion.provider_state_json != null);
            try std.testing.expect(std.mem.find(u8, completion.provider_state_json.?, "gateway") == null);
        }
    };

    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Check.run, .{});

    // Full-allocation run verifies optional best-effort metadata (resolved_provider) too.
    {
        var reader = std.Io.Reader.fixed(stream);
        var cancel_flag = std.atomic.Value(bool).init(false);
        var completion = try consumeSseStreamBounded(
            std.testing.allocator,
            &reader,
            undefined,
            Check.onChunk,
            Check.onToolStart,
            null,
            null,
            Check.onChunk,
            null,
            Check.onChunk,
            null,
            null,
            null,
            &cancel_flag,
            null,
            null,
            null,
            max_sse_aggregate_bytes,
            null,
            .{},
            null,
            "router/coding",
            .{},
        );
        defer deinitGatewayCompletion(std.testing.allocator, &completion);
        try std.testing.expectEqualStrings("anthropic", completion.resolved_provider.?);
        try std.testing.expectEqualStrings("anthropic/claude-sonnet-4.5", completion.routed_model.?);
    }

    // Verify an error mid-stream (malformed JSON after owning text, tool input, and error detail)
    // leaks zero bytes under std.testing.allocator.
    const failing_stream =
        "data: {\"type\":\"response-metadata\",\"id\":\"gen-fail\",\"modelId\":\"openai/gpt-5\"}\n\n" ++
        "data: {\"type\":\"text-delta\",\"id\":\"t1\",\"delta\":\"partial\"}\n\n" ++
        "data: {\"type\":\"tool-input-start\",\"id\":\"call-2\",\"toolName\":\"shell\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"call-2\",\"delta\":\"{\"}\n\n" ++
        "data: {\"type\":\"error\",\"error\":\"mid-stream failure\"}\n\n" ++
        "data: {not-valid-json\n\n";
    var failing_reader = std.Io.Reader.fixed(failing_stream);
    var cancel_flag = std.atomic.Value(bool).init(false);
    try std.testing.expectError(
        error.MalformedGatewaySseEvent,
        consumeSseStreamBounded(
            std.testing.allocator,
            &failing_reader,
            undefined,
            Check.onChunk,
            Check.onToolStart,
            null,
            null,
            null,
            null,
            Check.onChunk,
            null,
            null,
            null,
            &cancel_flag,
            null,
            null,
            null,
            max_sse_aggregate_bytes,
            null,
            .{},
            null,
            null,
            .{},
        ),
    );
}

test "OpenJob.start rejects CRLF in authorization and extra headers before spawning" {
    const uri = try std.Uri.parse("http://127.0.0.1:1/");
    try std.testing.expectError(error.InvalidHttpHeader, OpenJob.start(null, .POST, uri, .{
        .headers = .{ .authorization = .{ .override = "Bearer tok\r\nEvil: 1" } },
    }, null, false));
    try std.testing.expectError(error.InvalidHttpHeader, OpenJob.start(null, .POST, uri, .{
        .extra_headers = &.{.{ .name = "x-goog-api-key", .value = "k\nEvil: 1" }},
    }, null, false));
}

test "receiveHead error marks pooled connection closing without blocking in endPooledRequest" {
    const listener_helper = @import("../core/shared/testing_listener.zig");
    const Server = struct {
        io_backend: std.Io.Threaded = .init_single_threaded,
        server: std.Io.net.Server,
        stopping: std.atomic.Value(bool) = .init(false),
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.serve() catch |err| {
                self.failure = err;
            };
        }

        fn serve(self: *@This()) !void {
            const zio = self.io_backend.io();
            var stream = (try listener_helper.acceptUnlessStopping(&self.server, zio, &self.stopping)) orelse return;
            defer stream.close(zio);
            var read_buf: [4096]u8 = undefined;
            var reader = stream.reader(zio, &read_buf);
            try readKeepAliveRequest(&reader.interface);
            try writeLoopbackGatewayBytes(zio, stream, "NOT-HTTP\r\n\r\n");
            // Keep the socket open until `endPooledRequest` closes it.
            _ = reader.interface.discardRemaining() catch {};
        }
    };

    var server: Server = .{ .server = undefined };
    var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    server.server = try address.listen(server.io_backend.io(), .{ .reuse_address = true });
    defer server.server.deinit(server.io_backend.io());
    const thread = try std.Thread.spawn(.{}, Server.run, .{&server});
    var joined = false;
    defer if (!joined) {
        server.stopping.store(true, .seq_cst);
        thread.join();
    };
    const url = try std.testing.allocator.print("http://127.0.0.1:{d}/chat", .{server.server.socket.address.getPort()});
    defer std.testing.allocator.free(url);

    var pool: http_pool.HttpPool = undefined;
    pool.init(std.testing.allocator);
    defer _ = pool.deinit();

    try std.testing.expectError(error.HttpHeadersInvalid, pooledLoopbackCall(&pool, url));
    try std.testing.expectEqual(@as(usize, 0), pool.freeConnectionCount());
    thread.join();
    joined = true;
    if (server.failure) |err| return err;
}

test "gateway cancel watcher shutdown marks pooled connection closing instead of returning it to pool.free" {
    const zio = io_mod.getIo();
    {
        var listen_address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        var listener = try listen_address.listen(zio, .{ .reuse_address = true });
        defer listener.deinit(zio);
        const connect_address = std.Io.net.IpAddress{ .ip4 = .loopback(listener.socket.address.getPort()) };
        const stream = try connect_address.connect(zio, .{ .mode = .stream });
        defer stream.close(zio);
        var done: std.Io.Event = .unset;
        var cancel = std.atomic.Value(bool).init(true);
        var watcher = try spawn_gateway_cancel_watcher(&done, &cancel, null, null, stream);
        try std.testing.expect(watcher.await(zio));

        const stream2 = try connect_address.connect(zio, .{ .mode = .stream });
        defer stream2.close(zio);
        var done2: std.Io.Event = .unset;
        var cancel2 = std.atomic.Value(bool).init(false);
        const expired = std.Io.Clock.Timestamp.fromNow(zio, .{ .clock = .awake, .raw = .fromMilliseconds(0) });
        var watcher2 = try spawn_gateway_cancel_watcher(&done2, &cancel2, expired, null, stream2);
        try std.testing.expect(watcher2.await(zio));

        var listen_address3 = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        var listener3 = try listen_address3.listen(zio, .{ .reuse_address = true });
        defer listener3.deinit(zio);
        const connect_address3 = std.Io.net.IpAddress{ .ip4 = .loopback(listener3.socket.address.getPort()) };
        const stream3 = try connect_address3.connect(zio, .{ .mode = .stream });
        defer stream3.close(zio);
        var peer3 = try listener3.accept(zio);
        defer peer3.close(zio);
        var conn3: std.http.Client.Connection = undefined;
        conn3.stream_writer = stream3.writer(zio, &.{});
        conn3.closing = false;
        var watch3: ConnectionWatch = .init(.{});
        try watch3.startConnection(&cancel, null, &conn3);
        var peer3_buf: [16]u8 = undefined;
        var peer3_reader = peer3.reader(zio, &peer3_buf);
        _ = peer3_reader.interface.discardRemaining() catch {};
        watch3.stop();
        try std.testing.expect(conn3.closing);
    }

    const listener_helper = @import("../core/shared/testing_listener.zig");
    const response_bytes = std.fmt.comptimePrint(
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\n\r\n",
        .{keep_alive_sse_payload.len},
    ) ++ keep_alive_sse_payload;
    const ShutdownHook = struct {
        var cancel_flag = std.atomic.Value(bool).init(false);
        var server_saw_shutdown: std.Io.Event = .unset;

        fn onBeforeDrain() void {
            test_cancel_watcher_spawn_error = error.TestDrainWatcherNotStarted;
            cancel_flag.store(true, .seq_cst);
            server_saw_shutdown.waitTimeout(io_mod.getIo(), .{ .duration = .{ .raw = .fromMilliseconds(5_000), .clock = .awake } }) catch {};
        }
    };
    const Server = struct {
        io_backend: std.Io.Threaded = .init_single_threaded,
        server: std.Io.net.Server,
        stopping: std.atomic.Value(bool) = .init(false),
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.serve() catch |err| {
                self.failure = err;
            };
        }

        fn serve(self: *@This()) !void {
            const server_io = self.io_backend.io();
            var stream = (try listener_helper.acceptUnlessStopping(&self.server, server_io, &self.stopping)) orelse return;
            defer stream.close(server_io);
            var read_buf: [4096]u8 = undefined;
            var reader = stream.reader(server_io, &read_buf);
            try readKeepAliveRequest(&reader.interface);
            try writeLoopbackGatewayBytes(server_io, stream, response_bytes);
            // `GatewayCancelWatcher` calls `stream.shutdown(.both)` once `cancel_flag` flips.
            _ = reader.interface.discardRemaining() catch {};
            ShutdownHook.server_saw_shutdown.set(io_mod.getIo());
        }
    };

    var server: Server = .{ .server = undefined };
    var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    server.server = try address.listen(server.io_backend.io(), .{ .reuse_address = true });
    defer server.server.deinit(server.io_backend.io());
    ShutdownHook.cancel_flag.store(false, .seq_cst);
    ShutdownHook.server_saw_shutdown = .unset;
    const thread = try std.Thread.spawn(.{}, Server.run, .{&server});
    defer {
        server.stopping.store(true, .seq_cst);
        thread.join();
    }
    const url = try std.testing.allocator.print("http://127.0.0.1:{d}/chat", .{server.server.socket.address.getPort()});
    defer std.testing.allocator.free(url);

    var pool: http_pool.HttpPool = undefined;
    pool.init(std.testing.allocator);
    defer _ = pool.deinit();

    test_cancel_watcher_poll_ms = 5;
    test_before_pool_drain = ShutdownHook.onBeforeDrain;
    defer test_cancel_watcher_poll_ms = null;
    defer test_before_pool_drain = null;
    defer test_cancel_watcher_spawn_error = null;

    var callback_ctx: u8 = 0;
    const result = streamGatewayCompletionCore(
        std.testing.allocator,
        .{
            .api_key = "test-key",
            .model = "test/model",
            .retry_count = 1,
            .chat_url = url,
            .payload = "{}",
            .shared_pool = &pool,
        },
        @ptrCast(&callback_ctx),
        discardConnectionSetupTestChunk,
        null,
        &ShutdownHook.cancel_flag,
        null,
        true,
    );
    try std.testing.expectError(error.Cancelled, result);
    try std.testing.expect(ShutdownHook.server_saw_shutdown.isSet());
    try std.testing.expectEqual(@as(usize, 0), pool.freeConnectionCount());
    if (server.failure) |err| return err;
}

test "OpenJob.start enforces the concurrent job cap and releases the slot on completion" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    const Gate = struct {
        entered: std.Io.Event = .unset,
        release: std.Io.Event = .unset,

        fn run(
            raw: *anyopaque,
            _: *std.http.Client,
            _: std.http.Method,
            _: std.Uri,
            _: std.http.Client.RequestOptions,
        ) anyerror!std.http.Client.Request {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const zio = io_mod.getIo();
            self.entered.set(zio);
            self.release.waitUncancelable(zio);
            return error.ConnectionRefused;
        }
    };

    const previous_limit = test_max_concurrent_open_jobs;
    test_max_concurrent_open_jobs = 1;
    defer test_max_concurrent_open_jobs = previous_limit;

    const uri = try std.Uri.parse("http://127.0.0.1:1/");
    var gate: Gate = .{};
    const override: RequestOpenOverride = .{ .ctx = &gate, .run = Gate.run };
    const first = try OpenJob.start(null, .POST, uri, .{}, override, false);
    var first_waited = false;
    defer {
        gate.release.set(io_mod.getIo());
        if (!first_waited) {
            if (first.handoff.stop() == .close_handed) {
                var unused_reused = false;
                if (first.take(uri, .{}, &unused_reused)) |handed| {
                    var closing = handed;
                    closing.deinit();
                } else |_| {}
            }
        }
        const wait_start = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
        while (active_open_jobs.load(.acquire) != 0) {
            if (wait_start.durationTo(std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake)).raw.toMilliseconds() >= test_open_wait_limit_ms) break;
            std.Thread.yield() catch {};
        }
    }

    try gate.entered.waitTimeout(io_mod.getIo(), test_open_wait_limit);
    try std.testing.expectError(error.OpenJobLimitReached, OpenJob.start(null, .POST, uri, .{}, override, false));

    gate.release.set(io_mod.getIo());
    var cancel_flag = std.atomic.Value(bool).init(false);
    var reused = false;
    const deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{ .clock = .boot, .raw = .fromMilliseconds(test_open_wait_limit_ms) });
    first_waited = true;
    try std.testing.expectError(error.ConnectionRefused, first.waitForOpen(uri, .{}, deadline, &cancel_flag, &reused));

    // Wait for OpenJob.run to execute releaseOpenJobSlot after handoff.
    const started = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    while (active_open_jobs.load(.acquire) != 0) {
        if (started.durationTo(std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake)).raw.toMilliseconds() >= test_open_wait_limit_ms) {
            return error.TestExpectedSlotReleased;
        }
        std.Thread.yield() catch {};
    }
    try std.testing.expectEqual(@as(u32, 0), active_open_jobs.load(.acquire));

    const second = try OpenJob.start(null, .POST, uri, .{}, override, false);
    try std.testing.expectError(error.ConnectionRefused, second.waitForOpen(uri, .{}, deadline, &cancel_flag, &reused));
    const started_second = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    while (active_open_jobs.load(.acquire) != 0) {
        if (started_second.durationTo(std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake)).raw.toMilliseconds() >= test_open_wait_limit_ms) {
            return error.TestExpectedSlotReleased;
        }
        std.Thread.yield() catch {};
    }
}

test "tightenDeadPeerProbes scales macOS keepcnt with idle time and skips past 240s" {
    for ([_]u32{ 0, 1, 3, 10, 60, 240 }) |elapsed_s| {
        const count = macosTightenedKeepCnt(elapsed_s);
        try std.testing.expect(count <= 127);
        try std.testing.expect(1 + 2 * count > @as(c_int, @intCast(elapsed_s)) + 2);
    }
    if (comptime builtin.target.os.tag != .macos and builtin.target.os.tag != .linux) return error.SkipZigTest;
    var server: SilentBodyServer = .{ .server = undefined, .events = 0, .gap_ms = 0, .close = false };
    try server.start();
    defer server.stop();
    const zio = io_mod.getIo();
    const address = std.Io.net.IpAddress{ .ip4 = .loopback(server.server.socket.address.getPort()) };
    var stream = try address.connect(zio, .{ .mode = .stream });
    defer stream.close(zio);

    const elapsed_idle_s: u32 = 12;
    try std.testing.expectEqual(@as(?DeadPeerProbeRefusal, null), tightenDeadPeerProbes(stream.socket.handle, elapsed_idle_s));
    const expected: []const SocketOption = switch (comptime builtin.target.os.tag) {
        .macos => &.{
            .{ .level = std.posix.SOL.SOCKET, .name = std.posix.SO.KEEPALIVE, .value = 1 },
            .{ .level = std.posix.IPPROTO.TCP, .name = std.posix.TCP.KEEPALIVE, .value = 1 },
            .{ .level = std.posix.IPPROTO.TCP, .name = std.posix.TCP.KEEPINTVL, .value = 2 },
            .{ .level = std.posix.IPPROTO.TCP, .name = std.posix.TCP.KEEPCNT, .value = macosTightenedKeepCnt(elapsed_idle_s) },
            .{ .level = std.posix.IPPROTO.TCP, .name = std.posix.TCP.RXT_CONNDROPTIME, .value = 10 },
        },
        .linux => &.{
            .{ .level = std.posix.SOL.SOCKET, .name = std.posix.SO.KEEPALIVE, .value = 1 },
            .{ .level = std.posix.IPPROTO.TCP, .name = std.posix.TCP.KEEPIDLE, .value = 1 },
            .{ .level = std.posix.IPPROTO.TCP, .name = std.posix.TCP.KEEPINTVL, .value = 2 },
            .{ .level = std.posix.IPPROTO.TCP, .name = std.posix.TCP.KEEPCNT, .value = 3 },
            .{ .level = std.posix.IPPROTO.TCP, .name = std.posix.TCP.USER_TIMEOUT, .value = 10_000 },
        },
        else => unreachable,
    };
    for (expected) |option| {
        var value: c_int = 0;
        var len: std.posix.socklen_t = @sizeOf(c_int);
        try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(std.posix.system.getsockopt(
            stream.socket.handle,
            option.level,
            option.name,
            std.mem.asBytes(&value).ptr,
            &len,
        )));
        if (option.value == 1) try std.testing.expect(value != 0) else try std.testing.expectEqual(option.value, value);
    }

    if (comptime builtin.target.os.tag == .macos) {
        try std.testing.expectEqual(@as(?DeadPeerProbeRefusal, null), enableDeadPeerProbes(stream.socket.handle));
        try std.testing.expectEqual(@as(?DeadPeerProbeRefusal, null), tightenDeadPeerProbes(stream.socket.handle, 241));
        var idle_val: c_int = 0;
        var len: std.posix.socklen_t = @sizeOf(c_int);
        try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(std.posix.system.getsockopt(
            stream.socket.handle,
            std.posix.IPPROTO.TCP,
            std.posix.TCP.KEEPALIVE,
            std.mem.asBytes(&idle_val).ptr,
            &len,
        )));
        try std.testing.expectEqual(dead_peer_probe.idle_s, idle_val);
    }
}

test "gateway replay capture filters openai text metadata, routing, and gateway-only parts" {
    const alloc = std.testing.allocator;
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };
    const run = struct {
        fn call(a: std.mem.Allocator, stream: []const u8, model: ?[]const u8) !?[]u8 {
            var reader = std.Io.Reader.fixed(stream);
            var cancelled = std.atomic.Value(bool).init(false);
            var completion = try consumeGatewaySseStream(a, &reader, undefined, Noop.chunk, null, null, null, null, null, null, &cancelled, null, .{}, null, model, .{});
            defer deinitGatewayCompletion(a, &completion);
            return if (completion.provider_state_json) |s| try a.dupe(u8, s) else null;
        }
    }.call;

    const text_ev =
        "data: {\"type\":\"text-start\",\"id\":\"t1\",\"providerMetadata\":{\"gateway\":{\"generationId\":\"g\"},\"openai\":{\"itemId\":\"t1\",\"phase\":\"final_answer\"}}}\n\n" ++
        "data: {\"type\":\"text-delta\",\"id\":\"t1\",\"delta\":\"hi\"}\n\n" ++
        "data: {\"type\":\"text-end\",\"id\":\"t1\"}\n\n";
    for ([_]struct { model: ?[]const u8, finish: []const u8, keep: bool }{
        .{ .model = "zai/glm-5.3", .finish = "{}", .keep = false },
        .{ .model = "openai/gpt-5.5", .finish = "{}", .keep = true },
        .{ .model = "openai/gpt-5.5", .finish = "{\"gateway\":{\"routing\":{\"finalProvider\":\"openai\"}}}", .keep = true },
        .{ .model = "openai/gpt-5.5", .finish = "{\"gateway\":{\"routing\":{\"finalProvider\":\"azure\"}}}", .keep = false },
        .{ .model = "openai/gpt-5.5", .finish = "{\"gateway\":{\"routing\":{\"finalProvider\":7,\"resolvedProvider\":\"openai\"}}}", .keep = false },
        .{ .model = "openai/gpt-5.5", .finish = "{\"gateway\":{\"routing\":{\"finalProvider\":\"\",\"resolvedProvider\":\"azure\"}}}", .keep = false },
        .{ .model = "openai/gpt-5.5", .finish = "{\"gateway\":{\"routing\":{\"finalProvider\":\"openai \",\"resolvedProvider\":\"openai\"}}}", .keep = false },
        .{ .model = "openai/gpt-oss-120b", .finish = "{\"gateway\":{\"routing\":{\"finalProvider\":\"openai\"}}}", .keep = false },
        .{ .model = "router/coding", .finish = "{\"gateway\":{\"routing\":{\"finalProvider\":\"openai\",\"canonicalSlug\":\"openai/gpt-5\"}}}", .keep = true },
        .{ .model = "router/coding", .finish = "{\"gateway\":{\"routing\":{\"finalProvider\":\"openai\"}}}", .keep = false },
        .{ .model = "router/coding", .finish = "{\"gateway\":{\"routing\":{\"finalProvider\":\"openai\",\"canonicalSlug\":\"openai/gpt-oss-120b\"}}}", .keep = false },
        .{ .model = "router/coding", .finish = "{\"gateway\":{\"routing\":{\"canonicalSlug\":\"openai/gpt-5\"}}}", .keep = false },
    }) |case| {
        const stream = try alloc.print("{s}data: {{\"type\":\"finish\",\"finishReason\":{{\"unified\":\"stop\"}},\"providerMetadata\":{s}}}\n\n", .{ text_ev, case.finish });
        defer alloc.free(stream);
        const state = try run(alloc, stream, case.model);
        defer if (state) |s| alloc.free(s);
        try std.testing.expectEqual(case.keep, state != null);
        if (state) |s| try std.testing.expect(std.mem.find(u8, s, "gateway") == null and std.mem.find(u8, s, "final_answer") != null);
    }

    const gw_custom = try run(alloc, "data: {\"type\":\"custom\",\"kind\":\"openai.compaction\",\"providerMetadata\":{\"gateway\":{\"id\":\"g\"}}}\n\ndata: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n\n", "openai/gpt-6.1-sol");
    defer if (gw_custom) |s| alloc.free(s);
    try std.testing.expect(gw_custom == null);

    const gw_empty_id = try run(alloc, "data: {\"type\":\"text-start\",\"id\":\"\",\"providerMetadata\":{\"gateway\":{\"id\":\"g\"}}}\n\ndata: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n\n", "openai/gpt-5.5");
    defer if (gw_empty_id) |s| alloc.free(s);
    try std.testing.expect(gw_empty_id == null);

    const gw_bad = "data: {\"type\":\"text-start\",\"id\":\"t1\",\"providerMetadata\":{\"gateway\":\"bad\"}}\n\ndata: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n\n";
    try std.testing.expectError(error.InvalidProviderState, run(alloc, gw_bad, "openai/gpt-5.5"));

    const cut_gw_reasoning = "data: {\"type\":\"reasoning-start\",\"id\":\"r1\",\"providerMetadata\":{\"gateway\":{\"id\":\"g\"}}}\n\ndata: {\"type\":\"reasoning-delta\",\"id\":\"r1\",\"delta\":\"think\"}\n\ndata: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"length\"}}\n\n";
    const cut_state = (try run(alloc, cut_gw_reasoning, "openai/gpt-5.5")).?;
    defer alloc.free(cut_state);
    try std.testing.expect(std.mem.find(u8, cut_state, "gateway") == null);

    const mixed_custom = (try run(alloc, "data: {\"type\":\"custom\",\"kind\":\"openai.compaction\",\"providerMetadata\":{\"gateway\":{\"id\":\"g\"},\"openai\":{\"itemId\":\"c1\",\"encryptedContent\":\"e\"}}}\n\ndata: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n\n", "openai/gpt-6.1-sol")).?;
    defer alloc.free(mixed_custom);
    try std.testing.expect(std.mem.find(u8, mixed_custom, "gateway") == null and std.mem.find(u8, mixed_custom, "\"c1\"") != null);

    const StripOom = struct {
        fn check(a: std.mem.Allocator) !void {
            var rb = GatewayReplayBuilder{ .alloc = a };
            defer rb.deinit();
            const ev = try std.json.parseFromSlice(std.json.Value, a, "{\"type\":\"text-start\",\"id\":\"t1\",\"providerMetadata\":{\"openai\":{\"itemId\":\"t1\",\"extra\":1}}}", .{});
            defer ev.deinit();
            try rb.observe(ev.value, 0, false);
            const before = rb.retained_bytes;
            const out = (rb.finish("", &.{}, .strip) catch |err| switch (err) {
                error.WriteFailed => return error.OutOfMemory,
                else => return err,
            }).?;
            defer a.free(out);
            try std.testing.expect(rb.retained_bytes < before and std.mem.find(u8, out, "\"itemId\"") == null and std.mem.find(u8, out, "\"extra\":1") != null);
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, StripOom.check, .{});
}

fn appendRepetitionTestStream(out: *std.Io.Writer.Allocating, channel: []const u8, unit: []const u8, copies: usize, preamble_len: usize) !void {
    if (std.mem.eql(u8, channel, "tool")) {
        try out.writer.writeAll("data: {\"type\":\"tool-input-start\",\"id\":\"tc_1\",\"toolName\":\"edit_file\"}\n\n");
    }
    var i: usize = 0;
    while (i < preamble_len) : (i += 16) {
        var chunk: [16]u8 = undefined;
        const n = @min(16, preamble_len - i);
        for (0..n) |j| {
            const x = (i + j) *% 2654435761;
            chunk[j] = @intCast('a' + ((x ^ (x >> 7) ^ (x >> 15)) % 26));
        }
        if (std.mem.eql(u8, channel, "tool")) {
            try out.writer.print("data: {{\"type\":\"tool-input-delta\",\"id\":\"tc_1\",\"delta\":\"{s}\"}}\n\n", .{chunk[0..n]});
        } else {
            try out.writer.print("data: {{\"type\":\"{s}\",\"id\":\"s_1\",\"delta\":\"{s}\"}}\n\n", .{ channel, chunk[0..n] });
        }
    }
    for (0..copies) |_| {
        if (std.mem.eql(u8, channel, "tool")) {
            try out.writer.print("data: {{\"type\":\"tool-input-delta\",\"id\":\"tc_1\",\"delta\":\"{s}\"}}\n\n", .{unit});
        } else {
            try out.writer.print("data: {{\"type\":\"{s}\",\"id\":\"s_1\",\"delta\":\"{s}\"}}\n\n", .{ channel, unit });
        }
    }
    try out.writer.writeAll("data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n\n");
}

test "streaming repetition breaker: SSE channels abort on 8 KiB repeat past 16 KiB and map error text" {
    const alloc = std.testing.allocator;
    const unit = "REPEAT_UNIT_32_BYTES_0123456789!";
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
        fn tool(_: *anyopaque, _: []const u8, _: []const u8, _: ?[]const u8, _: ?[]const u8) void {}
    };
    for ([_][]const u8{ "text-delta", "reasoning-delta", "tool" }) |channel| {
        var buf: std.Io.Writer.Allocating = .init(alloc);
        defer buf.deinit();
        try appendRepetitionTestStream(&buf, channel, unit, 300, 17 * 1024);
        var reader = std.Io.Reader.fixed(buf.written());
        var cancelled = std.atomic.Value(bool).init(false);
        const res = consumeSseStreamBounded(alloc, &reader, undefined, Noop.chunk, Noop.tool, null, null, Noop.chunk, null, Noop.chunk, null, null, null, &cancelled, null, null, null, max_sse_aggregate_bytes, null, .{}, null, null, .{});
        if (res) |c| {
            var owned = c;
            deinitGatewayCompletion(alloc, &owned);
            return error.TestExpectedError;
        } else |err| {
            try std.testing.expectEqual(error.GatewayStreamRepetition, err);
        }
    }
    try std.testing.expectEqualStrings("reply too large to read", types.knownErrorText("GatewayStreamTooLarge") orelse "");
    try std.testing.expect(types.knownErrorText("GatewayStreamRepetition") != null);
    try std.testing.expect(networkFailureCause(error.GatewayStreamTooLarge) == null);
    try std.testing.expect(networkFailureCause(error.GatewayStreamRepetition) == null);
    try std.testing.expectEqual(@as(usize, 64 * 1024 * 1024), max_sse_aggregate_bytes);

    // Repeating < 8 KiB past 16 KiB completes cleanly and frees tool detector on tool-input-end.
    var ok_buf: std.Io.Writer.Allocating = .init(alloc);
    defer ok_buf.deinit();
    try ok_buf.writer.writeAll("data: {\"type\":\"tool-input-start\",\"id\":\"tc_1\",\"toolName\":\"edit_file\"}\n\n");
    var pad: usize = 0;
    while (pad < 17 * 1024) : (pad += 16) {
        var chunk: [16]u8 = undefined;
        for (0..16) |j| {
            const x = (pad + j) *% 2654435761;
            chunk[j] = @intCast('a' + ((x ^ (x >> 7) ^ (x >> 15)) % 26));
        }
        try ok_buf.writer.print("data: {{\"type\":\"tool-input-delta\",\"id\":\"tc_1\",\"delta\":\"{s}\"}}\n\n", .{chunk});
    }
    for (0..20) |_| try ok_buf.writer.print("data: {{\"type\":\"tool-input-delta\",\"id\":\"tc_1\",\"delta\":\"{s}\"}}\n\n", .{unit});
    try ok_buf.writer.writeAll("data: {\"type\":\"tool-input-end\",\"id\":\"tc_1\"}\n\ndata: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n\n");
    var ok_reader = std.Io.Reader.fixed(ok_buf.written());
    var ok_cancel = std.atomic.Value(bool).init(false);
    var ok_comp = try consumeSseStreamBounded(alloc, &ok_reader, undefined, Noop.chunk, Noop.tool, null, null, null, null, null, null, null, null, &ok_cancel, null, null, null, max_sse_aggregate_bytes, null, .{}, null, null, .{});
    deinitGatewayCompletion(alloc, &ok_comp);

    // Aggregate stream byte cap parameter maps StreamTooLarge -> GatewayStreamTooLarge.
    const wire = "data: {\"type\":\"text-delta\",\"id\":\"t1\",\"delta\":\"ok\"}\n\ndata: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n\n";
    var under = std.Io.Reader.fixed(wire);
    var cancel_cap = std.atomic.Value(bool).init(false);
    var under_comp = try consumeSseStreamBounded(alloc, &under, undefined, Noop.chunk, null, null, null, null, null, null, null, null, null, &cancel_cap, null, null, null, wire.len, null, .{}, null, null, .{});
    deinitGatewayCompletion(alloc, &under_comp);
    var over = std.Io.Reader.fixed(wire);
    try std.testing.expectError(error.GatewayStreamTooLarge, consumeSseStreamBounded(alloc, &over, undefined, Noop.chunk, null, null, null, null, null, null, null, null, null, &cancel_cap, null, null, null, wire.len - 1, null, .{}, null, null, .{}));

    // providerExecuted propagates on tool-input-start (including empty name) and tool-call.
    const Capture = struct {
        bufs: [4][32]u8 = undefined,
        lens: [4]usize = .{ 0, 0, 0, 0 },
        count: usize = 0,
        fn onProv(raw: *anyopaque, name: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            @memcpy(self.bufs[self.count][0..name.len], name);
            self.lens[self.count] = name.len;
            self.count += 1;
        }
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };
    const prov_wire =
        "data: {\"type\":\"tool-input-start\",\"id\":\"p1\",\"toolName\":\"\",\"providerExecuted\":true}\n\n" ++
        "data: {\"type\":\"tool-input-start\",\"id\":\"p2\",\"toolName\":\"code_execution\",\"providerExecuted\":true}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"p3\",\"toolName\":\"web_search\",\"input\":{},\"providerExecuted\":true}\n\n" ++
        "data: {\"type\":\"tool-input-start\",\"id\":\"l1\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n\n";
    var cap = Capture{};
    var prov_reader = std.Io.Reader.fixed(prov_wire);
    var prov_comp = try consumeSseStreamBounded(alloc, &prov_reader, &cap, Capture.chunk, null, null, null, null, null, null, null, null, Capture.onProv, &cancel_cap, null, null, null, max_sse_aggregate_bytes, null, .{}, null, null, .{});
    deinitGatewayCompletion(alloc, &prov_comp);
    try std.testing.expectEqual(@as(usize, 3), cap.count);
    try std.testing.expectEqualStrings("", cap.bufs[0][0..cap.lens[0]]);
    try std.testing.expectEqualStrings("code_execution", cap.bufs[1][0..cap.lens[1]]);
    try std.testing.expectEqualStrings("web_search", cap.bufs[2][0..cap.lens[2]]);
}

test "streaming repetition breaker: SSE error marks connection closing without returning to pool" {
    var harness = try ConnectionSetupHarness.init(.malformed_sse_then_eof_chunk, false);
    defer harness.deinit();
    try harness.start();

    var pool: http_pool.HttpPool = undefined;
    pool.init(std.testing.allocator);
    defer _ = pool.deinit();

    var cancel_flag = std.atomic.Value(bool).init(false);
    var callback_ctx: u8 = 0;
    try std.testing.expectError(error.MalformedGatewaySseEvent, streamGatewayCompletionCore(
        std.testing.allocator,
        .{
            .api_key = "test-key",
            .model = "test/model",
            .retry_count = 1,
            .chat_url = harness.url,
            .payload = "{}",
            .shared_pool = &pool,
        },
        @ptrCast(&callback_ctx),
        discardConnectionSetupTestChunk,
        null,
        &cancel_flag,
        null,
        true,
    ));
    try std.testing.expectEqual(@as(usize, 0), pool.freeConnectionCount());
    var second = try pooledLoopbackCall(&pool, harness.url);
    defer second.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), harness.fixture.accepted_count.load(.seq_cst));
    _ = pool.deinit();
    harness.fixture.deinit();
    if (harness.fixture.failure) |err| return err;
}

test "GatewayReplayBuilder deduplicates identical vertex thoughtSignature keeping googleVertex" {
    const alloc = std.testing.allocator;
    const Helper = struct {
        fn expectJsonEq(expected: std.json.Value, actual: std.json.Value) anyerror!void {
            try std.testing.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(actual));
            switch (expected) {
                .null => {},
                .bool => |b| try std.testing.expectEqual(b, actual.bool),
                .integer => |n| try std.testing.expectEqual(n, actual.integer),
                .float => |f| try std.testing.expectEqual(f, actual.float),
                .number_string => |s| try std.testing.expectEqualStrings(s, actual.number_string),
                .string => |s| try std.testing.expectEqualStrings(s, actual.string),
                .array => |arr| {
                    try std.testing.expectEqual(arr.items.len, actual.array.items.len);
                    for (arr.items, actual.array.items) |ev, av| try expectJsonEq(ev, av);
                },
                .object => |obj| {
                    try std.testing.expectEqual(obj.count(), actual.object.count());
                    var it = obj.iterator();
                    while (it.next()) |entry| {
                        const got = actual.object.get(entry.key_ptr.*) orelse return error.TestExpectedEqual;
                        try expectJsonEq(entry.value_ptr.*, got);
                    }
                },
            }
        }

        fn snapshot(a: std.mem.Allocator, value: std.json.Value) ![]u8 {
            var out: std.Io.Writer.Allocating = .init(a);
            errdefer out.deinit();
            try text_utils.writeJsonCompact(value, &out.writer);
            return out.toOwnedSlice();
        }

        fn runEvents(
            a: std.mem.Allocator,
            events: []const []const u8,
            content: []const u8,
            calls: []const types.ToolCall,
        ) ![]u8 {
            var replay = GatewayReplayBuilder{ .alloc = a };
            defer replay.deinit();
            for (events) |event| {
                const parsed = try std.json.parseFromSlice(std.json.Value, a, event, .{});
                defer parsed.deinit();
                const before = try snapshot(a, parsed.value);
                defer a.free(before);
                try replay.observe(parsed.value, 0, false);
                const after = try snapshot(a, parsed.value);
                defer a.free(after);
                try std.testing.expectEqualStrings(before, after);
            }
            return (try replay.finish(content, calls, .keep)) orelse error.TestUnexpectedResult;
        }

        fn expectSingleOptions(
            a: std.mem.Allocator,
            events: []const []const u8,
            content: []const u8,
            calls: []const types.ToolCall,
            expected_type: []const u8,
            expected_opts_json: []const u8,
        ) !void {
            const raw = try runEvents(a, events, content, calls);
            defer a.free(raw);
            const parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
            defer parsed.deinit();
            try std.testing.expectEqual(@as(usize, 1), parsed.value.array.items.len);
            const part = parsed.value.array.items[0].object;
            try std.testing.expectEqualStrings(expected_type, part.get("type").?.string);
            const opts = part.get("providerOptions") orelse return error.TestUnexpectedResult;
            const expected = try std.json.parseFromSlice(std.json.Value, a, expected_opts_json, .{});
            defer expected.deinit();
            try expectJsonEq(expected.value, opts);
        }
    };

    const call_c1 = [_]types.ToolCall{.{ .id = "c1", .name = "read_file", .arguments_json = "{}" }};
    const call_c2 = [_]types.ToolCall{.{ .id = "c2", .name = "read_file", .arguments_json = "{}" }};
    const call_prov = [_]types.ToolCall{.{ .id = "c1", .provisional_id = "p1", .name = "read_file", .arguments_json = "{}" }};
    const dup = "{\"googleVertex\":{\"thoughtSignature\":\"SIG\"},\"vertex\":{\"thoughtSignature\":\"SIG\"}}";
    const rev = "{\"vertex\":{\"thoughtSignature\":\"SIG\"},\"googleVertex\":{\"thoughtSignature\":\"SIG\"}}";
    const gv_only = "{\"googleVertex\":{\"thoughtSignature\":\"SIG\"}}";
    const v_only = "{\"vertex\":{\"thoughtSignature\":\"SIG\"}}";

    // (a) Same-event duplicate on reasoning, tool-call, tool-input-start, and text.
    try Helper.expectSingleOptions(alloc, &.{
        "{\"type\":\"reasoning-start\",\"id\":\"r1\",\"providerMetadata\":" ++ dup ++ "}",
        "{\"type\":\"reasoning-end\",\"id\":\"r1\"}",
    }, "", &.{}, "reasoning", gv_only);
    try Helper.expectSingleOptions(alloc, &.{
        "{\"type\":\"tool-call\",\"toolCallId\":\"c1\",\"toolName\":\"read_file\",\"input\":{},\"providerMetadata\":" ++ dup ++ "}",
    }, "", &call_c1, "tool-call", gv_only);
    try Helper.expectSingleOptions(alloc, &.{
        "{\"type\":\"tool-input-start\",\"id\":\"c2\",\"toolName\":\"read_file\",\"providerMetadata\":" ++ dup ++ "}",
    }, "", &call_c2, "tool-call", gv_only);
    try Helper.expectSingleOptions(alloc, &.{
        "{\"type\":\"text-start\",\"id\":\"t1\",\"providerMetadata\":" ++ dup ++ "}",
        "{\"type\":\"text-delta\",\"id\":\"t1\",\"delta\":\"hi\"}",
        "{\"type\":\"text-end\",\"id\":\"t1\"}",
    }, "hi", &.{}, "text", gv_only);

    // (b) Reversed key order.
    try Helper.expectSingleOptions(alloc, &.{
        "{\"type\":\"reasoning-start\",\"id\":\"r1\",\"providerMetadata\":" ++ rev ++ "}",
        "{\"type\":\"reasoning-end\",\"id\":\"r1\"}",
    }, "", &.{}, "reasoning", gv_only);

    // (c) Cross-event merge in both orders (reasoning, tool-input-start/tool-call, and provisional_id finish merge).
    try Helper.expectSingleOptions(alloc, &.{
        "{\"type\":\"reasoning-start\",\"id\":\"r1\",\"providerMetadata\":" ++ gv_only ++ "}",
        "{\"type\":\"reasoning-end\",\"id\":\"r1\",\"providerMetadata\":" ++ v_only ++ "}",
    }, "", &.{}, "reasoning", gv_only);
    try Helper.expectSingleOptions(alloc, &.{
        "{\"type\":\"reasoning-start\",\"id\":\"r1\",\"providerMetadata\":" ++ v_only ++ "}",
        "{\"type\":\"reasoning-end\",\"id\":\"r1\",\"providerMetadata\":" ++ gv_only ++ "}",
    }, "", &.{}, "reasoning", gv_only);
    try Helper.expectSingleOptions(alloc, &.{
        "{\"type\":\"tool-input-start\",\"id\":\"c1\",\"toolName\":\"read_file\",\"providerMetadata\":" ++ gv_only ++ "}",
        "{\"type\":\"tool-call\",\"toolCallId\":\"c1\",\"toolName\":\"read_file\",\"input\":{},\"providerMetadata\":" ++ v_only ++ "}",
    }, "", &call_c1, "tool-call", gv_only);
    try Helper.expectSingleOptions(alloc, &.{
        "{\"type\":\"tool-input-start\",\"id\":\"p1\",\"toolName\":\"read_file\",\"providerMetadata\":" ++ v_only ++ "}",
        "{\"type\":\"tool-call\",\"toolCallId\":\"c1\",\"toolName\":\"read_file\",\"input\":{},\"providerMetadata\":" ++ gv_only ++ "}",
    }, "", &call_prov, "tool-call", gv_only);

    // (d) Sibling keys on vertex: keep sibling, drop thoughtSignature, and never mutate caller ObjectMap.
    const sib_expected = "{\"googleVertex\":{\"thoughtSignature\":\"SIG\"},\"vertex\":{\"serverToolCallId\":\"x\"}}";
    const sib_events = [_][]const u8{
        "{\"type\":\"reasoning-start\",\"id\":\"r1\",\"providerMetadata\":{\"googleVertex\":{\"thoughtSignature\":\"SIG\"},\"vertex\":{\"thoughtSignature\":\"SIG\",\"serverToolCallId\":\"x\"}}}",
        "{\"type\":\"reasoning-start\",\"id\":\"r1\",\"providerMetadata\":{\"vertex\":{\"serverToolCallId\":\"x\",\"thoughtSignature\":\"SIG\"},\"googleVertex\":{\"thoughtSignature\":\"SIG\"}}}",
    };
    for (sib_events) |start_event| {
        var replay = GatewayReplayBuilder{ .alloc = alloc };
        defer replay.deinit();
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, start_event, .{});
        defer parsed.deinit();
        try replay.observe(parsed.value, 0, false);
        const caller_vertex = parsed.value.object.get("providerMetadata").?.object.get("vertex").?.object;
        try std.testing.expectEqual(@as(usize, 2), caller_vertex.count());
        try std.testing.expectEqualStrings("SIG", caller_vertex.get("thoughtSignature").?.string);
        try std.testing.expectEqualStrings("x", caller_vertex.get("serverToolCallId").?.string);
        const end_ev = try std.json.parseFromSlice(std.json.Value, alloc, "{\"type\":\"reasoning-end\",\"id\":\"r1\"}", .{});
        defer end_ev.deinit();
        try replay.observe(end_ev.value, 0, false);
        const raw = (try replay.finish("", &.{}, .keep)).?;
        defer alloc.free(raw);
        const out_parsed = try std.json.parseFromSlice(std.json.Value, alloc, raw, .{});
        defer out_parsed.deinit();
        const expected = try std.json.parseFromSlice(std.json.Value, alloc, sib_expected, .{});
        defer expected.deinit();
        try Helper.expectJsonEq(expected.value, out_parsed.value.array.items[0].object.get("providerOptions").?);
    }
    try Helper.expectSingleOptions(alloc, &.{
        "{\"type\":\"reasoning-start\",\"id\":\"r1\",\"providerMetadata\":" ++ gv_only ++ "}",
        "{\"type\":\"reasoning-end\",\"id\":\"r1\",\"providerMetadata\":{\"vertex\":{\"thoughtSignature\":\"SIG\",\"serverToolCallId\":\"x\"}}}",
    }, "", &.{}, "reasoning", sib_expected);

    // (e) Sibling keys on googleVertex stay intact while duplicate vertex is removed.
    try Helper.expectSingleOptions(alloc, &.{
        "{\"type\":\"reasoning-start\",\"id\":\"r1\",\"providerMetadata\":{\"googleVertex\":{\"thoughtSignature\":\"SIG\",\"extra\":1},\"vertex\":{\"thoughtSignature\":\"SIG\"}}}",
        "{\"type\":\"reasoning-end\",\"id\":\"r1\"}",
    }, "", &.{}, "reasoning", "{\"googleVertex\":{\"thoughtSignature\":\"SIG\",\"extra\":1}}");

    // (f) Differing thoughtSignature kept; empty identical strings deduped; empty vs non-empty kept.
    const diff_meta = "{\"googleVertex\":{\"thoughtSignature\":\"SIG_A\"},\"vertex\":{\"thoughtSignature\":\"SIG_B\"}}";
    try Helper.expectSingleOptions(alloc, &.{
        "{\"type\":\"reasoning-start\",\"id\":\"r1\",\"providerMetadata\":" ++ diff_meta ++ "}",
        "{\"type\":\"reasoning-end\",\"id\":\"r1\"}",
    }, "", &.{}, "reasoning", diff_meta);
    const empty_vs_non = "{\"googleVertex\":{\"thoughtSignature\":\"\"},\"vertex\":{\"thoughtSignature\":\"SIG_B\"}}";
    try Helper.expectSingleOptions(alloc, &.{
        "{\"type\":\"reasoning-start\",\"id\":\"r1\",\"providerMetadata\":" ++ empty_vs_non ++ "}",
        "{\"type\":\"reasoning-end\",\"id\":\"r1\"}",
    }, "", &.{}, "reasoning", empty_vs_non);
    try Helper.expectSingleOptions(alloc, &.{
        "{\"type\":\"reasoning-start\",\"id\":\"r1\",\"providerMetadata\":{\"googleVertex\":{\"thoughtSignature\":\"\"},\"vertex\":{\"thoughtSignature\":\"\"}}}",
        "{\"type\":\"reasoning-end\",\"id\":\"r1\"}",
    }, "", &.{}, "reasoning", "{\"googleVertex\":{\"thoughtSignature\":\"\"}}");

    // (g) Non-string/null thoughtSignature values are kept unchanged; non-object namespaces stay rejected.
    for ([_][]const u8{
        "{\"googleVertex\":{\"thoughtSignature\":null},\"vertex\":{\"thoughtSignature\":null}}",
        "{\"googleVertex\":{\"thoughtSignature\":123},\"vertex\":{\"thoughtSignature\":123}}",
        "{\"googleVertex\":{\"thoughtSignature\":\"123\"},\"vertex\":{\"thoughtSignature\":123}}",
        "{\"googleVertex\":{\"thoughtSignature\":true},\"vertex\":{\"thoughtSignature\":true}}",
        "{\"googleVertex\":{\"thoughtSignature\":\"SIG\"},\"vertex\":{\"thoughtSignature\":null}}",
    }) |meta| {
        const start_ev = try alloc.print("{{\"type\":\"reasoning-start\",\"id\":\"r1\",\"providerMetadata\":{s}}}", .{meta});
        defer alloc.free(start_ev);
        try Helper.expectSingleOptions(alloc, &.{ start_ev, "{\"type\":\"reasoning-end\",\"id\":\"r1\"}" }, "", &.{}, "reasoning", meta);
    }
    for ([_][]const u8{
        "{\"googleVertex\":{\"thoughtSignature\":\"SIG\"},\"vertex\":null}",
        "{\"googleVertex\":null,\"vertex\":{\"thoughtSignature\":\"SIG\"}}",
    }) |invalid_meta| {
        var replay = GatewayReplayBuilder{ .alloc = alloc };
        defer replay.deinit();
        const ev = try alloc.print("{{\"type\":\"reasoning-start\",\"id\":\"r1\",\"providerMetadata\":{s}}}", .{invalid_meta});
        defer alloc.free(ev);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, ev, .{});
        defer parsed.deinit();
        try std.testing.expectError(error.InvalidProviderState, replay.observe(parsed.value, 0, false));
        const parsed_meta = try std.json.parseFromSlice(std.json.Value, alloc, invalid_meta, .{});
        defer parsed_meta.deinit();
        try std.testing.expectError(error.InvalidProviderState, mergeReplayMetadata(alloc, null, parsed_meta.value));
    }

    // (h) google namespace is untouched.
    const google_pair = "{\"google\":{\"thoughtSignature\":\"SIG\"},\"googleVertex\":{\"thoughtSignature\":\"SIG\"}}";
    try Helper.expectSingleOptions(alloc, &.{
        "{\"type\":\"reasoning-start\",\"id\":\"r1\",\"providerMetadata\":" ++ google_pair ++ "}",
        "{\"type\":\"reasoning-end\",\"id\":\"r1\"}",
    }, "", &.{}, "reasoning", google_pair);
    try Helper.expectSingleOptions(alloc, &.{
        "{\"type\":\"reasoning-start\",\"id\":\"r1\",\"providerMetadata\":{\"google\":{\"thoughtSignature\":\"SIG\"},\"googleVertex\":{\"thoughtSignature\":\"SIG\"},\"vertex\":{\"thoughtSignature\":\"SIG\"}}}",
        "{\"type\":\"reasoning-end\",\"id\":\"r1\"}",
    }, "", &.{}, "reasoning", google_pair);

    // (i) 2.5 MiB duplicated thoughtSignature (5 MiB raw > 4 MiB cap) fits inside ProviderReplay.max_bytes.
    const big_len: usize = 5 * 512 * 1024;
    const big_sig = try alloc.alloc(u8, big_len);
    defer alloc.free(big_sig);
    @memset(big_sig, 'A');
    const big_same = try alloc.print(
        "{{\"type\":\"reasoning-start\",\"id\":\"r1\",\"providerMetadata\":{{\"googleVertex\":{{\"thoughtSignature\":\"{s}\"}},\"vertex\":{{\"thoughtSignature\":\"{s}\"}}}}}}",
        .{ big_sig, big_sig },
    );
    defer alloc.free(big_same);
    try std.testing.expect(big_same.len > types.ProviderReplay.max_bytes);
    {
        var replay = GatewayReplayBuilder{ .alloc = alloc };
        defer replay.deinit();
        const ev1 = try std.json.parseFromSlice(std.json.Value, alloc, big_same, .{});
        defer ev1.deinit();
        try replay.observe(ev1.value, 0, false);
        const ev2 = try std.json.parseFromSlice(std.json.Value, alloc, "{\"type\":\"reasoning-end\",\"id\":\"r1\"}", .{});
        defer ev2.deinit();
        try replay.observe(ev2.value, 0, false);
        const raw = (try replay.finish("", &.{}, .keep)).?;
        defer alloc.free(raw);
        try std.testing.expect(raw.len <= types.ProviderReplay.max_bytes);
        try std.testing.expect(replay.retained_bytes <= types.ProviderReplay.max_bytes);
        const out_parsed = try std.json.parseFromSlice(std.json.Value, alloc, raw, .{});
        defer out_parsed.deinit();
        const opts = out_parsed.value.array.items[0].object.get("providerOptions").?.object;
        try std.testing.expectEqual(big_len, opts.get("googleVertex").?.object.get("thoughtSignature").?.string.len);
        try std.testing.expect(opts.get("vertex") == null);
    }

    // Allocation-failure safety on dedupe with sibling key (no leak, no caller mutation).
    const OomCheck = struct {
        fn run(a: std.mem.Allocator) !void {
            var replay = GatewayReplayBuilder{ .alloc = a };
            defer replay.deinit();
            const parsed = try std.json.parseFromSlice(
                std.json.Value,
                a,
                "{\"type\":\"reasoning-start\",\"id\":\"r1\",\"providerMetadata\":{\"googleVertex\":{\"thoughtSignature\":\"SIG\"},\"vertex\":{\"thoughtSignature\":\"SIG\",\"serverToolCallId\":\"x\"}}}",
                .{},
            );
            defer parsed.deinit();
            try replay.observe(parsed.value, 0, false);
            const end_ev = try std.json.parseFromSlice(std.json.Value, a, "{\"type\":\"reasoning-end\",\"id\":\"r1\"}", .{});
            defer end_ev.deinit();
            try replay.observe(end_ev.value, 0, false);
            const raw = (replay.finish("", &.{}, .keep) catch |err| switch (err) {
                error.WriteFailed => return error.OutOfMemory,
                else => return err,
            }).?;
            defer a.free(raw);
            try std.testing.expect(parsed.value.object.get("providerMetadata").?.object.get("vertex").?.object.get("thoughtSignature") != null);
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, OomCheck.run, .{});
}

test "GatewayReplayBuilder fuzz vertex thoughtSignature deduplication" {
    const alloc = std.testing.allocator;
    const Helper = struct {
        const SigChoice = enum { missing, sig_a, sig_b, empty_str, null_val, int_val };
        const ns_names = [_][]const u8{ "googleVertex", "vertex", "google", "other" };
        const field_names = [_][]const u8{ "thoughtSignature", "serverToolCallId", "extra", "tag" };

        fn writeEventWithMeta(
            out: *std.Io.Writer,
            kind: vercel_protocol.ReplayPartKind,
            event_index: usize,
            num_events: usize,
            meta_json: []const u8,
        ) !void {
            switch (kind) {
                .reasoning => {
                    if (event_index == 0) {
                        try out.print("{{\"type\":\"reasoning-start\",\"id\":\"r1\",\"providerMetadata\":{s}}}", .{meta_json});
                    } else if (event_index == 1 and num_events == 3) {
                        try out.print("{{\"type\":\"reasoning-delta\",\"id\":\"r1\",\"delta\":\"\",\"providerMetadata\":{s}}}", .{meta_json});
                    } else {
                        try out.print("{{\"type\":\"reasoning-end\",\"id\":\"r1\",\"providerMetadata\":{s}}}", .{meta_json});
                    }
                },
                .text => {
                    if (event_index == 0) {
                        try out.print("{{\"type\":\"text-start\",\"id\":\"t1\",\"providerMetadata\":{s}}}", .{meta_json});
                    } else if (event_index == 1 and num_events == 3) {
                        try out.print("{{\"type\":\"text-delta\",\"id\":\"t1\",\"delta\":\"\",\"providerMetadata\":{s}}}", .{meta_json});
                    } else {
                        try out.print("{{\"type\":\"text-end\",\"id\":\"t1\",\"providerMetadata\":{s}}}", .{meta_json});
                    }
                },
                .tool_call => {
                    if (event_index + 1 == num_events) {
                        try out.print("{{\"type\":\"tool-call\",\"toolCallId\":\"c1\",\"toolName\":\"read_file\",\"input\":{{}},\"providerMetadata\":{s}}}", .{meta_json});
                    } else if (event_index == 0) {
                        try out.print("{{\"type\":\"tool-input-start\",\"id\":\"c1\",\"toolName\":\"read_file\",\"providerMetadata\":{s}}}", .{meta_json});
                    } else {
                        try out.print("{{\"type\":\"tool-input-delta\",\"id\":\"c1\",\"delta\":\"{{}}\",\"providerMetadata\":{s}}}", .{meta_json});
                    }
                },
                .custom => unreachable,
            }
        }

        fn jsonEq(a: std.json.Value, b: std.json.Value) bool {
            if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
            return switch (a) {
                .null => true,
                .bool => |v| v == b.bool,
                .integer => |v| v == b.integer,
                .float => |v| v == b.float,
                .number_string => |v| std.mem.eql(u8, v, b.number_string),
                .string => |v| std.mem.eql(u8, v, b.string),
                .array => |arr| blk: {
                    if (arr.items.len != b.array.items.len) break :blk false;
                    for (arr.items, b.array.items) |x, y| if (!jsonEq(x, y)) break :blk false;
                    break :blk true;
                },
                .object => |obj| blk: {
                    if (obj.count() != b.object.count()) break :blk false;
                    var it = obj.iterator();
                    while (it.next()) |entry| {
                        const other = b.object.get(entry.key_ptr.*) orelse break :blk false;
                        if (!jsonEq(entry.value_ptr.*, other)) break :blk false;
                    }
                    break :blk true;
                },
            };
        }

        fn snapshot(a: std.mem.Allocator, value: std.json.Value) ![]u8 {
            var out: std.Io.Writer.Allocating = .init(a);
            errdefer out.deinit();
            try text_utils.writeJsonCompact(value, &out.writer);
            return out.toOwnedSlice();
        }
    };

    var prng = std.Random.DefaultPrng.init(0x2026_1234);
    const rand = prng.random();
    const kinds = [_]vercel_protocol.ReplayPartKind{ .reasoning, .text, .tool_call };
    const calls = [_]types.ToolCall{.{ .id = "c1", .name = "read_file", .arguments_json = "{}" }};

    for (0..500) |trial| {
        var scratch = std.heap.ArenaAllocator.init(alloc);
        defer scratch.deinit();
        const arena = scratch.allocator();

        const kind = kinds[rand.uintLessThan(usize, kinds.len)];
        const num_events = rand.intRangeAtMost(usize, 1, 3);
        const sig_a = if (trial % 17 == 0)
            try arena.print("sig\\a\"{d}", .{trial})
        else
            try arena.print("sig-a-{d}", .{trial});
        const sig_b = try arena.print("sig-b-{d}", .{trial});

        var ns_sigs: [4]Helper.SigChoice = undefined;
        for (&ns_sigs) |*choice| {
            choice.* = switch (rand.intRangeAtMost(u8, 0, 7)) {
                0, 1, 2 => .sig_a,
                3 => .sig_b,
                4 => .empty_str,
                5 => .null_val,
                6 => .int_val,
                else => .missing,
            };
        }

        var raw_merged: std.json.ObjectMap = .empty;
        var replay = GatewayReplayBuilder{ .alloc = alloc };
        defer replay.deinit();

        var trace_events: std.Io.Writer.Allocating = .init(arena);
        errdefer std.debug.print("fuzz trial {d} failed; events={s}\n", .{ trial, trace_events.written() });

        for (0..num_events) |ev_idx| {
            var meta_out: std.Io.Writer.Allocating = .init(arena);
            try meta_out.writer.writeByte('{');
            var wrote_ns = false;
            var ns_order = [_]usize{ 0, 1, 2, 3 };
            rand.shuffle(usize, &ns_order);
            for (ns_order) |ni| {
                if (rand.intRangeAtMost(u8, 0, 99) >= 65) continue;
                const ns_name = Helper.ns_names[ni];
                if (wrote_ns) try meta_out.writer.writeByte(',');
                wrote_ns = true;
                try text_utils.writeJsonCompact(ns_name, &meta_out.writer);
                try meta_out.writer.writeAll(":{");
                var wrote_field = false;
                var field_order = [_]usize{ 0, 1, 2, 3 };
                rand.shuffle(usize, &field_order);
                for (field_order) |fi| {
                    if (fi == 0) {
                        if (ns_sigs[ni] == .missing or rand.intRangeAtMost(u8, 0, 99) >= 75) continue;
                        if (wrote_field) try meta_out.writer.writeByte(',');
                        wrote_field = true;
                        try meta_out.writer.writeAll("\"thoughtSignature\":");
                        const val: std.json.Value = switch (ns_sigs[ni]) {
                            .sig_a => .{ .string = sig_a },
                            .sig_b => .{ .string = sig_b },
                            .empty_str => .{ .string = "" },
                            .null_val => .null,
                            .int_val => .{ .integer = @intCast(trial) },
                            .missing => unreachable,
                        };
                        try text_utils.writeJsonCompact(val, &meta_out.writer);
                    } else {
                        if (rand.intRangeAtMost(u8, 0, 99) >= 30) continue;
                        if (wrote_field) try meta_out.writer.writeByte(',');
                        wrote_field = true;
                        try text_utils.writeJsonCompact(Helper.field_names[fi], &meta_out.writer);
                        try meta_out.writer.writeByte(':');
                        const val: std.json.Value = switch (fi) {
                            1 => .{ .string = try arena.print("srv-{d}-{d}", .{ trial, ev_idx }) },
                            2 => .{ .integer = @intCast(ev_idx + 1) },
                            3 => if (rand.boolean()) .{ .bool = rand.boolean() } else .null,
                            else => unreachable,
                        };
                        try text_utils.writeJsonCompact(val, &meta_out.writer);
                    }
                }
                try meta_out.writer.writeByte('}');
            }
            try meta_out.writer.writeByte('}');

            const meta_parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, meta_out.written(), .{});
            var ns_it = meta_parsed.object.iterator();
            while (ns_it.next()) |ns_entry| {
                const slot = try raw_merged.getOrPut(arena, ns_entry.key_ptr.*);
                if (!slot.found_existing) slot.value_ptr.* = .{ .object = .empty };
                var f_it = ns_entry.value_ptr.object.iterator();
                while (f_it.next()) |f_entry| {
                    try slot.value_ptr.object.put(arena, f_entry.key_ptr.*, f_entry.value_ptr.*);
                }
            }

            var ev_out: std.Io.Writer.Allocating = .init(arena);
            try Helper.writeEventWithMeta(&ev_out.writer, kind, ev_idx, num_events, meta_out.written());
            try trace_events.writer.print("{s}\n", .{ev_out.written()});

            const parsed = try std.json.parseFromSlice(std.json.Value, alloc, ev_out.written(), .{});
            defer parsed.deinit();
            const before = try Helper.snapshot(arena, parsed.value);
            try replay.observe(parsed.value, 0, false);
            const after = try Helper.snapshot(arena, parsed.value);
            try std.testing.expectEqualStrings(before, after);
        }

        if (num_events == 1 and (kind == .reasoning or kind == .text)) {
            const close_json = if (kind == .reasoning) "{\"type\":\"reasoning-end\",\"id\":\"r1\"}" else "{\"type\":\"text-end\",\"id\":\"t1\"}";
            const close_parsed = try std.json.parseFromSlice(std.json.Value, alloc, close_json, .{});
            defer close_parsed.deinit();
            try replay.observe(close_parsed.value, 0, false);
        }

        const gv_raw = if (raw_merged.get("googleVertex")) |v| v.object else null;
        const v_raw = if (raw_merged.get("vertex")) |v| v.object else null;
        const gv_sig: ?[]const u8 = if (gv_raw) |obj| if (obj.get("thoughtSignature")) |val| if (val == .string) val.string else null else null else null;
        const v_sig: ?[]const u8 = if (v_raw) |obj| if (obj.get("thoughtSignature")) |val| if (val == .string) val.string else null else null else null;
        const should_dedupe = gv_sig != null and v_sig != null and std.mem.eql(u8, gv_sig.?, v_sig.?);
        const vertex_had_only_sig = v_raw != null and v_raw.?.count() == 1 and v_raw.?.get("thoughtSignature") != null;

        var expected_opts: std.json.ObjectMap = .empty;
        var raw_it = raw_merged.iterator();
        while (raw_it.next()) |ns_entry| {
            const ns_name = ns_entry.key_ptr.*;
            var dst: std.json.ObjectMap = .empty;
            var f_it = ns_entry.value_ptr.object.iterator();
            while (f_it.next()) |f_entry| {
                if (should_dedupe and std.mem.eql(u8, ns_name, "vertex") and std.mem.eql(u8, f_entry.key_ptr.*, "thoughtSignature")) continue;
                try dst.put(arena, f_entry.key_ptr.*, f_entry.value_ptr.*);
            }
            if (dst.count() > 0) try expected_opts.put(arena, ns_name, .{ .object = dst });
        }

        const finished = try replay.finish("", if (kind == .tool_call) &calls else &.{}, .keep);
        defer if (finished) |buf| alloc.free(buf);

        if (expected_opts.count() == 0) {
            if (kind == .reasoning) {
                const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, finished.?, .{});
                try std.testing.expectEqual(@as(usize, 1), parsed.array.items.len);
                try std.testing.expect(parsed.array.items[0].object.get("providerOptions") == null);
            } else {
                try std.testing.expect(finished == null);
            }
            continue;
        }

        const parsed_out = try std.json.parseFromSliceLeaky(std.json.Value, arena, finished.?, .{});
        try std.testing.expectEqual(@as(usize, 1), parsed_out.array.items.len);
        const actual_val = parsed_out.array.items[0].object.get("providerOptions") orelse return error.TestUnexpectedResult;
        const actual_opts = actual_val.object;
        try std.testing.expect(Helper.jsonEq(.{ .object = expected_opts }, actual_val));

        const actual_vertex = actual_opts.get("vertex");
        if (should_dedupe) {
            if (vertex_had_only_sig) {
                try std.testing.expect(actual_vertex == null);
            } else {
                try std.testing.expect(actual_vertex != null);
                try std.testing.expect(actual_vertex.?.object.get("thoughtSignature") == null);
            }
        } else if (v_raw != null and v_raw.?.get("thoughtSignature") != null) {
            try std.testing.expect(actual_vertex != null);
            try std.testing.expect(actual_vertex.?.object.get("thoughtSignature") != null);
        }

        // Idempotence: feeding the emitted providerOptions back through a fresh builder yields the same output.
        const first_opts_json = try Helper.snapshot(arena, actual_val);
        var replay2 = GatewayReplayBuilder{ .alloc = alloc };
        defer replay2.deinit();
        const rerun_start_json = try arena.print("{{\"type\":\"reasoning-start\",\"id\":\"r1\",\"providerMetadata\":{s}}}", .{first_opts_json});
        const rerun_start = try std.json.parseFromSlice(std.json.Value, alloc, rerun_start_json, .{});
        defer rerun_start.deinit();
        try replay2.observe(rerun_start.value, 0, false);
        const rerun_end = try std.json.parseFromSlice(std.json.Value, alloc, "{\"type\":\"reasoning-end\",\"id\":\"r1\"}", .{});
        defer rerun_end.deinit();
        try replay2.observe(rerun_end.value, 0, false);
        const finished2 = (try replay2.finish("", &.{}, .keep)).?;
        defer alloc.free(finished2);
        const parsed2 = try std.json.parseFromSliceLeaky(std.json.Value, arena, finished2, .{});
        const actual2 = parsed2.array.items[0].object.get("providerOptions") orelse return error.TestUnexpectedResult;
        const second_opts_json = try Helper.snapshot(arena, actual2);
        try std.testing.expectEqualStrings(first_opts_json, second_opts_json);
    }
}

test "connection watch caps stream_progress trace output at 64" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "progress-cap.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "sse");

    var watch = ConnectedRequestWatch.init(.{});
    const hook = watch.progress();
    for (0..80) |_| hook.mark_fn(hook.context);
    debug_trace.shutdown();

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 80), watch.progress_marks);
    try std.testing.expectEqual(@as(usize, 64), std.mem.count(u8, trace, "event=stream_progress"));
    try std.testing.expect(std.mem.find(u8, trace, "[sse] event=stream_progress count=64") != null);
    try std.testing.expect(std.mem.find(u8, trace, "event=stream_progress count=65") == null);
}

test "consumeSseStream read_failure logs event and ignored counts without comment text" {
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    };
    const cases = [_]struct {
        name: []const u8,
        wire: []const u8,
        data_events: usize,
        expected_stream: []const u8,
        expected_gateway_suffix: []const u8,
    }{
        .{
            .name = "zero data events",
            .wire = ": SECRET_COMMENT_SENTINEL\n: second\n",
            .data_events = 0,
            .expected_stream = "[stream] termination cause=read_failure finish_reason=(none) events=0 ignored=2",
            .expected_gateway_suffix = "cause=read_failure finish_reason=(none) events=0 ignored=2",
        },
        .{
            .name = "one data event",
            .wire = ": SECRET_COMMENT_SENTINEL\ndata: {\"type\":\"text-delta\",\"id\":\"t1\",\"delta\":\"hi\"}\n\n: second\n",
            .data_events = 1,
            .expected_stream = "[stream] termination cause=read_failure finish_reason=(none) events=1 ignored=2",
            .expected_gateway_suffix = "cause=read_failure finish_reason=(none) events=1 ignored=2",
        },
    };
    const alloc = std.testing.allocator;
    for (cases, 0..) |case, idx| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(root);
        const trace_name = try alloc.print("read-failure-{d}.log", .{idx});
        defer alloc.free(trace_name);
        const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, trace_name });
        defer alloc.free(trace_path);

        debug_trace.resetForTest();
        defer debug_trace.resetForTest();
        try debug_trace.configureForTestWithScopes(alloc, trace_path, "stream,gateway,sse");

        var watch = ConnectedRequestWatch.init(.{});
        try std.testing.expect(watch.arm_response_head() == null);
        try std.testing.expect(watch.commit_response_head() == null);
        var source = std.Io.Reader.failing;
        source.buffer = @constCast(case.wire);
        source.end = case.wire.len;
        var cancel_flag = std.atomic.Value(bool).init(false);
        const resolved_trace: ResolvedModelTrace = .{
            .requested_model = "test/model",
            .ctx = .{ .turn_id = 7, .step_id = 2 },
        };
        try std.testing.expectError(
            error.ReadFailed,
            consumeSseStreamBounded(
                alloc,
                &source,
                undefined,
                Noop.chunk,
                null,
                null,
                null,
                null,
                null,
                null,
                null,
                null,
                null,
                &cancel_flag,
                resolved_trace,
                null,
                null,
                max_sse_aggregate_bytes,
                &watch,
                .{},
                null,
                null,
                .{},
            ),
        );
        debug_trace.shutdown();

        const trace = try readTraceFileForTest(alloc, trace_path);
        defer alloc.free(trace);
        try std.testing.expect(std.mem.find(u8, trace, "SECRET_COMMENT_SENTINEL") == null);
        try std.testing.expect(std.mem.find(u8, trace, case.expected_stream) != null);
        var saw_gateway = false;
        var lines = std.mem.splitScalar(u8, trace, '\n');
        while (lines.next()) |line| {
            if (std.mem.find(u8, line, "[gateway] event=sse_termination") != null and
                std.mem.find(u8, line, case.expected_gateway_suffix) != null)
            {
                saw_gateway = true;
                break;
            }
        }
        try std.testing.expect(saw_gateway);
        const expected_progress = case.data_events + 2;
        try std.testing.expectEqual(expected_progress, watch.progress_marks);
        try std.testing.expectEqual(expected_progress, std.mem.count(u8, trace, "event=stream_progress"));
    }
}

test "streamGatewayCompletionCoreWithOptions survives keepalive comments past stall window" {
    const KeepaliveServer = struct {
        io_backend: std.Io.Threaded = .init_single_threaded,
        server: std.Io.net.Server = undefined,
        send_keepalives: bool,
        thread: ?std.Thread = null,
        stopping: std.atomic.Value(bool) = .init(false),
        accepting: std.Io.Event = .unset,
        stop_event: std.Io.Event = .unset,

        fn start(self: *@This()) !void {
            var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
            self.server = try address.listen(self.io_backend.io(), .{ .reuse_address = true });
            self.thread = try std.Thread.spawn(.{}, run, .{self});
            self.accepting.waitTimeout(io_mod.getIo(), test_open_wait_limit) catch {};
            if (!self.accepting.isSet()) return error.TestFixtureDidNotStart;
        }

        fn stop(self: *@This()) void {
            self.stopping.store(true, .seq_cst);
            self.stop_event.set(io_mod.getIo());
            if (self.thread) |thread| {
                thread.join();
                self.thread = null;
            }
            self.server.deinit(self.io_backend.io());
        }

        fn waitGap(self: *@This(), ms: i64) bool {
            self.stop_event.waitTimeout(io_mod.getIo(), .{ .duration = .{
                .raw = .fromMilliseconds(ms),
                .clock = .awake,
            } }) catch {};
            return !self.stopping.load(.seq_cst);
        }

        fn run(self: *@This()) void {
            const zio = self.io_backend.io();
            self.accepting.set(io_mod.getIo());
            var stream = (testing_listener.acceptUnlessStopping(&self.server, zio, &self.stopping) catch return) orelse return;
            defer stream.close(zio);
            var req_buf: [4096]u8 = undefined;
            var req_reader = stream.reader(zio, &req_buf);
            readKeepAliveRequest(&req_reader.interface) catch return;
            writeLoopbackGatewayBytes(
                zio,
                stream,
                "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n",
            ) catch return;
            for (0..5) |_| {
                if (!self.waitGap(60)) return;
                if (self.send_keepalives) {
                    writeLoopbackGatewayBytes(zio, stream, ": ping\n\n") catch return;
                }
            }
            writeLoopbackGatewayBytes(
                zio,
                stream,
                "data: {\"type\":\"text-delta\",\"id\":\"t1\",\"delta\":\"OK\"}\n\n" ++
                    "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n\n",
            ) catch return;
        }
    };

    const alloc = std.testing.allocator;
    // Run the silent negative control first, then the keepalive-comment stream.
    for ([_]bool{ false, true }) |send_keepalives| {
        errdefer std.debug.print("failed case: send_keepalives={}\n", .{send_keepalives});
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(root);
        const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, if (send_keepalives) "keepalive.log" else "silent.log" });
        defer alloc.free(trace_path);

        debug_trace.resetForTest();
        defer debug_trace.resetForTest();
        try debug_trace.configureForTestWithScopes(alloc, trace_path, "sse");

        var server: KeepaliveServer = .{ .send_keepalives = send_keepalives };
        try server.start();
        defer server.stop();
        const url = try alloc.print("http://127.0.0.1:{d}/chat", .{server.server.socket.address.getPort()});
        defer alloc.free(url);

        var cancel_flag = std.atomic.Value(bool).init(false);
        var callback_ctx: u8 = 0;
        const result = streamGatewayCompletionCoreWithOptions(
            alloc,
            .{
                .api_key = "test-key",
                .model = "test/model",
                .retry_count = 1,
                .chat_url = url,
                .payload = "{}",
            },
            @ptrCast(&callback_ctx),
            discardConnectionSetupTestChunk,
            null,
            &cancel_flag,
            null,
            true,
            .{ .response_head_timing = .{ .stall_timeout_ms = 200 } },
        );
        if (send_keepalives) {
            var ok = try result;
            defer ok.deinit(alloc);
            try std.testing.expectEqualStrings("OK", ok.completion.content.?);
        } else if (result) |unexpected| {
            var owned = unexpected;
            owned.deinit(alloc);
            return error.TestExpectedStreamStalled;
        } else |err| {
            try std.testing.expectEqual(error.StreamStalled, err);
        }

        debug_trace.shutdown();
        const trace = try readTraceFileForTest(alloc, trace_path);
        defer alloc.free(trace);
        if (send_keepalives) {
            // 5 keepalive comment lines + text-delta + finish = 7 progress marks.
            try std.testing.expectEqual(@as(usize, 7), std.mem.count(u8, trace, "event=stream_progress"));
        } else {
            try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, trace, "event=stream_progress"));
        }
    }
}
