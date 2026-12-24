//! Sends requests to a custom model connection
//! (`src/core/config/configured_provider.zig`) for every protocol it can
//! speak: the credential and header rules, the connection's own bounds on how
//! long a request may wait, the masking of secrets in a server's error text,
//! and the request for the server's model list. Each protocol's adapter
//! builds the body and reads the reply.
const std = @import("std");
const token_file = @import("../core/gateway_endpoint/gateway_endpoint.zig");
const collections = @import("../core/shared/collections.zig");
const build_options = @import("build_options");
const client_mod = @import("client.zig");
const chat_codec = @import("chat_completions_protocol.zig");
const definitions = @import("../core/config/configured_provider.zig");
const streams = @import("../core/agent/stream_provider.zig");
const io = @import("../core/shared/io.zig");
const secret = @import("../core/auth/secret.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const request_deadlines = @import("request_deadlines.zig");
const sse = @import("sse.zig");
const catalog_fetch_failure = @import("catalog_fetch_failure.zig");
const raw_answer_testing = @import("raw_answer_testing.zig");
const testing_listener = @import("../core/shared/testing_listener.zig");
const command_auth = if (build_options.libfx) struct {} else @import("../core/auth/command_auth.zig");
const ExtraHeader = if (build_options.libfx) struct { name: []const u8, value: []u8 } else @import("../core/auth/command_helper.zig").Header;
const Allocator = std.mem.Allocator;

/// fx's own bounds, for a connection whose settings name none.
const default_connect_ms: u32 = 30_000;
const default_first_response_ms: u32 = 120_000;
/// How long an error body or a model list may take to arrive.
const short_reply_ms: u32 = 30_000;
const max_error_bytes = 64 * 1024;
const max_secret_bytes = 16 * 1024;
/// The largest model list fx reads. A router lists thousands of models.
const max_models_bytes = 4 * 1024 * 1024;

/// Reads a successful streamed reply. `progress` is told about each event.
/// `secrets` are the token and header values the request sent, borrowed for
/// the call, which a failure detail masks before it is cut.
pub const ConsumeFn = *const fn (alloc: Allocator, reader: *std.Io.Reader, request: streams.ModelRequest, progress: ?sse.Progress, secrets: []const []const u8) anyerror!streams.Result;

/// The connection's extra headers with their values read from the
/// environment (and any helper headers), plus the header its protocol needs.
/// Free with `deinit`, which wipes the values.
pub const Headers = struct {
    list: []std.http.Header = &.{},
    /// How many entries of `list` own a value. Settings headers come first
    /// (`0..settings_owned`), followed by helper headers (`settings_owned..owned`).
    owned: usize = 0,
    settings_owned: usize = 0,
    /// The allocation `list` is a prefix of.
    storage: []std.http.Header = &.{},

    /// Fails with `MissingConfiguredProviderHeader` when a header's variable
    /// is unset or empty, and with `InvalidConfiguredProviderHeader` when its
    /// value could not travel in a header.
    pub fn resolve(alloc: Allocator, definition: *const definitions.Definition, extra: []const ExtraHeader) !Headers {
        const list = try alloc.alloc(std.http.Header, definition.headers.len + extra.len + 1);
        var headers: Headers = .{ .list = list[0..0], .storage = list };
        errdefer headers.deinit(alloc);
        var version_given = false;
        for (definition.headers) |header| {
            // `config_runtime.configuredProviderMessage` names the header and
            // its variable for these errors, by the same rule.
            const value = io.getenv(header.env);
            switch (definitions.header_value(value)) {
                .usable => {},
                .unset, .empty => return error.MissingConfiguredProviderHeader,
                .too_long, .unsendable => return error.InvalidConfiguredProviderHeader,
            }
            list[headers.owned] = .{ .name = header.name, .value = try alloc.dupe(u8, value.?) };
            headers.owned += 1;
            headers.settings_owned += 1;
            headers.list = list[0..headers.owned];
            version_given = version_given or std.ascii.eqlIgnoreCase(header.name, "anthropic-version");
        }
        for (extra) |header| {
            if (headerNamed(list[0..headers.settings_owned], header.name)) {
                debug_trace.logf("gateway", "event=configured_helper_header_skipped connection={s} header={s} reason=settings_precedence", .{ definition.id, header.name });
                continue;
            }
            const owned_name = try alloc.dupe(u8, header.name);
            errdefer alloc.free(owned_name);
            const owned_value = try alloc.dupe(u8, header.value);
            list[headers.owned] = .{ .name = owned_name, .value = owned_value };
            headers.owned += 1;
            headers.list = list[0..headers.owned];
            version_given = version_given or std.ascii.eqlIgnoreCase(header.name, "anthropic-version");
        }
        var count = headers.owned;
        if (definition.protocol == .@"anthropic-messages" and !version_given) {
            list[count] = .{ .name = "anthropic-version", .value = "2023-06-01" };
            count += 1;
        }
        headers.list = list[0..count];
        return headers;
    }

    pub fn deinit(self: *Headers, alloc: Allocator) void {
        for (self.list[0..self.owned], 0..) |header, index| {
            if (index >= self.settings_owned) alloc.free(@constCast(header.name));
            secret.zeroAndFree(alloc, @constCast(header.value));
        }
        alloc.free(self.storage);
        self.* = .{};
    }

    /// `detail` with the bearer token and every header value replaced by
    /// asterisks, in the forms a server may quote them, all in one pass, so
    /// a value inside another is masked with it. Takes `detail`, which goes
    /// back wiped, and returns owned text.
    fn mask(self: *const Headers, alloc: Allocator, detail: []u8, token: ?[]const u8) Allocator.Error![]u8 {
        defer secret.zeroAndFree(alloc, detail);
        const secret_list = try alloc.alloc([]const u8, self.owned + 1);
        defer alloc.free(secret_list);
        return chat_codec.redact_error_detail(alloc, detail, self.secretsInto(secret_list, token));
    }

    /// The values `mask` replaces, borrowed: the bearer token and every
    /// header value. `out` holds at least `owned + 1` entries.
    fn secretsInto(self: *const Headers, out: [][]const u8, token: ?[]const u8) []const []const u8 {
        var count: usize = 0;
        if (token) |value| {
            out[count] = value;
            count += 1;
        }
        for (self.list[0..self.owned]) |header| {
            out[count] = header.value;
            count += 1;
        }
        return out[0..count];
    }
};

fn headerNamed(headers: []const std.http.Header, name: []const u8) bool {
    for (headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return true;
    }
    return false;
}

test "a custom connection's error mask wipes the detail it replaces, echoed credential included" {
    const testing_allocator = @import("../core/shared/testing_allocator.zig");
    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    const alloc = scan.allocator();
    var list = [_]std.http.Header{.{ .name = "x-tenant", .value = "tenant-value" }};
    const headers: Headers = .{ .list = &list, .owned = 1, .settings_owned = 1 };
    const echoed = try alloc.dupe(u8, "{\"error\":{\"message\":\"bad SECRET_MARK\"}}");
    alloc.free(try headers.mask(alloc, echoed, "SECRET_MARK"));
    const escaped = try alloc.dupe(u8, "{\"error\":{\"message\":\"bad \\u0053ECRET_MARK\"}}");
    alloc.free(try headers.mask(alloc, escaped, "SECRET_MARK"));
    const filler: [3000]u8 = @splat('x');
    const long_text = try std.testing.allocator.print("{{\"error\":{{\"message\":\"bad SECRET_MARK {s}\"}}}}", .{filler[0..]});
    defer std.testing.allocator.free(long_text);
    alloc.free(try headers.mask(alloc, try alloc.dupe(u8, long_text), "SECRET_MARK"));
    try scan.expectWiped();
}

test "a custom connection's error masks a secret whole when another sits inside it or overlaps it, whichever comes first" {
    const alloc = std.testing.allocator;
    const quoted = "tenantA-inner-key-suffix";
    const stars: [quoted.len]u8 = @splat('*');
    const cases = [_]struct { token: []const u8, header: []const u8 }{
        .{ .token = "inner-key", .header = quoted },
        .{ .token = quoted, .header = "inner-key" },
        .{ .token = "tenantA-inner", .header = "inner-key-suffix" },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: token {s}, header {s}\n", .{ case.token, case.header });
        var list = [_]std.http.Header{.{ .name = "x-tenant", .value = case.header }};
        const headers: Headers = .{ .list = &list, .owned = 1, .settings_owned = 1 };
        const detail = try alloc.dupe(u8, "{\"error\":{\"message\":\"refused " ++ quoted ++ "\"}}");
        const masked = try headers.mask(alloc, detail, case.token);
        defer alloc.free(masked);
        try std.testing.expectEqualStrings("{\"error\":{\"message\":\"refused " ++ &stars ++ "\"}}", masked);
    }
}

fn expired(deadline: std.Io.Clock.Timestamp) bool {
    return !std.Io.Clock.Timestamp.compare(std.Io.Clock.Timestamp.now(io.getIo(), deadline.clock), .lt, deadline);
}

fn phaseDeadline(milliseconds: i64, caller: ?std.Io.Clock.Timestamp) std.Io.Clock.Timestamp {
    const clock: std.Io.Clock = if (caller) |deadline| deadline.clock else .awake;
    const phase = std.Io.Clock.Timestamp.fromNow(io.getIo(), .{ .clock = clock, .raw = .fromMilliseconds(milliseconds) });
    if (caller) |deadline| if (std.Io.Clock.Timestamp.compare(deadline, .lt, phase)) return deadline;
    return phase;
}

fn commandConnection(definition: *const definitions.Definition) command_auth.Connection {
    return .{
        .identity = definition.binding_identity(),
        .argv = definition.auth.command,
        .cwd = io.homeDir(),
    };
}

/// The bearer token `request` carries, checked against the connection's auth.
/// An adapter calls this before it builds a body, so a request with the wrong
/// credential fails on that and not on what the body would have held.
pub fn tokenOf(definition: *const definitions.Definition, request: streams.ModelRequest) !?[]const u8 {
    if (request.credential.credentialSource() != .configured) return error.ConfiguredProviderCredentialRequired;
    const token = request.credential.secret();
    if (token) |value| {
        if (value.len > max_secret_bytes) return error.InvalidConfiguredProviderCredential;
        for (value) |byte| if (byte <= 0x20 or byte >= 0x7f) return error.InvalidConfiguredProviderCredential;
    }
    switch (definition.auth) {
        .none => if (token != null) return error.UnexpectedConfiguredProviderCredential,
        .bearer, .bearer_file => if (token == null) return error.MissingConfiguredProviderCredential,
        .command => if (token != null) return error.UnexpectedConfiguredProviderCredential,
    }
    return token;
}

fn firstResponseMs(definition: *const definitions.Definition) u32 {
    return definition.timeouts.first_response_ms orelse default_first_response_ms;
}

/// Sends `payload` to the connection's request URL and reads the reply with
/// `consume`. A wait that runs out ends this attempt
/// (`tests/tla/configured_provider/ConfiguredDeadlines.tla`); request recovery
/// decides whether to send again.
pub fn send(alloc: Allocator, definition: *const definitions.Definition, request: streams.ModelRequest, payload: []const u8, consume: ConsumeFn) !streams.Result {
    if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;
    if (definition.auth == .command) {
        if (comptime build_options.libfx) return error.ConfiguredCommandAuthUnavailable;
        _ = try tokenOf(definition, request);
        var lease = command_auth.token(alloc, commandConnection(definition), request.cancel_flag, request.deadline) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Cancelled => error.Cancelled,
            error.Timeout => error.Timeout,
            error.HelperFailed => error.ConfiguredCommandAuthFailed,
            error.TooManyConnections => error.ConfiguredCommandAuthLimit,
        };
        defer lease.deinit(alloc);
        var headers = try Headers.resolve(alloc, definition, lease.headers);
        defer headers.deinit(alloc);
        var result = try postAndClassify(alloc, definition, request, lease.token, &headers, payload, consume);
        if (result == .failed and result.failed.http_status == .unauthorized) {
            command_auth.refused(definition.binding_identity(), lease.gen);
            result.failed.renews_credential_on_replay = true;
        }
        return result;
    }
    const token = try tokenOf(definition, request);
    // Before anything is sent: a header that cannot be filled in fails here.
    var headers = try Headers.resolve(alloc, definition, &.{});
    defer headers.deinit(alloc);
    if (definition.auth == .bearer_file) {
        const name = definition.auth.bearer_file;
        const first = try token_file.loadKeyFile(alloc, name);
        defer secret.zeroAndFree(alloc, first);
        var result = try postAndClassify(alloc, definition, request, first, &headers, payload, consume);
        if (result == .failed and result.failed.http_status == .unauthorized) {
            errdefer result.deinit(alloc);
            result.failed.renews_credential_on_replay = try token_file.changed(alloc, name, first);
        }
        return result;
    }
    return postAndClassify(alloc, definition, request, token, &headers, payload, consume);
}

fn postAndClassify(
    alloc: Allocator,
    definition: *const definitions.Definition,
    request: streams.ModelRequest,
    token: ?[]const u8,
    headers: *const Headers,
    payload: []const u8,
    consume: ConsumeFn,
) !streams.Result {
    // The wait the request is in, so a bound that runs out can name itself.
    var wait: request_deadlines.Wait = .connecting;
    return post(alloc, definition, request, token, headers, payload, consume, &wait) catch |err| {
        if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;
        if (request.deadline) |deadline| if (expired(deadline)) return error.Timeout;
        request.attempt_evidence.network_failure = client_mod.networkFailureEvidence(err, request.delivery.load());
        if (err == error.Timeout or err == error.StreamStalled) {
            debug_trace.logf("gateway", "event=configured_wait_ran_out connection={s} setting={s} err={s}", .{ definition.id, wait.setting(), @errorName(err) });
        }
        if (err == error.Timeout and wait == .awaiting_head) {
            request.attempt_evidence.expired_wait = .{ .wait = wait, .connection = definition.id, .bound_ms = firstResponseMs(definition) };
        }
        return err;
    };
}

fn post(
    alloc: Allocator,
    definition: *const definitions.Definition,
    request: streams.ModelRequest,
    token: ?[]const u8,
    headers: *const Headers,
    payload: []const u8,
    consume: ConsumeFn,
    wait: *request_deadlines.Wait,
) !streams.Result {
    const url = try definition.request_url(alloc);
    defer alloc.free(url);
    const authorization = if (token) |value| try secret.allocPrint(alloc, "Bearer {s}", .{value}) else null;
    defer if (authorization) |value| secret.zeroAndFree(alloc, value);
    var uri = try std.Uri.parse(url);
    uri.scheme = if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) "https" else if (std.ascii.eqlIgnoreCase(uri.scheme, "http")) "http" else return error.UnsupportedUriScheme;
    const extra = try std.mem.concat(alloc, std.http.Header, &.{ &.{.{ .name = "accept", .value = "text/event-stream" }}, headers.list });
    defer alloc.free(extra);
    try request.admission.admit();
    const timeouts = definition.timeouts;
    var opened = try client_mod.openBoundedPost(request.cancel_flag, phaseDeadline(timeouts.connect_ms orelse default_connect_ms, request.deadline), .{
        .uri = uri,
        .authorization = authorization,
        .extra_headers = extra,
    });
    defer opened.deinit();
    wait.* = .awaiting_head;
    const http = &opened.request;
    const stall_timeout_ms: i64 = if (timeouts.stall_ms) |stall_ms| stall_ms else client_mod.ConnectionWatch.bodyStallTimeoutMs(request.deadline);
    var watch: client_mod.ConnectionWatch = .init(.{
        .timeout_ms = firstResponseMs(definition),
        // The connection's own bound holds for every request on it. Without
        // one, a request with a deadline of its own needs no stall window.
        .stall_timeout_ms = stall_timeout_ms,
        .no_data_timeout_ms = client_mod.ConnectionWatch.bodyNoDataTimeoutMs(request.deadline, stall_timeout_ms, request.cap_ping_only),
    });
    defer watch.stop();
    if (http.connection) |connection| try watch.start(request.cancel_flag, request.deadline, connection.stream_writer.stream);
    // The wait for the first response also bounds sending the request.
    if (watch.armHead()) |err| return err;
    http.transfer_encoding = .{ .content_length = payload.len };
    var buffer: [8192]u8 = undefined;
    if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;
    if (!request.delivery.beginDelivery()) return error.Cancelled;
    client_mod.sendRequestBody(http, payload, &buffer) catch |err|
        return client_mod.resolveTransportFailure(&watch, http, null, err, "request_send_error", request.trace_ctx);
    var response = http.receiveHead(&.{}) catch |err|
        return client_mod.resolveTransportFailure(&watch, http, null, err, "receive_head_error", request.trace_ctx);
    request.delivery.confirmDelivery();
    if (watch.commitHead()) |err| return err;
    wait.* = .streaming;
    if (response.head.status != .ok) {
        // An error body is read under its own bound.
        watch.stop();
        watch = .init(.{ .patient = true, .stall_timeout_ms = std.math.maxInt(i64) });
        if (http.connection) |connection| try watch.start(request.cancel_flag, phaseDeadline(short_reply_ms, request.deadline), connection.stream_writer.stream);
    }
    var retry_after: ?u64 = null;
    var response_headers = response.head.iterateHeaders();
    while (response_headers.next()) |header| if (std.ascii.eqlIgnoreCase(header.name, "retry-after")) {
        retry_after = std.fmt.parseUnsigned(u64, std.mem.trim(u8, header.value, " \t"), 10) catch null;
        break;
    };
    // The frames and an error body can quote the key.
    var transfer: [64 * 1024]u8 = undefined;
    defer std.crypto.secureZero(u8, &transfer);
    const reader = response.reader(&transfer);
    if (response.head.status != .ok) {
        var detail = secret.allocRemaining(alloc, reader, .limited(max_error_bytes)) catch |err| switch (err) {
            error.StreamTooLong => try alloc.dupe(u8, "Provider error response exceeded the local limit"),
            else => return err,
        };
        detail = try headers.mask(alloc, detail, token);
        return .{ .failed = .{ .kind = client_mod.httpFailureKind(alloc, .fromHttpStatus(response.head.status), detail), .http_status = response.head.status, .detail = detail, .retry_after_seconds = retry_after, .ownership = .owned } };
    }
    // A reply's own failure detail masks these before it is cut.
    const secret_list = try alloc.alloc([]const u8, headers.owned + 1);
    defer alloc.free(secret_list);
    const secrets = headers.secretsInto(secret_list, token);
    var result = consume(alloc, reader, request, watch.progress(), secrets) catch |err|
        return client_mod.resolveTransportFailure(&watch, http, &response, err, "sse_consume_error", request.trace_ctx);
    if (watch.finish()) |err| {
        result.deinit(alloc);
        return err;
    }
    // A reply that reports its own failure may quote a secret, as an error
    // body may: a failed reply in its detail, and a completed one, which an
    // error event ended, in its provider failure detail.
    if (result == .failed and result.failed.ownership == .owned) {
        if (result.failed.detail) |detail| {
            result.failed.detail = null;
            result.failed.detail = headers.mask(alloc, @constCast(detail), token) catch |err| {
                result.deinit(alloc);
                return err;
            };
        }
    }
    if (result == .completed and result.completed.ownership == .owned) {
        if (result.completed.completion.provider_failure_detail) |detail| {
            result.completed.completion.provider_failure_detail = null;
            result.completed.completion.provider_failure_detail = headers.mask(alloc, @constCast(detail), token) catch |err| {
                result.deinit(alloc);
                return err;
            };
        }
    }
    return result;
}

pub const ModelsFailure = enum {
    cancelled,
    /// The connection's bearer variable, or a header's, is unset.
    credential,
    transport,
    timeout,
    http_status,
    malformed,

    pub fn text(self: ModelsFailure) []const u8 {
        return switch (self) {
            .cancelled => "the request was cancelled",
            .credential => "its key or a header is not set in the environment",
            .transport => "the server could not be reached",
            .timeout => "the server did not answer in time",
            .http_status => "the server refused the request",
            .malformed => "the reply was not a model list",
        };
    }
};

const ModelsResult = union(enum) {
    /// Owned ids, in the server's order, without duplicates. Free with `freeIds`.
    ids: std.ArrayList([]u8),
    failure: ModelsFailure,
};

pub fn freeIds(alloc: Allocator, ids: *std.ArrayList([]u8)) void {
    for (ids.items) |id| alloc.free(id);
    ids.deinit(alloc);
}

const ModelsResponse = struct {
    status: std.http.Status,
    /// A refusal's body can quote the key the request sent, so it is freed wiped.
    body: []u8,

    pub fn deinit(self: *ModelsResponse, alloc: Allocator) void {
        secret.zeroAndFree(alloc, self.body);
        self.* = undefined;
    }
};

const ModelsOperation = struct {
    alloc: Allocator,
    url: []const u8,
    authorization: ?[]const u8,
    headers: []const std.http.Header,

    pub fn run(self: *@This()) !ModelsResponse {
        var request_headers: std.http.Client.Request.Headers = .{
            .user_agent = .{ .override = client_mod.user_agent },
            .accept_encoding = .omit,
        };
        if (self.authorization) |value| request_headers.authorization = .{ .override = value };
        const body_buffer = try self.alloc.alloc(u8, max_models_bytes + 1);
        defer self.alloc.free(body_buffer);
        var response_writer = std.Io.Writer.fixed(body_buffer);
        // A refusal's body can quote the key; wipe what was written before the free.
        defer std.crypto.secureZero(u8, response_writer.buffered());
        const extra = try std.mem.concat(self.alloc, std.http.Header, &.{ &.{.{ .name = "accept", .value = "application/json" }}, self.headers });
        defer self.alloc.free(extra);
        const result = client_mod.fetchWholeBodyOnOpenJob(.{
            .location = .{ .url = self.url },
            .method = .GET,
            .headers = request_headers,
            .extra_headers = extra,
            .response_writer = &response_writer,
            .redirect_behavior = .unhandled,
        }) catch |err| switch (err) {
            error.WriteFailed => return error.ModelListTooLarge,
            else => return err,
        };
        const body = response_writer.buffered();
        if (body.len > max_models_bytes) return error.ModelListTooLarge;
        return .{ .status = result.status, .body = try self.alloc.dupe(u8, body) };
    }
};

/// A cut-off or broken answer is `malformed`; any other failure to get one is `transport`.
fn modelsFailureFor(err: anyerror) ModelsFailure {
    return if (catalog_fetch_failure.classify(err).category == .malformed_response) .malformed else .transport;
}

/// Asks the connection's server for its model list (`GET {base_url}/models`)
/// with the connection's own key and headers, read from the environment here
/// because a model list request carries no credential of its own. One
/// request, bounded by the connection's wait for a first response; a reply
/// that arrives at the bound loses (`tests/tla/configured_provider/ConfiguredCatalog.tla`
/// RequestSettles, TokenStaysWithItsConnection).
pub fn fetchModelIds(alloc: Allocator, definition: *const definitions.Definition, cancel_flag: ?*std.atomic.Value(bool)) Allocator.Error!ModelsResult {
    var never_cancelled = std.atomic.Value(bool).init(false);
    const cancel = cancel_flag orelse &never_cancelled;
    if (cancel.load(.seq_cst)) return .{ .failure = .cancelled };
    const bound_ms = definition.timeouts.first_response_ms orelse short_reply_ms;
    const deadline = std.Io.Clock.Timestamp.fromNow(io.getIo(), .{ .clock = .awake, .raw = .fromMilliseconds(bound_ms) });
    if (definition.auth == .command) {
        if (comptime build_options.libfx) return .{ .failure = .credential };
        var lease = command_auth.token(alloc, commandConnection(definition), cancel, deadline) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Cancelled => .{ .failure = .cancelled },
            error.Timeout => .{ .failure = .timeout },
            error.HelperFailed, error.TooManyConnections => .{ .failure = .credential },
        };
        defer lease.deinit(alloc);
        var headers = Headers.resolve(alloc, definition, lease.headers) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .failure = .credential },
        };
        defer headers.deinit(alloc);
        const authorization = try secret.allocPrint(alloc, "Bearer {s}", .{lease.token});
        defer secret.zeroAndFree(alloc, authorization);
        var status: ?std.http.Status = null;
        const result = try fetchModelsWithAuth(alloc, definition, cancel, deadline, bound_ms, authorization, headers.list, &status);
        if (result == .failure and result.failure == .http_status and status == .unauthorized) {
            command_auth.refused(definition.binding_identity(), lease.gen);
        }
        return result;
    }
    var headers = Headers.resolve(alloc, definition, &.{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failure = .credential },
    };
    defer headers.deinit(alloc);
    var authorization: ?[]u8 = null;
    defer if (authorization) |value| secret.zeroAndFree(alloc, value);
    switch (definition.auth) {
        .none => {},
        .bearer_file => |name| {
            const key = token_file.loadKeyFile(alloc, name) catch return .{ .failure = .credential };
            defer secret.zeroAndFree(alloc, key);
            const first = try secret.allocPrint(alloc, "Bearer {s}", .{key});
            defer secret.zeroAndFree(alloc, first);
            var status: ?std.http.Status = null;
            const result = try fetchModelsWithAuth(alloc, definition, cancel, deadline, bound_ms, first, headers.list, &status);
            if (status != .unauthorized or cancel.load(.seq_cst)) return result;
            const next = (token_file.replacement(alloc, name, key) catch return .{ .failure = .credential }) orelse return result;
            defer secret.zeroAndFree(alloc, next);
            authorization = try secret.allocPrint(alloc, "Bearer {s}", .{next});
        },
        .bearer => |env| {
            const token = io.getenv(env) orelse return .{ .failure = .credential };
            if (token.len == 0 or token.len > max_secret_bytes) return .{ .failure = .credential };
            for (token) |byte| if (byte <= 0x20 or byte >= 0x7f) return .{ .failure = .credential };
            authorization = try secret.allocPrint(alloc, "Bearer {s}", .{token});
        },
        .command => return .{ .failure = .credential },
    }
    return fetchModelsWithAuth(alloc, definition, cancel, deadline, bound_ms, authorization, headers.list, null);
}

fn fetchModelsWithAuth(
    alloc: Allocator,
    definition: *const definitions.Definition,
    cancel: *std.atomic.Value(bool),
    deadline: std.Io.Clock.Timestamp,
    bound_ms: u32,
    authorization: ?[]const u8,
    headers: []const std.http.Header,
    status_out: ?*?std.http.Status,
) Allocator.Error!ModelsResult {
    const url = try definition.models_url(alloc);
    defer alloc.free(url);
    var operation = ModelsOperation{ .alloc = alloc, .url = url, .authorization = authorization, .headers = headers };
    var response = client_mod.runBoundedHttpOperation(ModelsResponse, alloc, cancel, deadline, &operation) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Cancelled => return .{ .failure = .cancelled },
        error.Timeout => {
            debug_trace.logf("gateway", "event=configured_models_timeout connection={s} setting=timeouts.first_response_ms bound_ms={d}", .{ definition.id, bound_ms });
            return .{ .failure = .timeout };
        },
        error.ModelListTooLarge => return .{ .failure = .malformed },
        else => |other| return .{ .failure = modelsFailureFor(other) },
    };
    defer response.deinit(alloc);
    if (response.status != .ok) {
        if (status_out) |out| out.* = response.status;
        return .{ .failure = .http_status };
    }
    return parseModelIds(alloc, response.body);
}

/// The ids in a model list body: `{"data":[{"id":...}]}`, as OpenAI-style
/// servers send it, or a bare array of the same entries. An entry with no
/// usable id is skipped; a body of another shape is malformed.
fn parseModelIds(alloc: Allocator, body: []const u8) Allocator.Error!ModelsResult {
    // The list can quote the key the request sent, and the parse copies its
    // strings, so its blocks go back wiped.
    var wiping: secret.Wiping = .init(alloc);
    var parsed = std.json.parseFromSlice(std.json.Value, wiping.allocator(), body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failure = .malformed },
    };
    defer parsed.deinit();
    const list = switch (parsed.value) {
        .array => |array| array,
        .object => |object| switch (object.get("data") orelse return .{ .failure = .malformed }) {
            .array => |array| array,
            else => return .{ .failure = .malformed },
        },
        else => return .{ .failure = .malformed },
    };
    var ids: std.ArrayList([]u8) = .empty;
    errdefer freeIds(alloc, &ids);
    var seen: collections.StringArrayMap(void) = .empty;
    defer seen.deinit(alloc);
    for (list.items) |entry| {
        if (entry != .object) continue;
        const id = switch (entry.object.get("id") orelse continue) {
            .string => |string| string,
            else => continue,
        };
        definitions.validate_model_id(id) catch continue;
        const slot = try seen.getOrPut(alloc, id);
        if (slot.found_existing) continue;
        const owned = try alloc.dupe(u8, id);
        errdefer alloc.free(owned);
        try ids.append(alloc, owned);
        // The map must not point into `parsed`, which a longer-lived caller frees.
        slot.key_ptr.* = owned;
    }
    return .{ .ids = ids };
}

test "model list ids keep the server's order, drop repeats, and skip entries with no usable id" {
    const alloc = std.testing.allocator;
    // The reply a real local server sent, as recorded in
    // tests/e2e/fixtures/custom-endpoint-captures/models.json.
    const captured = "{\"object\":\"list\",\"data\":[{\"id\":\"qwen2.5:0.5b\",\"object\":\"model\",\"created\":1790619955,\"owned_by\":\"library\"},{\"id\":\"qwen2.5:1.5b\",\"object\":\"model\",\"created\":1789143667,\"owned_by\":\"library\"}]}";
    var result = try parseModelIds(alloc, captured);
    defer freeIds(alloc, &result.ids);
    try std.testing.expectEqual(@as(usize, 2), result.ids.items.len);
    try std.testing.expectEqualStrings("qwen2.5:0.5b", result.ids.items[0]);
    try std.testing.expectEqualStrings("qwen2.5:1.5b", result.ids.items[1]);

    var mixed = try parseModelIds(alloc,
        \\[{"id":"b"},{"id":""},{"id":7},{"name":"no id"},7,null,{"id":"a"},{"id":"b"},{"id":" padded "},{"id":"bad\nid"}]
    );
    defer freeIds(alloc, &mixed.ids);
    try std.testing.expectEqual(@as(usize, 2), mixed.ids.items.len);
    try std.testing.expectEqualStrings("b", mixed.ids.items[0]);
    try std.testing.expectEqualStrings("a", mixed.ids.items[1]);

    var empty = try parseModelIds(alloc, "{\"object\":\"list\",\"data\":[]}");
    defer freeIds(alloc, &empty.ids);
    try std.testing.expectEqual(@as(usize, 0), empty.ids.items.len);

    for ([_][]const u8{ "", "{", "{\"object\":\"list\",\"data\":", "null", "\"models\"", "7", "{}", "{\"data\":{}}", "{\"data\":\"a\"}", "{\"models\":[{\"id\":\"a\"}]}" }) |body| {
        errdefer std.debug.print("failed case: \"{s}\"\n", .{body});
        try std.testing.expectEqual(ModelsFailure.malformed, (try parseModelIds(alloc, body)).failure);
    }
}

fn testParseAllocations(alloc: Allocator) !void {
    var result = try parseModelIds(alloc, "{\"data\":[{\"id\":\"one\"},{\"id\":\"two\"},{\"id\":\"one\"},{\"id\":\"three\"}]}");
    switch (result) {
        .ids => |*ids| {
            defer freeIds(alloc, ids);
            try std.testing.expectEqual(@as(usize, 3), ids.items.len);
        },
        .failure => return error.TestUnexpectedResult,
    }
}

test "a model list that quotes a secret gives back wiped every block of its parse" {
    const testing_allocator = @import("../core/shared/testing_allocator.zig");
    // Escaped, the secret is only in the copies the parse decodes.
    const body =
        \\{"note":"refused SECRET\u005fMARK","data":[{"id":"one"},{"id":"two"}]}
    ;
    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    var result = try parseModelIds(scan.allocator(), body);
    try std.testing.expectEqual(@as(usize, 2), result.ids.items.len);
    freeIds(scan.allocator(), &result.ids);
    try scan.expectWiped();
}

test "model list parsing releases its ids on any allocation failure" {
    try std.testing.checkAllAllocationFailures(@import("../core/shared/testing_allocator.zig").no_resize, testParseAllocations, .{});
}

/// Asks a custom connection for its model list through a loopback server that
/// sends `answer`, or a closed port when `answer` is null. The result must be
/// the failure `expected`.
fn expectModelListFailure(answer: ?[]const u8, expected: ModelsFailure) !void {
    const alloc = std.testing.allocator;
    var server: ?raw_answer_testing.AnswerServer = null;
    if (answer) |bytes| server = try raw_answer_testing.AnswerServer.start(alloc, bytes);
    const base_url = if (server) |running|
        try running.url(alloc, "/v1")
    else
        try alloc.dupe(u8, "http://127.0.0.1:1/v1");
    defer alloc.free(base_url);
    const json = try alloc.print(
        "{{\"local\":{{\"protocol\":\"openai-chat-completions\",\"base_url\":\"{s}\",\"auth\":{{\"type\":\"none\"}},\"fetch_models\":true}}}}",
        .{base_url},
    );
    defer alloc.free(json);
    var registry = try definitions.Registry.parse_json(alloc, json);
    defer registry.deinit(alloc);
    var result = try fetchModelIds(alloc, registry.get("local").?, null);
    if (server) |running| try running.finish();
    switch (result) {
        .failure => |failure| try std.testing.expectEqual(expected, failure),
        .ids => |*ids| {
            freeIds(alloc, ids);
            return error.TestExpectedModelListFailure;
        },
    }
}

test "configured transport unwraps HttpChunkTruncated with socket_err and keeps network_failure null on cancel" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "configured-chunk.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "gateway");

    const truncated = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n20\r\ndata: {\"a\":";
    var server = try raw_answer_testing.AnswerServer.start(alloc, truncated);
    defer server.abandon();
    const base_url = try server.url(alloc, "/v1");
    defer alloc.free(base_url);
    const json = try alloc.print(
        "{{\"local\":{{\"protocol\":\"openai-chat-completions\",\"base_url\":\"{s}\",\"auth\":{{\"type\":\"none\"}}}}}}",
        .{base_url},
    );
    defer alloc.free(json);
    var registry = try definitions.Registry.parse_json(alloc, json);
    defer registry.deinit(alloc);

    var cancel = std.atomic.Value(bool).init(false);
    try std.testing.expectError(error.HttpChunkTruncated, sendTestRequestWith(alloc, registry.get("local").?, &cancel, "", testConsume));
    debug_trace.shutdown();

    var trace_file = try std.Io.Dir.openFileAbsolute(io.getIo(), trace_path, .{});
    defer trace_file.close(io.getIo());
    const trace = try io.readFileToEnd(alloc, &trace_file, 64 * 1024);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "event=sse_consume_error") != null);
    try std.testing.expect(std.mem.find(u8, trace, "err=ReadFailed socket_err=HttpChunkTruncated") != null);

    // Cancel set while `consume` fails leaves `attempt_evidence.network_failure` null.
    var server2 = try raw_answer_testing.AnswerServer.start(alloc, truncated);
    defer server2.abandon();
    const base_url2 = try server2.url(alloc, "/v1");
    defer alloc.free(base_url2);
    const json2 = try alloc.print(
        "{{\"local\":{{\"protocol\":\"openai-chat-completions\",\"base_url\":\"{s}\",\"auth\":{{\"type\":\"none\"}}}}}}",
        .{base_url2},
    );
    defer alloc.free(json2);
    var registry2 = try definitions.Registry.parse_json(alloc, json2);
    defer registry2.deinit(alloc);
    var delivery = streams.DeliveryCertainty.init();
    var evidence = streams.AttemptEvidence{};
    var admission = TestAdmission{};
    var ctx: u8 = 0;
    var cancel2 = std.atomic.Value(bool).init(false);
    const CancelConsume = struct {
        fn consume(a: Allocator, r: *std.Io.Reader, req: streams.ModelRequest, p: ?sse.Progress, s: []const []const u8) anyerror!streams.Result {
            return testConsume(a, r, req, p, s) catch |err| {
                req.cancel_flag.store(true, .seq_cst);
                return err;
            };
        }
    };
    const res = send(alloc, registry2.get("local").?, .{
        .credential = .{ .direct = .{ .secret_bytes = "", .source = .configured } },
        .model = "m",
        .retry_count = 1,
        .messages = &.{},
        .tool_choice = .none,
        .provider_options = .{},
        .trace_ctx = .{},
        .content_capture_limit = 1024,
        .delivery = &delivery,
        .attempt_evidence = &evidence,
        .admission = .{ .context = &admission, .admit_fn = TestAdmission.admit },
        .events = .{ .context = &ctx, .emit_fn = ignoreTestEvent },
        .cancel_flag = &cancel2,
    }, "{}", CancelConsume.consume);
    try std.testing.expectError(error.Cancelled, res);
    try std.testing.expect(evidence.network_failure == null);
}

test "configured model list cut inside its Content-Length is malformed, not an empty list" {
    const answer: []const u8 = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 4096\r\nConnection: close\r\n\r\n{\"data\":[]}";
    try expectModelListFailure(answer, .malformed);
}

test "configured model list gzip that is not gzip is malformed" {
    const answer: []const u8 = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Encoding: gzip\r\nContent-Length: 11\r\nConnection: close\r\n\r\n{\"data\":[]}";
    try expectModelListFailure(answer, .malformed);
}

test "configured model list refused before it connects is a transport failure" {
    try expectModelListFailure(null, .transport);
}

const CaptureServer = struct {
    alloc: Allocator,
    state: *State,
    thread: std.Thread,

    const max_requests = 4;

    const State = struct {
        alloc: Allocator,
        server: std.Io.net.Server,
        answers: []const []const u8,
        heads: [max_requests]?[]u8 = @splat(null),
        count: usize = 0,
        joined: bool = false,
        stopping: std.atomic.Value(bool) = .init(false),
        failure: ?anyerror = null,

        fn run(self: *State) void {
            self.serve() catch |err| {
                self.failure = err;
            };
        }

        fn serve(self: *State) !void {
            const zio = io.getIo();
            for (self.answers, 0..) |answer, index| {
                const stream = (try testing_listener.acceptUnlessStopping(&self.server, zio, &self.stopping)) orelse return;
                defer stream.close(zio);
                var read_buffer: [4096]u8 = undefined;
                var reader = stream.reader(zio, &read_buffer);
                var head_buf: [16 * 1024]u8 = undefined;
                var head_len: usize = 0;
                while (head_len < head_buf.len) {
                    head_buf[head_len] = try reader.interface.takeByte();
                    head_len += 1;
                    if (std.mem.endsWith(u8, head_buf[0..head_len], "\r\n\r\n")) break;
                }
                const head = head_buf[0..head_len];
                const body_len = contentLength(head);
                for (0..body_len) |_| _ = try reader.interface.takeByte();
                self.heads[index] = try self.alloc.dupe(u8, head);
                self.count = index + 1;
                var write_buffer: [4096]u8 = undefined;
                var writer = stream.writer(zio, &write_buffer);
                // A client that already hung up needs no answer; the test checks what the client got.
                writer.interface.writeAll(answer) catch {};
                // A failed flush is the same hang-up.
                writer.interface.flush() catch {};
            }
        }
    };

    fn contentLength(head: []const u8) usize {
        var lines = std.mem.splitSequence(u8, head, "\r\n");
        while (lines.next()) |line| {
            const colon = std.mem.findScalar(u8, line, ':') orelse continue;
            if (!std.ascii.eqlIgnoreCase(line[0..colon], "content-length")) continue;
            return std.fmt.parseUnsigned(usize, std.mem.trim(u8, line[colon + 1 ..], " \t"), 10) catch 0;
        }
        return 0;
    }

    fn start(alloc: Allocator, answers: []const []const u8) !CaptureServer {
        std.debug.assert(answers.len <= max_requests);
        const zio = io.getIo();
        const address: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(0) };
        const state = try alloc.create(State);
        errdefer alloc.destroy(state);
        state.* = .{
            .alloc = alloc,
            .server = try std.Io.net.IpAddress.listen(&address, zio, .{ .reuse_address = true }),
            .answers = answers,
        };
        errdefer state.server.deinit(zio);
        const thread = try std.Thread.spawn(.{}, State.run, .{state});
        return .{ .alloc = alloc, .state = state, .thread = thread };
    }

    fn url(self: CaptureServer, alloc: Allocator, path: []const u8) ![]u8 {
        return alloc.print("http://127.0.0.1:{d}{s}", .{ self.state.server.socket.address.getPort(), path });
    }

    fn headAt(self: CaptureServer, index: usize) []const u8 {
        return self.state.heads[index].?;
    }

    fn finish(self: CaptureServer) !void {
        if (!self.state.joined) {
            self.thread.join();
            self.state.joined = true;
        }
        if (self.state.failure) |err| return err;
    }

    fn deinit(self: CaptureServer) void {
        if (!self.state.joined) {
            self.state.stopping.store(true, .seq_cst);
            self.thread.join();
            self.state.joined = true;
        }
        self.state.server.deinit(io.getIo());
        for (self.state.heads) |maybe_head| if (maybe_head) |head| self.alloc.free(head);
        self.alloc.destroy(self.state);
    }
};

fn testConsume(alloc: Allocator, reader: *std.Io.Reader, _: streams.ModelRequest, _: ?sse.Progress, _: []const []const u8) anyerror!streams.Result {
    const body = try reader.allocRemaining(alloc, .limited(1024));
    defer alloc.free(body);
    return .{ .completed = .{
        .completion = .{ .content = try alloc.dupe(u8, body), .finish_reason = .stop },
        .ownership = .owned,
    } };
}

fn ignoreTestEvent(_: *anyopaque, _: streams.Event) void {}

const TestAdmission = struct {
    calls: usize = 0,

    fn admit(raw: *anyopaque) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.calls += 1;
        if (self.calls > 1) return error.ProviderAdmissionRepeated;
    }
};

fn sendTestCommandRequest(
    alloc: Allocator,
    definition: *const definitions.Definition,
    cancel: *std.atomic.Value(bool),
) !streams.Result {
    return sendTestRequest(alloc, definition, cancel, "");
}

fn sendTestRequest(
    alloc: Allocator,
    definition: *const definitions.Definition,
    cancel: *std.atomic.Value(bool),
    key: []const u8,
) !streams.Result {
    return sendTestRequestWith(alloc, definition, cancel, key, testConsume);
}

fn sendTestRequestWith(
    alloc: Allocator,
    definition: *const definitions.Definition,
    cancel: *std.atomic.Value(bool),
    key: []const u8,
    consume: ConsumeFn,
) !streams.Result {
    var delivery = streams.DeliveryCertainty.init();
    var evidence = streams.AttemptEvidence{};
    var admission = TestAdmission{};
    var ctx: u8 = 0;
    const request: streams.ModelRequest = .{
        .credential = .{ .direct = .{ .secret_bytes = key, .source = .configured } },
        .model = "m",
        .retry_count = 1,
        .messages = &.{},
        .tool_choice = .none,
        .provider_options = .{},
        .trace_ctx = .{},
        .content_capture_limit = 1024,
        .delivery = &delivery,
        .attempt_evidence = &evidence,
        .admission = .{ .context = &admission, .admit_fn = TestAdmission.admit },
        .events = .{ .context = &ctx, .emit_fn = ignoreTestEvent },
        .cancel_flag = cancel,
    };
    const res = try send(alloc, definition, request, "{}", consume);
    try std.testing.expectEqual(@as(usize, 1), admission.calls);
    return res;
}

/// A reply that the reducer finished as a failure quoting the key, and a
/// cancel that the watch sees before `post` masks the detail.
fn LateCancelConsume(comptime completed: bool) type {
    return struct {
        fn consume(alloc: Allocator, _: *std.Io.Reader, request: streams.ModelRequest, progress: ?sse.Progress, _: []const []const u8) anyerror!streams.Result {
            const detail = try alloc.dupe(u8, "invalid_api_key: refused SECRET_MARK");
            errdefer alloc.free(detail);
            request.cancel_flag.store(true, .seq_cst);
            // The watch's own state is the signal that it ended the request.
            const WatchState = @FieldType(client_mod.ConnectionWatch, "state");
            const watch: *WatchState = @ptrCast(@alignCast(progress.?.context));
            const zio = io.getIo();
            const started = std.Io.Clock.Timestamp.now(zio, .awake);
            while (watch.phase.load(.seq_cst) != .cancelled) {
                if (started.durationTo(std.Io.Clock.Timestamp.now(zio, .awake)).raw.toMilliseconds() >= 10_000) return error.TestWatchNeverCancelled;
                // A failed yield only reads the phase once more.
                std.Thread.yield() catch {};
            }
            if (completed) return .{ .completed = .{
                .completion = .{ .finish_reason = .provider_error, .provider_failure_detail = detail },
                .ownership = .owned,
            } };
            return .{ .failed = .{ .kind = .unauthorized, .detail = detail, .ownership = .owned } };
        }
    };
}

test "a configured connection wipes the unmasked failure detail that a late cancel drops" {
    const testing_allocator = @import("../core/shared/testing_allocator.zig");
    const alloc = std.testing.allocator;
    inline for (.{ false, true }) |completed| {
        errdefer std.debug.print("failed case: completed {}\n", .{completed});
        const answer = try raw_answer_testing.httpAnswer(alloc, "200 OK", "data: {}\n\n");
        defer alloc.free(answer);
        var server = try CaptureServer.start(alloc, &.{answer});
        defer server.deinit();
        const base_url = try server.url(alloc, "/v1");
        defer alloc.free(base_url);
        const json = try alloc.print(
            "{{\"local\":{{\"protocol\":\"openai-chat-completions\",\"base_url\":\"{s}\",\"auth\":{{\"type\":\"bearer\",\"env\":\"LOCAL_MODEL_KEY\"}}}}}}",
            .{base_url},
        );
        defer alloc.free(json);
        var registry = try definitions.Registry.parse_json(alloc, json);
        defer registry.deinit(alloc);

        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        var cancel = std.atomic.Value(bool).init(false);
        try std.testing.expectError(error.Cancelled, sendTestRequestWith(scan.allocator(), registry.get("local").?, &cancel, "SECRET_MARK", LateCancelConsume(completed).consume));
        try server.finish();
        try scan.expectWiped();
    }
}

test "a configured connection masks the key and a header value that a reply's error event quotes" {
    const configured_responses = @import("configured_responses.zig");
    const testing_allocator = @import("../core/shared/testing_allocator.zig");
    const alloc = std.testing.allocator;
    const env = try raw_answer_testing.Env.install(alloc, &.{.{ "LOCAL_MODEL_HEADER", "HEADER_MARK" }});
    defer env.deinit();
    for ([_][]const u8{
        "{\"type\":\"error\",\"code\":\"invalid_api_key\",\"message\":\"refused SECRET_MARK hdr=HEADER_MARK\"}",
        "{\"type\":\"error\",\"code\":\"invalid_api_key\",\"message\":\"refused \\u0053ECRET_MARK hdr=\\u0048EADER_MARK\"}",
        "{\"type\":\"response.failed\",\"response\":{\"status\":\"failed\",\"error\":{\"code\":\"invalid_api_key\",\"message\":\"refused SECRET_MARK hdr=HEADER_MARK\"}}}",
        "{\"type\":\"response.failed\",\"response\":{\"status\":\"failed\",\"error\":{\"code\":\"invalid_api_key\",\"message\":\"refused \\u0053ECRET_MARK hdr=\\u0048EADER_MARK\"}}}",
    }) |event| {
        errdefer std.debug.print("failed case: {s}\n", .{event});
        const wire = try alloc.print("data: {s}\n\n", .{event});
        defer alloc.free(wire);
        const answer = try raw_answer_testing.httpAnswer(alloc, "200 OK", wire);
        defer alloc.free(answer);
        var server = try CaptureServer.start(alloc, &.{answer});
        defer server.deinit();
        const base_url = try server.url(alloc, "/v1");
        defer alloc.free(base_url);
        const json = try alloc.print(
            "{{\"local\":{{\"protocol\":\"openai-responses\",\"base_url\":\"{s}\",\"auth\":{{\"type\":\"bearer\",\"env\":\"LOCAL_MODEL_KEY\"}},\"headers\":{{\"X-Org\":{{\"env\":\"LOCAL_MODEL_HEADER\"}}}}}}}}",
            .{base_url},
        );
        defer alloc.free(json);
        var registry = try definitions.Registry.parse_json(alloc, json);
        defer registry.deinit(alloc);

        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        var cancel = std.atomic.Value(bool).init(false);
        var result = try sendTestRequestWith(scan.allocator(), registry.get("local").?, &cancel, "SECRET_MARK", configured_responses.consume);
        try server.finish();
        const completion = result.completed.completion;
        const detail = completion.provider_failure_detail orelse "";
        const finished_failed = completion.finish_reason.? == .provider_error;
        const masked = std.mem.find(u8, detail, "refused") != null and
            std.mem.find(u8, detail, "SECRET_MARK") == null and
            std.mem.find(u8, detail, "HEADER_MARK") == null;
        result.deinit(scan.allocator());
        try std.testing.expect(finished_failed);
        try std.testing.expect(masked);
        try scan.expectWiped();
    }
}

test "a configured connection's detail shows none of the bytes of a key or a header value that its cut splits" {
    const configured_responses = @import("configured_responses.zig");
    const types = @import("../core/shared/types.zig");
    const alloc = std.testing.allocator;
    const token = "SECRET_MARK_0123456789";
    const header = "HEADER_MARK_9876543210";
    const env = try raw_answer_testing.Env.install(alloc, &.{.{ "LOCAL_MODEL_HEADER", header }});
    defer env.deinit();
    const stars: [token.len]u8 = @splat('*');
    // The detail fills its limit, with "..." where it was cut.
    const cut = types.provider_failure_detail_max_bytes - "...".len;
    const before_cut = 9;
    for ([_][]const u8{ token, header }) |quoted| for ([_]bool{ false, true }) |escaped| {
        errdefer std.debug.print("failed case: {s}, escaped {}\n", .{ quoted, escaped });
        const wire = try raw_answer_testing.responsesErrorQuotingAt(alloc, quoted, cut - before_cut - "invalid_api_key: ".len, escaped, 400);
        defer alloc.free(wire);
        const answer = try raw_answer_testing.httpAnswer(alloc, "200 OK", wire);
        defer alloc.free(answer);
        var server = try CaptureServer.start(alloc, &.{answer});
        defer server.deinit();
        const base_url = try server.url(alloc, "/v1");
        defer alloc.free(base_url);
        const json = try alloc.print(
            "{{\"local\":{{\"protocol\":\"openai-responses\",\"base_url\":\"{s}\",\"auth\":{{\"type\":\"bearer\",\"env\":\"LOCAL_MODEL_KEY\"}},\"headers\":{{\"X-Org\":{{\"env\":\"LOCAL_MODEL_HEADER\"}}}}}}}}",
            .{base_url},
        );
        defer alloc.free(json);
        var registry = try definitions.Registry.parse_json(alloc, json);
        defer registry.deinit(alloc);

        var cancel = std.atomic.Value(bool).init(false);
        var result = try sendTestRequestWith(alloc, registry.get("local").?, &cancel, token, configured_responses.consume);
        defer result.deinit(alloc);
        try server.finish();
        const detail = result.completed.completion.provider_failure_detail.?;
        try std.testing.expectEqual(types.provider_failure_detail_max_bytes, detail.len);
        try std.testing.expectEqualStrings(stars[0..before_cut], detail[cut - before_cut .. cut]);
        try std.testing.expectEqual(@as(u8, ' '), detail[cut - before_cut - 1]);
    };
}

fn readTmpCounter(dir: std.Io.Dir) ![]u8 {
    const file = try dir.openFile(io.getIo(), "count", .{});
    defer file.close(io.getIo());
    const raw = try io.readFileToEnd(std.testing.allocator, @constCast(&file), 64);
    errdefer std.testing.allocator.free(raw);
    const trimmed = std.mem.trim(u8, raw, " \r\n\t");
    const out = try std.testing.allocator.dupe(u8, trimmed);
    std.testing.allocator.free(raw);
    return out;
}

const ok_http_answer = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok";
const unauthorized_http_answer = "HTTP/1.1 401 Unauthorized\r\nContent-Type: application/json\r\nContent-Length: 22\r\nConnection: close\r\n\r\n{\"error\":\"bad token!\"}";

test "configured command auth sends helper token as Bearer with helper headers" {
    command_auth.resetForTest();
    defer command_auth.resetForTest();

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const env = try raw_answer_testing.Env.install(alloc, &.{.{ "HOME", home }});
    defer env.deinit();

    var server = try CaptureServer.start(alloc, &.{ok_http_answer});
    defer server.deinit();
    const base_url = try server.url(alloc, "/v1");
    defer alloc.free(base_url);

    const json = try alloc.print(
        "{{\"local\":{{\"protocol\":\"openai-chat-completions\",\"base_url\":\"{s}\",\"auth\":{{\"type\":\"command\",\"command\":[\"/bin/sh\",\"-c\",\"printf '{{\\\"token\\\":\\\"tok-1\\\",\\\"headers\\\":{{\\\"X-Helper\\\":\\\"hv-1\\\"}}}}'\"]}}}}}}",
        .{base_url},
    );
    defer alloc.free(json);
    var registry = try definitions.Registry.parse_json(alloc, json);
    defer registry.deinit(alloc);

    var cancel = std.atomic.Value(bool).init(false);
    var result = try sendTestCommandRequest(alloc, registry.get("local").?, &cancel);
    defer result.deinit(alloc);
    try server.finish();

    try std.testing.expectEqualStrings("ok", result.completed.completion.content.?);
    const head = server.headAt(0);
    try std.testing.expect(std.mem.find(u8, head, "authorization: Bearer tok-1\r\n") != null or
        std.mem.find(u8, head, "Authorization: Bearer tok-1\r\n") != null);
    try std.testing.expect(std.mem.find(u8, head, "X-Helper: hv-1\r\n") != null);
}

test "configured command auth marks 401 for replay and next send reruns helper" {
    command_auth.resetForTest();
    defer command_auth.resetForTest();

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const env = try raw_answer_testing.Env.install(alloc, &.{.{ "HOME", home }});
    defer env.deinit();

    var server = try CaptureServer.start(alloc, &.{ unauthorized_http_answer, ok_http_answer });
    defer server.deinit();
    const base_url = try server.url(alloc, "/v1");
    defer alloc.free(base_url);

    const script = "n=$(cat count 2>/dev/null || echo 0); n=$((n+1)); echo $n > count; printf '{\\\"token\\\":\\\"tok-%s\\\"}' $n";
    const json = try alloc.print(
        "{{\"local\":{{\"protocol\":\"openai-chat-completions\",\"base_url\":\"{s}\",\"auth\":{{\"type\":\"command\",\"command\":[\"/bin/sh\",\"-c\",\"{s}\"]}}}}}}",
        .{ base_url, script },
    );
    defer alloc.free(json);
    var registry = try definitions.Registry.parse_json(alloc, json);
    defer registry.deinit(alloc);
    const def = registry.get("local").?;

    var cancel = std.atomic.Value(bool).init(false);
    var first = try sendTestCommandRequest(alloc, def, &cancel);
    defer first.deinit(alloc);
    try std.testing.expect(first == .failed);
    try std.testing.expectEqual(streams.FailureKind.unauthorized, first.failed.kind);
    try std.testing.expect(first.failed.renews_credential_on_replay);

    var second = try sendTestCommandRequest(alloc, def, &cancel);
    defer second.deinit(alloc);
    try server.finish();

    try std.testing.expectEqualStrings("ok", second.completed.completion.content.?);
    const count = try readTmpCounter(tmp.dir);
    defer alloc.free(count);
    try std.testing.expectEqualStrings("2", count);
    try std.testing.expect(std.mem.find(u8, server.headAt(0), "Bearer tok-1\r\n") != null);
    try std.testing.expect(std.mem.find(u8, server.headAt(1), "Bearer tok-2\r\n") != null);
}

test "configured command auth keeps settings headers ahead of matching helper headers" {
    command_auth.resetForTest();
    defer command_auth.resetForTest();

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const env = try raw_answer_testing.Env.install(alloc, &.{
        .{ "HOME", home },
        .{ "FX_TEST_SETTINGS_TEAM", "from-settings" },
    });
    defer env.deinit();

    var server = try CaptureServer.start(alloc, &.{ok_http_answer});
    defer server.deinit();
    const base_url = try server.url(alloc, "/v1");
    defer alloc.free(base_url);

    const json = try alloc.print(
        "{{\"local\":{{\"protocol\":\"openai-chat-completions\",\"base_url\":\"{s}\",\"auth\":{{\"type\":\"command\",\"command\":[\"/bin/sh\",\"-c\",\"printf '{{\\\"token\\\":\\\"tok-1\\\",\\\"headers\\\":{{\\\"x-team\\\":\\\"from-helper\\\",\\\"X-Other\\\":\\\"from-helper-2\\\"}}}}'\"]}},\"headers\":{{\"X-Team\":{{\"env\":\"FX_TEST_SETTINGS_TEAM\"}}}}}}}}",
        .{base_url},
    );
    defer alloc.free(json);
    var registry = try definitions.Registry.parse_json(alloc, json);
    defer registry.deinit(alloc);

    var cancel = std.atomic.Value(bool).init(false);
    var result = try sendTestCommandRequest(alloc, registry.get("local").?, &cancel);
    defer result.deinit(alloc);
    try server.finish();

    const head = server.headAt(0);
    try std.testing.expect(std.mem.find(u8, head, "X-Team: from-settings\r\n") != null);
    try std.testing.expect(std.mem.find(u8, head, "from-helper\r\n") == null);
    try std.testing.expect(std.mem.find(u8, head, "X-Other: from-helper-2\r\n") != null);
}

test "configured command auth failing helper returns ConfiguredCommandAuthFailed" {
    command_auth.resetForTest();
    defer command_auth.resetForTest();

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const env = try raw_answer_testing.Env.install(alloc, &.{.{ "HOME", home }});
    defer env.deinit();

    const json =
        \\{"local":{"protocol":"openai-chat-completions","base_url":"http://127.0.0.1:1/v1","auth":{"type":"command","command":["/bin/sh","-c","printf 'no session\n' >&2; exit 3"]}}}
    ;
    var registry = try definitions.Registry.parse_json(alloc, json);
    defer registry.deinit(alloc);

    var cancel = std.atomic.Value(bool).init(false);
    try std.testing.expectError(
        error.ConfiguredCommandAuthFailed,
        sendTestCommandRequest(alloc, registry.get("local").?, &cancel),
    );
}

test "configured command auth fetchModelIds sends token and drops cached token on 401" {
    command_auth.resetForTest();
    defer command_auth.resetForTest();

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const env = try raw_answer_testing.Env.install(alloc, &.{.{ "HOME", home }});
    defer env.deinit();

    const ok_models = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 22\r\nConnection: close\r\n\r\n{\"data\":[{\"id\":\"m1\"}]}";
    var server = try CaptureServer.start(alloc, &.{ unauthorized_http_answer, ok_models });
    defer server.deinit();
    const base_url = try server.url(alloc, "/v1");
    defer alloc.free(base_url);

    const script = "n=$(cat count 2>/dev/null || echo 0); n=$((n+1)); echo $n > count; printf '{\\\"token\\\":\\\"tok-%s\\\",\\\"headers\\\":{\\\"X-H\\\":\\\"hv\\\"}}' $n";
    const json = try alloc.print(
        "{{\"local\":{{\"protocol\":\"openai-chat-completions\",\"base_url\":\"{s}\",\"auth\":{{\"type\":\"command\",\"command\":[\"/bin/sh\",\"-c\",\"{s}\"]}},\"fetch_models\":true}}}}",
        .{ base_url, script },
    );
    defer alloc.free(json);
    var registry = try definitions.Registry.parse_json(alloc, json);
    defer registry.deinit(alloc);
    const def = registry.get("local").?;

    const first = try fetchModelIds(alloc, def, null);
    switch (first) {
        .ids => |ids| {
            var owned = ids;
            freeIds(alloc, &owned);
            return error.TestExpectedModelListFailure;
        },
        .failure => |failure| try std.testing.expectEqual(ModelsFailure.http_status, failure),
    }

    var second = try fetchModelIds(alloc, def, null);
    defer switch (second) {
        .ids => |*ids| freeIds(alloc, ids),
        .failure => {},
    };
    try server.finish();

    try std.testing.expect(second == .ids);
    try std.testing.expectEqual(@as(usize, 1), second.ids.items.len);
    const count = try readTmpCounter(tmp.dir);
    defer alloc.free(count);
    try std.testing.expectEqualStrings("2", count);
    try std.testing.expect(std.mem.find(u8, server.headAt(0), "Bearer tok-1\r\n") != null);
    try std.testing.expect(std.mem.find(u8, server.headAt(0), "X-H: hv\r\n") != null);
    try std.testing.expect(std.mem.find(u8, server.headAt(1), "Bearer tok-2\r\n") != null);
}

const test_models_answer = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 22\r\nConnection: close\r\n\r\n{\"data\":[{\"id\":\"m1\"}]}";

/// Asks `json`'s `local` connection for its model list through a scan for
/// `SECRET_MARK`, and checks that the request sent it as the Bearer token.
fn expectModelListSendsWipedBearer(alloc: Allocator, server: *CaptureServer, json: []const u8) !void {
    const testing_allocator = @import("../core/shared/testing_allocator.zig");
    var registry = try definitions.Registry.parse_json(alloc, json);
    defer registry.deinit(alloc);
    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    var result = try fetchModelIds(scan.allocator(), registry.get("local").?, null);
    try server.finish();
    const listed = result == .ids;
    switch (result) {
        .ids => |*ids| freeIds(scan.allocator(), ids),
        .failure => {},
    }
    try std.testing.expect(listed);
    try std.testing.expect(std.mem.find(u8, server.headAt(0), "Bearer SECRET_MARK\r\n") != null);
    try scan.expectWiped();
}

test "a configured model list request gives back wiped every block that held its Bearer header" {
    const alloc = std.testing.allocator;
    const env = try raw_answer_testing.Env.install(alloc, &.{.{ "LOCAL_MODEL_KEY", "SECRET_MARK" }});
    defer env.deinit();
    var server = try CaptureServer.start(alloc, &.{test_models_answer});
    defer server.deinit();
    const base_url = try server.url(alloc, "/v1");
    defer alloc.free(base_url);
    const json = try alloc.print(
        "{{\"local\":{{\"protocol\":\"openai-chat-completions\",\"base_url\":\"{s}\",\"auth\":{{\"type\":\"bearer\",\"env\":\"LOCAL_MODEL_KEY\"}},\"fetch_models\":true}}}}",
        .{base_url},
    );
    defer alloc.free(json);
    try expectModelListSendsWipedBearer(alloc, &server, json);
}

test "a configured model list request with command auth gives back wiped every block that held its Bearer header" {
    command_auth.resetForTest();
    defer command_auth.resetForTest();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const env = try raw_answer_testing.Env.install(alloc, &.{.{ "HOME", home }});
    defer env.deinit();
    var server = try CaptureServer.start(alloc, &.{test_models_answer});
    defer server.deinit();
    const base_url = try server.url(alloc, "/v1");
    defer alloc.free(base_url);
    const json = try alloc.print(
        "{{\"local\":{{\"protocol\":\"openai-chat-completions\",\"base_url\":\"{s}\",\"auth\":{{\"type\":\"command\",\"command\":[\"/bin/sh\",\"-c\",\"printf '{{\\\"token\\\":\\\"SECRET_MARK\\\"}}'\"]}},\"fetch_models\":true}}}}",
        .{base_url},
    );
    defer alloc.free(json);
    try expectModelListSendsWipedBearer(alloc, &server, json);
}

test "configured command auth masks token and helper header values in error detail" {
    command_auth.resetForTest();
    defer command_auth.resetForTest();

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const env = try raw_answer_testing.Env.install(alloc, &.{.{ "HOME", home }});
    defer env.deinit();

    const body = "{\"error\":\"echo tok-secret-123 and hdr-secret-456\"}";
    const answer = try alloc.print(
        "HTTP/1.1 401 Unauthorized\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ body.len, body },
    );
    defer alloc.free(answer);
    var server = try CaptureServer.start(alloc, &.{answer});
    defer server.deinit();
    const base_url = try server.url(alloc, "/v1");
    defer alloc.free(base_url);

    const json = try alloc.print(
        "{{\"local\":{{\"protocol\":\"openai-chat-completions\",\"base_url\":\"{s}\",\"auth\":{{\"type\":\"command\",\"command\":[\"/bin/sh\",\"-c\",\"printf '{{\\\"token\\\":\\\"tok-secret-123\\\",\\\"headers\\\":{{\\\"X-Secret\\\":\\\"hdr-secret-456\\\"}}}}'\"]}}}}}}",
        .{base_url},
    );
    defer alloc.free(json);
    var registry = try definitions.Registry.parse_json(alloc, json);
    defer registry.deinit(alloc);

    var cancel = std.atomic.Value(bool).init(false);
    var result = try sendTestCommandRequest(alloc, registry.get("local").?, &cancel);
    defer result.deinit(alloc);
    try server.finish();

    try std.testing.expect(result == .failed);
    const detail = result.failed.detail.?;
    try std.testing.expect(std.mem.find(u8, detail, "tok-secret-123") == null);
    try std.testing.expect(std.mem.find(u8, detail, "hdr-secret-456") == null);
}

test "a configured connection wipes the error body that echoes its key, over the limit too" {
    const testing_allocator = @import("../core/shared/testing_allocator.zig");
    const alloc = std.testing.allocator;
    for ([_]usize{ 16 * 1024, max_error_bytes }) |pad| {
        errdefer std.debug.print("failed case: {d}\n", .{pad});
        const body = try raw_answer_testing.echoingErrorBody(alloc, "SECRET_MARK", pad);
        defer alloc.free(body);
        const answer = try raw_answer_testing.httpAnswer(alloc, "429 Too Many Requests", body);
        defer alloc.free(answer);
        var server = try CaptureServer.start(alloc, &.{answer});
        defer server.deinit();
        const base_url = try server.url(alloc, "/v1");
        defer alloc.free(base_url);
        const json = try alloc.print(
            "{{\"local\":{{\"protocol\":\"openai-chat-completions\",\"base_url\":\"{s}\",\"auth\":{{\"type\":\"bearer\",\"env\":\"LOCAL_MODEL_KEY\"}}}}}}",
            .{base_url},
        );
        defer alloc.free(json);
        var registry = try definitions.Registry.parse_json(alloc, json);
        defer registry.deinit(alloc);

        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        var cancel = std.atomic.Value(bool).init(false);
        var result = try sendTestRequest(scan.allocator(), registry.get("local").?, &cancel, "SECRET_MARK");
        try server.finish();
        try std.testing.expect(result == .failed);
        try std.testing.expect(std.mem.find(u8, result.failed.detail.?, "SECRET_MARK") == null);
        result.deinit(scan.allocator());
        try scan.expectWiped();
    }
}

test "a configured model list request wipes the error body it reads" {
    const testing_allocator = @import("../core/shared/testing_allocator.zig");
    const alloc = std.testing.allocator;
    const body = try raw_answer_testing.echoingErrorBody(alloc, "SECRET_MARK", 16 * 1024);
    defer alloc.free(body);
    const answer = try raw_answer_testing.httpAnswer(alloc, "401 Unauthorized", body);
    defer alloc.free(answer);
    var server = try raw_answer_testing.AnswerServer.start(alloc, answer);
    const base_url = try server.url(alloc, "/v1");
    defer alloc.free(base_url);
    const json = try alloc.print(
        "{{\"local\":{{\"protocol\":\"openai-chat-completions\",\"base_url\":\"{s}\",\"auth\":{{\"type\":\"none\"}},\"fetch_models\":true}}}}",
        .{base_url},
    );
    defer alloc.free(json);
    var registry = try definitions.Registry.parse_json(alloc, json);
    defer registry.deinit(alloc);

    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    const result = fetchModelIds(scan.allocator(), registry.get("local").?, null) catch |err| {
        server.abandon();
        return err;
    };
    try server.finish();
    try std.testing.expectEqual(ModelsFailure.http_status, result.failure);
    try scan.expectWiped();
}

test "commandConnection uses homeDir as its working directory" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const env = try raw_answer_testing.Env.install(alloc, &.{.{ "HOME", home }});
    defer env.deinit();

    var reg = try definitions.Registry.parse_json(alloc, "{\"s\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"https://example.com/v1\",\"auth\":{\"type\":\"command\",\"command\":[\"/bin/echo\",\"hi\"]}}}");
    defer reg.deinit(alloc);
    const s = reg.get("s").?;
    try std.testing.expectEqualStrings(home, commandConnection(s).cwd.?);
}

test "configured provider send sets stall and no-data timeouts across stall_ms, deadline, and cap_ping_only" {
    const Observed = struct {
        stall_timeout_ms: i64 = -1,
        no_data_timeout_ms: i64 = -1,

        fn consume(alloc: Allocator, reader: *std.Io.Reader, request: streams.ModelRequest, progress: ?sse.Progress, _: []const []const u8) anyerror!streams.Result {
            const WatchState = @FieldType(client_mod.ConnectionWatch, "state");
            const watch: *const WatchState = @ptrCast(@alignCast(progress.?.context));
            const out: *@This() = @ptrCast(@alignCast(request.events.context));
            out.* = .{
                .stall_timeout_ms = watch.timing.stall_timeout_ms,
                .no_data_timeout_ms = watch.timing.no_data_timeout_ms,
            };
            const body = try reader.allocRemaining(alloc, .unlimited);
            alloc.free(body);
            return .{ .completed = .{ .completion = .{}, .ownership = .borrowed } };
        }
    };
    const alloc = std.testing.allocator;
    const answer = try raw_answer_testing.httpAnswer(alloc, "200 OK", "data: {}\n\n");
    defer alloc.free(answer);
    const max_ms = std.math.maxInt(i64);
    const stall_cases = [_]?u32{ null, 500, 7_200_000 };
    for (stall_cases) |stall_ms| for ([_]bool{ false, true }) |has_deadline| for ([_]bool{ false, true }) |cap_ping_only| {
        var server = try CaptureServer.start(alloc, &.{answer});
        defer server.deinit();
        const base_url = try server.url(alloc, "/v1");
        defer alloc.free(base_url);
        const json = try alloc.print(
            "{{\"local\":{{\"protocol\":\"openai-chat-completions\",\"base_url\":\"{s}\",\"auth\":{{\"type\":\"none\"}}}}}}",
            .{base_url},
        );
        defer alloc.free(json);
        var registry = try definitions.Registry.parse_json(alloc, json);
        defer registry.deinit(alloc);
        var def = registry.get("local").?.*;
        def.timeouts.stall_ms = stall_ms;
        var delivery = streams.DeliveryCertainty.init();
        var evidence = streams.AttemptEvidence{};
        var admission = TestAdmission{};
        var observed: Observed = .{};
        var cancel = std.atomic.Value(bool).init(false);
        const deadline: ?std.Io.Clock.Timestamp = if (has_deadline) std.Io.Clock.Timestamp.fromNow(io.getIo(), .{
            .clock = .awake,
            .raw = .fromMilliseconds(10_000),
        }) else null;
        var res = try send(alloc, &def, .{
            .credential = .{ .direct = .{ .secret_bytes = "", .source = .configured } },
            .model = "m",
            .retry_count = 1,
            .messages = &.{},
            .tool_choice = .none,
            .provider_options = .{},
            .trace_ctx = .{},
            .content_capture_limit = 1024,
            .deadline = deadline,
            .delivery = &delivery,
            .attempt_evidence = &evidence,
            .admission = .{ .context = &admission, .admit_fn = TestAdmission.admit },
            .events = .{ .context = &observed, .emit_fn = ignoreTestEvent },
            .cancel_flag = &cancel,
            .cap_ping_only = cap_ping_only,
        }, "{}", Observed.consume);
        res.deinit(alloc);
        try server.finish();
        const expected_stall: i64 = if (stall_ms) |ms| ms else if (has_deadline) max_ms else 3_600_000;
        const expected_no_data: i64 = if (!cap_ping_only or has_deadline) max_ms else @max(@as(i64, 3_600_000), expected_stall);
        try std.testing.expectEqual(expected_stall, observed.stall_timeout_ms);
        try std.testing.expectEqual(expected_no_data, observed.no_data_timeout_ms);
    };
}
