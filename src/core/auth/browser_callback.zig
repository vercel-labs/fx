const std = @import("std");
const cold_blob = @import("../shared/cold_blob.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const poll_once = @import("../shared/poll_once.zig");
const signal_storm = @import("../shared/testing_signal_storm.zig");
const secret = @import("secret.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const testing_event = @import("../shared/testing_event.zig");

const Allocator = std.mem.Allocator;

const poll_ms: i32 = 100;
const socket_timeout_seconds: i64 = 30;
const silence_ms: i64 = 250;
const max_accepts_per_poll: usize = 16;

pub const Response = enum {
    ok,
    failed,
    unrelated,
};

pub fn ParseResult(comptime Callback: type) type {
    return union(enum) {
        accepted: Callback,
        unrelated,
        failed: anyerror,
    };
}

pub fn Accepted(comptime Callback: type) type {
    return struct {
        stream: std.Io.net.Stream,
        callback: Callback,
        cors_origin: ?[]const u8 = null,

        pub fn deinit(self: *@This()) void {
            self.stream.close(io_mod.getIo());
            self.* = undefined;
        }

        pub fn respond(self: *@This(), outcome: Response) !void {
            try writeResponse(self.stream, outcome, self.cors_origin);
        }
    };
}

/// Drains the listener's queued connections and returns the first callback the
/// provider accepts, or null when no callback is ready during this poll.
///
/// Browsers may open an idle speculative connection or request unrelated paths
/// before sending the redirect. Those connections must not close the listener
/// or hold the real callback in the accept queue. Provider-specific parsing and
/// error classification stay in the adapter passed by the caller.
pub fn await(
    comptime Callback: type,
    comptime parse: fn (?*anyopaque, Allocator, []const u8) ParseResult(Callback),
    alloc: Allocator,
    listener: *std.Io.net.Server,
    parser_context: ?*anyopaque,
    cancel_flag: *std.atomic.Value(bool),
    allowed_cors_origin: ?[]const u8,
) !?Accepted(Callback) {
    return await_request(Callback, parse, alloc, listener, parser_context, .{ .caller = cancel_flag }, allowed_cors_origin, null);
}

/// Accept a browser form POST from one exact HTTPS bridge origin.
pub fn await_form(
    comptime Callback: type,
    comptime parse: fn (?*anyopaque, Allocator, []const u8) ParseResult(Callback),
    alloc: Allocator,
    listener: *std.Io.net.Server,
    parser_context: ?*anyopaque,
    cancel_flag: ?*const std.atomic.Value(bool),
    origin: []const u8,
) !?Accepted(Callback) {
    return await_request(Callback, parse, alloc, listener, parser_context, .{ .caller = cancel_flag }, null, origin);
}

const Cancellation = struct {
    caller: ?*const std.atomic.Value(bool) = null,

    fn cancelled(self: Cancellation) bool {
        return if (self.caller) |flag| flag.load(.acquire) else false;
    }
};

fn await_request(
    comptime Callback: type,
    comptime parse: fn (?*anyopaque, Allocator, []const u8) ParseResult(Callback),
    alloc: Allocator,
    listener: *std.Io.net.Server,
    parser_context: ?*anyopaque,
    cancel_flag: Cancellation,
    allowed_cors_origin: ?[]const u8,
    form_origin: ?[]const u8,
) !?Accepted(Callback) {
    var accepts: usize = 0;
    while (accepts < max_accepts_per_poll) : (accepts += 1) {
        if (!try listenerReady(listener, cancel_flag)) return null;
        var stream = listener.accept(io_mod.getIo()) catch |err| switch (err) {
            error.ConnectionAborted, error.WouldBlock => continue,
            else => return err,
        };
        var handed_off = false;
        defer if (!handed_off) stream.close(io_mod.getIo());
        setSocketTimeouts(stream.socket.handle);

        const maybe_request = readRequest(alloc, stream, cancel_flag, allowed_cors_origin, form_origin, listener.socket.address.getPort()) catch |err| switch (err) {
            error.Cancelled => return err,
            error.InvalidOAuthCallbackRequest, error.OAuthCallbackRequestTooLarge => {
                writeResponse(stream, .unrelated, null) catch {};
                continue;
            },
            else => return err,
        };
        var request = maybe_request orelse continue;
        defer request.deinit(alloc);
        switch (request.kind) {
            .preflight => {
                writePreflightResponse(stream, allowed_cors_origin.?) catch {};
                continue;
            },
            .unrelated => {
                writeResponse(stream, .unrelated, null) catch {};
                continue;
            },
            .callback => {},
        }

        const parsed = parse(parser_context, alloc, request.target);
        switch (parsed) {
            .accepted => |callback| {
                handed_off = true;
                return .{
                    .stream = stream,
                    .callback = callback,
                    .cors_origin = request.cors_origin,
                };
            },
            .unrelated => {
                writeResponse(stream, .unrelated, request.cors_origin) catch {};
                continue;
            },
            .failed => |err| {
                writeResponse(stream, .failed, request.cors_origin) catch {};
                return err;
            },
        }
    }
    return null;
}

const RequestKind = enum {
    callback,
    preflight,
    unrelated,
};

const Request = struct {
    kind: RequestKind,
    target: []u8,
    cors_origin: ?[]const u8 = null,

    fn deinit(self: *Request, alloc: Allocator) void {
        // The target can hold the authorization code.
        secret.zeroAndFree(alloc, self.target);
        self.* = undefined;
    }
};

fn listenerReady(
    listener: *std.Io.net.Server,
    cancel_flag: Cancellation,
) !bool {
    if (cancel_flag.cancelled()) return error.Cancelled;
    var fds = [_]std.posix.pollfd{.{
        .fd = listener.socket.handle,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    const ready = try std.posix.poll(&fds, poll_ms);
    if (cancel_flag.cancelled()) return error.Cancelled;
    if (ready == 0) return false;
    if ((fds[0].revents & std.posix.POLL.IN) == 0) {
        return error.OAuthCallbackListenerFailed;
    }
    return true;
}

fn requestReadable(
    socket: std.posix.socket_t,
    cancel_flag: Cancellation,
    deadline_ms: i64,
) !bool {
    while (true) {
        if (cancel_flag.cancelled()) return error.Cancelled;
        const remaining_ms = deadline_ms - io_mod.milliTimestamp();
        const wait_ms: i32 = if (remaining_ms <= 0)
            0
        else
            @intCast(@min(remaining_ms, poll_ms));
        var fds = [_]std.posix.pollfd{.{
            .fd = socket,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const outcome = try poll_once.pollOnce(&fds, wait_ms);
        if (cancel_flag.cancelled()) return error.Cancelled;
        switch (outcome) {
            .ready => return true,
            .interrupted => continue,
            .timed_out => if (remaining_ms <= 0) return false,
        }
    }
}

/// Reads one bounded HTTP request, or returns null when the connection remains
/// silent for the speculative-preconnect budget.
fn readRequest(
    alloc: Allocator,
    stream: std.Io.net.Stream,
    cancel_flag: Cancellation,
    allowed_cors_origin: ?[]const u8,
    form_origin: ?[]const u8,
    port: u16,
) !?Request {
    var socket_buffer: [4096]u8 = undefined;
    var request_bytes: [16 * 1024]u8 = undefined;
    return readRequestInto(alloc, stream, &socket_buffer, &request_bytes, cancel_flag, allowed_cors_origin, form_origin, port);
}

fn readRequestInto(
    alloc: Allocator,
    stream: std.Io.net.Stream,
    socket_buffer: []u8,
    request_bytes: []u8,
    cancel_flag: Cancellation,
    allowed_cors_origin: ?[]const u8,
    form_origin: ?[]const u8,
    port: u16,
) !?Request {
    const deadline_ms = io_mod.milliTimestamp() + silence_ms;
    defer std.crypto.secureZero(u8, socket_buffer);
    defer std.crypto.secureZero(u8, request_bytes);
    var reader = stream.reader(io_mod.getIo(), socket_buffer);
    var request_len: usize = 0;
    var found_terminator = false;
    while (request_len < request_bytes.len) {
        if (reader.interface.bufferedLen() == 0 and
            !try requestReadable(stream.socket.handle, cancel_flag, deadline_ms))
        {
            return null;
        }
        request_bytes[request_len] = reader.interface.takeByte() catch |err| switch (err) {
            error.EndOfStream => return if (request_len == 0)
                null
            else
                error.InvalidOAuthCallbackRequest,
            error.ReadFailed => switch (reader.err orelse return error.ReadFailed) {
                error.ConnectionResetByPeer => return null,
                else => |read_err| return read_err,
            },
        };
        request_len += 1;
        if (std.mem.endsWith(u8, request_bytes[0..request_len], "\r\n\r\n")) {
            found_terminator = true;
            break;
        }
    }
    if (!found_terminator) return error.OAuthCallbackRequestTooLarge;
    const line_end = std.mem.find(u8, request_bytes[0..request_len], "\r\n") orelse
        return error.InvalidOAuthCallbackRequest;
    const request_line = request_bytes[0..line_end];
    const method_end = std.mem.findScalar(u8, request_line, ' ') orelse
        return error.InvalidOAuthCallbackRequest;
    const target_start = method_end + 1;
    const target_end = std.mem.findScalarPos(u8, request_line, target_start, ' ') orelse
        return error.InvalidOAuthCallbackRequest;
    const method = request_line[0..method_end];
    const target = request_line[target_start..target_end];
    const raw_headers = request_bytes[line_end + 2 .. request_len];
    const origin = unique_header(raw_headers, "origin");
    if (origin == null and requestHeaderValue(raw_headers, "origin") != null) return error.InvalidOAuthCallbackRequest;
    if (form_origin) |required_origin| {
        var host_buf: [32]u8 = undefined;
        const expected_host = try std.mem.print(&host_buf, "127.0.0.1:{d}", .{port});
        const headers = request_bytes[line_end + 2 .. request_len];
        const content_type = unique_header(headers, "content-type") orelse return error.InvalidOAuthCallbackRequest;
        const host_header = unique_header(headers, "host") orelse return error.InvalidOAuthCallbackRequest;
        const form_request_origin = unique_header(headers, "origin") orelse return error.InvalidOAuthCallbackRequest;
        if (!std.mem.eql(u8, method, "POST") or !std.mem.eql(u8, target, "/slack/oauth/callback") or
            !std.mem.eql(u8, form_request_origin, required_origin) or !std.mem.eql(u8, host_header, expected_host) or
            !std.mem.eql(u8, std.mem.trim(u8, std.mem.sliceTo(content_type, ';'), " "), "application/x-www-form-urlencoded") or
            requestHeaderValue(headers, "transfer-encoding") != null) return error.InvalidOAuthCallbackRequest;
        const length_header = unique_header(headers, "content-length") orelse return error.InvalidOAuthCallbackRequest;
        const length = std.fmt.parseInt(usize, length_header, 10) catch return error.InvalidOAuthCallbackRequest;
        if (length == 0 or length > 8192) return error.OAuthCallbackRequestTooLarge;
        const body = try alloc.alloc(u8, length);
        // The body holds the authorization code.
        defer secret.zeroAndFree(alloc, body);
        for (body) |*byte| {
            if (reader.interface.bufferedLen() == 0 and !try requestReadable(stream.socket.handle, cancel_flag, deadline_ms)) return null;
            byte.* = reader.interface.takeByte() catch return error.InvalidOAuthCallbackRequest;
        }
        return .{ .kind = .callback, .target = try alloc.dupe(u8, body) };
    }
    const cors_origin = allowed_cors_origin orelse {
        if (!std.mem.eql(u8, method, "GET")) return error.InvalidOAuthCallbackRequest;
        return .{
            .kind = .callback,
            .target = try alloc.dupe(u8, target),
        };
    };
    const origin_allowed = if (origin) |value| std.mem.eql(u8, value, cors_origin) else false;

    if (std.mem.eql(u8, method, "OPTIONS")) {
        const requested_method = requestHeaderValue(
            request_bytes[line_end + 2 .. request_len],
            "access-control-request-method",
        );
        const callback_path = std.mem.eql(u8, target, "/callback") or
            std.mem.startsWith(u8, target, "/callback?");
        const valid = origin_allowed and
            requested_method != null and
            std.ascii.eqlIgnoreCase(requested_method.?, "GET") and
            callback_path;
        return .{
            .kind = if (valid) .preflight else .unrelated,
            .target = try alloc.dupe(u8, target),
        };
    }
    if (!std.mem.eql(u8, method, "GET")) return error.InvalidOAuthCallbackRequest;
    return .{
        .kind = if (origin == null or origin_allowed) .callback else .unrelated,
        .target = try alloc.dupe(u8, target),
        .cors_origin = if (origin_allowed) cors_origin else null,
    };
}

fn unique_header(headers: []const u8, name: []const u8) ?[]const u8 {
    var result: ?[]const u8 = null;
    var lines = std.mem.splitSequence(u8, headers, "\r\n");
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(line[0..colon], name)) continue;
        if (result != null) return null;
        result = std.mem.trim(u8, line[colon + 1 ..], " \t");
    }
    return result;
}

fn requestHeaderValue(headers: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, headers, "\r\n");
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(line[0..colon], name)) continue;
        return std.mem.trim(u8, line[colon + 1 ..], " \t");
    }
    return null;
}

const callback_icon_svg_prefix = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 180 180\">";
const callback_svg_suffix = "</svg>";
const callback_icon_raw_len = callback_icon_svg_prefix.len + cold_blob.browser_callback_logo_len + callback_svg_suffix.len;
const callback_icon_b64_len = std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=').calcSize(callback_icon_raw_len);

fn logoShapes() []const u8 {
    return cold_blob.browser_callback.slice(0);
}

fn callbackPageTemplate() []const u8 {
    return cold_blob.browser_callback.slice(1);
}

fn encodeCallbackIcon(out: *[callback_icon_b64_len]u8) []const u8 {
    const logo = logoShapes();
    var raw: [callback_icon_raw_len]u8 = undefined;
    @memcpy(raw[0..callback_icon_svg_prefix.len], callback_icon_svg_prefix);
    @memcpy(raw[callback_icon_svg_prefix.len..][0..logo.len], logo);
    @memcpy(raw[callback_icon_svg_prefix.len + logo.len ..], callback_svg_suffix);
    const encoder = std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=');
    return encoder.encode(out, &raw);
}

fn writeCallbackPageBody(
    w: *std.Io.Writer,
    tmpl: []const u8,
    icon: []const u8,
    logo: []const u8,
    title: []const u8,
    detail: []const u8,
) !void {
    const slots = [_]struct { marker: []const u8, value: []const u8 }{
        .{ .marker = "@@ICON@@", .value = icon },
        .{ .marker = "@@LOGO@@", .value = logo },
        .{ .marker = "@@TITLE@@", .value = title },
        .{ .marker = "@@DETAIL@@", .value = detail },
    };
    var rest = tmpl;
    for (slots) |slot| {
        const at = std.mem.find(u8, rest, slot.marker) orelse unreachable;
        try w.writeAll(rest[0..at]);
        try w.writeAll(slot.value);
        rest = rest[at + slot.marker.len ..];
    }
    try w.writeAll(rest);
}

fn writeResponse(stream: std.Io.net.Stream, outcome: Response, cors_origin: ?[]const u8) !void {
    const status: []const u8 = switch (outcome) {
        .ok => "200 OK",
        .failed => "400 Bad Request",
        .unrelated => "404 Not Found",
    };
    var buffer: [4096]u8 = undefined;
    var writer = stream.writer(io_mod.getIo(), &buffer);
    try writer.interface.print("HTTP/1.1 {s}\r\n", .{status});
    if (cors_origin) |origin| {
        try writer.interface.print("Access-Control-Allow-Origin: {s}\r\nVary: Origin\r\n", .{origin});
    }
    const headers =
        "Cache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nContent-Security-Policy: default-src 'none'; img-src data:; style-src 'unsafe-inline'; frame-ancestors 'none'\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n";
    if (outcome == .unrelated) {
        const body = "<!doctype html><title>Not found</title>Not found.";
        try writer.interface.print(headers ++ "{s}", .{ body.len, body });
    } else {
        const title: []const u8 = if (outcome == .ok) "Authorization complete" else "Authorization failed";
        const detail: []const u8 = if (outcome == .ok) "You can close this tab and return to fx." else "Return to fx for details.";
        const logo = logoShapes();
        const tmpl = callbackPageTemplate();
        var icon_buf: [callback_icon_b64_len]u8 = undefined;
        const icon = encodeCallbackIcon(&icon_buf);
        const markers_len = "@@ICON@@".len + "@@LOGO@@".len + "@@TITLE@@".len + "@@DETAIL@@".len;
        const body_len = tmpl.len - markers_len + icon.len + logo.len + title.len + detail.len;
        try writer.interface.print(headers, .{body_len});
        try writeCallbackPageBody(&writer.interface, tmpl, icon, logo, title, detail);
    }
    try writer.interface.flush();
}

fn writePreflightResponse(stream: std.Io.net.Stream, origin: []const u8) !void {
    var buffer: [1024]u8 = undefined;
    var writer = stream.writer(io_mod.getIo(), &buffer);
    try writer.interface.print(
        "HTTP/1.1 204 No Content\r\n" ++
            "Access-Control-Allow-Origin: {s}\r\n" ++
            "Access-Control-Allow-Methods: GET\r\n",
        .{origin},
    );
    try writer.interface.writeAll(
        "Access-Control-Allow-Private-Network: true\r\n" ++
            "Vary: Origin, Access-Control-Request-Method, Access-Control-Request-Private-Network\r\n" ++
            "Content-Length: 0\r\nConnection: close\r\n\r\n",
    );
    try writer.interface.flush();
}

fn setSocketTimeouts(socket: std.posix.socket_t) void {
    const timeout = std.posix.timeval{ .sec = socket_timeout_seconds, .usec = 0 };
    const receive_rc = std.c.setsockopt(
        socket,
        std.c.SOL.SOCKET,
        std.c.SO.RCVTIMEO,
        &timeout,
        @sizeOf(std.posix.timeval),
    );
    if (receive_rc != 0) {
        const err = std.posix.errno(receive_rc);
        debug_trace.logf("auth", "OAuth callback receive timeout setup failed errno={s}", .{std.enums.tagName(std.posix.E, err) orelse "UNKNOWN"});
    }
    const send_rc = std.c.setsockopt(
        socket,
        std.c.SOL.SOCKET,
        std.c.SO.SNDTIMEO,
        &timeout,
        @sizeOf(std.posix.timeval),
    );
    if (send_rc != 0) {
        const err = std.posix.errno(send_rc);
        debug_trace.logf("auth", "OAuth callback send timeout setup failed errno={s}", .{std.enums.tagName(std.posix.E, err) orelse "UNKNOWN"});
    }
}

test "callback tab icon decodes to the fx logo" {
    var icon_buf: [callback_icon_b64_len]u8 = undefined;
    const encoded = encodeCallbackIcon(&icon_buf);
    const decoder = std.base64.standard.Decoder;
    var svg: [4096]u8 = undefined;
    const len = try decoder.calcSizeForSlice(encoded);
    try decoder.decode(svg[0..len], encoded);
    try std.testing.expect(std.mem.startsWith(u8, svg[0..len], "<svg xmlns=\"http://www.w3.org/2000/svg\""));
    try std.testing.expect(std.mem.find(u8, svg[0..len], logoShapes()) != null);
}

test "browser callback page templates inflate byte for byte with pinned SHA-256" {
    const Sha256 = std.crypto.hash.sha2.Sha256;
    const logo = logoShapes();
    const tmpl = callbackPageTemplate();
    try std.testing.expectEqualStrings(@embedFile("callback_logo_shapes.txt"), logo);
    try std.testing.expectEqualStrings(@embedFile("callback_page_template.txt"), tmpl);

    var logo_digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(logo, &logo_digest, .{});
    const expected_logo = [Sha256.digest_length]u8{
        0x1b, 0x68, 0xba, 0x45, 0x6f, 0x8a, 0xf9, 0x14,
        0xf2, 0x3e, 0xb2, 0xdb, 0xfa, 0x9a, 0xcd, 0x84,
        0x1a, 0x83, 0xe4, 0xdd, 0x75, 0xf2, 0xb9, 0xb0,
        0x96, 0x09, 0x41, 0xaf, 0x78, 0xac, 0x39, 0x9f,
    };
    try std.testing.expectEqualSlices(u8, &expected_logo, &logo_digest);

    var page_digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(tmpl, &page_digest, .{});
    const expected_page = [Sha256.digest_length]u8{
        0xda, 0x2c, 0xb8, 0x9e, 0x08, 0x90, 0xd7, 0xf8,
        0x06, 0x73, 0x81, 0x53, 0xd1, 0x01, 0x44, 0xf9,
        0x7f, 0x32, 0xfe, 0x5e, 0xd8, 0x67, 0xab, 0xac,
        0x34, 0x0c, 0x36, 0xfa, 0x07, 0xbe, 0xc4, 0x69,
    };
    try std.testing.expectEqualSlices(u8, &expected_page, &page_digest);

    // Also verify writeCallbackPageBody matches exact Content-Length calculation.
    var icon_buf: [callback_icon_b64_len]u8 = undefined;
    const icon = encodeCallbackIcon(&icon_buf);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const title = "Authorization complete";
    const detail = "You can close this tab and return to fx.";
    try writeCallbackPageBody(&out.writer, tmpl, icon, logo, title, detail);
    const markers_len = "@@ICON@@".len + "@@LOGO@@".len + "@@TITLE@@".len + "@@DETAIL@@".len;
    try std.testing.expectEqual(tmpl.len - markers_len + icon.len + logo.len + title.len + detail.len, out.written().len);
    try std.testing.expect(std.mem.startsWith(u8, out.written(), "<!doctype html><html lang=\"en\">"));
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "Vercel Labs</a></footer></body></html>"));
}

fn bindTestListener() !std.Io.net.Server {
    var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    return address.listen(io_mod.getIo(), .{ .reuse_address = true });
}

const TestCallback = struct {
    code: []const u8,
};

fn parseTestCallback(
    _: ?*anyopaque,
    _: Allocator,
    target: []const u8,
) ParseResult(TestCallback) {
    if (std.mem.eql(u8, target, "/callback?code=granted")) {
        return .{ .accepted = .{ .code = "granted" } };
    }
    return .unrelated;
}

const CallbackProbe = struct {
    port: u16,
    requests: []const []const u8,

    fn run(self: CallbackProbe) void {
        const io = io_mod.getIo();
        for (self.requests) |request| {
            var address = std.Io.net.IpAddress.parse("127.0.0.1", self.port) catch return;
            var stream = address.connect(io, .{ .mode = .stream }) catch return;
            defer stream.close(io);
            if (request.len == 0) continue;
            var buffer: [512]u8 = undefined;
            var writer = stream.writer(io, &buffer);
            writer.interface.writeAll(request) catch return;
            writer.interface.flush() catch return;
            var read_buffer: [512]u8 = undefined;
            var reader = stream.reader(io, &read_buffer);
            _ = reader.interface.discardRemaining() catch {};
        }
    }
};

const ResetPreconnectProbe = struct {
    port: u16,
    request: []const u8,
    hold_ms: u64,
    connected: std.Io.Event = .unset,
    failed: std.atomic.Value(bool) = .init(false),

    fn run(self: *ResetPreconnectProbe) void {
        const io = io_mod.getIo();
        var address = std.Io.net.IpAddress.parse("127.0.0.1", self.port) catch
            return self.finish(true);
        {
            var reset_stream = address.connect(io, .{ .mode = .stream }) catch
                return self.finish(true);
            defer reset_stream.close(io);
            const reset_on_close: std.posix.linger = .{
                .onoff = 1,
                .linger = 0,
            };
            std.posix.setsockopt(
                reset_stream.socket.handle,
                std.posix.SOL.SOCKET,
                std.posix.SO.LINGER,
                std.mem.asBytes(&reset_on_close),
            ) catch return self.finish(true);
            self.finish(false);
            io_mod.sleep(self.hold_ms * std.time.ns_per_ms);
        }

        var stream = address.connect(io, .{ .mode = .stream }) catch return;
        defer stream.close(io);
        var buffer: [512]u8 = undefined;
        var writer = stream.writer(io, &buffer);
        writer.interface.writeAll(self.request) catch return;
        writer.interface.flush() catch return;
    }

    fn finish(self: *ResetPreconnectProbe, failed: bool) void {
        self.failed.store(failed, .release);
        self.connected.set(io_mod.getIo());
    }

    fn waitUntilConnected(self: *ResetPreconnectProbe) !void {
        try std.testing.expect(testing_event.setInTime(&self.connected));
        try std.testing.expect(!self.failed.load(.acquire));
    }
};

const HeldPreconnectProbe = struct {
    port: u16,
    request: []const u8 = "",
    delivered: std.Io.Event = .unset,
    release: std.Io.Event = .unset,
    failed: std.atomic.Value(bool) = .init(false),

    fn run(self: *HeldPreconnectProbe) void {
        const io = io_mod.getIo();
        var address = std.Io.net.IpAddress.parse("127.0.0.1", self.port) catch
            return self.finish(true);
        var idle = address.connect(io, .{ .mode = .stream }) catch
            return self.finish(true);
        defer idle.close(io);
        if (self.request.len == 0) {
            self.finish(false);
            return self.wait();
        }
        var stream = address.connect(io, .{ .mode = .stream }) catch
            return self.finish(true);
        defer stream.close(io);
        var buffer: [512]u8 = undefined;
        var writer = stream.writer(io, &buffer);
        writer.interface.writeAll(self.request) catch return self.finish(true);
        writer.interface.flush() catch return self.finish(true);
        self.finish(false);
        self.wait();
    }

    fn finish(self: *HeldPreconnectProbe, failed: bool) void {
        self.failed.store(failed, .release);
        self.delivered.set(io_mod.getIo());
    }

    fn wait(self: *HeldPreconnectProbe) void {
        self.release.waitUncancelable(io_mod.getIo());
    }

    fn waitUntilDelivered(self: *HeldPreconnectProbe) !void {
        try std.testing.expect(testing_event.setInTime(&self.delivered));
        try std.testing.expect(!self.failed.load(.acquire));
    }
};

test "an idle callback connection keeps its deadline while signals interrupt the wait" {
    var handles: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &handles) != 0) return error.SocketPairFailed;
    defer for (handles) |fd| {
        _ = std.c.close(fd);
    };
    var cancel_flag = std.atomic.Value(bool).init(false);

    var storm: signal_storm.Storm = .{};
    try storm.start();
    defer storm.stop();
    const started_ms = io_mod.milliTimestamp();
    try std.testing.expect(!try requestReadable(handles[0], .{ .caller = &cancel_flag }, started_ms + 300));
    const elapsed_ms = io_mod.milliTimestamp() - started_ms;
    std.testing.expect(elapsed_ms < 1_000) catch |err| {
        std.debug.print("the request wait took {d} ms against its 300 ms deadline\n", .{elapsed_ms});
        return err;
    };
}

test "browser callback outruns an idle preconnect held open" {
    var listener = try bindTestListener();
    defer listener.deinit(io_mod.getIo());

    var probe = HeldPreconnectProbe{
        .port = listener.socket.address.getPort(),
        .request = "GET /callback?code=granted HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
    };
    const thread = try std.Thread.spawn(.{}, HeldPreconnectProbe.run, .{&probe});
    defer thread.join();
    defer probe.release.set(io_mod.getIo());
    try probe.waitUntilDelivered();

    var cancel_flag = std.atomic.Value(bool).init(false);
    const started_ms = io_mod.milliTimestamp();
    var accepted = (try await(
        TestCallback,
        parseTestCallback,
        std.testing.allocator,
        &listener,
        null,
        &cancel_flag,
        null,
    )) orelse return error.CallbackNeverArrived;
    defer accepted.deinit();
    try std.testing.expectEqualStrings("granted", accepted.callback.code);
    try std.testing.expect(io_mod.milliTimestamp() - started_ms < 1_000);
}

test "browser callback cancels while an idle preconnect is open" {
    var listener = try bindTestListener();
    defer listener.deinit(io_mod.getIo());

    var probe = HeldPreconnectProbe{ .port = listener.socket.address.getPort() };
    const thread = try std.Thread.spawn(.{}, HeldPreconnectProbe.run, .{&probe});
    defer thread.join();
    defer probe.release.set(io_mod.getIo());
    try probe.waitUntilDelivered();

    var cancel_flag = std.atomic.Value(bool).init(false);
    const Flip = struct {
        fn run(flag: *std.atomic.Value(bool)) void {
            io_mod.sleep(20 * std.time.ns_per_ms);
            flag.store(true, .seq_cst);
        }
    };
    const flip = try std.Thread.spawn(.{}, Flip.run, .{&cancel_flag});
    defer flip.join();

    const started_ms = io_mod.milliTimestamp();
    try std.testing.expectError(
        error.Cancelled,
        await(
            TestCallback,
            parseTestCallback,
            std.testing.allocator,
            &listener,
            null,
            &cancel_flag,
            null,
        ),
    );
    try std.testing.expect(io_mod.milliTimestamp() - started_ms < 1_000);
}

test "browser callback survives unrelated requests before the redirect" {
    var listener = try bindTestListener();
    var listener_open = true;
    defer if (listener_open) listener.deinit(io_mod.getIo());
    const port = listener.socket.address.getPort();

    const requests = [_][]const u8{
        "",
        "GET /favicon.ico HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
        "GET /unrelated?code=nope HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
        "GET /callback?code=granted HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
    };
    const probe = CallbackProbe{ .port = port, .requests = &requests };
    const thread = try std.Thread.spawn(.{}, CallbackProbe.run, .{probe});
    // A probe that connects after `await` gave up waits for an answer
    // forever. Closing the listener first refuses or resets that connection,
    // so the join ends.
    defer {
        listener.deinit(io_mod.getIo());
        listener_open = false;
        thread.join();
    }

    var cancel_flag = std.atomic.Value(bool).init(false);
    var accepted = (try await(
        TestCallback,
        parseTestCallback,
        std.testing.allocator,
        &listener,
        null,
        &cancel_flag,
        null,
    )) orelse return error.CallbackNeverArrived;
    defer accepted.deinit();
    try accepted.respond(.ok);
    try std.testing.expectEqualStrings("granted", accepted.callback.code);
}

fn expectResetPreconnectSurvives(hold_ms: u64) !void {
    var listener = try bindTestListener();
    defer listener.deinit(io_mod.getIo());

    var probe = ResetPreconnectProbe{
        .port = listener.socket.address.getPort(),
        .request = "GET /callback?code=granted HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
        .hold_ms = hold_ms,
    };
    const thread = try std.Thread.spawn(.{}, ResetPreconnectProbe.run, .{&probe});
    defer thread.join();
    try probe.waitUntilConnected();

    var cancel_flag = std.atomic.Value(bool).init(false);
    var accepted = (try await(
        TestCallback,
        parseTestCallback,
        std.testing.allocator,
        &listener,
        null,
        &cancel_flag,
        null,
    )) orelse return error.CallbackNeverArrived;
    defer accepted.deinit();
    try std.testing.expectEqualStrings("granted", accepted.callback.code);
}

test "browser callback survives a reset preconnect before the redirect" {
    try expectResetPreconnectSurvives(100);
}

test "browser callback survives a reset queued before accept" {
    try expectResetPreconnectSurvives(0);
}

const CorsCallbackProbe = struct {
    port: u16,
    preflight_response: [1024]u8 = undefined,
    preflight_len: usize = 0,
    callback_response: [16384]u8 = undefined,
    callback_len: usize = 0,
    failed: bool = false,

    fn run(self: *CorsCallbackProbe) void {
        self.preflight_len = self.exchange(
            "OPTIONS /callback HTTP/1.1\r\n" ++
                "Host: 127.0.0.1\r\n" ++
                "Origin: https://accounts.x.ai\r\n" ++
                "Access-Control-Request-Method: GET\r\n" ++
                "Access-Control-Request-Private-Network: true\r\n\r\n",
            &self.preflight_response,
        ) orelse return self.markFailed();
        self.callback_len = self.exchange(
            "GET /callback?code=granted HTTP/1.1\r\n" ++
                "Host: 127.0.0.1\r\n" ++
                "Origin: https://accounts.x.ai\r\n\r\n",
            &self.callback_response,
        ) orelse return self.markFailed();
    }

    fn exchange(self: *CorsCallbackProbe, request: []const u8, response: []u8) ?usize {
        const io = io_mod.getIo();
        var address = std.Io.net.IpAddress.parse("127.0.0.1", self.port) catch return null;
        var stream = address.connect(io, .{ .mode = .stream }) catch return null;
        defer stream.close(io);
        var write_buffer: [1024]u8 = undefined;
        var writer = stream.writer(io, &write_buffer);
        writer.interface.writeAll(request) catch return null;
        writer.interface.flush() catch return null;

        var read_buffer: [1024]u8 = undefined;
        var reader = stream.reader(io, &read_buffer);
        // `readSliceShort` reads until `response` is full or the stream ends.
        return reader.interface.readSliceShort(response) catch return null;
    }

    fn markFailed(self: *CorsCallbackProbe) void {
        self.failed = true;
    }
};

test "browser callback permits the xAI CORS private-network preflight" {
    var listener = try bindTestListener();
    var listener_open = true;
    defer if (listener_open) listener.deinit(io_mod.getIo());

    var probe = CorsCallbackProbe{ .port = listener.socket.address.getPort() };
    // The probe's thread ends with this block, so the checks below read
    // what it wrote only after it is gone, and an early return never leaves
    // it running with a pointer to `probe`.
    {
        const thread = try std.Thread.spawn(.{}, CorsCallbackProbe.run, .{&probe});
        // A probe that connects after `await` gave up waits for an answer
        // forever. Closing the listener first refuses or resets that
        // connection, so the join ends.
        defer {
            listener.deinit(io_mod.getIo());
            listener_open = false;
            thread.join();
        }

        var cancel_flag = std.atomic.Value(bool).init(false);
        var accepted = (try await(
            TestCallback,
            parseTestCallback,
            std.testing.allocator,
            &listener,
            null,
            &cancel_flag,
            "https://accounts.x.ai",
        )) orelse return error.CallbackNeverArrived;
        defer accepted.deinit();
        try accepted.respond(.ok);
    }

    try std.testing.expect(!probe.failed);
    const preflight = probe.preflight_response[0..probe.preflight_len];
    try std.testing.expect(std.mem.startsWith(u8, preflight, "HTTP/1.1 204 No Content\r\n"));
    try std.testing.expect(std.mem.find(u8, preflight, "Access-Control-Allow-Origin: https://accounts.x.ai\r\n") != null);
    try std.testing.expect(std.mem.find(u8, preflight, "Access-Control-Allow-Methods: GET\r\n") != null);
    try std.testing.expect(std.mem.find(u8, preflight, "Access-Control-Allow-Private-Network: true\r\n") != null);
    const callback = probe.callback_response[0..probe.callback_len];
    try std.testing.expect(std.mem.startsWith(u8, callback, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.find(u8, callback, "Access-Control-Allow-Origin: https://accounts.x.ai\r\n") != null);
    try std.testing.expect(std.mem.find(u8, callback, "Content-Type: text/html; charset=utf-8\r\n") != null);
    try std.testing.expect(std.mem.find(u8, callback, "<h1>Authorization complete</h1>") != null);
    try std.testing.expect(std.mem.find(u8, callback, "background:#000") != null);
    try std.testing.expect(std.mem.find(u8, callback, "Content-Security-Policy: default-src 'none'; img-src data:;") != null);
    try std.testing.expect(std.mem.find(u8, callback, "<link rel=\"icon\" href=\"data:image/svg+xml;base64,") != null);
    try std.testing.expect(std.mem.find(u8, callback, "<svg class=\"brand\"") != null);
    try std.testing.expect(std.mem.find(u8, callback, "</p></main><footer>") != null);
    try std.testing.expect(std.mem.endsWith(u8, callback, "<a href=\"https://vercel.com/labs\">Vercel Labs</a></footer></body></html>"));
}

test "a callback request gives its target back without the authorization code" {
    // Safe build modes overwrite every freed block, so this test tells a wipe
    // from that overwrite only in ReleaseFast and ReleaseSmall builds.
    var scan: testing_allocator.ReleaseScan = .{ .needle = "AUTH_CODE_MARK" };
    const alloc = scan.allocator();
    var request: Request = .{
        .kind = .callback,
        .target = try alloc.dupe(u8, "/callback?code=AUTH_CODE_MARK&state=s"),
    };
    request.deinit(alloc);
    try scan.expectWiped();
}

test "a form callback gives back no block that still holds the authorization code" {
    // Safe build modes overwrite every block `free` gives back, so the request
    // body's wipe shows only in ReleaseFast and ReleaseSmall builds. The
    // decoded code shrinks by realloc, which shows in every mode.
    const oauth = @import("oauth.zig");
    var listener = try bindTestListener();
    var listener_open = true;
    defer if (listener_open) listener.deinit(io_mod.getIo());
    const port = listener.socket.address.getPort();
    const origin = "https://fx.sh";
    const body = "state=S1&code=AUTH_CODE_MARK%2Bplus";
    var request_buf: [512]u8 = undefined;
    const request = try std.mem.print(&request_buf, "POST /slack/oauth/callback HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nOrigin: {s}\r\n" ++
        "Content-Type: application/x-www-form-urlencoded\r\nContent-Length: {d}\r\n\r\n{s}", .{ port, origin, body.len, body });
    const requests = [_][]const u8{request};
    const probe = CallbackProbe{ .port = port, .requests = &requests };
    const thread = try std.Thread.spawn(.{}, CallbackProbe.run, .{probe});
    // A probe that connects after `await_form` gave up waits for an answer
    // forever. Closing the listener first refuses or resets that connection,
    // so the join ends.
    defer {
        listener.deinit(io_mod.getIo());
        listener_open = false;
        thread.join();
    }

    var scan: testing_allocator.ReleaseScan = .{ .needle = "AUTH_CODE_MARK" };
    const alloc = scan.allocator();
    var context: oauth.FormCallbackContext = .{
        .expected_state = "S1",
        .invalid_error = error.InvalidTestFormCallback,
        .max_value_bytes = 256,
    };
    {
        var accepted = (try await_form(oauth.FormCallback, oauth.parseFormCallback, alloc, &listener, &context, null, origin)) orelse
            return error.CallbackNeverArrived;
        defer accepted.deinit();
        defer accepted.callback.deinit(alloc);
        try accepted.respond(.ok);
        try std.testing.expectEqualStrings("AUTH_CODE_MARK+plus", accepted.callback.code.?);
    }
    try scan.expectWiped();
}

fn testReadRawRequest(
    alloc: Allocator,
    raw: []const u8,
    allowed_cors_origin: ?[]const u8,
    form_origin: ?[]const u8,
) !?Request {
    const io = io_mod.getIo();
    var listener = try bindTestListener();
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    var address = try std.Io.net.IpAddress.parse("127.0.0.1", port);
    var client = try address.connect(io, .{ .mode = .stream });
    {
        defer client.close(io);
        var write_buf: [512]u8 = undefined;
        var writer = client.writer(io, &write_buf);
        try writer.interface.writeAll(raw);
        try writer.interface.flush();
    }

    var server = try listener.accept(io);
    defer server.close(io);
    var cancel_flag = std.atomic.Value(bool).init(false);
    return readRequest(alloc, server, .{ .caller = &cancel_flag }, allowed_cors_origin, form_origin, port);
}

test "browser callback rejects duplicate Origin headers and keeps single or omitted" {
    const alloc = std.testing.allocator;
    const allowed = "https://accounts.x.ai";

    const rejected_cors = [_][]const u8{
        "GET /callback?code=ok HTTP/1.1\r\nHost: 127.0.0.1\r\nOrigin: https://accounts.x.ai\r\nOrigin: https://other.example\r\n\r\n",
        "GET /callback?code=ok HTTP/1.1\r\nHost: 127.0.0.1\r\nOrigin: https://accounts.x.ai\r\norigin: https://accounts.x.ai\r\n\r\n",
        "OPTIONS /callback HTTP/1.1\r\nHost: 127.0.0.1\r\nOrigin: https://accounts.x.ai\r\nOrigin: https://other.example\r\nAccess-Control-Request-Method: GET\r\n\r\n",
    };
    for (rejected_cors) |raw| {
        const res = testReadRawRequest(alloc, raw, allowed, null);
        if (res) |maybe| {
            if (maybe) |req| {
                var owned = req;
                owned.deinit(alloc);
            }
            return error.TestExpectedError;
        } else |err| try std.testing.expectEqual(error.InvalidOAuthCallbackRequest, err);
    }
    const plain_res = testReadRawRequest(alloc, rejected_cors[0], null, null);
    if (plain_res) |maybe| {
        if (maybe) |req| {
            var owned = req;
            owned.deinit(alloc);
        }
        return error.TestExpectedError;
    } else |err| try std.testing.expectEqual(error.InvalidOAuthCallbackRequest, err);

    var form_sock: [512]u8 = undefined;
    var form_req_buf: [512]u8 = undefined;
    try std.testing.expectError(
        error.InvalidOAuthCallbackRequest,
        testReadRawRequestInto(
            alloc,
            "POST /slack/oauth/callback HTTP/1.1\r\nHost: 127.0.0.1:@@PORT@@\r\nOrigin: https://fx.sh\r\nOrigin: https://other.example\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: 16\r\n\r\nstate=S1&code=ok",
            &form_sock,
            &form_req_buf,
            null,
            "https://fx.sh",
        ),
    );

    var valid_cors = (try testReadRawRequest(
        alloc,
        "GET /callback?code=ok HTTP/1.1\r\nHost: 127.0.0.1\r\nOrigin: https://accounts.x.ai\r\n\r\n",
        allowed,
        null,
    )).?;
    defer valid_cors.deinit(alloc);
    try std.testing.expectEqual(RequestKind.callback, valid_cors.kind);
    try std.testing.expectEqualStrings(allowed, valid_cors.cors_origin.?);

    var other_cors = (try testReadRawRequest(
        alloc,
        "GET /callback?code=ok HTTP/1.1\r\nHost: 127.0.0.1\r\nOrigin: https://other.example\r\n\r\n",
        allowed,
        null,
    )).?;
    defer other_cors.deinit(alloc);
    try std.testing.expectEqual(RequestKind.unrelated, other_cors.kind);
    try std.testing.expect(other_cors.cors_origin == null);

    var empty_origin = (try testReadRawRequest(
        alloc,
        "GET /callback?code=ok HTTP/1.1\r\nHost: 127.0.0.1\r\nOrigin:\r\n\r\n",
        allowed,
        null,
    )).?;
    defer empty_origin.deinit(alloc);
    try std.testing.expectEqual(RequestKind.unrelated, empty_origin.kind);
    try std.testing.expect(empty_origin.cors_origin == null);

    var omitted_cors = (try testReadRawRequest(
        alloc,
        "GET /callback?code=ok HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
        allowed,
        null,
    )).?;
    defer omitted_cors.deinit(alloc);
    try std.testing.expectEqual(RequestKind.callback, omitted_cors.kind);
    try std.testing.expect(omitted_cors.cors_origin == null);

    var omitted_plain = (try testReadRawRequest(
        alloc,
        "GET /callback?code=ok HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
        null,
        null,
    )).?;
    defer omitted_plain.deinit(alloc);
    try std.testing.expectEqual(RequestKind.callback, omitted_plain.kind);
    try std.testing.expect(omitted_plain.cors_origin == null);
}

test "unique_header ignores header-like lines after the blank line" {
    try std.testing.expect(unique_header("Host: 127.0.0.1\r\n\r\nOrigin: https://other.example\r\n", "origin") == null);
    try std.testing.expectEqualStrings(
        "127.0.0.1",
        unique_header("Host: 127.0.0.1\r\n\r\nHost: 127.0.0.2\r\n", "host").?,
    );
    try std.testing.expectEqualStrings(
        "https://accounts.x.ai",
        unique_header("Origin: https://accounts.x.ai\r\n\r\nOrigin: https://other.example\r\n", "origin").?,
    );
    try std.testing.expect(unique_header("\r\nOrigin: https://other.example\r\n", "origin") == null);
    try std.testing.expect(unique_header("Origin: https://a.example\r\norigin: https://b.example\r\n\r\n", "origin") == null);
}

test "fuzz browser callback unique_header over random headers and bodies" {
    const names = [_][]const u8{ "Origin", "origin", "ORIGIN", "Host", "host", "Content-Length", "X-Other" };
    const values = [_][]const u8{ "", " ", "https://a.example", "  https://b.example\t", "127.0.0.1:8080", "42", "a:b:c" };
    var prng: std.Random.DefaultPrng = .init(0x2026_1230_9a7b_4c11);
    const rand = prng.random();
    var buf: [2048]u8 = undefined;

    for (0..2000) |_| {
        var len: usize = 0;
        const header_lines = rand.intRangeAtMost(usize, 0, 8);
        var expected_count: usize = 0;
        var expected_first: ?[]const u8 = null;

        for (0..header_lines) |_| {
            if (rand.uintLessThan(u8, 6) == 0) {
                const raw_line = "malformed-line-without-colon";
                @memcpy(buf[len..][0..raw_line.len], raw_line);
                len += raw_line.len;
            } else {
                const name = names[rand.uintLessThan(usize, names.len)];
                const value = values[rand.uintLessThan(usize, values.len)];
                const written = try std.mem.print(buf[len..], "{s}:{s}", .{ name, value });
                if (std.ascii.eqlIgnoreCase(name, "origin")) {
                    expected_count += 1;
                    if (expected_first == null) expected_first = std.mem.trim(u8, value, " \t");
                }
                len += written.len;
            }
            @memcpy(buf[len..][0..2], "\r\n");
            len += 2;
        }
        const headers_only_len = len;
        @memcpy(buf[len..][0..2], "\r\n");
        len += 2;

        const body_lines = rand.intRangeAtMost(usize, 0, 5);
        for (0..body_lines) |_| {
            const name = names[rand.uintLessThan(usize, names.len)];
            const value = values[rand.uintLessThan(usize, values.len)];
            const written = try std.mem.print(buf[len..], "{s}: {s}\r\n", .{ name, value });
            len += written.len;
        }

        const full = buf[0..len];
        const head = buf[0..headers_only_len];
        const got_unique = unique_header(full, "origin");
        const got_first = requestHeaderValue(full, "origin");
        const head_unique = unique_header(head, "origin");

        if (expected_count == 0) {
            try std.testing.expect(got_unique == null);
            try std.testing.expect(got_first == null);
        } else if (expected_count == 1) {
            try std.testing.expect(got_unique != null);
            try std.testing.expect(got_first != null);
            try std.testing.expectEqualStrings(expected_first.?, got_unique.?);
            try std.testing.expectEqualStrings(expected_first.?, got_first.?);
        } else {
            try std.testing.expect(got_unique == null);
            try std.testing.expect(got_first != null);
            try std.testing.expectEqualStrings(expected_first.?, got_first.?);
        }
        if (head_unique) |h| {
            try std.testing.expect(got_unique != null);
            try std.testing.expectEqualStrings(h, got_unique.?);
        } else {
            try std.testing.expect(got_unique == null);
        }
    }
}

fn testReadRawRequestInto(
    alloc: Allocator,
    raw: []const u8,
    socket_buffer: []u8,
    request_bytes: []u8,
    allowed_cors_origin: ?[]const u8,
    form_origin: ?[]const u8,
) !?Request {
    const io = io_mod.getIo();
    var listener = try bindTestListener();
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    var formatted: [1024]u8 = undefined;
    const payload = if (std.mem.find(u8, raw, "@@PORT@@")) |at| blk: {
        break :blk try std.mem.print(&formatted, "{s}{d}{s}", .{ raw[0..at], port, raw[at + "@@PORT@@".len ..] });
    } else raw;

    var address = try std.Io.net.IpAddress.parse("127.0.0.1", port);
    var client = try address.connect(io, .{ .mode = .stream });
    {
        defer client.close(io);
        var write_buf: [512]u8 = undefined;
        var writer = client.writer(io, &write_buf);
        try writer.interface.writeAll(payload);
        try writer.interface.flush();
    }

    var server = try listener.accept(io);
    defer server.close(io);
    var cancel_flag = std.atomic.Value(bool).init(false);
    return readRequestInto(alloc, server, socket_buffer, request_bytes, .{ .caller = &cancel_flag }, allowed_cors_origin, form_origin, port);
}

test "browser callback clears socket and request buffers on return" {
    const alloc = std.testing.allocator;
    var socket_buffer: [512]u8 = undefined;
    var request_bytes: [512]u8 = undefined;

    @memset(&socket_buffer, 0xaa);
    @memset(&request_bytes, 0xaa);
    var ok_req = (try testReadRawRequestInto(
        alloc,
        "GET /callback?code=CALLBACK_CODE_MARK HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
        &socket_buffer,
        &request_bytes,
        null,
        null,
    )).?;
    defer ok_req.deinit(alloc);
    try std.testing.expectEqualStrings("/callback?code=CALLBACK_CODE_MARK", ok_req.target);
    try std.testing.expect(std.mem.allEqual(u8, &socket_buffer, 0));
    try std.testing.expect(std.mem.allEqual(u8, &request_bytes, 0));

    @memset(&socket_buffer, 0xaa);
    @memset(&request_bytes, 0xaa);
    const bad = testReadRawRequestInto(
        alloc,
        "GET /callback?code=CALLBACK_CODE_MARK HTTP/1.1\r\nOrigin: https://a.example\r\nOrigin: https://b.example\r\n\r\n",
        &socket_buffer,
        &request_bytes,
        "https://a.example",
        null,
    );
    if (bad) |maybe| {
        if (maybe) |req| {
            var owned = req;
            owned.deinit(alloc);
        }
        return error.TestExpectedError;
    } else |err| try std.testing.expectEqual(error.InvalidOAuthCallbackRequest, err);
    try std.testing.expect(std.mem.allEqual(u8, &socket_buffer, 0));
    try std.testing.expect(std.mem.allEqual(u8, &request_bytes, 0));

    @memset(&socket_buffer, 0xaa);
    @memset(&request_bytes, 0xaa);
    var form_req = (try testReadRawRequestInto(
        alloc,
        "POST /slack/oauth/callback HTTP/1.1\r\nHost: 127.0.0.1:@@PORT@@\r\nOrigin: https://fx.sh\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: 32\r\n\r\nstate=S1&code=CALLBACK_CODE_MARK",
        &socket_buffer,
        &request_bytes,
        null,
        "https://fx.sh",
    )).?;
    defer form_req.deinit(alloc);
    try std.testing.expectEqualStrings("state=S1&code=CALLBACK_CODE_MARK", form_req.target);
    try std.testing.expect(std.mem.allEqual(u8, &socket_buffer, 0));
    try std.testing.expect(std.mem.allEqual(u8, &request_bytes, 0));

    var tiny_request: [32]u8 = undefined;
    @memset(&socket_buffer, 0xaa);
    @memset(&tiny_request, 0xaa);
    try std.testing.expectError(
        error.OAuthCallbackRequestTooLarge,
        testReadRawRequestInto(
            alloc,
            "GET /callback?code=CALLBACK_CODE_MARK HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
            &socket_buffer,
            &tiny_request,
            null,
            null,
        ),
    );
    try std.testing.expect(std.mem.allEqual(u8, &socket_buffer, 0));
    try std.testing.expect(std.mem.allEqual(u8, &tiny_request, 0));
}
