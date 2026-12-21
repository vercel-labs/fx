const std = @import("std");
const text_utils = @import("../shared/text_utils.zig");
const host_target = @import("../hosts/target.zig");
const io_mod = @import("../shared/io.zig");
const oauth_transport = @import("oauth_transport.zig");
const secret = @import("secret.zig");

const Allocator = std.mem.Allocator;
const default_max_response_bytes: usize = 64 * 1024;
const hard_max_response_bytes: usize = 8 * 1024 * 1024;
const max_timeout_ms: i32 = std.math.maxInt(i32);
const http_flag_outlives_cancel: u32 = 1 << 0;
const absent_revision_len: i32 = -1;
pub const max_session_bytes: usize = 64 * 1024;
pub const max_revision_bytes: usize = 1024;

// Separate from `fx_http_request` (11 params, shared with
// `src/gateway/js_host_model_catalog.zig`) so both link cleanly in one module.
extern "fx" fn fx_oauth_http_request(
    method_ptr: [*]const u8,
    method_len: usize,
    url_ptr: [*]const u8,
    url_len: usize,
    headers_ptr: [*]const u8,
    headers_len: usize,
    body_ptr: [*]const u8,
    body_len: usize,
    flags: u32,
    timeout_ms: i32,
    status_out: *u16,
    response_ptr: [*]u8,
    response_cap: usize,
) i32;

extern "fx" fn fx_oauth_session_load(
    bytes_ptr: [*]u8,
    bytes_cap: usize,
    revision_ptr: [*]u8,
    revision_cap: usize,
    revision_len_out: *usize,
) i32;

extern "fx" fn fx_oauth_session_commit(
    bytes_ptr: [*]const u8,
    bytes_len: usize,
    expected_revision_ptr: [*]const u8,
    /// `-1` = absent (`null`), `0` = empty string `""`, `> 0` = byte length.
    expected_revision_len: i32,
    revision_ptr: [*]u8,
    revision_cap: usize,
    revision_len_out: *usize,
) i32;

extern "fx" fn fx_oauth_session_remove(
    expected_revision_ptr: [*]const u8,
    /// `-1` = absent (`null`), `0` = empty string `""`, `> 0` = byte length.
    expected_revision_len: i32,
) i32;

pub const oauth_provider: oauth_transport.Provider = if (host_target.is_wasm)
    .{ .execute_fn = executeOAuthRequest }
else
    oauth_transport.unavailable_provider;

const Header = struct {
    name: []const u8,
    value: []const u8,
};

const RequestOptions = struct {
    flags: u32 = 0,
    timeout_ms: i32 = clampTimeoutMs(oauth_transport.default_request_timeout_ms),
    max_response_bytes: usize = default_max_response_bytes,
};

fn buildOAuthHeaders(buf: *[3]Header, request: oauth_transport.Request) []const Header {
    var count: usize = 0;
    switch (request.method) {
        .get => {},
        .post_form => {
            buf[count] = .{ .name = "content-type", .value = "application/x-www-form-urlencoded" };
            count += 1;
        },
        .post_json => {
            buf[count] = .{ .name = "content-type", .value = "application/json" };
            count += 1;
        },
    }
    if (request.authorization) |value| {
        buf[count] = .{ .name = "authorization", .value = value };
        count += 1;
    }
    if (request.dpop) |proof| {
        buf[count] = .{ .name = "DPoP", .value = proof };
        count += 1;
    }
    return buf[0..count];
}

fn clampTimeoutMs(ms: i128) i32 {
    if (ms <= 0) return 1;
    if (ms > max_timeout_ms) return max_timeout_ms;
    return @intCast(ms);
}

fn computeTimeoutMs(deadline: ?std.Io.Clock.Timestamp) error{Timeout}!i32 {
    const target = deadline orelse return clampTimeoutMs(oauth_transport.default_request_timeout_ms);
    const now = std.Io.Clock.Timestamp.now(io_mod.getIo(), target.clock);
    const remaining_ns = now.durationTo(target).raw.toNanoseconds();
    if (remaining_ns <= 0) return error.Timeout;
    const remaining_ms = @divCeil(remaining_ns, std.time.ns_per_ms);
    return clampTimeoutMs(remaining_ms);
}

fn effectiveMaxResponseBytes(requested: ?usize) usize {
    const value = requested orelse default_max_response_bytes;
    return @min(value, hard_max_response_bytes);
}

fn requestFlags(request: oauth_transport.Request) u32 {
    return if (request.outlives_cancel) http_flag_outlives_cancel else 0;
}

fn mapHttpResponseLength(response_len: i32, capacity: usize) error{ OAuthResponseTooLarge, Timeout, OAuthRequestFailed }!usize {
    if (response_len == -2) return error.OAuthResponseTooLarge;
    if (response_len == -3) return error.Timeout;
    if (response_len < 0) return error.OAuthRequestFailed;
    const len: usize = @intCast(response_len);
    if (len > capacity) return error.OAuthRequestFailed;
    return len;
}

fn executeOAuthRequest(
    _: ?*anyopaque,
    alloc: Allocator,
    request: oauth_transport.Request,
) !oauth_transport.Response {
    try checkRequestBounds(request);
    const timeout_ms = try computeTimeoutMs(request.deadline);
    var header_buf: [3]Header = undefined;
    const headers = buildOAuthHeaders(&header_buf, request);
    var response = try executeRequest(
        alloc,
        switch (request.method) {
            .get => "GET",
            .post_form, .post_json => "POST",
        },
        request.url,
        headers,
        request.payload orelse "",
        .{
            .flags = requestFlags(request),
            .timeout_ms = timeout_ms,
            .max_response_bytes = effectiveMaxResponseBytes(request.max_response_bytes),
        },
    );
    errdefer response.deinit(alloc);
    try checkRequestBoundsAfterSend(request);
    return response;
}

fn safeSlicePtr(slice: []const u8) [*]const u8 {
    return if (slice.len == 0) "".ptr else slice.ptr;
}

fn executeRequest(
    alloc: Allocator,
    method: []const u8,
    url: []const u8,
    headers: anytype,
    body: []const u8,
    options: RequestOptions,
) !oauth_transport.Response {
    var wiping: secret.Wiping = .init(alloc);
    var headers_json: std.Io.Writer.Allocating = .init(wiping.allocator());
    defer headers_json.deinit();
    try text_utils.writeJsonCompact(headers, &headers_json.writer);

    const response_buffer = try alloc.alloc(u8, options.max_response_bytes);
    var written: usize = 0;
    defer {
        if (written > 0) std.crypto.secureZero(u8, response_buffer[0..written]);
        alloc.free(response_buffer);
    }
    var empty_response_slot: [1]u8 = undefined;
    const response_ptr: [*]u8 = if (response_buffer.len == 0) &empty_response_slot else response_buffer.ptr;
    const headers_bytes = headers_json.written();
    var status: u16 = 0;
    const raw_len = fx_oauth_http_request(
        safeSlicePtr(method),
        method.len,
        safeSlicePtr(url),
        url.len,
        safeSlicePtr(headers_bytes),
        headers_bytes.len,
        safeSlicePtr(body),
        body.len,
        options.flags,
        options.timeout_ms,
        &status,
        response_ptr,
        response_buffer.len,
    );
    if (raw_len == -2 or (raw_len > 0 and @as(usize, @intCast(raw_len)) > response_buffer.len)) {
        written = response_buffer.len;
    }
    const len = try mapHttpResponseLength(raw_len, response_buffer.len);
    written = len;
    const owned_body = try alloc.dupe(u8, response_buffer[0..len]);
    return .{
        .disposition = if (status == 200) .accepted else .rejected,
        .body = owned_body,
        .status = status,
    };
}

fn checkRequestBounds(request: oauth_transport.Request) !void {
    if (request.cancel_flag) |flag| {
        if (flag.load(.seq_cst)) return error.Cancelled;
    }
    try checkRequestDeadline(request.deadline);
}

fn checkRequestBoundsAfterSend(request: oauth_transport.Request) !void {
    if (!request.outlives_cancel) {
        if (request.cancel_flag) |flag| {
            if (flag.load(.seq_cst)) return error.Cancelled;
        }
    }
    try checkRequestDeadline(request.deadline);
}

fn checkRequestDeadline(deadline: ?std.Io.Clock.Timestamp) !void {
    if (deadline) |target| {
        const now = std.Io.Clock.Timestamp.now(io_mod.getIo(), target.clock);
        if (!std.Io.Clock.Timestamp.compare(now, .lt, target)) return error.Timeout;
    }
}

pub const StoredSession = struct {
    bytes: []u8,
    revision: []u8,

    pub fn deinit(self: *StoredSession, alloc: Allocator) void {
        secret.zeroAndFree(alloc, self.bytes);
        alloc.free(self.revision);
        self.* = undefined;
    }
};

pub const RemoveOutcome = enum { deleted, missing };

pub const SessionStore = struct {
    context: ?*anyopaque = null,
    load_fn: *const fn (?*anyopaque, Allocator) anyerror!?StoredSession,
    commit_fn: *const fn (?*anyopaque, Allocator, []const u8, ?[]const u8) anyerror![]u8,
    remove_fn: *const fn (?*anyopaque, ?[]const u8) anyerror!RemoveOutcome,

    pub fn load(self: SessionStore, alloc: Allocator) !?StoredSession {
        return self.load_fn(self.context, alloc);
    }

    pub fn commit(
        self: SessionStore,
        alloc: Allocator,
        bytes: []const u8,
        expected_revision: ?[]const u8,
    ) ![]u8 {
        return self.commit_fn(self.context, alloc, bytes, expected_revision);
    }

    pub fn remove(self: SessionStore, expected_revision: ?[]const u8) !RemoveOutcome {
        return self.remove_fn(self.context, expected_revision);
    }
};

pub const oauth_session_store: SessionStore = if (host_target.is_wasm)
    .{
        .load_fn = loadSession,
        .commit_fn = commitSession,
        .remove_fn = removeSession,
    }
else
    .{
        .load_fn = unavailableSessionLoad,
        .commit_fn = unavailableSessionCommit,
        .remove_fn = unavailableSessionRemove,
    };

fn unavailableSessionLoad(_: ?*anyopaque, _: Allocator) !?StoredSession {
    return error.OAuthSessionStoreUnavailable;
}

fn unavailableSessionCommit(_: ?*anyopaque, _: Allocator, _: []const u8, _: ?[]const u8) ![]u8 {
    return error.OAuthSessionStoreUnavailable;
}

fn unavailableSessionRemove(_: ?*anyopaque, _: ?[]const u8) !RemoveOutcome {
    return error.OAuthSessionStoreUnavailable;
}

fn loadSession(_: ?*anyopaque, alloc: Allocator) !?StoredSession {
    const session_buffer = try alloc.alloc(u8, max_session_bytes);
    defer secret.zeroAndFree(alloc, session_buffer);
    const revision_buffer = try alloc.alloc(u8, max_revision_bytes);
    defer alloc.free(revision_buffer);
    var revision_len: usize = 0;
    const session_len = fx_oauth_session_load(
        session_buffer.ptr,
        session_buffer.len,
        revision_buffer.ptr,
        revision_buffer.len,
        &revision_len,
    );
    if (session_len == -2) return null;
    if (session_len == -3) return error.OAuthSessionTooLarge;
    if (session_len < 0 or
        @as(usize, @intCast(session_len)) > session_buffer.len or
        revision_len > revision_buffer.len)
    {
        return error.OAuthSessionStoreUnavailable;
    }
    const session_bytes = try alloc.dupe(u8, session_buffer[0..@intCast(session_len)]);
    errdefer secret.zeroAndFree(alloc, session_bytes);
    return .{
        .bytes = session_bytes,
        .revision = try alloc.dupe(u8, revision_buffer[0..revision_len]),
    };
}

const EncodedRevision = struct {
    ptr: [*]const u8,
    len: i32,
};

fn encodeExpectedRevision(expected_revision: ?[]const u8) error{OAuthSessionStoreUnavailable}!EncodedRevision {
    const rev = expected_revision orelse return .{ .ptr = "".ptr, .len = absent_revision_len };
    if (rev.len > max_revision_bytes) return error.OAuthSessionStoreUnavailable;
    const len = std.math.cast(i32, rev.len) orelse return error.OAuthSessionStoreUnavailable;
    return .{ .ptr = safeSlicePtr(rev), .len = len };
}

fn commitSession(
    _: ?*anyopaque,
    alloc: Allocator,
    bytes: []const u8,
    expected_revision: ?[]const u8,
) ![]u8 {
    if (bytes.len > max_session_bytes) return error.OAuthSessionTooLarge;
    const revision_buffer = try alloc.alloc(u8, max_revision_bytes);
    defer alloc.free(revision_buffer);
    var revision_len: usize = 0;
    const expected = try encodeExpectedRevision(expected_revision);
    const status = fx_oauth_session_commit(
        safeSlicePtr(bytes),
        bytes.len,
        expected.ptr,
        expected.len,
        revision_buffer.ptr,
        revision_buffer.len,
        &revision_len,
    );
    if (status == -2) return error.OAuthSessionRevisionConflict;
    if (status < 0 or revision_len > revision_buffer.len) {
        return error.OAuthSessionStoreUnavailable;
    }
    return alloc.dupe(u8, revision_buffer[0..revision_len]);
}

fn removeSession(_: ?*anyopaque, expected_revision: ?[]const u8) !RemoveOutcome {
    const expected = try encodeExpectedRevision(expected_revision);
    return switch (fx_oauth_session_remove(expected.ptr, expected.len)) {
        0 => .deleted,
        1 => .missing,
        -2 => error.OAuthSessionRevisionConflict,
        else => error.OAuthSessionStoreUnavailable,
    };
}

test "request bounds reject cancellation before touching the JS host" {
    var cancelled = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.Cancelled, checkRequestBounds(.{
        .method = .get,
        .url = "https://vercel.test",
        .cancel_flag = &cancelled,
    }));
}

test "encodeExpectedRevision distinguishes null, empty string, and non-empty revisions" {
    const absent = try encodeExpectedRevision(null);
    try std.testing.expectEqual(@as(i32, -1), absent.len);

    const empty = try encodeExpectedRevision("");
    try std.testing.expectEqual(@as(i32, 0), empty.len);

    const present = try encodeExpectedRevision("rev-42");
    try std.testing.expectEqual(@as(i32, 6), present.len);
    try std.testing.expectEqualStrings("rev-42", present.ptr[0..@intCast(present.len)]);

    const too_long: [max_revision_bytes + 1]u8 = @splat('r');
    try std.testing.expectError(error.OAuthSessionStoreUnavailable, encodeExpectedRevision(&too_long));
}

test "OAuth HTTP request helpers forward DPoP, flags, timeout, and response caps" {
    var buf: [3]Header = undefined;
    const headers = buildOAuthHeaders(&buf, .{
        .method = .post_json,
        .url = "https://issuer.test/token",
        .authorization = "DPoP tok",
        .dpop = "proof-jwt",
    });
    try std.testing.expectEqual(@as(usize, 3), headers.len);
    try std.testing.expectEqualStrings("content-type", headers[0].name);
    try std.testing.expectEqualStrings("authorization", headers[1].name);
    try std.testing.expectEqualStrings("DPoP", headers[2].name);
    try std.testing.expectEqualStrings("proof-jwt", headers[2].value);

    try std.testing.expectEqual(@as(u32, 0), requestFlags(.{ .method = .get, .url = "https://issuer.test" }));
    try std.testing.expectEqual(http_flag_outlives_cancel, requestFlags(.{
        .method = .post_form,
        .url = "https://issuer.test/token",
        .outlives_cancel = true,
    }));

    try std.testing.expectEqual(default_max_response_bytes, effectiveMaxResponseBytes(null));
    try std.testing.expectEqual(@as(usize, 1024), effectiveMaxResponseBytes(1024));
    try std.testing.expectEqual(hard_max_response_bytes, effectiveMaxResponseBytes(16 * 1024 * 1024));

    try std.testing.expectEqual(
        clampTimeoutMs(oauth_transport.default_request_timeout_ms),
        try computeTimeoutMs(null),
    );
    const past = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = .awake,
        .raw = .fromMilliseconds(-10),
    });
    try std.testing.expectError(error.Timeout, computeTimeoutMs(past));

    try std.testing.expectEqual(@as(usize, 12), try mapHttpResponseLength(12, 64));
    try std.testing.expectError(error.OAuthResponseTooLarge, mapHttpResponseLength(-2, 64));
    try std.testing.expectError(error.Timeout, mapHttpResponseLength(-3, 64));
    try std.testing.expectError(error.OAuthRequestFailed, mapHttpResponseLength(-1, 64));
    try std.testing.expectError(error.OAuthRequestFailed, mapHttpResponseLength(65, 64));

    var cancelled = std.atomic.Value(bool).init(true);
    try checkRequestBoundsAfterSend(.{
        .method = .post_form,
        .url = "https://issuer.test/token",
        .cancel_flag = &cancelled,
        .outlives_cancel = true,
    });
    try std.testing.expectError(error.Cancelled, checkRequestBoundsAfterSend(.{
        .method = .post_form,
        .url = "https://issuer.test/token",
        .cancel_flag = &cancelled,
        .outlives_cancel = false,
    }));
}
